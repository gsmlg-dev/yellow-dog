defmodule YellowDog.ManagementUI.FlowDefense do
  @moduledoc false
  use YellowDog.ManagementUI, :html
  alias YellowDog.ConfigSpec.FlowPolicy
  alias YellowDog.Management.{Database, FlowPolicies}

  def refresh(%{assigns: %{live_action: :flow_audit, worker: %{"id" => id}} = a} = socket) do
    with true <- FlowPolicies.allowed?(a.caller),
         {:ok, policies} <- Database.read(fn -> FlowPolicies.list(a.caller, id) end) do
      mode = published_mode(a.target)
      choices = candidates(a.target, a.flow_snapshot, policies)

      if mode == "disabled" and policies == [] do
        assign(socket, :flow_defense, nil)
      else
        previous = a.flow_defense
        same_worker? = previous && previous.id == id
        review = if same_worker?, do: previous.review

        state = %{
          id: id,
          mode: mode,
          choices: choices,
          policies: policies,
          review: review,
          error: if(same_worker? && previous.policies == policies, do: previous.error)
        }

        if review && not current?(state, a.flow_snapshot) do
          failed(socket, state, :stale)
        else
          assign(socket, :flow_defense, state)
        end
      end
    else
      _ -> assign(socket, :flow_defense, nil)
    end
  end

  def refresh(socket), do: assign(socket, :flow_defense, nil)

  defp published_mode(%{"plan" => %{"services" => services}}) do
    Enum.find_value(services, "disabled", fn
      %{"type" => "flow_audit", "desired_state" => "running", "config" => config} ->
        config["response_mode"]

      _ ->
        nil
    end)
  end

  defp published_mode(_), do: "disabled"

  defp candidates(
         %{"revision" => rev, "plan" => plan},
         %{version: 2, revision: rev, rows: rows, alerts: alerts},
         policies
       ) do
    domains = for row <- rows, domain <- row["domains"], do: {"dns", domain}
    peers = for row <- rows ++ alerts, ip = row["peer"], do: {"alias", ip}

    outstanding =
      for p <- policies,
          p.status not in ~w(expired revoked),
          into: MapSet.new(),
          do: {p.kind, p.target}

    (domains ++ peers)
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(outstanding, &1))
    |> Enum.filter(fn {kind, target} -> FlowPolicy.permitted?(plan, kind, target) end)
  end

  defp candidates(_, _, _), do: []

  def respond(
        %{
          assigns: %{live_action: :flow_audit, worker: %{"id" => id}, flow_defense: %{id: id}} = a
        } = socket,
        action,
        params
      ) do
    if FlowPolicies.allowed?(a.caller),
      do: dispatch(socket, a.flow_defense, action, params),
      else: assign(socket, :flow_defense, nil)
  end

  def respond(socket, _, _), do: socket

  defp dispatch(socket, %{review: nil} = state, "preview", %{
         "defense" => %{"choice" => value, "minutes" => minutes}
       })
       when is_binary(value) and minutes in ~w(5 15 60) do
    with [kind, target] <- String.split(value, ":", parts: 2),
         true <- {kind, target} in state.choices do
      case FlowPolicies.preview(
             socket.assigns.caller,
             state.id,
             kind,
             target,
             String.to_integer(minutes)
           ) do
        {:ok, policy} -> review(socket, state, :block, policy)
        {:error, reason} -> failed(socket, state, reason)
      end
    else
      _ -> failed(socket, state, :invalid)
    end
  end

  defp dispatch(socket, %{review: nil} = state, "revoke", %{"id" => id}) do
    case Enum.find(state.policies, &(&1.id == id and revocable?(&1))) do
      nil -> failed(socket, state, :stale)
      policy -> review(socket, state, :revoke, policy)
    end
  end

  # Only the nonce crosses back from the browser. The action, Worker, target,
  # duration and policy ID all come from the immutable review on this socket.
  defp dispatch(socket, %{review: %{nonce: nonce}} = state, "confirm", %{"nonce" => nonce}) do
    if current?(state, socket.assigns.flow_snapshot) do
      caller = socket.assigns.caller
      policy = state.review.policy

      result =
        case state.review.action do
          :block -> FlowPolicies.confirm(caller, state.id, policy)
          :revoke -> FlowPolicies.revoke(caller, state.id, policy.id)
        end

      case result do
        :ok -> socket |> assign(:flow_defense, nil) |> refresh()
        {:error, reason} -> failed(socket, state, reason)
      end
    else
      failed(socket, state, :stale)
    end
  end

  defp dispatch(socket, %{review: %{nonce: nonce}} = state, "cancel", %{"nonce" => nonce}),
    do: assign(socket, :flow_defense, %{state | review: nil})

  defp dispatch(socket, _, _, _), do: socket

  defp review(socket, state, action, policy) do
    preview = %{
      action: action,
      policy: policy,
      nonce: Ecto.UUID.generate(),
      deadline: System.monotonic_time(:millisecond) + 60_000
    }

    assign(socket, :flow_defense, %{state | review: preview, error: nil})
  end

  defp current?(%{review: review} = state, sample) do
    policy = review.policy

    review.deadline > System.monotonic_time(:millisecond) and
      case review.action do
        :block ->
          sample != nil and policy.revision == sample.revision and
            {policy.kind, policy.target} in state.choices

        :revoke ->
          Enum.any?(state.policies, &(&1.id == policy.id and revocable?(&1)))
      end
  end

  defp revocable?(p) do
    is_nil(p.revoked_at_ms) and p.status in ~w(pending applied preexisting failed) and
      p.expires_at_ms > System.system_time(:millisecond)
  end

  defp failed(socket, state, reason) do
    message =
      case reason do
        :forbidden -> "You do not have permission to manage blocks."
        :disabled -> "Check the published response mode and the running services on this Worker."
        :stale -> "The review expired or its evidence changed. Review the current state again."
        :invalid -> "Choose an eligible target and duration from the current observations."
        :duplicate -> "This target already has a policy awaiting removal or expiry."
        :capacity -> "This Worker has reached its block limit."
        _ -> "The outcome could not be confirmed. Check the policy list before retrying."
      end

    assign(socket, :flow_defense, %{state | review: nil, error: message})
  end

  attr :state, :map, required: true
  attr :worker, :map, required: true

  def panel(assigns) do
    ~H"""
    <.card title="Manual response">
      <p :if={@state.error} role="alert" class="alert alert-error">{@state.error}</p>
      <p :if={@worker["connection_status"] != "connected"} class="management-help">
        Worker offline. Status reflects the last report. Revocations will be delivered on reconnect.
      </p>
      <.review_panel :if={@state.review} review={@state.review} worker={@worker} />
      <p :if={@state.mode != "disabled" and @state.choices == [] and is_nil(@state.review)}>
        No current targets for the published response mode.
      </p>
      <form
        :if={@state.choices != [] and is_nil(@state.review)}
        id="flow-defense-form"
        phx-submit="flow_defense:preview"
        class="management-actions"
      >
        <label class="form-control">
          <span class="label">Observed target</span>
          <select class="select select-bordered" name="defense[choice]" required>
            <option value="">Choose a domain or IP</option>
            <option :for={{kind, target} <- @state.choices} value={kind <> ":" <> target}>
              {label(kind)} · {target}
            </option>
          </select>
        </label>
        <label class="form-control">
          <span class="label">Duration from review</span>
          <select class="select select-bordered" name="defense[minutes]">
            <option :for={minutes <- [5, 15, 60]} value={minutes}>{minutes} minutes</option>
          </select>
        </label>
        <button
          type="submit"
          id="flow-defense-preview"
          class="btn btn-outline"
          phx-disable-with="Reviewing…"
        >
          Review block
        </button>
      </form>
      <.table
        :if={@state.policies != []}
        id="flow-defense-policies"
        rows={@state.policies}
        label="Temporary blocks"
        zebra
      >
        <:col :let={p} label="Method">{label(p.kind)}</:col>
        <:col :let={p} label="Target">{p.target}</:col>
        <:col :let={p} label="Revision">{p.revision}</:col>
        <:col :let={p} label="Expiry (UTC)">{timestamp(p.expires_at_ms)}</:col>
        <:col :let={p} label="Status">{status(p)}</:col>
        <:col :let={p} label="Action">
          <button
            :if={is_nil(@state.review) and revocable?(p)}
            id={"flow-defense-revoke-#{p.id}"}
            type="button"
            class="btn btn-outline"
            phx-click="flow_defense:revoke"
            phx-value-id={p.id}
          >
            Review revocation
          </button>
        </:col>
      </.table>
    </.card>
    """
  end

  defp review_panel(assigns) do
    assigns =
      assign(assigns, policy: assigns.review.policy, revoke?: assigns.review.action == :revoke)

    ~H"""
    <section id="flow-defense-review" class="grid gap-4" aria-live="polite">
      <h3>{if @revoke?, do: "Review revocation", else: "Review temporary block"}</h3>
      <p>
        <strong>{@policy.target}</strong> · {label(@policy.kind)} · Worker {@worker["name"]} ·
        Revision {@policy.revision}
      </p>
      <p>Scheduled expiry {timestamp(@policy.expires_at_ms)} UTC</p>
      <p>Confirm within 60 seconds or review again.</p>
      <p :if={@policy.kind == "dns"} class="management-help">
        This policy returns NXDOMAIN for forwarded or recursive lookups of this exact name for all clients of this Worker.
        Local authoritative zones are exempt. Existing DNS caches and direct IP connections can still work.
      </p>
      <p :if={@policy.kind == "alias"} class="management-help">
        This IP can serve several domains. The dedicated external OPNsense alias affects every client
        covered by its firewall rules. Cleanup needs a reachable gateway and can outlast expiry.
        Pre-existing entries stay in place.
      </p>
      <p :if={@revoke?}>Removal depends on Worker connectivity and may take time.</p>
      <p :if={not @revoke?}>Publishing a new configuration revision retires this block.</p>
      <div class="management-actions">
        <button
          type="button"
          class="btn btn-primary"
          id="flow-defense-confirm"
          phx-click="flow_defense:confirm"
          phx-value-nonce={@review.nonce}
          phx-disable-with="Submitting…"
        >
          {if @revoke?, do: "Confirm revocation", else: "Confirm block"}
        </button>
        <button
          type="button"
          class="btn btn-outline"
          id="flow-defense-cancel"
          phx-click="flow_defense:cancel"
          phx-value-nonce={@review.nonce}
        >
          Cancel
        </button>
      </div>
    </section>
    """
  end

  defp label("dns"), do: "DNS sinkhole"
  defp label("alias"), do: "OPNsense Alias"

  defp status(%{status: "pending"}), do: "Pending Worker confirmation"
  defp status(%{status: "applied", kind: "alias"}), do: "Applied to alias"
  defp status(%{status: "applied", kind: "dns"}), do: "Applied to DNS"
  defp status(%{status: "failed"}), do: "Failed · check Worker and gateway settings"
  defp status(%{status: "preexisting"}), do: "Pre-existing alias entry · preserved on removal"
  defp status(%{status: "removing"}), do: "Removal pending Worker confirmation"
  defp status(%{status: value}), do: String.capitalize(value)

  defp timestamp(ms),
    do: Calendar.strftime(DateTime.from_unix!(ms, :millisecond), "%Y-%m-%d %H:%M:%S")
end
