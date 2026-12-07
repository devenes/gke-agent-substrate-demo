variable "project_id" {
  description = "Google Cloud project ID where GKE Agent Substrate infrastructure is created."
  type        = string
}

variable "region" {
  description = "GCP region for VPC subnetworks, Cloud NAT, GCS buckets, and Artifact Registry."
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "Single GCP zone for the GKE Standard cluster and its node pools."
  type        = string
  default     = "us-central1-a"
}

variable "cluster_name" {
  description = "Name of the GKE Standard cluster."
  type        = string
  default     = "gke-agent-substrate-workshop"
}

variable "gke_version" {
  description = "Minimum Kubernetes version for GKE control plane and node pools. Agent Substrate requires GKE 1.37 or newer for PodCertificateRequest and ClusterTrustBundle APIs."
  type        = string
  default     = "1.37"
}

variable "release_channel" {
  description = "GKE release channel (RAPID, REGULAR, or STABLE). EXTENDED is not allowed because Agent Substrate enables Kubernetes beta APIs."
  type        = string
  default     = "RAPID"

  validation {
    condition     = contains(["RAPID", "REGULAR", "STABLE"], var.release_channel)
    error_message = "release_channel must be RAPID, REGULAR, or STABLE."
  }
}

variable "snapshot_bucket_name" {
  description = "Globally unique GCS bucket name for actor snapshots. Leave empty to default to <project_id>-<cluster_name>-snapshots."
  type        = string
  default     = ""
}

variable "artifact_registry_repo" {
  description = "Artifact Registry Docker repository name for workshop agent images."
  type        = string
  default     = "ate-workshop-images"
}

variable "node_gsa_name" {
  description = "Account ID for the least-privilege GKE node service account."
  type        = string
  default     = "ate-gke-node"
}

variable "snapshot_transfer_gsa_name" {
  description = "Account ID for the Google service account used to mint per-actor downscoped GCS snapshot tokens."
  type        = string
  default     = "ate-snapshot-transfer"
}

variable "system_machine_type" {
  description = "Machine type for the isolated ate-system-infra node pool."
  type        = string
  default     = "e2-standard-4"
}

variable "postgres_machine_type" {
  description = "Machine type for the isolated ate-postgres node pool. Bundled PostgreSQL requests 2 CPUs, so use at least 4 vCPUs."
  type        = string
  default     = "e2-standard-4"
}

variable "gvisor_worker_machine_type" {
  description = "Machine type for the gVisor worker node pool. Do not use E2 because mixed CPU architectures break gVisor snapshots."
  type        = string
  default     = "c3-standard-4"

  validation {
    condition     = !startswith(lower(var.gvisor_worker_machine_type), "e2-")
    error_message = "gvisor_worker_machine_type must use a uniform x86 machine family (for example c3-standard-4 or n2-standard-4), never E2."
  }
}

variable "gvisor_worker_node_count" {
  description = "Number of nodes in the gVisor worker node pool."
  type        = number
  default     = 2
}

variable "enable_microvm_pool" {
  description = "Create a dedicated nested-virtualization node pool with /dev/kvm for Cloud Hypervisor microVM workers (Lab 8)."
  type        = bool
  default     = true
}

variable "microvm_worker_machine_type" {
  description = "x86 machine type supporting nested virtualization for microVM workers (for example c3-standard-4, n2-standard-4, or c4-standard-4)."
  type        = string
  default     = "c3-standard-4"

  validation {
    condition     = !startswith(lower(var.microvm_worker_machine_type), "e2-")
    error_message = "microvm_worker_machine_type must support nested virtualization (for example c3-standard-4, n2-standard-4, or c4-standard-4), never E2."
  }
}

variable "microvm_worker_node_count" {
  description = "Number of nodes in the microVM worker node pool when enable_microvm_pool is true."
  type        = number
  default     = 1
}

variable "worker_disk_size_gb" {
  description = "Boot disk size in GiB for worker nodes. Holds node-local sandbox asset caches and snapshot staging."
  type        = number
  default     = 100
}

variable "worker_disk_type" {
  description = "Boot disk type for worker nodes (hyperdisk-balanced for C3/C4 or pd-balanced for N2)."
  type        = string
  default     = "hyperdisk-balanced"
}

variable "node_subnet_cidr" {
  description = "Primary CIDR range for GKE cluster nodes."
  type        = string
  default     = "10.10.0.0/20"
}

variable "pods_subnet_cidr" {
  description = "Secondary CIDR range for GKE pods."
  type        = string
  default     = "10.20.0.0/16"
}

variable "services_subnet_cidr" {
  description = "Secondary CIDR range for GKE services."
  type        = string
  default     = "10.30.0.0/20"
}

variable "enable_private_nodes" {
  description = "Provision GKE nodes with internal IP addresses only and route outbound internet egress through Cloud NAT. Control plane endpoint remains reachable from developer workstations."
  type        = bool
  default     = true
}

variable "master_ipv4_cidr_block" {
  description = "Private /28 CIDR block reserved for the GKE control plane when enable_private_nodes is true."
  type        = string
  default     = "172.16.0.0/28"
}

variable "force_destroy_buckets" {
  description = "Allow terraform destroy to delete non-empty snapshot and asset buckets. Set true only for disposable workshop projects."
  type        = bool
  default     = false
}
