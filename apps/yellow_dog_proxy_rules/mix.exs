defmodule YellowDog.ProxyRules.MixProject do
  use Mix.Project

  def project do
    [
      app: :yellow_dog_proxy_rules,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      aliases: [lint: ["credo --strict", "dialyzer"]],
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :inets]
    ]
  end

  defp deps do
    [
      {:http_fetch, "~> 1.0"},
      {:file_system, "~> 1.1"},
      {:idna, "~> 8.0"},
      {:telemetry, "~> 1.4"},
      {:stream_data, "~> 1.4", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end
end
