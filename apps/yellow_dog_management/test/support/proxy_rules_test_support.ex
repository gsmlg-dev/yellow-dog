defmodule YellowDog.Management.ProxyRulesTestSupport do
  @moduledoc false

  alias YellowDog.Management.ProxyRules
  alias YellowDog.ProxyRules.{Coordinator, Source.Local}

  def start!(tmp_dir, overrides \\ %{}) do
    local = Path.join(tmp_dir, "local")
    File.mkdir_p!(local)
    proxy = Path.join(local, "proxy-list.txt")
    direct = Path.join(local, "direct-list.txt")
    for file <- [proxy, direct], do: File.write!(file, "", [:append])

    %{
      enabled: true,
      initial_fetch: false,
      source_url: "https://rules.example.test/source",
      public_url: "https://rules.example.test",
      local_proxy_list_path: proxy,
      local_direct_list_path: direct,
      state_directory: Path.join(tmp_dir, "state")
    }
    |> Map.merge(overrides)
    |> configure!()

    Enum.each(ProxyRules.children(), &ExUnit.Callbacks.start_supervised!/1)
    # Drain initial reconciliation and its notifications before installing test snapshots.
    Local.snapshots(Local)
    Coordinator.source_metadata()
    ProxyRules.configuration!()
  end

  def configure!(options) do
    previous = Application.fetch_env(:yellow_dog_management, :proxy_rules)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:yellow_dog_management, :proxy_rules)
        {:ok, value} -> Application.put_env(:yellow_dog_management, :proxy_rules, value)
      end
    end)

    Application.put_env(:yellow_dog_management, :proxy_rules, options)
  end
end
