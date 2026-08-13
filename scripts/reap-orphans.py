#!/usr/bin/env python3
"""Safety net: delete runner VMs older than MAX_AGE_MINUTES.

A lost workflow_job.completed webhook, or a job cancelled in an unusual
way, can leave an instance behind. Uses Application Default Credentials,
so it needs no gcloud CLI login.

Usage: MAX_AGE_MINUTES=180 reap-orphans.py PROJECT ZONE
"""

import os
import sys
from datetime import datetime, timedelta, timezone

from google.cloud import compute_v1


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit("usage: reap-orphans.py PROJECT ZONE")

    project, zone = sys.argv[1], sys.argv[2]
    max_age = timedelta(minutes=int(os.environ.get("MAX_AGE_MINUTES", "180")))
    cutoff = datetime.now(timezone.utc) - max_age

    client = compute_v1.InstancesClient()

    request = compute_v1.ListInstancesRequest(
        project=project,
        zone=zone,
        filter="labels.github-runner=true",
    )

    reaped = 0
    for instance in client.list(request=request):
        created = datetime.fromisoformat(instance.creation_timestamp)
        if created > cutoff:
            continue

        print(f"Deleting {instance.name} (created {created.isoformat()})")
        client.delete(project=project, zone=zone, instance=instance.name)
        reaped += 1

    print(f"Done, reaped {reaped} instance(s)")


if __name__ == "__main__":
    main()
