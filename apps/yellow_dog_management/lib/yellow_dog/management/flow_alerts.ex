defmodule YellowDog.Management.FlowAlerts do
  @moduledoc """
  Optional, bounded incident history for accepted Worker alerts.

  A signal recurs while successive observations are at most one detection
  window apart. A replay never refreshes retention or generates a notification.
  Only the latest evidence is retained, independently of the live flow rows.
  """
  use Ecto.Schema
  import Ecto.Query

  alias YellowDog.Management.{Access, FlowAudit, Repo, Worker}

  @window_ms 300_000
  @day_ms 86_400_000
  @capacity 512
  @recent_limit 24

  schema "management_flow_alerts" do
    field(:worker_id, :string)
    field(:service_id, :string)
    field(:revision, :integer)
    field(:fingerprint, :binary, redact: true)
    field(:kind, :string)
    field(:identity, :string)
    field(:device, :string, redact: true)
    field(:peer, :string, redact: true)
    field(:evidence, :map, redact: true)
    field(:first_seen_ms, :integer)
    field(:observed_at_ms, :integer)
    field(:expires_at_ms, :integer)
  end

  @doc "Record a validated snapshot and return the number of new incidents."
  def record(worker_id, %FlowAudit{version: 2, alerts: alerts} = sample, days, verify)
      when is_binary(worker_id) and days in 1..30 and is_list(alerts) and length(alerts) <= 24 and
             is_function(verify, 0) do
    rows =
      alerts
      |> Enum.map(&observation(worker_id, sample, &1, days))
      |> Enum.sort_by(& &1.observed_at_ms, :desc)
      |> Enum.uniq_by(& &1.fingerprint)

    if rows == [] do
      {:ok, 0}
    else
      Repo.transaction(fn -> merge_incidents(worker_id, rows, verify) end, log: false)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  def record(_, _, _, _), do: {:error, :invalid}

  @doc "Read unexpired incidents for one Worker with the same permissions as Flow Audit."
  def recent(caller, worker_id) when is_binary(worker_id) do
    with :ok <- Access.authorize(caller, "config:read"),
         :ok <- Access.authorize(caller, "audit:read") do
      now = System.system_time(:millisecond)

      worker_id
      |> ordered()
      |> where([a], a.expires_at_ms > ^now)
      |> limit(@recent_limit)
      |> Repo.all(log: false)
      |> Enum.map(&public/1)
    else
      _ -> []
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> []
  end

  def recent(_, _), do: []

  @doc "Remove expired history even for stopped and disconnected Workers."
  def prune do
    now = System.system_time(:millisecond)

    {count, _} =
      Repo.delete_all(from(a in __MODULE__, where: a.expires_at_ms <= ^now), log: false)

    {:ok, count}
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp observation(worker_id, sample, alert, days) do
    evidence = alert["evidence"]
    seen = alert["observed_at_ms"]

    key =
      {sample.service_id, sample.revision, alert["kind"], alert["identity"], alert["device"],
       alert["peer"], evidence["protocol"], evidence["port"]}

    %{
      worker_id: worker_id,
      service_id: sample.service_id,
      revision: sample.revision,
      fingerprint: :crypto.hash(:sha256, :erlang.term_to_binary(key)),
      kind: alert["kind"],
      identity: alert["identity"],
      device: alert["device"],
      peer: alert["peer"],
      evidence: evidence,
      first_seen_ms: seen,
      observed_at_ms: seen,
      expires_at_ms: seen + days * @day_ms
    }
  end

  # Serialize the read/merge/write across Management processes, including
  # the first observation when there is no existing incident row to lock.
  defp merge_incidents(worker_id, rows, verify) do
    worker =
      from(w in Worker, where: w.id == ^worker_id, select: w.id, lock: "FOR NO KEY UPDATE")

    if is_nil(Repo.one(worker, log: false)), do: Repo.rollback(:not_found)

    case verify.() do
      :ok -> :ok
      reason -> Repo.rollback(reason)
    end

    keys = Enum.map(rows, & &1.fingerprint)

    previous =
      from(a in __MODULE__,
        where: a.worker_id == ^worker_id and a.fingerprint in ^keys,
        distinct: a.fingerprint,
        order_by: [desc: a.observed_at_ms],
        select: {a.fingerprint, {a.first_seen_ms, a.observed_at_ms}}
      )
      |> Repo.all(log: false)
      |> Map.new()

    changes =
      Enum.flat_map(rows, fn row ->
        case previous[row.fingerprint] do
          {_, last} when row.observed_at_ms <= last ->
            []

          {first, last} when row.observed_at_ms - last <= @window_ms ->
            [%{row | first_seen_ms: first}]

          _ ->
            [row]
        end
      end)

    if changes == [] do
      0
    else
      Repo.insert_all(__MODULE__, changes,
        conflict_target: [:worker_id, :fingerprint, :first_seen_ms],
        on_conflict: {:replace, [:observed_at_ms, :evidence, :expires_at_ms]},
        log: false
      )

      created =
        for row <- changes,
            row.first_seen_ms == row.observed_at_ms,
            do: {row.fingerprint, row.first_seen_ms}

      if created == [], do: 0, else: length(created -- trim(worker_id))
    end
  end

  # A tied, older observation arriving after capacity is reached should
  # neither evict an existing incident nor issue a fresh notification.
  defp ordered(worker_id) do
    from(a in __MODULE__,
      where: a.worker_id == ^worker_id,
      order_by: [desc: a.observed_at_ms, asc: a.id]
    )
  end

  defp trim(worker_id) do
    excess = worker_id |> ordered() |> offset(@capacity) |> select([a], a.id)

    {_, removed} =
      from(a in __MODULE__,
        where: a.id in subquery(excess),
        select: {a.fingerprint, a.first_seen_ms}
      )
      |> Repo.delete_all(log: false)

    removed
  end

  defp public(row) do
    %{
      "service_id" => row.service_id,
      "revision" => row.revision,
      "kind" => row.kind,
      "identity" => row.identity,
      "device" => row.device,
      "peer" => row.peer,
      "evidence" => row.evidence,
      "first_seen_ms" => row.first_seen_ms,
      "observed_at_ms" => row.observed_at_ms
    }
  end
end
