defmodule YellowDog.Worker.DnsLifecycleLogTest do
  use ExUnit.Case, async: false
  import YellowDog.Worker.Test.DnsLogHelpers
  alias DNS.Message
  alias YellowDog.ConfigSpec
  alias YellowDog.Worker.ServiceManager
  alias YellowDog.Worker.Test.FakeDnsServer

  @loopback {127, 0, 0, 1}

  setup do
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
    enable_dns_log()
    {socket, port} = listener()
    :gen_tcp.close(socket)

    plan = put_in(ctx.plan, ["services", Access.at(0), "config"], config(:transports, port))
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

  for shape <- [:listen_address, :transports] do
    test "a logging-only commit preserves #{shape} listeners, live TCP and cached answers", ctx do
      zone = forward_zone()
      {socket, port} = listener()
      :gen_tcp.close(socket)

      config =
        config(unquote(shape), port)
        |> Map.put("forward_zones", [zone])
        |> Map.put("logging", %{"categories" => ["response"], "sample_ppm" => 1_000_000})

      plan = put_in(ctx.plan, ["services", Access.at(0), "config"], config)
      assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, plan)
      before = ServiceManager.status(ctx.manager).services[ctx.id]
      {:ok, client} = :gen_tcp.connect(@loopback, port, [:binary, active: false, packet: 2], 1000)
      assert_answer(client, "a.corp.test.")
      assert_receive :forwarded
      events = &(&1[:service_id] == ctx.id)

      assert [%{event: :response, cache: :miss, config_revision: 1}] = await_dns_events(events, 1)

      policy = %{
        "categories" => ~w(general query response),
        "sample_ppm" => 1_000_000,
        "slow_ms" => 0
      }

      target =
        put_in(%{plan | "revision" => 2}, ["services", Access.at(0), "config", "logging"], policy)

      assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, target)
      assert_answer(client, "a.corp.test.")
      refute_received :forwarded

      status = ServiceManager.status(ctx.manager)
      active = status.services[ctx.id]
      assert active.runtime_pid == before.runtime_pid
      # A transport may also own the TCP session accepted after the first commit.
      assert Enum.all?(before.owned_pids, &(&1 in active.owned_pids and Process.alive?(&1)))
      assert active.starts == before.starts
      assert active.applied == hd(status.desired["services"])

      assert [
               %{event: :response, config_revision: 1},
               %{event: :config_committed, config_revision: 2},
               %{event: :query, config_revision: 2, qname: :redacted},
               %{
                 event: :response,
                 config_revision: 2,
                 cache: :hit,
                 upstream_attempts: 0,
                 slow: true
               }
             ] = await_dns_events(events, 4)

      # Query policy still invalidates cached answers on the same live binding.
      restricted =
        put_in(%{target | "revision" => 3}, ["services", Access.at(0), "config", "allow_query"], [
          "127.0.0.1/32"
        ])

      assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, restricted)
      assert_answer(client, "a.corp.test.")
      assert_receive :forwarded
      :gen_tcp.close(client)
    end
  end

  test "failed binding reports the attempted revision and recovery restores the old one", ctx do
    {conflict, port} = listener()
    {free, initial} = listener()
    :gen_tcp.close(free)
    path = ["services", Access.at(0), "config"]
    logging = %{"categories" => ["response"], "sample_ppm" => 1_000_000}
    plan = put_in(ctx.plan, path, Map.put(config(:listen_address, initial), "logging", logging))
    assert {:ok, :committed} = ServiceManager.submit_plan(ctx.manager, plan)
    target = put_in(%{plan | "revision" => 2}, path, config(:listen_address, port))
    assert {:error, %{recovery: :ok}} = ServiceManager.submit_plan(ctx.manager, target)
    :gen_tcp.close(conflict)

    runtime = ServiceManager.status(ctx.manager).services[ctx.id].runtime_pid
    assert {:ok, %{log_metadata: %{config_revision: 1}}} = GenServer.call(runtime, :snapshot)

    {:ok, client} =
      :gen_tcp.connect(@loopback, initial, [:binary, active: false, packet: 2], 1000)

    assert_answer(client)
    :gen_tcp.close(client)

    assert [%{event: :response}] =
             await_dns_events(&(&1[:service_id] == ctx.id and &1.config_revision == 1), 1)

    assert [%{reason: :apply_failed, config_revision: 2, recovered_revision: 1, result: :ok}] =
             await_dns_events(&(&1[:service_id] == ctx.id and &1.event == :config_recovery), 1)

    assert [%{protocol: :tcp, reason: :eaddrinuse, config_revision: 2, port: ^port}] =
             await_dns_events(&(&1[:service_id] == ctx.id and &1.event == :listener_failed), 1)
  end

  defp config(:listen_address, port) do
    %{"listen_address" => "127.0.0.1", "port" => port, "allow_query" => ["127.0.0.0/8"]}
  end

  defp config(:transports, port) do
    %{
      "listen" => %{"mode" => "specific", "addresses" => ["127.0.0.1"]},
      "allow_query" => ["127.0.0.0/8"],
      "transports" => %{"udp" => %{"enabled" => false}, "tcp" => %{"port" => port}}
    }
  end

  defp forward_zone do
    test = self()

    {:ok, pid} =
      FakeDnsServer.start_link(@loopback, 0, fn query ->
        send(test, :forwarded)
        header = %{query.header | qr: 1, ra: 1, ancount: 1, arcount: 0}
        record = Message.Record.new("a.corp.test.", <<1::16>>, <<1::16>>, 60, {10, 0, 0, 7})
        DNS.to_iodata(%Message{header: header, qdlist: query.qdlist, anlist: [record]})
      end)

    server = %{"address" => "127.0.0.1", "port" => FakeDnsServer.port(pid)}
    %{"name" => "corp.test.", "forwarders" => [server]}
  end

  defp listener do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: @loopback])
    {:ok, {_, port}} = :inet.sockname(socket)
    {socket, port}
  end

  defp assert_answer(client, name \\ "ns1.example.com.") do
    query =
      Message.new()
      |> Message.add_question(Message.Question.new(name, 1, 1))
      |> DNS.to_iodata()

    assert :ok = :gen_tcp.send(client, query)
    assert {:ok, answer} = :gen_tcp.recv(client, 0, 1000)
    assert [_] = Message.from_iodata(answer).anlist
  end
end
