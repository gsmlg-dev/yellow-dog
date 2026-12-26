defmodule YellowDog.ManagementUI.ProxyRulesSourceControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias YellowDog.Management.ProxyRulesTestSupport
  alias YellowDog.ProxyRules.{Coordinator, SourceSnapshot}

  @endpoint YellowDog.ManagementUI.Endpoint
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    ProxyRulesTestSupport.start!(dir)

    replace_sources(
      source_snapshot(:remote, "one.example\ntwo.example\nthree.example\n", %{
        source_url: "https://example.test/gfwlist.txt",
        fetched_at: ~U[2026-08-03 00:00:00Z]
      }),
      source_snapshot(:local_proxy, "local-one.example\nlocal-two.example\n", %{
        path: "/private/proxy-list.txt",
        last_success_at: ~U[2026-08-03 00:01:00Z]
      }),
      source_snapshot(:local_direct, "direct-one.example\ndirect-two.example\n", %{
        path: "/private/direct-list.txt",
        last_success_at: ~U[2026-08-03 00:02:00Z]
      })
    )

    %{conn: put_req_header(build_conn(), "accept", "application/json")}
  end

  test "disabled sources return 404 before validating a limit or fetching content", %{conn: conn} do
    Application.put_env(:yellow_dog_management, :proxy_rules, %{enabled: false})

    for source <- ~w(gfwlist local-proxy local-direct) do
      response = get(conn, "/proxy-rules/sources/#{source}?limit=0")
      assert get_resp_header(response, "cache-control") == ["private, no-store"]
      assert %{"error" => %{"code" => "not_found"}} = json_response(response, 404)

      assert %{"error" => %{"code" => "not_found"}} =
               conn |> get("/proxy-rules/sources/#{source}") |> json_response(404)
    end
  end

  test "read-only access cannot open the dashboard or fetch private source pages", %{conn: conn} do
    previous = Application.fetch_env!(:yellow_dog_management, :integration)
    on_exit(fn -> Application.put_env(:yellow_dog_management, :integration, previous) end)

    Application.put_env(
      :yellow_dog_management,
      :integration,
      Map.put(previous, :allowed_scopes, ["config:read"])
    )

    assert response(get(build_conn(), "/proxy-rules"), 403)
    assert response(get(conn, "/proxy-rules/sources/local-proxy"), 403)
  end

  test "returns a bounded decoded GFWList page", %{conn: conn} do
    conn =
      conn
      |> get("/proxy-rules/sources/gfwlist?limit=2")

    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    assert %{
             "source" => "remote_gfwlist",
             "availability" => "ready",
             "lines" => ["one.example", "two.example"],
             "ends_with_newline" => true,
             "total_lines" => 3,
             "start_line" => 1,
             "has_more" => true,
             "next_cursor" => cursor
           } = response = json_response(conn, 200)

    assert is_binary(cursor)

    assert Map.keys(response) |> Enum.sort() ==
             ~w(availability ends_with_newline has_more last_success_at lines next_cursor observed_at source start_line total_lines version)

    refute inspect(response) =~ "source_url"
    refute inspect(response) =~ "/private/"
  end

  test "returns local proxy pages and passes the cursor through", %{conn: conn} do
    first =
      conn
      |> get("/proxy-rules/sources/local-proxy?limit=1")
      |> json_response(200)

    assert %{
             "source" => "local_proxy",
             "lines" => ["local-one.example"],
             "start_line" => 1,
             "has_more" => true,
             "next_cursor" => cursor
           } = first

    second =
      conn
      |> get("/proxy-rules/sources/local-proxy?limit=1&cursor=#{URI.encode_www_form(cursor)}")
      |> json_response(200)

    assert %{
             "source" => "local_proxy",
             "lines" => ["local-two.example"],
             "start_line" => 2,
             "has_more" => false,
             "next_cursor" => nil
           } = second

    refute inspect(second) =~ "/private/proxy-list.txt"
  end

  test "defaults the page limit to 200", %{conn: conn} do
    content = Enum.map_join(1..201, "\n", &"domain-#{&1}.example") <> "\n"
    replace_remote(source_snapshot(:remote, content, %{}))

    response =
      conn
      |> get("/proxy-rules/sources/gfwlist")
      |> json_response(200)

    assert %{
             "lines" => lines,
             "total_lines" => 201,
             "has_more" => true,
             "next_cursor" => cursor
           } = response

    assert lines == Enum.map(1..200, &"domain-#{&1}.example")
    assert is_binary(cursor)
  end

  test "accepts limit boundaries 1 and 500", %{conn: conn} do
    assert %{"lines" => ["one.example"], "has_more" => true} =
             conn
             |> get("/proxy-rules/sources/gfwlist?limit=1")
             |> json_response(200)

    assert %{
             "lines" => ["one.example", "two.example", "three.example"],
             "has_more" => false
           } =
             conn
             |> get("/proxy-rules/sources/gfwlist?limit=500")
             |> json_response(200)
  end

  test "returns local direct pages and passes an opaque cursor through", %{
    conn: conn
  } do
    first_conn = get(conn, "/proxy-rules/sources/local-direct?limit=1")

    assert get_resp_header(first_conn, "cache-control") == ["private, no-store"]

    assert %{
             "source" => "local_direct",
             "lines" => ["direct-one.example"],
             "ends_with_newline" => true,
             "start_line" => 1,
             "has_more" => true,
             "next_cursor" => cursor,
             "version" => version
           } = json_response(first_conn, 200)

    assert is_binary(version)
    assert is_binary(cursor)
    assert :error == Integer.parse(cursor)

    second_conn =
      get(conn, "/proxy-rules/sources/local-direct?limit=1&cursor=#{URI.encode_www_form(cursor)}")

    assert get_resp_header(second_conn, "cache-control") == ["private, no-store"]

    assert %{
             "source" => "local_direct",
             "lines" => ["direct-two.example"],
             "ends_with_newline" => true,
             "start_line" => 2,
             "has_more" => false,
             "next_cursor" => nil,
             "version" => ^version
           } = second = json_response(second_conn, 200)

    refute inspect(second) =~ "/private/direct-list.txt"
  end

  test "rejects unsupported sources with a bounded not-found error", %{
    conn: conn
  } do
    conn = get(conn, "/proxy-rules/sources/unknown")

    assert json_response(conn, 404) == %{
             "error" => %{
               "code" => "not_found",
               "message" => "Proxy rule source not found"
             }
           }
  end

  test "rejects limits outside the integer range from 1 through 500", %{
    conn: conn
  } do
    for limit <- ["0", "501", "abc", "1.5", " 2", "2 "] do
      response =
        conn
        |> get("/proxy-rules/sources/gfwlist?limit=#{URI.encode_www_form(limit)}")
        |> json_response(422)

      assert response == %{
               "error" => %{
                 "code" => "invalid_limit",
                 "message" => "Limit must be an integer from 1 through 500"
               }
             }
    end
  end

  test "rejects nested and array limit parameters", %{conn: conn} do
    for path <- [
          "/proxy-rules/sources/gfwlist?limit[x]=1",
          "/proxy-rules/sources/gfwlist?limit[]=1&limit[]=2"
        ] do
      error_conn =
        conn
        |> get(path)

      assert get_resp_header(error_conn, "cache-control") == ["private, no-store"]

      response = json_response(error_conn, 422)

      assert response == %{
               "error" => %{
                 "code" => "invalid_limit",
                 "message" => "Limit must be an integer from 1 through 500"
               }
             }
    end
  end

  test "rejects an invalid cursor", %{conn: conn} do
    conn = get(conn, "/proxy-rules/sources/gfwlist?cursor=not-a-cursor")

    assert json_response(conn, 422) == %{
             "error" => %{
               "code" => "invalid_cursor",
               "message" => "Cursor is invalid"
             }
           }
  end

  test "rejects a cursor after its source changes", %{conn: conn} do
    %{"next_cursor" => cursor} =
      conn
      |> get("/proxy-rules/sources/gfwlist?limit=1")
      |> json_response(200)

    replace_remote(source_snapshot(:remote, "changed.example\n", %{}))

    changed_conn = get(conn, "/proxy-rules/sources/gfwlist?cursor=#{URI.encode_www_form(cursor)}")

    assert json_response(changed_conn, 409) == %{
             "error" => %{
               "code" => "source_changed",
               "message" => "Source changed; reload it before continuing"
             }
           }
  end

  test "returns not found when the selected source has no snapshot", %{
    conn: conn
  } do
    replace_remote(nil)
    conn = get(conn, "/proxy-rules/sources/gfwlist")

    assert json_response(conn, 404) == %{
             "error" => %{
               "code" => "not_found",
               "message" => "Proxy rule source not found"
             }
           }
  end

  test "returns unavailable while the source coordinator is stopped", %{
    conn: conn
  } do
    assert :ok =
             Supervisor.terminate_child(
               YellowDog.ProxyRules.Supervisor,
               Coordinator
             )

    conn = get(conn, "/proxy-rules/sources/gfwlist")

    assert json_response(conn, 503) == %{
             "error" => %{
               "code" => "not_available",
               "message" => "Proxy rule source service is unavailable"
             }
           }
  end

  test "rejects a source line that cannot fit in a bounded page", %{
    conn: conn
  } do
    replace_remote(source_snapshot(:remote, String.duplicate("x", 256 * 1024), %{}))
    conn = get(conn, "/proxy-rules/sources/gfwlist?limit=1")

    assert json_response(conn, 422) == %{
             "error" => %{
               "code" => "page_too_large",
               "message" => "A source line exceeds the maximum page size"
             }
           }
  end

  defp replace_sources(remote, local_proxy, local_direct) do
    :sys.replace_state(Coordinator, fn state ->
      %{state | remote: remote, local_proxy: local_proxy, local_direct: local_direct}
    end)
  end

  defp replace_remote(remote) do
    :sys.replace_state(Coordinator, fn state -> %{state | remote: remote} end)
  end

  defp source_snapshot(kind, content, metadata) do
    {line_count, line_checkpoints} = SourceSnapshot.line_metadata(content)

    %SourceSnapshot{
      kind: kind,
      content: content,
      content_sha256: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower),
      observed_at: ~U[2026-08-03 00:00:00Z],
      line_count: line_count,
      line_checkpoints: line_checkpoints,
      metadata: metadata,
      availability: :ready
    }
  end
end
