#!/usr/bin/env bash
#
# Run the controller on this machine instead of Cloud Run.
#
# Needs:
#   - .env.local in the repo root (copy .env.local.example)
#   - GCP Application Default Credentials:
#       gcloud auth application-default login
#
# Usage: ./scripts/run-local.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

ENV_FILE="${ROOT}/.env.local"
[ -f "${ENV_FILE}" ] || {
  echo "Missing ${ENV_FILE} — copy .env.local.example and fill it in" >&2
  exit 1
}

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

exec "${ROOT}/.venv/bin/gunicorn" \
  --chdir "${ROOT}/controller" \
  --bind "0.0.0.0:${PORT:-8080}" \
  --workers 2 \
  --timeout 30 \
  --access-logfile - \
  main:app
