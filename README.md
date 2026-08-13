# github-gcp-runner

Ephemeral, self-hosted GitHub Actions runners on GCP Spot VMs.

> **Note:** on this machine the controller runs locally under systemd, not on
> Cloud Run — see [LOCAL-DEPLOYMENT.md](LOCAL-DEPLOYMENT.md).

```
GitHub repository
      │  workflow_job webhook
      ▼
Cloud Run (min instances 0)
      │  ├── verify HMAC signature
      │  ├── create JIT runner config
      │  └── create Spot VM
      ▼
GCP Spot VM (no service account)
      │  Ubuntu + Docker + actions/runner --jitconfig
      ▼
one job, then the controller deletes the VM
```

No Kubernetes, no ARC, no always-on controller. Cost is Spot VM time
plus a rounding error for Cloud Run, Secret Manager and Artifact
Registry.

## Layout

```
github-gcp-runner/
├── terraform/                 APIs, IAM, secrets, Artifact Registry, Cloud Run
├── controller/                Flask webhook receiver, containerised
├── runner/startup.sh          What each Spot VM runs on boot
├── scripts/                   deploy, redeploy, orphan reaper, local test
├── .github/workflows/         Sample workflow that targets the runner
└── cloudbuild.yaml
```

## Prerequisites

- A GCP project with billing enabled
- `gcloud`, `terraform` >= 1.7, and optionally Docker
- A fine-grained GitHub PAT scoped to the one repository, with
  **Repository permissions → Administration → Self-hosted runners:
  Read and write**. That permission is what the `generate-jitconfig`
  endpoint requires.

## Deploy

```bash
gcloud auth login
gcloud auth application-default login
gcloud config set project YOUR_PROJECT

cp terraform/terraform.tfvars.example terraform/terraform.tfvars
# fill in project_id, github_owner, github_repo, github_pat,
# and a strong github_webhook_secret (openssl rand -hex 32)

./scripts/deploy.sh
```

`deploy.sh` applies the Artifact Registry repository first, pushes the
controller image, then applies everything else — Cloud Run will not
start without an image to pull, and the registry does not exist until
Terraform creates it.

Then in the repository: **Settings → Webhooks → Add webhook**

| Field | Value |
|---|---|
| Payload URL | `terraform output -raw webhook_url` |
| Content type | `application/json` |
| Secret | same as `github_webhook_secret` |
| Events | Let me select individual events → **Workflow jobs** |

Copy `.github/workflows/test-runner.yml` into the repository and push.
A VM named `github-runner-<job id>` should appear in Compute Engine,
run the job, and disappear.

## How a job gets a runner

The workflow opts in through the `gcp` label:

```yaml
runs-on:
  - self-hosted
  - linux
  - x64
  - gcp
```

The controller ignores any `workflow_job` without it, so GitHub-hosted
jobs in the same repository are unaffected. Change the label with the
`runner_label` variable if `gcp` collides with something.

## Design notes

**The PAT never leaves Cloud Run.** The VM receives only an
`encoded_jit_config`, which is single-use — GitHub deregisters the
runner as soon as its one job finishes.

**The VM has no GCP service account.** A self-hosted runner executes
repository-controlled code, so assume the job can run anything. Deletion
is handled by the controller on `workflow_job.completed`, not by the VM
deleting itself. The VM also powers itself off when the runner exits, so
a lost webhook leaves a stopped instance rather than a running one.

**The custom IAM role is deliberately narrow** — create, delete, get and
list instances, and the disk/image/subnet permissions those imply.
Nothing close to `roles/compute.admin`. If you later attach a service
account to runner VMs, the controller will additionally need
`iam.serviceAccountUser`.

**Idempotency.** VM names derive from the GitHub job id, so a duplicate
webhook delivery hits `409 Already Exists` and is treated as "already
provisioned". For anything bigger than a personal repo, store
`X-GitHub-Delivery` in Firestore instead.

**Spot preemption.** `instance_termination_action = DELETE` means a
preempted VM is removed rather than left stopped. The job fails; keep
workflows retryable and never put persistent state on a runner.

**The webhook endpoint is public** (`allUsers` can invoke it) because
GitHub cannot present a Google ID token. The HMAC check in
`verify_signature` is the only thing standing between the internet and
your VM quota, so treat `github_webhook_secret` as a real credential.

## Changes from the design in the transcript

Five things were adjusted while turning the sketch into runnable code:

1. **`startup-script` is now actually attached to the instance.** The
   original built the script string but never added it to the metadata
   items, so the VM would have booted and sat idle.
2. **The runner no longer runs as root.** `run.sh` refuses to start as
   root without `RUNNER_ALLOW_RUNASROOT`, and GCE startup scripts run as
   root. The script now creates a `runner` user, adds it to the `docker`
   group, and drops privileges via `runuser`.
3. **The controller no longer blocks on `operation.result()`.** GitHub
   gives a webhook about 10 seconds; instance insert regularly takes
   longer. Creation is now fire-and-forget.
4. **`X-GitHub-Api-Version` is `2022-11-28`,** the published value.
5. **Deploy order is fixed** via `scripts/deploy.sh` (see above).

Also added: `409`/`404` handling, a `ping` event response, a hard
lifetime cap on the runner process, `block-project-ssh-keys`, optional
runner-version pinning to avoid an unauthenticated GitHub API call on
every boot, and `scripts/reap-orphans.sh`.

## Next steps worth taking

- **Bake a custom image** with Docker, git, jq and the runner
  pre-installed. The current script spends 30–90 seconds on `apt-get`
  before the job starts. Point `runner_image` at it afterwards.
- **Size up, not down.** For Maven/Gradle plus Docker builds,
  `e2-standard-4` finishing in half the time costs roughly the same as
  `e2-standard-2`, and CI feels much faster.
- **Remote BuildKit cache** in Artifact Registry. Because runners are
  ephemeral, the local Docker layer cache dies with every job — this
  usually saves more than shrinking the VM does.
- **Firestore-backed delivery deduplication** if more than one person is
  pushing to the repository.
