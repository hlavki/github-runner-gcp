variable "project_id" {
  type        = string
  description = "GCP project ID."
}

variable "region" {
  type        = string
  description = "Region for Cloud Run and Artifact Registry."
  default     = "europe-west3"
}

variable "zone" {
  type        = string
  description = "Zone in which runner Spot VMs are created."
  default     = "europe-west3-a"
}

variable "github_owner" {
  type        = string
  description = "GitHub user or organisation that owns the repository."
}

variable "github_repo" {
  type        = string
  description = "Repository name (without owner)."
}

variable "github_webhook_secret" {
  type        = string
  description = "Shared secret configured on the GitHub webhook."
  sensitive   = true
}

variable "github_pat" {
  type        = string
  description = <<-EOT
    Fine-grained PAT with repository permission
    Administration -> Self-hosted runners: Read and write.
    Used only by Cloud Run; it is never passed to the runner VM.
  EOT
  sensitive   = true
}

variable "machine_type" {
  type        = string
  description = "Machine type for runner VMs."
  default     = "e2-standard-2"
}

variable "disk_size_gb" {
  type        = number
  description = "Boot disk size for runner VMs."
  default     = 30
}

variable "runner_image" {
  type        = string
  description = "Source image for runner VMs. Replace with a custom pre-baked image to cut startup latency."
  default     = "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64"
}

variable "runner_version" {
  type        = string
  description = "Pin the actions/runner version (e.g. 2.323.0). Empty means resolve the latest release at boot."
  default     = ""
}

variable "runner_label" {
  type        = string
  description = "Job label that triggers provisioning. Must match the workflow's runs-on."
  default     = "gcp"
}

variable "runner_max_lifetime_seconds" {
  type        = number
  description = "Hard cap on how long the runner process may live before the VM shuts itself down."
  default     = 21600
}

variable "controller_image" {
  type        = string
  description = "Full image reference for the Cloud Run controller. Defaults to the Artifact Registry path used by deploy.sh."
  default     = ""
}
