output "service_url" {
  description = "Base URL of the Cloud Run controller."
  value       = google_cloud_run_v2_service.controller.uri
}

output "webhook_url" {
  description = "Paste this into GitHub: Settings -> Webhooks -> Payload URL."
  value       = "${google_cloud_run_v2_service.controller.uri}/github/webhook"
}

output "artifact_registry" {
  description = "Artifact Registry repository holding the controller image."
  value       = google_artifact_registry_repository.runner.name
}

output "controller_image" {
  description = "Image reference the Cloud Run service expects."
  value       = local.controller_image
}

output "controller_service_account" {
  description = "Service account used by the Cloud Run controller."
  value       = google_service_account.controller.email
}
