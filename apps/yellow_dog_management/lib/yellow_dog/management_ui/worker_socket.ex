defmodule YellowDog.ManagementUI.WorkerSocket do
  @moduledoc """
  Worker WebSocket at `/api/worker/connect`.

  The handshake carries only the UUID `worker_id` query parameter, so no credential
  reaches proxy access logs. The Worker token travels in the channel join payload
  and is authenticated when the Worker channel joins.
  """
  use Phoenix.Socket

  channel "worker:*", YellowDog.ManagementUI.WorkerChannel

  @impl true
  def connect(%{"worker_id" => id}, socket, info) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, ^id} ->
        {:ok, assign(socket, worker_id: id, private_transport: private_transport?(info))}

      _ ->
        :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  # Use the actual connection, never the Host header or client parameters.
  # Management also supports a TLS terminator on its loopback interface.
  defp private_transport?(%{uri: %URI{scheme: "https"}}), do: true

  defp private_transport?(%{peer_data: %{address: address}}),
    do: address in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]

  defp private_transport?(_), do: false

  @impl true
  def id(socket), do: "worker_socket:" <> socket.assigns.worker_id
end
