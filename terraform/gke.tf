locals {
  # High-density sandbox sysctls from ai-on-gke/substrate-gke.
  # Required so worker nodes running hundreds of concurrent sandboxes do not
  # exhaust COS default ARP neighbor cache (1024) or inotify limits.
  worker_node_sysctls = {
    "net.ipv4.neigh.default.gc_thresh1" = "4096"
    "net.ipv4.neigh.default.gc_thresh2" = "16384"
    "net.ipv4.neigh.default.gc_thresh3" = "32768"
    "fs.inotify.max_user_instances"     = "65536"
    "fs.inotify.max_user_watches"       = "1048576"
  }
}

# 1. GKE Standard Cluster (1.37+, Dataplane V2, Workload Identity, PodCertificate APIs).
resource "google_container_cluster" "workshop" {
  provider = google-beta

  name     = var.cluster_name
  project  = var.project_id
  location = var.zone

  min_master_version = var.gke_version
  # GKE 1.36.4+ supports zero initial default nodes natively, avoiding a
  # throwaway default node pool and keeping cluster creation fast.
  initial_node_count  = 0
  deletion_protection = false

  network           = google_compute_network.vpc.id
  subnetwork        = google_compute_subnetwork.subnet.id
  networking_mode   = "VPC_NATIVE"
  datapath_provider = "ADVANCED_DATAPATH"

  dynamic "private_cluster_config" {
    for_each = var.enable_private_nodes ? [1] : []
    content {
      enable_private_nodes    = true
      enable_private_endpoint = false
      master_ipv4_cidr_block  = var.master_ipv4_cidr_block
    }
  }

  release_channel {
    channel = var.release_channel
  }

  enable_k8s_beta_apis {
    enabled_apis = [
      "certificates.k8s.io/v1beta1/podcertificaterequests",
      "certificates.k8s.io/v1beta1/clustertrustbundles",
    ]
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  ip_allocation_policy {
    cluster_secondary_range_name  = local.pods_range_name
    services_secondary_range_name = local.services_range_name
  }

  addons_config {
    # Disabled by default to match substrate-gke. If you deploy Filestore CSI
    # for Substrate external volumes, use the upstream Substrate overlay instead.
    gcp_filestore_csi_driver_config {
      enabled = false
    }
  }

  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }

  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
    managed_prometheus {
      enabled = true
    }
  }

  depends_on = [
    google_project_service.apis,
    google_compute_subnetwork.subnet,
    google_project_iam_member.gke_nodes_default,
  ]
}

# 2. Isolated System Infrastructure Node Pool.
# Hosts ate-api-server, atecontroller, atenet-router, atenet-egress,
# ate-idp-server, podcertcontroller, and k8s-credential-provider away from untrusted actors.
resource "google_container_node_pool" "system_infra" {
  name       = "ate-system-infra"
  project    = var.project_id
  location   = var.zone
  cluster    = google_container_cluster.workshop.name
  version    = google_container_cluster.workshop.master_version
  node_count = 1

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  dynamic "network_config" {
    for_each = var.enable_private_nodes ? [1] : []
    content {
      enable_private_nodes = true
    }
  }

  lifecycle {
    ignore_changes = [version]
  }

  node_config {
    machine_type    = var.system_machine_type
    disk_size_gb    = 50
    disk_type       = "pd-balanced"
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    labels = {
      "ate.dev/workloadType" = "ate-system-infra"
    }

    taint {
      key    = "ate.dev/workloadType"
      value  = "ate-system-infra"
      effect = "NO_SCHEDULE"
    }
  }
}

# 3. Isolated PostgreSQL Node Pool.
# Hosts the bundled Substrate state database (requests 2 vCPUs).
resource "google_container_node_pool" "postgres" {
  name       = "ate-postgres"
  project    = var.project_id
  location   = var.zone
  cluster    = google_container_cluster.workshop.name
  version    = google_container_cluster.workshop.master_version
  node_count = 1

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  dynamic "network_config" {
    for_each = var.enable_private_nodes ? [1] : []
    content {
      enable_private_nodes = true
    }
  }

  lifecycle {
    ignore_changes = [version]
  }

  node_config {
    machine_type    = var.postgres_machine_type
    disk_size_gb    = 50
    disk_type       = "pd-balanced"
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    labels = {
      "ate.dev/workloadType" = "ate-postgres"
    }

    taint {
      key    = "ate.dev/workloadType"
      value  = "ate-postgres"
      effect = "NO_SCHEDULE"
    }
  }
}

# 4. gVisor Worker Node Pool.
# Key rules enforced here:
# - Uniform x86 machine type (C3/N2, never E2) for gVisor snapshot compatibility.
# - No GKE Sandbox config (Substrate manages its own runsc inside worker pods).
# - No Spot/Preemptible VMs and auto_upgrade disabled to avoid ungraceful actor crashes.
resource "google_container_node_pool" "workers_gvisor" {
  name       = "ate-workers-gvisor"
  project    = var.project_id
  location   = var.zone
  cluster    = google_container_cluster.workshop.name
  version    = google_container_cluster.workshop.master_version
  node_count = var.gvisor_worker_node_count

  management {
    auto_repair  = true
    auto_upgrade = false
  }

  dynamic "network_config" {
    for_each = var.enable_private_nodes ? [1] : []
    content {
      enable_private_nodes = true
    }
  }

  node_config {
    machine_type    = var.gvisor_worker_machine_type
    disk_size_gb    = var.worker_disk_size_gb
    disk_type       = var.worker_disk_type
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    linux_node_config {
      sysctls = local.worker_node_sysctls
    }

    labels = {
      "ate.dev/pool-role" = "worker-gvisor"
      "ate.dev/vm-family" = split("-", var.gvisor_worker_machine_type)[0]
    }
  }
}

# 5. Optional MicroVM Worker Node Pool (Nested Virtualization with /dev/kvm).
# Tainted with ate.dev/sandboxClass=microvm:NoSchedule, which matches the
# built-in toleration added to ateworker-microvm pods by atecontroller.
resource "google_container_node_pool" "workers_microvm" {
  count = var.enable_microvm_pool ? 1 : 0

  name       = "ate-workers-microvm"
  project    = var.project_id
  location   = var.zone
  cluster    = google_container_cluster.workshop.name
  version    = google_container_cluster.workshop.master_version
  node_count = var.microvm_worker_node_count

  management {
    auto_repair  = true
    auto_upgrade = false
  }

  dynamic "network_config" {
    for_each = var.enable_private_nodes ? [1] : []
    content {
      enable_private_nodes = true
    }
  }

  node_config {
    machine_type    = var.microvm_worker_machine_type
    disk_size_gb    = var.worker_disk_size_gb
    disk_type       = var.worker_disk_type
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    advanced_machine_features {
      threads_per_core             = 2
      enable_nested_virtualization = true
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    linux_node_config {
      sysctls = local.worker_node_sysctls
    }

    labels = {
      "ate.dev/pool-role" = "worker-microvm"
      "ate.dev/vm-family" = split("-", var.microvm_worker_machine_type)[0]
    }

    taint {
      key    = "ate.dev/sandboxClass"
      value  = "microvm"
      effect = "NO_SCHEDULE"
    }
  }
}
