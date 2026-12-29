defmodule YellowDog.Worker.Dns.LogTest do
  use ExUnit.Case, async: false

  import YellowDog.Worker.Test.DnsLogHelpers
  alias YellowDog.Worker.Dns.{Log, LogPolicy, Resolver}
  alias YellowDog.Worker.EventLog

  @client {192, 0, 2, 91}
  @proxy {0x2001, 0xDB8, 1, 2, 3, 4, 5, 6}

  setup do
    id = "log-#{System.unique_integer([:positive])}"
    on_exit(&Log.reset/0)

    packet =
      DNS.Message.new()
      |> DNS.Message.add_question(DNS.Message.Question.new("private.test.", 1, 1))
      |> DNS.to_iodata()

    %{id: id, packet: packet}
  end

  test "a scoped diagnostic session expires and cannot change a request in flight", ctx do
    for bad <- [%{categories: [:unknown]}, %{sample_rate: 2}, %{reveal_names: 1}, %{typo: true}] do
      assert {:error, :invalid_policy} = Log.configure(bad, 60)
    end

    assert {:error, :invalid_policy} = Log.configure(%{}, 0)
    assert {:error, :invalid_policy} = Log.configure(%{}, 3601)
    options = %{service_id: ctx.id, protocol: :doh, sample_rate: 1, reveal_names: true}
    assert :ok = Log.configure(options, 1)
    refute LogPolicy.current("other", :doh).reveal_names
    refute LogPolicy.current(ctx.id, :dot).reveal_names

    {wire, trace} = Resolver.prepare(ctx.packet, context(ctx), :doh, @client, proxy_peer: @proxy)
    assert is_binary(wire)
    Process.sleep(1_010)
    refute LogPolicy.current(ctx.id, :doh).reveal_names
    assert :ok = Log.finish(trace, :sent)

    assert [query, response] = events(ctx, 2)
    assert query.qname == "private.test."
    assert response.qname == query.qname
    assert query.client_ip == "192.0.2.0/24"
    assert query.proxy_peer == "2001:db8:1::/48"
    assert response.request_id == query.request_id
    assert response.duration_us >= 1_000_000
    assert response.slow
    assert response.reason == :acl_denied
  end

  test "published diagnostics affect only requests admitted inside the UTC window", ctx do
    now = System.system_time(:second)

    logging = %{
      "categories" => ~w(query response),
      "sample_ppm" => 0,
      "diagnostics" => %{
        "starts_at" => now - 60,
        "expires_at" => now + 60,
        "details" => true,
        "reveal_names" => true,
        "reveal_clients" => true
      }
    }

    initial = context(ctx, %{"logging" => logging})
    {_, trace} = Resolver.prepare(ctx.packet, initial, :doh, @client, proxy_peer: @proxy)
    assert trace.sampled

    for {first, last} <- [{now - 60, now}, {now + 60, now + 120}] do
      window = %{logging["diagnostics"] | "starts_at" => first, "expires_at" => last}
      config = %{"logging" => %{logging | "diagnostics" => window}}
      service = %{"id" => ctx.id, "config" => config}
      assert {:ok, updated} = Resolver.update_context(service, [], initial)
      next = Log.start(updated, :doh, @client, [])
      refute next.sampled
      assert next.policy == LogPolicy.current(ctx.id, :doh, updated.log_metadata.log_policy)
      refute next.policy.details
      refute next.policy.reveal_names
      refute next.policy.reveal_clients
    end

    Log.finish(trace, :sent)
    assert [query, response] = events(ctx, 2)
    assert query.qname == "private.test."
    assert response.qname == query.qname
    assert response.client_ip == "192.0.2.91"
    assert response.proxy_peer == "2001:db8:1:2:3:4:5:6"
    assert response.details
    refute Map.has_key?(query, :log_policy)
    refute Map.has_key?(response, :log_policy)
  end

  test "a diagnostic sample rate of zero keeps failure summaries masked", ctx do
    now = System.system_time(:second)

    window = %{
      "starts_at" => now - 5,
      "expires_at" => now + 60,
      "sample_ppm" => 0,
      "reveal_names" => true,
      "reveal_clients" => true
    }

    logging = %{"sample_ppm" => 1_000_000, "diagnostics" => window}
    initial = context(ctx, %{"logging" => logging})
    {_, trace} = Resolver.prepare(ctx.packet, initial, :udp, @client)
    Log.finish(trace, :handed_off)

    assert [%{event: :summary, sampled: false, qname: :redacted, client_ip: "192.0.2.0/24"}] =
             events(ctx, 1)

    expired = put_in(logging, ["diagnostics", "expires_at"], now)
    replay = context(ctx, %{"logging" => expired})
    {_, trace} = Resolver.prepare(ctx.packet, replay, :udp, @client)
    Log.finish(trace, :handed_off)
    assert [_, query, response] = events(ctx, 3)
    assert query.sampled and response.sampled
    assert query.qname == :redacted and response.client_ip == "192.0.2.0/24"
  end

  test "local diagnostics override only the matching service and protocol until reset", ctx do
    context = context(ctx, %{"logging" => %{"categories" => [], "sample_ppm" => 0}})
    assert :ok = Log.configure(%{service_id: ctx.id, protocol: :tcp, sample_rate: 1}, 60)
    refute Log.start(context, :udp, @client, []).sampled
    assert Log.start(context, :tcp, @client, []).sampled
    Log.reset()
    refute Log.start(context, :tcp, @client, []).sampled

    listener = Log.listener(context)
    Log.reject(listener, :tcp, :invalid_frame_size)
    Log.update_listener(listener, context(ctx, %{"logging" => %{"categories" => ["general"]}}))
    Log.reject(listener, :tcp, :malformed)
    assert [%{event: :rejected, reason: :malformed} = event] = events(ctx, 1)
    refute Map.has_key?(event, :log_policy)
  end

  test "unsampled failures stay masked even during explicit cleartext diagnostics", ctx do
    enable_dns_log(%{sample_rate: 0})
    before = EventLog.stats()
    mapped = {0, 0, 0, 0, 0, 0xFFFF, 0xC000, 0x025B}
    {_, trace} = Resolver.prepare(ctx.packet, context(ctx), :doh, mapped, proxy_peer: @proxy)
    Log.finish(trace, :sent)

    assert [event] = events(ctx, 1)

    assert %{
             category: :response,
             event: :summary,
             details: false,
             sampled: false,
             rcode: 5,
             qname: :redacted,
             client_ip: "192.0.2.0/24",
             proxy_peer: "2001:db8:1::/48"
           } = event

    stats = EventLog.stats()

    for key <- [:queries, :sampled_out, {:rcode, 5}, {:delivery, :sent}] do
      assert stats[key] == Map.get(before, key, 0) + 1
    end

    refute inspect(stats) =~ "private.test"
    refute inspect(stats) =~ event.request_id
  end

  test "category switches suppress query and step events independently of counts", ctx do
    enable_dns_log(%{categories: [:response]})
    before = EventLog.stats()
    config = %{"allow_query" => ["192.0.2.0/24"], "recursion" => true}
    {wire, trace} = Resolver.prepare(ctx.packet, context(ctx, config), :tcp, @client)
    assert DNS.Message.from_iodata(wire).header.rcode.value == <<2::4>>
    Log.finish(trace, :sent)
    assert [%{category: :response, path: [:recursive], upstream_attempts: 0}] = events(ctx, 1)
    assert EventLog.stats()[:queries] == Map.get(before, :queries, 0) + 1
  end

  test "explicit denial and no matching View both preserve DNS REFUSED", ctx do
    enable_dns_log()

    view = %{
      "id" => "restricted",
      "priority" => 1,
      "recursion_enabled" => false,
      "client_rules" => [
        %{"action" => "deny", "kind" => "networks", "networks" => ["192.0.2.0/24"]}
      ]
    }

    context = context(ctx, %{"views" => [view]})

    for ip <- [@client, {198, 51, 100, 7}] do
      {wire, trace} = Resolver.prepare(ctx.packet, context, :udp, ip)
      assert DNS.Message.from_iodata(wire).header.rcode.value == <<5::4>>
      Log.finish(trace, :handed_off)
    end

    assert [
             %{policy: :view_denied, view_id: "restricted"},
             %{reason: :view_denied},
             %{policy: :no_matching_view, view_id: nil},
             %{reason: :no_matching_view}
           ] = events(ctx, 4)
  end

  test "malformed input has no fabricated DNS answer or raw payload in the log", ctx do
    enable_dns_log()
    before = EventLog.stats()
    assert {nil, nil} = Resolver.prepare(<<"secret">>, context(ctx), :udp, @client)
    assert [%{category: :general, reason: :malformed} = event] = events(ctx, 1)
    refute inspect(event) =~ "secret"
    refute Map.has_key?(event, :rcode)
    assert EventLog.stats()[:queries] == before[:queries]
  end

  test "a suspended writer cannot delay resolution and resumes with the buffered events", ctx do
    enable_dns_log()
    context = context(ctx)
    assert :ok = :sys.suspend(EventLog)

    try do
      task =
        Task.async(fn ->
          {wire, trace} = Resolver.prepare(ctx.packet, context, :udp, @client)
          Log.finish(trace, :handed_off)
          DNS.Message.from_iodata(wire).header.rcode.value
        end)

      assert Task.await(task, 1_000) == <<5::4>>
      assert EventLog.stats().queued >= 2
    after
      :sys.resume(EventLog)
    end

    assert [%{category: :query}, %{category: :response, rcode: 5}] = events(ctx, 2)
  end

  test "an unsampled slow successful response retains a redacted summary", ctx do
    enable_dns_log(%{sample_rate: 0, slow_ms: 0})
    {:ok, plan} = YellowDog.ConfigSpec.decode(File.read!("examples/plan.toml"))
    service = Map.put(hd(plan["services"]), "id", ctx.id)
    {:ok, context} = Resolver.build_context(service, plan["resources"], nil)

    packet =
      DNS.Message.new()
      |> DNS.Message.add_question(DNS.Message.Question.new("ns1.example.com.", 1, 1))
      |> DNS.to_iodata()

    {_, trace} = Resolver.prepare(packet, context, :udp, {127, 0, 0, 1})
    Log.finish(trace, :handed_off)

    assert [
             %{
               event: :summary,
               slow: true,
               rcode: 0,
               sampled: false,
               authoritative_zone: :redacted,
               qname: :redacted
             }
           ] = events(ctx, 1)
  end

  defp events(ctx, count), do: await_dns_events(&(&1[:service_id] == ctx.id), count)

  defp context(ctx, config \\ %{}) do
    service = %{"id" => ctx.id, "config" => config}
    {:ok, context} = Resolver.build_context(service, [], nil, root_hints: [])
    context
  end
end
