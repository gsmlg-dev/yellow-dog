defmodule YellowDog.ManagementUI.ResourceViewsLive do
  use YellowDog.ManagementUI, :live_view

  alias YellowDog.Management.{DnsViews, Domain}
  alias YellowDog.ManagementUI.{CloudDnsForms, DnsRulesText, DnsViewDeletionSummary}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: "DNS Views") |> close() |> reload()}
  end

  @impl true
  def handle_event("new", _, socket), do: {:noreply, open(socket, nil)}

  def handle_event("edit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.views, &(&1["id"] == id)) do
      nil -> {:noreply, socket}
      view -> {:noreply, open(socket, view)}
    end
  end

  def handle_event("close_modal", _, socket), do: {:noreply, close(socket)}

  def handle_event("submit_modal", params, %{assigns: %{form: form}} = socket)
      when is_map(form) and is_map(params) do
    with {:ok, raw} <- rule_text(params["client_rules"]),
         {:ok, rules} <- DnsRulesText.parse(raw),
         values = Map.put(params, "client_rules", rules),
         {:ok, _view} <-
           DnsViews.save_resource(socket.assigns.caller, changes(socket.assigns.editing, values)) do
      {:reply, %{}, socket |> close() |> reload() |> put_flash(:info, "DNS View saved")}
    else
      {:error, reason} -> {:reply, %{error: error(reason)}, socket}
    end
  end

  def handle_event("delete", %{"id" => id}, %{assigns: %{deleting: nil}} = socket) do
    case Enum.find(socket.assigns.views, &(&1["id"] == id)) do
      nil -> {:noreply, socket}
      view -> delete(socket, view, nil)
    end
  end

  def handle_event(
        "confirm_delete",
        %{"id" => id, "confirmation" => nonce},
        %{assigns: %{deleting: %{view: %{"id" => id} = view, nonce: nonce, impact: impact}}} =
          socket
      ) do
    delete(socket, view, impact["token"])
  end

  def handle_event("cancel_delete", _, socket), do: {:noreply, close(socket)}

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp delete(socket, view, token) do
    socket = socket |> clear_flash() |> close()

    case DnsViews.delete_resource(socket.assigns.caller, view["id"], view["revision"], token) do
      {:ok, _} ->
        {:noreply,
         socket
         |> reload()
         |> put_flash(:info, "DNS View deleted. Publish new Worker targets to apply the change.")}

      {:error, %{details: %{"deletion" => impact}}} ->
        {:noreply,
         assign(socket, deleting: %{view: view, impact: impact, nonce: Ecto.UUID.generate()})}

      {:error, reason} ->
        {:noreply, socket |> reload() |> put_flash(:error, error(reason))}
    end
  end

  defp changes(nil, params), do: params

  defp changes(view, params) do
    Map.merge(params, %{"id" => view["id"], "expected_revision" => view["revision"]})
  end

  defp rule_text(lines) when is_list(lines) do
    if Enum.all?(lines, &is_binary/1),
      do: {:ok, Enum.join(lines, "\n")},
      else: {:error, {:rules, "Enter one rule per row"}}
  end

  defp rule_text(_), do: {:error, {:rules, "Enter one rule per row"}}

  defp close(socket), do: assign(socket, editing: nil, form: nil, deleting: nil)

  defp reload(socket) do
    assign(socket,
      views: DnsViews.resources(),
      fallback: DnsViews.fallback(),
      workers: Domain.list_workers()
    )
  end

  defp open(%{assigns: %{workers: []}} = socket, _view), do: socket

  defp open(socket, view) do
    options =
      Enum.map(socket.assigns.workers, &%{value: &1["id"], label: "#{&1["name"]} · #{&1["id"]}"})

    fields = %{
      "name" => %{
        type: "string",
        title: "Name",
        minLength: 1,
        maxLength: 63,
        pattern: "^[A-Za-z0-9_-]+$"
      },
      "priority" => %{
        type: "integer",
        title: "Priority",
        minimum: 0,
        description: "Views with lower priorities are checked first."
      },
      "client_rules" => %{
        type: "array",
        title: "Client rules",
        description:
          "Rules are checked in order. Use allow any, deny any or allow networks 192.0.2.0/24.",
        items: %{type: "string", minLength: 1},
        maxItems: 128
      },
      "recursion_enabled" => %{type: "boolean", title: "Enable recursion", "x-widget": "switch"},
      "enabled" => %{type: "boolean", title: "Enable View", "x-widget": "switch"},
      "worker_ids" => %{
        type: "array",
        title: "Target Workers",
        items: %{type: "string", enum: Enum.map(options, & &1.value)},
        minItems: 1,
        uniqueItems: true,
        "x-widget": "checkbox-group",
        "x-options": options
      }
    }

    initial =
      (view ||
         %{
           "priority" => 100,
           "enabled" => true,
           "recursion_enabled" => false,
           "client_rules" => [%{"action" => "allow", "kind" => "any"}],
           "worker_ids" => []
         })
      |> Map.take(Map.keys(fields))
      |> Map.update!(
        "client_rules",
        &(&1 |> DnsRulesText.format() |> String.split("\n", trim: true))
      )

    form = %{
      id: "dns-view-modal-#{Ecto.UUID.generate()}",
      title: if(view, do: "Edit DNS View", else: "Add DNS View"),
      schema: %{
        type: "object",
        properties: fields,
        required: Map.keys(fields),
        additionalProperties: false
      },
      initial: initial
    }

    assign(socket, editing: view, form: form, deleting: nil)
  end

  defp error(%{message: message}), do: message
  defp error({:rules, message}), do: message
  defp error(_), do: "The DNS View could not be saved."

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app caller={@caller} flash={@flash} current_path={@current_path}>
      <h1>DNS Views</h1>
      <.card title="Views">
        <div class="management-actions">
          <button
            id="dns-view-new"
            type="button"
            class="btn btn-primary"
            phx-click="new"
            disabled={@workers == []}
          >Add DNS View</button>
        </div>
        <p :if={@workers == []}>Register a Worker to assign a View.</p>
        <.data_grid
          id="dns-view-resources"
          label="DNS Views"
          pin_actions
          table_class="table-hover"
        >
          <thead>
            <tr>
              <th scope="col">Name</th><th scope="col">Priority</th><th scope="col">Recursion</th><th scope="col">
                Workers
              </th><th scope="col" class="data-grid-actions-cell table-pin-right" data-pin-edge>
                Actions
              </th>
            </tr>
          </thead>
          <tbody>
            <tr :for={view <- @views} id={"dns-view-#{view["id"]}"}>
              <td>
                <.link navigate={"/management/dns/views/#{view["id"]}/zones"} class="link">
                  {view["name"]}
                </.link>
                <span :if={not view["enabled"]}>Disabled</span>
              </td>
              <td>{view["priority"]}</td>
              <td>{if view["recursion_enabled"], do: "Enabled", else: "Disabled"}</td>
              <td>
                {Enum.map_join(view["worker_ids"], ", ", fn id -> worker_name(@workers, id) end)}
              </td>
              <td class="data-grid-actions-cell table-pin-right" data-pin-edge>
                <button
                  type="button"
                  class="btn btn-outline"
                  phx-click="edit"
                  phx-value-id={view["id"]}
                >Edit</button>
                <button
                  type="button"
                  class="btn btn-ghost"
                  phx-click="delete"
                  phx-disable-with="Checking…"
                  phx-value-id={view["id"]}
                >Delete</button>
              </td>
            </tr>
            <tr id="dns-view-fallback">
              <td>
                <.link navigate="/management/dns/views/fallback/zones" class="link">
                  {@fallback["id"]}
                </.link>
              </td>
              <td>Last · No ACL</td>
              <td>{if @fallback["recursion_enabled"], do: "Enabled", else: "Disabled"}</td>
              <td>All Workers</td>
              <td class="data-grid-actions-cell table-pin-right" data-pin-edge></td>
            </tr>
          </tbody>
        </.data_grid>
      </.card>
      <.modal
        :if={@deleting}
        id="dns-view-delete-modal"
        title={"Delete DNS View “#{@deleting.view["name"]}”?"}
        show
        on_cancel={JS.push("cancel_delete")}
      >
        <DnsViewDeletionSummary.summary impact={@deleting.impact} />
        <:actions>
          <button
            id="dns-view-cancel-delete"
            type="button"
            class="btn btn-ghost"
            phx-click="cancel_delete"
          >
            Cancel
          </button>
          <button
            id="dns-view-confirm-delete"
            type="button"
            class="btn btn-error"
            phx-click="confirm_delete"
            phx-value-id={@deleting.view["id"]}
            phx-value-confirmation={@deleting.nonce}
            phx-disable-with="Deleting…"
          >Delete View and resources</button>
        </:actions>
      </.modal>
      <CloudDnsForms.modal form={@form} />
    </Layouts.app>
    """
  end

  defp worker_name(workers, id) do
    Enum.find_value(workers, id, fn worker -> if worker["id"] == id, do: worker["name"] end)
  end
end
