output "nodes" {
  value = local.nodes
}

output "network" {
  value = local.network
}

output "object_names" {
  value = concat(
    [libvirt_network.this.name, libvirt_pool.this.name, libvirt_volume.base.name],
    [for v in libvirt_volume.node : v.name],
    [for v in libvirt_volume.data : v.name],
    [for d in libvirt_domain.this : d.name],
  )
}

output "libvirt_uri" {
  value = local.libvirt_uri
}
