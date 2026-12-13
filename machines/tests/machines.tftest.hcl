mock_provider "libvirt" {}

variables {
  state_passphrase = "tftest-only-not-a-secret"
  image_file       = "/nonexistent/test.qcow2"
}

run "three_control_planes" {
  command = plan

  assert {
    condition     = length(output.nodes) == 3 && join(",", sort(keys(output.nodes))) == "orrery-cp1,orrery-cp2,orrery-cp3"
    error_message = "expected the three nodes orrery-cp1, orrery-cp2 and orrery-cp3"
  }
  assert {
    condition     = alltrue([for n in output.nodes : n.role == "controlplane"])
    error_message = "every node must be a controlplane"
  }
  assert {
    condition     = output.nodes["orrery-cp1"].ip == "10.231.0.11" && output.nodes["orrery-cp2"].ip == "10.231.0.12" && output.nodes["orrery-cp3"].ip == "10.231.0.13"
    error_message = "the node IPs must be .11, .12 and .13"
  }
  assert {
    condition     = output.nodes["orrery-cp3"].mac == "52:54:00:0e:00:13"
    error_message = "cp3 mac"
  }
  assert {
    condition     = alltrue([for n in output.nodes : n.vcpu == 4 && n.memory_mib == 11264 && n.disk_gib == 60])
    error_message = "every node must be 4 vCPU, 11264 MiB and 60 GiB"
  }
}

run "names_prefixed" {
  command = plan

  assert {
    condition     = alltrue([for n in output.object_names : startswith(n, "orrery-")])
    error_message = "every libvirt object name must start with orrery-"
  }
}

run "network_isolated" {
  command = plan

  assert {
    condition     = output.network == { name = "orrery-net", bridge = "orrery-br0", cidr = "10.231.0.0/16", mode = "nat" }
    error_message = "network must be the isolated NAT network"
  }
}

run "system_uri" {
  command = plan

  assert {
    condition     = output.libvirt_uri == "qemu:///system"
    error_message = "uri must be qemu:///system"
  }
}

run "rejects_ip_outside_cidr" {
  command = plan
  variables {
    hosts_file = "tests/fixtures/hosts-bad-ip.json"
  }
  expect_failures = [terraform_data.node_checks]
}

run "rejects_duplicate_mac" {
  command = plan
  variables {
    hosts_file = "tests/fixtures/hosts-dup-mac.json"
  }
  expect_failures = [terraform_data.node_checks]
}

run "rejects_a_node_missing_from_the_address_plan" {
  command = plan
  variables {
    nodes_file = "tests/fixtures/nodes-unknown.json"
  }
  expect_failures = [terraform_data.node_checks]
}

run "network_hosts_are_the_address_plan_for_the_default_nodes_file" {
  command = plan

  assert {
    condition     = jsonencode([for h in libvirt_network.net.ips[0].dhcp.hosts : { name = h.name, mac = h.mac, ip = h.ip }]) == jsonencode([for h in jsondecode(file("../network/hosts.json")) : { name = h.name, mac = h.mac, ip = h.ip }])
    error_message = "the DHCP reservations must be exactly the entries of network/hosts.json, in order"
  }
}

run "network_hosts_do_not_depend_on_the_nodes_file" {
  command = plan
  variables {
    nodes_file = "tests/fixtures/nodes-main.json"
  }

  assert {
    condition     = jsonencode([for h in libvirt_network.net.ips[0].dhcp.hosts : { name = h.name, mac = h.mac, ip = h.ip }]) == jsonencode([for h in jsondecode(file("../network/hosts.json")) : { name = h.name, mac = h.mac, ip = h.ip }])
    error_message = "a different nodes file (three nodes, two of them workers) must give the same DHCP reservations: adding a node must never replace the network"
  }
}

run "mac_and_ip_come_from_the_plan" {
  command = plan
  variables {
    nodes_file = "tests/fixtures/nodes-main.json"
  }

  assert {
    condition     = output.nodes["orrery-w2"].mac == "52:54:00:0e:00:22" && output.nodes["orrery-w2"].ip == "10.231.0.22" && output.nodes["orrery-cp1"].ip == "10.231.0.11"
    error_message = "each node's MAC and IP must be looked up by name in network/hosts.json"
  }
}

run "rejects_unprefixed_name" {
  command = plan
  variables {
    nodes_file = "tests/fixtures/bad-name.json"
  }
  expect_failures = [terraform_data.node_checks]
}

run "file_disks" {
  command = plan

  assert {
    condition     = alltrue([for k, d in libvirt_domain.node : d.devices.disks[0].source.volume == null && d.devices.disks[0].source.file != null])
    error_message = "VM disks must be file disks (AppArmor does not cover a volume disk's backing chain)"
  }
  assert {
    condition     = alltrue([for k, d in libvirt_domain.node : d.devices.disks[0].source.file.file == libvirt_volume.node[k].path])
    error_message = "each disk source must be its node volume's path"
  }
}

run "i440fx_machines" {
  command = plan

  assert {
    condition     = alltrue([for k, d in libvirt_domain.node : d.os.type_machine == "pc"])
    error_message = "every domain must use the pc (i440fx) machine type"
  }
}

run "vnc_local_only" {
  command = plan

  assert {
    condition     = alltrue([for k, d in libvirt_domain.node : d.devices.graphics[0].vnc.listen == "127.0.0.1"])
    error_message = "every VNC console must listen on 127.0.0.1 only"
  }
}

run "acpi_enabled" {
  command = plan

  assert {
    condition     = alltrue([for k, d in libvirt_domain.node : d.features.acpi == true])
    error_message = "every domain needs ACPI, or a guest cannot power itself off after a graceful shutdown"
  }
}

run "pod_cidr_inside_network" {
  command = plan

  assert {
    condition     = endswith(output.network.cidr, "/16")
    error_message = "the network must be a /16 so that the Pod CIDR is inside it"
  }
  assert {
    condition     = cidrcontains(output.network.cidr, trimspace(file("../pod-cidr")))
    error_message = "the whole Pod CIDR (file pod-cidr) must be inside the network"
  }
  assert {
    condition     = alltrue([for n in output.nodes : !cidrcontains(trimspace(file("../pod-cidr")), n.ip)])
    error_message = "the Pod CIDR must not contain a node IP"
  }
}

run "each_node_has_a_data_volume" {
  command = plan

  assert {
    condition     = sort(keys(libvirt_volume.data)) == sort(keys(output.nodes)) && alltrue([for k, v in libvirt_volume.data : v.name == "${k}-data" && v.capacity == 40 && v.capacity_unit == "GiB" && v.backing_store == null])
    error_message = "every node needs a plain 40 GiB volume named orrery-<node>-data"
  }
  assert {
    condition     = alltrue([for k, d in libvirt_domain.node : length(d.devices.disks) == 2 && d.devices.disks[1].target.dev == "vdb" && d.devices.disks[1].target.bus == "virtio" && d.devices.disks[1].source.file.file == libvirt_volume.data[k].path])
    error_message = "the data volume must be the second disk, vdb on virtio, as a file disk"
  }
  assert {
    condition     = contains(output.object_names, "orrery-cp2-data") && output.nodes["orrery-cp2"].data_disk_gib == 40
    error_message = "data volumes must be in object_names so the prefix test covers them"
  }
}

run "base_volume_default_pins" {
  command = plan

  assert {
    condition     = libvirt_volume.base.name == "orrery-talos-${trimspace(file("../image/schematic.id"))}-${trimspace(file("../image/talos-version"))}"
    error_message = "the base volume is named after the main pins"
  }
}

run "base_volume_start_pins" {
  command = plan
  variables {
    pins_dir = "../image/upgrade-start"
  }

  assert {
    condition     = libvirt_volume.base.name == "orrery-talos-${trimspace(file("../image/schematic.id"))}-${trimspace(file("../image/upgrade-start/talos-version"))}"
    error_message = "with pins_dir set, the base volume is named after the start pins"
  }
}

# Talos upgrades in place: the image matters only at first boot. Built from the start pins, then planned with the main pins (the lab after
# its upgrades), the base volume must not change, and with it no node disk, so no domain is replaced.
run "built_from_the_start_pins" {
  command = apply
  variables {
    pins_dir = "../image/upgrade-start"
  }
}

run "main_pins_change_nothing_in_a_built_lab" {
  command = plan
  variables {
    image_file = "/nonexistent/another.qcow2"
  }

  assert {
    condition     = libvirt_volume.base.name == "orrery-talos-${trimspace(file("../image/schematic.id"))}-${trimspace(file("../image/upgrade-start/talos-version"))}"
    error_message = "the base volume of a built lab keeps its name when the pins move on: the image is an install-time input"
  }
  assert {
    condition     = alltrue([for k, v in libvirt_volume.node : v.backing_store.path == libvirt_volume.base.path])
    error_message = "the node disks keep their backing file"
  }
}
