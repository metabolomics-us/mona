#!/usr/bin/env bash
# Build, push and deploy MoNA services to production on gose
#
# Usage:
#   ./prod_deploy.sh [options]                          deploy ALL services at the current commit (default)
#   ./prod_deploy.sh [options] <service> [service2 ...]  deploy only these (targeted restart, see below)
#
# Services use the keys from services.sh (persistence, proxy, curation-runner, ...)
#
# By default every service ships at the same commit. Services share core/domain and the RabbitMQ event
# formats, so deploying a subset can leave prod running two versions of the same message format. Naming
# services is for a targeted restart that is known to be self-contained (e.g. a proxy-only frontend fix)
#
# Steps:
#   1. build    one Maven run over ALL service modules plus their core dependencies (-am), images tagged
#               :<sha>. Every module is compiled once from this commit, so a core change can never ship
#               as a stale jar from ~/.m2
#   2. push     push :<sha> for every deployed service first, then move :prod
#   3. deploy   ssh to gose and run scripts/prod_pull_restart_images.sh there with the same services
#
# Options:
#   --dry-run, -d         Show the build command and run prod_pull_restart_images.sh --dry-run on gose, which checks ssh,
#                         the env file and the compose file without pulling or restarting anything. Then log in to
#                         ECR exactly as a deploy does, which proves the aws credentials and the connection
#   --build-only, -b      Run step 1 exactly as a deploy would and check every image was built, then stop.
#                         Local :<sha> images only, no :prod tag, no ECR login, no ssh, no confirmation
#   --rollback, -r SHA    Skip the build, point :prod back at the existing :SHA images and deploy them
#   --yes, -y             Skip the confirmation prompt (required when there is no terminal)
#   --clean, -c           Run mvn clean before install (forces a full recompile)
#
# Environment:
#   MONA_JAVA_HOME        JDK 17 to build with (default /usr/lib/jvm/java-1.17.0-openjdk-amd64)
#   MAVEN_SETTINGS        Maven settings file (default ops/ci/maven-settings.xml, empty for ~/.m2/settings.xml)
#   GOSE_HOST, GOSE_REPO_DIR  ssh destination for gose and the mona checkout path there
#   GOSE_SSH_CONFIG       Optional ssh config file (ssh -F) instead of ~/.ssh/config, used by CI
#
# Examples:
#   ./prod_deploy.sh --dry-run
#   ./prod_deploy.sh --build-only
#   ./prod_deploy.sh
#   ./prod_deploy.sh --rollback 1a2b3c4d5e6f
#   ./prod_deploy.sh proxy

set -euo pipefail

# ─── Settings ─────────────────────────────────────────────────────────────────

# ssh destination for gose, a Host alias from ~/.ssh/config works
GOSE_HOST="${GOSE_HOST:-gose}"
GOSE_REPO_DIR="${GOSE_REPO_DIR:-/home/jvogel/mona}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# JDK 17 location. Scala 2.13.6 cannot build its compiler bridge on Java 21+, so it must be a 17. The
# default is the Ubuntu path; a CI agent or another machine sets MONA_JAVA_HOME to wherever its JDK 17 is.
# A dedicated variable, since a JAVA_HOME already in the environment is often a newer JDK
export JAVA_HOME="${MONA_JAVA_HOME:-/usr/lib/jvm/java-1.17.0-openjdk-amd64}"
export PATH="$JAVA_HOME/bin:$PATH"
MVN_PROFILES="nexus,scala"

# Maven settings file, passed as mvn -s. Defaults to the committed, credential-free copy so local and CI
# builds resolve dependencies identically. Set it to another path to override, or to an empty string to
# fall back to ~/.m2/settings.xml
MAVEN_SETTINGS="${MAVEN_SETTINGS-$REPO_ROOT/ops/ci/maven-settings.xml}"

source "$REPO_ROOT/scripts/services.sh"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

step() {
  echo ""
  echo "=== $*"
}

# ─── Arguments ────────────────────────────────────────────────────────────────

DRY_RUN=false
BUILD_ONLY=false
ASSUME_YES=false
ROLLBACK_SHA=""
CLEAN=false
SERVICES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run|-d)
      DRY_RUN=true
      shift
      ;;
    --build-only|-b)
      BUILD_ONLY=true
      shift
      ;;
    --yes|-y)
      ASSUME_YES=true
      shift
      ;;
    --rollback|-r)
      [[ $# -ge 2 ]] || die "$1 requires a commit sha"
      ROLLBACK_SHA="$2"
      shift 2
      ;;
    --clean|-c)
      CLEAN=true
      shift
      ;;
    all)
      mapfile -t SERVICES < <(printf '%s\n' "${!IMAGE_NAMES[@]}" | sort)
      shift
      ;;
    -*)
      die "unknown option '$1'"
      ;;
    *)
      [[ -n "${IMAGE_NAMES[$1]+_}" ]] || die "unknown service '$1' (known: $(printf '%s\n' "${!IMAGE_NAMES[@]}" | sort | tr '\n' ' '))"
      SERVICES+=("$1")
      shift
      ;;
  esac
done

[[ "$BUILD_ONLY" == true && -n "$ROLLBACK_SHA" ]] && die "--build-only and --rollback cannot be combined, a rollback does not build"

ALL_SERVICES=()
mapfile -t ALL_SERVICES < <(printf '%s\n' "${!IMAGE_NAMES[@]}" | sort)

# No services named means the full set
if [[ ${#SERVICES[@]} -eq 0 ]]; then
  SERVICES=("${ALL_SERVICES[@]}")
fi
mapfile -t SERVICES < <(printf '%s\n' "${SERVICES[@]}" | sort -u)
PARTIAL=false
[[ ${#SERVICES[@]} -lt ${#ALL_SERVICES[@]} ]] && PARTIAL=true

[[ -n "$GOSE_REPO_DIR" ]] || die "GOSE_REPO_DIR is not set. Set it at the top of $0 or export it (the mona checkout path on gose)"

# ─── Which images ─────────────────────────────────────────────────────────────

if [[ -n "$ROLLBACK_SHA" ]]; then
  [[ "$ROLLBACK_SHA" =~ ^[0-9a-f]{7,40}$ ]] || die "rollback sha '$ROLLBACK_SHA' is not a hex commit id"
  TAG="$ROLLBACK_SHA"
else
  TAG="$(git -C "$REPO_ROOT" rev-parse --short=12 HEAD)"
fi

BRANCH="$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD)"
WARNINGS=()
if [[ "$PARTIAL" == true ]]; then
  WARNINGS+=("partial deploy: the other services keep their current :prod, which may be a different commit")
fi
if [[ -z "$ROLLBACK_SHA" ]]; then
  # The image tag must describe exactly what was built, so a real deploy refuses uncommitted changes to
  # tracked files. A dry run or build-only run only warns, since neither publishes the tag
  if ! git -C "$REPO_ROOT" diff --quiet HEAD --; then
    # Named in the message, so a CI log shows which tracked files a build or checkout changed
    dirty="$(git -C "$REPO_ROOT" diff --name-only HEAD -- | head -5 | paste -sd' ')"
    [[ "$DRY_RUN" == true || "$BUILD_ONLY" == true ]] || die "working tree has uncommitted changes ($dirty). Commit or stash them so the :<sha> tag matches the deployed code"
    WARNINGS+=("working tree has uncommitted changes ($dirty), a real deploy would refuse to run")
  fi
  [[ "$BRANCH" == "master" ]] || WARNINGS+=("current branch is '$BRANCH', not master")
  if ! git -C "$REPO_ROOT" merge-base --is-ancestor HEAD origin/master 2>/dev/null; then
    WARNINGS+=("HEAD is not on origin/master (as of your last fetch)")
  fi
fi

# Every service module in one reactor build, -am adds the core modules they depend on
ALL_MODULES="$(printf '%s\n' "${MODULE_PATHS[@]}" | sort | paste -sd,)"
MVN_GOALS=(install)
[[ "$CLEAN" == true ]] && MVN_GOALS=(clean install)

MVN_SETTINGS_ARGS=()
if [[ -n "$MAVEN_SETTINGS" ]]; then
  [[ -r "$MAVEN_SETTINGS" ]] || die "MAVEN_SETTINGS file is not readable: $MAVEN_SETTINGS"
  MVN_SETTINGS_ARGS=(-s "$MAVEN_SETTINGS")
fi

# Only a build needs the JDK, a rollback just retags images
if [[ -z "$ROLLBACK_SHA" ]]; then
  [[ -x "$JAVA_HOME/bin/java" ]] || die "no java at $JAVA_HOME, set MONA_JAVA_HOME to a JDK 17"
  java_version="$("$JAVA_HOME/bin/java" -version 2>&1 | head -1)"
  jdk17_pattern='"17[."]'
  [[ "$java_version" =~ $jdk17_pattern ]] || die "JDK 17 required (Scala 2.13.6), $JAVA_HOME has: $java_version"
fi

MVN_CMD=(mvn "${MVN_SETTINGS_ARGS[@]}" "${MVN_GOALS[@]}" -P "$MVN_PROFILES" -DskipTests -Ddocker.tag="$TAG" -pl "$ALL_MODULES" -am -f "$REPO_ROOT/backend/pom.xml")

REMOTE_SCRIPT="$GOSE_REPO_DIR/scripts/prod_pull_restart_images.sh"

remote_deploy() {
  # Service keys are validated against services.sh above, only the path needs quoting
  local ssh_args=()
  [[ -n "${GOSE_SSH_CONFIG:-}" ]] && ssh_args=(-F "$GOSE_SSH_CONFIG")
  ssh "${ssh_args[@]}" "$GOSE_HOST" "$(printf '%q' "$REMOTE_SCRIPT") $* ${SERVICES[*]}"
}

# Logs docker in to ECR Public with the aws cli's credentials
ecr_login() {
  local attempt password api_host=api.ecr-public.us-east-1.amazonaws.com
  for attempt in 1 2 3 4; do
    if password="$(aws ecr-public get-login-password --region us-east-1)"; then
      printf '%s' "$password" | docker login --username AWS --password-stdin public.ecr.aws/fiehnlab && return 0
    fi
    echo "  ECR login attempt $attempt of 4 failed" >&2
    [[ $attempt -lt 4 ]] && sleep 15
  done
  # What this machine's resolver says, to tell a DNS problem from a blocked connection or a bad key
  echo "  getent ahosts $api_host: $(getent ahosts "$api_host" | awk '{print $1}' | sort -u | paste -sd' ' || true)" >&2
  echo "  nameservers: $(awk '/^nameserver/ {print $2}' /etc/resolv.conf | paste -sd' ')" >&2
  return 1
}

# ─── Plan and confirmation ────────────────────────────────────────────────────

echo "MoNA production deploy"
if [[ "$PARTIAL" == true ]]; then
  echo "  services: ${SERVICES[*]} (${#SERVICES[@]} of ${#ALL_SERVICES[@]})"
else
  echo "  services: all ${#ALL_SERVICES[@]} (${SERVICES[*]})"
fi
if [[ -n "$ROLLBACK_SHA" ]]; then
  echo "  mode:     rollback, :prod moves back to the existing :$TAG images (no build)"
elif [[ "$BUILD_ONLY" == true ]]; then
  echo "  mode:     build only $TAG ($BRANCH), local images, nothing pushed or deployed"
else
  echo "  mode:     build $TAG ($BRANCH), push :$TAG and :prod"
fi
if [[ "$BUILD_ONLY" != true ]]; then
  echo "  target:   $GOSE_HOST:$GOSE_REPO_DIR"
fi
for warning in "${WARNINGS[@]}"; do
  echo "  WARNING:  $warning"
done

if [[ "$DRY_RUN" == true ]]; then
  if [[ -z "$ROLLBACK_SHA" ]]; then
    step "Build plan (all modules, one Maven run)"
    echo "  $(printf '%q ' "${MVN_CMD[@]}")"
  fi
  [[ "$BUILD_ONLY" == true ]] && exit 0
  step "Push plan"
  for svc in "${SERVICES[@]}"; do
    if [[ -n "$ROLLBACK_SHA" ]]; then
      echo "  ${IMAGE_NAMES[$svc]}:$TAG -> :prod"
    else
      echo "  ${IMAGE_NAMES[$svc]}:$TAG and :prod"
    fi
  done
  step "Checking gose (read only)"
  remote_deploy --dry-run
  step "Checking the ECR login"
  ecr_login || die "ECR login failed, a real deploy could not push from here"
  exit 0
fi

# Build-only touches nothing shared, so it needs no confirmation
if [[ "$ASSUME_YES" != true && "$BUILD_ONLY" != true ]]; then
  [[ -t 0 ]] || die "no terminal to confirm on, pass --yes to deploy non-interactively"
  echo ""
  read -rp "Build, push :prod and restart these services in PRODUCTION? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || { echo "Aborted"; exit 1; }
fi

start=$SECONDS

# Before the build, so a machine that cannot reach ECR fails in seconds instead of after a 20 minute
# build. The ECR Public token lasts 12 hours, far longer than the build
if [[ "$BUILD_ONLY" != true ]]; then
  step "Logging in to public.ecr.aws/fiehnlab"
  ecr_login || die "ECR login failed, nothing has been built or pushed"
fi

# ─── Build ────────────────────────────────────────────────────────────────────

if [[ -z "$ROLLBACK_SHA" ]]; then
  step "Building all modules at $TAG"
  "${MVN_CMD[@]}" || die "Maven build failed, nothing has been pushed"

  for svc in "${SERVICES[@]}"; do
    docker image inspect "${IMAGE_NAMES[$svc]}:$TAG" >/dev/null 2>&1 \
      || die "image ${IMAGE_NAMES[$svc]}:$TAG was not built, nothing has been pushed"
  done

  if [[ "$BUILD_ONLY" == true ]]; then
    echo ""
    echo "Built ${SERVICES[*]} at :$TAG in $(( (SECONDS - start) / 60 ))m $(( (SECONDS - start) % 60 ))s"
    echo "Local images only, nothing was pushed or deployed. Remove them with: docker images | grep $TAG"
    exit 0
  fi

  # Every deployed service (all of them unless services were named) moves to :prod. With named services,
  # the other freshly built :<sha> images stay local
  for svc in "${SERVICES[@]}"; do
    docker tag "${IMAGE_NAMES[$svc]}:$TAG" "${IMAGE_NAMES[$svc]}:prod"
  done
fi

# ─── Push ─────────────────────────────────────────────────────────────────────

if [[ -n "$ROLLBACK_SHA" ]]; then
  step "Pointing :prod at :$TAG"
  for svc in "${SERVICES[@]}"; do
    docker pull "${IMAGE_NAMES[$svc]}:$TAG" || die "no image ${IMAGE_NAMES[$svc]}:$TAG in ECR"
    docker tag "${IMAGE_NAMES[$svc]}:$TAG" "${IMAGE_NAMES[$svc]}:prod"
  done
else
  # Every :sha first, so a failure here leaves :prod untouched for all services
  step "Pushing :$TAG"
  for svc in "${SERVICES[@]}"; do
    docker push "${IMAGE_NAMES[$svc]}:$TAG"
  done
fi

step "Pushing :prod"
for svc in "${SERVICES[@]}"; do
  docker push "${IMAGE_NAMES[$svc]}:prod"
done

# ─── Deploy ───────────────────────────────────────────────────────────────────

step "Deploying on $GOSE_HOST"
remote_deploy

echo ""
echo "Deployed ${SERVICES[*]} at :$TAG in $(( (SECONDS - start) / 60 ))m $(( (SECONDS - start) % 60 ))s"
if [[ "$PARTIAL" == true ]]; then
  echo "Roll back with: $0 --rollback <previous sha> ${SERVICES[*]}"
else
  echo "Roll back with: $0 --rollback <previous sha>"
fi
