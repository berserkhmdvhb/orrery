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
# node IPs and orrery-pool. tests/topology.bats checks all four. The API is reached at https://<vip>:6443; talosctl never uses it.
variable "vip" {
  type    = string
  default = "10.231.0.10"
}
