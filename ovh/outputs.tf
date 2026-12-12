output "network" {
  value = {
    name     = openstack_networking_network_v2.net.name
    cidr     = local.node_subnet
    pod_cidr = local.pod_cidr
  }
}

# data_volume_id is the Cinder ID of the data volume: Task 4 matches the Talos disk from it after the live `get disks`.
output "nodes" {
  sensitive = true
  value = {
    for name, n in local.raw_nodes : name => {
      private_ip     = local.host_by[name].ip
      public_ip      = [for ip in openstack_networking_port_v2.public[name].all_fixed_ips : ip if !strcontains(ip, ":")][0]
      data_volume_id = openstack_blockstorage_volume_v3.data[name].id
    }
  }
}

output "api_address" {
  sensitive = true
  value     = openstack_networking_floatingip_v2.api.address
}
