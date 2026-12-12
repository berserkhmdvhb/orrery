Per-app values for ORRERY_ENV=ovh, read after `../<app>.yaml` (`$values/gitops/values/ovh/<app>.yaml`, with `ignoreMissingValueFiles`). Empty on
purpose: nothing an Application installs from a chart differs on ovh. What does differ is not a chart value: Cilium (Talos installs it,
`addons/cilium/values-ovh.yaml`), the L2 pool and policy (`gitops/cilium-config/ovh`) and the Gateway's static address
(`gitops/gateway/ovh`). Add `<app>.yaml` here when an app really needs a different value.
