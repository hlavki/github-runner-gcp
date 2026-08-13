# Installation — local controller, step by step

How to stand up this deployment on a fresh machine: the controller runs
locally under systemd and provisions ephemeral GitHub Actions runners on GCP
Spot VMs. See [README.md](README.md) for the architecture.

## 1. Prerequisites

- Linux host with Python 3.12+, outbound internet, and a way to expose one
  HTTPS endpoint publicly (reverse proxy + DNS name).
- A GCP project with billing enabled.
- Admin access to the GitHub repository the runners will serve.

## 2. Clone and install

```bash
git clone <this repo> /opt/github-runner-gcp
cd /opt/github-runner-gcp
python3 -m venv .venv
.venv/bin/pip install -r controller/requirements.txt
```

## 3. GCP auth and API

```bash
# install the gcloud CLI if missing, then:
gcloud auth application-default login   # tick ALL consent checkboxes
gcloud auth application-default set-quota-project <PROJECT_ID>
gcloud services enable compute.googleapis.com --project <PROJECT_ID>
```

Only Application Default Credentials are needed — the controller and reaper
use the Python client, not the gcloud CLI.

## 4. GitHub PAT

Create a **fine-grained** PAT scoped to the target repository with a single
permission: *Administration → Self-hosted runners: Read and write*.

## 5. Configure

```bash
cp .env.local.example .env.local
openssl rand -hex 32          # use as WEBHOOK_SECRET
```

Fill in `.env.local`: project, zone, owner/repo, PAT, webhook secret. Pick a
free `PORT` (`ss -tlnp` first!) and set `STARTUP_SCRIPT_PATH` to the absolute
path of `runner/startup.sh`.

## 6. Smoke-test locally

```bash
scripts/run-local.sh &
curl -s http://127.0.0.1:<PORT>/     # expect {"status": "ok"}
kill %1
```

## 7. Expose it publicly

Route `https://<your-domain>/` to `<host>:<PORT>` through your reverse proxy
with a valid TLS cert.

## 8. Add the GitHub webhook

Repo → *Settings → Webhooks → Add webhook* (needs the web UI unless your PAT
has Webhooks permission):

- Payload URL: `https://<your-domain>/github/webhook`
- Content type: `application/json`
- Secret: the `WEBHOOK_SECRET` value
- Events: *Let me select individual events* → **Workflow jobs** only

The ping GitHub sends on save should show a green check.

## 9. Install the systemd units

```bash
cp systemd/*.service systemd/*.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now github-runner-controller.service github-runner-reaper.timer
loginctl enable-linger        # start at boot without login
```

Adjust paths/project/zone inside the unit files if they differ from this
machine.

## 10. Test end-to-end

Add a workflow with `runs-on: [self-hosted, linux, x64, gcp]` (see
`.github/workflows/test-runner.yml`), trigger it, and watch:

```bash
journalctl --user -u github-runner-controller -f
```

Expect: webhook received → VM created → job succeeds in GitHub → VM deleted.
Verify the zone is empty afterwards:
`gcloud compute instances list --project <PROJECT_ID>`.

## Day-to-day operations

```bash
journalctl --user -u github-runner-controller -f    # tail controller logs
systemctl --user restart github-runner-controller   # after editing .env.local or runner/startup.sh
systemctl --user status github-runner-controller
systemctl --user list-timers github-runner-reaper.timer
journalctl --user -u github-runner-reaper           # reaper history
```

The unit files in `systemd/` are the reference copies — after editing them,
copy to `~/.config/systemd/user/` and run `systemctl --user daemon-reload`.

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
- The reaper deletes runner VMs older than `MAX_AGE_MINUTES` (set in
  `systemd/github-runner-reaper.service`) regardless of whether a job is still
  running — keep it above your longest expected job duration.
