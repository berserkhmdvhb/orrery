locals {
  libvirt_uri = "qemu:///system"

  network = {
    name   = "orrery-net"
    bridge = "orrery-br0"
    cidr   = "10.231.0.0/16" # wide enough to hold the Pod CIDR: libvirt masquerades only traffic that leaves this prefix
    mode   = "nat"
  }
  node_subnet = "10.231.0.0/24" # nodes, DHCP range and LoadBalancer pool live here
  pod_cidr    = trimspace(file("${path.module}/../pod-cidr"))
  gateway     = "10.231.0.1"
  dhcp_start  = "10.231.0.100"
  dhcp_end    = "10.231.0.199"
  pool_name   = "orrery-pool"
  pool_path   = "/var/lib/libvirt/images/orrery"
  pins_dir    = var.pins_dir != "" ? var.pins_dir : "${path.module}/../image"
  base_name   = "orrery-talos-${trimspace(file("${path.module}/../image/schematic.id"))}-${trimspace(file("${local.pins_dir}/talos-version"))}"
  # The address plan: the MAC and IP of every node slot, in one file, whatever nodes exist (network/hosts.json). The DHCP reservations
  # below come from it alone: libvirt replaces the network on any change of its reservations, which cuts every running VM off.
  hosts      = jsondecode(file(var.hosts_file))
  host_by    = { for h in local.hosts : h.name => h }
  host_macs  = [for h in local.hosts : h.mac]
  host_ips   = [for h in local.hosts : h.ip]
  raw_nodes  = jsondecode(file(var.nodes_file))
  node_names = keys(local.raw_nodes)
  nodes = {
    for name, n in local.raw_nodes : name => {
      role          = n.role
      ip            = try(local.host_by[name].ip, "")
      mac           = try(local.host_by[name].mac, "")
      vcpu          = n.vcpu
      memory_mib    = n.memory_mib
      disk_gib      = n.disk_gib
      data_disk_gib = n.data_disk_gib
    }
  }
}

resource "terraform_data" "node_checks" {
  lifecycle {
    precondition {
      condition     = alltrue([for n in local.node_names : startswith(n, "orrery-")])
      error_message = "Every node name must start with orrery-."
    }
    precondition {
      condition     = alltrue([for n in local.node_names : contains(keys(local.host_by), n)])
      error_message = "Every node must have an entry in the address plan (${var.hosts_file}): missing ${jsonencode([for n in local.node_names : n if !contains(keys(local.host_by), n)])}."
    }
    precondition {
      condition     = alltrue([for ip in local.host_ips : cidrcontains(local.node_subnet, ip)])
      error_message = "Every IP of the address plan must be inside ${local.node_subnet}."
    }
    precondition {
      condition     = cidrcontains(local.network.cidr, local.pod_cidr) && !cidrcontains(local.node_subnet, local.pod_cidr)
      error_message = "The Pod CIDR (file pod-cidr) must be inside ${local.network.cidr} and outside ${local.node_subnet}."
    }
    precondition {
      condition     = length(distinct(local.host_macs)) == length(local.host_macs)
      error_message = "MAC addresses of the address plan must be unique."
    }
    precondition {
      condition     = length(distinct(local.host_ips)) == length(local.host_ips)
      error_message = "IPs of the address plan must be unique."
    }
  }
}

resource "libvirt_network" "net" {
  name      = local.network.name
  autostart = true
  forward   = { mode = local.network.mode }
  bridge    = { name = local.network.bridge }
  ips = [{
    address = local.gateway
    prefix  = 16
    dhcp = {
      ranges = [{ start = local.dhcp_start, end = local.dhcp_end }]
      hosts  = [for h in local.hosts : { name = h.name, mac = h.mac, ip = h.ip }]
    }
  }]

  depends_on = [terraform_data.node_checks]
}

resource "libvirt_pool" "pool" {
  name   = local.pool_name
  type   = "dir"
  target = { path = local.pool_path }
  create = { build = true, start = true, autostart = true }

  depends_on = [terraform_data.node_checks]
}

resource "libvirt_volume" "base" {
  name   = local.base_name
  pool   = libvirt_pool.pool.name
  target = { format = { type = "qcow2" } }
  create = { content = { url = var.image_file } }

  # The image is an install-time input: Talos upgrades in place, so the image matters only at first boot. A new Talos pin (the lab
  # after its upgrades) must not rename or reload the base volume: that would replace every node disk and every domain.
  # The price: a node created after an upgrade boots this old base image. scripts/cluster.sh up therefore compares every node's Talos
  # version with the pin and ends with the exact `make talos-upgrade TO_VERSION=<pin>` for an older one.
  lifecycle {
    ignore_changes = [name, create]
  }
}

resource "libvirt_volume" "node" {
  for_each = local.nodes

  name          = "${each.key}-disk"
  pool          = libvirt_pool.pool.name
  capacity      = each.value.disk_gib
  capacity_unit = "GiB"
  target        = { format = { type = "qcow2" } }
  backing_store = { path = libvirt_volume.base.path, format = { type = "qcow2" } }
}

# The Longhorn disk: a plain thin qcow2 volume, not an overlay on the base image. Talos mounts it as the user volume "longhorn".
resource "libvirt_volume" "data" {
  for_each = local.nodes

  name          = "${each.key}-data"
  pool          = libvirt_pool.pool.name
  capacity      = each.value.data_disk_gib
  capacity_unit = "GiB"
  target        = { format = { type = "qcow2" } }
}

resource "libvirt_domain" "node" {
  for_each = local.nodes

  name        = each.key
  type        = "kvm"
  running     = true
  vcpu        = each.value.vcpu
  memory      = each.value.memory_mib
  memory_unit = "MiB"

  os = {
    type      = "hvm"
    type_arch = "x86_64"
    # pc (i440fx), not q35: the Talos 1.14 kernel cannot access devices behind q35 root ports under SeaBIOS, and the image is BIOS-only.
    type_machine = "pc"
    boot_devices = [{ dev = "hd" }]
  }
  cpu = { mode = "host-passthrough" }
  # Without ACPI a guest cannot power itself off (Talos stops at "sync done" and the domain stays running), and ACPI power-button requests are ignored.
  features = { acpi = true }

  devices = {
    # A file disk, not a volume disk: AppArmor does not cover a volume disk's backing chain.
    disks = [{
      driver = { name = "qemu", type = "qcow2" }
      source = { file = { file = libvirt_volume.node[each.key].path } }
      target = { dev = "vda", bus = "virtio" }
      }, {
      # vdb: the Talos user volume "longhorn" selects it by this name.
      driver = { name = "qemu", type = "qcow2" }
      source = { file = { file = libvirt_volume.data[each.key].path } }
      target = { dev = "vdb", bus = "virtio" }
    }]
    interfaces = [{
      model  = { type = "virtio" }
      mac    = { address = each.value.mac }
      source = { network = { network = libvirt_network.net.name } }
    }]
    channels = [{
      source = { unix = { mode = "bind" } }
      target = { virt_io = { name = "org.qemu.guest_agent.0" } }
    }]
    graphics = [{
      vnc = { auto_port = true, listen = "127.0.0.1" }
    }]
    videos = [{
      model = { type = "virtio" }
    }]
    serials = [{
      target = { port = 0 }
    }]
  }
}
