locals {
  node_subnet = "10.232.0.0/24"
  pod_cidr    = trimspace(file("${path.module}/../pod-cidr"))
  lb_ports    = [6443, 80, 443]
  tags        = ["orrery=lab"]

  hosts      = jsondecode(file(var.hosts_file))
  host_by    = { for h in local.hosts : h.name => h }
  raw_nodes  = jsondecode(file(var.nodes_file))
  node_names = keys(local.raw_nodes)

  # Servers and what hangs on them: with_servers=false (make ovh-allowlist-check) leaves only the network and the load balancer.
  servers = var.with_servers ? local.raw_nodes : {}

  # Talos is reached through one load balancer listener per node: 50001 for the first node in sorted name order, then 50002 and 50003.
  talos_port = { for i, n in sort(local.node_names) : n => 50001 + i }
  members = var.with_servers ? merge(
    {
      for pair in setproduct(local.lb_ports, local.node_names) : "${pair[0]}-${pair[1]}" => { port = pair[0], node = pair[1], target = pair[0] }
    },
    {
      for n, p in local.talos_port : "${p}-${n}" => { port = p, node = n, target = 50000 }
    }
  ) : {}
  listener_ports = concat(local.lb_ports, values(local.talos_port))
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

# Lookups by name: a name the region lacks fails the plan, and scripts/ovh-preflight.sh names it before that.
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
  # OVHcloud's resolver: the nodes have no Ext-Net port, so no DHCP from there.
  dns_nameservers = ["213.186.33.99"]
  allocation_pool {
    start = "10.232.0.100"
    end   = "10.232.0.200"
  }
  tags = local.tags
}

# No external_qos_policy_id: OVHcloud refuses an explicit QoS policy on create (403 PolicyNotAuthorized,
# https://github.com/ovh/public-cloud-roadmap/issues/1237) and applies small_router (size S) by default.
# The check below reads it back.
resource "openstack_networking_router_v2" "gw" {
  name                = "orrery-gw"
  external_network_id = data.openstack_networking_network_v2.ext.id
  tags                = local.tags
}

# A check warns and never fails an apply: the size is OVHcloud's default, so we verify it, not force it.
check "gateway_is_small" {
  assert {
    condition     = openstack_networking_router_v2.gw.external_qos_policy_id == data.openstack_networking_qos_policy_v2.small_router.id
    error_message = "The gateway orrery-gw did not get OVHcloud's default size S (small_router). Look as in docs/operations/troubleshooting.md, \"OVH: 403 PolicyNotAuthorized when creating the router orrery-gw\"."
  }
}

resource "openstack_networking_router_interface_v2" "nodes" {
  router_id = openstack_networking_router_v2.gw.id
  subnet_id = openstack_networking_subnet_v2.nodes.id
}

# var.private_security_group=false (ORRERY_OVH_SECURITY_GROUP_ENABLED=0): no group of ours, and the ports get the project's default one.
# Neutron's default egress rules stay: the nodes pull images and need DNS and NTP.
resource "openstack_networking_secgroup_v2" "private" {
  count       = var.private_security_group ? 1 : 0
  name        = "orrery-private"
  description = "All traffic inside the node subnet and from the Pod CIDR"
  tags        = local.tags
}

resource "openstack_networking_secgroup_rule_v2" "private" {
  for_each          = var.private_security_group ? toset([local.node_subnet, local.pod_cidr]) : toset([])
  security_group_id = openstack_networking_secgroup_v2.private[0].id
  direction         = "ingress"
  ethertype         = "IPv4"
  remote_ip_prefix  = each.value
}

resource "openstack_compute_servergroup_v2" "cp" {
  count    = var.with_servers ? 1 : 0
  name     = "orrery-cp"
  policies = ["anti-affinity"]
}

resource "openstack_networking_port_v2" "private" {
  for_each           = local.servers
  name               = "${each.key}-private"
  network_id         = openstack_networking_network_v2.net.id
  security_group_ids = var.private_security_group ? [openstack_networking_secgroup_v2.private[0].id] : null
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

resource "openstack_compute_instance_v2" "node" {
  for_each    = local.servers
  name        = each.key
  flavor_name = "b3-16"
  image_id    = var.image_id
  tags        = local.tags
  network {
    port = openstack_networking_port_v2.private[each.key].id
  }
  scheduler_hints {
    group = openstack_compute_servergroup_v2.cp[0].id
  }
  lifecycle {
    # The image is only for the first boot; upgrades go through talosctl (as machines/ ignores the base volume).
    ignore_changes = [image_id]
  }
}

resource "openstack_blockstorage_volume_v3" "data" {
  for_each = local.servers
  name     = "${each.key}-data"
  size     = each.value.data_disk_gib
  # Classic (decision 6A), named so a region's default type cannot change it.
  volume_type = "classic"
  metadata    = { orrery = "lab" }
}

resource "openstack_compute_volume_attach_v2" "data" {
  for_each    = local.servers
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
  for_each        = { for p in local.listener_ports : tostring(p) => p }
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
  protocol_port = each.value.target
  subnet_id     = openstack_networking_subnet_v2.nodes.id
}
