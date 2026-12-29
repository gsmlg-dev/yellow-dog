defmodule YellowDog.ManagementUI.RecordsLive do
  use YellowDog.ManagementUI, :live_view

  alias YellowDog.ConfigSpec
  alias YellowDog.Management.{DnsRecordText, Domain, ZoneSettings}
  alias YellowDog.ManagementUI.{DnsRecordExports, DnsRecordFields, Submission}
  alias YellowDog.ManagementUI.Hooks.CurrentPath

  @max_bulk_bytes 1_048_576
  @record_types ConfigSpec.record_types()
  @record_type_filter ["all" | @record_types]
  @page_size 20

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(Submission.new(socket),
       editor_reset: Ecto.UUID.generate(),
       dirty: false,
       page_title: "DNS Records",
       workers: Domain.list_workers(),
       zone: nil,
       zone_id: nil,
       server_id: nil,
       rr_index: nil,
       filter: "",
       type_filter: "all",
       record_page: 1,
       sort_field: nil,
       sort_order: :asc,
       stale_editor: false,
       scope_error: nil,
       error: nil,
       form: to_form(new_record("A"), as: "record"),
       bulk_preview: nil,
       bulk_form: to_form(%{"records" => ""}, as: "bulk")
     )}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    previous = socket.assigns.zone
    path_params = CurrentPath.route_path_params(socket, uri)
    server_id = path_params["server_id"]
    zone_id = path_params["zone_id"]

    view_id = path_params["view_id"]

    zone_path =
      cond do
        view_id -> "/management/dns/views/#{segment(view_id)}/zones/#{segment(zone_id)}"
        server_id -> "/server/#{segment(server_id)}/dns/zones/#{segment(zone_id)}"
        true -> "/management/zones/#{segment(zone_id)}"
      end

    socket =
      socket
      |> Submission.new()
      |> assign(
        editor_reset: Ecto.UUID.generate(),
        dirty: false,
        workers: Domain.list_workers(),
        server_id: server_id,
        zone_id: zone_id,
        zone_path: zone_path,
        records_path: zone_path <> "/records",
        zone: nil,
        rr_index: nil,
        stale_editor: false,
        validation_errors: [],
        scope_error: nil,
        error: nil,
        form: to_form(new_record("A"), as: "record"),
        bulk_preview: nil,
        bulk_form: to_form(%{"records" => ""}, as: "bulk")
      )

    with :ok <- worker_scope(server_id),
         {:ok, zone} <- Domain.get_zone(zone_id),
         :ok <- view_scope(view_id, zone),
         :ok <- check_row_revision(socket.assigns.live_action, previous, zone),
         {:ok, index} <- route_index(socket.assigns.live_action, path_params, zone) do
      default_ttl = ZoneSettings.default_ttl(zone_id)

      form_record =
        if is_integer(index),
          do: Enum.at(zone["records"], index),
          else: new_record("A", default_ttl)

      {:noreply,
       assign(socket,
         zone: zone,
         default_ttl: default_ttl,
         rr_index: index,
         form: record_form(form_record)
       )}
    else
      :stale_row ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "Zone draft changed. Select the record again in the refreshed list."
         )
         |> push_patch(to: socket.assigns.records_path, replace: true)}

      {:error, %{message: message}} ->
        {:noreply, assign(socket, :scope_error, message)}

      {:error, message} ->
        {:noreply, assign(socket, :scope_error, message)}
    end
  end

  # A pull or another edit can move a different record into the clicked row's ordinal.
  defp check_row_revision(:edit, %{"id" => id, "revision" => old}, %{
         "id" => id,
         "revision" => new
       })
       when old != new,
       do: :stale_row

  defp check_row_revision(_, _, _), do: :ok

  defp view_scope(nil, zone), do: view_scope("fallback", zone)
  defp view_scope(view_id, %{"view_id" => view_id}), do: :ok
  defp view_scope(_view_id, _zone), do: {:error, "Zone not found in this View"}

  @impl true
  def handle_event(event, params, socket) when event in ~w(save save_bulk delete_record) do
    edited =
      case {event, params} do
        {"save", %{"record" => input}} when is_map(input) ->
          if record_form(input).params == socket.assigns.form.params, do: "update_zone"

        {"save_bulk", %{"bulk" => %{"records" => input}}} ->
          if input == socket.assigns.bulk_form.params["records"], do: "update_zone"

        _ ->
          nil
      end

    if Submission.current?(socket, params["_submission"], edited),
      do: handle_submission(event, params, socket),
      else: {:noreply, socket}
  end

  def handle_event("filter", %{"filter" => filter, "type" => type}, socket)
      when is_binary(filter) and byte_size(filter) <= 512 and type in @record_type_filter do
    if String.valid?(filter) do
      {:noreply, assign(socket, filter: filter, type_filter: type, record_page: 1, error: nil)}
    else
      {:noreply, assign(socket, :error, "Invalid record filter.")}
    end
  end

  def handle_event("filter", _params, socket),
    do: {:noreply, assign(socket, :error, "Invalid record filter.")}

  def handle_event("sort_records", %{"field" => field}, socket) when field in ~w(name type ttl) do
    order =
      if socket.assigns.sort_field == field and socket.assigns.sort_order == :asc,
        do: :desc,
        else: :asc

    {:noreply, assign(socket, sort_field: field, sort_order: order, record_page: 1)}
  end

  def handle_event("page_records", %{"page" => page}, socket)
      when is_binary(page) and byte_size(page) <= 10 do
    case Integer.parse(page) do
      {n, ""} when n > 0 -> {:noreply, assign(socket, record_page: n)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("refresh", _params, socket) do
    with :ok <- worker_scope(socket.assigns.server_id),
         {:ok, zone} <- Domain.get_zone(socket.assigns.zone_id) do
      if (socket.assigns.live_action != :index and socket.assigns.zone) &&
           zone["revision"] != socket.assigns.zone["revision"] do
        {:noreply, assign(socket, stale_editor: true, bulk_preview: nil, error: stale_message())}
      else
        socket = assign(socket, workers: Domain.list_workers(), error: nil)

        socket =
          if socket.assigns.live_action == :index, do: assign(socket, zone: zone), else: socket

        {:noreply, socket}
      end
    else
      {:error, error} ->
        message = if is_map(error), do: error.message, else: error
        {:noreply, assign(socket, zone: nil, bulk_preview: nil, scope_error: message)}
    end
  end

  def handle_event("export_csv", _params, socket) do
    with :ok <- mutation_scope(socket),
         :ok <- action_allowed(socket, [:index]) do
      records = Enum.map(matching_records(socket.assigns), &elem(&1, 0))

      {:noreply,
       push_event(socket, "download_csv", %{
         content: DnsRecordExports.csv(records),
         filename: "dns_records_#{socket.assigns.zone["id"]}.csv"
       })}
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  def handle_event("export_bind", _params, socket) do
    with :ok <- mutation_scope(socket),
         :ok <- action_allowed(socket, [:index]) do
      {:noreply,
       push_event(socket, "download_text", %{
         content: DnsRecordExports.bind(socket.assigns.zone),
         filename: "dns_zone_#{socket.assigns.zone["id"]}.zone"
       })}
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  def handle_event(
        "validate",
        %{"record" => params},
        %{assigns: %{zone: %{}, live_action: action}} = socket
      )
      when is_map(params) and action in [:new, :edit] do
    if params["type"] in @record_types do
      defaults = new_record(params["type"])
      data = if is_map(params["data"]), do: params["data"], else: %{}
      data = Map.merge(defaults["data"], Map.take(data, DnsRecordFields.keys(params["type"])))
      form = record_form(Map.put(params, "data", data))

      socket =
        if form.params != socket.assigns.form.params,
          do: Submission.edit(socket, ["update_zone"]),
          else: socket

      {:noreply,
       assign(socket,
         form: form,
         validation_errors: validate_record(socket.assigns, form.params),
         error: if(socket.assigns.stale_editor, do: stale_message()),
         dirty: socket.assigns.dirty || form.params != socket.assigns.form.params
       )}
    else
      {:noreply, assign(socket, :error, "Unsupported record type.")}
    end
  end

  def handle_event("preview_bulk", %{"bulk" => %{"records" => input}}, socket)
      when is_binary(input) do
    socket =
      if input != socket.assigns.bulk_form.params["records"],
        do: Submission.edit(socket, ["update_zone"]),
        else: socket

    socket =
      assign(socket,
        dirty: socket.assigns.dirty || input != socket.assigns.bulk_form.params["records"],
        bulk_form: to_form(%{"records" => input}, as: "bulk"),
        bulk_preview: nil
      )

    with :ok <- mutation_scope(socket),
         :ok <- action_allowed(socket, [:bulk]),
         {:ok, preview} <- bulk_preview(socket.assigns.zone, input, socket.assigns.default_ttl) do
      {:noreply, assign(socket, bulk_preview: preview, error: nil)}
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  def handle_event("preview_bulk", _params, socket) do
    {:noreply, assign(socket, bulk_preview: nil, error: "Invalid bulk preview request.")}
  end

  def handle_event(_event, _params, socket) do
    {:noreply, assign(socket, :error, "Invalid record action or form data.")}
  end

  defp handle_submission("save", %{"record" => params} = payload, socket) when is_map(params) do
    socket = assign(socket, :form, record_form(params))

    with :ok <- mutation_scope(socket),
         :ok <- action_allowed(socket, [:new, :edit]),
         {:ok, record} <- single_record(params, socket.assigns.zone["name"]) do
      persist(socket, candidate_records(socket.assigns, record), payload["_submission"])
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  defp handle_submission("save_bulk", %{"bulk" => %{"records" => input}} = payload, socket)
       when is_binary(input) do
    socket = assign(socket, :bulk_form, to_form(%{"records" => input}, as: "bulk"))

    with :ok <- mutation_scope(socket),
         :ok <- action_allowed(socket, [:bulk]),
         %{source: ^input, revision: revision, content: content} <- socket.assigns.bulk_preview,
         true <- revision == socket.assigns.zone["revision"] do
      persist(socket, content["records"], payload["_submission"])
    else
      {:error, message} ->
        {:noreply, assign(socket, bulk_preview: nil, error: message)}

      _unreviewed ->
        {:noreply,
         assign(socket,
           bulk_preview: nil,
           error: "Review a valid preview of the current bulk input before appending records."
         )}
    end
  end

  defp handle_submission("delete_record", %{"rr_index" => ordinal} = payload, socket) do
    with :ok <- mutation_scope(socket),
         :ok <- action_allowed(socket, [:index]),
         {:ok, index} <- ordinal(ordinal, length(socket.assigns.zone["records"])) do
      persist(
        socket,
        List.delete_at(socket.assigns.zone["records"], index),
        payload["_submission"]
      )
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  defp handle_submission(_event, _params, socket),
    do: {:noreply, assign(socket, :error, "Invalid record action or form data.")}

  defp persist(socket, records, token) do
    zone = socket.assigns.zone

    params = %{
      "id" => zone["id"],
      "expected_revision" => zone["revision"],
      "name" => zone["name"],
      "records" => records
    }

    {socket, key} = Submission.prepare(socket, "update_zone", params, token)

    case YellowDog.ManagementUI.Commands.command(socket, "update_zone", params, key) do
      {:ok, saved} ->
        {:noreply,
         socket
         |> assign(zone: saved, bulk_preview: nil, error: nil)
         |> put_flash(
           :info,
           "Zone draft records saved. Immutable versions and Worker runtime are unchanged."
         )
         |> push_patch(to: socket.assigns.records_path)}

      {:error, error} ->
        socket =
          if socket.assigns.live_action == :bulk and error.code == "revision_conflict",
            do: assign(socket, bulk_preview: nil, stale_editor: true),
            else: socket

        {:noreply, assign(socket, :error, error.message <> error_details(error))}
    end
  end

  defp error_details(%{details: details}) when map_size(details) > 0,
    do: ": " <> Jason.encode!(details)

  defp error_details(_error), do: ""

  defp mutation_scope(%{assigns: %{scope_error: message}}) when is_binary(message),
    do: {:error, message}

  defp mutation_scope(%{assigns: %{zone: nil}}), do: {:error, "Zone is unavailable."}
  defp mutation_scope(%{assigns: %{stale_editor: true}}), do: {:error, stale_message()}
  defp mutation_scope(socket), do: worker_scope(socket.assigns.server_id)

  defp stale_message,
    do: "Zone draft changed. Return to Records and reopen the editor before saving."

  defp matching_records(%{zone: nil}), do: []
  defp matching_records(%{live_action: action}) when action != :index, do: []

  defp matching_records(assigns) do
    owner_filter = String.downcase(assigns.filter)

    rows =
      assigns.zone["records"]
      |> Enum.with_index()
      |> Enum.filter(fn {record, _ordinal} ->
        String.contains?(String.downcase(record["name"]), owner_filter) and
          (assigns.type_filter == "all" or record["type"] == assigns.type_filter)
      end)

    if assigns.sort_field,
      do:
        Enum.sort_by(rows, fn {record, _} -> record[assigns.sort_field] end, assigns.sort_order),
      else: rows
  end

  defp worker_scope(nil), do: :ok

  defp worker_scope(server_id) do
    case Domain.get_worker(server_id) do
      {:ok, _worker} ->
        :ok

      {:error, _error} ->
        {:error,
         "Selected Worker does not exist. Open Records from a registered Worker or Management."}
    end
  end

  defp action_allowed(socket, actions) do
    if socket.assigns.live_action in actions,
      do: :ok,
      else: {:error, "Record action does not match this route."}
  end

  defp route_index(:edit, params, zone), do: ordinal(params["rr_index"], length(zone["records"]))
  defp route_index(action, _params, _zone) when action in [:index, :new, :bulk], do: {:ok, nil}
  defp route_index(_action, _params, _zone), do: {:error, "Unknown Records route."}

  defp ordinal(value, count) when is_binary(value) and byte_size(value) <= 10 do
    if Regex.match?(~r/\A(?:0|[1-9][0-9]*)\z/, value) do
      index = String.to_integer(value)

      if index < count,
        do: {:ok, index},
        else: {:error, "Invalid record ordinal: record is out of range."}
    else
      {:error, "Invalid record ordinal: use a nonnegative decimal index."}
    end
  end

  defp ordinal(_value, _count),
    do: {:error, "Invalid record ordinal: use a nonnegative decimal index."}

  defp single_record(%{"type" => type, "data" => data} = params, apex)
       when type in @record_types and is_map(data) do
    data = data |> Map.take(DnsRecordFields.keys(type)) |> DnsRecordFields.normalize()

    {:ok,
     %{
       "name" => owner(params["name"], apex),
       "type" => type,
       "ttl" => integer(params["ttl"]),
       "data" => data
     }}
  end

  defp single_record(_params, _apex),
    do: {:error, "A supported record type with structured data is required."}

  defp owner(value, apex) when value in ["", "@"], do: apex

  defp owner(value, apex) when is_binary(value) do
    if String.ends_with?(value, "."), do: value, else: value <> "." <> apex
  end

  defp owner(value, _apex), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> value
    end
  end

  defp integer(value), do: value

  defp bulk_records(input) when is_binary(input) and byte_size(input) <= @max_bulk_bytes do
    case Jason.decode(input) do
      {:ok, records} when is_list(records) and records != [] ->
        if Enum.all?(records, &is_map/1),
          do: {:ok, records},
          else: {:error, "Bulk JSON must be a nonempty array of canonical record objects."}

      _ ->
        {:error, "Bulk JSON must be a valid nonempty array of canonical record objects."}
    end
  end

  defp bulk_records(_input), do: {:error, "Bulk JSON must not exceed 1 MiB (1048576 bytes)."}

  defp candidate_records(%{live_action: :new, zone: zone}, record),
    do: zone["records"] ++ [record]

  defp candidate_records(%{live_action: :edit, zone: zone, rr_index: index}, record),
    do: List.replace_at(zone["records"], index, record)

  defp validate_record(assigns, params) do
    {:ok, record} = single_record(params, assigns.zone["name"])

    case normalize_records(assigns.zone, candidate_records(assigns, record)) do
      {:ok, _} -> []
      {:error, errors} -> errors
    end
  end

  defp normalize_records(zone, records) do
    ConfigSpec.normalize_resource(%{
      "id" => zone["id"],
      "type" => "dns_zone",
      "schema_version" => 1,
      "version" => 1,
      "content" => %{"name" => zone["name"], "records" => records}
    })
  end

  defp bulk_preview(zone, input, default_ttl) do
    with {:ok, records} <- bulk_records(input),
         records = Enum.map(records, &Map.put_new(&1, "ttl", default_ttl)),
         {:ok, resource} <- normalize_records(zone, zone["records"] ++ records) do
      existing = MapSet.new(zone["records"])
      appended = Enum.reject(resource["content"]["records"], &MapSet.member?(existing, &1))

      {:ok,
       %{
         source: input,
         revision: zone["revision"],
         content: resource["content"],
         records: appended,
         existing_count: length(zone["records"]),
         total_count: length(resource["content"]["records"]),
         counts: appended |> Enum.frequencies_by(& &1["type"]) |> Enum.sort()
       }}
    else
      {:error, errors} when is_list(errors) ->
        {:error,
         "Invalid bulk candidate: " <>
           Enum.map_join(errors, "; ", fn error ->
             Enum.map_join(error.path, ".", &to_string/1) <> ": " <> error.message
           end)}

      {:error, message} ->
        {:error, message}
    end
  end

  defp new_record(type, ttl \\ 300) do
    %{"name" => "@", "type" => type, "ttl" => ttl, "data" => DnsRecordFields.defaults(type)}
  end

  defp record_form(params) do
    data = if is_map(params["data"]), do: params["data"], else: %{}

    fields =
      Map.new(Map.take(params, ~w(name type ttl)), fn {field, value} ->
        {field, input_value(value)}
      end)

    data =
      Map.new(data, fn {field, value} -> {field, DnsRecordFields.input_value(field, value)} end)

    to_form(Map.put(fields, "data", data), as: "record")
  end

  defp input_value(value) when is_binary(value) or is_integer(value), do: value
  defp input_value(_value), do: nil
  defp segment(value) when is_binary(value), do: URI.encode(value, &URI.char_unreserved?/1)
  defp segment(_value), do: ""

  @impl true
  def render(assigns) do
    matching = matching_records(assigns)
    count = length(matching)
    pages = max(1, div(count + @page_size - 1, @page_size))
    page = min(assigns.record_page, pages)
    offset = (page - 1) * @page_size

    assigns =
      assign(assigns,
        page: page,
        pages: pages,
        offset: offset,
        match_count: count,
        visible_records: Enum.slice(matching, offset, @page_size)
      )

    ~H"""
    <Layouts.app
      flash={@flash}
      current_path={@current_path}
      servers={Enum.map(@workers, &%{id: &1["id"], name: &1["name"]})}
    >
      <div id="dns-records-workflow" phx-hook="EditorGuard">
        <input id="submission-intent" type="hidden" value={@submission_id} />
        <h1>DNS Records</h1>
        <p class="management-help">
          Changes update the Management draft. Actual Worker runtime state is unknown.
        </p>
        <p :if={@scope_error} id="record-scope-error" role="alert">{@scope_error}</p>
        <p :if={@error} id="record-error" role="alert">{@error}</p>
        <div :if={@zone}>
          <h2>{@zone["name"]}</h2>
          <p>
            Draft revision {@zone["revision"]}. Confirmed immutable versions are unchanged by record edits.
          </p>
          <div class="management-actions">
            <.link navigate={Path.dirname(@zone_path)} class="btn btn-ghost">Zones</.link>
            <.link patch={@records_path} class="btn btn-ghost">Records</.link>
            <.link patch={@records_path <> "/new"} class="btn btn-primary">New Record</.link>
            <.link patch={@records_path <> "/bulk"} class="btn btn-ghost">Bulk Add</.link>
            <.link navigate={@zone_path <> "/edit"} class="btn btn-ghost">Zone settings</.link>
            <.link navigate={@zone_path <> "/versions"} class="btn btn-ghost">Versions</.link>
            <button
              :if={@live_action != :index}
              id="record-refresh"
              type="button"
              class="btn btn-ghost"
              phx-click="refresh"
            >Refresh</button>
          </div>
          <.data_grid
            :if={@live_action == :index}
            id="dns-records"
            label="DNS records"
            table_id="records-table"
            table_class="table-hover"
            wide
            pin_actions
          >
            <:toolbar>
              <.form
                for={to_form(%{"filter" => @filter, "type" => @type_filter})}
                id="record-filter-form"
                class="data-grid-toolbar-query"
                role="search"
                phx-change="filter"
                phx-submit="filter"
              >
                <.data_grid_search_input
                  id="record-owner-filter"
                  name="filter"
                  value={@filter}
                  label="Owner"
                  maxlength={512}
                />
                <div class="data-grid-toolbar-settings">
                  <select
                    id="record-type-filter"
                    name="type"
                    class="select select-sm"
                    aria-label="Record type"
                  >
                    <option
                      :for={type <- ["all" | ConfigSpec.record_types()]}
                      value={type}
                      selected={type == @type_filter}
                    >
                      {if type == "all", do: "All types", else: type}
                    </option>
                  </select>
                </div>
                <button type="submit" class="btn btn-sm btn-ghost">Filter</button>
              </.form>
              <div class="data-grid-toolbar-extra">
                <button
                  id="record-export-csv"
                  type="button"
                  class="btn btn-sm btn-ghost"
                  phx-hook="CsvDownload"
                  phx-click="export_csv"
                >Export Filtered CSV</button>
                <button
                  id="record-export-bind"
                  type="button"
                  class="btn btn-sm btn-ghost"
                  phx-hook="TextDownload"
                  phx-click="export_bind"
                >Export Full Zone BIND</button>
              </div>
            </:toolbar>
            <thead>
              <tr>
                <th
                  :for={{field, label} <- [{"name", "Name"}, {"type", "Type"}, {"ttl", "TTL"}]}
                  scope="col"
                  class={field == "ttl" && "table-numeric"}
                  aria-sort={
                    if @sort_field == field,
                      do: if(@sort_order == :asc, do: "ascending", else: "descending")
                  }
                >
                  <button
                    type="button"
                    class="table-sort"
                    phx-click="sort_records"
                    phx-value-field={field}
                  >
                    {label}
                    <.dm_icon
                      class="table-sort-icon"
                      name={
                        cond do
                          @sort_field != field -> "ui:sort"
                          @sort_order == :asc -> "ui:sort-ascending"
                          true -> "ui:sort-descending"
                        end
                      }
                    />
                  </button>
                </th>
                <th scope="col">RDATA</th>
                <th scope="col" class="data-grid-actions-cell table-pin-right" data-pin-edge>
                  Actions
                </th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{record, index} <- @visible_records}
                id={"record-#{index}"}
                data-row-id={index}
                data-rr-index={index}
              >
                <td>{record["name"]}</td>
                <td>{record["type"]}</td>
                <td class="table-numeric">{record["ttl"]}</td>
                <td>
                  <code>{DnsRecordText.format(record)}</code>
                </td>
                <td class="data-grid-actions-cell table-pin-right" data-pin-edge>
                  <div class="data-grid-row-actions">
                    <.link
                      patch={"#{@records_path}/#{index}/edit"}
                      class="btn btn-sm btn-ghost btn-square"
                      title="Edit record"
                      aria-label="Edit record"
                    >
                      <.dm_icon name="ui:edit" />
                    </.link>
                    <button
                      type="button"
                      class="btn btn-sm btn-ghost btn-error btn-square"
                      title="Delete record"
                      aria-label="Delete record"
                      phx-click="delete_record"
                      phx-value-_submission={@submission_id}
                      phx-value-rr_index={index}
                      data-confirm="Delete this record from the draft? The Zone must remain valid."
                    >
                      <.dm_icon name="ui:trash" />
                    </button>
                  </div>
                </td>
              </tr>
            </tbody>
            <:empty :if={@visible_records == []}>
              <p id="record-empty">No records match these filters.</p>
            </:empty>
            <:summary>
              <p id="record-count" class="data-grid-pagination-summary" role="status">
                <span :if={@pages == 1}>Showing {@match_count} of {length(@zone["records"])} records.</span>
                <span :if={@pages > 1} data-grid-page-range>
                  {@offset + 1}–{@offset + length(@visible_records)} of {@match_count}
                  <span :if={@match_count < length(@zone["records"])}> · {length(@zone["records"])} total</span>
                </span>
              </p>
              <nav class="pagination pagination-outlined" aria-label="DNS record pages">
                <button
                  :if={@page > 1}
                  type="button"
                  id="record-prev"
                  class="pagination-prev"
                  aria-label="Previous page"
                  phx-click="page_records"
                  phx-value-page={@page - 1}
                ><.dm_icon name="ui:chevron-left" /></button>
                <span :if={@pages > 1} class="pagination-item" aria-current="page">{@page}</span>
                <button
                  :if={@page < @pages}
                  type="button"
                  id="record-next"
                  class="pagination-next"
                  aria-label="Next page"
                  phx-click="page_records"
                  phx-value-page={@page + 1}
                ><.dm_icon name="ui:chevron-right" /></button>
                <.data_grid_refresh id="record-refresh" />
              </nav>
            </:summary>
          </.data_grid>
          <p :if={@live_action == :index} class="management-help">
            CSV includes all matching records across pages. BIND includes the full Zone draft.
          </p>
          <.card
            :if={@live_action in [:new, :edit]}
            title={if @live_action == :new, do: "New Record", else: "Edit Record"}
          >
            <.form
              for={@form}
              id="record-form"
              phx-change="validate"
              phx-submit="save"
              data-editor="true"
              data-editor-dirty={to_string(@dirty)}
              data-editor-reset={@editor_reset}
            >
              <input type="hidden" name="_submission" value={@submission_id} />
              <label class="management-field"><span>Owner name</span><input
                class="input"
                name="record[name]"
                value={@form[:name].value}
              /></label>
              <p class="management-help">
                Use @ or an empty name for the apex, a relative owner such as www, or a fully qualified owner ending with a dot.
              </p>
              <label class="management-field"><span>Type</span><select
                class="select"
                name="record[type]"
              ><option
                :for={type <- ConfigSpec.record_types()}
                value={type}
                selected={type == @form[:type].value}
              >
                {type}
              </option></select></label>
              <label class="management-field"><span>TTL (seconds)</span><input
                class="input"
                type="number"
                min="0"
                name="record[ttl]"
                value={@form[:ttl].value}
                required
              /></label>
              <label :for={field <- DnsRecordFields.keys(@form[:type].value)} class="management-field">
                <span>{if field == "strings", do: "TXT strings (JSON array)", else: field}</span><input
                  class="input"
                  type={if DnsRecordFields.integer_field?(field), do: "number", else: "text"}
                  min={if DnsRecordFields.integer_field?(field), do: "0"}
                  name={"record[data][#{field}]"}
                  value={(@form[:data].value || %{})[field]}
                  required
                />
              </label>
              <ul
                :if={@validation_errors != []}
                id="record-validation-errors"
                role="alert"
                class="alert alert-error"
              >
                <li :for={error <- @validation_errors}>
                  {Enum.map_join(error.path, ".", &to_string/1)}: {error.message}
                </li>
              </ul>
              <div class="management-actions">
                <button
                  id="record-save"
                  class="btn btn-primary"
                  type="submit"
                  disabled={@stale_editor or @validation_errors != []}
                  phx-disable-with="Saving…"
                >Save Record</button><.link
                  patch={@records_path}
                  class="btn btn-ghost"
                >Cancel</.link>
              </div>
            </.form>
          </.card>
          <.card :if={@live_action == :bulk} title="Bulk Add Records">
            <p class="management-help">
              Preview and append a nonempty JSON array of canonical record objects, at most 1 MiB. Use fully qualified names and numeric TTL/SOA values. Omitted TTLs default to {@default_ttl} seconds. The complete candidate Zone is validated without writes; confirm only the reviewed input. BIND bulk import remains unavailable.
            </p>
            <pre id="bulk-record-example"><code>{Jason.encode!([%{"name" => "www." <> @zone["name"], "type" => "A", "ttl" => @default_ttl, "data" => %{"address" => "192.0.2.20"}}], pretty: true)}</code></pre>
            <.form
              for={@bulk_form}
              id="bulk-record-form"
              phx-change="preview_bulk"
              phx-submit="save_bulk"
              data-editor="true"
              data-editor-dirty={to_string(@dirty)}
              data-editor-reset={@editor_reset}
            >
              <input type="hidden" name="_submission" value={@submission_id} />
              <label class="management-field"><span>Records JSON</span><textarea
                class="textarea"
                name="bulk[records]"
                rows="12"
                maxlength="1048576"
                phx-debounce="500"
                required
              >{@bulk_form[:records].value}</textarea></label>
              <section :if={@bulk_preview} id="bulk-record-preview">
                <h2>Bulk Preview</h2>
                <p id="bulk-record-count">
                  Append {length(@bulk_preview.records)} records to {@bulk_preview.existing_count} existing records; total {@bulk_preview.total_count}. Draft revision {@bulk_preview.revision}
                </p>
                <ul id="bulk-record-types">
                  <li :for={{type, count} <- @bulk_preview.counts}>{type}: {count}</li>
                </ul>
                <.data_grid
                  id="bulk-record-preview-table"
                  label="Bulk record preview"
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
                    <tr :for={record <- @bulk_preview.records}>
                      <td>{record["name"]}</td><td>{record["type"]}</td><td>{record["ttl"]}</td><td>
                        <code>{DnsRecordText.format(record)}</code>
                      </td>
                    </tr>
                  </tbody>
                </.data_grid>
                <p class="management-help">
                  Preview is draft content only. Appending does not publish an immutable version or apply Worker configuration.
                </p>
              </section>
              <div class="management-actions">
                <button
                  id="bulk-record-save"
                  class="btn btn-primary"
                  type="submit"
                  disabled={@stale_editor or is_nil(@bulk_preview)}
                  phx-disable-with="Appending…"
                >Append Records</button><.link
                  patch={@records_path}
                  class="btn btn-ghost"
                >Cancel</.link>
              </div>
            </.form>
          </.card>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
