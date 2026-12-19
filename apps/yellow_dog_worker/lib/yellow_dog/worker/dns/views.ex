defmodule YellowDog.Worker.Dns.Views do
  @moduledoc false
  alias YellowDog.ConfigSpec
  alias YellowDog.Worker.Dns.Acl

  def compile(views) when is_list(views) do
    Enum.reduce_while(views, {:ok, []}, fn
      %{"id" => id, "recursion_enabled" => recursion, "client_rules" => rules} = view, {:ok, acc}
      when is_binary(id) and is_boolean(recursion) and is_list(rules) ->
        with {:ok, rules} <- compile_rules(rules) do
          priority =
            cond do
              is_map_key(view, "priority") -> {0, view["priority"]}
              ConfigSpec.fallback_dns_view?(view) -> {2, 0}
              true -> {1, 0}
            end

          {:cont, {:ok, [{priority, id, recursion, rules} | acc]}}
        else
          error -> {:halt, error}
        end

      _view, _acc ->
        {:halt, {:error, :invalid_dns_views}}
    end)
    |> case do
      {:ok, compiled} -> {:ok, Enum.sort(compiled)}
      error -> error
    end
  end

  def compile(_views), do: {:error, :invalid_dns_views}

  def select(views, ip) do
    case decision(views, ip) do
      {:allow, policy} -> policy
      _ -> nil
    end
  end

  # A later explicit allow may override a denial, but a fallback cannot.
  def decision(views, ip) do
    Enum.reduce_while(views, nil, fn
      {{2, 0}, id, recursion, []}, nil ->
        {:halt, {:allow, %{scope: {:view, id}, recursion: recursion}}}

      {_priority, id, recursion, rules}, previous ->
        case first_match(rules, ip) do
          "allow" -> {:halt, {:allow, %{scope: {:view, id}, recursion: recursion}}}
          "deny" -> {:cont, {:deny, id}}
          nil -> {:cont, previous}
        end
    end)
    |> case do
      nil -> :no_match
      decision -> decision
    end
  end

  defp first_match(rules, ip) do
    Enum.find_value(rules, fn
      {action, :any} -> action
      {action, acl} -> if Acl.allowed?(acl, ip), do: action
    end)
  end

  defp compile_rules(rules) do
    Enum.reduce_while(rules, {:ok, []}, fn
      %{"action" => action, "kind" => "any"}, {:ok, acc} when action in ~w(allow deny) ->
        {:cont, {:ok, [{action, :any} | acc]}}

      %{"action" => action, "kind" => "networks", "networks" => networks}, {:ok, acc}
      when action in ~w(allow deny) and is_list(networks) ->
        {:ok, acl} = Acl.compile(networks)
        {:cont, {:ok, [{action, acl} | acc]}}

      _rule, _acc ->
        {:halt, {:error, :invalid_view_client_rules}}
    end)
    |> case do
      {:ok, compiled} -> {:ok, Enum.reverse(compiled)}
      error -> error
    end
  rescue
    _ -> {:error, :invalid_view_client_rules}
  end
end
