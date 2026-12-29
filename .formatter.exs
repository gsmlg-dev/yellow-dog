# Used by "mix format"
[
  inputs: ["mix.exs", "config/*.exs", "scripts/e2e/*.exs"],
  subdirectories: [
    "apps/ex_dns",
    "apps/ex_dhcp",
    "apps/yellow_dog_config_spec",
    "apps/yellow_dog_management",
    "apps/yellow_dog_proxy_rules",
    "apps/yellow_dog_worker"
  ]
]
