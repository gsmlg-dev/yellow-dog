defmodule YellowDog.Worker.FlowAudit.OPNsenseTest do
  use ExUnit.Case, async: true

  alias YellowDog.Worker.FlowAudit.OPNsense

  @moduletag :tmp_dir
  @networks ["192.0.2.0/24", "2001:db8::/64"]
  @mac "02:00:00:01:02:03"
  @ip {127, 0, 0, 1}

  setup %{tmp_dir: dir} do
    %{
      dir: dir,
      path: Path.join(dir, "flow-audit-opnsense.json"),
      now: System.system_time(:second)
    }
  end

  test "requires owner-only regular file and a fixed HTTPS origin", ctx do
    assert :unavailable = fetch(ctx)
    config = %{"key" => "demo", "secret" => "fixture", "url" => "https://127.0.0.1"}
    configure(ctx, config)
    File.chmod!(ctx.path, 0o640)
    assert :invalid = fetch(ctx)
    private = ctx.path <> ".private"
    File.rename!(ctx.path, private)
    File.chmod!(private, 0o600)
    File.ln_s!(private, ctx.path)
    assert :invalid = fetch(ctx)
    File.rm!(ctx.path)

    for bad <- [
          %{"url" => "http://127.0.0.1"},
          %{"url" => "https://user:pass@127.0.0.1"},
          %{"url" => "https://127.0.0.1/path"},
          %{"url" => "https://127.0.0.1?query=1"},
          %{"url" => "https://127.0.0.1#hash"},
          %{"ca_file" => "../ca.pem"},
          %{"verify" => false},
          %{"families" => [6]},
          %{"key" => "abc:def"},
          %{"secret" => ""}
        ] do
      configure(ctx, Map.merge(config, bad))
      assert :invalid = fetch(ctx)
    end

    File.write!(ctx.path, :binary.copy("0", 8193))
    assert :invalid = fetch(ctx)
  end

  test "queries both Kea search controllers, combines complete grids and ignores unrelated rows",
       ctx do
    v4 = row(ctx.now)
    v6 = Map.merge(v4, %{"address" => "2001:db8::8", "type" => "IA_NA"})

    v4_rows = [
      v4,
      %{v4 | "state" => 1},
      %{v4 | "expire" => ctx.now - 1},
      %{v4 | "valid_lifetime" => 4_294_967_295},
      %{v4 | "address" => "198.51.100.2"}
    ]

    v6_rows = [v6, %{v6 | "type" => "IA_PD"}, %{v6 | "hwaddr" => ""}]
    gateway = serve(ctx, [response(grid(v4_rows)), chunked(grid(v6_rows))])

    assert {:ok, leases} = fetch(ctx, @networks)

    expected =
      for ip <- ["192.0.2.8", "2001:db8::8"] do
        %{
          "ip" => ip,
          "mac" => @mac,
          "starts_at_ms" => (ctx.now - 60) * 1000,
          "expires_at_ms" => (ctx.now + 240) * 1000
        }
      end

    assert Enum.sort_by(leases, & &1["ip"]) == expected
    assert [req4, req6] = Task.await(gateway)

    for {req, family} <- [{req4, 4}, {req6, 6}] do
      assert String.starts_with?(req, "POST /api/kea/leases#{family}/search HTTP/1.1\r\n")
      assert req =~ "Authorization: Basic " <> Base.encode64("demo:fixture")
      [_, body] = String.split(req, "\r\n\r\n")
      assert Jason.decode!(body) == %{"rowCount" => -1, "current" => 1}
    end
  end

  test "operator can explicitly limit queries to one monitored family", ctx do
    gateway = serve(ctx, [response(grid([%{row(ctx.now) | "state" => 2}]))], %{"families" => [4]})
    assert {:ok, []} = fetch(ctx, @networks)
    assert [request] = Task.await(gateway)
    assert request =~ "leases4/search"
  end

  test "an empty backend or failing family cannot partially replace existing bindings", ctx do
    first = response(grid([row(ctx.now)]))

    for second <- [response(grid([])), "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"] do
      gateway = serve(ctx, [first, second])
      assert :unavailable = fetch(ctx, @networks)
      assert [_, _] = Task.await(gateway)
    end
  end

  test "rejects partial or malformed grids, inconsistent clocks and duplicate addresses", ctx do
    row = row(ctx.now)
    page = grid([row])

    for bad <- [
          %{page | "current" => 2},
          %{page | "total" => 2},
          %{page | "rowCount" => 2},
          %{page | "stats" => %{"total" => 2}},
          %{"error" => "not authorized"},
          grid([row, row]),
          grid([%{"state" => 1}]),
          grid([%{row | "valid_lifetime" => row["expire"]}]),
          grid([Map.delete(row, "expire")]),
          grid([%{row | "hwaddr" => "bad"}]),
          grid([%{row | "expire" => ctx.now + 3600}]),
          grid([%{row | "address" => "2001:db8::8"}])
        ] do
      gateway = serve(ctx, [response(bad)])
      assert :invalid = fetch(ctx)
      Task.await(gateway)
    end
  end

  test "rejects over-budget and truncated HTTP responses", ctx do
    for length <- [1_048_577, 200] do
      gateway = serve(ctx, ["HTTP/1.1 200 OK\r\nContent-Length: #{length}\r\n\r\n{}"])
      assert :invalid = fetch(ctx)
      Task.await(gateway)
    end
  end

  test "never follows redirects", ctx do
    gateway =
      serve(ctx, ["HTTP/1.1 302 Found\r\nLocation: /elsewhere\r\nContent-Length: 0\r\n\r\n"])

    assert :unavailable = fetch(ctx)
    assert [_] = Task.await(gateway)
  end

  test "fails the handshake before sending credentials on a wrong SAN or untrusted root", ctx do
    for {extensions, config} <- [
          {[dNSName: ~c"wrong.example.test"], %{}},
          {[iPAddress: <<127, 0, 0, 1>>], %{"ca_file" => nil}}
        ] do
      gateway = serve(ctx, [response(grid([row(ctx.now)]))], config, extensions)
      assert :unavailable = fetch(ctx)
      assert [:handshake_failed] = Task.await(gateway)
    end
  end

  defp row(now),
    do: %{
      "address" => "192.0.2.8",
      "hwaddr" => @mac,
      "valid_lifetime" => 300,
      "expire" => now + 240,
      "state" => 0,
      "hostname" => "ignored",
      "duid" => "ignored"
    }

  defp grid(rows) do
    n = length(rows)
    %{"current" => 1, "total" => n, "rowCount" => n, "rows" => rows, "stats" => %{"total" => n}}
  end

  defp fetch(ctx, nets \\ ["192.0.2.0/24"]), do: OPNsense.fetch(ctx.dir, nets)

  defp configure(ctx, config) do
    File.write!(ctx.path, Jason.encode!(config))
    File.chmod!(ctx.path, 0o600)
  end

  defp serve(ctx, responses, overrides \\ %{}, names \\ [iPAddress: <<127, 0, 0, 1>>]) do
    extensions = [{:Extension, {2, 5, 29, 17}, false, names}]
    opts = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    cert = :public_key.pkix_test_data(%{root: opts, peer: [extensions: extensions] ++ opts})
    ca_path = Path.join(ctx.dir, "ca-#{System.unique_integer([:positive])}.pem")
    entries = for der <- cert[:cacerts], do: {:Certificate, der, :not_encrypted}
    File.write!(ca_path, :public_key.pem_encode(entries))

    {:ok, listener} =
      :ssl.listen(0, [
        :binary,
        ip: @ip,
        active: false,
        cert: cert[:cert],
        key: cert[:key],
        log_level: :none
      ])

    {:ok, {@ip, port}} = :ssl.sockname(listener)

    configure(
      ctx,
      Map.merge(
        %{
          "key" => "demo",
          "secret" => "fixture",
          "url" => "https://127.0.0.1:#{port}",
          "ca_file" => ca_path
        },
        overrides
      )
    )

    Task.async(fn ->
      try do
        for reply <- responses do
          {:ok, tcp} = :ssl.transport_accept(listener, 5_000)

          case :ssl.handshake(tcp, 5_000) do
            {:ok, socket} ->
              request = receive_request(socket, "")
              :ok = :ssl.send(socket, reply)
              :ssl.close(socket)
              request

            {:error, _} ->
              :handshake_failed
          end
        end
      after
        :ssl.close(listener)
      end
    end)
  end

  defp receive_request(socket, acc) do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/Content-Length: (\d+)/i, head),
         true <- byte_size(body) == String.to_integer(length) do
      acc
    else
      _ ->
        {:ok, packet} = :ssl.recv(socket, 0, 3_000)
        receive_request(socket, acc <> packet)
    end
  end

  defp response(page) do
    body = Jason.encode!(page)

    [
      "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ]
  end

  defp chunked(page) do
    body = Jason.encode!(page)

    [
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
      Integer.to_string(byte_size(body), 16),
      "\r\n",
      body,
      "\r\n0\r\n\r\n"
    ]
  end
end
