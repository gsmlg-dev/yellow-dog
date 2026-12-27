defmodule YellowDog.ManagementUI.ZoneSettingsForm do
  @moduledoc false
  use YellowDog.ManagementUI, :live_component

  alias YellowDog.Management.{CloudDns, ZoneSettings}
  alias YellowDog.ManagementUI.{CloudDnsForms, Commands, Submission}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, if(Map.has_key?(socket.assigns, :snapshot), do: socket, else: load(socket))}
  end

  defp load(socket) do
    %{caller: caller, view_id: view_id, zone_ids: ids, bulk: bulk} = socket.assigns

    socket =
      socket
      |> cancel_async(:zone_inventory)
      |> Submission.new()
      |> assign(dirty: false, error: nil, remote: nil)

    case ZoneSettings.load(caller, view_id, ids) do
      {:ok, snapshot} ->
        zone = hd(snapshot.zones)
        sources = Map.get(snapshot.links, zone.id, [])
        bound = Map.has_key?(snapshot.links, zone.id)
        assigned = Map.get(snapshot.assignments, zone.id, [])
        providers = if !bulk and !bound and snapshot.cloud_admin?, do: providers(caller), else: []

        counts =
          snapshot.assignments
          |> Map.values()
          |> List.flatten()
          |> Enum.frequencies_by(& &1.worker_id)

        params = %{
          "default_ttl" => to_string(zone.default_ttl),
          "cloud_sync" => to_string(bound and not zone.cloud_sync_paused),
          "provider_id" => "",
          "remote_id" => "",
          "mode" => if(bulk, do: "add", else: "replace"),
          "worker_ids" => if(bulk, do: [], else: Enum.map(assigned, & &1.worker_id))
        }

        assign(socket,
          snapshot: snapshot,
          zone: zone,
          sources: sources,
          providers: providers,
          worker_names: Enum.frequencies_by(snapshot.workers, & &1.name),
          counts: counts,
          params: params,
          reset: Ecto.UUID.generate()
        )

      {:error, error} ->
        assign(socket, snapshot: nil, error: error.message)
    end
  end

  defp providers(caller) do
    case CloudDns.providers(caller) do
      {:ok, providers} -> providers
      _ -> []
    end
  end

  @impl true
  def handle_event("reload_settings", _, socket), do: {:noreply, load(socket)}

  def handle_event("change_settings", %{"settings" => settings}, socket)
      when is_map(settings) and not is_nil(socket.assigns.snapshot) do
    params = normalize(settings)
    socket = socket |> Submission.edit(["save_zone_settings"]) |> assign(dirty: true, error: nil)
    {:noreply, change_provider(socket, params)}
  end

  def handle_event("save_settings", %{"_submission" => token, "settings" => settings}, socket)
      when is_map(settings) do
    params = normalize(settings)
    current = if params == socket.assigns.params, do: "save_zone_settings"

    if socket.assigns.snapshot && Submission.current?(socket, token, current) do
      save(assign(socket, params: params, dirty: true), params, token)
    else
      {:noreply, socket}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp normalize(settings) do
    workers = Map.get(settings, "worker_ids", [])
    ids = if is_list(workers), do: Enum.reject(workers, &(&1 == "")), else: [nil]

    settings
    |> Map.take(~w(default_ttl cloud_sync mode provider_id remote_id))
    |> Map.filter(fn {_, value} -> is_binary(value) end)
    |> Map.put("worker_ids", ids)
  end

  defp change_provider(%{assigns: %{bulk: true}} = socket, params),
    do: assign(socket, :params, params)

  defp change_provider(socket, params) do
    %{providers: providers, caller: caller, zone: zone} = socket.assigns
    id = params["provider_id"]
    previous = socket.assigns.params["provider_id"]
    socket = assign(socket, :params, params)

    cond do
      params["cloud_sync"] != "true" or id in [nil, ""] ->
        socket |> cancel_async(:zone_inventory) |> assign(remote: nil)

      id == previous ->
        socket

      Enum.any?(providers, &(&1.id == id)) ->
        name = zone.name

        socket
        |> cancel_async(:zone_inventory)
        |> assign(remote: :loading, params: Map.put(params, "remote_id", ""))
        |> start_async(:zone_inventory, fn ->
          with {:ok, zones} <- CloudDns.remote_zones(caller, id) do
            {:ok, id, Enum.filter(zones, &(&1.name == name))}
          end
        end)

      true ->
        assign(socket, remote: nil, error: "Choose a configured provider.")
    end
  end

  @impl true
  def handle_async(:zone_inventory, {:ok, {:ok, id, zones}}, socket) do
    {:noreply, assign(socket, remote: {:ok, id, zones})}
  end

  def handle_async(:zone_inventory, _, socket) do
    {:noreply,
     assign(socket,
       remote: :failed,
       error: "Unable to list cloud zones. Check provider access and try again."
     )}
  end

  defp save(socket, params, token) do
    %{snapshot: snapshot, view_id: view_id, zone_ids: ids, bulk: bulk} = socket.assigns

    payload = %{
      "view_id" => view_id,
      "zone_ids" => ids,
      "expected_token" => snapshot.token,
      "worker_ids" => params["worker_ids"],
      "mode" => if(bulk, do: params["mode"], else: "replace"),
      "expected_worker_revisions" => Map.new(snapshot.workers, &{&1.id, &1.revision})
    }

    with {:ok, payload} <- preferences(socket.assigns, payload, params) do
      {socket, key} = Submission.prepare(socket, "save_zone_settings", payload, token)

      case Commands.command(socket, "save_zone_settings", payload, key) do
        {:ok, _} ->
          send(self(), {:zone_settings_saved, ids, bulk})
          {:noreply, if(bulk, do: Submission.new(socket), else: load(socket))}

        {:error, error} ->
          {:noreply, assign(socket, :error, error.message)}
      end
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  defp preferences(%{bulk: true}, payload, _), do: {:ok, payload}

  defp preferences(assigns, payload, params) do
    with {ttl, ""} when ttl in 0..2_147_483_647 <- Integer.parse(params["default_ttl"] || ""),
         flag when flag in ~w(true false) <- params["cloud_sync"] do
      settings = %{"default_ttl" => ttl, "cloud_sync" => flag == "true"}

      cond do
        flag == "false" or Map.has_key?(assigns.snapshot.links, assigns.zone.id) ->
          {:ok, Map.put(payload, "settings", settings)}

        valid_source?(assigns.remote, params) ->
          source = Map.take(params, ~w(provider_id remote_id))
          {:ok, Map.put(payload, "settings", Map.merge(settings, source))}

        true ->
          {:error, "Choose a matching cloud zone from the selected provider."}
      end
    else
      _ -> {:error, "Default TTL must be an integer from 0 to 2147483647 seconds."}
    end
  end

  defp valid_source?({:ok, id, zones}, %{"provider_id" => id, "remote_id" => remote}),
    do: Enum.any?(zones, &(&1.id == remote))

  defp valid_source?(_, _), do: false

  defp zone_options({:ok, _, zones}), do: CloudDnsForms.zone_options(zones)
  defp zone_options(_), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <p :if={@error} id="zone-settings-error" class="alert alert-error" role="alert">{@error}</p>
      <button
        :if={@bulk && !@snapshot}
        type="button"
        class="btn btn-ghost"
        phx-click="cancel_bulk"
        data-zone-cancel
      >Close</button>
      <form
        :if={@snapshot}
        id={if @bulk, do: "zone-workers-form", else: "zone-settings-form"}
        phx-target={@myself}
        phx-change="change_settings"
        phx-submit="save_settings"
        data-editor="true"
        data-editor-dirty={to_string(@dirty)}
        data-editor-reset={@reset}
      >
        <input name="_submission" type="hidden" value={@submission_id} />
        <div :if={@bulk}>
          <p class="management-help">
            {length(@zone_ids)} selected · {Enum.map_join(@snapshot.zones, ", ", & &1.name)}
          </p>
          <label class="management-field">
            <span>Assignment action</span>
            <select name="settings[mode]" id="zone-worker-action" class="select">
              <option value="add" selected={@params["mode"] == "add"}>Add Workers</option>
              <option value="remove" selected={@params["mode"] == "remove"}>Remove Workers</option>
              <option value="replace" selected={@params["mode"] == "replace"}>
                Replace all assignments
              </option>
            </select>
          </label>
          <p :if={@params["mode"] == "replace"} class="alert alert-warning">
            Each selected zone will use only the checked Workers. Leaving all unchecked removes all assignments.
          </p>
        </div>
        <div :if={!@bulk}>
          <label class="management-field">
            <span>Default TTL (seconds)</span>
            <input
              id="zone-default-ttl"
              class="input"
              type="number"
              name="settings[default_ttl]"
              value={@params["default_ttl"]}
              min="0"
              max="2147483647"
              required
            />
          </label>
          <p class="management-help">Applies to new records. Existing TTLs stay unchanged.</p>
          <input
            type="hidden"
            name="settings[cloud_sync]"
            value={if @snapshot.cloud_admin?, do: "false", else: @params["cloud_sync"]}
          />
          <label class="management-actions">
            <input
              id="zone-cloud-sync"
              class="checkbox"
              type="checkbox"
              name="settings[cloud_sync]"
              value="true"
              disabled={!@snapshot.cloud_admin?}
              checked={@params["cloud_sync"] == "true"}
            />
            <span>Enable cloud sync</span>
          </label>
          <p :if={@sources != []} class="management-help">
            {Enum.map_join(@sources, ", ", & &1.name)} · Turning sync off keeps the connection and pauses pulls and pushes.
          </p>
          <div :if={@snapshot.cloud_admin? and @params["cloud_sync"] == "true" and @sources == []}>
            <.link :if={@providers == []} navigate="/system/cloud-providers" class="link">Configure a Cloud Provider</.link>
            <label :if={@providers != []} class="management-field">
              <span>Cloud Provider</span>
              <select id="zone-cloud-provider" name="settings[provider_id]" class="select" required>
                <option value="">Select a provider</option>
                {Phoenix.HTML.Form.options_for_select(
                  CloudDnsForms.provider_options(@providers),
                  @params["provider_id"]
                )}
              </select>
            </label>
            <p :if={@remote == :loading} role="status">Loading cloud zones…</p>
            <p :if={match?({:ok, _, []}, @remote)} role="status">
              No cloud zone matches {@zone.name}.
            </p>
            <label :if={zone_options(@remote) != []} class="management-field">
              <span>Cloud zone</span>
              <select id="zone-cloud-remote" name="settings[remote_id]" class="select" required>
                <option value="">Select a cloud zone</option>
                {Phoenix.HTML.Form.options_for_select(zone_options(@remote), @params["remote_id"])}
              </select>
            </label>
            <p class="management-help">
              Saving links the zone. Use Sync from cloud in the zone list to replace local records.
            </p>
          </div>
        </div>
        <fieldset id="zone-worker-options">
          <legend>Workers</legend>
          <p :if={@snapshot.workers == []}>No Workers in this View have a DNS service.</p>
          <div class="management-actions">
            <label :for={worker <- @snapshot.workers} class="management-actions" title={worker.id}>
              <input
                class="checkbox"
                type="checkbox"
                name="settings[worker_ids][]"
                value={worker.id}
                checked={worker.id in @params["worker_ids"]}
              />
              <span>{worker.name}<span :if={@worker_names[worker.name] > 1}> · {worker.id}</span></span>
              <span :if={@bulk} class="badge">{Map.get(@counts, worker.id, 0)}/{length(@zone_ids)}</span>
            </label>
          </div>
          <p :if={@bulk} class="management-help">
            Counts show existing assignments across the selected zones.
          </p>
          <p class="management-help">
            Existing assignments keep their version. New assignments use the latest confirmed version.
            <span :if={map_size(@snapshot.versions) < length(@zone_ids)}>The first assignment confirms v1 for zones without a version.</span>
            Saving does not publish to Workers.
          </p>
        </fieldset>
        <div class="management-actions">
          <button
            id={if @bulk, do: "zone-workers-save", else: "zone-settings-save"}
            class="btn btn-primary"
            type="submit"
            phx-disable-with="Saving…"
            disabled={@remote == :loading}
          >
            {if @bulk, do: "Save assignments", else: "Save settings"}
          </button>
          <button
            :if={!@bulk}
            type="button"
            class="btn btn-ghost"
            phx-click="reload_settings"
            phx-target={@myself}
            data-editor-discard="zone-settings-form"
          >Reload settings</button>
          <.link :if={!@bulk} patch={@back} class="btn btn-ghost">Cancel</.link>
          <button
            :if={@bulk}
            type="button"
            class="btn btn-ghost"
            phx-click="cancel_bulk"
            data-zone-cancel
          >Cancel</button>
        </div>
      </form>
    </div>
    """
  end
end
