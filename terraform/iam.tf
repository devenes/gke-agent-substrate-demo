locals {
  wif_pool_prefix = "principal://iam.googleapis.com/projects/${data.google_project.current.number}/locations/global/workloadIdentityPools/${var.project_id}.svc.id.goog/subject"

  ate_api_server_principal = "${local.wif_pool_prefix}/ns/ate-system/sa/ate-api-server"
  atelet_principal         = "${local.wif_pool_prefix}/ns/ate-system/sa/atelet"
}

# 1. Least-privilege GKE Node Service Account (replaces Compute Engine default SA).
resource "google_service_account" "gke_nodes" {
  account_id   = var.node_gsa_name
  display_name = "GKE Agent Substrate Node SA"
  project      = var.project_id

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "gke_nodes_default" {
  project = var.project_id
  role    = "roles/container.defaultNodeServiceAccount"
  member  = "serviceAccount:${google_service_account.gke_nodes.email}"
}

resource "google_artifact_registry_repository_iam_member" "nodes_image_pull" {
  project    = var.project_id
  location   = google_artifact_registry_repository.images.location
  repository = google_artifact_registry_repository.images.name
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.gke_nodes.email}"
}

# 2. Snapshot Transfer Service Account.
# ate-api-server exchanges credentials for this GSA and downscopes each token
# to the exact actor prefix before handing it to atelet.
# This keeps atelet from holding broad snapshot bucket access (Threat Model T-08/T-36).
resource "google_service_account" "snapshot_transfer" {
  account_id   = var.snapshot_transfer_gsa_name
  display_name = "Agent Substrate Snapshot Transfer SA"
  project      = var.project_id

  depends_on = [google_project_service.apis]
}

resource "google_service_account_iam_member" "apiserver_mint_transfer_tokens" {
  service_account_id = google_service_account.snapshot_transfer.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = local.ate_api_server_principal

  depends_on = [google_container_cluster.workshop]
}

# 3. Snapshot Bucket IAM Grants.
# ate-api-server needs objectAdmin + bucketViewer for tag copies and garbage collection.
# snapshot_transfer GSA needs objectAdmin + bucketViewer so downscoped actor tokens can stream snapshots.
# atelet intentionally receives ZERO roles on this bucket.
resource "google_storage_bucket_iam_member" "apiserver_snapshots_admin" {
  bucket = google_storage_bucket.snapshots.name
  role   = "roles/storage.objectAdmin"
  member = local.ate_api_server_principal

  depends_on = [google_container_cluster.workshop]
}

resource "google_storage_bucket_iam_member" "apiserver_snapshots_viewer" {
  bucket = google_storage_bucket.snapshots.name
  role   = "roles/storage.bucketViewer"
  member = local.ate_api_server_principal

  depends_on = [google_container_cluster.workshop]
}

resource "google_storage_bucket_iam_member" "transfer_snapshots_admin" {
  bucket = google_storage_bucket.snapshots.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.snapshot_transfer.email}"
}

resource "google_storage_bucket_iam_member" "transfer_snapshots_viewer" {
  bucket = google_storage_bucket.snapshots.name
  role   = "roles/storage.bucketViewer"
  member = "serviceAccount:${google_service_account.snapshot_transfer.email}"
}

# 4. Sandbox Assets Bucket & Artifact Registry Grants for atelet.
# atelet pulls container images for actor OCI bundles and reads runtime binaries
# (cloud-hypervisor, virtiofsd, kata kernel/image) from the assets bucket.
resource "google_storage_bucket_iam_member" "atelet_assets_viewer" {
  bucket = google_storage_bucket.sandbox_assets.name
  role   = "roles/storage.objectViewer"
  member = local.atelet_principal

  depends_on = [google_container_cluster.workshop]
}

resource "google_artifact_registry_repository_iam_member" "atelet_image_pull" {
  project    = var.project_id
  location   = google_artifact_registry_repository.images.location
  repository = google_artifact_registry_repository.images.name
  role       = "roles/artifactregistry.reader"
  member     = local.atelet_principal

  depends_on = [google_container_cluster.workshop]
}
