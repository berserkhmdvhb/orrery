# 2026-12-14 (scripts hardening, task 10d): resource names moved to NAMING.md N6.2. Remove this file after both environments have applied this (tracked in OPEN.md).

moved {
  from = talos_machine_configuration_apply.node
  to   = talos_machine_configuration_apply.this
}

moved {
  from = terraform_data.endpoint
  to   = terraform_data.this
}
