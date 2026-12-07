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
