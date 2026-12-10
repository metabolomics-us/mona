#!/usr/bin/env bash
# Woodpecker deploy step for MoNA: turns the CI secrets into a private ssh setup for gose, then runs
# scripts/prod_deploy.sh --yes (build all 12 images, push :<sha> and :prod to ECR, pull and restart on gose)
#
# Usage (from .woodpecker.yaml):
#   ./ops/ci/woodpecker-deploy.sh [extra prod_deploy.sh args, e.g. --dry-run]
#
# Environment, from Woodpecker secrets:
#   GOSE_DEPLOY_KEY        private half of the CI deploy key. On gose its public half sits in the mona-deploy
#                          user's ~/.ssh/authorized_keys with
#                          command="/home/jvogel/mona/scripts/prod_pull_restart_images.sh"
#   AWS_ACCESS_KEY_ID      CI identity allowed to push the mona-* repositories in ECR Public, read by the
#   AWS_SECRET_ACCESS_KEY  aws cli directly
# Optional:
#   MONA_JAVA_HOME         JDK 17 on this agent, passed through to prod_deploy.sh
#
# Nothing is written outside a temporary folder that is removed on exit, so a shell-backend agent keeps
# its own ~/.ssh and ~/.docker untouched

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

[[ -n "${GOSE_DEPLOY_KEY:-}" ]] || die "GOSE_DEPLOY_KEY is not set, add the gose_deploy_key secret to the step"
[[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]] \
  || die "AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY must be set from the aws secrets"
[[ -r "$REPO_ROOT/ops/ci/known_hosts" ]] || die "missing $REPO_ROOT/ops/ci/known_hosts"

for tool in ssh docker aws mvn git; do
  command -v "$tool" >/dev/null || die "'$tool' is not installed on this agent"
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
umask 077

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

# The ECR login token lands here instead of the agent user's ~/.docker
export DOCKER_CONFIG="$WORK/docker"
mkdir -p "$DOCKER_CONFIG"

export GOSE_HOST=gose
# The prod checkout on gose, which mona-deploy reads through its group. The forced command in its
# authorized_keys decides what actually runs, this only labels the plan output
export GOSE_REPO_DIR=/home/jvogel/mona
export GOSE_SSH_CONFIG="$WORK/ssh_config"

echo "Deploying ${CI_COMMIT_SHA:-$(git -C "$REPO_ROOT" rev-parse HEAD)} (event ${CI_PIPELINE_EVENT:-unknown})"
"$REPO_ROOT/scripts/prod_deploy.sh" --yes "$@"
