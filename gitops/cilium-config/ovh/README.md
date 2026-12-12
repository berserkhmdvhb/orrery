Nothing to apply on ovh. The pool (`../pool.yaml`) and the L2 announcement policy (`../l2-policy.yaml`) are laptop-only: ovh has no L2
network, an Octavia load balancer with a floating IP forwards TCP 80 and 443 to the nodes, and Cilium's L2 announcements are off
(`addons/cilium/values-ovh.yaml`). The cilium-config Application points here when the root Application's `env` is `ovh`; a directory
source applies only `*.yaml`, `*.yml` and `*.json`, so this file is ignored.
