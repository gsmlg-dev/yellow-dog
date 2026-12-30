defmodule YellowDog.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "1.8.0",
      start_permanent: Mix.env() == :prod,
      description: "Independent YellowDog Management and TOML-driven Worker",
      apps: [
        :yellow_dog_config_spec,
        :yellow_dog_management,
        :yellow_dog_worker,
        :ex_dns,
        :ex_dhcp,
        :yellow_dog_whois,
        :yellow_dog_mac,
        :yellow_dog_proxy_rules
      ],
      releases: [
        yellow_dog_management: [
          steps: [&management_assets/1, :assemble],
          include_executables_for: [:unix],
          rel_templates_path: "rel/management",
          runtime_config_path: "apps/yellow_dog_management/config/runtime.exs",
          applications: [yellow_dog_management: :permanent]
        ],
        yellow_dog_worker: [
          include_executables_for: [:unix],
          rel_templates_path: "rel/phase1",
          runtime_config_path: "apps/yellow_dog_worker/config/runtime.exs",
          applications: [yellow_dog_worker: :permanent]
        ]
      ],
      dialyzer: dialyzer(),
      aliases: aliases(),
      docs: docs(),
      deps: deps()
    ]
  end

  # Dependencies listed here are available only for this
  # project and cannot be accessed from applications inside
  # the apps folder.
  #
  # Run "mix help deps" for examples and options.
  defp deps do
    [
      # Shared dependencies for all apps
      {:telemetry, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0", override: true},
      {:toml, "~> 0.7"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp dialyzer do
    [
      plt_core_path: "priv/plts",
      plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
      plt_add_deps: :apps_direct,
      plt_add_apps: [:public_key],
      flags: [
        "-Werror_handling",
        "-Wextra_return",
        "-Wmissing_return",
        "-Wunknown",
        "-Wunmatched_returns",
        "-Wunderspecs"
      ]
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md"],
      source_url: "https://github.com/gsmlg-app/yellow-dog.git",
      source_ref: "v1.1.2"
    ]
  end

  defp aliases do
    [
      "assets.setup": [&assets_setup/1],
      "assets.build": [&assets_build/1],
      "assets.deploy": ["assets.build"],
      test: ["cmd mix test"],
      lint: ["cmd mix lint"],
      credo: ["cmd mix credo --strict"],
      dialyzer: ["cmd mix dialyzer"],
      "ecto.setup": ["do --app yellow_dog_management cmd mix ecto.setup"],
      "management.run": ["assets.build", "do --app yellow_dog_management cmd mix run --no-halt"],
      "worker.run": ["cmd --app yellow_dog_worker mix run --no-halt"]
    ]
  end

  defp management_assets(release) do
    Mix.Task.run("assets.deploy")
    release
  end

  defp assets_setup(_) do
    if Mix.env() == :assets do
      Mix.Task.run("compile")
      Mix.Task.run("npm.ci")
    else
      run_assets("assets.setup")
    end
  end

  defp assets_build(_) do
    static = "apps/yellow_dog_management/priv/static"

    cond do
      source = System.get_env("YELLOW_DOG_MANAGEMENT_ASSETS") ->
        for file <- ~w(management.css management-live.js) do
          File.cp!(Path.join(source, file), Path.join(static, file))
        end

      Mix.env() == :assets ->
        Mix.Task.run("assets.setup")
        outdir = Path.join(Mix.Project.build_path(), "management")
        Mix.Task.run("duskmoon_bundler.build", ["yellow_dog_management", "--outdir", outdir])
        File.cp!(Path.join(outdir, "css/app.css"), Path.join(static, "management.css"))
        File.cp!(Path.join(outdir, "js/app.js"), Path.join(static, "management-live.js"))

      true ->
        run_assets("assets.build")
    end
  end

  defp run_assets(task) do
    env = [{"MIX_ENV", "assets"}, {"MIX_BUILD_PATH", nil}]

    if Mix.shell().cmd("mix " <> task, env: env) != 0 do
      Mix.raise("Management asset build failed")
    end
  end
end
