output "project_id" {
  description = "GCP project ID."
  value       = var.project_id
}

output "project_number" {
  description = "GCP numeric project number used in Workload Identity Federation principals."
  value       = data.google_project.current.number
}

output "region" {
  description = "GCP region."
  value       = var.region
}

output "zone" {
  description = "GCP zone where the GKE cluster runs."
  value       = var.zone
}

output "cluster_name" {
  description = "GKE Standard cluster name."
  value       = google_container_cluster.workshop.name
}

output "snapshot_bucket_name" {
  description = "GCS bucket storing actor memory, rootfs, and durable volume snapshots."
  value       = google_storage_bucket.snapshots.name
}

output "assets_bucket_name" {
  description = "GCS bucket storing staged microVM sandbox runtime binaries."
  value       = google_storage_bucket.sandbox_assets.name
}

output "snapshot_location" {
  description = "SNAPSHOT_LOCATION value expected by ate-setup."
  value       = "gs://${google_storage_bucket.snapshots.name}/"
}

output "snapshot_transfer_gsa_name" {
  description = "Short account ID for SNAPSHOT_TRANSFER_GSA_NAME."
  value       = google_service_account.snapshot_transfer.account_id
}

output "snapshot_transfer_gsa_email" {
  description = "Full email of the snapshot transfer Google service account."
  value       = google_service_account.snapshot_transfer.email
}

output "node_gsa_email" {
  description = "Least-privilege GKE node service account email."
  value       = google_service_account.gke_nodes.email
}

output "artifact_registry_url" {
  description = "Docker image repository path for workshop demo images."
  value       = "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.images.repository_id}"
}

output "kubeconfig_command" {
  description = "Command to configure kubectl for the workshop cluster."
  value       = "gcloud container clusters get-credentials ${google_container_cluster.workshop.name} --zone ${var.zone} --project ${var.project_id}"
}

output "substrate_env_exports" {
  description = "Shell exports bridging Layer 1 (Terraform) to Layer 2 (ate-setup)."
  value       = <<-EOT
    export PROJECT_ID="${var.project_id}"
    export PROJECT_NUMBER="${data.google_project.current.number}"
    export REGION="${var.region}"
    export CLUSTER_LOCATION="${var.zone}"
    export CLUSTER_NAME="${google_container_cluster.workshop.name}"
    export BUCKET_NAME="${google_storage_bucket.snapshots.name}"
    export SNAPSHOT_LOCATION="gs://${google_storage_bucket.snapshots.name}/"
    export SNAPSHOT_TRANSFER_GSA_NAME="${google_service_account.snapshot_transfer.account_id}"
    export IMAGE_REGISTRY="${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.images.repository_id}"
    export ATE_INSTALL_CORDON_SYSTEM_INFRA_COMPONENTS="true"
  EOT
}
