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
  ovh       = var.env == "ovh"

  # ovh: endpoints_file is machines.sh's endpoints.json, {"api_address": ..., "nodes": {name: {talos_port, private_mac}}}. The nodes have no public
  # address: talosctl reaches each node's Talos API through the load balancer, at <api_address>:<talos_port> (the per-node listeners 50001..3,
  # allow-listed to the owner), and names the node by its private IP. Without the file (the env tests) the private IPs stand in.
  ep       = local.ovh && var.endpoints_file != "" ? jsondecode(file(var.endpoints_file)) : null
  api_addr = local.ep != null ? local.ep.api_address : ""
  node_ep  = { for k, n in local.nodes : k => local.ep != null ? "${local.api_addr}:${local.ep.nodes[k].talos_port}" : n.ip }
  node_mac = { for k, n in local.nodes : k => try(local.ep.nodes[k].private_mac, "") }
  # The laptop is reached at its VIP; ovh at the load balancer's floating IP (decision 4A).
  endpoint = local.ovh ? "https://${local.api_addr}:6443" : "https://${var.vip}:6443"
  # The talosconfig endpoints: the control plane IPs; ovh: their listeners; or the ones in endpoints_file (a JSON list) on the laptop when it is set.
  endpoints = local.ovh ? [for k in local.cp_names : local.node_ep[k]] : (var.endpoints_file != "" ? jsondecode(file(var.endpoints_file)) : local.cp_ips)
  # Where talosctl connects for a node: its own IP on the laptop, its listener on ovh.
  connect_ep = { for k, n in local.nodes : k => local.ovh ? local.node_ep[k] : n.ip }

  # The disks. Both environments boot from a virtio disk, /dev/vda: on ovh `talosctl get disks --insecure` showed /dev/vda (100 GiB, the
  # system disk) and /dev/vdb (the 20 GiB Cinder volume) on all three nodes (2026-12-12). ovh's data disk is the one disk of data_disk_gib that
  # is not the system disk: no volume IDs are written down, and virtio shortens a volume's serial to its first 20 characters anyway.
  install_disk    = coalesce(var.install_disk, "/dev/vda")
  data_disk_match = coalesce(var.data_disk_match, local.ovh ? "disk.size == ${try(local.nodes[local.cp_names[0]].data_disk_gib, 0)}u * GiB && !system_disk" : "disk.dev_path == \"/dev/vdb\" && !system_disk")

  pod_cidr = trimspace(file("${path.module}/../pod-cidr"))

  common_patch = templatefile("${path.module}/patches/common.yaml", {
    install_disk    = local.install_disk
    installer_image = local.installer_image
    data_disk_match = local.data_disk_match
  })

  # The control plane patch. The laptop's VIP document (Layer2VIPConfig on ens3) is left out on ovh, where the load balancer is the API address.
  controlplane_patch = templatefile("${path.module}/patches/controlplane.yaml", { pod_cidr = local.pod_cidr, vip = var.vip })
  controlplane_docs  = local.ovh ? join("\n---\n", [for d in split("\n---\n", local.controlplane_patch) : d if !strcontains(d, "kind: Layer2VIPConfig")]) : local.controlplane_patch
  ovh_cluster_patch  = file("${path.module}/patches/ovh/cluster.yaml")
  ovh_cp_patch       = templatefile("${path.module}/patches/ovh/controlplane.yaml", { api_address = local.api_addr })

  # The Cilium render (Gateway API CRDs, then Cilium) goes in a v1.14 KubeInlineManifestConfig document.
  cilium_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KubeInlineManifestConfig"
    name       = "cilium"
    manifest   = file("${path.module}/manifests/${local.ovh ? "cilium.ovh" : "cilium"}.yaml")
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
    [local.common_patch, local.controlplane_docs],
    local.ovh ? [local.ovh_cluster_patch, local.ovh_cp_patch] : [],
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
  config_patches = concat([
    local.common_patch,
    file("${path.module}/patches/worker.yaml"),
    file("${path.module}/patches/logging.yaml"),
    file("${path.module}/patches/kubelet.yaml"),
  ], local.ovh ? [local.ovh_cluster_patch] : [])
}

# By-hand steps 4 and 5: the hostname patch, then talosctl apply-config --insecure on each node.
resource "talos_machine_configuration_apply" "node" {
  for_each = local.nodes

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = each.value.role == "controlplane" ? data.talos_machine_configuration.controlplane.machine_configuration : data.talos_machine_configuration.worker.machine_configuration
  node                        = each.value.ip
  endpoint                    = local.connect_ep[each.key]
  # ovh: the node's own network document (its private MAC) goes in with the hostname.
  config_patches = concat(
    ["apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: ${each.key}\nauto: off\n"],
    local.ovh ? [templatefile("${path.module}/patches/ovh/network.yaml", { private_mac = local.node_mac[each.key] })] : [],
  )
}

# By-hand step 7: talosctl bootstrap, once, on the first control plane node.
resource "talos_machine_bootstrap" "this" {
  depends_on = [talos_machine_configuration_apply.node]

  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.bootstrap
  endpoint             = local.connect_ep[local.cp_names[0]]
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
  endpoint             = local.connect_ep[local.cp_names[0]]
}
