defmodule YellowDog.ManagementUI.ZoneImportLive do
  use YellowDog.ManagementUI, :live_view

  alias YellowDog.ConfigSpec
  alias YellowDog.Management.{DnsRecordText, DnsViews, Domain, ZoneAssignmentChoices}
  alias YellowDog.ManagementUI.{CloudDnsForms, Hooks.CurrentPath, Submission}

  @max_toml_bytes 1_048_576

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       editor_reset: Ecto.UUID.generate(),
       dirty: false,
       page_title: "Import Zone",
       workers: Domain.list_workers(),
       server_id: nil,
       view_id: nil,
       modal: nil,
       scope_error: nil,
       base_path: "/management/zones",
       source_form: to_form(%{"toml" => ""}, as: "import"),
       selection_form: to_form(%{"resource_id" => ""}, as: "import"),
       plan: nil,
       resources: [],
       selected_resource: nil,
       preview_id: nil,
       import_keys: %{},
       errors: [],
       imported_zone: nil
     )}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    path_params = CurrentPath.route_path_params(socket, uri)
    server_id = path_params["server_id"]

    view_id = path_params["view_id"]

    base_path =
      cond do
        view_id -> "/management/dns/views/#{URI.encode(view_id, &URI.char_unreserved?/1)}/zones"
        server_id -> "/server/#{URI.encode(server_id, &URI.char_unreserved?/1)}/dns/zones"
        true -> "/management/zones"
      end

    {:noreply,
     socket
     |> clear_preview()
     |> assign(
       server_id: server_id,
       view_id: view_id,
       scope_error: scope_error(server_id, view_id),
       base_path: base_path,
       workers: Domain.list_workers(),
       editor_reset: Ecto.UUID.generate(),
       dirty: false
     )}
  end

  @impl true
  def handle_event("change_toml", %{"import" => params}, socket) when is_map(params) do
    {:noreply, update_source(socket, params["toml"])}
  end

  def handle_event("preview_import", %{"import" => params}, socket) when is_map(params) do
    toml = params["toml"]
    socket = update_source(socket, toml)

    with :ok <- bounded_toml(toml),
         {:ok, plan} <- ConfigSpec.decode(toml) do
      resources = plan["resources"]
      selected_resource = List.first(resources)
      selected_id = if selected_resource, do: selected_resource["id"], else: ""

      errors =
        if resources == [], do: ["WorkerPlan contains no DNS resources to import."], else: []

      {:noreply,
       assign(socket,
         plan: plan,
         resources: resources,
         selected_resource: selected_resource,
         preview_id: socket.assigns.preview_id || Ecto.UUID.generate(),
         selection_form: to_form(%{"resource_id" => selected_id}, as: "import"),
         import_keys:
           Map.new(
             resources,
             &{&1["id"], Map.get(socket.assigns.import_keys, &1["id"]) || Ecto.UUID.generate()}
           ),
         errors: errors
       )}
    else
      {:error, errors} -> {:noreply, assign(socket, :errors, error_messages(errors))}
    end
  end

  def handle_event("select_resource", %{"import" => params}, socket) when is_map(params) do
    case selected_resource(socket.assigns.resources, params["resource_id"]) do
      {:ok, resource} ->
        {:noreply,
         assign(socket,
           selected_resource: resource,
           dirty: true,
           selection_form: to_form(%{"resource_id" => resource["id"]}, as: "import"),
           errors: [],
           imported_zone: nil
         )}

      {:error, errors} ->
        {:noreply,
         assign(socket,
           selected_resource: nil,
           selection_form: to_form(%{"resource_id" => ""}, as: "import"),
           errors: errors,
           imported_zone: nil
         )}
    end
  end

  def handle_event(
        "import_zone",
        %{"import" => %{"resource_id" => id}, "_preview" => preview},
        %{assigns: %{view_id: view_id, preview_id: preview}} = socket
      )
      when is_binary(view_id) and is_binary(preview) do
    with {:ok, resource} <- selected_resource(socket.assigns.resources, id),
         {:ok, view} <- DnsViews.get_resource(view_id) do
      workers =
        view["worker_ids"]
        |> ZoneAssignmentChoices.dns_workers()

      form = %{
        id: "zone-import-#{Ecto.UUID.generate()}",
        title: "Import #{resource["content"]["name"]}",
        schema: %{
          type: "object",
          additionalProperties: false,
          required: ["worker_ids"],
          properties: %{"worker_ids" => CloudDnsForms.worker_field(workers)}
        },
        initial: %{"worker_ids" => []}
      }

      {:noreply, socket |> Submission.new() |> assign(:modal, %{form: form, resource: resource})}
    else
      {:error, error} -> {:noreply, assign(socket, :errors, error_messages(error))}
    end
  end

  def handle_event(
        "submit_modal",
        %{"worker_ids" => workers},
        %{assigns: %{view_id: view_id, modal: %{resource: resource}}} = socket
      ) do
    payload = %{"content" => resource["content"], "view_id" => view_id, "worker_ids" => workers}

    {socket, key} =
      Submission.prepare(socket, "create_zone", payload, socket.assigns.submission_id)

    case YellowDog.ManagementUI.Commands.command(socket, "create_zone", payload, key) do
      {:ok, zone} ->
        {:reply, %{},
         socket
         |> assign(:modal, nil)
         |> put_flash(:info, "DNS zone imported.")
         |> push_navigate(to: "#{socket.assigns.base_path}/#{zone["id"]}/records")}

      {:error, %{message: message}} ->
        {:reply, %{error: message}, socket}
    end
  end

  def handle_event("close_modal", _, socket), do: {:noreply, assign(socket, :modal, nil)}

  def handle_event(
        "import_zone",
        %{"import" => params} = event,
        %{assigns: %{view_id: nil}} = socket
      )
      when is_map(params) do
    worker_error = scope_error(socket.assigns.server_id, nil)

    with nil <- worker_error,
         true <- is_binary(event["_preview"]) && event["_preview"] == socket.assigns.preview_id,
         {:ok, resource} <- selected_resource(socket.assigns.resources, params["resource_id"]),
         {:ok, zone} <-
           YellowDog.ManagementUI.Commands.command(
             socket,
             "create_zone",
             %{"content" => resource["content"]},
             Map.fetch!(socket.assigns.import_keys, resource["id"])
           ) do
      {:noreply,
       socket
       |> assign(
         selected_resource: resource,
         selection_form: to_form(%{"resource_id" => resource["id"]}, as: "import"),
         imported_zone: zone,
         dirty: false,
         editor_reset: Ecto.UUID.generate(),
         errors: [],
         scope_error: nil
       )
       |> put_flash(:info, "Zone draft imported. No version was confirmed or applied.")}
    else
      false ->
        {:noreply,
         assign(socket,
           errors: [
             "Select a DNS resource from the current validated WorkerPlan. The import preview changed; review it before importing."
           ]
         )}

      {:error, errors} ->
        {:noreply, assign(socket, :errors, error_messages(errors))}

      message when is_binary(message) ->
        {:noreply, assign(socket, scope_error: message, errors: [message], imported_zone: nil)}
    end
  end

  def handle_event(_event, _params, socket) do
    {:noreply, assign(socket, :errors, ["Invalid import request. Validate a WorkerPlan first."])}
  end

  defp update_source(socket, toml) do
    if toml == socket.assigns.source_form.params["toml"] do
      socket
    else
      replace_source(socket, toml)
    end
  end

  defp replace_source(socket, toml) do
    {value, errors} =
      case bounded_toml(toml) do
        :ok -> {toml, []}
        {:error, errors} -> {"", errors}
      end

    socket
    |> clear_preview()
    |> assign(source_form: to_form(%{"toml" => value}, as: "import"), dirty: true, errors: errors)
  end

  defp clear_preview(socket) do
    assign(socket,
      plan: nil,
      modal: nil,
      resources: [],
      selected_resource: nil,
      preview_id: nil,
      selection_form: to_form(%{"resource_id" => ""}, as: "import"),
      import_keys: %{},
      errors: [],
      imported_zone: nil
    )
  end

  defp bounded_toml(toml) when is_binary(toml) and byte_size(toml) <= @max_toml_bytes,
    do: :ok

  defp bounded_toml(toml) when is_binary(toml),
    do: {:error, ["WorkerPlan TOML must be at most 1 MiB (1048576 bytes)."]}

  defp bounded_toml(_toml), do: {:error, ["WorkerPlan TOML must be text."]}

  defp selected_resource(resources, resource_id) when is_binary(resource_id) do
    case Enum.find(resources, &(&1["id"] == resource_id)) do
      nil -> {:error, ["Select a DNS resource from the validated WorkerPlan."]}
      resource -> {:ok, resource}
    end
  end

  defp selected_resource(_resources, _resource_id),
    do: {:error, ["Select a DNS resource from the validated WorkerPlan."]}

  defp scope_error(_server_id, view_id) when is_binary(view_id) do
    case DnsViews.get_resource(view_id) do
      {:ok, _view} -> nil
      {:error, error} -> error.message
    end
  end

  defp scope_error(nil, nil), do: nil

  defp scope_error(server_id, nil) do
    case Domain.get_worker(server_id) do
      {:ok, _worker} -> nil
      {:error, error} -> error.message <> ". Zone import is disabled for this selection."
    end
  end

  defp error_messages(%{message: message}), do: [message]

  defp error_messages(errors) when is_list(errors) do
    Enum.map(errors, fn
      %{path: path, message: message} ->
        location = if path == [], do: "WorkerPlan", else: Enum.map_join(path, ".", &to_string/1)
        location <> ": " <> message

      message when is_binary(message) ->
        message
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_path={@current_path}
      servers={Enum.map(@workers, &%{id: &1["id"], name: &1["name"]})}
    >
      <div id="zone-import-workflow" phx-hook="EditorGuard">
        <h1>Import Zone</h1>
        <div class="management-actions">
          <.link navigate={@base_path} class="btn btn-ghost">Zones</.link>
          <.link :if={!@view_id} navigate={@base_path <> "/new"} class="btn btn-primary">New Zone</.link>
        </div>
        <p class="management-help">
          Import one DNS Zone draft from a shared WorkerPlan TOML export. No Worker is required on
          the Management page. Import never confirms a version, assigns it, or applies a runtime change.
        </p>
        <div :if={@scope_error} id="zone-import-scope-error" class="alert alert-error" role="alert">
          {@scope_error}
        </div>
        <div :if={@errors != []} id="zone-import-errors" class="alert alert-error" role="alert">
          <ul>
            <li :for={message <- @errors}>{message}</li>
          </ul>
        </div>
        <.card title="Zone import">
          <p id="zone-import-format-help" class="management-help">
            Paste the complete WorkerPlan TOML downloaded from Management's Export TOML action
            (schema_version = 1), including services and resources. Maximum size: 1 MiB (1048576 bytes).
            Include exactly one apex SOA record and at least one apex NS record. The preview reports
            unsupported fields and records before import.
          </p>
          <.form
            for={@source_form}
            id="zone-import-form"
            phx-change="change_toml"
            phx-submit="preview_import"
            data-editor="true"
            data-editor-dirty={to_string(@dirty)}
            data-editor-reset={@editor_reset}
          >
            <label for="zone-import-toml" class="management-field">
              <span>WorkerPlan TOML</span>
              <textarea
                id="zone-import-toml"
                class="textarea"
                name="import[toml]"
                rows="14"
                maxlength="1048576"
                required
                aria-describedby="zone-import-format-help"
              >{@source_form[:toml].value}</textarea>
            </label>
            <div class="management-actions">
              <button
                id="validate-zone-import"
                type="submit"
                class="btn btn-primary"
                disabled={not is_nil(@scope_error)}
                phx-disable-with="Validating…"
              >Validate WorkerPlan</button>
              <.link navigate={@base_path} class="btn btn-ghost">Cancel</.link>
            </div>
          </.form>
        </.card>
        <.card :if={@plan} title="Validated WorkerPlan">
          <p id="zone-import-plan">
            Worker {@plan["worker_id"]}, target revision {@plan["revision"]}, {length(
              @plan["services"]
            )} services and {length(@resources)} DNS resources.
            Only the selected Zone content will be copied into a new Management draft.
          </p>
          <.form
            :if={@resources != []}
            for={@selection_form}
            id="zone-import-selection-form"
            phx-change="select_resource"
            phx-submit="import_zone"
            data-editor-submit="zone-import-form"
          >
            <input type="hidden" name="_preview" value={@preview_id} />
            <label class="management-field">
              <span>DNS resource</span>
              <select
                id="zone-import-resource"
                class="select"
                name="import[resource_id]"
                required
              >
                <option value="">Select a DNS resource</option>
                <option
                  :for={resource <- @resources}
                  value={resource["id"]}
                  selected={resource["id"] == @selection_form[:resource_id].value}
                >
                  {resource["content"]["name"]} — {resource["id"]} (version {resource["version"]})
                </option>
              </select>
            </label>
            <div :if={@selected_resource} id="zone-import-preview">
              <h2>{@selected_resource["content"]["name"]}</h2>
              <p>
                Source resource {@selected_resource["id"]}, version {@selected_resource["version"]}
              </p>
              <p>Digest <code>{@selected_resource["digest"]}</code></p>
              <.data_grid
                id="zone-import-records"
                label="Zone import record preview"
                wide
                table_class="table-hover"
              >
                <thead>
                  <tr>
                    <th scope="col">Name</th><th scope="col">Type</th><th scope="col">TTL</th><th scope="col">
                      RDATA
                    </th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={record <- @selected_resource["content"]["records"]}>
                    <td>{record["name"]}</td><td>{record["type"]}</td><td>{record["ttl"]}</td>
                    <td><code>{DnsRecordText.format(record)}</code></td>
                  </tr>
                </tbody>
              </.data_grid>
            </div>
            <div class="management-actions">
              <button
                id="import-zone-draft"
                type="submit"
                class="btn btn-warning"
                disabled={is_nil(@selected_resource) or not is_nil(@scope_error)}
                phx-disable-with="Importing…"
              >Import Zone</button>
            </div>
          </.form>
        </.card>
        <.card :if={@imported_zone} title="Imported Zone draft">
          <div id="zone-import-result">
            <p>{@imported_zone["name"]}, draft revision {@imported_zone["revision"]}</p>
            <p>No version was confirmed or applied. Review the draft before confirming it.</p>
            <.link
              navigate={"#{@base_path}/#{@imported_zone["id"]}/records"}
              class="btn btn-primary"
            >Review records</.link>
            <.link
              navigate={"#{@base_path}/#{@imported_zone["id"]}/edit"}
              class="btn btn-ghost"
            >Zone settings</.link>
          </div>
        </.card>
      </div>
      <CloudDnsForms.modal form={@modal && @modal.form} />
    </Layouts.app>
    """
  end
end
