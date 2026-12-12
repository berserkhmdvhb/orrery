mock_provider "openstack" {
  mock_resource "openstack_networking_port_v2" {
    defaults = {
      all_fixed_ips = ["203.0.113.10", "2001:db8::10"]
    }
  }
}

variables {
  state_passphrase = "tftest-only-not-a-secret"
  region           = "GRA11"
  image_id         = "11111111-2222-3333-4444-555555555555"
  owner_cidrs      = ["192.0.2.7/32", "198.51.100.0/24", "2001:db8:1::/64"]
}

run "three_servers_one_anti_affinity_group" {
  command = plan

  assert {
    condition     = length(openstack_compute_instance_v2.node) == 3 && join(",", sort(keys(openstack_compute_instance_v2.node))) == "orrery-ovh-cp1,orrery-ovh-cp2,orrery-ovh-cp3"
    error_message = "expected the three servers orrery-ovh-cp1..3"
  }
  assert {
    condition     = alltrue([for s in openstack_compute_instance_v2.node : s.flavor_name == "b3-16" && s.image_id == var.image_id])
    error_message = "every server must be flavor b3-16 and boot var.image_id"
  }
  assert {
    condition     = jsonencode(openstack_compute_servergroup_v2.cp.policies) == jsonencode(["anti-affinity"]) && openstack_compute_servergroup_v2.cp.name == "orrery-cp"
    error_message = "one anti-affinity server group orrery-cp"
  }
  assert {
    condition     = alltrue([for s in openstack_compute_instance_v2.node : length(s.scheduler_hints) == 1])
    error_message = "every server must carry the group as its scheduler hint"
  }
}

run "private_ips_from_the_address_plan" {
  command = plan

  assert {
    condition     = [for k in sort(keys(openstack_networking_port_v2.private)) : one(openstack_networking_port_v2.private[k].fixed_ip).ip_address] == ["10.232.0.11", "10.232.0.12", "10.232.0.13"]
    error_message = "the private ports must hold 10.232.0.11-13"
  }
  assert {
    condition     = alltrue([for p in openstack_networking_port_v2.private : toset([for a in p.allowed_address_pairs : a.ip_address]) == toset([output.network.pod_cidr])])
    error_message = "the private ports must allow the Pod CIDR as an address pair"
  }
  assert {
    condition     = openstack_networking_subnet_v2.nodes.cidr == "10.232.0.0/24" && one(openstack_networking_subnet_v2.nodes.allocation_pool).start == "10.232.0.100" && one(openstack_networking_subnet_v2.nodes.allocation_pool).end == "10.232.0.200"
    error_message = "subnet 10.232.0.0/24 with the pool .100-.200"
  }
}

run "pod_cidr_does_not_overlap_the_node_subnet" {
  command = plan

  assert {
    condition     = output.network.pod_cidr == "10.231.128.0/17" && !cidrcontains("10.232.0.0/24", output.network.pod_cidr) && !cidrcontains(output.network.pod_cidr, "10.232.0.0/24")
    error_message = "the Pod CIDR (file pod-cidr) must not overlap 10.232.0.0/24"
  }
}

run "public_rules_are_the_owner_only" {
  command = plan

  assert {
    condition     = alltrue([for r in openstack_networking_secgroup_rule_v2.public : contains(var.owner_cidrs, r.remote_ip_prefix) && r.direction == "ingress"])
    error_message = "every orrery-public rule must be ingress with a remote_ip_prefix from owner_cidrs"
  }
  assert {
    condition     = toset([for r in openstack_networking_secgroup_rule_v2.public : r.port_range_min if r.protocol == "tcp"]) == toset([50000, 6443]) && toset([for r in openstack_networking_secgroup_rule_v2.public : r.port_range_max if r.protocol == "tcp"]) == toset([50000, 6443])
    error_message = "public inbound TCP ports must be exactly 50000 and 6443"
  }
  assert {
    condition     = toset([for r in openstack_networking_secgroup_rule_v2.public : r.protocol]) == toset(["tcp", "icmp", "ipv6-icmp"])
    error_message = "the public protocols must be tcp and ICMP only"
  }
  assert {
    condition     = length(openstack_networking_secgroup_rule_v2.public) == length(var.owner_cidrs) * 3
    error_message = "one rule per owner CIDR for 50000, 6443 and ICMP"
  }
}

run "listeners_are_the_owner_only" {
  command = plan

  assert {
    condition     = toset([for l in openstack_lb_listener_v2.api : l.protocol_port]) == toset([6443, 80, 443])
    error_message = "the listener ports must be exactly 6443, 80 and 443"
  }
  assert {
    condition     = alltrue([for l in openstack_lb_listener_v2.api : jsonencode(l.allowed_cidrs) == jsonencode(var.owner_cidrs) && l.protocol == "TCP"])
    error_message = "every listener must be TCP with allowed_cidrs equal to owner_cidrs"
  }
  assert {
    condition     = length(openstack_lb_pool_v2.api) == 3 && length(openstack_lb_monitor_v2.api) == 3 && length(openstack_lb_member_v2.api) == 9
    error_message = "three pools with a monitor each, and the three nodes in every pool"
  }
  assert {
    condition     = alltrue([for m in openstack_lb_monitor_v2.api : m.type == "TCP"])
    error_message = "the health monitors must be TCP"
  }
}

run "no_world_open_ingress" {
  command = plan

  assert {
    condition     = alltrue([for r in concat(values(openstack_networking_secgroup_rule_v2.public), values(openstack_networking_secgroup_rule_v2.private)) : r.remote_ip_prefix != "0.0.0.0/0" && r.remote_ip_prefix != "::/0"])
    error_message = "no ingress rule may name 0.0.0.0/0 or ::/0"
  }
  assert {
    condition     = alltrue([for l in openstack_lb_listener_v2.api : !contains(l.allowed_cidrs, "0.0.0.0/0") && !contains(l.allowed_cidrs, "::/0")])
    error_message = "no listener may allow 0.0.0.0/0 or ::/0"
  }
  assert {
    condition     = toset([for r in openstack_networking_secgroup_rule_v2.private : r.remote_ip_prefix]) == toset(["10.232.0.0/24", "10.231.128.0/17"])
    error_message = "orrery-private admits only the node subnet and the Pod CIDR"
  }
}

run "volumes_are_20_gb" {
  command = plan

  assert {
    condition     = length(openstack_blockstorage_volume_v3.data) == 3 && alltrue([for v in openstack_blockstorage_volume_v3.data : v.size == 20])
    error_message = "one 20 GB volume per server"
  }
  assert {
    condition     = alltrue([for v in openstack_blockstorage_volume_v3.data : v.volume_type == "classic"])
    error_message = "the volumes must be of type classic"
  }
  assert {
    condition     = length(openstack_compute_volume_attach_v2.data) == 3
    error_message = "every volume must be attached"
  }
}

run "router_and_names" {
  command = plan

  assert {
    condition     = openstack_networking_router_v2.gw.name == "orrery-gw" && openstack_networking_router_v2.gw.external_qos_policy_id != null
    error_message = "router orrery-gw with a QoS policy on its gateway"
  }
  assert {
    condition     = openstack_lb_loadbalancer_v2.api.name == "orrery-api" && openstack_networking_network_v2.net.name == "orrery-net"
    error_message = "load balancer orrery-api on network orrery-net"
  }
}

run "outputs_hide_addresses" {
  command = plan

  assert {
    condition     = jsonencode(keys(output.nodes)) == jsonencode(["orrery-ovh-cp1", "orrery-ovh-cp2", "orrery-ovh-cp3"])
    error_message = "nodes is a map of the three names"
  }
  assert {
    condition     = alltrue([for n in output.nodes : n.public_ip == "203.0.113.10" && startswith(n.private_ip, "10.232.0.") && n.data_volume_id != "" && n.private_mac != ""])
    error_message = "each node carries private_ip, an IPv4 public_ip, private_mac and data_volume_id"
  }
}

run "apply_for_the_change_test" {
  command = apply
}

# A changed owner_cidrs must reach only the public rules and the listeners: everything else keeps the identity it has in state.
run "changed_owner_cidrs_touch_only_rules_and_listeners" {
  command = plan

  variables {
    owner_cidrs = ["203.0.113.99/32"]
  }

  assert {
    condition = alltrue([
      openstack_compute_instance_v2.node["orrery-ovh-cp1"].id != "",
      openstack_networking_port_v2.public["orrery-ovh-cp1"].id != "",
      openstack_networking_port_v2.private["orrery-ovh-cp1"].id != "",
      openstack_networking_secgroup_v2.public.id != "",
      openstack_networking_secgroup_v2.private.id != "",
      openstack_blockstorage_volume_v3.data["orrery-ovh-cp1"].id != "",
      openstack_lb_loadbalancer_v2.api.id != "",
      openstack_lb_pool_v2.api["6443"].id != "",
      openstack_networking_router_v2.gw.id != "",
      openstack_networking_floatingip_v2.api.id != "",
    ])
    error_message = "a changed owner_cidrs must not replace servers, ports, groups, volumes, the load balancer, its pools, the router or the floating IP"
  }
}

run "an_empty_owner_list_is_refused" {
  command = plan

  variables {
    owner_cidrs = []
  }

  expect_failures = [var.owner_cidrs]
}

run "the_world_is_refused" {
  command = plan

  variables {
    owner_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.owner_cidrs]
}

run "ipv6_world_is_refused" {
  command = plan

  variables {
    owner_cidrs = ["::/0"]
  }

  expect_failures = [var.owner_cidrs]
}

run "a_broad_ipv4_block_is_refused" {
  command = plan

  variables {
    owner_cidrs = ["10.0.0.0/16"]
  }

  expect_failures = [var.owner_cidrs]
}

run "a_malformed_entry_is_refused" {
  command = plan

  variables {
    owner_cidrs = ["not-a-cidr"]
  }

  expect_failures = [var.owner_cidrs]
}
