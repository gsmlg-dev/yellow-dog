defmodule YellowDog.ManagementUI.DhcpLeasePanel do
  @moduledoc false
  use YellowDog.ManagementUI, :live_component

  alias YellowDog.Management.{Access, DhcpLeases}

  @limit 50

  @impl true
  def mount(socket) do
    {:ok, assign(socket, binding: nil, request: nil, q: "", page: 1, result: nil, error: nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    report = get_in(assigns.worker, ["reported_services", assigns.service_id]) || %{}
    socket = assign(socket, :counts, report["dhcp"])

    # WorkerLive polls status every five seconds. Request a page only when a
    # service becomes available, changes revision, or the operator asks for it.
    case binding(socket, report) do
      {:error, reason} ->
        {:ok, clear(socket, reason)}

      {:ok, binding} when binding == socket.assigns.binding ->
        {:ok, socket}

      {:ok, binding} ->
        {:ok, socket |> assign(binding: binding, q: "", page: 1) |> fetch_page()}
    end
  end

  defp binding(%{assigns: assigns} = socket, report) do
    worker = assigns.worker

    cond do
      not authorized?(assigns.caller) ->
        {:error, :forbidden}

      assigns.observation_error ->
        {:error, :unavailable}

      worker["connection_status"] != "connected" ->
        {:error, :offline}

      worker["apply_error"] != nil or assigns.target == nil or
        assigns.target["revision"] != worker["applied_revision"] or
          assigns.target["digest"] != worker["applied_digest"] ->
        {:error, :stale}

      report["state"] == "error" and is_binary(report["dhcp_error"]) ->
        {:error, report["dhcp_error"]}

      report["state"] in ["error", "stopped"] ->
        {:error, :not_running}

      report["state"] != "running" or not is_integer(worker["applied_revision"]) ->
        {:error, :stale}

      not connected?(socket) ->
        {:error, :connecting}

      true ->
        {:ok, {worker["id"], assigns.type, assigns.service_id, worker["applied_revision"]}}
    end
  end

  defp authorized?(caller) do
    Access.authorize(caller, "config:read") == :ok and
      Access.authorize(caller, "audit:read") == :ok
  end

  defp clear(socket, reason) do
    socket
    |> cancel_request()
    |> assign(binding: nil, request: nil, q: "", page: 1, result: nil, error: reason, counts: nil)
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket) when is_binary(q) and byte_size(q) <= 128 do
    {:noreply, socket |> assign(q: String.trim(q), page: 1) |> fetch_page()}
  end

  def handle_event("refresh", _, socket), do: {:noreply, fetch_page(socket)}

  def handle_event("next", _, %{assigns: %{page: page, result: %{"total" => total}}} = socket)
      when page * @limit < total do
    {:noreply, socket |> assign(:page, page + 1) |> fetch_page()}
  end

  def handle_event("previous", _, %{assigns: %{page: page}} = socket) when page > 1 do
    {:noreply, socket |> assign(:page, page - 1) |> fetch_page()}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp cancel_request(%{assigns: %{request: nil}} = socket), do: socket
  defp cancel_request(socket), do: cancel_async(socket, socket.assigns.request)

  defp fetch_page(%{assigns: %{binding: nil}} = socket), do: socket

  defp fetch_page(%{assigns: assigns} = socket) do
    if authorized?(assigns.caller) do
      {worker_id, type, _, _} = assigns.binding
      opts = %{"page" => assigns.page, "limit" => @limit, "q" => assigns.q}
      token = {:leases, make_ref()}

      socket
      |> cancel_request()
      |> assign(request: token, result: nil, error: nil)
      |> start_async(token, fn -> DhcpLeases.fetch(worker_id, type, opts) end)
    else
      clear(socket, :forbidden)
    end
  end

  @impl true
  def handle_async(token, outcome, %{assigns: %{request: token}} = socket) do
    socket = assign(socket, :request, nil)

    if authorized?(socket.assigns.caller) do
      {:noreply, receive_page(socket, outcome)}
    else
      {:noreply, clear(socket, :forbidden)}
    end
  end

  def handle_async(_, _, socket), do: {:noreply, socket}

  defp receive_page(socket, {:ok, {:ok, result}}) do
    binding = {result["worker_id"], result["type"], result["service_id"], result["revision"]}

    if binding == socket.assigns.binding and result["page"] == socket.assigns.page do
      assign(socket, result: result, received_at: System.system_time(:second))
    else
      assign(socket, :error, :stale)
    end
  end

  defp receive_page(socket, {:ok, {:error, reason}}), do: assign(socket, :error, reason)
  defp receive_page(socket, _), do: assign(socket, :error, :unavailable)

  defp status("dhcp_interface_unavailable"),
    do: "Replies paused. Check the interface, server address and IPv6 link-local address."

  defp status("dhcp_listener_failed"),
    do: "DHCP listener unavailable. Check the device and UDP port."

  defp status("dhcp_clock_changed"), do: "Replies paused. Check the Worker clock."
  defp status("dhcp_commit_failed"), do: "Lease write failed. Check persistent storage."
  defp status("dhcp_runtime_unavailable"), do: "DHCP runtime unavailable. Check Worker logs."
  defp status(:offline), do: "Worker offline. Current leases are unavailable."
  defp status(:not_running), do: "This DHCP service is not running."
  defp status(:stale), do: "Waiting for a current Worker service report."
  defp status(:timeout), do: "Worker lease request timed out."
  defp status(:connecting), do: "Connecting to the Worker…"
  defp status(:invalid_query), do: "Check the lease search and try again."
  defp status(:forbidden), do: "Lease details require audit access."
  defp status(_), do: "Current leases are unavailable."

  defp expiry(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, time} -> DateTime.to_iso8601(time)
      _ -> "Unknown"
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id="dhcp-leases">
      <.card title="Active leases">
        <p :if={@counts} class="management-help">
          Last report · Leases {@counts["leases"]} · Offers {@counts["offers"]} · Declined {@counts[
            "declined"
          ]}
        </p>
        <div :if={@counts && @counts["capacity"]} id="dhcp-health">
          <p>
            Dynamic addresses available · {@counts["available"]} of {@counts["capacity"]}
          </p>
          <p :if={@counts["capacity"] == 0} role="status">
            No dynamic addresses configured.
          </p>
          <p :if={@counts["capacity"] > 0 and @counts["available"] == 0} role="alert">
            Dynamic pool exhausted. New clients need a free address or a reservation.
          </p>
          <p
            :if={@counts["available"] > 0 and @counts["available"] * 10 <= @counts["capacity"]}
            role="alert"
          >
            Low pool capacity. At most 10% of dynamic addresses remain.
          </p>
          <p class="management-help">
            Since Worker startup · Packets {@counts["packets"]} · Dropped {@counts["dropped_packets"]} · Peak handler time {@counts[
              "max_latency_us"
            ]} µs · Lease write failures {@counts["persistence_errors"]}
          </p>
          <p :if={@counts["persistence_errors"] > 0} role="alert">
            Lease writes have failed. Check Worker storage before expanding the pool.
          </p>
        </div>
        <form
          :if={@binding}
          id="dhcp-lease-search"
          method="post"
          phx-submit="search"
          phx-target={@myself}
          class="management-actions"
        >
          <label class="form-control">
            <span class="label">{if @type == "dhcpv4",
              do: "IP or MAC address",
              else: "IP, DUID or IAID"}</span>
            <input
              type="search"
              class="input input-bordered"
              name="q"
              value={@q}
              maxlength="128"
              autocomplete="off"
            />
          </label>
          <button class="btn btn-primary" type="submit" phx-disable-with="Searching…">Search</button>
          <button
            class="btn btn-outline"
            type="button"
            phx-click="refresh"
            phx-target={@myself}
            disabled={@request != nil}
          >
            Refresh
          </button>
        </form>
        <p :if={@request} role="status">Loading leases…</p>
        <p :if={@error} id="dhcp-lease-status" role="status">{status(@error)}</p>
        <div :if={@result} class="space-y-4">
          <p role="status">
            {@result["total"]} matching leases · Applied revision {@result["revision"]} · Page {@page}
          </p>
          <p class="management-help">
            Snapshot received at {expiry(@received_at)}. Refresh to see lease changes.
          </p>
          <p :if={@result["leases"] == []}>
            {if @q == "" and @page == 1,
              do: "No active leases.",
              else: "No matching leases on this page."}
          </p>
          <div :if={@result["leases"] != []} class="overflow-x-auto">
            <table class="table">
              <thead>
                <tr>
                  <th>IP address</th>
                  <th>{if @type == "dhcpv4", do: "MAC address", else: "DUID / IAID"}</th>
                  <th>Assignment</th>
                  <th>Expires (UTC)</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={lease <- @result["leases"]}>
                  <td>{lease["ip"]}</td>
                  <td class="break-all">{lease["client"]}</td>
                  <td>{if lease["reserved"], do: "Reserved", else: "Dynamic"}</td>
                  <td>{expiry(lease["expires_at"])}</td>
                </tr>
              </tbody>
            </table>
          </div>
          <div class="management-actions">
            <button
              type="button"
              class="btn btn-outline"
              phx-click="previous"
              phx-target={@myself}
              disabled={@page == 1}
            >
              Previous
            </button>
            <button
              type="button"
              class="btn btn-outline"
              phx-click="next"
              phx-target={@myself}
              disabled={@page * @result["limit"] >= @result["total"]}
            >
              Next
            </button>
          </div>
        </div>
      </.card>
    </section>
    """
  end
end
