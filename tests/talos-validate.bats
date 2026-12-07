#!/usr/bin/env bats

# The tofu plan does not run the node's own validation, so this runs talosctl's validator over the patches,
# rendered the way talos/main.tf renders them. Configs and secrets stay in the test's temp dir and are never printed.

@test "talos patches pass talosctl validate for both roles" {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  T="$ROOT/.tools/bin/talosctl"
  d="$BATS_TEST_TMPDIR/talos"
  mkdir -m 700 "$d"
  inst="factory.talos.dev/installer/$(tr -d '[:space:]' < "$ROOT/image/schematic.id"):$(tr -d '[:space:]' < "$ROOT/image/talos-version")"
  cidr="$(tr -d '[:space:]' < "$ROOT/pod-cidr")"
  sed -e "s#\${installer_image}#$inst#" -e 's#${install_disk}#/dev/vda#' "$ROOT/talos/patches/common.yaml" > "$d/common.yaml"
  sed -e "s#\${pod_cidr}#$cidr#" "$ROOT/talos/patches/controlplane.yaml" > "$d/controlplane-patch.yaml"
  cp "$ROOT/talos/patches/worker.yaml" "$d/worker-patch.yaml"
  # The Cilium render goes in a KubeInlineManifestConfig document, as in talos/main.tf.
  yq -n '.apiVersion = "v1alpha1" | .kind = "KubeInlineManifestConfig" | .name = "cilium" | .manifest = load_str("'"$ROOT"'/talos/manifests/cilium.yaml")' > "$d/cilium.yaml"
  "$T" gen secrets --output-file "$d/secrets.yaml" > /dev/null 2>&1
  "$T" gen config orrery https://10.231.0.11:6443 --with-secrets "$d/secrets.yaml" --output-dir "$d" --install-disk /dev/vda \
    --talos-version "$(tr -d '[:space:]' < "$ROOT/image/talos-version")" \
    --kubernetes-version "$(tr -d '[:space:]' < "$ROOT/image/kubernetes-version")" \
    --config-patch "@$d/common.yaml" \
    --config-patch-control-plane "@$d/controlplane-patch.yaml" --config-patch-control-plane "@$d/cilium.yaml" \
    --config-patch-worker "@$d/worker-patch.yaml" > /dev/null 2>&1
  for r in controlplane worker; do
    run "$T" validate --mode metal -c "$d/$r.yaml"
    echo "$r: $output"
    [ "$status" -eq 0 ]
  done
}
