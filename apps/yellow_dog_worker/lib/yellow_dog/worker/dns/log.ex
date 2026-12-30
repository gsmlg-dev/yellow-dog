defmodule YellowDog.Worker.Dns.Log do
  @moduledoc """
  Worker-local DNS events. A trace belongs to one client question, including
  all of its upstream work. Its policy snapshot follows it through delivery.
  Only sequence and transport-attempt totals change across nested lookups.
  """
  alias YellowDog.Worker.Dhcp.Identities
  alias YellowDog.Worker.Dns.LogPolicy
  alias YellowDog.Worker.EventLog

  @sequence 1
  @attempts 2
  @duration_bounds [1_000, 5_000, 10_000, 50_000, 100_000, 500_000, 1_000_000, 5_000_000]
  @metadata %{worker_id: nil, service_id: nil, config_revision: nil}
  @general_fields [:protocol, :port, :reason, :result, :certificate_revision, :recovered_revision]
  @step_fields [:attempt, :port, :transport, :duration_us, :qtype, :rcode, :tc, :reason]

  @doc "Temporarily override local logging for 1–3600 seconds."
  defdelegate configure(options, seconds), to: LogPolicy
  defdelegate reset(), to: LogPolicy

  def start(context, protocol, ip, opts, started \\ System.monotonic_time(:microsecond)) do
    metadata = context[:log_metadata]
    policy = LogPolicy.current(metadata[:service_id], protocol, metadata[:log_policy])
    # Unique within a VM even for pipelined queries at the same instant.
    id = System.unique_integer([:positive])

    sampled =
      policy.sample_ppm == 1_000_000 or
        (policy.sample_ppm > 0 and :erlang.phash2(id, 1_000_000) < policy.sample_ppm)

    # Snapshot the pseudonym at request admission. Never attach a later
    # occupant to an in-flight response or reveal it in unsampled events.
    lease =
      if sampled and policy.reveal_clients do
        Identities.lookup(context[:audit_table], ip, System.system_time(:millisecond))
      end

    %{
      dhcp_client: lease,
      started: started,
      request_id: "#{System.system_time(:microsecond)}-#{id}",
      counters: :atomics.new(2, []),
      metadata: metadata,
      policy:
        if(sampled, do: policy, else: %{policy | reveal_clients: false, reveal_names: false}),
      protocol: protocol,
      sampled: sampled,
      client: ip,
      proxy: opts[:proxy_peer],
      query: %{},
      response: %{}
    }
  end

  def query(trace, message, question, decision, view_id) do
    EventLog.count(:queries)
    unless trace.sampled, do: EventLog.count(:sampled_out)

    query = %{
      qname: question.name.value,
      qtype: :binary.decode_unsigned(question.type.value),
      qclass: :binary.decode_unsigned(question.class.value),
      rd: message.header.rd,
      policy: decision,
      view_id: view_id
    }

    trace = %{trace | query: query}

    if trace.sampled and :query in trace.policy.categories do
      record(trace, :query, :query, :info, query_fields(trace))
    end

    trace
  end

  # Raw addresses and names stay in this handler until a record is selected.
  defp query_fields(trace) do
    fields =
      Map.merge(trace.query, %{
        qname: LogPolicy.name(trace.query.qname, trace.policy),
        client_ip: LogPolicy.client(trace.client, trace.policy),
        proxy_peer: LogPolicy.client(trace.proxy, trace.policy)
      })

    if trace[:dhcp_client], do: Map.put(fields, :dhcp_client, trace.dhcp_client), else: fields
  end

  def step(nil, _, _, _), do: :ok

  def step(trace, category, event, fields) do
    if event == :attempt do
      :atomics.add(trace.counters, @attempts, 1)
      EventLog.count({:upstream_attempts, category})
    end

    detail = trace.sampled and trace.policy.details
    anomaly = event in [:failure, :retry, :root_fallback] or not is_nil(fields[:reason])

    cond do
      category not in trace.policy.categories ->
        :ok

      detail ->
        level = if anomaly, do: :warning, else: :info
        record(trace, category, event, level, step_fields(trace, fields, true))

      anomaly ->
        limited({category, event}, fn n ->
          data = Map.put(step_fields(trace, fields, false), :suppressed, n)
          record(trace, category, event, :warning, data)
        end)

      true ->
        :ok
    end
  end

  defp step_fields(trace, fields, detail) do
    data =
      fields
      |> Map.take(@step_fields)
      |> Map.put(:view_id, trace.query[:view_id])
      |> Map.put(:details, detail)
      |> names(fields, trace.policy)

    if fields[:upstream],
      do: Map.put(data, :upstream, LogPolicy.address(fields.upstream)),
      else: data
  end

  # Resolution has completed, but the local write result is still unknown.
  def response(trace, summary), do: %{trace | response: summary}

  defp response_fields(trace) do
    fields =
      Map.take(trace.response, [
        :aa,
        :ra,
        :tc,
        :qdcount,
        :ancount,
        :nscount,
        :arcount,
        :rcode,
        :bytes,
        :reason,
        :path,
        :cache
      ])

    names(fields, trace.response, trace.policy)
  end

  def finish(nil, _), do: :ok

  def finish(trace, send_result) do
    YellowDog.Worker.FlowAudit.Evidence.finish(trace, send_result)
    elapsed = System.monotonic_time(:microsecond) - trace.started
    code = trace.response[:rcode]
    bucket = Enum.find(@duration_bounds, :infinity, &(elapsed <= &1))

    EventLog.count({:duration_us, bucket})
    EventLog.count({:rcode, code})
    EventLog.count({:delivery, send_result})
    if trace.response[:cache] == :hit, do: EventLog.count(:cache_hits)

    failed = code not in [0, 3] or send_result in [:send_failed, :no_reply]
    slow = elapsed >= trace.policy.slow_ms * 1000

    cond do
      :response not in trace.policy.categories ->
        :ok

      trace.sampled ->
        level = if failed or slow, do: :warning, else: :info
        fields = delivery_fields(trace, elapsed, slow, send_result)
        record(trace, :response, :response, level, fields)

      failed or slow ->
        limited({:response, trace.protocol, if(failed, do: :failure, else: :slow)}, fn n ->
          fields = delivery_fields(trace, elapsed, slow, send_result)
          record(trace, :response, :summary, :warning, Map.put(fields, :suppressed, n))
        end)

      true ->
        :ok
    end
  end

  defp delivery_fields(trace, elapsed, slow, send_result) do
    query_fields(trace)
    |> Map.merge(response_fields(trace))
    |> Map.merge(%{
      duration_us: elapsed,
      slow: slow,
      send_result: send_result,
      upstream_attempts: :atomics.get(trace.counters, @attempts),
      details: trace.sampled and trace.policy.details
    })
  end

  def internal_error(trace) do
    EventLog.count(:internal_errors)

    if :general in trace.policy.categories do
      limited({:general, :internal_error}, fn n ->
        record(trace, :general, :internal_error, :error, %{suppressed: n})
      end)
    end
  end

  # HTTP and framing errors can occur before a query snapshot exists. The
  # adapter owns one small table, shared across its listeners and sessions.
  # Never queue a GenServer call just to attribute rejected traffic.
  def listener(context) do
    ref = %{pid: self(), identity: :ets.new(__MODULE__, [:protected, read_concurrency: true])}
    update_listener(ref, context)
    ref
  end

  def update_listener(ref, context) do
    :ets.insert(ref.identity, {:metadata, context.log_metadata})
  end

  def reject(%{identity: table}, protocol, reason) do
    reject(%{log_metadata: listener_metadata(table)}, protocol, reason)
  end

  def reject(context, protocol, reason) do
    EventLog.count({:rejected, protocol, reason})
    general(context[:log_metadata], :rejected, %{protocol: protocol, reason: reason})
  end

  defp listener_metadata(table) do
    :ets.lookup_element(table, :metadata, 2)
  rescue
    ArgumentError -> nil
  end

  def general(metadata, event, fields \\ %{}) do
    policy = LogPolicy.current(metadata[:service_id], fields[:protocol], metadata[:log_policy])

    if :general in policy.categories do
      data = Map.take(fields, @general_fields)
      fields = Map.merge(metadata(metadata), data)

      if data[:reason] do
        limited({:general, event, data[:protocol], data.reason}, fn n ->
          emit(Map.put(fields, :suppressed, n), :general, event, :warning)
        end)
      else
        emit(fields, :general, event, :info)
      end
    end

    :ok
  end

  defp metadata(nil), do: @metadata
  defp metadata(map), do: Map.merge(@metadata, Map.take(map, Map.keys(@metadata)))

  defp names(data, fields, policy) do
    Enum.reduce([:qname, :zone, :authoritative_zone, :forward_zone], data, fn key, acc ->
      case Map.fetch(fields, key) do
        {:ok, value} -> Map.put(acc, key, LogPolicy.name(value, policy))
        :error -> acc
      end
    end)
  end

  defp limited(key, fun) do
    case EventLog.admit(key, 10) do
      {:ok, suppressed} -> fun.(suppressed)
      false -> EventLog.count(:rate_limited)
    end
  end

  defp record(trace, category, event, level, fields) do
    metadata(trace.metadata)
    |> Map.merge(fields)
    |> Map.merge(%{
      request_id: trace.request_id,
      sequence: :atomics.add_get(trace.counters, @sequence, 1),
      protocol: trace.protocol,
      sampled: trace.sampled
    })
    |> emit(category, event, level)
  end

  defp emit(fields, category, event, level) do
    EventLog.emit(
      Map.merge(fields, %{
        schema_version: 1,
        timestamp: DateTime.to_iso8601(DateTime.utc_now()),
        category: category,
        event: event,
        level: level
      })
    )
  end
end
