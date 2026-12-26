defmodule YellowDog.Management.ProxyRulesTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias YellowDog.Management.{ProxyRules, ProxyRulesTestSupport}
  alias YellowDog.ManagementUI.ProxyRulesTelemetryBridge
  alias YellowDog.ProxyRules, as: Rules

  @endpoint YellowDog.ManagementUI.Endpoint
  @prefix "YELLOW_DOG_MANAGEMENT_PROXY_RULES_"

  defmodule FixtureTransport do
    @behaviour YellowDog.ProxyRules.Transport

    @impl true
    def get("https://rules.example.test/source", _headers, _options) do
      {:ok, %{status: 200, headers: [], body: Base.encode64("||remote.example^\n")}}
    end
  end

  test "disabled management starts no pipeline and ignores dormant settings" do
    ProxyRulesTestSupport.configure!(%{enabled: false, source_url: "invalid"})
    refute ProxyRules.enabled?()
    assert ProxyRules.children() == []
    assert response(get(build_conn(), "/api/proxy-rules/proxy-list/raw"), 404)
  end

  test "deployment overrides are typed and validated before the enabled children start" do
    ProxyRulesTestSupport.configure!(%{})
    set_env("ENABLED", "1")
    set_env("PUBLIC_URL", "https://rules.example.test:7443")
    set_env("REMOTE_REFRESH_INTERVAL", "32000")
    set_env("RETRY_JITTER", "false")
    set_env("CACHE_CONTROL", "no-cache")

    assert [{YellowDog.ProxyRules.Supervisor, opts}, ProxyRulesTelemetryBridge] =
             ProxyRules.children()

    assert opts[:configuration].remote_refresh_interval == 32_000
    refute opts[:configuration].retry_jitter
    assert ProxyRules.cache_control() == "no-cache"
    assert ProxyRules.public_url() == "https://rules.example.test:7443"

    System.put_env(@prefix <> "REMOTE_REFRESH_INTERVAL", "32s")
    assert_raise ArgumentError, ~r/REMOTE_REFRESH_INTERVAL/, &ProxyRules.children/0
    System.put_env(@prefix <> "REMOTE_REFRESH_INTERVAL", "0")
    assert_raise ArgumentError, ~r/remote_refresh_interval/, &ProxyRules.children/0
    System.put_env(@prefix <> "ENABLED", "maybe")
    assert_raise ArgumentError, ~r/ENABLED/, &ProxyRules.children/0
  end

  test "public URL must be an origin without user information or a path" do
    for url <- ["https://user@rules.test", "https://rules.test/files", "file:///tmp/rules"] do
      ProxyRulesTestSupport.configure!(%{enabled: true, public_url: url})
      assert_raise ArgumentError, ~r/PUBLIC_URL/, &ProxyRules.children/0
    end
  end

  @tag :tmp_dir
  test "a local edit republishes the downloaded list without another remote fetch", %{
    tmp_dir: dir
  } do
    settings = ProxyRulesTestSupport.start!(dir, %{transport: FixtureTransport})
    Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, ProxyRulesTelemetryBridge.topic())
    assert {:ok, :accepted} = Rules.refresh()
    assert_receive {:proxy_rules_status_changed, %{artifact_size: _, generation: first}, _}, 5_000

    path = "/api/proxy-rules/proxy-list/raw"
    assert response(get(build_conn(), path), 200) =~ "remote.example"
    assert {:ok, _} = Rules.add_local_proxy_domains("local.example\n")
    assert_receive {:proxy_rules_status_changed, %{artifact_size: _, generation: next}, _}, 5_000
    assert next > first

    conn = get(build_conn(), path)

    assert Plug.Conn.get_resp_header(conn, "x-proxy-rules-generation") == [
             Integer.to_string(next)
           ]

    assert response(conn, 200) =~ "local.example"
    assert conn.resp_body =~ "remote.example"
    assert File.read!(settings.local_proxy_list_path) == "local.example\n"
  end

  defp set_env(key, value) do
    key = @prefix <> key
    previous = System.get_env(key)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)

    System.put_env(key, value)
  end
end
