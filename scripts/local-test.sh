#!/usr/bin/env bash
#
# Send a signed fake workflow_job webhook at a running controller.
#
# Usage:
#   WEBHOOK_SECRET=... ./scripts/local-test.sh https://xxx.run.app queued 123456
#
# Against a real deployment this really does create a VM. Use a throwaway
# job id and clean up afterwards.

set -euo pipefail

URL="${1:?usage: local-test.sh URL [action] [job_id]}"
ACTION="${2:-queued}"
JOB_ID="${3:-999999999}"
SECRET="${WEBHOOK_SECRET:?set WEBHOOK_SECRET}"

BODY=$(cat <<JSON
{"action":"${ACTION}","workflow_job":{"id":${JOB_ID},"labels":["self-hosted","linux","x64","gcp"]}}
JSON
)

SIG="sha256=$(printf '%s' "${BODY}" \
  | openssl dgst -sha256 -hmac "${SECRET}" | awk '{print $2}')"

curl -sS -X POST "${URL%/}/github/webhook" \
  -H "Content-Type: application/json" \
  -H "X-GitHub-Event: workflow_job" \
  -H "X-GitHub-Delivery: local-test-$(date +%s)" \
  -H "X-Hub-Signature-256: ${SIG}" \
  -d "${BODY}"
echo
