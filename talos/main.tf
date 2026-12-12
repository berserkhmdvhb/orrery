locals {
  cluster_name       = "orrery"
  pins_dir           = var.pins_dir != "" ? var.pins_dir : "${path.module}/../image"
  talos_version      = trimspace(file("${local.pins_dir}/talos-version"))
  kubernetes_version = trimspace(file("${local.pins_dir}/kubernetes-version"))
  schematic_id       = trimspace(file("${path.module}/../image/schematic.id"))
  installer_image    = "factory.talos.dev/installer/${local.schematic_id}:${local.talos_version}"

  # The nodes file lists the nodes that exist; their IPs come from the address plan (network/hosts.json), by name.
  host_ip   = { for h in jsondecode(file(var.hosts_file)) : h.name => h.ip }
  nodes     = { for k, n in jsondecode(file(var.nodes_file)) : k => merge(n, { ip = local.host_ip[k] }) }
  cp_names  = sort([for k, n in local.nodes : k if n.role == "controlplane"])
  bootstrap = local.nodes[local.cp_names[0]].ip
  cp_ips    = [for k in local.cp_names : local.nodes[k].ip]
  endpoint  = "https://${var.vip}:6443"
  # The talosconfig endpoints: the control plane IPs, or the ones in endpoints_file (a JSON list) when it is set.
  endpoints = var.endpoints_file != "" ? jsondecode(file(var.endpoints_file)) : local.cp_ips

  pod_cidr = trimspace(file("${path.module}/../pod-cidr"))

  common_patch = templatefile("${path.module}/patches/common.yaml", {
    install_disk    = var.install_disk
    installer_image = local.installer_image
    data_disk_match = var.data_disk_match
  })

  # The Cilium render (Gateway API CRDs, then Cilium) goes in a v1.14 KubeInlineManifestConfig document.
  cilium_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KubeInlineManifestConfig"
    name       = "cilium"
    manifest   = file("${path.module}/manifests/cilium.yaml")
  })
}

# By-hand step 2: talosctl gen secrets.
resource "talos_machine_secrets" "this" {
  talos_version = local.talos_version

  # `make talos-secrets-import` (scripts/certs.sh) imports the bundle after a CA rotation. The provider's ImportState (v0.12.0,
  # pkg/talos/talos_machine_secrets_resource.go) sets talos_version to "v1.3", so the next plan would update this resource in place, and
  # the framework would mark the computed machine_secrets and client_configuration unknown. The secrets are generated once and never
  # regenerated, so the version contract has no later effect: the difference is ignored.
  lifecycle {
    ignore_changes = [talos_version]
  }
}

# By-hand step 3: talosctl gen config (one controlplane and one worker config).
data "talos_machine_configuration" "controlplane" {
  cluster_name       = local.cluster_name
  cluster_endpoint   = local.endpoint
  machine_type       = "controlplane"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = local.talos_version
  kubernetes_version = local.kubernetes_version
  config_patches = concat(
    [local.common_patch, templatefile("${path.module}/patches/controlplane.yaml", { pod_cidr = local.pod_cidr, vip = var.vip })],
    var.cilium_inline ? [local.cilium_patch] : [],
    [file("${path.module}/patches/logging.yaml"), file("${path.module}/patches/kubelet.yaml")],
  )
}

data "talos_machine_configuration" "worker" {
  cluster_name       = local.cluster_name
  cluster_endpoint   = local.endpoint
  machine_type       = "worker"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  talos_version      = local.talos_version
  kubernetes_version = local.kubernetes_version
  config_patches = [
    local.common_patch,
    file("${path.module}/patches/worker.yaml"),
    file("${path.module}/patches/logging.yaml"),
    file("${path.module}/patches/kubelet.yaml"),
  ]
}

# By-hand steps 4 and 5: the hostname patch, then talosctl apply-config --insecure on each node.
resource "talos_machine_configuration_apply" "node" {
  for_each = local.nodes

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = each.value.role == "controlplane" ? data.talos_machine_configuration.controlplane.machine_configuration : data.talos_machine_configuration.worker.machine_configuration
  node                        = each.value.ip
  endpoint                    = each.value.ip
  config_patches = [
    "apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: ${each.key}\nauto: off\n",
  ]
}

# By-hand step 7: talosctl bootstrap, once, on the first control plane node.
resource "talos_machine_bootstrap" "this" {
  depends_on = [talos_machine_configuration_apply.node]

  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.bootstrap
  endpoint             = local.bootstrap
}

# By-hand step 6: the talosconfig. The endpoints are the control plane IPs, never the VIP: the VIP needs etcd and the API server
# healthy, and talosctl is what repairs them (Talos v1.14, Virtual (shared) IP, Caveats).
data "talos_client_configuration" "this" {
  cluster_name         = local.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = local.endpoints
  nodes                = [local.bootstrap]
}

# By-hand step 9: talosctl kubeconfig.
# The kubeconfig's server is the cluster endpoint. The resource keeps its value in the state, so a changed endpoint (the VIP applied to a
# running cluster) must replace it, or the file written by cluster-up still points at the old address.
resource "terraform_data" "endpoint" {
  input = local.endpoint
}

resource "talos_cluster_kubeconfig" "this" {
  depends_on = [talos_machine_bootstrap.this]
  lifecycle {
    replace_triggered_by = [terraform_data.endpoint]
  }

  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.bootstrap
  endpoint             = local.bootstrap
}
