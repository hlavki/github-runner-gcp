# Local deployment (this machine)

This controller runs **locally on this box**, not on Cloud Run. The Terraform /
Cloud Run / Cloud Build path in the repo is unused. Set up and verified
end-to-end on 2026-08-13 (webhook received → Spot VM created → job ran → VM
deleted).

## Architecture

```
GitHub (hlavki/fadebox)
  workflow_job webhook
        │ HTTPS
        ▼
https://github-runner-01.fadebox.dev/github/webhook
  HAProxy (/opt/fillbot/reverse-proxy) — SNI passthrough → TLS frontend
  127.0.0.1:19443 → backend 192.168.10.125:8180
        │ HTTP
        ▼
Controller (Flask/gunicorn, systemd user service, port 8180)
        │ Application Default Credentials
        ▼
GCP project fadebox-dev, zone europe-west3-a
  ephemeral Spot VM "github-runner-<job id>" (e2-standard-2, 30 GB)
  → registers via JIT config, runs one job, controller deletes it on
    workflow_job.completed
```

Jobs opt in with `runs-on: [self-hosted, linux, x64, gcp]` — the `gcp` label is
what the controller reacts to. (The repo also has a permanent local runner
`docker-runner-01` with label `docker`; unrelated to this setup.)

## Configuration

- `/opt/github-runner-gcp/.env.local` — all runtime config, **gitignored, never
  commit**. Contains the fine-grained GitHub PAT and the webhook secret.
  Template: `.env.local.example`.
- `STARTUP_SCRIPT_PATH` points at `runner/startup.sh` (the default relative
  path in `main.py` is wrong when running from the repo root).
- Python venv: `/opt/github-runner-gcp/.venv` (Flask, gunicorn,
  google-cloud-compute, requests).
- GCP auth: user ADC in `~/.config/gcloud/`. The gcloud CLI lives at
  `~/google-cloud-sdk/bin` (not on PATH) and has **no** CLI login — only ADC
  exists, which is why the Python reaper below replaces `reap-orphans.sh`.
- GitHub PAT permissions: repo-scoped, **only** "Administration / self-hosted
  runners: read+write". It cannot push files or manage webhooks via API — the
  webhook was added manually in the GitHub UI.

## systemd (user units, linger enabled)

Units live in `~/.config/systemd/user/`; lingering is on
(`loginctl enable-linger`) so everything survives logout and reboot.
Reference copies are kept in [`systemd/`](systemd/) in this repo — after
editing them there, copy to `~/.config/systemd/user/` and run
`systemctl --user daemon-reload`.

| Unit | Purpose |
|---|---|
| `github-runner-controller.service` | Runs `scripts/run-local.sh` (gunicorn on 8180), `Restart=always` |
| `github-runner-reaper.timer` | Every 30 min (`OnBootSec=10min`) |
| `github-runner-reaper.service` | Oneshot: `scripts/reap-orphans.py fadebox-dev europe-west3-a`, deletes runner VMs older than 1 h (`MAX_AGE_MINUTES=60`) |

Day-to-day commands:

```bash
journalctl --user -u github-runner-controller -f    # tail controller logs
systemctl --user restart github-runner-controller   # after editing .env.local
systemctl --user status github-runner-controller
systemctl --user list-timers github-runner-reaper.timer
journalctl --user -u github-runner-reaper           # reaper history
```

Health checks:

```bash
curl -s http://127.0.0.1:8180/                      # {"status": "ok"}
curl -s https://github-runner-01.fadebox.dev/       # same, through HAProxy
```

## HAProxy / TLS

Config: `/opt/fillbot/reverse-proxy/haproxy/haproxy.cfg` — edit by hand, apply
with `./reload.sh` in that directory. Do **not** use the Data Plane API to edit
config; it only watches/persists certs. The cert for
`github-runner-01.fadebox.dev` is issued and renewed automatically by HAProxy's
native ACME (Let's Encrypt). DNS resolves via the `*.fadebox.dev` wildcard
CNAME to calculon.fillbot.app.

Relevant pieces (follows the repo's standard add-a-domain pattern):
crt-store entry → `https_in` SNI ACL → `be_github_runner_tls` (tcp, to
127.0.0.1:19443) → `fe_github_runner_https` (TLS termination, accept-proxy) →
`be_github_runner` (http, to 192.168.10.125:8180).

## Ports

Controller listens on **8180**. Port 8080 is taken by Zigbee2MQTT — this box
hosts many services, so always check `ss -tlnp` before binding anything new.

## Step-by-step: setting this up from scratch

How to reproduce this deployment on a fresh machine.

### 1. Prerequisites

- Linux host with Python 3.12+, outbound internet, and a way to expose one
  HTTPS endpoint publicly (reverse proxy + DNS name).
- A GCP project with billing enabled.
- Admin access to the GitHub repository the runners will serve.

### 2. Clone and install

```bash
git clone <this repo> /opt/github-runner-gcp
cd /opt/github-runner-gcp
python3 -m venv .venv
.venv/bin/pip install -r controller/requirements.txt
```

### 3. GCP auth and API

```bash
# install the gcloud CLI if missing, then:
gcloud auth application-default login   # tick ALL consent checkboxes
gcloud auth application-default set-quota-project <PROJECT_ID>
gcloud services enable compute.googleapis.com --project <PROJECT_ID>
```

Only Application Default Credentials are needed — the controller and reaper
use the Python client, not the gcloud CLI.

### 4. GitHub PAT

Create a **fine-grained** PAT scoped to the target repository with a single
permission: *Administration → Self-hosted runners: Read and write*.

### 5. Configure

```bash
cp .env.local.example .env.local
openssl rand -hex 32          # use as WEBHOOK_SECRET
```

Fill in `.env.local`: project, zone, owner/repo, PAT, webhook secret. Pick a
free `PORT` (`ss -tlnp` first!) and set `STARTUP_SCRIPT_PATH` to the absolute
path of `runner/startup.sh`.

### 6. Smoke-test locally

```bash
scripts/run-local.sh &
curl -s http://127.0.0.1:<PORT>/     # expect {"status": "ok"}
kill %1
```

### 7. Expose it publicly

Route `https://<your-domain>/` to `<host>:<PORT>` through your reverse proxy
with a valid TLS cert. (On this box: HAProxy config in
`/opt/fillbot/reverse-proxy`, see the HAProxy section above.)

### 8. Add the GitHub webhook

Repo → *Settings → Webhooks → Add webhook* (needs the web UI unless your PAT
has Webhooks permission):

- Payload URL: `https://<your-domain>/github/webhook`
- Content type: `application/json`
- Secret: the `WEBHOOK_SECRET` value
- Events: *Let me select individual events* → **Workflow jobs** only

The ping GitHub sends on save should show a green check.

### 9. Install the systemd units

```bash
cp systemd/*.service systemd/*.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now github-runner-controller.service github-runner-reaper.timer
loginctl enable-linger        # start at boot without login
```

Adjust paths/project/zone inside the unit files if they differ from this
machine.

### 10. Test end-to-end

Add a workflow with `runs-on: [self-hosted, linux, x64, gcp]` (see
`.github/workflows/test-runner.yml`), trigger it, and watch:

```bash
journalctl --user -u github-runner-controller -f
```

Expect: webhook received → VM created → job succeeds in GitHub → VM deleted.
Verify the zone is empty afterwards:
`gcloud compute instances list --project <PROJECT_ID>`.

## Security notes

- The webhook endpoint is public and constantly probed by internet scanners;
  every request without a valid HMAC signature (`X-Hub-Signature-256`) is
  rejected, so the webhook secret is the real credential — treat it like one.
  Rotate with `openssl rand -hex 32`, then update both `.env.local` (restart
  the service) and the webhook settings in the GitHub repo.
- Runner VMs are created with **no service account** — a compromised job can't
  touch GCP.
- VM names are derived from the job id, so duplicate webhook deliveries hit a
  409 and are ignored.
