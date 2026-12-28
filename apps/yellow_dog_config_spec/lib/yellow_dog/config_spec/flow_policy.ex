defmodule YellowDog.ConfigSpec.FlowPolicy do
  @moduledoc """
  Shared validation of short-lived manual actions. A WorkerPlan grants only
  the capability. Actual choices are scoped to one published revision.
  """
  alias YellowDog.ConfigSpec
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @label ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  @limit 16

  def limit, do: @limit

  def valid_ip?(address) when is_binary(address) and byte_size(address) in 1..45 do
    case :inet.parse_strict_address(:binary.bin_to_list(address)) do
      {:ok, ip} -> external?(ip) and to_string(:inet.ntoa(ip)) == address
      _ -> false
    end
  end

  def valid_ip?(_), do: false

  defp external?({a, b, _, _}) do
    a in 1..223 and a not in [10, 127] and
      not (a == 100 and b in 64..127) and
      not (a == 169 and b == 254) and
      not (a == 172 and b in 16..31) and
      not (a == 192 and b == 168) and
      not (a == 198 and b in [18, 19])
  end

  defp external?({a, _, _, _, _, _, _, _}), do: a in 0x2000..0x3FFF

  def valid_name?(name) when is_binary(name) and byte_size(name) in 3..253 do
    labels = String.split(name, ".")
    last = List.last(labels)

    length(labels) >= 2 and Enum.all?(labels, &Regex.match?(@label, &1)) and
      last not in ~w(local localhost arpa internal) and Regex.match?(~r/[a-z]/, last)
  end

  def valid_name?(_), do: false

  def permitted?(%{"services" => services}, kind, target) do
    with %{"config" => config, "desired_state" => "running"} <-
           Enum.find(services, &(&1["type"] == "flow_audit")),
         true <- config["response_mode"] in [kind, "both"] do
      case kind do
        "dns" ->
          valid_name?(target) and
            Enum.any?(services, &(&1["type"] == "dns" and &1["desired_state"] == "running"))

        "alias" ->
          valid_ip?(target) and target not in [config["exporter"], config["listen_address"]] and
            not ConfigSpec.local_address?(
              :inet.parse_strict_address(String.to_charlist(target)) |> elem(1),
              config["networks"]
            )

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  def permitted?(_, _, _), do: false

  def valid_batch?(
        %{"worker_id" => id, "revision" => rev} = plan,
        %{
          "worker_id" => id,
          "revision" => rev,
          "nonce" => nonce,
          "issued_at_ms" => issued,
          "rules" => rules
        } = batch,
        now
      )
      when map_size(batch) == 5 and is_integer(issued) and is_binary(nonce) and
             is_list(rules) and length(rules) <= @limit do
    (now - issued) in -5_000..60_000 and Regex.match?(@uuid, nonce) and
      Enum.all?(rules, &valid_rule?(plan, &1, issued)) and
      Enum.uniq_by(rules, & &1["id"]) == rules and
      Enum.uniq_by(rules, & &1["target"]) == rules
  end

  def valid_batch?(_, _, _), do: false

  defp valid_rule?(
         plan,
         %{"id" => id, "kind" => kind, "target" => target, "expires_at_ms" => until} = rule,
         issued
       )
       when map_size(rule) == 4 and is_binary(id) and is_integer(until) do
    (until - issued) in 1..3_600_000 and Regex.match?(@uuid, id) and
      permitted?(plan, kind, target)
  end

  defp valid_rule?(_, _, _), do: false
end
