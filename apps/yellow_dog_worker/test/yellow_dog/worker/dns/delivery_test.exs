defmodule YellowDog.Worker.Dns.DeliveryTest do
  use ExUnit.Case, async: false

  import YellowDog.Worker.Test.DnsLogHelpers
  alias YellowDog.Worker.Dns.{Delivery, Resolver}

  setup do
    enable_dns_log()
    id = "delivery-#{System.unique_integer([:positive])}"
    service = %{"id" => id, "config" => %{"allow_query" => ["127.0.0.0/8"]}}
    {:ok, context} = Resolver.build_context(service, [], nil)

    packet =
      DNS.Message.new()
      |> DNS.Message.add_question(DNS.Message.Question.new("delivery.test.", 1, 1))
      |> DNS.to_iodata()

    %{context: context, packet: packet, id: id}
  end

  test "failed writes retain the DNS result and propagate return values and exits", ctx do
    {wire, _trace} = prepared = Resolver.prepare(ctx.packet, ctx.context, :tcp, {127, 0, 0, 1})

    assert {:error, :closed} =
             Delivery.write_frame(prepared, fn frame ->
               assert frame == <<byte_size(wire)::16, wire::binary>>
               {:error, :closed}
             end)

    prepared = Resolver.prepare(ctx.packet, ctx.context, :doq, {127, 0, 0, 1})
    assert catch_exit(Delivery.write_frame(prepared, fn _ -> exit(:closed) end)) == :closed

    assert [
             %{protocol: :tcp, rcode: 5, send_result: :send_failed},
             %{protocol: :doq, rcode: 5, send_result: :send_failed}
           ] = await_dns_events(&(&1[:service_id] == ctx.id and &1.category == :response), 2)
  end

  test "an accepted query that fails internally never writes a DNS packet", ctx do
    # Fail after admission, when looking up the authoritative zones.
    context = %{ctx.context | zones: nil}
    prepared = Resolver.prepare(ctx.packet, context, :tcp, {127, 0, 0, 1})
    assert nil == Delivery.write_frame(prepared, fn _ -> flunk("unexpected write") end)

    assert [%{send_result: :no_reply, rcode: nil, reason: :internal_error}] =
             await_dns_events(&(&1[:service_id] == ctx.id and &1.category == :response), 1)
  end
end
