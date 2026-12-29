import Config

import_config "../apps/yellow_dog_management/config/config.exs"
import_config "../apps/yellow_dog_worker/config/config.exs"

config :logger, level: if(config_env() == :test, do: :warning, else: :info)

if config_env() == :assets do
  config :duskmoon_bundler, :yellow_dog_management,
    root: "apps/yellow_dog_management/assets",
    entry: "apps/yellow_dog_management/assets/app.js",
    format: :esm,
    hash: false,
    code_splitting: false,
    sourcemap: false,
    tailwind: [css: "apps/yellow_dog_management/assets/management.css", sources: []]
end
