defmodule YellowDog.Console.MixProject do
  use Mix.Project

  def project do
    [
      app: :yellow_dog_console,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {YellowDog.Console.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    management_runtime? = Mix.env() != :prod
    service_runtime? = Mix.env() == :test

    [
      {:phoenix, "~> 1.8"},
      {:phoenix_pubsub, "~> 2.1"},
      {:phoenix_live_view, "~> 1.0"},
      {:phoenix_live_dashboard, "~> 0.9"},
      {:duskmoon_bundler_runtime, "~> 10.1"},
      {:duskmoon_bundler, "~> 10.1", runtime: Mix.env() in [:dev, :test]},
      {:duskmoon_phoenix, "~> 2.8"},
      # MDEx 0.16 requires the application to select a Markdown parser.
      {:mdex_native, "~> 0.5"},
      {:hackney, "~> 4.15"},
      {:telemetry_metrics, "~> 1.0", override: true},
      {:telemetry_poller, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:dns_cluster, "~> 0.2"},
      {:gaoxy_http, "~> 0.16"},
      {:websock_adapter, "~> 0.16", hex: :gaoxy_websock_adapter, override: true},
      {:gettext, "~> 1.0"},
      {:ecto, "~> 3.12"},
      {:phoenix_ecto, "~> 4.6"},
      {:toml, "~> 0.7"},

      # YellowDog dependencies
      {:yellow_dog_management_core, in_umbrella: true, runtime: management_runtime?},
      {:yellow_dog_sync, in_umbrella: true},
      {:yellow_dog, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_store, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_mdns, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_dhcpv4, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_dhcpv6, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_dns, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_tasks, in_umbrella: true, runtime: service_runtime?},
      {:geo_ip_db, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_fingerprint, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_netboot, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_identity, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_dns_provider, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_dhcp_client, in_umbrella: true, runtime: service_runtime?},
      {:yellow_dog_whois, in_umbrella: true},
      {:yellow_dog_mac, in_umbrella: true},

      # Development and test dependencies
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:floki, "~> 0.38", only: :test},
      {:lazy_html, "~> 0.1"}
    ]
  end

  defp aliases do
    bundle =
      "duskmoon_bundler.build yellow_dog_console --entry assets/js/app.js " <>
        "--tailwind --tailwind-css assets/css/app.css --resolve-dir ../../deps"

    [
      lint: ["credo --strict", "dialyzer"],
      setup: ["deps.get", "assets.setup", "assets.build"],
      # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#153
      "assets.setup": ["npm.install"],
      "assets.build": ["compile", bundle],
      "assets.deploy": [bundle <> " --minify", "phx.digest"],
      precommit: ["compile --warning-as-errors", "deps.unlock --unused", "format", "test"]
    ]
  end
end
