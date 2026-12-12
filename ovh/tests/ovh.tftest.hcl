# OVHcloud gives the router its default policy; the mock gives the router the data source's id, so the check passes.
mock_provider "openstack" {
  mock_data "openstack_networking_qos_policy_v2" {
    defaults = { id = "mock-small-router-policy" }
  }
  mock_resource "openstack_networking_router_v2" {
    defaults = { external_qos_policy_id = "mock-small-router-policy" }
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
    condition     = jsonencode(openstack_compute_servergroup_v2.cp[0].policies) == jsonencode(["anti-affinity"]) && openstack_compute_servergroup_v2.cp[0].name == "orrery-cp"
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

run "listeners_are_the_owner_only" {
  command = plan

  assert {
    condition     = toset([for l in openstack_lb_listener_v2.api : l.protocol_port]) == toset([6443, 80, 443, 50001, 50002, 50003]) && length(openstack_lb_listener_v2.api) == 6
    error_message = "the listener ports must be exactly 6443, 80, 443, 50001, 50002 and 50003"
  }
  assert {
    condition     = alltrue([for l in openstack_lb_listener_v2.api : jsonencode(l.allowed_cidrs) == jsonencode(var.owner_cidrs) && l.protocol == "TCP"])
    error_message = "every listener must be TCP with allowed_cidrs equal to owner_cidrs"
  }
  assert {
    condition     = length(openstack_lb_pool_v2.api) == 6 && length(openstack_lb_monitor_v2.api) == 6 && length(openstack_lb_member_v2.api) == 12
    error_message = "six pools with a monitor each: the three nodes in the 6443, 80 and 443 pools, one node in each Talos pool"
  }
  assert {
    condition     = alltrue([for m in openstack_lb_monitor_v2.api : m.type == "TCP"])
    error_message = "the health monitors must be TCP"
  }
}

run "each_talos_listener_has_one_member_the_right_node_on_50000" {
  command = plan

  assert {
    condition = alltrue([
      for i, n in ["orrery-ovh-cp1", "orrery-ovh-cp2", "orrery-ovh-cp3"] :
      openstack_lb_member_v2.api["${50001 + i}-${n}"].address == "10.232.0.1${i + 1}" && openstack_lb_member_v2.api["${50001 + i}-${n}"].protocol_port == 50000
    ])
    error_message = "orrery-ovh-cp1..3 must sit behind 50001..3, on their private IP, port 50000"
  }
  assert {
    condition     = length([for k, m in openstack_lb_member_v2.api : k if m.protocol_port == 50000]) == 3
    error_message = "exactly three members on 50000, one per Talos pool"
  }
}

run "no_world_open_ingress" {
  command = plan

  assert {
    condition     = alltrue([for r in values(openstack_networking_secgroup_rule_v2.private) : r.remote_ip_prefix != "0.0.0.0/0" && r.remote_ip_prefix != "::/0"])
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
    condition     = openstack_networking_router_v2.gw.name == "orrery-gw"
    error_message = "router orrery-gw (the configuration sets no QoS policy: tests/ovh-root.bats; the gateway_is_small check reads OVHcloud's back)"
  }
  assert {
    condition     = openstack_lb_loadbalancer_v2.api.name == "orrery-api" && openstack_networking_network_v2.net.name == "orrery-net"
    error_message = "load balancer orrery-api on network orrery-net"
  }
}

# The check fires when OVHcloud gives the gateway another size: here the router comes back with a policy that is not small_router.
run "gateway_is_small_fires_for_another_size" {
  command = plan

  override_resource {
    target = openstack_networking_router_v2.gw
    values = { external_qos_policy_id = "mock-large-router-policy" }
  }

  expect_failures = [check.gateway_is_small]
}

run "outputs_hide_addresses" {
  command = plan

  assert {
    condition     = jsonencode(keys(output.nodes)) == jsonencode(["orrery-ovh-cp1", "orrery-ovh-cp2", "orrery-ovh-cp3"])
    error_message = "nodes is a map of the three names"
  }
  assert {
    condition     = alltrue([for n in output.nodes : startswith(n.private_ip, "10.232.0.") && n.data_volume_id != "" && n.private_mac != "" && !contains(keys(n), "public_ip")])
    error_message = "each node carries private_ip, private_mac, talos_port and data_volume_id, and no public_ip"
  }
  assert {
    condition     = [for k in sort(keys(output.nodes)) : output.nodes[k].talos_port] == [50001, 50002, 50003]
    error_message = "talos_port is 50001.. in sorted node-name order"
  }
}

run "apply_for_the_change_test" {
  command = apply
}

# A changed owner_cidrs must reach only the listeners: everything else keeps the identity it has in state.
run "changed_owner_cidrs_touch_only_listeners" {
  command = plan

  variables {
    owner_cidrs = ["203.0.113.99/32"]
  }

  assert {
    condition = alltrue([
      openstack_compute_instance_v2.node["orrery-ovh-cp1"].id != "",
      openstack_networking_port_v2.private["orrery-ovh-cp1"].id != "",
      openstack_networking_secgroup_v2.private[0].id != "",
      openstack_blockstorage_volume_v3.data["orrery-ovh-cp1"].id != "",
      openstack_lb_loadbalancer_v2.api.id != "",
      openstack_lb_pool_v2.api["6443"].id != "",
      openstack_networking_router_v2.gw.id != "",
      openstack_networking_floatingip_v2.api.id != "",
    ])
    error_message = "a changed owner_cidrs must not replace servers, ports, the group, volumes, the load balancer, its pools, the router or the floating IP"
  }
  # The only resource type that reads owner_cidrs is the listener: no security group rule carries an address.
  assert {
    condition     = alltrue([for l in openstack_lb_listener_v2.api : jsonencode(l.allowed_cidrs) == jsonencode(["203.0.113.99/32"])]) && alltrue([for r in openstack_networking_secgroup_rule_v2.private : contains(["10.232.0.0/24", "10.231.128.0/17"], r.remote_ip_prefix)])
    error_message = "only the listeners take the new owner_cidrs; the security group rules stay the node subnet and the Pod CIDR"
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

run "no_ext_net_port_and_one_network_block_per_server" {
  command = plan

  assert {
    condition     = length(openstack_networking_port_v2.private) == 3
    error_message = "one port per node, on orrery-net; no Ext-Net port"
  }
  assert {
    condition     = alltrue([for s in openstack_compute_instance_v2.node : length(s.network) == 1])
    error_message = "every server must have exactly one network block"
  }
}

run "the_switch_on_puts_orrery_private_on_every_port" {
  command = plan

  assert {
    condition     = length(openstack_networking_secgroup_v2.private) == 1 && length(openstack_networking_secgroup_rule_v2.private) == 2
    error_message = "orrery-private and its two rules"
  }
  assert {
    condition     = alltrue([for p in openstack_networking_port_v2.private : length(p.security_group_ids) == 1])
    error_message = "orrery-private must be on every port"
  }
}

run "the_switch_off_makes_no_security_group_and_sets_none_on_ports" {
  command = plan

  variables {
    private_security_group = false
  }

  assert {
    condition     = length(openstack_networking_secgroup_v2.private) == 0 && length(openstack_networking_secgroup_rule_v2.private) == 0
    error_message = "no security group resources with the switch off"
  }
  assert {
    condition     = alltrue([for p in openstack_networking_port_v2.private : p.security_group_ids == null])
    error_message = "the ports must not set security_group_ids, so Neutron gives them the project's default group"
  }
  assert {
    condition     = length(openstack_compute_instance_v2.node) == 3 && length(openstack_lb_listener_v2.api) == 6
    error_message = "the rest stays"
  }
}

run "the_subnet_uses_the_ovhcloud_resolver" {
  command = plan

  assert {
    condition     = jsonencode(openstack_networking_subnet_v2.nodes.dns_nameservers) == jsonencode(["213.186.33.99"])
    error_message = "dns_nameservers must be OVHcloud's resolver 213.186.33.99"
  }
}

run "no_output_holds_a_public_ip" {
  command = plan

  assert {
    condition     = !strcontains(jsonencode(output.nodes), "public_ip") && !strcontains(jsonencode(output.network), "public")
    error_message = "no output may carry a public_ip"
  }
}

run "without_servers_only_the_network_and_the_listeners_remain" {
  command = plan

  variables {
    with_servers = false
  }

  assert {
    condition = alltrue([
      length(openstack_compute_instance_v2.node) == 0,
      length(openstack_networking_port_v2.private) == 0,
      length(openstack_blockstorage_volume_v3.data) == 0,
      length(openstack_compute_volume_attach_v2.data) == 0,
      length(openstack_compute_servergroup_v2.cp) == 0,
      length(openstack_lb_member_v2.api) == 0,
    ])
    error_message = "with_servers=false must make no server group, port, server, volume, attachment or member"
  }
  assert {
    condition     = length(openstack_lb_listener_v2.api) == 6 && alltrue([for l in openstack_lb_listener_v2.api : jsonencode(l.allowed_cidrs) == jsonencode(var.owner_cidrs)])
    error_message = "the listeners must still carry the allow-list"
  }
  assert {
    condition     = length(openstack_lb_pool_v2.api) == 6 && length(openstack_lb_monitor_v2.api) == 6 && openstack_networking_router_interface_v2.nodes.router_id != null && openstack_networking_floatingip_v2.api.pool == "Ext-Net"
    error_message = "the pools, monitors, router interface and floating IP stay"
  }
  assert {
    condition     = length(output.nodes) == 0
    error_message = "no nodes output without servers"
  }
}
