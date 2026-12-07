output "nodes" {
  value = local.nodes
}

output "network" {
  value = local.network
}

output "object_names" {
  value = concat(
    [local.network.name, local.pool_name, local.base_name],
    [for name in local.node_names : "${name}-disk"],
    local.node_names,
  )
}

output "libvirt_uri" {
  value = local.libvirt_uri
}
