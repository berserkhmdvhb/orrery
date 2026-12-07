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
