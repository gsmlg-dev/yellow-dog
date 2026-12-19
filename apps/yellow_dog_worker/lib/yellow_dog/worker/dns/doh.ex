defmodule YellowDog.Worker.Dns.Doh do
  @moduledoc false

  alias YellowDog.Worker.Dns.{Acl, Delivery, Log, Resolver}

  @media_type "application/dns-message"
  @timeout 2_000
  @max_header_count 64
  @max_proxy_hops 32
  @request_headers ~w(content-length content-type transfer-encoding)
  @proxy_headers ~w(x-forwarded-for x-forwarded-proto)

  def serve(client, peer, adapter, trusted) do
    deadline = System.monotonic_time(:millisecond) + @timeout

    with :ok <- setopts(client, packet: :http_bin, packet_size: 8192),
         {:ok, {:http_request, method, {:abs_path, target}, {1, _}}} <- recv(client, 0, deadline),
         :ok <- setopts(client, packet: :httph_bin),
         {:ok, headers} <- headers(client, %{}, @max_header_count, deadline),
         {:ok, client_ip} <- client_ip(peer, trusted, headers),
         :ok <- setopts(client, packet: :raw, packet_size: 0),
         {:ok, packet} <- dns_packet(client, method, target, headers, deadline),
         {:ok, context} <- GenServer.call(adapter.pid, :snapshot, @timeout) do
      opts = if trusted, do: [proxy_peer: peer], else: []
      prepared = Resolver.prepare(packet, context, :doh, client_ip, opts)

      case Delivery.write(prepared, &response(client, &1)) do
        nil -> reject(client, adapter, {:error, :bad_request})
        sent -> sent
      end
    else
      error -> reject(client, adapter, error)
    end
  catch
    :exit, _ -> :ok
  end

  defp headers({transport, _} = client, entries, remaining, deadline) do
    case recv(client, 0, deadline) do
      {:ok, :http_eoh} ->
        {:ok, entries}

      {:ok, {:http_header, _, key, _, value}} when remaining > 0 ->
        name = key |> to_string() |> String.downcase()

        cond do
          Map.has_key?(entries, name) ->
            {:error, :bad_request}

          name in @request_headers or (transport == :gen_tcp and name in @proxy_headers) ->
            headers(client, Map.put(entries, name, value), remaining - 1, deadline)

          true ->
            headers(client, entries, remaining - 1, deadline)
        end

      _ ->
        {:error, :bad_request}
    end
  end

  defp client_ip(peer, nil, _headers), do: {:ok, peer}

  defp client_ip(peer, trusted, headers) do
    with true <- Acl.allowed?(trusted, peer),
         %{"x-forwarded-proto" => "https", "x-forwarded-for" => chain} <- headers,
         hops when length(hops) <= @max_proxy_hops <-
           String.split(chain, ",", parts: @max_proxy_hops + 1) do
      forwarded_ip(Enum.reverse(hops), trusted)
    else
      false -> {:error, :forbidden}
      _ -> {:error, :bad_request}
    end
  end

  # Each trusted proxy appends its peer. Stop at the first untrusted address
  # from the right, ignoring any prefix that client could have supplied.
  defp forwarded_ip([hop | rest], trusted) do
    case :inet.parse_strict_address(:binary.bin_to_list(String.trim(hop))) do
      {:ok, ip} ->
        if rest != [] and Acl.allowed?(trusted, ip),
          do: forwarded_ip(rest, trusted),
          else: {:ok, ip}

      {:error, _} ->
        {:error, :bad_request}
    end
  end

  defp dns_packet(_client, _method, _target, %{"transfer-encoding" => _}, _deadline),
    do: {:error, :bad_request}

  defp dns_packet(client, method, target, headers, deadline) do
    case String.split(target, "?", parts: 2) do
      ["/dns-query" | query] -> request_payload(client, method, query, headers, deadline)
      _ -> {:error, :not_found}
    end
  end

  defp request_payload(_client, :GET, [query], headers, _deadline) do
    with true <- headers["content-length"] in [nil, "0"],
         [{_, encoded}] <- Enum.filter(URI.query_decoder(query), &(elem(&1, 0) == "dns")),
         {:ok, packet} when byte_size(packet) in 12..65_535 <-
           Base.url_decode64(encoded, padding: false) do
      {:ok, packet}
    else
      _ -> {:error, :bad_request}
    end
  rescue
    ArgumentError -> {:error, :bad_request}
  end

  defp request_payload(_client, :GET, _query, _headers, _deadline), do: {:error, :bad_request}

  defp request_payload(client, :POST, _query, headers, deadline) do
    if String.downcase(headers["content-type"] || "") == @media_type do
      case Integer.parse(headers["content-length"] || "") do
        {length, ""} when length in 12..65_535 -> recv(client, length, deadline)
        _ -> {:error, :bad_request}
      end
    else
      {:error, :unsupported_media_type}
    end
  end

  defp request_payload(_client, _method, _query, _headers, _deadline),
    do: {:error, :method_not_allowed}

  defp setopts({:gen_tcp, socket}, opts), do: :inet.setopts(socket, opts)
  defp setopts({:ssl, socket}, opts), do: :ssl.setopts(socket, opts)

  defp recv({transport, socket}, length, deadline) do
    transport.recv(socket, length, max(0, deadline - System.monotonic_time(:millisecond)))
  end

  defp response({transport, socket}, packet) do
    transport.send(socket, [
      "HTTP/1.1 200 OK\r\nContent-Type: ",
      @media_type,
      "\r\nCache-Control: no-store\r\nContent-Length: ",
      Integer.to_string(byte_size(packet)),
      "\r\nConnection: close\r\n\r\n",
      packet
    ])
  end

  defp reject({transport, socket}, adapter, result) do
    {reason, status, headers} =
      case result do
        {:error, :forbidden} ->
          {:http_403, "403 Forbidden", ""}

        {:error, :not_found} ->
          {:http_404, "404 Not Found", ""}

        {:error, :method_not_allowed} ->
          {:http_405, "405 Method Not Allowed", "Allow: GET, POST\r\n"}

        {:error, :unsupported_media_type} ->
          {:http_415, "415 Unsupported Media Type", ""}

        _ ->
          {:http_400, "400 Bad Request", ""}
      end

    Log.reject(adapter, :doh, reason)

    transport.send(socket, [
      "HTTP/1.1 ",
      status,
      "\r\n",
      headers,
      "Content-Length: 0\r\nConnection: close\r\n\r\n"
    ])
  end
end
