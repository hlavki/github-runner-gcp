#!/usr/bin/env bash
#
# Rebuild and push the controller image, then roll Cloud Run onto it.
# Use this after editing controller/main.py or runner/startup.sh.

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
TFVARS="${ROOT}/terraform/terraform.tfvars"

tfvar() {
  grep -E "^\s*$1\s*=" "${TFVARS}" | head -n1 \
    | sed -E 's/^[^=]*=\s*"?([^"]*)"?\s*$/\1/'
}

PROJECT_ID="$(tfvar project_id)"
REGION="$(tfvar region)"
REGION="${REGION:-europe-west3}"
IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/github-runner/controller:latest"

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet
  docker build -f controller/Dockerfile -t "${IMAGE}" .
  docker push "${IMAGE}"
else
  gcloud builds submit --project "${PROJECT_ID}" \
    --config cloudbuild.yaml --substitutions="_IMAGE=${IMAGE}" .
fi

# The image tag is unchanged, so force a new revision.
gcloud run services update github-runner \
  --project "${PROJECT_ID}" \
  --region "${REGION}" \
  --image "${IMAGE}"
