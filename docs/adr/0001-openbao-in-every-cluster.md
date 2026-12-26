# 1. Every cluster has its own OpenBao for its secrets

**Status:** accepted. **Date:** 2026-12-19; as built, 2026-12-26.

## Context

The lab, the clusters at a cloud provider and a cluster at another company need one way to keep secrets, under an open licence. Random
values that a script writes straight into Kubernetes Secrets work on one cluster only and are gone with it. A cloud's own secret store
ties the apps to that cloud.

## Decision

- **One OpenBao per cluster,** three replicas where there are three nodes, with integrated storage. No cluster needs another one's.
- **Apps never talk to it.** External Secrets copies the values into Kubernetes Secrets, with one login and one policy per namespace.
- **The configuration is files in git,** written by a job inside the cluster. No CI job can log in.
- **It opens itself:** with the cloud's key service where there is one, with a static key on the lab.
- **An encrypted snapshot leaves for another company** every six hours, and a restore is rehearsed every quarter.
- **What brings OpenBao back stays outside it:** its unseal key, the age key and the snapshot's credentials.

## Consequences

- Good: the same chart, policies and runbook everywhere, and a lost cluster can be rebuilt with its secrets.
- Good: when OpenBao is down, running apps keep their Secrets. New values and rotations wait.
- Bad: one more thing to patch in each cluster. It had 47 advisories in the 12 months before the decision, so updates have a
  [procedure](../operations/openbao.md#update-an-openbao-version) with time limits.
- Bad: whoever may create Pods or tokens in the namespace `openbao` is as powerful as its administrator.
- Bad: the lab's static key protects disks and copies, not against an administrator of the lab.

## Alternatives considered

- **One central OpenBao:** every cluster would need a network path to it, and its outage would touch all of them.
- **CI writes the policies:** it would need a public endpoint, and could give itself the right to read.
- **The cloud's secret store:** another one for each company, and none on the lab.

## Links

[The runbook](../operations/openbao.md), [the values](../../gitops/values/openbao.yaml), [the manifests](../../gitops/openbao/),
[the certificate authority](../../records/0016-openbao-ca.md).
