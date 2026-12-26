defmodule YellowDog.ProxyRules.ApplicationTest do
  use ExUnit.Case, async: false

  alias YellowDog.ProxyRules
  alias YellowDog.ProxyRules.Source.{Local, Remote}

  test "starting the library application alone leaves the pipeline stopped" do
    assert {:ok, _} = Application.ensure_all_started(:yellow_dog_proxy_rules)
    refute Process.whereis(ProxyRules.Supervisor)
    refute Process.whereis(Remote)
    assert {:error, :not_ready} == ProxyRules.get_artifact(:proxy, :raw)
    assert {:error, :not_available} == ProxyRules.refresh()
  end

  @tag :tmp_dir
  test "the owner explicitly starts the one-for-one supervision tree", %{tmp_dir: dir} do
    start_supervised!(ProxyRules.TestRuntime.child_spec(dir))

    assert is_pid(Process.whereis(ProxyRules.Supervisor))
    assert is_pid(Process.whereis(ProxyRules.TaskSupervisor))
    assert is_pid(Process.whereis(ProxyRules.Store))
    assert is_pid(Process.whereis(ProxyRules.Source.Remote))
    assert is_pid(Process.whereis(ProxyRules.Source.Local))
    assert is_pid(Process.whereis(ProxyRules.Coordinator))

    assert %{active: 5, specs: 5, supervisors: 1, workers: 4} =
             Supervisor.count_children(YellowDog.ProxyRules.Supervisor)

    assert %{} = Local.snapshots(Local)
    assert is_nil(Remote.snapshot(Remote))
    assert %{timer: nil, active_task: nil} = :sys.get_state(Remote)
    refute_received {:transport_request, _, _, _, _}

    assert {:ok, :accepted} = ProxyRules.refresh()
    assert_receive {:transport_request, task, "https://example.test/gfwlist.txt", [], _}
    send(task, {:transport_response, {:error, :connection_failed}})
  end

  @tag :tmp_dir
  test "owner overrides apply before the initial fetch", %{tmp_dir: dir} do
    {supervisor, options} = ProxyRules.TestRuntime.child_spec(dir)
    settings = Map.from_struct(options[:configuration]) |> Map.put(:remote_receive_timeout, 123)

    start_supervised!(
      {supervisor, Keyword.merge(options, configuration: settings, initial_fetch: true)}
    )

    assert_receive {:transport_request, task, _, [], %{receive_timeout: 123}}
    send(task, {:transport_response, {:error, :connection_failed}})
  end
end
