#!/usr/bin/env bash
# Woodpecker deploy step for MoNA: turns the CI secrets into a private ssh setup for gose, then runs
# scripts/prod_deploy.sh --yes (build all 12 images, push :<sha> and :prod to ECR, pull and restart on gose)
#
# Usage (from .woodpecker.yaml):
#   ./ops/ci/woodpecker-deploy.sh
#
# DEPLOY_MODE picks what runs. A manual run sets it as a variable in Woodpecker's "Run pipeline" dialog,
# a push to master leaves it unset:
#   deploy       (default) the real deploy. Refused on any branch but master, so branch code never ships
#   build-only   prod_deploy.sh --build-only: all 12 images built on the agent, nothing pushed, no ssh
#   dry-run      prod_deploy.sh --dry-run: ssh to gose with the CI key and run its read-only check, then
#                check the agent can reach the AWS hosts a deploy uses 
#   test         build-only, then dry-run
#
# Environment, from Woodpecker secrets:
#   GOSE_DEPLOY_KEY        private half of the CI deploy key (needed by deploy, dry-run and test). On gose
#                          its public half sits in the mona-deploy user's ~/.ssh/authorized_keys with
#                          command="/home/jvogel/mona/scripts/prod_pull_restart_images.sh"
#   AWS_ACCESS_KEY_ID      CI identity allowed to push the mona-* repositories in ECR Public, read by the
#   AWS_SECRET_ACCESS_KEY  aws cli directly (needed by deploy only)
# Optional:
#   MONA_JAVA_HOME         JDK 17 on this agent, passed through to prod_deploy.sh
#
# Nothing is written outside a temporary folder that is removed on exit, so a shell-backend agent keeps
# its own ~/.ssh and ~/.docker untouched

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEPLOY_SCRIPT="$REPO_ROOT/scripts/prod_deploy.sh"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

DEPLOY_MODE="${DEPLOY_MODE:-deploy}"
BRANCH="${CI_COMMIT_BRANCH:-$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD)}"

case "$DEPLOY_MODE" in
  deploy)
    [[ "$BRANCH" == "master" ]] \
      || die "only master deploys to production, this run is on '$BRANCH'. For a test run set DEPLOY_MODE to build-only, dry-run or test"
    NEEDS_SSH=true
    NEEDS_AWS=true
    ;;
  build-only)
    NEEDS_SSH=false
    NEEDS_AWS=false
    ;;
  dry-run|test)
    NEEDS_SSH=true
    NEEDS_AWS=false
    ;;
  *)
    die "unknown DEPLOY_MODE '$DEPLOY_MODE' (deploy, build-only, dry-run or test)"
    ;;
esac

if [[ "$NEEDS_SSH" == true ]]; then
  [[ -n "${GOSE_DEPLOY_KEY:-}" ]] || die "GOSE_DEPLOY_KEY is not set, add the ssh_gose_deploy_key secret to the step"
  [[ -r "$REPO_ROOT/ops/ci/known_hosts" ]] || die "missing $REPO_ROOT/ops/ci/known_hosts"
fi
if [[ "$NEEDS_AWS" == true ]]; then
  [[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]] \
    || die "AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY must be set from the aws secrets"
fi

for tool in ssh docker aws mvn git; do
  command -v "$tool" >/dev/null || die "'$tool' is not installed on this agent"
done

# Any HTTP answer proves the agent can open a connection
check_aws_reachable() {
  local host answer attempt reached unreachable=()
  echo "=== Checking the agent can reach the AWS hosts a deploy uses"
  for host in api.ecr-public.us-east-1.amazonaws.com public.ecr.aws; do
    reached=false
    # A few attempts, so one dropped DNS answer does not fail the check
    for attempt in 1 2 3; do
      if answer="$(curl -sS -o /dev/null --connect-timeout 15 --max-time 30 \
          -w 'HTTP %{http_code} from %{remote_ip}' "https://$host/" 2>&1)"; then
        reached=true
        break
      fi
      echo "  $host attempt $attempt failed: ${answer%%$'\n'HTTP*}"
      [[ $attempt -lt 3 ]] && sleep 5
    done
    if [[ "$reached" == true ]]; then
      echo "  $host reachable ($answer)"
    else
      # What this agent's resolver says, to tell a DNS problem from a blocked connection
      echo "  $host UNREACHABLE. getent ahosts: $(getent ahosts "$host" | awk '{print $1}' | sort -u | paste -sd' ' || true)"
      echo "  nameservers: $(awk '/^nameserver/ {print $2}' /etc/resolv.conf | paste -sd' ')"
      unreachable+=("$host")
    fi
  done
  [[ ${#unreachable[@]} -eq 0 ]] \
    || die "unreachable from this agent: ${unreachable[*]}. A real deploy cannot log in to or push to ECR from here"
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
umask 077

if [[ "$NEEDS_SSH" == true ]]; then
  # ssh needs the key to end with a newline, secrets often lose it
  printf '%s\n' "$GOSE_DEPLOY_KEY" > "$WORK/deploy_key"

  cat > "$WORK/ssh_config" <<EOF
Host gose
  HostName gose.fiehnlab.ucdavis.edu
  User mona-deploy
  IdentityFile $WORK/deploy_key
  IdentitiesOnly yes
  UserKnownHostsFile $REPO_ROOT/ops/ci/known_hosts
  StrictHostKeyChecking yes
  BatchMode yes
  ConnectTimeout 20
EOF
  export GOSE_SSH_CONFIG="$WORK/ssh_config"
fi

# The ECR login token lands here instead of the agent user's ~/.docker
export DOCKER_CONFIG="$WORK/docker"
mkdir -p "$DOCKER_CONFIG"

export GOSE_HOST=gose
# The prod checkout on gose, which mona-deploy reads through its group. The forced command in its
# authorized_keys decides what actually runs, this only labels the plan output
export GOSE_REPO_DIR=/home/jvogel/mona

echo "MoNA CI: mode $DEPLOY_MODE, branch $BRANCH, commit ${CI_COMMIT_SHA:-$(git -C "$REPO_ROOT" rev-parse HEAD)}, event ${CI_PIPELINE_EVENT:-unknown}"

case "$DEPLOY_MODE" in
  deploy)     "$DEPLOY_SCRIPT" --yes ;;
  build-only) "$DEPLOY_SCRIPT" --build-only ;;
  dry-run)
    "$DEPLOY_SCRIPT" --dry-run
    check_aws_reachable
    ;;
  test)
    "$DEPLOY_SCRIPT" --build-only
    "$DEPLOY_SCRIPT" --dry-run
    check_aws_reachable
    ;;
esac
