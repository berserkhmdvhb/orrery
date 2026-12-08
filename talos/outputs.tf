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

output "endpoint" {
  value = local.endpoint
}
