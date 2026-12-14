variable "nodes_file" {
  type    = string
  default = "../nodes.ovh.json"
}

# The address plan: the fixed private IP of every node slot (network/hosts.ovh.json). OpenStack assigns the MAC.
variable "hosts_file" {
  type    = string
  default = "../network/hosts.ovh.json"
}

variable "region" {
  type        = string
  description = "OS_REGION_NAME of the credentials file (scripts/tofu.sh sets TF_VAR_region)."
}

variable "image_id" {
  type        = string
  description = "Glance ID of the Talos image (scripts/ovh-image.sh prints it)."
}

# The only addresses that may reach the nodes and the load balancer. scripts/lib/ovh-env.sh applies the same rule before tofu runs.
variable "owner_cidrs" {
  type        = list(string)
  description = "The owner's addresses: IPv4 /24 to /32, IPv6 /56 to /128. Never the world."
  validation {
    condition     = length(var.owner_cidrs) > 0
    error_message = "owner_cidrs must hold at least one CIDR."
  }
  validation {
    condition = alltrue([
      for c in var.owner_cidrs :
      can(cidrhost(c, 0)) ? tonumber(split("/", c)[1]) >= (strcontains(c, ":") ? 56 : 24) : false
    ])
    error_message = "Every owner_cidrs entry must be a valid CIDR: IPv4 from /24 to /32, IPv6 from /56 to /128 (never /0)."
  }
}

variable "security_group_enabled" {
  type        = bool
  default     = true
  description = "true: the orrery-private group on every port; false: no group of ours, the ports get the project's default group (scripts/tofu.sh sets it from ORRERY_OVH_SECURITY_GROUP_ENABLED=1|0)."
}

variable "servers_enabled" {
  type        = bool
  default     = true
  description = "false: only the network, the load balancer with its listeners and pools, and the router (make ovh-allowlist-check)."
}

variable "state_passphrase" {
  type      = string
  sensitive = true
}
