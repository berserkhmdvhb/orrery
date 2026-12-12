output "talosconfig" {
  value     = data.talos_client_configuration.this.talos_config
  sensitive = true
}

output "kubeconfig" {
  value     = talos_cluster_kubeconfig.this.kubeconfig_raw
  sensitive = true
}

output "installer_image" {
  value = local.installer_image
}

output "vip" {
  value = var.vip
}

# On ovh the endpoint is the load balancer's floating IP, an owner-only address that is not for logs: sensitive (a conditional is not allowed here).
output "endpoint" {
  value     = local.endpoint
  sensitive = true
}
