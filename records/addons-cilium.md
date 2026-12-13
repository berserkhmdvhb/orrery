# Cilium replaces Flannel and kube-proxy: by hand, then from code

Cilium 1.20.5 on Kubernetes v1.36.7 and Talos v1.14.7, three nodes on `orrery-net`. Part A installs it by hand
on a cluster that has no network, so you see what a node without a CNI looks like. Part B builds the same
result from code, with `make up` and nothing else.

## Part A: by hand

### Goal

Build the Talos cluster from code but **leave the network out**, watch the nodes stay `NotReady`, then install
Cilium with `helm` and watch them turn `Ready`. Cilium takes over three jobs: the Pod network (native
routing, no tunnel), Services (eBPF instead of kube-proxy) and encryption between nodes (WireGuard). It also
brings Gateway API, Hubble (flow visibility) and L2 announcements for later steps. This cluster is thrown away
at the end.

Before you start: [setup](../docs/operations/setup.md) done, `make status` prints `no orrery- domains`, at least
22 GiB of free memory, and `make tools` done.

### Commands

Every command runs from the repository root. Each `tofu` prompt wants `yes`.

```
cd ~/Documents/projects/k8s/repo/orrery
export PATH="${PWD}/.tools/bin:${PATH}"
export KUBECONFIG="${HOME}/.local/state/orrery/kubeconfig"
```

**1. The cluster, without a network.** `cilium_inline_enabled=false` leaves the Cilium manifest out of the control
plane config. The same config still deletes Talos's Flannel document and turns kube-proxy off, so nothing
provides a Pod network.

```
make status
TF_VAR_cilium_inline_enabled=false make up
```

**2. See why every node is `NotReady`.** The nodes register and the kubelets run, but the container runtime
reports that no CNI plugin is configured. CoreDNS can't start either, because a Pod needs a network.

```
kubectl get nodes
kubectl get node orrery-w1 -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.reason}: {.message}{"\n"}{end}'
kubectl get pods -A
```

**3. Install Cilium.** The Gateway API CRDs go in first (the operator looks for them when it starts), with
server-side apply because they are large. Then `helm install` from the same wrapper chart and values that
the render uses (the chart is copied to a temporary directory, so the repository stays clean).

```
kubectl apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$(cat addons/gateway-api/version)/standard-install.yaml"
W="$(mktemp -d)"
cp addons/cilium/Chart.yaml addons/cilium/values.yaml "${W}/"
helm dependency update "${W}"
helm install cilium "${W}" --namespace kube-system
```

**4. Watch the nodes turn `Ready`, then wait for Cilium.**

```
kubectl get nodes --watch
cilium status --namespace kube-system --wait
```

**5. Check each feature.**

```
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep -E '^KubeProxyReplacement:|^Routing|^Device Mode|^Masquerading|^BandwidthManager|^Clock|^Encryption|BPF Maps'
kubectl get pods -A | grep -c kube-proxy
```

**6. A Pod on `orrery-w2` and a Pod on `orrery-w1`.** `nodeName` pins each Pod to its node. The client reaches the
server by Pod IP, by Service name (a ClusterIP Service, answered by eBPF), and resolves a DNS name.

```
cat <<'YAML' | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata: {name: web, labels: {app: web}}
spec:
  nodeName: orrery-w2
  containers:
  - name: web
    image: docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
    command: [sh, -c, "mkdir /www; echo hello-from-w2 > /www/index.html; exec httpd -f -p 8080 -h /www"]
---
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  nodeName: orrery-w1
  containers:
  - name: c
    image: docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
    command: [sleep, "3600"]
---
apiVersion: v1
kind: Service
metadata: {name: web}
spec:
  selector: {app: web}
  ports: [{port: 80, targetPort: 8080}]
YAML
kubectl wait --for=condition=Ready pod/web pod/client --timeout=120s
kubectl exec client -- wget -qO- -T 5 "http://$(kubectl get pod web -o jsonpath='{.status.podIP}'):8080"
kubectl exec client -- wget -qO- -T 5 http://web.default.svc.cluster.local
kubectl exec client -- nslookup kubernetes.default.svc.cluster.local
kubectl -n kube-system exec "$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=orrery-w1 -o name)" -c cilium-agent -- hubble observe --from-pod default/client --to-pod default/web --last 6
```

(`kubectl` warns that the Pods would violate the `restricted` Pod Security level: the default level of the
`default` namespace is `baseline`, so they still run.)

**7. Compare with the code.** `helm get manifest` is what the by-hand install put in the cluster; the committed
render is what the code puts in the machine config.

```
helm get manifest cilium --namespace kube-system > /tmp/by-hand-cilium.yaml
```

**8. Tear down.** The Pods vanish with the cluster.

```
make down
make status
```

(Keep `/tmp/by-hand-cilium.yaml` for Part B's comparison.)

### Expected

Step 2: `NotReady` on all three nodes, with

```
KubeletNotReady: [container runtime network not ready: NetworkReady=false reason:NetworkPluginNotReady message:Network plugin returns error: cni plugin not initialized ...]
```

and both `coredns` Pods `Pending`. There is no `kube-proxy` Pod, and no Cilium Pod. The API server, etcd and
the kubelets run: only the Pod network is missing.

Step 4: all three nodes `Ready` about a minute after `helm install`, and `cilium status` ends with `Cilium: OK`,
`Operator: OK`, `Envoy DaemonSet: OK`, `Hubble Relay: OK`, `Cluster Pods: 4/4 managed by Cilium`.

Step 5, from the agent's status:

```
KubeProxyReplacement:   True   [ens3   10.231.0.22 fe80::5054:ff:fe0e:22 (Direct Routing)]
BandwidthManager:       EDT with BPF [BBR] [ens3]
Routing:                Network: Native   Host: BPF
Attach Mode:            TCX
Device Mode:            netkit
Masquerading:           BPF       [ens3]   10.231.128.0/17  [IPv4: Enabled, IPv6: Disabled]
Clock Source for BPF:   jiffies   [250 Hz]
BPF Maps:   dynamic sizing: on (ratio: 0.080000)
Encryption:       Wireguard       [NodeEncryption: Disabled, cilium_wg0 (Pubkey: ..., Port: 51871, Peers: 2)]
```

and `0` kube-proxy Pods. Step 6: `hello-from-w2` twice, `Address: 10.96.0.1` for `kubernetes.default`, and flows like

```
default/client:51650 (ID:6289) -> default/web:8080 (ID:36460) to-network FORWARDED (TCP Flags: ACK, PSH)
```

`to-network` means the packet leaves the node: between nodes it goes through the WireGuard device.

### What happened

Two runs on 2026-12-07 on the development computer; the numbers below are from the second, which used the final
values. The first differed only in the values listed under "Found while comparing".

- `make up` with no network gave three `NotReady` nodes, as expected, with the kubelet message above.
- `helm install` and the Gateway API CRDs took 2 seconds; the nodes were `Ready` about a minute later (Cilium
  has to start on each node and write its CNI file).
- `cilium status` was fully OK about 2.5 minutes after the install: Hubble Relay and the UI start last, and
  `hubble-generate-certs` runs once to make the Hubble certificates inside the cluster (Hubble Relay restarts
  once when they appear).
- `cilium status` printed `Helm chart version: 0.0.0` because the chart installed is the wrapper.

Found while comparing the by-hand manifest with the render (the first Part B):

- `helm get manifest` listed a `GatewayClass` named `cilium`. The first committed render had none: the chart
  renders it only when the cluster already has the CRDs, and `helm template` never sees a cluster. Fixed
  with `gatewayAPI.gatewayClass.create: "true"`.
- The plan had `externalIPs.enabled: true`. Cilium 1.20.5 has no such value (external IPs are always on with
  `kubeProxyReplacement`), so the line was dropped; the agent status shows `externalIPs: Enabled`.

### Time taken

| Step | Time |
|---|---|
| `make machines-up` (network, pool, disks, 3 VMs) | 6 s |
| `make cluster-up` (secrets, configs, bootstrap, kubeconfig) | 13 s |
| Nodes registered, all `NotReady` | 30 s after `cluster-up` |
| Gateway API CRDs + `helm install` | 3 s |
| All nodes `Ready` | 59 s after `helm install` |
| `cilium status` fully OK | 171 s after `helm install` |
| Start to fully OK | 223 s |
| `make down` | 8 s |

### What to remember

- A node is `Ready` only when the container runtime says its network is ready. With no CNI, every node stays
  `NotReady` while everything else looks healthy.
- Talos needs three settings for Cilium: no Flannel, no kube-proxy, and Cilium told not to mount cgroups
  itself (Talos does) and to reach the API through KubePrism on `localhost:7445`.
- The by-hand install and the inline render are the same manifest. The only difference is how it arrives.

## Part B: from code

### Goal

Do the same from code, with no manual step: `make up` alone produces three `Ready` nodes with Cilium, and a
test proves the network works.

### Commands

```
cd ~/Documents/projects/k8s/repo/orrery
export PATH="${PWD}/.tools/bin:${PATH}"
export KUBECONFIG="${HOME}/.local/state/orrery/kubeconfig"
make status
make up
kubectl get nodes --watch
cilium status --namespace kube-system --wait
```

Repeat Part A steps 5 and 6 (the checks and the Pod test), then the [control-plane check](#the-control-plane-check) below. Then the connectivity test. It deploys its own Pods
in three `cilium-test-*` namespaces and takes about 16 minutes. Talos enforces the `baseline` Pod Security
level, which refuses the test Pods (they need `NET_RAW`), so the tool must label its namespaces `privileged`:

```
cilium connectivity test --namespace kube-system --namespace-labels pod-security.kubernetes.io/enforce=privileged
```

Compare the render with the by-hand manifest (the part of the render after the Gateway API CRDs):

```
n="$(grep -n '^# Source: cilium-render' talos/manifests/cilium.yaml | head -1 | cut -d: -f1)"
tail -n +"$((n - 1))" talos/manifests/cilium.yaml | sed '1{/^---$/d}' > /tmp/render-cilium.yaml
sed '1{/^---$/d}' /tmp/by-hand-cilium.yaml | diff - /tmp/render-cilium.yaml
```

Then clean up and tear down. `make down` removes the test namespaces with the cluster.

```
rm -f /tmp/by-hand-cilium.yaml /tmp/render-cilium.yaml
make down
make status
```

The [teardown check](../docs/operations/teardown.md) lists what should be gone.

### Expected

Nodes `NotReady` for the first seconds after they register, then all three `Ready` with no manual step. There is
no `kube-proxy` Pod, and `cilium status` reports `Cilium`, `Operator`, `Envoy DaemonSet` and `Hubble Relay` `OK`.
The agent's status shows the same features as Part A:

```
KubeProxyReplacement:   True   [ens3   10.231.0.11 fe80::5054:ff:fe0e:11 (Direct Routing)]
BandwidthManager:       EDT with BPF [BBR] [ens3]
Routing:                Network: Native   Host: BPF
Device Mode:            netkit
Masquerading:           BPF       [ens3]   10.231.128.0/17  [IPv4: Enabled, IPv6: Disabled]
Clock Source for BPF:   jiffies   [250 Hz]
BPF Maps:   dynamic sizing: on (ratio: 0.080000)
Encryption:       Wireguard       [NodeEncryption: Disabled, cilium_wg0 (Pubkey: ..., Port: 51871, Peers: 2)]
```

The Pod test prints `hello-from-w2` twice, `Address: 10.96.0.1`, and the
`to-network FORWARDED` flows. The GatewayClass exists: `kubectl get gatewayclass` shows `cilium`, `ACCEPTED True`.

The final summary of the connectivity test:

```
All 84 tests (721 actions) successful, 54 tests skipped, 0 scenarios skipped.
```

The comparison with the by-hand manifest prints only the two trailing blank lines `helm get manifest` adds
(`2659,2660d2658`).

### The connectivity test

84 tests passed (721 actions), none failed, 54 were skipped. Each skipped test needs something this cluster
deliberately lacks or does not run, by the tool's own reason:

| Skipped | Reason |
|---|---|
| 10 `*-ingress-service` tests | Feature `ingress-controller` is disabled (routes use Gateway API; no Ingress objects) |
| 3 `north-south-loadbalancing*` | Feature `node-without-cilium` is disabled (no node without Cilium to test from) |
| 5 `clustermesh-*` and `cluster-entity-multi-cluster` | Skipped by condition (one cluster, no ClusterMesh) |
| `echo-ingress-l7-via-hostport` | Skipped by condition (the tool gives no further reason; HostPort is not used here) |
| 5 tests needing Cilium 1.21 | `requires Cilium version >=1.21.0 but running 1.20.5` |
| 2 `pod-to-pod-encryption*` | `requires Cilium version <1.18.0` (old encryption tests that the tool only runs on old versions) |
| 17 unsafe tests | `unsafe test which can modify state of cluster nodes` (BGP, egress gateway, host firewall, multicast, tests from outside the cluster) |
| 4 `pod-to-controlplane-host*`, `pod-to-k8s-on-controlplane*` | `k8s localhost tests excluded` |
| `l7-lb` | Feature `loadbalancer-l7` is disabled |
| `local-redirect-policy`, `egress-gateway-excluded-cidrs` | Features `enable-local-redirect-policy` and `enable-egress-gateway` are disabled |
| `ztunnel-pod-to-pod-encryption` | Feature `enable-ztunnel` is disabled (WireGuard is used) |
| `echo-ingress-from-client-tiered-wildcard-pass-l7` | Feature `k8s-cluster-network-policy` is disabled |
| `pod-to-node-cidrpolicy` | Feature `cidr-match-nodes` is disabled |
| `hubble-workload` | `test requires Hubble flow collection` (the tool was not asked to collect flows) |

### The control-plane check

The connectivity test only looks at worker nodes, so check the control plane by hand: a Pod on the host network
of `orrery-cp1` (as the API server is) fetches a page from a Pod on `orrery-w1`, and Hubble must name the source.

```
cat <<'YAML' | kubectl apply -f -
apiVersion: v1
kind: Namespace
metadata: {name: cp-test, labels: {pod-security.kubernetes.io/enforce: privileged}}
---
apiVersion: v1
kind: Pod
metadata: {name: web, namespace: cp-test}
spec:
  nodeName: orrery-w1
  containers:
  - name: web
    image: docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
    command: [sh, -c, "mkdir /www; echo hello-from-w1 > /www/index.html; exec httpd -f -p 8080 -h /www"]
---
apiVersion: v1
kind: Pod
metadata: {name: cp1-host, namespace: cp-test}
spec:
  nodeName: orrery-cp1
  hostNetwork: true
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  containers:
  - name: c
    image: docker.io/library/busybox:1.37.0@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
    command: [sleep, "3600"]
YAML
kubectl -n cp-test wait --for=condition=Ready pod/web pod/cp1-host --timeout=120s
kubectl -n cp-test exec cp1-host -- wget -qO- -T 5 "http://$(kubectl -n cp-test get pod web -o jsonpath='{.status.podIP}'):8080"
kubectl -n kube-system exec "$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=orrery-w1 -o name)" -c cilium-agent -- hubble observe --to-pod cp-test/web --last 4
kubectl delete namespace cp-test
```

*Expected:* `hello-from-w1`, and flows whose source is the control plane node, named by Cilium, not `world`:

```
10.231.0.11:40866 (kube-apiserver) -> cp-test/web:8080 (ID:5562) to-endpoint FORWARDED (TCP Flags: SYN)
```

A source of `10.231.0.1 (world)` means the Pod CIDR is outside the libvirt network; see
[troubleshooting](../docs/operations/troubleshooting.md#a-nodes-own-traffic-to-a-pod-on-another-node-arrives-as-world).

### What happened

- **The test hung at first.** `Waiting for deployment cilium-test-1/client to become ready` for ever: Talos's
  `baseline` Pod Security level refused every test Pod (`must not include "NET_RAW"`). Labeling the three
  namespaces `pod-security.kubernetes.io/enforce=privileged` fixed it; the tool's `--namespace-labels` flag does
  it in one step (the form written above).
- **First full run: 83 of 84 tests passed.** The one failure was `host-entity-ingress/host-to-pod`, only for a
  Pod on the other node (2 of 721 actions). It worked with no policy, and failed once a policy allowed only the
  `host` entity. The destination agent's `cilium-dbg monitor` showed the SYN arriving from `10.231.0.1`
  (identity `world`), while the sender had sent it from `10.231.0.22`. The source address had been rewritten
  to the libvirt bridge: libvirt's NAT rule for `orrery-net` masquerades packets from inside the network to a
  destination outside it, and the workstation has `net.bridge.bridge-nf-call-iptables = 1`, so the rule also
  runs on frames that only cross the bridge. A node's own packet to a Pod address (Talos's default Pod CIDR was
  `10.244.0.0/16`, outside the network) matches it; a Pod's packet does not.
- **First fix: node encryption.** `encryption.nodeEncryption: true` sent the workers' own traffic through
  WireGuard, so the address stayed inside the network. Tried live (a ConfigMap patch and an agent restart): the
  test passed. It was committed and the whole run repeated: 85 of 85.
- **Why it fell short.** `cilium-dbg status` said `NodeEncryption: OptedOut` on `orrery-cp1`: Cilium excludes
  control plane nodes by default. So what the control plane starts toward a Pod (the API server calling an
  admission webhook, an aggregated API) was still bridged and masqueraded, and arrived as `world`. Later
  steps install Longhorn, Prometheus Operator and Argo CD, which all have such webhooks. The test had passed
  only because it checks worker nodes.
- **Root-cause fix.** Make the Pod CIDR part of the network, so libvirt's rule never matches. The libvirt network
  became `10.231.0.0/16` (gateway, DHCP range, node addresses and the LoadBalancer pool did not move), and the
  Talos Pod CIDR `10.231.128.0/17` (file `pod-cidr`, the `KubeNetworkConfig` document). Cilium's
  `ipv4NativeRoutingCIDR` is the same value, and node encryption was removed again. Part A and Part B ran again
  from fresh VMs, and the check below was added.
- **Tuning items.** All five stayed, see the table below.
- **Part A against Part B.** `helm get manifest` of the by-hand install and the committed render are the same
  text except for two trailing blank lines. The render also holds the 10 Gateway API CRDs and the
  `safe-upgrades` admission policy, which Part A applied with `kubectl` before Helm. Part A has a Helm
  release Secret (`sh.helm.release.v1.cilium.v1`) and `helm upgrade` works on it; Part B has none: Talos only
  creates the inline manifest's objects once, and never updates or deletes them.

| Tuning item | Evidence it is active | Kept |
|---|---|---|
| netkit devices | `Device Mode: netkit` | yes |
| Bandwidth Manager with BBR | `BandwidthManager: EDT with BPF [BBR]` | yes |
| distributed LRU | `cilium-dbg config -a`: `BPFDistributedLRU : true` (no line in `cilium status`) | yes |
| dynamic map-size ratio | `BPF Maps: dynamic sizing: on (ratio: 0.080000)` | yes |
| BPF clock probe | `Clock Source for BPF: jiffies [250 Hz]`, `EnableBPFClockProbe : true` | yes |
| BIG TCP (off on purpose) | `IPv4 BIG TCP: Disabled` | off |

The connectivity test passes with all of them on. This kernel (6.18) is newer than netkit's 6.8 minimum.

### Time taken

| Step | Time |
|---|---|
| `make up` (VMs and Talos, the command returns) | 21 s |
| All nodes `Ready`, no manual step | 148 s after `make up` started |
| `cilium status` fully OK | 268 s after `make up` started |
| `cilium connectivity test` | 16 min 1 s |
| `make down` | 8 s |

### What to remember

- Inline manifests make the network part of the machine config: `make up` ends healthy. Talos creates those
  objects once and never updates them, so a later change goes in with `helm upgrade` or, soon, GitOps.
- The committed render is a guarded file: CI re-renders it and fails on any difference, and a test proves it holds
  no Secret and no PEM block (Hubble's certificates are made inside the cluster by a job).
- Read a failing test as a question about the network, not about the tool. Here a rule on the workstation's
  bridge changed a source address. Encrypting some nodes' traffic hid it; putting the Pod CIDR inside the
  network removed the cause. A passing test is not proof for the part it does not cover (the control plane).
- Keep a tuning item only when you can see it active. Five were checked here, and all five are on.
