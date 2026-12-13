# 2026-12-14 (scripts hardening, task 10d): resource names moved to NAMING.md N6.2. Remove this file after both environments have applied this (tracked in OPEN.md).

moved {
  from = terraform_data.node_checks
  to   = terraform_data.this
}

moved {
  from = libvirt_network.net
  to   = libvirt_network.this
}

moved {
  from = libvirt_pool.pool
  to   = libvirt_pool.this
}

moved {
  from = libvirt_domain.node
  to   = libvirt_domain.this
}
