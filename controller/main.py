"""Cloud Run controller for ephemeral GCP Spot GitHub Actions runners.

Flow:

    GitHub workflow_job webhook
        -> verify HMAC signature
        -> action == "queued"    : create JIT runner config + Spot VM
        -> action == "completed" : delete the Spot VM

The GitHub PAT stays inside Cloud Run. Only the single-use JIT
configuration is handed to the VM, via instance metadata.
"""

from __future__ import annotations

import hashlib
import hmac
import logging
import os
import pathlib
import re
from typing import Any

import requests
from flask import Flask, abort, request
from google.api_core import exceptions as gexceptions
from google.cloud import compute_v1

logging.basicConfig(level=logging.INFO)

app = Flask(__name__)

GITHUB_API = "https://api.github.com"
GITHUB_API_VERSION = "2022-11-28"

PROJECT = os.environ["GCP_PROJECT"]
ZONE = os.environ["GCP_ZONE"]

OWNER = os.environ["GITHUB_OWNER"]
REPO = os.environ["GITHUB_REPO"]

MACHINE_TYPE = os.environ.get("MACHINE_TYPE", "e2-standard-2")
DISK_SIZE_GB = int(os.environ.get("DISK_SIZE_GB", "30"))

RUNNER_IMAGE = os.environ.get(
    "RUNNER_IMAGE",
    "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64",
)

# Empty means: resolve the newest actions/runner release on the VM itself.
RUNNER_VERSION = os.environ.get("RUNNER_VERSION", "").strip()

# Job label that opts a workflow job into GCP provisioning.
RUNNER_LABEL = os.environ.get("RUNNER_LABEL", "gcp").strip().lower()

RUNNER_MAX_LIFETIME_SECONDS = os.environ.get(
    "RUNNER_MAX_LIFETIME_SECONDS", "21600"
)

NETWORK = os.environ.get("NETWORK", "global/networks/default")
SUBNETWORK = os.environ.get("SUBNETWORK", "").strip()

# Set to "false" if the VMs sit behind Cloud NAT instead of having
# their own external address.
EXTERNAL_IP = os.environ.get("EXTERNAL_IP", "true").lower() != "false"

GITHUB_PAT = os.environ["GITHUB_PAT"]
WEBHOOK_SECRET = os.environ["WEBHOOK_SECRET"]

STARTUP_SCRIPT_PATH = os.environ.get(
    "STARTUP_SCRIPT_PATH",
    str(pathlib.Path(__file__).with_name("startup.sh")),
)

STARTUP_SCRIPT = pathlib.Path(STARTUP_SCRIPT_PATH).read_text(encoding="utf-8")


# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------


def verify_signature(body: bytes, signature: str | None) -> bool:
    if not signature:
        return False

    expected = "sha256=" + hmac.new(
        WEBHOOK_SECRET.encode(),
        body,
        hashlib.sha256,
    ).hexdigest()

    return hmac.compare_digest(expected, signature)


def github_headers() -> dict[str, str]:
    return {
        "Accept": "application/vnd.github+json",
        "Authorization": f"Bearer {GITHUB_PAT}",
        "X-GitHub-Api-Version": GITHUB_API_VERSION,
        "User-Agent": "gcp-github-runner-controller",
    }


def safe_name(value: str) -> str:
    """Coerce a string into a valid Compute Engine resource name."""
    value = value.lower()
    value = re.sub(r"[^a-z0-9-]", "-", value)
    value = re.sub(r"-+", "-", value)
    return value.strip("-")[:55]


def vm_name_for(job_id: Any) -> str:
    return safe_name(f"github-runner-{job_id}")


# ------------------------------------------------------------
# GitHub
# ------------------------------------------------------------


def create_jit_runner(runner_name: str, labels: list[str]) -> str:
    """Create a single-use runner registration and return its JIT config."""
    url = (
        f"{GITHUB_API}/repos/"
        f"{OWNER}/{REPO}/actions/runners/generate-jitconfig"
    )

    payload = {
        "name": runner_name,
        "runner_group_id": 1,
        "labels": labels,
        "work_folder": "_work",
    }

    response = requests.post(
        url,
        headers=github_headers(),
        json=payload,
        timeout=20,
    )

    if not response.ok:
        logging.error(
            "GitHub JIT runner creation failed: %s %s",
            response.status_code,
            response.text,
        )
        response.raise_for_status()

    return response.json()["encoded_jit_config"]


# ------------------------------------------------------------
# GCP
# ------------------------------------------------------------


def build_instance(
    vm_name: str,
    jit_config: str,
    job_id: Any,
) -> compute_v1.Instance:
    metadata_items = [
        # Without this the startup script never runs.
        compute_v1.Items(key="startup-script", value=STARTUP_SCRIPT),
        compute_v1.Items(key="jit-config", value=jit_config),
        compute_v1.Items(key="github-job-id", value=str(job_id)),
        compute_v1.Items(
            key="runner-max-lifetime-seconds",
            value=str(RUNNER_MAX_LIFETIME_SECONDS),
        ),
        # Block project-wide SSH keys; nothing should log into a runner.
        compute_v1.Items(key="block-project-ssh-keys", value="true"),
    ]

    if RUNNER_VERSION:
        metadata_items.append(
            compute_v1.Items(key="runner-version", value=RUNNER_VERSION)
        )

    access_configs = []
    if EXTERNAL_IP:
        access_configs.append(
            compute_v1.AccessConfig(
                name="External NAT",
                type_="ONE_TO_ONE_NAT",
            )
        )

    network_interface = compute_v1.NetworkInterface(
        name="nic0",
        network=NETWORK,
        access_configs=access_configs,
    )

    if SUBNETWORK:
        network_interface.subnetwork = SUBNETWORK

    return compute_v1.Instance(
        name=vm_name,
        machine_type=f"zones/{ZONE}/machineTypes/{MACHINE_TYPE}",
        labels={
            "github-runner": "true",
            "github-job-id": str(job_id),
        },
        scheduling=compute_v1.Scheduling(
            provisioning_model="SPOT",
            instance_termination_action="DELETE",
            on_host_maintenance="TERMINATE",
            automatic_restart=False,
        ),
        # Instance takes a disks list; there is no boot_disk field.
        disks=[
            compute_v1.AttachedDisk(
                auto_delete=True,
                boot=True,
                initialize_params=compute_v1.AttachedDiskInitializeParams(
                    source_image=RUNNER_IMAGE,
                    disk_size_gb=DISK_SIZE_GB,
                    disk_type=f"zones/{ZONE}/diskTypes/pd-balanced",
                ),
            )
        ],
        network_interfaces=[network_interface],
        metadata=compute_v1.Metadata(items=metadata_items),
        # No service_accounts entry on purpose: the runner executes
        # repository-controlled code and gets no GCP identity.
    )


def create_runner_vm(vm_name: str, jit_config: str, job_id: Any) -> bool:
    """Start VM creation. Returns False if the VM already exists."""
    instances_client = compute_v1.InstancesClient()

    instance = build_instance(vm_name, jit_config, job_id)

    try:
        # Not waiting on the operation: GitHub times webhook deliveries
        # out after ~10s, and instance insert can take longer than that.
        instances_client.insert(
            project=PROJECT,
            zone=ZONE,
            instance_resource=instance,
        )
    except gexceptions.Conflict:
        # Duplicate webhook delivery. The job id makes the VM name
        # deterministic, so this is the idempotency guard.
        logging.info("VM %s already exists, skipping", vm_name)
        return False

    logging.info("Creating Spot runner VM %s for job %s", vm_name, job_id)
    return True


def delete_runner_vm(vm_name: str) -> bool:
    instances_client = compute_v1.InstancesClient()

    try:
        instances_client.delete(
            project=PROJECT,
            zone=ZONE,
            instance=vm_name,
        )
    except gexceptions.NotFound:
        logging.info("VM %s already gone", vm_name)
        return False
    except Exception as exc:  # noqa: BLE001 - never fail the webhook
        logging.warning("Unable to delete VM %s: %s", vm_name, exc)
        return False

    logging.info("Deleting runner VM %s", vm_name)
    return True


# ------------------------------------------------------------
# HTTP
# ------------------------------------------------------------


@app.get("/")
def health():
    return {"status": "ok"}


@app.post("/github/webhook")
def github_webhook():
    body = request.get_data()

    if not verify_signature(body, request.headers.get("X-Hub-Signature-256")):
        abort(401)

    event = request.headers.get("X-GitHub-Event")

    if event == "ping":
        return {"pong": True}

    if event != "workflow_job":
        return {"ignored": True, "reason": event}

    payload: dict[str, Any] = request.get_json(silent=True) or {}

    action = payload.get("action")
    job = payload.get("workflow_job") or {}
    job_id = job.get("id")

    if not job_id:
        return {"ignored": True, "reason": "missing job id"}

    labels = [str(label).lower() for label in (job.get("labels") or [])]

    if RUNNER_LABEL not in labels:
        logging.info(
            "Ignoring job %s without %s label (labels=%s)",
            job_id,
            RUNNER_LABEL,
            labels,
        )
        return {"ignored": True, "reason": "label mismatch"}

    # --------------------------------------------------------
    # Job queued -> create runner
    # --------------------------------------------------------

    if action == "queued":
        vm_name = vm_name_for(job_id)
        runner_name = safe_name(f"gcp-{OWNER}-{REPO}-{job_id}")

        try:
            jit_config = create_jit_runner(
                runner_name=runner_name,
                labels=["self-hosted", "linux", "x64", RUNNER_LABEL],
            )

            created = create_runner_vm(
                vm_name=vm_name,
                jit_config=jit_config,
                job_id=job_id,
            )
        except Exception:
            logging.exception(
                "Failed provisioning runner for job %s", job_id
            )
            raise

        return {"created": created, "job_id": job_id, "vm": vm_name}

    # --------------------------------------------------------
    # Job completed -> delete VM
    # --------------------------------------------------------

    if action == "completed":
        vm_name = vm_name_for(job_id)
        deleted = delete_runner_vm(vm_name)

        return {"deleted": deleted, "job_id": job_id, "vm": vm_name}

    return {"ignored": True, "action": action}


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
