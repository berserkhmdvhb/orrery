mock_provider "talos" {}

variables {
  state_passphrase = "tftest-only-not-a-secret"
}

# The laptop render, characterized: with the defaults the patches stay exactly this text (the environment switch must not change it).
run "laptop_render_is_unchanged" {
  command = plan

  assert {
    condition = data.talos_machine_configuration.controlplane.config_patches[0] == join("\n", [
      "apiVersion: v1alpha1",
      "kind: UnattendedInstallConfig",
      "installer:",
      "  image: factory.talos.dev/installer/${trimspace(file("../image/schematic.id"))}:${trimspace(file("../image/talos-version"))}",
      "provisioning:",
      "  diskSelector:",
      "    match: disk.dev_path == \"/dev/vda\"",
      "---",
      "# Longhorn's disk: the second virtio disk (machines/main.tf makes it vdb). `!system_disk` keeps the install disk",
      "# out of reach even if the names ever change.",
      "apiVersion: v1alpha1",
      "kind: UserVolumeConfig",
      "name: longhorn",
      "volumeType: partition",
      "provisioning:",
      "  diskSelector:",
      "    match: disk.dev_path == \"/dev/vdb\" && !system_disk",
      "  minSize: 1GiB",
      "filesystem:",
      "  type: xfs",
      "",
    ])
    error_message = "the common patch of the laptop must render as today"
  }
  assert {
    condition     = data.talos_machine_configuration.worker.config_patches[0] == data.talos_machine_configuration.controlplane.config_patches[0]
    error_message = "both roles share the common patch"
  }
}
