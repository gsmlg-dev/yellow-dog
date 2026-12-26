defmodule YellowDog.ManagementUI.ProxyRulesControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias YellowDog.Management.ProxyRulesTestSupport
  alias YellowDog.ProxyRules.{Compiler, Store}

  @endpoint YellowDog.ManagementUI.Endpoint
  @moduletag :tmp_dir
  @compiled_at ~U[2026-08-21 01:02:03Z]
  @cache "public, max-age=123"
  @raw "/api/proxy-rules/proxy-list/raw"
  @switchy "/rules/zeroomega/switchy"
  @pac "/rules/zeroomega/pac"
  @downloads [@raw, @switchy, @pac <> "?proxy=proxy.example%3A3128"]

  setup context do
    ProxyRulesTestSupport.start!(context.tmp_dir, %{cache_control: @cache})

    unless context[:empty_store] do
      {:ok, snapshot} =
        Compiler.compile(
          %{
            remote: Base.encode64("||remote.example^\n"),
            local_proxy: "proxy.example\n",
            local_direct: "direct.example\n"
          },
          generation: 12,
          compiled_at: @compiled_at,
          sample_limit: 2
        )

      :ok = Store.publish(snapshot)
      {:ok, snapshot: snapshot}
    else
      :ok
    end
  end

  for {path, list} <- [{"proxy-list", :proxy}, {"direct-list", :direct}],
      format <- [:raw, :squid, :clash] do
    test "GET and HEAD serve #{path}/#{format} from the published generation", %{
      snapshot: snapshot
    } do
      output = snapshot.rendered_outputs[unquote(list)][unquote(format)]
      path = unquote("/api/proxy-rules/#{path}/#{format}")
      conn = get(build_conn(), path)

      assert response(conn, 200) == output.body
      assert get_resp_header(conn, "etag") == [output.etag]
      assert_metadata(conn, path, output.content_type, @cache)
    end
  end

  test "Switchy exports plain conditions and result mode with percent-encoded spaces" do
    conn = get(build_conn(), @switchy)

    assert response(conn, 200) ==
             "[SwitchyOmega Conditions]\r\n\r\n!*.direct.example\r\n*.proxy.example\r\n*.remote.example\r\n"

    assert_metadata(conn, @switchy, "text/plain; charset=utf-8", "no-cache")

    path = @switchy <> "?mode=result&match_profile=office%20proxy&default_profile=local"
    result = build_conn() |> put_req_header("if-none-match", etag(conn)) |> get(path)
    assert response(result, 200) =~ "@with result\r\n"
    assert result.resp_body =~ "!*.direct.example\r\n"
    assert result.resp_body =~ "*.proxy.example +office proxy\r\n"
    assert String.ends_with?(result.resp_body, "* +local\r\n")
    refute etag(result) == etag(conn)
  end

  test "PAC normalizes equivalent hosts and ports and accepts IPv4 and bracketed IPv6" do
    path = @pac <> "?proxy=PROXY.Example%3A03128"
    conn = get(build_conn(), path)
    assert response(conn, 200) =~ "var proxy = 'PROXY proxy.example:3128';\r\n"
    assert conn.resp_body =~ "'direct.example'"
    assert conn.resp_body =~ "'proxy.example'"
    assert conn.resp_body =~ "'remote.example'"
    assert_metadata(conn, path, "application/x-ns-proxy-autoconfig; charset=utf-8", "no-cache")

    equivalent = get(build_conn(), @pac <> "?proxy=proxy.example:3128")
    assert response(equivalent, 200) == conn.resp_body
    assert etag(equivalent) == etag(conn)

    for proxy <- ["10.100.0.1:1", "[2001:db8::1]:65535"] do
      response = get(build_conn(), @pac <> "?proxy=" <> URI.encode_www_form(proxy))
      assert response(response, 200) =~ "var proxy = 'PROXY #{proxy}';\r\n"
      refute etag(response) == etag(conn)
    end
  end

  test "GET and HEAD revalidate each representation without a response body" do
    for path <- @downloads do
      initial = get(build_conn(), path)

      for validator <- [etag(initial), "*", ~s("old", W/#{etag(initial)}, "other")] do
        request = put_req_header(build_conn(), "if-none-match", validator)

        for conn <- [get(request, path), head(request, path)] do
          assert response(conn, 304) == ""

          for name <- ~w(etag last-modified cache-control x-proxy-rules-generation) do
            assert get_resp_header(conn, name) == get_resp_header(initial, name)
          end
        end
      end

      for validator <- ["W/*", ~s(W/"other")] do
        conn = build_conn() |> put_req_header("if-none-match", validator) |> get(path)
        assert response(conn, 200) == initial.resp_body
      end
    end
  end

  test "records fixed download hits and conditional hits without query data", %{
    snapshot: snapshot
  } do
    id = {__MODULE__, make_ref()}

    events =
      for kind <- [:hit, :conditional_hit], do: [:yellow_dog, :proxy_rules, :api, :artifact, kind]

    :ok = :telemetry.attach_many(id, events, &__MODULE__.record/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    initial = get(build_conn(), @raw)
    _cached = build_conn() |> put_req_header("if-none-match", etag(initial)) |> get(@raw)
    size = snapshot.rendered_outputs.proxy.raw.content_length

    for {kind, status} <- [hit: 200, conditional_hit: 304] do
      assert_receive {^kind, %{artifact_size: ^size, generation: 12},
                      %{list: :proxy, format: :raw, status: ^status}}
    end
  end

  def record(event, measurements, metadata, pid) do
    send(pid, {List.last(event), measurements, metadata})
  end

  test "unknown fixed identifiers never select another list or source" do
    for path <- ["/api/proxy-rules/unknown/raw", "/api/proxy-rules/proxy-list/unknown"] do
      assert_error(path, 404, "Not Found")
    end
  end

  test "rejects invalid, repeated, unknown or ambiguous options without reflecting input" do
    invalid = [
      @pac,
      @pac <> "?proxy=a%3A1&proxy=b%3A2",
      @pac <> "?proxy=proxy.example%3A3128&unknown=value",
      @pac <> "?proxy=user%40proxy.example%3A3128",
      @pac <> "?proxy=proxy.example:0",
      @pac <> "?proxy=proxy.example:65536",
      @pac <> "?proxy=proxy.example:1%0A",
      @switchy <> "?unknown=value",
      @switchy <> "?mode=unknown",
      @switchy <> "?match_profile=foo+bar",
      @switchy <> "?match_profile=bad%2Bprofile",
      @switchy <> "?match_profile=a%0D%0Ab",
      @switchy <> "?match_profile=bad%zz",
      @switchy <> "?match_profile=%FF",
      @switchy <> "?match_profile=" <> String.duplicate("a", 257),
      @switchy <> "?match_profile=same&default_profile=same",
      @switchy <> "?mode=binary&%6dode=result"
    ]

    for path <- invalid, do: assert_error(path, 400, "Invalid ZeroOmega options")
  end

  @tag :empty_store
  test "enabled downloads are unavailable until first publication" do
    for path <- @downloads, do: assert_error(path, 503, "Service Unavailable")
  end

  test "disabled downloads hide published rules before validating inputs" do
    Application.put_env(:yellow_dog_management, :proxy_rules, %{enabled: false})
    for path <- [@pac | @downloads], do: assert_error(path, 404, "Not Found")
  end

  defp assert_error(path, status, body) do
    conn = get(build_conn(), path)
    assert response(conn, status) == body
    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "etag") == []
    assert response(head(build_conn(), path), status) == ""
  end

  defp assert_metadata(conn, path, content_type, cache_control) do
    digest = :crypto.hash(:sha256, conn.resp_body) |> Base.encode16(case: :lower)
    assert etag(conn) == ~s("sha256-#{digest}")
    assert get_resp_header(conn, "last-modified") == ["Fri, 21 Aug 2026 01:02:03 GMT"]
    assert get_resp_header(conn, "cache-control") == [cache_control]
    assert get_resp_header(conn, "content-type") == [content_type]
    assert get_resp_header(conn, "content-length") == [to_string(byte_size(conn.resp_body))]
    assert get_resp_header(conn, "x-proxy-rules-generation") == ["12"]

    headers = head(build_conn(), path)
    assert response(headers, 200) == ""

    for name <-
          ~w(etag last-modified cache-control content-type content-length x-proxy-rules-generation) do
      assert get_resp_header(headers, name) == get_resp_header(conn, name)
    end
  end

  defp etag(conn), do: get_resp_header(conn, "etag") |> hd()
end
