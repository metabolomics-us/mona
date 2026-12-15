#!/usr/bin/env bash
# Pull and restart MoNA services in the production compose stack
#
# Runs ON gose, from the mona checkout there. prod_deploy.sh calls it over ssh after pushing images.
#
# Usage:
#   prod_pull_restart_images.sh [--dry-run] <service> [service2 ...]
#   prod_pull_restart_images.sh [--dry-run] all
#
# Services use the same keys as dev_redeploy.sh (persistence, curation-runner, ...), see services.sh
#
# Options:
#   --dry-run, -d   Validate the env file and compose file and print the commands, without pulling or
#                   restarting anything
#
# Compose variables come only from backend/.deploy.env via --env-file. The same variables are removed
# from this script's environment before compose runs, since shell values would otherwise win over the file

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
BACKEND_ROOT="$REPO_ROOT/backend"
COMPOSE_FILE="$BACKEND_ROOT/docker-compose-prod.yml"
ENV_FILE="$BACKEND_ROOT/.deploy.env"

# Variables docker-compose-prod.yml interpolates. Required ones must be set and non-empty in ENV_FILE
REQUIRED_VARS=(MONA_USER MONA_PASS GIT_USER GIT_PASS MONA_AWS_ACCESS_KEY_ID MONA_AWS_SECRET_ACCESS_KEY)
OPTIONAL_VARS=(JAVA_OPTS)

source "$REPO_ROOT/scripts/services.sh"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# ─── Arguments ────────────────────────────────────────────────────────────────

args=("$@")

# Forced-command ssh login: take the requested words from SSH_ORIGINAL_COMMAND. The client sends the
# script path first (prod_deploy.sh does), so drop it. Words are split on whitespace only, never globbed,
# and every one is checked against services.sh below
if [[ ${#args[@]} -eq 0 && -n "${SSH_ORIGINAL_COMMAND:-}" ]]; then
  read -ra args <<< "$SSH_ORIGINAL_COMMAND"
  if [[ ${#args[@]} -gt 0 && "${args[0]}" == *prod_pull_restart_images.sh ]]; then
    args=("${args[@]:1}")
  fi
fi

DRY_RUN=false
SERVICES=()

for arg in "${args[@]}"; do
  case "$arg" in
    --dry-run|-d)
      DRY_RUN=true
      ;;
    all)
      mapfile -t SERVICES < <(printf '%s\n' "${!COMPOSE_NAMES[@]}" | sort)
      ;;
    *)
      [[ -n "${COMPOSE_NAMES[$arg]+_}" ]] || die "unknown service '$arg' (known: $(printf '%s\n' "${!COMPOSE_NAMES[@]}" | sort | tr '\n' ' '))"
      SERVICES+=("$arg")
      ;;
  esac
done

[[ ${#SERVICES[@]} -gt 0 ]] || die "no services given. Usage: $0 [--dry-run] <service> [service2 ...] | all"

COMPOSE_SERVICES=()
for svc in "${SERVICES[@]}"; do
  COMPOSE_SERVICES+=("${COMPOSE_NAMES[$svc]}")
done

# ─── Preflight ────────────────────────────────────────────────────────────────

[[ -f "$COMPOSE_FILE" ]] || die "compose file not found: $COMPOSE_FILE"
[[ -r "$ENV_FILE" ]] || die "env file not found or not readable: $ENV_FILE"

# A value must be present and non-empty, quoted or not. "export KEY=value" is accepted too
missing=()
for var in "${REQUIRED_VARS[@]}"; do
  if ! grep -Eq "^[[:space:]]*(export[[:space:]]+)?${var}=(\"[^\"]+\"|'[^']+'|[^[:space:]\"'#])" "$ENV_FILE"; then
    missing+=("$var")
  fi
done
[[ ${#missing[@]} -eq 0 ]] || die "missing or empty in $ENV_FILE: ${missing[*]}"

perms="$(stat -c '%a' "$ENV_FILE")"
if [[ "${perms: -1}" != "0" ]]; then
  echo "WARNING: $ENV_FILE is readable by other users (mode $perms), consider chmod 640 (owner plus the mona-deploy group)" >&2
fi

# Run compose with the interpolated variables stripped from the environment, so only ENV_FILE supplies them
COMPOSE=(env)
for var in "${REQUIRED_VARS[@]}" "${OPTIONAL_VARS[@]}"; do
  COMPOSE+=(-u "$var")
done
COMPOSE+=(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE")

# Fails on a broken compose file before anything is pulled or restarted
"${COMPOSE[@]}" config --quiet || die "docker compose config failed for $COMPOSE_FILE"

# ─── Deploy ───────────────────────────────────────────────────────────────────

echo "Host:     $(hostname)"
echo "Compose:  $COMPOSE_FILE"
echo "Env file: $ENV_FILE"
echo "Services: ${COMPOSE_SERVICES[*]}"

if [[ "$DRY_RUN" == true ]]; then
  echo ""
  echo "Dry run, env file and compose file are valid. Would run:"
  echo "  $(printf '%q ' "${COMPOSE[@]}" pull "${COMPOSE_SERVICES[@]}")"
  echo "  $(printf '%q ' "${COMPOSE[@]}" up -d --no-deps "${COMPOSE_SERVICES[@]}")"
  exit 0
fi

echo ""
echo "=== Pulling images"
# One service at a time, with retries. ECR Public allows an anonymous client about one image pull a
# second, and compose pulling every service at once gets "toomanyrequests: Rate exceeded"
for svc in "${COMPOSE_SERVICES[@]}"; do
  for attempt in 1 2 3 4 5; do
    "${COMPOSE[@]}" pull "$svc" && break
    [[ $attempt -lt 5 ]] || die "pulling $svc failed after 5 attempts, nothing has been restarted"
    echo "  pulling $svc failed (attempt $attempt of 5), retrying in $((attempt * 10))s" >&2
    sleep $((attempt * 10))
  done
done

echo ""
echo "=== Restarting services (only containers whose image changed are recreated)"
"${COMPOSE[@]}" up -d --no-deps "${COMPOSE_SERVICES[@]}"

echo ""
echo "=== Status"
"${COMPOSE[@]}" ps "${COMPOSE_SERVICES[@]}"

echo ""
echo "Deploy finished at $(date '+%Y-%m-%d %H:%M:%S'). Services wait for their dependencies on startup, so"
echo "allow a few minutes before they answer"
