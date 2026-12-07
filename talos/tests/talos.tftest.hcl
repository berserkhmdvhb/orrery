mock_provider "talos" {}

variables {
  state_passphrase = "tftest-only-not-a-secret"
}

run "cluster_identity" {
  command = plan

  assert {
    condition     = data.talos_machine_configuration.controlplane.cluster_name == "orrery"
    error_message = "cluster name must be orrery"
  }
  assert {
    condition     = data.talos_machine_configuration.controlplane.cluster_endpoint == "https://10.231.0.11:6443"
    error_message = "endpoint must be the cp1 API"
  }
  assert {
    condition     = data.talos_machine_configuration.controlplane.talos_version == trimspace(file("../image/talos-version"))
    error_message = "talos version must come from image/talos-version"
  }
  assert {
    condition     = data.talos_machine_configuration.controlplane.kubernetes_version == trimspace(file("../image/kubernetes-version"))
    error_message = "kubernetes version must come from image/kubernetes-version"
  }
}

run "every_node_applied" {
  command = plan

  assert {
    condition     = length(talos_machine_configuration_apply.node) == 3
    error_message = "every node must get a config"
  }
  assert {
    condition     = talos_machine_bootstrap.this.node == "10.231.0.11"
    error_message = "bootstrap must run on cp1"
  }
}

run "installer_has_extensions" {
  command = plan

  assert {
    condition     = output.installer_image == "factory.talos.dev/installer/${trimspace(file("../image/schematic.id"))}:v1.14.7"
    error_message = "installer must be the factory image of the schematic"
  }
}

run "workers_are_workers" {
  command = plan

  assert {
    condition     = data.talos_machine_configuration.worker.machine_type == "worker"
    error_message = "worker config must have machine_type worker"
  }
}

run "install_is_a_document" {
  command = plan

  assert {
    condition     = strcontains(data.talos_machine_configuration.controlplane.config_patches[0], "kind: UnattendedInstallConfig") && !strcontains(data.talos_machine_configuration.controlplane.config_patches[0], "machine:")
    error_message = "Talos 1.14 installs through an UnattendedInstallConfig document; machine.install is rejected next to it"
  }
}

run "cni_none_and_kube_proxy_disabled" {
  command = plan

  assert {
    condition = (
      strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "kind: KubeFlannelCNIConfig\n$patch: delete") &&
      strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "kind: KubeProxyConfig\nenabled: false")
    )
    error_message = "the control plane must delete the Flannel document and disable kube-proxy, as v1.14 documents"
  }
  assert {
    condition     = alltrue([for p in concat(slice(data.talos_machine_configuration.controlplane.config_patches, 0, 2), data.talos_machine_configuration.worker.config_patches) : !strcontains(p, "\n  network:") && !strcontains(p, "\n  proxy:")])
    error_message = "the old cluster.network.cni and cluster.proxy fields are rejected next to the v1.14 documents"
  }
  assert {
    condition     = !strcontains(join("\n", data.talos_machine_configuration.worker.config_patches), "KubeProxyConfig")
    error_message = "KubeProxyConfig is control plane only: validate rejects it on a worker"
  }
}

run "cilium_inline_only_on_controlplane" {
  command = plan

  assert {
    condition     = length([for p in data.talos_machine_configuration.controlplane.config_patches : p if strcontains(p, "KubeInlineManifestConfig") && strcontains(p, "name\": \"cilium\"")]) == 1
    error_message = "the control plane config must carry exactly one inline manifest named cilium"
  }
  assert {
    condition     = length([for p in data.talos_machine_configuration.worker.config_patches : p if strcontains(p, "KubeInlineManifestConfig")]) == 0
    error_message = "the worker config must have no inline manifests"
  }
}

run "cilium_inline_off" {
  command = plan

  variables {
    cilium_inline = false
  }

  assert {
    condition     = length([for p in data.talos_machine_configuration.controlplane.config_patches : p if strcontains(p, "InlineManifest")]) == 0
    error_message = "with cilium_inline = false there must be no inline manifests"
  }
}

run "pod_cidr_set_inside_network" {
  command = plan

  assert {
    condition     = strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "kind: KubeNetworkConfig") && strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "- ${trimspace(file("../pod-cidr"))}") && cidrcontains("10.231.0.0/16", trimspace(file("../pod-cidr")))
    error_message = "the control plane must set the Pod CIDR from file pod-cidr, in the KubeNetworkConfig document, inside 10.231.0.0/16"
  }
}

run "longhorn_user_volume" {
  command = plan

  assert {
    condition = alltrue([for p in [
      join("\n", data.talos_machine_configuration.controlplane.config_patches),
      join("\n", data.talos_machine_configuration.worker.config_patches),
      ] : strcontains(p, "kind: UserVolumeConfig\nname: longhorn") && strcontains(p, "disk.dev_path == \"/dev/vdb\" && !system_disk")
    ])
    error_message = "both roles need a UserVolumeConfig named longhorn that selects /dev/vdb and never the system disk"
  }
}

run "controlplane_metrics_bind" {
  command = plan

  assert {
    condition = (
      strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "kind: KubeControllerManagerConfig\nextraArgs:\n  bind-address: 0.0.0.0") &&
      strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "kind: KubeSchedulerConfig\nextraArgs:\n  bind-address: 0.0.0.0")
    )
    error_message = "the controller manager and the scheduler must bind 0.0.0.0, in their v1.14 documents, so Prometheus can scrape them"
  }
  assert {
    condition     = strcontains(data.talos_machine_configuration.controlplane.config_patches[1], "listen-metrics-urls: http://0.0.0.0:2381")
    error_message = "etcd must serve metrics on 0.0.0.0:2381 (cluster.etcd.extraArgs; etcd has no v1.14 document)"
  }
  assert {
    condition     = !strcontains(join("\n", data.talos_machine_configuration.worker.config_patches), "bind-address")
    error_message = "only the control plane binds metrics"
  }
}

run "nodes_send_logs_to_the_local_agent" {
  command = plan

  assert {
    condition = alltrue([for p in [
      join("\n", data.talos_machine_configuration.controlplane.config_patches),
      join("\n", data.talos_machine_configuration.worker.config_patches),
      ] : (
      strcontains(p, "logging:\n    destinations:\n      - endpoint: tcp://127.0.0.1:54170/\n        format: json_lines") &&
      strcontains(p, "kind: KmsgLogConfig\nname: local-agent\nurl: tcp://127.0.0.1:54171/")
    )])
    error_message = "both roles must send service logs (json_lines) and kernel logs (KmsgLogConfig) to the agent on 127.0.0.1 of the same node"
  }
}
