mock_provider "talos" {}

# The ovh render, from fake inputs: documentation addresses (RFC 5737) and fake MACs, never a real one.
variables {
  state_passphrase = "tftest-only-not-a-secret"
  env              = "ovh"
  nodes_file       = "../nodes-ovh.json"
  hosts_file       = "../network/hosts-ovh.json"
  endpoints_file   = "tests/fixtures/ovh-endpoints.json"
}

run "ovh_endpoint_is_the_floating_ip_and_in_the_certificate_sans" {
  command = plan

  assert {
    condition     = data.talos_machine_configuration.controlplane.cluster_endpoint == "https://203.0.113.9:6443" && data.talos_machine_configuration.worker.cluster_endpoint == "https://203.0.113.9:6443"
    error_message = "the cluster endpoint must be https://<api_address>:6443"
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.controlplane.config_patches), "certExtraSANs:\n  - 203.0.113.9\n")
    error_message = "the API address must be in the API server's certExtraSANs"
  }
}

run "ovh_has_no_interface_names_and_no_vip" {
  command = plan

  assert {
    condition = alltrue([for p in [
      join("\n", data.talos_machine_configuration.controlplane.config_patches),
      join("\n", data.talos_machine_configuration.worker.config_patches),
      join("\n", [for k, n in talos_machine_configuration_apply.node : join("\n", n.config_patches)]),
    ] : !strcontains(replace(p, "/(?m)#.*$/", ""), "ens3") && !strcontains(replace(p, "/(?m)#.*$/", ""), "Layer2VIPConfig") && !strcontains(replace(p, "/(?m)#.*$/", ""), "10.231.0.39")])
    error_message = "no ovh config may carry ens3, a Layer2VIPConfig or a laptop address"
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.controlplane.config_patches), "kind: KubeNodeConfig")
    error_message = "the rest of the control plane patch must stay"
  }
}

run "ovh_network_per_node_by_mac_with_a_higher_private_metric" {
  command = plan

  assert {
    condition = alltrue([for k, n in talos_machine_configuration_apply.node :
      strcontains(join("\n", n.config_patches), "mac(link.permanent_addr) == \"fa:16:3e:00:00:0${substr(k, -1, 1)}\"") &&
      strcontains(join("\n", n.config_patches), "kind: DHCPv4Config\nname: private\nrouteMetric: 4096") &&
      strcontains(join("\n", n.config_patches), "hostname: ${k}")
    ])
    error_message = "each node's network document selects its own private MAC, and the private DHCP routes get metric 4096"
  }
}

run "ovh_subnets_are_private" {
  command = plan

  assert {
    condition = alltrue([for p in [
      join("\n", data.talos_machine_configuration.controlplane.config_patches),
      join("\n", data.talos_machine_configuration.worker.config_patches),
    ] : strcontains(p, "validSubnets:\n    - 10.232.0.0/24")])
    error_message = "the kubelet node IP must be in 10.232.0.0/24 on every role"
  }
  assert {
    condition     = strcontains(join("\n", data.talos_machine_configuration.controlplane.config_patches), "advertisedSubnets:\n      - 10.232.0.0/24")
    error_message = "etcd's advertised subnet must be 10.232.0.0/24"
  }
}

run "ovh_disks" {
  command = plan

  assert {
    condition     = strcontains(data.talos_machine_configuration.controlplane.config_patches[0], "match: disk.dev_path == \"/dev/sda\"")
    error_message = "the install disk defaults to /dev/sda"
  }
  assert {
    condition     = strcontains(data.talos_machine_configuration.controlplane.config_patches[0], "match: disk.size == 20u * GiB && !system_disk\n")
    error_message = "Longhorn's disk is the one 20 GiB disk that is not the system disk (`!system_disk` last: a leading `!` would be a YAML tag in the unquoted match)"
  }
}

run "ovh_install_disk_can_be_overridden" {
  command = plan

  variables {
    install_disk = "/dev/vda"
  }

  assert {
    condition     = strcontains(data.talos_machine_configuration.controlplane.config_patches[0], "match: disk.dev_path == \"/dev/vda\"")
    error_message = "install_disk overrides the default"
  }
}

run "ovh_apply_talosconfig_and_bootstrap_use_public_ips" {
  command = plan

  assert {
    condition     = alltrue([for k, n in talos_machine_configuration_apply.node : n.node == "198.51.100.1${substr(k, -1, 1)}" && n.endpoint == n.node])
    error_message = "apply goes to the public IPs"
  }
  assert {
    condition     = talos_machine_bootstrap.this.node == "198.51.100.11" && jsonencode(data.talos_client_configuration.this.endpoints) == jsonencode(["198.51.100.11", "198.51.100.12", "198.51.100.13"])
    error_message = "bootstrap and the talosconfig endpoints are the public IPs"
  }
}

run "ovh_keeps_kubeprism_enabled" {
  command = plan

  assert {
    condition = alltrue([for p in [
      join("\n", data.talos_machine_configuration.controlplane.config_patches),
      join("\n", data.talos_machine_configuration.worker.config_patches),
      join("\n", [for k, n in talos_machine_configuration_apply.node : join("\n", n.config_patches)]),
    ] : !strcontains(lower(replace(p, "/(?m)#.*$/", "")), "kubeprism")])
    error_message = "no ovh patch may configure (or disable) KubePrism: the load balancer admits only the owner, so in-cluster clients need localhost:7445"
  }
}

# Review Focus 5: the non-sensitive outputs carry no address from the endpoints file; the endpoint, the talosconfig and the kubeconfig are sensitive.
run "ovh_non_sensitive_outputs_carry_no_address" {
  command = plan

  assert {
    condition     = !anytrue([for v in [output.installer_image, output.vip] : anytrue([for s in ["203.0.113.9", "198.51.100.1", "fa:16:3e"] : strcontains(v, s)])])
    error_message = "a non-sensitive output holds the API address, a public IP or a MAC"
  }
  assert {
    condition     = issensitive(output.endpoint) && issensitive(output.talosconfig) && issensitive(output.kubeconfig)
    error_message = "endpoint, talosconfig and kubeconfig must be sensitive on ovh"
  }
}
