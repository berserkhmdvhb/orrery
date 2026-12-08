variable "nodes_file" {
  type    = string
  default = "../nodes.json"
}

# The address plan (MAC and IP of every node slot). A nodes file lists only the nodes that exist; their addresses are looked up here by name.
variable "hosts_file" {
  type    = string
  default = "../network/hosts.json"
}

variable "image_path" {
  type        = string
  description = "Local path of the Talos qcow2 (scripts/image.sh prints it)."
}

variable "state_passphrase" {
  type      = string
  sensitive = true
}
