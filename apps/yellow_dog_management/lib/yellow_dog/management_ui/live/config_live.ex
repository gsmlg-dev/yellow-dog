defmodule YellowDog.ManagementUI.ConfigLive do
  use YellowDog.ManagementUI, :live_view

  alias YellowDog.Management.Domain

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Management Config",
       versions: Domain.list_target_history()
     )}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply,
     assign(socket,
       versions: Domain.list_target_history()
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app caller={@caller} flash={@flash} current_path={@current_path}>
      <div class="management-actions">
        <h1 class="text-3xl font-bold">Management Config</h1>
        <button id="management-config-refresh" class="btn btn-ghost" phx-click="refresh">
          Refresh
        </button>
      </div>
      <.card title="Published Config Versions">
        <p class="management-help">
          These are immutable prepared configurations in PostgreSQL, not delivered or applied
          configurations. Actual Worker state, state-change time, failure phase and rollback are
          unknown.
        </p>
        <p :if={@versions == []} id="management-config-empty">
          No configuration versions published yet.
        </p>
        <.data_grid
          id="management-config-versions"
          label="Configuration versions"
          table_class="table-hover"
        >
          <thead>
            <tr>
              <th scope="col">Target</th><th scope="col">Version</th><th scope="col">Operation</th><th scope="col">
                State
              </th><th scope="col">Digest</th>
              <th scope="col">Prepared</th><th scope="col">State Changed</th><th scope="col">
                Failure Phase
              </th><th scope="col">Rollback</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={version <- @versions}
              id={"config-version-#{version["id"]}"}
              data-worker-id={version["worker_id"]}
              data-revision={version["revision"]}
              data-actual-state={version["actual_state"]}
            >
              <td>
                <.link navigate={ServicePaths.server_path(version["worker_id"], :dashboard)}>
                  {version["worker_name"]} ({version["worker_id"]})
                </.link>
              </td>
              <td>{version["revision"]}</td><td>confirm_target</td>
              <td><span class="badge badge-info">{version["status"]}</span></td>
              <td><code>{version["digest"]}</code></td>
              <td><time datetime={version["prepared_at"]}>{version["prepared_at"]}</time></td>
              <td>unknown</td><td>unknown</td><td>unknown</td>
            </tr>
          </tbody>
        </.data_grid>
      </.card>
    </Layouts.app>
    """
  end
end
