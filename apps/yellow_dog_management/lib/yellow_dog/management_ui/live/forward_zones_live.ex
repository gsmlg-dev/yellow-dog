defmodule YellowDog.ManagementUI.ForwardZonesLive do
  use YellowDog.ManagementUI, :live_view

  alias YellowDog.Management.{Access, DnsViews, ForwardZones}
  alias YellowDog.ManagementUI.CloudDnsForms

  @impl true
  def mount(params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Forwarding Zones",
       view_id: params["view_id"] || "fallback",
       view: nil,
       scoped?: Map.has_key?(params, "view_id"),
       modal: nil,
       editing: nil,
       error: nil,
       zones: [],
       workers: [],
       worker_names: %{},
       can_edit?: Access.authorize(socket.assigns.caller, "data:write") == :ok
     )
     |> refresh()}
  end

  @impl true
  def handle_event("add_zone", _params, %{assigns: %{can_edit?: true}} = socket) do
    socket = refresh(socket)

    if is_nil(socket.assigns.view) do
      {:noreply, socket}
    else
      {:noreply, assign(socket, modal: form(socket.assigns.workers, nil), editing: nil)}
    end
  end

  def handle_event("edit_zone", %{"id" => id}, %{assigns: %{can_edit?: true}} = socket) do
    socket = refresh(socket)

    case Enum.find(socket.assigns.zones, &(&1.id == id)) do
      nil -> {:noreply, socket}
      zone -> {:noreply, assign(socket, modal: form(socket.assigns.workers, zone), editing: zone)}
    end
  end

  def handle_event("close_modal", _params, socket),
    do: {:noreply, assign(socket, modal: nil, editing: nil)}

  def handle_event("submit_modal", params, %{assigns: %{modal: modal}} = socket)
      when is_map(modal) do
    %{caller: caller, editing: zone} = socket.assigns

    result =
      if zone,
        do: ForwardZones.update(caller, zone.id, zone.revision, params),
        else: ForwardZones.create(caller, Map.put(params, "view_id", socket.assigns.view_id))

    case result do
      {:ok, _zone} ->
        {:reply, %{},
         socket
         |> assign(modal: nil, editing: nil)
         |> refresh()
         |> put_flash(:info, "Forwarding zone saved. Publish a target to apply it to a Worker.")}

      {:error, %{message: message}} ->
        {:reply, %{error: message}, socket}
    end
  end

  def handle_event("delete_zone", %{"id" => id, "revision" => revision}, socket)
      when is_binary(revision) do
    with {revision, ""} <- Integer.parse(revision),
         %{revision: ^revision} <- Enum.find(socket.assigns.zones, &(&1.id == id)),
         {:ok, :deleted} <- ForwardZones.delete(socket.assigns.caller, id, revision) do
      {:noreply,
       socket
       |> refresh()
       |> put_flash(:info, "Forwarding zone deleted. Publish a target to apply the change.")}
    else
      {:error, %{message: message}} -> {:noreply, socket |> refresh() |> assign(error: message)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp refresh(socket) do
    with {:ok, view} <- DnsViews.get_resource(socket.assigns.view_id),
         {:ok, %{zones: zones, workers: workers}} <-
           ForwardZones.list(socket.assigns.caller, socket.assigns.view_id) do
      assign(socket,
        view: view,
        zones: zones,
        workers: workers,
        worker_names: Map.new(workers, &{&1.id, &1.name}),
        error: nil
      )
    else
      {:error, %{message: message}} ->
        assign(socket, zones: [], workers: [], error: message)
    end
  end

  defp form(workers, zone) do
    properties = %{
      name: %{
        type: "string",
        title: "DNS suffix",
        description: "Use a suffix such as corp.example. or . to match all other names.",
        minLength: 1,
        maxLength: 254
      },
      forwarders: %{
        type: "array",
        title: "Upstreams",
        minItems: 1,
        maxItems: 8,
        items: %{
          type: "object",
          title: "Upstream",
          additionalProperties: false,
          required: ["address"],
          properties: %{
            address: %{type: "string", title: "IP address", minLength: 1, maxLength: 64},
            port: %{type: "integer", title: "Port", minimum: 1, maximum: 65_535, default: 53}
          }
        }
      },
      worker_ids:
        CloudDnsForms.worker_field(Enum.map(workers, &%{"id" => &1.id, "name" => &1.name}))
    }

    initial =
      if zone do
        Map.take(zone, [:name, :forwarders, :worker_ids])
      else
        %{name: "", forwarders: [%{address: "", port: 53}], worker_ids: []}
      end

    %{
      id: "forward-zone-form-#{Ecto.UUID.generate()}",
      title: if(zone, do: "Edit forwarding zone", else: "Add forwarding zone"),
      textFields: ["name"],
      schema: %{
        type: "object",
        additionalProperties: false,
        required: ["name", "forwarders", "worker_ids"],
        properties: properties
      },
      initial: initial
    }
  end

  defp endpoint(%{"address" => address, "port" => port}) do
    if String.contains?(address, ":"), do: "[#{address}]:#{port}", else: "#{address}:#{port}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app caller={@caller} flash={@flash} current_path={@current_path}>
      <h1>
        {if @scoped? && @view, do: "#{@view["name"]} · Forwarding Zones", else: "Forwarding Zones"}
      </h1>
      <.link :if={@scoped? && @view} navigate={"/management/dns/views/#{@view_id}/zones"}>Back to Zones</.link>
      <p :if={@error} role="alert" class="alert alert-error">{@error}</p>
      <.card title="Configure query forwarding">
        <button
          :if={@can_edit? && @view}
          id="add-forward-zone"
          type="button"
          class="btn btn-primary"
          phx-click="add_zone"
        >
          Add forwarding zone
        </button>
        <p :if={@zones == []}>No forwarding zones configured.</p>
        <.data_grid
          :if={@zones != []}
          id="forward-zones"
          label="Forwarding zones"
          pin_actions={@can_edit?}
          table_class="table-hover"
        >
          <thead>
            <tr>
              <th scope="col">DNS suffix</th>
              <th scope="col">Upstreams</th>
              <th scope="col">Assigned Workers</th>
              <th
                :if={@can_edit?}
                scope="col"
                class="data-grid-actions-cell table-pin-right"
                data-pin-edge
              >
                Actions
              </th>
            </tr>
          </thead>
          <tbody>
            <tr :for={zone <- @zones} id={"forward-zone-#{zone.id}"}>
              <td>{zone.name}</td>
              <td>{Enum.map_join(zone.forwarders, ", ", &endpoint/1)}</td>
              <td>{Enum.map_join(zone.worker_ids, ", ", &Map.get(@worker_names, &1, &1))}</td>
              <td :if={@can_edit?} class="data-grid-actions-cell table-pin-right" data-pin-edge>
                <button
                  type="button"
                  class="btn btn-ghost btn-square"
                  title="Edit forwarding zone"
                  aria-label="Edit forwarding zone"
                  phx-click="edit_zone"
                  phx-value-id={zone.id}
                >
                  <.dm_mdi name="pencil" aria-hidden="true" />
                </button>
                <button
                  type="button"
                  class="btn btn-ghost btn-square"
                  title="Delete forwarding zone"
                  aria-label="Delete forwarding zone"
                  phx-click="delete_zone"
                  phx-value-id={zone.id}
                  phx-value-revision={zone.revision}
                  data-confirm={"Delete the forwarding zone #{zone.name}?"}
                >
                  <.dm_mdi name="delete" aria-hidden="true" />
                </button>
              </td>
            </tr>
          </tbody>
        </.data_grid>
      </.card>
      <CloudDnsForms.modal form={@modal} />
    </Layouts.app>
    """
  end
end
