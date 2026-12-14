#!/usr/bin/env bash
# Installs what scripts/prod_deploy.sh needs beyond the step image (maven:3.8-eclipse-temurin-17, which
# already has JDK 17 and Maven): git, ssh, the docker CLI and AWS CLI v2.
# Each tool is skipped when it is already present, so this is a no-op on an agent or image that has them

set -euo pipefail

DOCKER_CLI_VERSION="27.5.1"

need_apt=()
command -v git >/dev/null || need_apt+=(git)
command -v ssh >/dev/null || need_apt+=(openssh-client)
command -v curl >/dev/null || need_apt+=(curl)
command -v unzip >/dev/null || need_apt+=(unzip)

if [[ ${#need_apt[@]} -gt 0 ]]; then
  echo "Installing ${need_apt[*]}"
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ca-certificates "${need_apt[@]}" >/dev/null
fi

# Retries ride out a flaky network, a blocked host still fails after the last attempt
CURL=(curl -fsSL --retry 3 --retry-delay 5 --retry-all-errors --connect-timeout 20)

if ! command -v docker >/dev/null; then
  echo "Installing docker CLI $DOCKER_CLI_VERSION"
  "${CURL[@]}" "https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_CLI_VERSION}.tgz" \
    | tar -xz -C /usr/local/bin --strip-components=1 docker/docker
fi

# Installed in every mode, so a test run also proves the download works for a real deploy
if ! command -v aws >/dev/null; then
  echo "Installing AWS CLI v2"
  tmp="$(mktemp -d)"
  "${CURL[@]}" -o "$tmp/awscli.zip" "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip"
  unzip -q "$tmp/awscli.zip" -d "$tmp"
  "$tmp/aws/install" >/dev/null
  rm -rf "$tmp"
fi

java -version 2>&1 | head -1
mvn -version 2>&1 | head -1
aws --version
ssh -V
# Last, so a missing socket mount fails with a clear message after the tool versions are logged
docker version --format 'docker client {{.Client.Version}}, server {{.Server.Version}}' \
  || { echo "ERROR: no docker daemon reachable, is /var/run/docker.sock mounted (Trusted > Volumes)?" >&2; exit 1; }
