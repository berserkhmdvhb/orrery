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
