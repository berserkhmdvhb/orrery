variable "nodes_file" {
  type    = string
  default = "../nodes.json"
}

variable "state_passphrase" {
  type      = string
  sensitive = true
}

# false leaves the cluster without a network, for the by-hand Cilium install (records/addons-cilium.md, Part A).
variable "cilium_inline" {
  type    = bool
  default = true
}

# The shared address of the control planes (Talos's virtual IP): inside node_subnet (machines/main.tf), outside the DHCP range, the
# node IPs and orrery-pool, and numerically above every node IP with room for 16 more nodes (Cilium picks the lowest address as a
# node's fallback address, cilium v1.20.5 pkg/datapath/tables/node_address.go:661-703, so a VIP below a node IP would become that
# node's address while it holds the VIP). tests/topology.bats checks all five. The API is reached at https://<vip>:6443; talosctl never uses it.
variable "vip" {
  type    = string
  default = "10.231.0.39"
}

# The directory of talos-version, kubernetes-version (and image.sha256): empty means ../image. `make up UPGRADE_START=1` sets it
# (ORRERY_PINS_DIR, through scripts/tofu.sh) to image/upgrade-start, the older pins the upgrade exercise starts from.
variable "pins_dir" {
  type    = string
  default = ""
}

# The environment (ORRERY_ENV, through scripts/tofu.sh as TF_VAR_env). Each one below differs by environment; the defaults are the laptop's.
variable "env" {
  type    = string
  default = "laptop"
  validation {
    condition     = contains(["laptop", "ovh"], var.env)
    error_message = "env must be laptop or ovh."
  }
}

# The address plan: a JSON list of {name, ip}.
variable "hosts_file" {
  type    = string
  default = "../network/hosts.json"
}

# A JSON list of talosconfig endpoints; empty means the control plane IPs of the hosts file.
variable "endpoints_file" {
  type    = string
  default = ""
}

# null: the environment's default (laptop /dev/vda, ovh /dev/sda; talos/main.tf).
variable "install_disk" {
  type    = string
  default = null
}

# The match expression of the UserVolumeConfig disk selector (Longhorn's disk). `!system_disk` keeps the install disk out of reach.
# null: the environment's default (laptop: /dev/vdb; ovh: the one disk of data_disk_gib that is not the system disk; talos/main.tf).
variable "data_disk_match" {
  type    = string
  default = null
}
