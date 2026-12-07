variable "nodes_file" {
  type    = string
  default = "../nodes.json"
}

variable "image_path" {
  type        = string
  description = "Local path of the Talos qcow2 (scripts/image.sh prints it)."
}

variable "state_passphrase" {
  type      = string
  sensitive = true
}
