#!/usr/bin/env bash
#
# Safety net: delete runner VMs older than MAX_AGE_MINUTES.
#
# A lost workflow_job.completed webhook, or a job cancelled in an
# unusual way, can leave an instance behind. Run this from Cloud
# Scheduler + Cloud Run job, or from cron, if you want belt and braces.
#
# Usage: MAX_AGE_MINUTES=180 ./scripts/reap-orphans.sh PROJECT ZONE

set -euo pipefail

PROJECT="${1:?usage: reap-orphans.sh PROJECT ZONE}"
ZONE="${2:?usage: reap-orphans.sh PROJECT ZONE}"
MAX_AGE_MINUTES="${MAX_AGE_MINUTES:-180}"

CUTOFF="$(date -u -d "-${MAX_AGE_MINUTES} minutes" +%Y-%m-%dT%H:%M:%SZ)"

echo "Reaping github-runner VMs in ${ZONE} created before ${CUTOFF}"

gcloud compute instances list \
  --project "${PROJECT}" \
  --zones "${ZONE}" \
  --filter="labels.github-runner=true AND creationTimestamp<${CUTOFF}" \
  --format="value(name)" \
| while read -r vm; do
    [ -z "${vm}" ] && continue
    echo "Deleting ${vm}"
    gcloud compute instances delete "${vm}" \
      --project "${PROJECT}" --zone "${ZONE}" --quiet
  done
