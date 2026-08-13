terraform {
  required_version = ">= 1.7.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

locals {
  name = "github-runner"

  controller_image = coalesce(
    var.controller_image,
    "${var.region}-docker.pkg.dev/${var.project_id}/github-runner/controller:latest",
  )
}

# ------------------------------------------------------------
# APIs
# ------------------------------------------------------------

resource "google_project_service" "compute" {
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "run" {
  service            = "run.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "artifactregistry" {
  service            = "artifactregistry.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "secretmanager" {
  service            = "secretmanager.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "cloudbuild" {
  service            = "cloudbuild.googleapis.com"
  disable_on_destroy = false
}

# ------------------------------------------------------------
# Artifact Registry
#
# This must exist before the controller image can be pushed,
# which is why deploy.sh targets it in a first apply.
# ------------------------------------------------------------

resource "google_artifact_registry_repository" "runner" {
  location      = var.region
  repository_id = "github-runner"
  description   = "GitHub Actions runner controller"
  format        = "DOCKER"

  depends_on = [google_project_service.artifactregistry]
}

# ------------------------------------------------------------
# Cloud Run service account
# ------------------------------------------------------------

resource "google_service_account" "controller" {
  account_id   = "github-runner-controller"
  display_name = "GitHub runner controller"
}

# ------------------------------------------------------------
# Secrets
# ------------------------------------------------------------

resource "google_secret_manager_secret" "github_pat" {
  secret_id = "github-runner-pat"

  replication {
    auto {}
  }

  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "github_pat" {
  secret      = google_secret_manager_secret.github_pat.id
  secret_data = var.github_pat
}

resource "google_secret_manager_secret_iam_member" "github_pat" {
  secret_id = google_secret_manager_secret.github_pat.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.controller.email}"
}

resource "google_secret_manager_secret" "webhook_secret" {
  secret_id = "github-runner-webhook-secret"

  replication {
    auto {}
  }

  depends_on = [google_project_service.secretmanager]
}

resource "google_secret_manager_secret_version" "webhook_secret" {
  secret      = google_secret_manager_secret.webhook_secret.id
  secret_data = var.github_webhook_secret
}

resource "google_secret_manager_secret_iam_member" "webhook_secret" {
  secret_id = google_secret_manager_secret.webhook_secret.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.controller.email}"
}

# ------------------------------------------------------------
# Custom IAM role for creating/deleting runner VMs
#
# Deliberately narrower than roles/compute.admin: the controller
# only ever creates and deletes runner instances.
# ------------------------------------------------------------

resource "google_project_iam_custom_role" "runner_controller" {
  role_id     = "githubRunnerController"
  title       = "GitHub Runner Controller"
  description = "Create and delete GitHub Actions runner VMs"

  permissions = [
    "compute.instances.create",
    "compute.instances.delete",
    "compute.instances.get",
    "compute.instances.list",
    "compute.instances.setMetadata",
    "compute.instances.setLabels",
    "compute.zones.get",
    "compute.zoneOperations.get",
    "compute.zoneOperations.list",
    "compute.machineTypes.get",
    "compute.subnetworks.use",
    "compute.subnetworks.useExternalIp",
    "compute.disks.create",
    "compute.disks.use",
    "compute.images.get",
    "compute.images.useReadOnly",
  ]
}

resource "google_project_iam_member" "controller_compute" {
  project = var.project_id
  role    = google_project_iam_custom_role.runner_controller.name
  member  = "serviceAccount:${google_service_account.controller.email}"
}

# ------------------------------------------------------------
# Cloud Run
# ------------------------------------------------------------

resource "google_cloud_run_v2_service" "controller" {
  name     = local.name
  location = var.region

  deletion_protection = false

  template {
    service_account = google_service_account.controller.email

    scaling {
      min_instance_count = 0
      max_instance_count = 3
    }

    containers {
      image = local.controller_image

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }

      env {
        name  = "GCP_PROJECT"
        value = var.project_id
      }

      env {
        name  = "GCP_ZONE"
        value = var.zone
      }

      env {
        name  = "GITHUB_OWNER"
        value = var.github_owner
      }

      env {
        name  = "GITHUB_REPO"
        value = var.github_repo
      }

      env {
        name  = "MACHINE_TYPE"
        value = var.machine_type
      }

      env {
        name  = "DISK_SIZE_GB"
        value = tostring(var.disk_size_gb)
      }

      env {
        name  = "RUNNER_IMAGE"
        value = var.runner_image
      }

      env {
        name  = "RUNNER_VERSION"
        value = var.runner_version
      }

      env {
        name  = "RUNNER_LABEL"
        value = var.runner_label
      }

      env {
        name  = "RUNNER_MAX_LIFETIME_SECONDS"
        value = tostring(var.runner_max_lifetime_seconds)
      }

      env {
        name = "WEBHOOK_SECRET"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.webhook_secret.secret_id
            version = "latest"
          }
        }
      }

      env {
        name = "GITHUB_PAT"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.github_pat.secret_id
            version = "latest"
          }
        }
      }
    }
  }

  depends_on = [
    google_project_service.run,
    google_secret_manager_secret_iam_member.github_pat,
    google_secret_manager_secret_iam_member.webhook_secret,
    google_project_iam_member.controller_compute,
  ]
}

# ------------------------------------------------------------
# Allow GitHub to invoke Cloud Run
#
# The endpoint is public because GitHub cannot present a Google
# identity token. Authenticity is enforced by the HMAC signature
# check in the controller, so keep the webhook secret strong.
# ------------------------------------------------------------

resource "google_cloud_run_v2_service_iam_member" "public" {
  name     = google_cloud_run_v2_service.controller.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "allUsers"
}
