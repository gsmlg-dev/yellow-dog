defmodule YellowDog.Worker.Dns.LogPolicy do
  @moduledoc false

  @categories [:general, :query, :response, :forward, :recursive]
  @defaults %{
    categories: @categories,
    sample_rate: 0.01,
    details: false,
    slow_ms: 500,
    reveal_names: false,
    reveal_clients: false,
    service_id: nil,
    protocol: nil
  }

  # Read once at admission. The override is local, expires on the monotonic
  # clock and never becomes part of a plan or an answer-cache key.
  def current(service_id, protocol) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(__MODULE__, nil) do
      {expires, %{service_id: service, protocol: proto} = policy}
      when expires > now and service in [nil, service_id] and proto in [nil, protocol] ->
        policy

      _ ->
        @defaults
    end
  end

  def configure(opts, seconds) when is_map(opts) and is_integer(seconds) and seconds in 1..3600 do
    policy = Map.merge(@defaults, opts)

    if valid?(policy) do
      expires = System.monotonic_time(:millisecond) + seconds * 1000
      :persistent_term.put(__MODULE__, {expires, policy})
    else
      {:error, :invalid_policy}
    end
  end

  def configure(_, _), do: {:error, :invalid_policy}

  def reset do
    :persistent_term.erase(__MODULE__)
    :ok
  end

  defp valid?(p) do
    map_size(p) == map_size(@defaults) and is_list(p.categories) and
      Enum.all?(p.categories, &(&1 in @categories)) and
      is_number(p.sample_rate) and p.sample_rate >= 0 and p.sample_rate <= 1 and
      is_integer(p.slow_ms) and p.slow_ms >= 0 and
      is_boolean(p.details) and is_boolean(p.reveal_names) and is_boolean(p.reveal_clients) and
      (is_nil(p.service_id) or is_binary(p.service_id)) and
      p.protocol in [nil, :udp, :tcp, :dot, :doh, :doq]
  end

  def name(nil, _), do: nil

  def name(value, %{reveal_names: true}) when is_binary(value) do
    if byte_size(value) <= 255 and String.valid?(value), do: :binary.copy(value), else: :invalid
  end

  def name(_, _), do: :redacted

  def client(nil, _), do: nil
  def client(ip, %{reveal_clients: true}), do: address(ip)

  def client({0, 0, 0, 0, 0, 0xFFFF, hi, lo}, policy),
    do: client({div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)}, policy)

  def client({a, b, c, _}, _), do: address({a, b, c, 0}) <> "/24"
  def client({a, b, c, _, _, _, _, _}, _), do: address({a, b, c, 0, 0, 0, 0, 0}) <> "/48"
  def client(_, _), do: nil

  def address(ip) do
    case :inet.ntoa(ip) do
      chars when is_list(chars) -> List.to_string(chars)
      _ -> nil
    end
  end
end
