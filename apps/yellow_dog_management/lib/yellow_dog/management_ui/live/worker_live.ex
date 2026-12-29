defmodule YellowDog.ManagementUI.WorkerLive do
  use YellowDog.ManagementUI, {:live_view, log: false}

  alias YellowDog.Management.{
    Access,
    Database,
    DnsCertificates,
    Domain,
    ExportScope,
    FlowAlerts,
    FlowAudit,
    ProfileCatalog,
    WorkerConnections
  }

  alias YellowDog.ManagementUI.Hooks.CurrentPath

  alias YellowDog.ManagementUI.{
    DhcpLeasePanel,
    DhcpSettings,
    DnsSettings,
    FlowAuditSettings,
    FlowDefense,
    PubSub,
    ServicePaths,
    Submission,
    WorkerConnection
  }

  @observation_fields ~w(connection_status last_seen_at reported_capabilities reported_services applied_revision applied_digest apply_error actual_state)
  @dhcp_actions [:dhcpv4, :dhcpv6]
  @flow_history_refresh_ms 30_000

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(Submission.new(socket),
       refresh_timer:
         if(connected?(socket), do: Process.send_after(self(), :refresh_connection, 5000)),
       page_title: "Worker",
       worker: nil,
       service: nil,
       flow_snapshot: nil,
       flow_defense: nil,
       flow_history: [],
       flow_history_due: nil,
       flow_subscription: nil,
       flow_notice: 0,
       references: nil,
       certificates: [],
       preview: nil,
       target: nil,
       history: [],
       dirty: false,
       observation_error: nil,
       error: nil,
       field_errors: [],
       scope: %{},
       loaded_scope: nil,
       profiles: ProfileCatalog.list_server_profiles(),
       bootstrap: nil,
       management_url: nil,
       navigation_servers: []
     )}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    scope = CurrentPath.route_path_params(socket, uri)

    if socket.assigns.live_action in [:new_service, :edit_service] and
         ServicePaths.valid_server_id?(scope["server_id"]) do
      {:noreply,
       push_patch(socket, to: ServicePaths.server_path(scope["server_id"], :dns), replace: true)}
    else
      {:noreply,
       socket
       |> assign(scope: scope, management_url: WorkerConnection.origin(uri), bootstrap: nil)
       |> load()}
    end
  end

  @impl true
  def handle_info(:refresh_connection, socket) do
    if socket.assigns.refresh_timer, do: Process.cancel_timer(socket.assigns.refresh_timer)

    socket =
      socket
      |> assign(:refresh_timer, Process.send_after(self(), :refresh_connection, 5000))
      |> watch_flow_alerts()

    case Database.read(fn ->
           with %{"id" => id} <- socket.assigns.worker,
                {:ok, worker} <- Domain.get_worker(id),
                do: {:ok, worker, flow_snapshot(socket, worker), observed_target(socket, worker)}
         end) do
      {:ok, {:ok, worker, snapshot, target}} ->
        # Polling changes observations only; editor revisions, input and preview stay fixed.
        {:noreply,
         socket
         |> assign(
           worker: Map.merge(socket.assigns.worker, Map.take(worker, @observation_fields)),
           target: target,
           flow_snapshot: snapshot,
           observation_error: nil
         )
         |> refresh_flow_history()
         |> FlowDefense.refresh()}

      {:error, error} ->
        {:noreply,
         assign(socket, flow_snapshot: nil, flow_defense: nil, observation_error: message(error))}

      {:ok, _} ->
        {:noreply,
         assign(socket,
           flow_snapshot: nil,
           flow_defense: nil,
           observation_error:
             "Worker observations could not be refreshed. Showing last known state."
         )}
    end
  end

  # Counts are scoped to the currently open Worker. Never carry queued messages
  # across a live patch to another Worker or send evidence to an unrelated tab.
  def handle_info({:flow_alerts, id, count}, socket) do
    socket = watch_flow_alerts(socket)

    if is_binary(id) and id == socket.assigns.flow_subscription and is_integer(count) and
         count > 0 do
      {:noreply,
       socket
       |> assign(flow_notice: socket.assigns.flow_notice + count, flow_history_due: nil)
       |> refresh_flow_history()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("dismiss_flow_notice", _params, socket),
    do: {:noreply, assign(socket, :flow_notice, 0)}

  def handle_event("flow_defense:" <> action, params, socket),
    do: {:noreply, FlowDefense.respond(socket, action, params)}

  def handle_event("rotate_token", %{"_submission" => intent}, socket) do
    if socket.assigns.worker != nil and socket.assigns.live_action == :connection and
         Submission.current?(socket, intent) do
      # Retire this interaction even on an ambiguous failure; recovery requires an explicit reset.
      socket = socket |> Submission.new() |> assign(:bootstrap, nil)

      case YellowDog.ManagementUI.Commands.rotate_worker(socket, socket.assigns.worker["id"]) do
        {:ok, %{"worker" => worker, "token" => token}} ->
          {:noreply,
           assign(socket,
             bootstrap:
               WorkerConnections.bootstrap(worker, token, socket.assigns.management_url)
               |> WorkerConnection.protect()
           )
           |> put_flash(:info, "Token reset. Update this Worker's connection configuration.")}

        {:error, error} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             message(error) <>
               ". If the outcome is uncertain, reload connection observations and explicitly reset again; issued tokens cannot be recovered."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("rotate_token", _params, socket), do: {:noreply, socket}

  def handle_event("retire_connection", %{"id" => id}, socket) do
    if socket.assigns.bootstrap && socket.assigns.bootstrap.id == id,
      do: {:noreply, assign(socket, :bootstrap, nil)},
      else: {:noreply, socket}
  end

  def handle_event("dismiss_connection", _params, socket),
    do: {:noreply, assign(socket, :bootstrap, nil)}

  def handle_event("copied", _params, socket),
    do: {:noreply, put_flash(socket, :info, "Connection configuration copied.")}

  def handle_event("copy_failed", _params, socket),
    do: {:noreply, put_flash(socket, :error, "Select and copy the configuration text manually.")}

  def handle_event("reload", _params, socket), do: {:noreply, load(socket)}

  def handle_event(event, params, socket)
      when event in ~w(save_worker save_service confirm_target set_service_run_state) do
    if allowed_event?(socket, event) and
         Submission.current?(
           socket,
           params["_submission"],
           submitted_editor(socket, event, params)
         ),
       do: handle_submission(event, params, socket),
       else: {:noreply, socket}
  end

  def handle_event(event, params, socket) when event in ~w(validate_worker validate_service) do
    {field, operations, form} =
      case event do
        "validate_worker" -> {"worker", ["update_worker"], :worker_form}
        "validate_service" -> {"service", ["create_service", "update_service"], :service_form}
      end

    values = params[field]

    if is_map(values) and allowed_event?(socket, String.replace(event, "validate", "save")) do
      socket =
        if values != socket.assigns[form].params,
          do: Submission.edit(socket, operations),
          else: socket

      {:noreply, assign(socket, [{form, to_form(values, as: field)}, {:dirty, true}])}
    else
      {:noreply, socket}
    end
  end

  def handle_event("preview", _params, socket) do
    if socket.assigns.worker != nil and socket.assigns.live_action in [:targets, :target] do
      case Database.read(fn -> Domain.preview_target(socket.assigns.worker["id"]) end) do
        {:ok, {:ok, preview}} ->
          {:noreply,
           socket
           |> Submission.new()
           |> assign(preview: preview, observation_error: nil, error: nil, field_errors: [])}

        {:ok, {:error, error}} ->
          failure(socket, error)

        {:error, error} ->
          {:noreply, assign(socket, :observation_error, message(error))}
      end
    else
      {:noreply, socket}
    end
  end

  defp allowed_event?(socket, "save_worker"),
    do: socket.assigns.worker != nil and socket.assigns.live_action == :show

  defp allowed_event?(socket, "save_service"),
    do:
      socket.assigns.worker != nil and
        (socket.assigns.live_action in [:dns, :flow_audit, :dhcpv4, :dhcpv6] or
           (socket.assigns.live_action == :dns_policy and socket.assigns.service != nil))

  defp allowed_event?(socket, "confirm_target"),
    do:
      socket.assigns.worker != nil and socket.assigns.live_action in [:targets, :target] and
        socket.assigns.preview != nil

  defp allowed_event?(%{assigns: %{live_action: action} = assigns}, "set_service_run_state")
       when action in [:flow_audit, :dhcpv4, :dhcpv6],
       do: not assigns.dirty and not is_nil(published_state(assigns.target, assigns.service))

  defp allowed_event?(socket, "set_service_run_state"),
    do: socket.assigns.live_action == :services and socket.assigns.service != nil

  defp submitted_editor(socket, "save_worker", params) do
    if params["worker"] == socket.assigns.worker_form.params, do: "update_worker"
  end

  defp submitted_editor(socket, "save_service", params) do
    if params["service"] == socket.assigns.service_form.params, do: service_operation(socket)
  end

  defp submitted_editor(_socket, _event, _params), do: nil

  defp handle_submission("save_worker", %{"worker" => params} = payload, socket)
       when is_map(params) do
    socket = assign(socket, worker_form: to_form(params, as: "worker"), dirty: true)

    command(
      socket,
      "update_worker",
      Map.merge(Map.take(params, ~w(name profile_name)), %{"id" => socket.assigns.worker["id"]}),
      payload["_submission"]
    )
  end

  defp handle_submission("save_service", %{"service" => params} = payload, socket)
       when is_map(params) do
    socket = assign(socket, service_form: to_form(params, as: "service"), dirty: true)
    service = socket.assigns.service
    previous = (service && service["config"]) || %{}
    type = service_type(socket.assigns.live_action)

    with {:ok, config, state} <-
           saved_settings(socket.assigns.live_action, params, previous, service) do
      command_params = %{
        "instance_id" => (service && service["instance_id"]) || type,
        "type" => type,
        "desired_state" => state,
        "config" => config
      }

      command_params =
        if service,
          do: Map.put(command_params, "service_id", service["id"]),
          else: command_params

      command(socket, service_operation(socket), command_params, payload["_submission"])
    else
      {:error, errors} when is_list(errors) ->
        failure(socket, %{
          code: "invalid_config",
          message: "Configuration validation failed",
          details: %{"errors" => errors}
        })

      {:error, message} ->
        failure(socket, %{code: "invalid_config", message: message})
    end
  end

  defp handle_submission("confirm_target", params, socket) do
    command(
      socket,
      "confirm_target",
      %{"expected_revision" => socket.assigns.preview["worker_revision"]},
      params["_submission"]
    )
  end

  defp handle_submission("set_service_run_state", %{"state" => state} = params, socket)
       when state in ["running", "stopped"] do
    command(
      socket,
      "set_service_run_state",
      %{"service_id" => socket.assigns.service["id"], "desired_state" => state},
      params["_submission"]
    )
  end

  defp handle_submission(_event, _params, socket), do: {:noreply, socket}

  defp service_type(action) when action in @dhcp_actions, do: Atom.to_string(action)
  defp service_type(:flow_audit), do: "flow_audit"
  defp service_type(_), do: "dns"

  defp saved_settings(action, params, _, _) when action in @dhcp_actions,
    do: DhcpSettings.settings(service_type(action), params)

  defp saved_settings(:flow_audit, params, _, _), do: FlowAuditSettings.settings(params)

  defp saved_settings(:dns, params, previous, service) do
    with {:ok, config} <- DnsSettings.config(params, previous, service["desired_state"]) do
      {:ok, config, params["desired_state"]}
    end
  end

  defp saved_settings(:dns_policy, params, previous, service) do
    {:ok, Map.put(previous, "allow_query", lines(params["allow_query"])),
     service["desired_state"]}
  end

  defp lines(text),
    do:
      (text || "")
      |> String.split(["\r\n", "\n"])
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

  defp service_operation(socket),
    do: if(socket.assigns.service, do: "update_service", else: "create_service")

  defp command(socket, operation, params, token) do
    params =
      Map.merge(
        %{
          "worker_id" => socket.assigns.worker["id"],
          "expected_revision" => socket.assigns.worker["revision"]
        },
        params
      )

    params = if operation == "update_worker", do: Map.delete(params, "worker_id"), else: params
    {socket, key} = Submission.prepare(socket, operation, params, token)

    case YellowDog.ManagementUI.Commands.command(socket, operation, params, key) do
      {:ok, _result} ->
        text =
          case operation do
            "confirm_target" ->
              "Target prepared and published. Worker application is not yet confirmed."

            "set_service_run_state" ->
              label =
                case socket.assigns.live_action do
                  action when action in @dhcp_actions -> DhcpSettings.label(service_type(action))
                  :flow_audit -> "Flow Audit"
                  _ -> "DNS"
                end

              "#{label} state published. Waiting for the Worker to report its runtime state."

            _ ->
              "Configuration saved. Service changes require preview and explicit publication."
          end

        {:noreply, socket |> load() |> put_flash(:info, text)}

      {:error, error} ->
        failure(socket, error)
    end
  end

  defp failure(socket, error) do
    details = error[:details] || error["details"] || %{}

    {:noreply,
     socket
     |> clear_flash(:info)
     |> assign(error: message(error), field_errors: details["errors"] || [])
     |> put_flash(:error, message(error))}
  end

  defp flow_snapshot(%{assigns: %{live_action: :flow_audit, caller: caller}}, worker),
    do: FlowAudit.snapshot(caller, worker)

  defp flow_snapshot(_, _), do: nil

  defp watch_flow_alerts(socket) do
    previous = socket.assigns.flow_subscription
    caller = socket.assigns.caller

    id =
      if connected?(socket) and socket.assigns.worker != nil and
           "audit:read" in caller.scopes and Access.authorize(caller, "config:read") == :ok and
           Access.authorize(caller, "audit:read") == :ok do
        socket.assigns.worker["id"]
      end

    if previous == id do
      socket
    else
      if previous, do: Phoenix.PubSub.unsubscribe(PubSub, "flow_alerts:" <> previous)
      if id, do: Phoenix.PubSub.subscribe(PubSub, "flow_alerts:" <> id)
      socket = assign(socket, flow_subscription: id, flow_notice: 0)

      if id,
        do: socket,
        else: assign(socket, flow_snapshot: nil, flow_history: [], flow_history_due: nil)
    end
  end

  # Existing incidents can change or expire without generating another notice.
  defp refresh_flow_history(%{assigns: %{live_action: :flow_audit}} = socket) do
    now = System.monotonic_time(:millisecond)

    if is_nil(socket.assigns.flow_history_due) or now >= socket.assigns.flow_history_due do
      assign(socket,
        flow_history: FlowAlerts.recent(socket.assigns.caller, socket.assigns.worker["id"]),
        flow_history_due: now + @flow_history_refresh_ms
      )
    else
      socket
    end
  end

  defp refresh_flow_history(socket), do: socket

  defp load(socket) do
    socket =
      assign(socket,
        flow_snapshot: nil,
        flow_history: [],
        flow_history_due: nil,
        flow_defense: nil
      )

    case Database.read(fn -> load_available(socket) end) do
      {:ok, loaded} ->
        assign(loaded, :loaded_scope, {socket.assigns.live_action, socket.assigns.scope})

      {:error, error} ->
        socket =
          if socket.assigns.loaded_scope == {socket.assigns.live_action, socket.assigns.scope} do
            socket
          else
            # A failed destination load cannot carry another route's editor or intent.
            socket
            |> Submission.new()
            |> assign(
              worker: nil,
              service: nil,
              references: nil,
              preview: nil,
              target: nil,
              history: [],
              worker_form: nil,
              service_form: nil,
              dirty: false,
              bootstrap: nil,
              loaded_scope: nil,
              error: nil,
              field_errors: []
            )
          end

        socket |> assign(:observation_error, message(error)) |> watch_flow_alerts()
    end
  end

  defp load_available(socket) do
    case Domain.get_worker(socket.assigns.scope["server_id"]) do
      {:ok, worker} ->
        action = socket.assigns.live_action
        service = Enum.find(worker["services"], &(&1["type"] == service_type(action)))

        references =
          if action == :dns_policy and service do
            {:ok, references} = Domain.list_service_references(worker["id"], service["id"])
            references
          end

        socket
        |> Submission.new()
        |> assign(
          worker: worker,
          observation_error: nil,
          page_title: worker["name"],
          preview: nil,
          target: target(worker["id"], socket.assigns.scope["revision"]),
          history: Domain.list_worker_target_history(worker["id"], 20),
          service: service,
          references: references,
          certificates: if(action == :dns, do: DnsCertificates.list(), else: []),
          dirty: false,
          error: nil,
          field_errors: [],
          navigation_servers: Enum.map(Domain.list_workers(), &%{id: &1["id"], name: &1["name"]}),
          worker_form: to_form(Map.take(worker, ~w(name profile_name)), as: "worker"),
          flow_snapshot: flow_snapshot(socket, worker),
          service_form: service_form(action, service)
        )
        |> watch_flow_alerts()
        |> refresh_flow_history()
        |> FlowDefense.refresh()

      {:error, error} ->
        socket |> put_flash(:error, message(error)) |> push_navigate(to: "/server")
    end
  end

  defp service_form(action, service) when action in @dhcp_actions,
    do: to_form(DhcpSettings.form_params(service_type(action), service), as: "service")

  defp service_form(:flow_audit, service),
    do: to_form(FlowAuditSettings.form_params(service), as: "service")

  defp service_form(:dns, service), do: to_form(DnsSettings.form_params(service), as: "service")

  defp service_form(:dns_policy, %{"config" => config}) do
    to_form(%{"allow_query" => Enum.join(config["allow_query"] || [], "\n")}, as: "service")
  end

  defp service_form(_action, _service), do: nil

  defp published_state(nil, _service), do: nil
  defp published_state(_target, nil), do: nil

  defp published_state(target, service) do
    Enum.find_value(target["plan"]["services"], fn entry ->
      if entry["id"] == service["instance_id"], do: entry["desired_state"]
    end)
  end

  # Recheck the published plan when another operator changes this Worker.
  # The editor retains its own revision for optimistic concurrency checks.
  defp observed_target(%{assigns: assigns}, worker) do
    if assigns.live_action in @dhcp_actions and worker["revision"] != assigns.worker["revision"],
      do: target(worker["id"], nil),
      else: assigns.target
  end

  defp target(worker_id, nil) do
    case Domain.get_target(worker_id) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp target(worker_id, revision) do
    with {value, ""} <- Integer.parse(revision),
         {:ok, target} <- Domain.get_target(worker_id, value),
         do: target,
         else: (_ -> nil)
  end

  defp message(error),
    do: "#{error[:code] || error["code"]}: #{error[:message] || error["message"]}"

  defp tab(action)
       when action in [
              :services,
              :dns,
              :flow_audit,
              :dhcpv4,
              :dhcpv6,
              :new_service,
              :edit_service
            ],
       do: :services

  defp tab(action) when action in [:targets, :target], do: :targets
  defp tab(action), do: action

  defp protocol_reports(worker, service) do
    get_in(worker, ["reported_services", service["instance_id"], "protocols"]) || %{}
  end

  defp report(worker, service) do
    case get_in(worker, ["reported_services", service["instance_id"], "state"]) do
      nil ->
        "Unknown; no report"

      value ->
        value <>
          if(worker["connection_status"] == "connected",
            do: " (last report)",
            else: " (last known; Worker offline)"
          )
    end
  end

  defp errors_for_field(errors, field) do
    Enum.filter(errors, fn error -> field in (error["path"] || error[:path] || []) end)
  end

  defp error_text(error),
    do: "#{error["code"] || error[:code]}: #{error["message"] || error[:message]}"

  defp service_change(preview, id) do
    previous = get_in(preview, ["previous_plan", "services"]) || []
    current = preview["plan"]["services"]
    before = Enum.find(previous, &(&1["id"] == id))
    after_service = Enum.find(current, &(&1["id"] == id))
    "#{id}: #{service_summary(before)} → #{service_summary(after_service)}"
  end

  defp service_summary(nil), do: "absent"

  defp service_summary(%{"type" => type, "config" => config} = service)
       when type in ["dhcpv4", "dhcpv6"] do
    option =
      if type == "dhcpv4",
        do: "router #{config["router"] || "unset"}",
        else: "preferred lifetime #{config["preferred_lifetime"]}s"

    "#{service["desired_state"]}, #{DhcpSettings.label(type)} on #{config["interface"]}, " <>
      "#{config["server_id"]} UDP #{config["port"]}/#{config["client_port"]}, #{config["subnet"]}, #{option}, " <>
      "pool #{config["range_start"]}–#{config["range_end"]}, #{config["lease_time"]}s, " <>
      "DNS #{Enum.join(config["dns_servers"], ", ")}, " <>
      "#{length(config["excluded"] || [])} excluded, #{length(config["reservations"] || [])} reserved"
  end

  defp service_summary(%{"type" => "flow_audit", "config" => config} = service) do
    days = Map.get(config, "history_days", 0)
    history = if days > 0, do: "#{days}d with notifications", else: "off"

    "#{service["desired_state"]}, NetFlow v9 on #{config["listen_address"]}, UDP #{config["port"]}, " <>
      "exporter #{config["exporter"]}, leases #{config["lease_source"] || "disabled"}, history #{history}, " <>
      "manual response #{config["response_mode"] || "disabled"}"
  end

  defp service_summary(%{"desired_state" => state, "config" => config}) do
    "#{state}, #{DnsSettings.listener_summary(config)} · #{DnsSettings.logging_summary(config["logging"])}"
  end

  @impl true
  def render(assigns) do
    state = published_state(assigns.target, assigns.service)
    assigns = assign(assigns, published_state: state, running?: state == "running")

    ~H"""
    <Layouts.app
      caller={@caller}
      flash={@flash}
      current_path={@current_path}
      servers={@navigation_servers}
    >
      <p :if={@observation_error} id="node-observation-error" role="status">{@observation_error}</p>
      <button
        :if={@observation_error && is_nil(@worker)}
        id="retry-node-load"
        type="button"
        class="btn btn-outline"
        phx-click="reload"
      >Retry loading this page</button>
      <input id="submission-intent" type="hidden" value={@submission_id} />
      <div
        :if={@worker}
        id="node-workflow"
        phx-hook="NodeWorkflow"
        data-dirty={to_string(@dirty)}
        data-reset-key={@submission_id}
        class="max-w-7xl space-y-6"
      >
        <header id="server-dashboard">
          <h1 class="text-3xl font-bold">{@worker["name"]}</h1>
          <p>Worker {@worker["id"]} · Saved configuration revision {@worker["revision"]}</p>
          <p id="worker-connection-status" class="management-help">
            Connection: {WorkerConnection.status(@worker)} · Last contact: {@worker["last_seen_at"] ||
              "Never"}. Actual runtime state is unknown until reported by the Worker.
          </p>
          <p id="worker-applied-revision">
            Last reported applied revision: {@worker["applied_revision"] || "None"}
          </p>
        </header>
        <div :if={@flow_notice > 0} id="flow-alert-notification" class="management-actions">
          <p role="status">
            {@flow_notice} new Flow Audit {if @flow_notice == 1, do: "alert", else: "alerts"} for this Worker.
          </p>
          <.link
            :if={@live_action != :flow_audit}
            patch={ServicePaths.server_path(@worker["id"], :flow_audit)}
            class="link"
          >Review alerts</.link>
          <button class="btn btn-outline" type="button" phx-click="dismiss_flow_notice">
            Dismiss
          </button>
        </div>
        <nav
          :if={@live_action != :dns_policy}
          aria-label="Worker tabs"
          class="flex flex-wrap gap-4"
          id="worker-tabs"
        >
          <.link
            :for={
              {action, destination, label} <- [
                {:show, :dashboard, "Basic information"},
                {:connection, :connection, "Authentication & connection"},
                {:services, :services, "Services"},
                {:targets, :targets, "Configuration target"}
              ]
            }
            patch={ServicePaths.server_path(@worker["id"], destination)}
            aria-current={if tab(@live_action) == action, do: "page"}
            class={if tab(@live_action) == action, do: "btn btn-primary", else: "btn btn-outline"}
          >{label}</.link>
        </nav>
        <div :if={@error} id="node-command-error" role="alert">
          <p class="text-error">{@error}</p>
          <p :for={error <- @field_errors} class="text-error">{Jason.encode!(error)}</p>
          <button
            type="button"
            class="btn btn-outline"
            phx-click="reload"
            data-confirm="Discard unsaved input and reload the current saved configuration?"
          >Discard input and reload</button>
        </div>
        <.card :if={@live_action == :show} title="Basic information">
          <.form
            for={@worker_form}
            id="worker-edit-form"
            phx-submit="save_worker"
            phx-change="validate_worker"
            class="flex flex-wrap gap-4"
          >
            <input type="hidden" name="_submission" value={@submission_id} />
            <label class="form-control"><span class="label">Name</span><input
              class="input input-bordered"
              name="worker[name]"
              value={@worker_form[:name].value}
              required
            /></label>
            <label class="form-control"><span class="label">Profile</span><select
              id="worker-edit-profile"
              class="select select-bordered"
              name="worker[profile_name]"
            >
              <option
                :for={profile <- @profiles}
                value={profile.name}
                selected={to_string(profile.name) == @worker_form[:profile_name].value}
              >
                {profile.name} — {profile.description}
              </option>
            </select></label>
            <button class="btn btn-primary" type="submit" phx-disable-with="Saving…">Save name and profile</button>
          </.form>
          <p class="management-help">
            Profiles are descriptive catalog metadata, not service enablement. Changing a profile does not alter services, data assignments or prepared targets.
          </p>
        </.card>
        <.card :if={@live_action == :connection} title="Authentication & connection">
          <p>Management endpoint: {@management_url}</p>
          <p>Last contact: {@worker["last_seen_at"] || "Never"}</p>
          <p>Reported capabilities: {Enum.join(@worker["reported_capabilities"] || [], ", ")}</p>
          <p>Reported service states: {WorkerConnection.services(@worker)}</p>
          <p>Last reported digest: {@worker["applied_digest"] || "None"}</p>
          <p :if={@worker["apply_error"]} class="text-error">
            Last reported error: {@worker["apply_error"]}
          </p>
          <p class="management-help">
            Use the bootstrap.toml issued at registration. It contains the Management URL, Worker ID, private token. Stored credentials cannot be displayed again. Resetting immediately invalidates the previous credential and requires reconfiguring the Worker.
          </p>
          <button
            class="btn btn-outline"
            type="button"
            phx-click="rotate_token"
            phx-value-_submission={@submission_id}
            phx-disable-with="Resetting…"
            data-confirm="Reset this Worker's token? The previous credential immediately stops working; reconfigure the Worker with the new bootstrap."
          >Reset token</button>
        </.card>
        <WorkerConnection.configuration
          :if={@live_action == :connection and @bootstrap}
          bootstrap={@bootstrap}
        />
        <section
          :if={@live_action == :services}
          id="worker-service-cards"
          aria-label="Worker service types"
          class="grid gap-4 sm:grid-cols-3"
        >
          <.card title="DNS" class="h-full">
            <div class="management-actions">
              <.link patch={ServicePaths.server_path(@worker["id"], :dns)} class="link">
                Configure DNS
              </.link>
              <button
                :if={@service}
                id="dns-run-toggle"
                type="button"
                class={["btn", if(@running?, do: "btn-outline", else: "btn-primary")]}
                phx-click="set_service_run_state"
                phx-value-state={if @running?, do: "stopped", else: "running"}
                phx-value-_submission={@submission_id}
                phx-disable-with={if @running?, do: "Stopping…", else: "Starting…"}
              >
                {if @running?, do: "Stop DNS", else: "Start DNS"}
              </button>
            </div>
          </.card>
          <.card :if={"audit:read" in @caller.scopes} title="Flow Audit">
            <.link patch={ServicePaths.server_path(@worker["id"], :flow_audit)} class="link">
              View traffic and configure Flow Audit
            </.link>
          </.card>
          <.card :for={action <- [:dhcpv4, :dhcpv6]} title={DhcpSettings.label(service_type(action))}>
            <.link patch={ServicePaths.server_path(@worker["id"], action)} class="link">
              Configure {DhcpSettings.label(service_type(action))}
            </.link>
          </.card>
        </section>
        <section :if={@live_action in [:dhcpv4, :dhcpv6]} id="worker-dhcp" class="space-y-6">
          <.card title={DhcpSettings.label(service_type(@live_action)) <> " status"}>
            <p :if={!@service}>No saved settings for this service.</p>
            <div :if={@service} class="space-y-4">
              <p id="dhcp-status">
                Saved state: {@service["desired_state"]} · Published state: {@published_state ||
                  "Not yet published"} · Worker: {report(@worker, @service)}
              </p>
              <p :if={@published_state} class="management-help">
                Start and stop use the published address pool. Review and publish any saved changes separately.
              </p>
              <div class="management-actions">
                <button
                  :if={
                    @published_state && "nodes:write" in @caller.scopes &&
                      "targets:publish" in @caller.scopes && "ui:admin" in @caller.scopes
                  }
                  id="dhcp-run-toggle"
                  type="button"
                  class="btn btn-outline"
                  phx-click="set_service_run_state"
                  phx-value-state={if @running?, do: "stopped", else: "running"}
                  phx-value-_submission={@submission_id}
                  phx-disable-with="Publishing…"
                  disabled={@dirty}
                >
                  {if @running?, do: "Stop", else: "Start"} {DhcpSettings.label(
                    service_type(@live_action)
                  )}
                </button>
                <.link class="link" patch={ServicePaths.server_path(@worker["id"], :targets)}>
                  Review configuration target
                </.link>
              </div>
            </div>
          </.card>
          <.live_component
            :if={@service && "audit:read" in @caller.scopes}
            module={DhcpLeasePanel}
            id={"#{@service["type"]}-leases-#{@worker["id"]}"}
            worker={@worker}
            service_id={@service["instance_id"]}
            target={@target && Map.take(@target, ~w(revision digest))}
            type={@service["type"]}
            caller={@caller}
            observation_error={@observation_error}
          />
          <.card title={DhcpSettings.label(service_type(@live_action)) <> " settings"}>
            <DhcpSettings.editor
              type={service_type(@live_action)}
              form={@service_form}
              intent={@submission_id}
              writable={"nodes:write" in @caller.scopes}
            />
          </.card>
        </section>
        <section :if={@live_action == :flow_audit} id="worker-flow-audit" class="space-y-6">
          <FlowAuditSettings.summary sample={@flow_snapshot} />
          <FlowDefense.panel :if={@flow_defense} state={@flow_defense} worker={@worker} />
          <FlowAuditSettings.history alerts={@flow_history} />
          <.card title="Flow Audit settings">
            <div :if={@service} class="management-actions">
              <p>
                Published state: {@published_state || "Not yet published"} · Worker: {report(
                  @worker,
                  @service
                )}
              </p>
              <button
                :if={@published_state}
                id="flow-audit-run-toggle"
                type="button"
                class="btn btn-outline"
                phx-click="set_service_run_state"
                phx-value-state={if @running?, do: "stopped", else: "running"}
                phx-value-_submission={@submission_id}
                phx-disable-with="Publishing…"
                disabled={@dirty}
              >
                {if @running?, do: "Stop Flow Audit", else: "Start Flow Audit"}
              </button>
            </div>
            <FlowAuditSettings.editor form={@service_form} intent={@submission_id} />
          </.card>
        </section>
        <.card :if={@live_action == :dns} title="DNS settings">
          <DnsSettings.editor
            form={@service_form}
            intent={@submission_id}
            certificates={@certificates}
            logging={get_in(@service, ["config", "logging"])}
          />
          <p :for={error <- @field_errors} class="text-error">{error_text(error)}</p>
          <p class="management-help">
            Confirm a configuration target to send saved changes to the Worker.
          </p>
          <.link :if={@service} navigate={ServicePaths.server_path(@worker["id"], :dns_policy)}>
            DNS data and resolution policy
          </.link>
        </.card>
        <.card :if={@live_action in [:dns, :services] and @service} title="DNS status">
          <div id="dns-services">
            <p>Desired state: {@service["desired_state"]}</p>
            <p>Published state: {@published_state || "Not yet published"}</p>
            <p>Default listening IPs: {DnsSettings.listener_label(@service["config"])}</p>
            <p>{report(@worker, @service)}</p>
            <p :for={{protocol, observation} <- protocol_reports(@worker, @service)}>
              {String.upcase(protocol)}: {observation["state"]}
              <span :if={observation["failure"]}>
                · {observation["failure"]["address"]} · port {observation["port"]} · {observation[
                  "failure"
                ]["reason"]}
              </span>
              <span :if={observation["certificate_error"]}>
                · Certificate reload: {observation["certificate_error"]}
              </span>
            </p>
          </div>
        </.card>
        <.card :if={@live_action == :dns_policy} title="DNS resolution policy">
          <p :if={is_nil(@service)}>
            <.link navigate={ServicePaths.server_path(@worker["id"], :dns)}>Configure DNS</.link>
            before setting the resolution policy.
          </p>
          <.form
            :if={@service}
            for={@service_form}
            id="dns-policy-form"
            phx-submit="save_service"
            phx-change="validate_service"
            class="grid gap-4"
          >
            <input type="hidden" name="_submission" value={@submission_id} />
            <label class="form-control"><span class="label">Allowed query sources without a View (one CIDR per line)</span><textarea
              class="textarea textarea-bordered"
              name="service[allow_query]"
              rows="4"
            >{@service_form[:allow_query].value}</textarea></label>
            <p :for={error <- errors_for_field(@field_errors, "allow_query")} class="text-error">
              {error_text(error)}
            </p>
            <button class="btn btn-primary" type="submit" phx-disable-with="Saving…">Save resolution policy</button>
          </.form>
          <section :if={@references} id="service-references">
            <h2>DNS data references</h2>
            <p class="management-help">
              Targets include assigned authoritative zones, forward zones and enabled Views. Configure recursion in Views.
            </p>
            <p :for={zone <- @references["zones"]}>
              {zone["name"]} ({zone["zone_id"]}) · version {zone["version"]} · {zone[
                "resource_version_id"
              ]}
              <.link navigate={
                "/management/dns/views/#{zone["view_id"]}/zones/#{zone["zone_id"]}/application"
              }>Edit application scope</.link>
            </p>
            <p :for={view <- @references["views"]}>Saved View: {view["name"]}</p>
            <p :for={acl <- @references["acls"]}>Saved ACL: {acl["name"]}</p>
            <p>Showing up to {@references["limit"]} entries per reference type.</p>
            <.link navigate="/management/dns/views" class="btn btn-outline">Manage DNS Views and Zones</.link>
            <.link
              navigate={ServicePaths.server_path(@worker["id"], {:dns_acl_service, @service["id"]})}
              class="btn btn-outline"
            >Edit DNS ACLs</.link>
          </section>
        </.card>
        <.card :if={tab(@live_action) == :targets} title="Configuration target">
          <p id="target-export-scope" class="management-help">{ExportScope.description()}</p>
          <p>
            Saved desired configuration revision: {@worker["revision"]}. Last reported applied revision: {@worker[
              "applied_revision"
            ] || "None"}; digest: {@worker["applied_digest"] || "None"}.
          </p>
          <p class="management-help">
            Reports are last-known authenticated observations. Publication does not confirm Worker application.
          </p>
          <button class="btn btn-outline" type="button" phx-click="preview">Preview target</button>
          <section :if={@preview} id="target-preview">
            <h2>Review target revision {@preview["next_target_revision"]}</h2>
            <p>Bound saved configuration revision: {@preview["worker_revision"]}</p>
            <h3>Included services</h3>
            <p :for={service <- @preview["plan"]["services"]}>
              {service["id"]}: {service_summary(service)} · Pinned resources: {Enum.join(
                service["resources"],
                ", "
              )}
            </p>
            <h3>Pinned resource versions</h3>
            <p :for={resource <- @preview["plan"]["resources"]}>
              {resource["id"]} · version {resource["version"]}
            </p>
            <div :for={group <- ["services", "resources"]}>
              <h3>{String.capitalize(group)} changes</h3>
              <p :for={kind <- ["added", "replaced", "removed"]}>
                {String.capitalize(kind)}: {Enum.join(@preview["diff"][group][kind], ", ")} ({length(
                  @preview["diff"][group][kind]
                )})
              </p>
            </div>
            <p :for={
              id <-
                @preview["diff"]["services"]["added"] ++
                  @preview["diff"]["services"]["replaced"] ++ @preview["diff"]["services"]["removed"]
            }>
              {service_change(@preview, id)}
            </p>
            <p :for={change <- @preview["diff"]["services"]["lifecycle"]}>
              {change["id"]}: desired state {change["from"]} → {change["to"]}
            </p>
            <details>
              <summary>Exact preview and grouped diff JSON</summary><pre class="overflow-auto">{Jason.encode!(@preview, pretty: true)}</pre>
            </details>
            <button
              class="btn btn-primary"
              type="button"
              phx-click="confirm_target"
              phx-value-_submission={@submission_id}
              phx-disable-with="Publishing…"
              data-confirm="Publish this reviewed target? Connected Workers may immediately apply listener, stop and removal changes."
            >Publish configuration</button>
          </section>
          <section :if={@target} id="selected-target">
            <h2>Immutable published target revision {@target["revision"]}</h2><p>
              Digest: {@target["digest"]}
            </p>
            <.link
              href={"/api/workers/#{@worker["id"]}/targets/#{@target["revision"]}/export"}
              class="btn btn-secondary"
            >Export TOML revision {@target["revision"]}</.link>
            <details>
              <summary>Immutable target snapshot</summary><pre class="overflow-auto">{Jason.encode!(@target["plan"], pretty: true)}</pre>
            </details>
          </section>
          <p :if={@live_action == :target and is_nil(@target)} role="alert">
            Target revision not found for this Worker.
          </p>
          <h2>Published history (latest 20)</h2>
          <ul id="worker-target-history">
            <li :for={target <- @history}>
              <.link patch={ServicePaths.server_path(@worker["id"], {:target, target["revision"]})}>Revision {target[
                "revision"
              ]} · {target["digest"]}</.link>
            </li>
          </ul>
          <.link navigate="/management/config" class="btn btn-outline">Cross-node configuration history</.link>
        </.card>
      </div>
    </Layouts.app>
    """
  end
end
