defmodule YellowDog.Worker.Dns.LogPolicy do
  @moduledoc false

  @plan_defaults YellowDog.ConfigSpec.dns_logging_defaults()
  @categories [:general, :query, :response, :forward, :recursive]
  @defaults %{
    categories: @categories,
    sample_ppm: @plan_defaults["sample_ppm"],
    details: false,
    slow_ms: @plan_defaults["slow_ms"],
    reveal_names: false,
    reveal_clients: false,
    service_id: nil,
    protocol: nil
  }
  @local_defaults @defaults
                  |> Map.delete(:sample_ppm)
                  |> Map.put(:sample_rate, @defaults.sample_ppm / 1_000_000)

  # Compile on install, separately from the resolver's cache-sensitive policy.
  # Only the fixed category allowlist can supply atoms.
  def metadata(service, metadata) do
    Map.merge(metadata, %{
      service_id: service["id"],
      log_policy: compile(get_in(service, ["config", "logging"]))
    })
  end

  defp compile(nil), do: nil

  defp compile(logging) do
    config = Map.merge(@plan_defaults, logging)

    baseline = %{
      @defaults
      | categories: Enum.filter(@categories, &(Atom.to_string(&1) in config["categories"])),
        sample_ppm: config["sample_ppm"],
        slow_ms: config["slow_ms"]
    }

    case config["diagnostics"] do
      nil ->
        baseline

      %{"starts_at" => first, "expires_at" => last} = window ->
        diagnostic = %{
          baseline
          | sample_ppm: Map.get(window, "sample_ppm", 1_000_000),
            details: window["details"] == true,
            reveal_names: window["reveal_names"] == true,
            reveal_clients: window["reveal_clients"] == true
        }

        {baseline, first, last, diagnostic}
    end
  end

  # A local override uses elapsed time. A published window uses UTC, so that
  # replay, rollback and restart cannot grant another full interval.
  def current(service_id, protocol, configured \\ nil) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(__MODULE__, nil) do
      {expires, %{service_id: service, protocol: proto} = policy}
      when expires > now and service in [nil, service_id] and proto in [nil, protocol] ->
        policy

      _ ->
        active(configured)
    end
  end

  defp active(nil), do: @defaults

  defp active({baseline, first, last, diagnostic}) do
    now = System.system_time(:second)
    if first <= now and now < last, do: diagnostic, else: baseline
  end

  defp active(policy), do: policy

  def configure(opts, seconds) when is_map(opts) and is_integer(seconds) and seconds in 1..3600 do
    policy = Map.merge(@local_defaults, opts)

    if valid?(policy) do
      expires = System.monotonic_time(:millisecond) + seconds * 1000
      # Keep the console's fractional interface and compile its threshold once.
      threshold = ceil(policy.sample_rate * 1_000_000)
      :persistent_term.put(__MODULE__, {expires, Map.put(policy, :sample_ppm, threshold)})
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
    map_size(p) == map_size(@local_defaults) and is_list(p.categories) and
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
