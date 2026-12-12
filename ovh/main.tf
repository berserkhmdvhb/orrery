locals {
  node_subnet = "10.232.0.0/24"
  pod_cidr    = trimspace(file("${path.module}/../pod-cidr"))
  lb_ports    = [6443, 80, 443]
  tags        = ["orrery=lab"]

  hosts      = jsondecode(file(var.hosts_file))
  host_by    = { for h in local.hosts : h.name => h }
  raw_nodes  = jsondecode(file(var.nodes_file))
  node_names = keys(local.raw_nodes)

  # Rule keys are list positions, never the address: a resource address is printed by plans and by `make ovh-firewall`.
  public_rules = merge([
    for i, c in var.owner_cidrs : {
      "${i}-talos" = { cidr = c, protocol = "tcp", port = 50000 }
      "${i}-k8s"   = { cidr = c, protocol = "tcp", port = 6443 }
      "${i}-icmp"  = { cidr = c, protocol = strcontains(c, ":") ? "ipv6-icmp" : "icmp", port = null }
    }
  ]...)
  members = merge([
    for p in local.lb_ports : {
      for n in local.node_names : "${p}-${n}" => { port = p, node = n }
    }
  ]...)
}

resource "terraform_data" "node_checks" {
  lifecycle {
    precondition {
      condition     = alltrue([for n in local.node_names : startswith(n, "orrery-")])
      error_message = "Every node name must start with orrery-."
    }
    precondition {
      condition     = alltrue([for n in local.node_names : contains(keys(local.host_by), n)])
      error_message = "Every node must have an entry in the address plan (${var.hosts_file})."
    }
    precondition {
      condition     = alltrue([for h in local.hosts : cidrcontains(local.node_subnet, h.ip)])
      error_message = "Every IP of the address plan must be inside ${local.node_subnet}."
    }
    precondition {
      condition     = !cidrcontains(local.node_subnet, local.pod_cidr) && !cidrcontains(local.pod_cidr, local.node_subnet)
      error_message = "The Pod CIDR (file pod-cidr) must not overlap ${local.node_subnet}."
    }
  }
}

data "openstack_networking_network_v2" "ext" {
  name     = "Ext-Net"
  external = true
}

# Lookups by name: a name the region lacks fails the plan, and scripts/preflight-ovh.sh names it before that.
data "openstack_networking_qos_policy_v2" "small_router" {
  name = "small_router"
}

data "openstack_lb_flavor_v2" "small" {
  name = "small"
}

resource "openstack_networking_network_v2" "net" {
  name = "orrery-net"
  tags = local.tags
}

resource "openstack_networking_subnet_v2" "nodes" {
  name       = "orrery-nodes"
  network_id = openstack_networking_network_v2.net.id
  cidr       = local.node_subnet
  ip_version = 4
  # DHCP hands out only .100-.200: the node addresses (.11-.13) are fixed on their ports.
  enable_dhcp = true
  allocation_pool {
    start = "10.232.0.100"
    end   = "10.232.0.200"
  }
  tags = local.tags
}

resource "openstack_networking_router_v2" "gw" {
  name                   = "orrery-gw"
  external_network_id    = data.openstack_networking_network_v2.ext.id
  external_qos_policy_id = data.openstack_networking_qos_policy_v2.small_router.id
  tags                   = local.tags
}

resource "openstack_networking_router_interface_v2" "nodes" {
  router_id = openstack_networking_router_v2.gw.id
  subnet_id = openstack_networking_subnet_v2.nodes.id
}

resource "openstack_networking_secgroup_v2" "public" {
  name        = "orrery-public"
  description = "Owner addresses only: Talos API, Kubernetes API, ICMP"
  tags        = local.tags
}

# Neutron's default egress rules stay: the nodes pull images and need DNS and NTP.
resource "openstack_networking_secgroup_rule_v2" "public" {
  for_each          = local.public_rules
  security_group_id = openstack_networking_secgroup_v2.public.id
  direction         = "ingress"
  ethertype         = strcontains(each.value.cidr, ":") ? "IPv6" : "IPv4"
  protocol          = each.value.protocol
  port_range_min    = each.value.port
  port_range_max    = each.value.port
  remote_ip_prefix  = each.value.cidr
}

resource "openstack_networking_secgroup_v2" "private" {
  name        = "orrery-private"
  description = "All traffic inside the node subnet and from the Pod CIDR"
  tags        = local.tags
}

resource "openstack_networking_secgroup_rule_v2" "private" {
  for_each          = toset([local.node_subnet, local.pod_cidr])
  security_group_id = openstack_networking_secgroup_v2.private.id
  direction         = "ingress"
  ethertype         = "IPv4"
  remote_ip_prefix  = each.value
}

resource "openstack_compute_servergroup_v2" "cp" {
  name     = "orrery-cp"
  policies = ["anti-affinity"]
}

resource "openstack_networking_port_v2" "private" {
  for_each           = local.raw_nodes
  name               = "${each.key}-private"
  network_id         = openstack_networking_network_v2.net.id
  security_group_ids = [openstack_networking_secgroup_v2.private.id]
  tags               = local.tags
  fixed_ip {
    subnet_id  = openstack_networking_subnet_v2.nodes.id
    ip_address = local.host_by[each.key].ip
  }
  # Pod traffic leaves a node with the Pod's address: the port must let it.
  allowed_address_pairs {
    ip_address = local.pod_cidr
  }
}

resource "openstack_networking_port_v2" "public" {
  for_each           = local.raw_nodes
  name               = "${each.key}-public"
  network_id         = data.openstack_networking_network_v2.ext.id
  security_group_ids = [openstack_networking_secgroup_v2.public.id]
  tags               = local.tags
}

resource "openstack_compute_instance_v2" "node" {
  for_each    = local.raw_nodes
  name        = each.key
  flavor_name = "b3-16"
  image_id    = var.image_id
  tags        = local.tags
  network {
    port = openstack_networking_port_v2.private[each.key].id
  }
  network {
    port = openstack_networking_port_v2.public[each.key].id
  }
  scheduler_hints {
    group = openstack_compute_servergroup_v2.cp.id
  }
  lifecycle {
    # The image is only for the first boot; upgrades go through talosctl (as machines/ ignores the base volume).
    ignore_changes = [image_id]
  }
}

resource "openstack_blockstorage_volume_v3" "data" {
  for_each = local.raw_nodes
  name     = "${each.key}-data"
  size     = each.value.data_disk_gib
  # Classic (decision 6A), named so a region's default type cannot change it.
  volume_type = "classic"
  metadata    = { orrery = "lab" }
}

resource "openstack_compute_volume_attach_v2" "data" {
  for_each    = local.raw_nodes
  instance_id = openstack_compute_instance_v2.node[each.key].id
  volume_id   = openstack_blockstorage_volume_v3.data[each.key].id
}

resource "openstack_lb_loadbalancer_v2" "api" {
  name          = "orrery-api"
  vip_subnet_id = openstack_networking_subnet_v2.nodes.id
  flavor_id     = data.openstack_lb_flavor_v2.small.flavor_id
  tags          = local.tags
}

resource "openstack_networking_floatingip_v2" "api" {
  pool    = "Ext-Net"
  port_id = openstack_lb_loadbalancer_v2.api.vip_port_id
  # Neutron refuses a floating IP on a port whose subnet no router connects to Ext-Net.
  depends_on = [openstack_networking_router_interface_v2.nodes]
  tags       = local.tags
}

resource "openstack_lb_listener_v2" "api" {
  for_each        = { for p in local.lb_ports : tostring(p) => p }
  name            = "orrery-api-${each.key}"
  loadbalancer_id = openstack_lb_loadbalancer_v2.api.id
  protocol        = "TCP"
  protocol_port   = each.value
  allowed_cidrs   = var.owner_cidrs
}

resource "openstack_lb_pool_v2" "api" {
  for_each    = openstack_lb_listener_v2.api
  name        = "orrery-api-${each.key}"
  listener_id = each.value.id
  protocol    = "TCP"
  lb_method   = "ROUND_ROBIN"
}

resource "openstack_lb_monitor_v2" "api" {
  for_each    = openstack_lb_pool_v2.api
  name        = "orrery-api-${each.key}"
  pool_id     = each.value.id
  type        = "TCP"
  delay       = 5
  timeout     = 3
  max_retries = 3
}

resource "openstack_lb_member_v2" "api" {
  for_each      = local.members
  name          = "orrery-api-${each.key}"
  pool_id       = openstack_lb_pool_v2.api[tostring(each.value.port)].id
  address       = local.host_by[each.value.node].ip
  protocol_port = each.value.port
  subnet_id     = openstack_networking_subnet_v2.nodes.id
}
