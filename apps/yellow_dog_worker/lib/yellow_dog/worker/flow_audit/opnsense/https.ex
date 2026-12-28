defmodule YellowDog.Worker.FlowAudit.OPNsense.HTTPS do
  @moduledoc false
  alias HTTP.{Headers, HTTP1, Request}

  @max_body 1_048_576
  @max_wire @max_body + 65_536
  @limits [max_head_bytes: 16_384, max_fields: 128, max_informational_responses: 2]

  # One fixed-purpose, non-redirecting request per connection. Keep the TLS
  # socket owned by the fetch process so cancelling the poll releases it.
  def post(uri, auth, ca_file, deadline),
    do: request(:post, uri, auth, ca_file, deadline, ~s({"current":1,"rowCount":-1}))

  def request(method, uri, auth, ca_file, deadline, body, current? \\ fn -> true end)
      when method in [:get, :post] do
    with true <- remaining(deadline) > 0 and current?.(),
         {:ok, socket} <- open(uri, ca_file, deadline) do
      try do
        # Expiry or a revocation can race with a slow TLS handshake.
        with true <- remaining(deadline) > 0 and current?.(),
             :ok <- :ssl.send(socket, wire(method, uri, auth, body)) do
          receive_page(socket, HTTP1.new(method, @limits), deadline, @max_wire, [], 0)
        else
          _ -> :unavailable
        end
      after
        :ssl.close(socket, 100)
      end
    else
      _ -> :unavailable
    end
  end

  defp open(uri, ca_file, deadline) do
    host = String.to_charlist(uri.host)

    {address, family} =
      case :inet.parse_strict_address(host) do
        {:ok, ip} when tuple_size(ip) == 8 -> {ip, :inet6}
        {:ok, ip} -> {ip, :inet}
        _ -> {host, :inet}
      end

    ca =
      if ca_file,
        do: [cacertfile: String.to_charlist(ca_file)],
        else: [cacerts: :public_key.cacerts_get()]

    # With no SNI override OTP verifies the DNS name or the IP SAN against
    # the original connect address. Never disable hostname verification.
    options =
      [
        :binary,
        family,
        active: false,
        verify: :verify_peer,
        log_level: :none,
        versions: [:"tlsv1.3", :"tlsv1.2"],
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
        send_timeout: 1_000,
        send_timeout_close: true
      ] ++ ca

    :ssl.connect(address, uri.port, options, remaining(deadline))
  end

  defp wire(method, uri, auth, body) do
    %Request{
      method: method,
      url: uri,
      headers:
        Headers.new([
          {"Authorization", auth},
          {"Accept", "application/json"},
          {"User-Agent", "YellowDog/FlowAudit"},
          {"Connection", "close"}
        ]),
      content_type: if(body, do: "application/json"),
      body: body
    }
    |> Request.to_iodata()
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp receive_page(socket, parser, deadline, budget, acc, size) do
    case :ssl.recv(socket, 0, remaining(deadline)) do
      {:ok, data} when byte_size(data) <= budget ->
        consume(HTTP1.stream(parser, data), socket, deadline, budget - byte_size(data), acc, size)

      {:ok, _} ->
        :invalid

      {:error, :closed} ->
        consume(HTTP1.close(parser), socket, deadline, budget, acc, size)

      _ ->
        :unavailable
    end
  end

  defp consume({:ok, parser, events}, socket, deadline, budget, acc, size) do
    chunks = for {:body, chunk} <- events, do: chunk
    size = size + IO.iodata_length(chunks)
    acc = [chunks | acc]

    cond do
      parser.status not in [nil, 200] -> :unavailable
      size > @max_body or (parser.remaining || 0) > @max_body - size -> :invalid
      :done in events and parser.buffer == "" -> {:ok, IO.iodata_to_binary(Enum.reverse(acc))}
      :done in events -> :invalid
      remaining(deadline) == 0 -> :unavailable
      true -> receive_page(socket, parser, deadline, budget, acc, size)
    end
  end

  defp consume({:error, _}, _, _, _, _, _), do: :invalid
end
