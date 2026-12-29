defmodule YellowDog.Management.DhcpLeases do
  @moduledoc """
  One live, bounded page per request. No lease data is written to the database
  or broadcast. Only the selected Worker receives the query. A process alias
  prevents late responses from filling the caller's mailbox.
  """
  alias YellowDog.ConfigSpec.LeasePage
  alias YellowDog.Management.{Domain, WorkerConnections}
  alias YellowDog.ManagementUI.PubSub

  @timeout 3_000
  def timeout, do: @timeout
  def topic(id), do: "dhcp_leases:" <> id

  def fetch(worker_id, type, opts \\ %{}) do
    with {:ok, options} <- LeasePage.options(opts),
         {:ok, connection} <- Domain.get_worker(worker_id),
         {:ok, scope} <- scope(worker_id, type, connection) do
      request = %{"request_id" => Ecto.UUID.generate(), "scope" => scope, "options" => options}
      query(worker_id, request)
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp query(id, request) do
    reply = :erlang.alias([:reply])

    try do
      :ok = Phoenix.PubSub.broadcast(PubSub, topic(id), {:dhcp_lease_query, reply, request})

      receive do
        {^reply, result} -> result
      after
        @timeout -> {:error, :timeout}
      end
    after
      :erlang.unalias(reply)
    end
  end

  # Recheck at dispatch and on reply. An older channel, a credential rotation
  # or a new target must never supply data to the current service view.
  def current?(%{"worker_id" => id, "type" => type} = scope, token) do
    with {:ok, connection} <- WorkerConnections.authenticated_connection(id, token),
         {:ok, ^scope} <- scope(id, type, connection) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp scope(id, type, %{"connection_status" => "connected"} = connection) do
    with nil <- connection["apply_error"],
         {:ok, %{"revision" => revision, "digest" => digest, "plan" => plan}} <-
           Domain.get_target(id),
         true <-
           revision == connection["applied_revision"] and digest == connection["applied_digest"] do
      running_scope(id, type, revision, plan, connection)
    else
      _ -> {:error, :stale}
    end
  end

  defp scope(_, _, _), do: {:error, :offline}

  defp running_scope(id, type, revision, plan, connection) do
    with true <- type in ~w(dhcpv4 dhcpv6),
         %{"id" => service, "desired_state" => "running"} <-
           Enum.find(plan["services"], &(&1["type"] == type)),
         %{"state" => "running", "dhcp" => _} <-
           get_in(connection, ["reported_services", service]) do
      {:ok, %{"worker_id" => id, "type" => type, "revision" => revision, "service_id" => service}}
    else
      _ -> {:error, :not_running}
    end
  end

  def decode(%{"page" => page} = response, request) when map_size(response) == 2 do
    if LeasePage.valid?(page, request["scope"], request["options"]),
      do: {:ok, page},
      else: {:error, :unavailable}
  end

  def decode(%{"error" => error} = response, _)
      when map_size(response) == 2 and error in ~w(stale not_running),
      do: {:error, String.to_existing_atom(error)}

  def decode(_, _), do: {:error, :unavailable}
end
