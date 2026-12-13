variable "nodes_file" {
  type    = string
  default = "../nodes.json"
}

# The address plan (MAC and IP of every node slot). A nodes file lists only the nodes that exist; their addresses are looked up here by name.
variable "hosts_file" {
  type    = string
  default = "../network/hosts.json"
}

variable "image_file" {
  type        = string
  description = "Local path of the Talos qcow2 (scripts/image.sh prints it)."
}

variable "state_passphrase" {
  type      = string
  sensitive = true
}

# The directory of talos-version, kubernetes-version (and image.sha256): empty means ../image. `make up UPGRADE_START=1` sets it
# (ORRERY_PINS_DIR, through scripts/tofu.sh) to image/upgrade-start, the older pins the upgrade exercise starts from.
variable "pins_dir" {
  type    = string
  default = ""
}
