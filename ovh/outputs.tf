output "network" {
  value = {
    name     = openstack_networking_network_v2.net.name
    cidr     = local.node_subnet
    pod_cidr = local.pod_cidr
  }
}

# private_mac is the private port's MAC: the talos root selects the private link by it (talos/patches/ovh/network.yaml).
# talos_port is the load balancer listener that reaches the node's Talos API (50001 for the first node by name).
output "nodes" {
  sensitive = true
  value = {
    for name, n in local.servers : name => {
      private_ip     = local.host_by[name].ip
      talos_port     = local.talos_port[name]
      private_mac    = openstack_networking_port_v2.private[name].mac_address
      data_volume_id = openstack_blockstorage_volume_v3.data[name].id
    }
  }
}

output "api_address" {
  sensitive = true
  value     = openstack_networking_floatingip_v2.api.address
}
