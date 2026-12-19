defmodule YellowDog.Worker.DnsLifecycleLogTest do
  use ExUnit.Case, async: false
  import YellowDog.Worker.Test.DnsLogHelpers
  alias YellowDog.ConfigSpec
  alias YellowDog.Worker.ServiceManager

  @loopback {127, 0, 0, 1}

  setup do
    enable_dns_log()
    id = "dns-log-#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), id)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, plan} = ConfigSpec.decode(File.read!(Path.expand("../examples/plan.toml", __DIR__)))
    plan = put_in(plan, ["services", Access.at(0), "id"], id)

    manager =
      start_supervised!(
        {ServiceManager, worker_id: plan["worker_id"], source: nil, data_dir: dir}
      )

    %{id: id, manager: manager, plan: plan}
  end

  test "a revision-only commit changes the next request on a live TCP session", ctx do
    {socket, port} = listener()
    :gen_tcp.close(socket)

    config = %{
      "listen" => %{"mode" => "specific", "addresses" => ["127.0.0.1"]},
      "allow_query" => ["127.0.0.0/8"],
      "transports" => %{"udp" => %{"enabled" => false}, "tcp" => %{"port" => port}}
    }

    plan = put_in(ctx.plan, ["services", Access.at(0), "config"], config)
    assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, plan)
    runtime = ServiceManager.status(ctx.manager).services[ctx.id].runtime_pid
    {:ok, before} = GenServer.call(runtime, :snapshot)
    {:ok, client} = :gen_tcp.connect(@loopback, port, [:binary, active: false, packet: 2], 1000)
    assert_answer(client)

    assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, %{plan | "revision" => 2})
    assert_answer(client)
    :gen_tcp.close(client)
    status = ServiceManager.status(ctx.manager)
    assert status.services[ctx.id].runtime_pid == runtime
    assert status.services[ctx.id].applied == hd(status.desired["services"])
    {:ok, after_commit} = GenServer.call(runtime, :snapshot)
    assert before.cache == after_commit.cache
    assert before.log_metadata.config_revision == 1
    assert after_commit.log_metadata.config_revision == 2

    events = await_dns_events(&(&1[:service_id] == ctx.id and &1.category == :response), 2)
    assert Enum.map(events, & &1.config_revision) == [1, 2]
    assert Enum.all?(events, &(&1.worker_id == "edge-01" and &1.protocol == :tcp))
    assert length(Enum.uniq_by(events, & &1.request_id)) == 2
  end

  test "failed binding reports the attempted revision and recovery restores the old one", ctx do
    {conflict, port} = listener()
    {free, initial} = listener()
    :gen_tcp.close(free)
    plan = put_in(ctx.plan, ["services", Access.at(0), "config", "port"], initial)
    assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, plan)
    target = put_in(%{plan | "revision" => 2}, ["services", Access.at(0), "config", "port"], port)
    assert {:error, %{recovery: :ok}} = ServiceManager.submit_plan(ctx.manager, target)
    :gen_tcp.close(conflict)

    runtime = ServiceManager.status(ctx.manager).services[ctx.id].runtime_pid
    assert {:ok, %{log_metadata: %{config_revision: 1}}} = GenServer.call(runtime, :snapshot)

    assert [%{reason: :apply_failed, config_revision: 2, recovered_revision: 1, result: :ok}] =
             await_dns_events(&(&1[:service_id] == ctx.id and &1.event == :config_recovery), 1)

    assert [%{protocol: :tcp, reason: :eaddrinuse, config_revision: 2, port: ^port}] =
             await_dns_events(&(&1[:service_id] == ctx.id and &1.event == :listener_failed), 1)
  end

  defp listener do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: @loopback])
    {:ok, {_, port}} = :inet.sockname(socket)
    {socket, port}
  end

  defp assert_answer(client) do
    query =
      DNS.Message.new()
      |> DNS.Message.add_question(DNS.Message.Question.new("ns1.example.com.", 1, 1))
      |> DNS.to_iodata()

    assert :ok = :gen_tcp.send(client, query)
    assert {:ok, answer} = :gen_tcp.recv(client, 0, 1000)
    assert [_] = DNS.Message.from_iodata(answer).anlist
  end
end
