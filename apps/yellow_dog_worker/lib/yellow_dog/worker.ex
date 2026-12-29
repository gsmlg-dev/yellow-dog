defmodule YellowDog.Worker do
  @moduledoc "Local control. Every mutation uses the same complete WorkerPlan submission path."
  alias YellowDog.Worker.ServiceManager

  def reload(server \\ ServiceManager), do: ServiceManager.reload(server)
  def status(server \\ ServiceManager), do: ServiceManager.status(server)
  def check(server \\ ServiceManager), do: ServiceManager.check(server)

  @doc "Read one page of confirmed DHCP leases from a running local service."
  def dhcp_leases(type, opts \\ %{}, server \\ ServiceManager),
    do: YellowDog.Worker.Dhcp.Leases.fetch(server, type, opts)

  @doc "Bounded, in-memory flow summary for the active local audit service."
  def flow_audit(server \\ ServiceManager) do
    with {:ok, pid, _} <- audit_binding(server) do
      {:ok, YellowDog.Worker.FlowAudit.snapshot(pid)}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Local, redacted observations for an operator checking the active collector.
  Supplying a probe checks one controlled connection since a Worker timestamp.
  Only an explicit gateway: true reads the configured external alias over HTTPS.
  """
  def flow_audit_check(options \\ [], server \\ ServiceManager) do
    with {:ok, pid, revision} <- audit_binding(server),
         {:ok, report} <- YellowDog.Worker.FlowAudit.Check.run(pid, options) do
      case audit_binding(server) do
        {:ok, ^pid, ^revision} -> Map.put(report, :revision, revision)
        _ -> %{error: :binding_changed}
      end
    else
      {:error, reason} -> %{error: reason}
    end
  catch
    :exit, _ -> %{error: :unavailable}
  end

  defp audit_binding(server) do
    state = status(server)

    case Enum.find_value(state.services, fn {_, service} ->
           if get_in(service, [:applied, "type"]) == "flow_audit", do: service
         end) do
      %{ready: true, runtime_pid: pid} when is_pid(pid) ->
        {:ok, pid, state.desired["revision"]}

      _ ->
        {:error, :not_running}
    end
  end

  @doc "Complete-plan attachment point shared by local reload and targets pushed over the Management WebSocket."
  def submit_plan(plan, server \\ ServiceManager), do: ServiceManager.submit_plan(server, plan)
end
