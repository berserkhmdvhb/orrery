# 2026-12-14 (scripts hardening, task 10d): resource names moved to NAMING.md N6.2. Remove this file after both environments have applied this (tracked in OPEN.md).

moved {
  from = terraform_data.node_checks
  to   = terraform_data.this
}

moved {
  from = openstack_networking_network_v2.net
  to   = openstack_networking_network_v2.this
}

moved {
  from = openstack_networking_subnet_v2.nodes
  to   = openstack_networking_subnet_v2.this
}

moved {
  from = openstack_networking_router_v2.gw
  to   = openstack_networking_router_v2.this
}

moved {
  from = openstack_networking_router_interface_v2.nodes
  to   = openstack_networking_router_interface_v2.this
}

moved {
  from = openstack_networking_secgroup_v2.private
  to   = openstack_networking_secgroup_v2.this
}

moved {
  from = openstack_networking_secgroup_rule_v2.private
  to   = openstack_networking_secgroup_rule_v2.this
}

moved {
  from = openstack_compute_servergroup_v2.cp
  to   = openstack_compute_servergroup_v2.this
}

moved {
  from = openstack_networking_port_v2.private
  to   = openstack_networking_port_v2.this
}

moved {
  from = openstack_compute_instance_v2.node
  to   = openstack_compute_instance_v2.this
}

moved {
  from = openstack_blockstorage_volume_v3.data
  to   = openstack_blockstorage_volume_v3.this
}

moved {
  from = openstack_compute_volume_attach_v2.data
  to   = openstack_compute_volume_attach_v2.this
}

moved {
  from = openstack_lb_loadbalancer_v2.api
  to   = openstack_lb_loadbalancer_v2.this
}

moved {
  from = openstack_networking_floatingip_v2.api
  to   = openstack_networking_floatingip_v2.this
}

moved {
  from = openstack_lb_listener_v2.api
  to   = openstack_lb_listener_v2.this
}

moved {
  from = openstack_lb_pool_v2.api
  to   = openstack_lb_pool_v2.this
}

moved {
  from = openstack_lb_monitor_v2.api
  to   = openstack_lb_monitor_v2.this
}

moved {
  from = openstack_lb_member_v2.api
  to   = openstack_lb_member_v2.this
}
