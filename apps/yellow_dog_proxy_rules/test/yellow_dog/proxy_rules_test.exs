defmodule YellowDog.ProxyRulesTest do
  use ExUnit.Case, async: false

  alias YellowDog.ProxyRules

  alias YellowDog.ProxyRules.{
    Compiler,
    LocalDomainBatch,
    Output,
    Store
  }

  alias YellowDog.ProxyRules.Source.Local

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!(ProxyRules.TestRuntime.child_spec(dir))
    :ok
  end

  test "returns not-ready for every valid artifact lookup before publication" do
    for list <- [:proxy, :direct], format <- [:raw, :squid, :clash] do
      assert {:error, :not_ready} == ProxyRules.get_artifact(list, format)
      assert {:error, :not_ready} == ProxyRules.get_artifact_response(list, format)
    end
  end

  test "returns not-found when the current snapshot lacks rendered outputs" do
    :sys.replace_state(Store, fn state ->
      :ets.insert(:yellow_dog_proxy_rules_store, {:current, %{}})
      state
    end)

    assert {:error, :not_found} == ProxyRules.get_artifact(:proxy, :raw)
  end

  test "rejects unsupported list and renderer identifiers" do
    assert {:error, :not_found} == ProxyRules.get_artifact(:unknown, :raw)
    assert {:error, :not_found} == ProxyRules.get_artifact(:proxy, :unknown)
    assert {:error, :not_found} == ProxyRules.get_artifact_response(:unknown, :raw)
    assert {:error, :not_found} == ProxyRules.get_artifact_response(:proxy, :unknown)
  end

  test "returns a typed output from one complete current snapshot" do
    assert {:ok, snapshot} =
             Compiler.compile(
               %{
                 remote: Base.encode64("||remote.example^\n"),
                 local_proxy: "proxy.example\n",
                 local_direct: "direct.example\n"
               },
               generation: 42,
               compiled_at: ~U[2026-07-23 00:00:00Z],
               sample_limit: 2
             )

    :sys.replace_state(Store, fn state ->
      :ets.insert(:yellow_dog_proxy_rules_store, {:current, snapshot})
      state
    end)

    assert {:ok, %Output{body: body}} = ProxyRules.get_artifact(:proxy, :raw)
    assert body =~ "proxy.example"
  end

  test "returns generation and output from the same current snapshot" do
    assert {:ok, snapshot} =
             Compiler.compile(
               %{
                 remote: Base.encode64("||remote.example^\n"),
                 local_proxy: "proxy.example\n",
                 local_direct: "direct.example\n"
               },
               generation: 43,
               compiled_at: ~U[2026-07-23 00:00:00Z],
               sample_limit: 2
             )

    :sys.replace_state(Store, fn state ->
      :ets.insert(:yellow_dog_proxy_rules_store, {:current, snapshot})
      state
    end)

    assert {:ok, %{generation: 43, output: %Output{body: body}}} =
             ProxyRules.get_artifact_response(:direct, :raw)

    assert body =~ "direct.example"
  end

  test "reports not-ready metadata without fabricated counts" do
    assert {:ok, %{readiness: readiness, sources: sources}} = ProxyRules.metadata()
    assert readiness in [:not_ready, :refreshing, :stale, :ready]

    assert %{
             remote_gfwlist: %{label: "Remote GFWList"},
             local_proxy: %{label: "Local proxy list"},
             local_direct: %{label: "Local direct list"}
           } = sources
  end

  test "accepts a refresh while the source service is available" do
    assert {:ok, :accepted} == ProxyRules.refresh()
    assert_receive {:transport_request, task, _, _, _}
    send(task, {:transport_response, {:error, :connection_failed}})
  end

  test "adds local proxy domains through the facade and returns bounded validation failures", %{
    tmp_dir: dir
  } do
    %{proxy: proxy_path} = install_local_mutation_state(dir)

    assert {:ok,
            %{
              added_count: 1,
              added_domains: ["new.example"],
              durability: :confirmed,
              reconciliation: :ok
            }} = ProxyRules.add_local_proxy_domains("*.new.example\n")

    assert File.read!(proxy_path) == "existing.example\nnew.example\n"

    assert {:error, {:invalid_batch, [%{line: 1, reason: :url_not_allowed}]}} =
             ProxyRules.add_local_proxy_domains("https://bad.example\n")

    assert {:error, {:invalid_batch, [%{line: 1, reason: :trailing_dot_not_allowed}]}} =
             ProxyRules.add_local_proxy_domains("bad.example.\n")

    too_many =
      1..(LocalDomainBatch.max_distinct_domains() + 1)
      |> Enum.map_join("\n", &"domain#{&1}.example")

    assert {:error, :too_many_domains} = ProxyRules.add_local_proxy_domains(too_many)
    assert {:error, {:invalid_batch, []}} = ProxyRules.add_local_proxy_domains(:not_binary)
  end

  test "forwards only bounded writer failures through the facade", %{tmp_dir: dir} do
    _paths = install_local_mutation_state(dir)

    for reason <- [
          :permission_denied,
          :open_failed,
          :write_failed,
          :sync_failed,
          :close_failed,
          :mode_failed,
          :rename_failed,
          :invalid_target,
          :target_probe_failed
        ] do
      :sys.replace_state(Local, fn state ->
        %{state | writer: fn _path, _content -> {:error, reason} end}
      end)

      assert {:error, ^reason} = ProxyRules.add_local_proxy_domains("new.example\n")
    end
  end

  test "forwards bounded direct writer failures through the facade", %{tmp_dir: dir} do
    %{proxy: proxy_path, direct: direct_path} = install_local_mutation_state(dir)

    for reason <- [
          :permission_denied,
          :open_failed,
          :write_failed,
          :sync_failed,
          :close_failed,
          :mode_failed,
          :rename_failed,
          :invalid_target,
          :target_probe_failed
        ] do
      :sys.replace_state(Local, fn state ->
        %{state | writer: fn _path, _content -> {:error, reason} end}
      end)

      assert {:error, ^reason} = ProxyRules.add_local_direct_domains("new.example\n")
      assert File.read!(proxy_path) == "existing.example\n"
      assert File.read!(direct_path) == "direct.example\n"
      assert Process.alive?(Process.whereis(Local))
    end
  end

  test "adds local direct domains through the facade with bounded validation", %{tmp_dir: dir} do
    %{proxy: proxy_path, direct: direct_path} = install_local_mutation_state(dir)

    assert {:ok,
            %{
              added_count: 1,
              added_domains: ["new.example"],
              durability: :confirmed,
              reconciliation: :ok
            }} = ProxyRules.add_local_direct_domains("*.new.example\n")

    assert File.read!(direct_path) == "direct.example\nnew.example\n"
    assert File.read!(proxy_path) == "existing.example\n"

    assert {:error, {:invalid_batch, [%{line: 1, reason: :url_not_allowed}]}} =
             ProxyRules.add_local_direct_domains("https://bad.example\n")

    assert {:error, {:invalid_batch, []}} = ProxyRules.add_local_direct_domains(:not_binary)
  end

  test "reports local mutation unavailable instead of exiting with the source service" do
    {server, monitor} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    send(server, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^server, :normal}

    assert {:error, :not_available} =
             ProxyRules.add_local_proxy_domains("new.example\n", server, 10)

    assert {:error, :not_available} =
             ProxyRules.add_local_direct_domains("new.example\n", server, 10)
  end

  test "preserves an unknown timeout outcome through the facade" do
    test_process = self()

    server =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:add_domains, :proxy, "new.example\n"}} ->
            send(test_process, :mutation_received)
            Process.sleep(50)
            GenServer.reply(from, {:ok, %{added_count: 1}})
        end
      end)

    assert {:error, :outcome_unknown} =
             ProxyRules.add_local_proxy_domains("new.example\n", server, 10)

    assert_receive :mutation_received
    monitor = Process.monitor(server)
    assert_receive {:DOWN, ^monitor, :process, ^server, :normal}
  end

  test "preserves an unknown direct timeout outcome through the facade" do
    test_process = self()

    server =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:add_domains, :direct, "new.example\n"}} ->
            send(test_process, :mutation_received)
            Process.sleep(50)
            GenServer.reply(from, {:ok, %{added_count: 1}})
        end
      end)

    assert {:error, :outcome_unknown} =
             ProxyRules.add_local_direct_domains("new.example\n", server, 10)

    assert_receive :mutation_received
    monitor = Process.monitor(server)
    assert_receive {:DOWN, ^monitor, :process, ^server, :normal}
  end

  test "pages remote GFWList and both local source snapshots through the facade", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "proxy.txt"), "proxy.example\n")
    File.write!(Path.join(dir, "direct.txt"), "direct.example\n")
    assert :ok = Local.reconcile(Local)

    handler = {__MODULE__, self()}
    event = [:yellow_dog, :proxy_rules, :artifact, :publication]
    :ok = :telemetry.attach(handler, event, &__MODULE__.report_publication/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, :accepted} = ProxyRules.refresh()
    assert_receive {:transport_request, task, _, _, _}
    body = Base.encode64("||example.com^\n")
    send(task, {:transport_response, {:ok, %{status: 200, headers: [], body: body}}})
    assert_receive :published, 5_000

    assert {:ok,
            %{
              source: :remote_gfwlist,
              total_lines: 1,
              lines: ["||example.com^"],
              ends_with_newline: true
            }} =
             ProxyRules.get_source_page(:remote_gfwlist, nil, line_limit: 10)

    assert {:ok,
            %{
              source: :local_proxy,
              total_lines: 1,
              lines: ["proxy.example"],
              ends_with_newline: true
            }} =
             ProxyRules.get_source_page(:local_proxy, nil, line_limit: 10)

    assert {:ok,
            %{
              source: :local_direct,
              total_lines: 1,
              lines: ["direct.example"],
              ends_with_newline: true
            }} =
             ProxyRules.get_source_page(:local_direct, nil, line_limit: 10)
  end

  test "reports refresh unavailable while the coordinator is unavailable" do
    assert :ok =
             Supervisor.terminate_child(
               YellowDog.ProxyRules.Supervisor,
               YellowDog.ProxyRules.Coordinator
             )

    assert {:error, :not_available} == ProxyRules.refresh()
    assert {:error, :not_available} == ProxyRules.get_source_page(:remote_gfwlist)
    assert {:ok, metadata} = ProxyRules.metadata()
    refute Map.has_key?(metadata, :sources)
  end

  def report_publication(_name, _measurements, _metadata, pid), do: send(pid, :published)

  defp install_local_mutation_state(dir) do
    proxy_path = Path.join(dir, "proxy.txt")
    direct_path = Path.join(dir, "direct.txt")
    File.write!(proxy_path, "existing.example\n")
    File.write!(direct_path, "direct.example\n")

    assert :ok = Local.reconcile(Local)

    %{proxy: proxy_path, direct: direct_path}
  end
end
