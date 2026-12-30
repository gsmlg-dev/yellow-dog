defmodule YellowDog.ManagementUI.WorkerChannel do
  @moduledoc """
  Authenticated Worker runtime channel on topic `"worker:<worker_id>"`.

  Join payload is `%{"token" => token, "report" => report}`; join and every
  `"report"` re-authenticate through `WorkerConnections.connect/2`. The channel
  pushes `"target"` with `%{"target" => target | nil}` after join, when a newer
  target is confirmed (after re-verifying the credential) and when a report
  observes a newer revision. Separate `"flow_audit"` events require an applied,
  running service. Only incident evidence is eligible for opt-in history.
  Channel payload logging is disabled.
  """
  use Phoenix.Channel, log_join: false, log_handle_in: false
  require Logger

  alias YellowDog.Management.{
    DhcpLeases,
    DnsCertificates,
    Domain,
    FlowAudit,
    FlowPolicies,
    WorkerConnections
  }

  @impl true
  def join(
        "worker:" <> id,
        %{"token" => token, "report" => report} = payload,
        %{assigns: %{worker_id: id}} = socket
      )
      when map_size(payload) == 2 and is_binary(token) and byte_size(token) == 43 and
             is_map(report) do
    # A closure keeps the raw credential out of inspected socket state and crash reports.
    socket = assign(socket, :worker_token, fn -> token end)

    case join_authenticate(report, socket) do
      {:ok, %{"target" => target}} ->
        Logger.debug(fn -> "Authenticated Worker channel worker:#{id}" end)
        :ok = Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, "worker_target:" <> id)
        :ok = Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, FlowPolicies.topic(id))

        if socket.assigns.private_transport do
          :ok = Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, DhcpLeases.topic(id))
        end

        socket = assign(socket, :lease_requests, %{})
        :ok = DnsCertificates.subscribe()
        send(self(), {:push_target, target})
        {:ok, socket |> assign(:pushed_revision, nil) |> observe(report, target)}

      {:error, code} ->
        {:error, %{"code" => code}}
    end
  end

  def join(_topic, _report, _socket), do: {:error, %{"code" => "unauthorized"}}

  @impl true
  def handle_in("report", report, socket) when is_map(report) do
    case authenticate(report, socket) do
      {:ok, %{"target" => target}} ->
        socket =
          if newer?(target, socket.assigns.pushed_revision),
            do: push_target(socket, target),
            else: socket

        socket = observe(socket, report, target)

        if target && is_integer(report["applied_revision"]) do
          revision = target["revision"]
          enabled = FlowPolicies.enabled?(target["plan"])
          # A disabled first revision has no previous rules. Later disabled
          # revisions need a cleanup check only until the final receipt.
          cond do
            enabled ->
              send(self(), {:flow_policies_changed, socket.assigns.worker_id})

            revision > 1 and socket.assigns[:idle_policy_revision] != revision ->
              send(self(), {:check_withdrawals, revision})

            true ->
              :ok
          end
        end

        {:reply, {:ok, %{}}, socket}

      {:error, "unauthorized"} ->
        {:stop, :normal, {:error, %{"code" => "unauthorized"}}, socket}

      {:error, code} ->
        {:reply, {:error, %{"code" => code}}, socket}
    end
  end

  def handle_in("flow_audit", payload, socket) do
    %{worker_id: id, worker_token: token, flow_report: report} = socket.assigns

    case FlowAudit.accept(id, token.(), report, payload) do
      :ok -> {:reply, {:ok, %{}}, socket}
      :unauthorized -> {:stop, :normal, {:error, %{"code" => "unauthorized"}}, socket}
      :invalid -> {:reply, {:error, %{"code" => "invalid_flow_audit"}}, socket}
      :unavailable -> {:reply, {:error, %{"code" => "unavailable"}}, socket}
    end
  end

  def handle_in("flow_policy_status", payload, socket) do
    %{worker_id: id, worker_token: token} = socket.assigns

    case FlowPolicies.acknowledge(id, token.(), socket.assigns[:flow_batch], payload) do
      {:ok, _} -> {:reply, {:ok, %{}}, socket}
      {:error, :unauthorized} -> {:stop, :normal, {:error, %{"code" => "unauthorized"}}, socket}
      _ -> {:reply, {:error, %{"code" => "invalid_flow_status"}}, socket}
    end
  rescue
    _ -> {:reply, {:error, %{"code" => "unavailable"}}, socket}
  end

  def handle_in("dhcp_lease_page", %{"request_id" => id} = response, socket) do
    case Map.pop(socket.assigns.lease_requests, id) do
      {nil, _} ->
        {:reply, {:error, %{"code" => "unknown_request"}}, socket}

      {{reply, request, timer}, remaining} ->
        valid =
          Process.cancel_timer(timer) != false and current_lease_scope?(socket, request["scope"])

        result = if valid, do: DhcpLeases.decode(response, request), else: {:error, :stale}
        send(reply, {reply, result})
        {:reply, {:ok, %{}}, assign(socket, :lease_requests, remaining)}
    end
  end

  def handle_in(_event, _payload, socket),
    do: {:reply, {:error, %{"code" => "invalid_report"}}, socket}

  @impl true
  def handle_info({:push_target, target}, socket), do: {:noreply, push_target(socket, target)}

  def handle_info({:worker_target, id}, %{assigns: %{worker_id: id}} = socket) do
    if WorkerConnections.authorized?(id, socket.assigns.worker_token.()) do
      target =
        case Domain.get_target(id) do
          {:ok, target} -> Map.take(target, ~w(revision digest plan))
          {:error, _} -> nil
        end

      {:noreply, push_target(socket, target)}
    else
      {:stop, :normal, socket}
    end
  end

  def handle_info({:dns_certificate_updated, certificate_id}, socket) do
    worker_id = socket.assigns.worker_id

    with {:ok, target} <- Domain.get_target(worker_id),
         true <- certificate_id in DnsCertificates.target_ids(target) do
      if WorkerConnections.authorized?(worker_id, socket.assigns.worker_token.()) do
        push_certificates(socket, [certificate_id])
        {:noreply, socket}
      else
        {:stop, :normal, socket}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:flow_policies_changed, id}, %{assigns: %{worker_id: id}} = socket) do
    sync_policies(socket, id, nil)
  end

  def handle_info({:check_withdrawals, revision}, socket) do
    sync_policies(socket, socket.assigns.worker_id, revision)
  end

  def handle_info(
        {:dhcp_lease_query, reply, %{"scope" => scope, "request_id" => id} = request},
        socket
      ) do
    pending = socket.assigns.lease_requests

    cond do
      not current_lease_scope?(socket, scope) ->
        {:noreply, socket}

      map_size(pending) >= 8 ->
        send(reply, {reply, {:error, :unavailable}})
        {:noreply, socket}

      true ->
        timer = Process.send_after(self(), {:expire_lease_query, id}, DhcpLeases.timeout())
        push(socket, "dhcp_lease_query", request)
        {:noreply, assign(socket, :lease_requests, Map.put(pending, id, {reply, request, timer}))}
    end
  end

  def handle_info({:expire_lease_query, id}, socket) do
    {:noreply, assign(socket, :lease_requests, Map.delete(socket.assigns.lease_requests, id))}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp current_lease_scope?(socket, scope) do
    assigns = socket.assigns

    assigns.private_transport and assigns.worker_id == scope["worker_id"] and
      assigns.lease_revision == scope["revision"] and
      scope["service_id"] in assigns.lease_services and
      DhcpLeases.current?(scope, assigns.worker_token.())
  end

  defp sync_policies(socket, id, disabled_revision) do
    case FlowPolicies.dispatch(id, socket.assigns.worker_token.()) do
      {:ok, wire, scope} ->
        push(socket, "flow_policies", wire)
        {:noreply, assign(socket, :flow_batch, scope)}

      :unauthorized ->
        {:stop, :normal, socket}

      :idle ->
        {:noreply,
         socket |> assign(:flow_batch, nil) |> assign(:idle_policy_revision, disabled_revision)}
    end
  rescue
    _ -> {:noreply, assign(socket, :flow_batch, nil)}
  end

  # A crash here would log the join message, which carries the raw token.
  defp join_authenticate(report, socket) do
    authenticate(report, socket)
  rescue
    error ->
      Logger.error("Worker channel join failed: #{inspect(error.__struct__)}")
      {:error, "unavailable"}
  catch
    :exit, _reason ->
      Logger.error("Worker channel join failed: exit")
      {:error, "unavailable"}
  end

  defp authenticate(%{"worker_id" => id} = report, %{assigns: %{worker_id: id}} = socket) do
    case WorkerConnections.connect(socket.assigns.worker_token.(), report) do
      {:ok, result} -> {:ok, result}
      {:error, %{code: code}} -> {:error, code}
    end
  end

  defp authenticate(_report, _socket), do: {:error, "unauthorized"}

  defp observe(socket, report, target) do
    match =
      with %{"revision" => revision, "plan" => plan} <- target,
           ^revision <- report["applied_revision"],
           nil <- report["apply_error"],
           %{"id" => id, "desired_state" => "running"} <-
             Enum.find(plan["services"], &(&1["type"] == "flow_audit")),
           "running" <- get_in(report, ["services", id, "state"]) do
        {revision, id}
      else
        _ -> nil
      end

    if is_nil(match) and
         (is_tuple(socket.assigns[:flow_report]) or "flow_audit" in report["capabilities"]) do
      FlowAudit.forget(socket.assigns.worker_id)
    end

    services = for {id, %{"dhcp" => _}} <- report["services"], do: id

    socket
    |> assign(:flow_report, match)
    |> assign(:lease_revision, if(is_nil(report["apply_error"]), do: report["applied_revision"]))
    |> assign(:lease_services, services)
  end

  defp push_target(socket, target) do
    if not socket.assigns.private_transport and dhcp_target?(target) do
      push(socket, "target", %{"error" => "dhcp_requires_tls"})
    else
      push_certificates(socket, DnsCertificates.target_ids(target))
      push(socket, "target", %{"target" => target})
    end

    assign(socket, :pushed_revision, target && target["revision"])
  end

  defp dhcp_target?(nil), do: false

  defp dhcp_target?(target),
    do: Enum.any?(target["plan"]["services"], &(&1["type"] in ~w(dhcpv4 dhcpv6)))

  defp push_certificates(socket, ids) do
    case DnsCertificates.payloads(ids) do
      [] -> :ok
      certificates -> push(socket, "dns_certificates", %{"certificates" => certificates})
    end
  end

  defp newer?(%{"revision" => revision}, nil), do: is_integer(revision)
  defp newer?(%{"revision" => revision}, pushed), do: revision > pushed
  defp newer?(nil, _pushed), do: false
end
