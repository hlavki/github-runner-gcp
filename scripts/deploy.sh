#!/usr/bin/env bash
#
# End-to-end deploy.
#
# Solves the ordering problem: Cloud Run cannot start until the
# controller image exists, and the image cannot be pushed until
# Terraform has created the Artifact Registry repository. So the
# Artifact Registry repo is applied first, on its own.
#
# Usage:
#   ./scripts/deploy.sh
#
# Requires terraform/terraform.tfvars to exist.

set -euo pipefail

cd "$(dirname "$0")/.."

ROOT="$(pwd)"
TFVARS="${ROOT}/terraform/terraform.tfvars"

if [ ! -f "${TFVARS}" ]; then
  echo "Missing ${TFVARS}. Copy terraform.tfvars.example and fill it in." >&2
  exit 1
fi

tfvar() {
  grep -E "^\s*$1\s*=" "${TFVARS}" \
    | head -n1 \
    | sed -E 's/^[^=]*=\s*"?([^"]*)"?\s*$/\1/'
}

PROJECT_ID="$(tfvar project_id)"
REGION="$(tfvar region)"
REGION="${REGION:-europe-west3}"

IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/github-runner/controller:latest"

echo "Project: ${PROJECT_ID}"
echo "Region:  ${REGION}"
echo "Image:   ${IMAGE}"
echo

# ------------------------------------------------------------
# 1. Artifact Registry only
# ------------------------------------------------------------

echo "==> Step 1/4: creating Artifact Registry repository"
cd "${ROOT}/terraform"
terraform init -input=false
terraform apply -input=false \
  -target=google_project_service.artifactregistry \
  -target=google_artifact_registry_repository.runner

# ------------------------------------------------------------
# 2. Build and push the controller image
# ------------------------------------------------------------

echo
echo "==> Step 2/4: building and pushing the controller image"
cd "${ROOT}"

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet
  docker build -f controller/Dockerfile -t "${IMAGE}" .
  docker push "${IMAGE}"
else
  echo "Docker unavailable, using Cloud Build"
  gcloud builds submit \
    --project "${PROJECT_ID}" \
    --config cloudbuild.yaml \
    --substitutions="_IMAGE=${IMAGE}" \
    .
fi

# ------------------------------------------------------------
# 3. Full apply
# ------------------------------------------------------------

echo
echo "==> Step 3/4: applying the rest of the infrastructure"
cd "${ROOT}/terraform"
terraform apply -input=false

# ------------------------------------------------------------
# 4. Report
# ------------------------------------------------------------

echo
echo "==> Step 4/4: done"
echo
echo "Add this as a GitHub webhook (Settings -> Webhooks -> Add webhook):"
echo
echo "  Payload URL:  $(terraform output -raw webhook_url)"
echo "  Content type: application/json"
echo "  Secret:       <github_webhook_secret from terraform.tfvars>"
echo "  Events:       Let me select individual events -> Workflow jobs"
echo
