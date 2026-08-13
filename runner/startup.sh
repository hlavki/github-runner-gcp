#!/bin/bash
#
# GCE startup script for an ephemeral GitHub Actions runner.
#
# Runs as root on first boot. Reads its JIT configuration from instance
# metadata, registers a single-use runner, executes exactly one job, then
# powers the VM off as a fallback (the Cloud Run controller normally
# deletes the instance when it receives workflow_job.completed).
#
# The VM has no GCP service account attached, so it deliberately cannot
# call the Compute Engine API or reach any other project resource.

set -euo pipefail

exec > >(tee -a /var/log/github-runner-startup.log) 2>&1

echo "=== GitHub Actions runner bootstrap: $(date -Is) ==="

METADATA="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
MD_HEADER="Metadata-Flavor: Google"

meta() {
  # meta <key> [default]
  local value
  if value="$(curl -fsS -H "${MD_HEADER}" "${METADATA}/$1" 2>/dev/null)"; then
    printf '%s' "${value}"
  else
    printf '%s' "${2-}"
  fi
}

RUNNER_HOME="/opt/actions-runner"
RUNNER_USER="runner"

# ------------------------------------------------------------
# Dependencies
# ------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates \
  curl \
  git \
  jq \
  docker.io \
  docker-compose-v2 \
  python3 \
  tar \
  unzip

systemctl enable --now docker

# ------------------------------------------------------------
# Metadata
# ------------------------------------------------------------

JIT_CONFIG="$(meta jit-config)"
if [ -z "${JIT_CONFIG}" ]; then
  echo "FATAL: jit-config metadata attribute is empty" >&2
  shutdown -h now
  exit 1
fi

MAX_LIFETIME="$(meta runner-max-lifetime-seconds 21600)"
RUNNER_VERSION="$(meta runner-version)"

if [ -z "${RUNNER_VERSION}" ]; then
  echo "Resolving latest actions/runner release"
  RUNNER_VERSION="$(curl -fsSL \
    https://api.github.com/repos/actions/runner/releases/latest \
    | jq -r '.tag_name')"
fi

RUNNER_VERSION="${RUNNER_VERSION#v}"
echo "Runner version: ${RUNNER_VERSION}"

# ------------------------------------------------------------
# Unprivileged runner account
#
# The Actions runner refuses to start as root unless
# RUNNER_ALLOW_RUNASROOT is set, and running repository-controlled
# workflow code as root is a bad idea regardless.
# ------------------------------------------------------------

if ! id -u "${RUNNER_USER}" >/dev/null 2>&1; then
  useradd -m -s /bin/bash "${RUNNER_USER}"
fi

usermod -aG docker "${RUNNER_USER}"

# Passwordless sudo: workflows may need root (apt installs etc.). The VM
# is single-job, ephemeral and has no GCP service account, so this does
# not widen the blast radius beyond the VM itself.
echo "${RUNNER_USER} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/${RUNNER_USER}"
chmod 440 "/etc/sudoers.d/${RUNNER_USER}"

install -d -o "${RUNNER_USER}" -g "${RUNNER_USER}" "${RUNNER_HOME}"
cd "${RUNNER_HOME}"

# ------------------------------------------------------------
# Install the runner
# ------------------------------------------------------------

TARBALL="actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"

if [ ! -f "${RUNNER_HOME}/run.sh" ]; then
  echo "Downloading ${TARBALL}"

  curl -fsSLO \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${TARBALL}"

  tar xzf "${TARBALL}"
  rm -f "${TARBALL}"

  # Must run as root, before dropping privileges.
  ./bin/installdependencies.sh
fi

chown -R "${RUNNER_USER}:${RUNNER_USER}" "${RUNNER_HOME}"

# ------------------------------------------------------------
# Run exactly one job
#
# --jitconfig consumes a single-use registration. GitHub removes the
# runner automatically once the job finishes.
# ------------------------------------------------------------

echo "Starting JIT GitHub runner (max lifetime ${MAX_LIFETIME}s)"

set +e
runuser -u "${RUNNER_USER}" -- \
  timeout --signal=INT "${MAX_LIFETIME}" \
  "${RUNNER_HOME}/run.sh" --jitconfig "${JIT_CONFIG}"
STATUS=$?
set -e

echo "GitHub job finished with status ${STATUS}"

# ------------------------------------------------------------
# Fallback shutdown
#
# The controller deletes this VM on workflow_job.completed. If that
# webhook is lost, powering off stops compute charges and leaves an
# obvious stopped instance rather than a runaway one.
# ------------------------------------------------------------

sleep 5
shutdown -h now
