# 08. A network policy that breaks DNS

## Goal

Break name resolution on purpose with a default-deny egress NetworkPolicy that has no DNS rule, find the cause the way a learner would (the Pod's error, Hubble's dropped flows, the policy), fix it with a rule to kube-dns on port 53 (UDP and TCP), and delete the namespace. Exercise 7 of step 6.

## Commands

All from the repository root, with the orrery kubeconfig (the default kubeconfig points at another cluster):

```
cd ~/Documents/projects/k8s/repo/orrery
K="kubectl --kubeconfig $HOME/.local/state/orrery/kubeconfig"

# 1. A namespace the Pod Security level restricted, and a client Pod (busybox by digest; the image policy covers only `app`).
$K create namespace drill
$K label namespace drill pod-security.kubernetes.io/enforce=restricted
$K -n drill apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata: {name: client, namespace: drill}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
EOF
$K -n drill wait --for=condition=Ready pod/client --timeout=120s
$K -n drill exec client -- nslookup kubernetes.default.svc.cluster.local

# 2. The break: default-deny egress, no rules.
$K -n drill apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-egress, namespace: drill}
spec: {podSelector: {}, policyTypes: [Egress]}
EOF

# 3. Diagnose.
$K -n drill exec client -- nslookup -timeout=3 -retry=1 kubernetes.default.svc.cluster.local
NODE=$($K -n drill get pod client -o jsonpath='{.spec.nodeName}')
AGENT=$($K -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=$NODE -o name)
$K -n kube-system exec $AGENT -c cilium-agent -- hubble observe --namespace drill --verdict DROPPED --last 10
$K -n drill get networkpolicy
$K -n drill exec client -- cat /etc/resolv.conf

# 4. The fix: egress to the kube-dns Pods on port 53, UDP and TCP.
$K -n drill apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns-egress, namespace: drill}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
EOF
$K -n drill exec client -- nslookup kubernetes.default.svc.cluster.local

# 5. The TCP half of the rule (busybox nslookup has no TCP mode): the kube-dns ClusterIP on 53 (open), on 9153 (still blocked).
IP=$($K -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')
$K -n drill exec client -- nc -z -w 2 $IP 53
$K -n drill exec client -- nc -z -w 2 $IP 9153

# 6. Clean up.
$K delete namespace drill --wait=true
```

Hubble is the one inside the Cilium agent (there is no `hubble` CLI in `.tools`); run it in the agent on the client Pod's node, because `ds/cilium` picks one at random.

## Expected

- Before the policy, `nslookup` answers `10.96.0.1`.
- After it, `;; connection timed out; no servers could be reached`, and `wget` says `bad address`.
- Hubble shows, for each of the three CoreDNS Pods, port 53: `drill/client:41069 (ID:22900) <> kube-system/coredns-68c8769b4f-lwm9h:53 (ID:40501) policy-verdict:none EGRESS DENIED (UDP)` and `... Policy denied DROPPED (UDP)`.
- `get networkpolicy` lists one policy, `default-deny-egress`, with no `egress:` rules; `/etc/resolv.conf` names `10.96.0.10`, the kube-dns Service.
- After the fix `nslookup` answers again; `nc -z` to `10.96.0.10:53` exits 0 and to `:9153` exits 1; any other egress (`wget` to the API Service) still times out.

## What happened

2026-12-10, UTC, on the live cluster; nothing was changed in the repository's GitOps.

- A namespace `drill` already existed (8 h old, empty, left by an earlier drill); it was reused and deleted at the end of each run.
- 05:08:14 the policy was applied; 05:08:17 `nslookup` timed out after 3 s; 05:08:26 Hubble's output named the cause (UDP 53 to each CoreDNS Pod, `EGRESS DENIED`) and `get networkpolicy` showed the deny-all with no DNS rule; 05:08:33 the fix was applied; 05:08:35 resolution worked.
- **21 s from policy to working again is an agent's command latency, not a learner's time.** The agent already knew the cause. A person reading Hubble's output for the first time will need minutes. What the number does show is that the diagnosis takes three commands, not a hunt: the Pod's error, `hubble observe --verdict DROPPED`, the policy.
- Hubble was already enabled with metrics (`addons/cilium/values.yaml`); nothing was enabled for the drill.
- The TCP half (re-run 05:18): before the policy `nc -z -w 2 10.96.0.10 53` exit 0; with the deny-all, exit 1; with the fix, exit 0; port 9153 (the metrics port, not in the rule) exit 1. The first run could not test it, because the busybox 1.37 `nslookup` has no TCP mode.
- The fix names the kube-dns Pods by label and the namespace by `kubernetes.io/metadata.name`. Hubble's drops are to the Pod addresses (the Service's cluster IP is translated before the policy), so the rule matches Pods, not the Service address.

## Time taken

The first run took 36 s of commands (05:08:02 to 05:08:38: the Pod running in 3 s, the break to the fix 19 s, the clean-up 3 s); the TCP re-run about 25 s (05:18:16 to 05:18:24 for the checks). The numbers are an agent's.

## What to remember

- A default-deny egress policy denies DNS too. Every such policy needs a rule to the kube-dns Pods on 53, UDP and TCP (TCP for big answers and for retries).
- The symptom is a timeout, not a refusal: `nslookup` waits, then "no servers could be reached". A timeout with names that worked before the policy is the signature.
- `hubble observe --verdict DROPPED` in the agent of the Pod's node names the denied flow in one command; without Hubble, `cilium monitor --type drop` in the same agent does.
- See the runbook entry [DNS times out after a network policy change](../docs/operations/troubleshooting.md#dns-times-out-after-a-network-policy-change).
