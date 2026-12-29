defmodule YellowDog.ManagementUI.ZoneSyncDialog do
  @moduledoc false
  use YellowDog.ManagementUI, :live_component
  alias YellowDog.Management.CloudDns

  @impl true
  def update(assigns, socket) do
    if Map.has_key?(socket.assigns, :stage) do
      {:ok, socket}
    else
      choices =
        Map.new(assigns.zones, fn zone ->
          {zone["id"], Enum.filter(zone["sources"], & &1.remote_id)}
        end)

      selected = for {id, [source]} <- choices, into: %{}, do: {id, source.id}

      {:ok, socket |> assign(assigns) |> assign(choices: choices) |> preview(selected)}
    end
  end

  @impl true
  def handle_event("select_source", %{"bindings" => bindings}, socket)
      when is_map(bindings) and socket.assigns.stage != :saving do
    selected =
      for {id, sources} <- socket.assigns.choices,
          binding = if(length(sources) == 1, do: hd(sources).id, else: bindings[id]),
          Enum.any?(sources, &(&1.id == binding)),
          into: %{},
          do: {id, binding}

    {:noreply, preview(socket, selected)}
  end

  def handle_event(
        "confirm_overwrite",
        %{"confirmation" => token},
        %{assigns: %{stage: :ready, confirmation: token} = assigns} = socket
      ) do
    %{caller: caller, reviews: reviews} = assigns

    {:noreply,
     socket
     |> assign(stage: :saving, confirmation: nil)
     |> start_async(:overwrite, fn ->
       Enum.map(reviews, fn {binding_id, {:ok, review}} ->
         result =
           case CloudDns.confirm(caller, binding_id, :overwrite, review.stamp) do
             {:ok, _} -> :ok
             {:error, reason} -> {:error, message(reason)}
           end

         {review.name, result}
       end)
     end)}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp preview(socket, selected) do
    %{zones: zones, caller: caller} = socket.assigns

    socket =
      socket
      |> cancel_async(:preview)
      |> assign(selected: selected, reviews: [], confirmation: nil)

    if map_size(selected) == length(zones) do
      socket
      |> assign(stage: :loading)
      |> start_async(:preview, fn ->
        for zone <- zones do
          id = Map.fetch!(selected, zone["id"])
          {id, review(caller, id, zone)}
        end
      end)
    else
      assign(socket, stage: :choose)
    end
  end

  defp review(caller, binding_id, zone) do
    %{"id" => id, "view_id" => view_id, "revision" => revision} = zone

    case CloudDns.preview(caller, binding_id, :overwrite) do
      {:ok, %{zone_id: ^id, view_id: ^view_id, revision: ^revision}} = result -> result
      {:ok, _} -> {:error, zone["name"], message(:stale_preview)}
      {:error, reason} -> {:error, zone["name"], message(reason)}
    end
  end

  @impl true
  def handle_async(:preview, {:ok, reviews}, socket) do
    ready = Enum.all?(reviews, &match?({_, {:ok, _}}, &1))

    {:noreply,
     assign(socket,
       reviews: reviews,
       stage: if(ready, do: :ready, else: :failed),
       confirmation: if(ready, do: Ecto.UUID.generate())
     )}
  end

  def handle_async(:overwrite, {:ok, results}, socket) do
    send(self(), {:zone_sync_finished, results})
    {:noreply, socket}
  end

  def handle_async(_task, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, stage: :interrupted)}

  defp message(:stale_preview), do: "Local or cloud data changed. Refresh and preview again."
  defp message(:sync_paused), do: "Cloud sync is paused."
  defp message(:invalid_cloud_zone), do: "The cloud data cannot form a valid DNS zone."
  defp message(:zone_name_mismatch), do: "The cloud zone name does not match."
  defp message(:missing_authority_records), do: "Missing cloud authority records."
  defp message({:invalid_cloud_record, name, type}), do: "Invalid #{type} record for #{name}."
  defp message(_), do: "Could not synchronize this zone. Check provider access and retry."

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.dm_modal id="zone-sync-dialog" size="lg" hide_close phx-hook="ZoneDialog">
        <:title>Sync from cloud</:title>
        <:body>
          <p class="alert alert-warning">
            This replaces all local draft records, including SOA and NS. Local-only records will be deleted.
          </p>
          <p class="management-help">
            Each zone is verified and saved separately. Cloud data, confirmed versions and Worker assignments stay unchanged.
          </p>
          <p :if={@skipped != []} id="zone-sync-skipped">
            Skipped (local, paused or pending): {Enum.map_join(@skipped, ", ", & &1["name"])}
          </p>
          <form id="zone-sync-sources" phx-change="select_source" phx-target={@myself}>
            <div :for={zone <- @zones}>
              <strong>{zone["name"]}</strong>
              <span :if={length(@choices[zone["id"]]) == 1}> · {hd(@choices[zone["id"]]).name}</span>
              <label :if={length(@choices[zone["id"]]) > 1} class="management-field">
                <span>Cloud source</span>
                <select
                  name={"bindings[#{zone["id"]}]"}
                  class="select"
                  disabled={@stage == :saving}
                  required
                >
                  <option value="">Choose a provider</option>
                  <option
                    :for={source <- @choices[zone["id"]]}
                    value={source.id}
                    selected={source.id == @selected[zone["id"]]}
                  >
                    {source.name} · {source.remote_id}
                  </option>
                </select>
              </label>
            </div>
          </form>
          <p :if={@stage == :loading} role="status">Reading cloud records…</p>
          <p :if={@stage == :saving} role="status">Verifying and replacing local records…</p>
          <p :if={@stage == :interrupted} role="alert">
            Operation interrupted. Refresh the list and check each draft before retrying.
          </p>
          <div id="zone-sync-preview">
            <div :for={{_, {:ok, review}} <- @reviews}>
              <p>
                {review.name} · {review.local_count} → {review.cloud_count} records · {review.removed} removed, {review.added} added
              </p>
              <details :if={review.omitted != []}>
                <summary>
                  {length(review.omitted)} protected or unsupported cloud record {if length(
                                                                                       review.omitted
                                                                                     ) == 1,
                                                                                     do: "set",
                                                                                     else: "sets"} will be omitted.
                </summary>
                <ul>
                  <li :for={{owner, type} <- review.omitted}>{owner} · {type}</li>
                </ul>
              </details>
            </div>
            <p :for={{_, {:error, name, reason}} <- @reviews} role="alert">{name} · {reason}</p>
          </div>
        </:body>
        <:footer>
          <button
            type="button"
            class="btn btn-ghost"
            phx-click="cancel_bulk"
            data-zone-cancel
            disabled={@stage == :saving}
          >Cancel</button>
          <button
            id="zone-sync-confirm"
            type="button"
            class="btn btn-error"
            disabled={@stage != :ready}
            phx-click="confirm_overwrite"
            phx-target={@myself}
            phx-value-confirmation={@confirmation}
            phx-disable-with="Replacing…"
          >Replace local records</button>
        </:footer>
      </.dm_modal>
    </div>
    """
  end
end
