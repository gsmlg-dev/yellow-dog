defmodule YellowDog.ProxyRules.ConfigurationTest do
  use ExUnit.Case, async: true

  alias YellowDog.ProxyRules.Configuration

  @settings %{
    source_url: "https://example.test/list",
    remote_refresh_interval: 60_000,
    remote_connect_timeout: 500,
    remote_receive_timeout: 1_000,
    remote_max_body_size: 4_096,
    retry_min_interval: 100,
    retry_max_interval: 1_000,
    retry_jitter: false,
    local_proxy_list_path: "/tmp/proxy.txt",
    local_direct_list_path: "/tmp/direct.txt",
    local_watch_debounce: 25,
    local_reconciliation_interval: 250,
    state_directory: "/tmp/state",
    cache_control: "public, max-age=60",
    unsupported_rule_sample_limit: 0
  }

  @configuration %Configuration{
    source_url: "https://example.test/list",
    remote_refresh_interval: 60_000,
    remote_connect_timeout: 500,
    remote_receive_timeout: 1_000,
    remote_max_body_size: 4_096,
    retry_min_interval: 100,
    retry_max_interval: 1_000,
    retry_jitter: false,
    local_proxy_list_path: "/tmp/proxy.txt",
    local_direct_list_path: "/tmp/direct.txt",
    local_watch_debounce: 25,
    local_reconciliation_interval: 250,
    state_directory: "/tmp/state",
    cache_control: "public, max-age=60",
    unsupported_rule_sample_limit: 0
  }

  test "builds immutable settings including zero diagnostic samples" do
    settings = Map.put(@settings, :ignored_setting, :ignored)

    assert {:ok, config} = Configuration.new(settings)
    assert config == @configuration
  end

  test "loads immutable overrides without global application settings" do
    assert {:ok, @configuration} = Configuration.load(@settings)
    assert {:ok, @configuration} = Configuration.load(@configuration)
    assert {:ok, defaults} = Configuration.load()
    assert Map.from_struct(defaults) == Configuration.defaults()

    assert {:ok, updated} = Configuration.load(%{remote_refresh_interval: 12_345})
    assert updated == %{defaults | remote_refresh_interval: 12_345}
  end

  test "separates watched lists from durable state" do
    root = "/var/lib/yellow-dog/proxy-rules"
    defaults = Configuration.defaults()
    assert defaults.local_proxy_list_path == root <> "/local/proxy-list.txt"
    assert defaults.local_direct_list_path == root <> "/local/direct-list.txt"
    assert defaults.state_directory == root <> "/state"
  end

  test "invalid overrides fail before startup" do
    for {key, value} <- [
          source_url: "file:///etc/passwd",
          source_url: "https://user:secret@example.test/list",
          remote_refresh_interval: :infinity,
          remote_connect_timeout: -1,
          remote_receive_timeout: 4_294_967_296,
          remote_max_body_size: 0,
          retry_min_interval: 0,
          retry_max_interval: 0,
          retry_jitter: "false",
          local_watch_debounce: nil,
          local_reconciliation_interval: 1.5,
          state_directory: " ",
          local_proxy_list_path: "",
          local_direct_list_path: "/tmp/\0direct",
          cache_control: "public\r\nX-Injected: yes",
          unsupported_rule_sample_limit: -1
        ] do
      assert {:error, {:invalid_setting, ^key}} = Configuration.load(%{key => value})
    end

    assert {:error, {:invalid_setting, :local_direct_list_path}} =
             Configuration.load(%{local_proxy_list_path: "same", local_direct_list_path: "same"})

    assert {:error, {:invalid_setting, :unknown_key}} = Configuration.load(%{unknown: true})
    assert {:error, {:invalid_setting, :configuration}} = Configuration.load(nil)
  end

  test "rejects a map missing validated settings" do
    assert {:error, {:missing_setting, :source_url}} = Configuration.new(%{})
  end

  test "accepts the persistence ceiling for remote bodies" do
    ceiling = 64 * 1024 * 1024

    assert Configuration.max_remote_body_size() == ceiling

    assert {:ok, %Configuration{remote_max_body_size: ^ceiling}} =
             Configuration.new(%{@settings | remote_max_body_size: ceiling})
  end

  test "rejects a remote body limit above the persistence ceiling" do
    above_ceiling = Configuration.max_remote_body_size() + 1

    assert {:error, {:invalid_setting, :remote_max_body_size}} =
             Configuration.new(%{@settings | remote_max_body_size: above_ceiling})
  end

  test "caps persisted diagnostic samples at one thousand" do
    assert {:ok, %Configuration{unsupported_rule_sample_limit: 1_000}} =
             Configuration.new(%{@settings | unsupported_rule_sample_limit: 1_000})

    assert {:error, {:invalid_setting, :unsupported_rule_sample_limit}} =
             Configuration.new(%{@settings | unsupported_rule_sample_limit: 1_001})
  end

  test "rejects a retry range whose maximum is below its minimum" do
    assert {:error, {:invalid_setting, :retry_interval_range}} =
             Configuration.new(%{
               @settings
               | retry_min_interval: 1_001,
                 retry_max_interval: 1_000
             })
  end

  test "declares the supported diagnostic sample range" do
    assert {:type, _, :range, [{:integer, _, 0}, {:integer, _, 1_000}]} =
             field_type(:unsupported_rule_sample_limit)
  end

  test "declares the remote body limit as bounded by the persistence ceiling" do
    assert {:type, _, :range, [{:integer, _, 1}, {:integer, _, 67_108_864}]} =
             field_type(:remote_max_body_size)
  end

  defp field_type(key) do
    assert {:ok, types} = Code.Typespec.fetch_types(Configuration)

    assert {:type, {:t, {:type, _, :map, fields}, []}} =
             Enum.find(types, &match?({:type, {:t, _, []}}, &1))

    Enum.find_value(fields, fn
      {:type, _, :map_field_exact, [{:atom, _, ^key}, field]} -> field
      _ -> nil
    end)
  end
end
