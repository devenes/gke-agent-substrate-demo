locals {
  snapshot_bucket_name = var.snapshot_bucket_name != "" ? var.snapshot_bucket_name : "${var.project_id}-${var.cluster_name}-snapshots"
  assets_bucket_name   = "${local.snapshot_bucket_name}-assets"
}

# Primary GCS bucket for actor memory, rootfs, and durable volume snapshots.
# Must be regional in the same region as GKE for low-latency restore streaming.
resource "google_storage_bucket" "snapshots" {
  name                        = local.snapshot_bucket_name
  project                     = var.project_id
  location                    = var.region
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.force_destroy_buckets

  labels = {
    workshop  = "gke-agent-substrate"
    component = "actor-snapshots"
    managed   = "terraform"
  }

  lifecycle {
    precondition {
      condition     = length(local.snapshot_bucket_name) <= 63 && length(local.assets_bucket_name) <= 63
      error_message = "Computed GCS bucket names ('${local.snapshot_bucket_name}' and '${local.assets_bucket_name}') must be 63 characters or fewer. Set a shorter snapshot_bucket_name or cluster_name."
    }
  }

  depends_on = [google_project_service.apis]
}

# Separate GCS bucket for staged microVM sandbox runtime assets
# (cloud-hypervisor, virtiofsd, guest kernel, guest rootfs, kata config).
# Kept separate so atelet can read runtime binaries without holding any IAM
# role on the actor snapshot bucket.
resource "google_storage_bucket" "sandbox_assets" {
  name                        = local.assets_bucket_name
  project                     = var.project_id
  location                    = var.region
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.force_destroy_buckets

  labels = {
    workshop  = "gke-agent-substrate"
    component = "sandbox-assets"
    managed   = "terraform"
  }

  depends_on = [google_project_service.apis]
}

# Artifact Registry repository for workshop actor container images.
resource "google_artifact_registry_repository" "images" {
  project       = var.project_id
  location      = var.region
  repository_id = var.artifact_registry_repo
  description   = "Container images for GKE Agent Substrate workshop demos"
  format        = "DOCKER"

  labels = {
    workshop = "gke-agent-substrate"
    managed  = "terraform"
  }

  depends_on = [google_project_service.apis]
}
