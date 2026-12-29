defmodule YellowDog.Worker.FlowAudit.Evidence do
  @moduledoc """
  DNS evidence is separate from diagnostic sampling. Only an active, same-Worker
  observer can receive it. Keep the candidate in the request until the transport
  reports a successful local write or UDP handoff.
  """
  alias YellowDog.Worker.FlowAudit

  @max_answers 64
  @max_hops 16

  def prepare(
        table,
        %{response: %{tc: 0}, query: %{qtype: type}} = trace,
        {0, _, _, [_ | _] = answers, _, _}
      )
      when is_reference(table) and type in [1, 28] do
    with [{:observer, {pid, _} = observer}] <- :ets.lookup(table, :observer),
         true <- Process.alive?(pid),
         true <- length(answers) <= @max_answers,
         name when is_binary(name) <- normalize(trace.query.qname),
         [_ | _] = addresses <- follow(index(answers), name, type, 86_400, @max_hops) do
      Map.put(trace, :audit, {observer, name, addresses})
    else
      _ -> trace
    end
  rescue
    # A retiring observer, or an unrepresentable RR, must not fail a DNS reply.
    _ -> trace
  end

  def prepare(_, trace, _), do: trace

  def finish(%{audit: {target, name, addresses}, client: client}, outcome)
      when outcome in [:handed_off, :sent] do
    FlowAudit.offer(target, {:dns, client, name, addresses, System.system_time(:millisecond)})
  end

  def finish(_, _), do: :ok

  # Normalize owners only once, even for a long chain on the DNS send path.
  defp index(answers) do
    answers
    |> Enum.filter(&(&1.class.value == <<1::16>>))
    |> Enum.group_by(&normalize(&1.name))
  end

  # Never infer intent from unrelated owner names, authority or glue. Enforce
  # the shortest remaining TTL along the alias chain, including cache hits.
  defp follow(_records, _, _, _, 0), do: []
  defp follow(_records, nil, _, _, _), do: []

  defp follow(records, owner, type, limit, hops) do
    {matching, rest} = Map.pop(records, owner, [])

    case Enum.filter(matching, &(&1.type.value == <<5::16>>)) do
      [%{ttl: ttl, data: %{data: target}}] when ttl > 0 ->
        follow(rest, normalize(target), type, min(limit, ttl), hops - 1)

      [] ->
        for %{type: %{value: <<^type::16>>}, data: %{data: ip}, ttl: ttl} <- matching,
            is_tuple(ip),
            ttl > 0,
            do: {ip, min(ttl, limit)}

      _ ->
        []
    end
  end

  defp normalize(domain) do
    name = domain |> to_string() |> String.trim_trailing(".")

    if byte_size(name) in 1..253 and
         Regex.match?(~r/\A[A-Za-z0-9_-]{1,63}(?:\.[A-Za-z0-9_-]{1,63})*\z/, name),
       do: String.downcase(name, :ascii)
  end
end
