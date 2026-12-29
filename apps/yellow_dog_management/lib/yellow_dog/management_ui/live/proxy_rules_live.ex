defmodule YellowDog.ManagementUI.ProxyRulesLive do
  use YellowDog.ManagementUI, :live_view

  alias YellowDog.Management.ProxyRules, as: Feature
  alias YellowDog.ManagementUI.ProxyRulesTelemetryBridge
  alias YellowDog.ProxyRules

  @diagnostic_sample_limit 2
  @local_error_limit 101
  @artifact_paths [
    {:proxy, "Proxy", :raw, "Raw", "proxy-list", "raw"},
    {:proxy, "Proxy", :squid, "Squid", "proxy-list", "squid"},
    {:proxy, "Proxy", :clash, "Clash", "proxy-list", "clash"},
    {:direct, "Direct", :raw, "Raw", "direct-list", "raw"},
    {:direct, "Direct", :squid, "Squid", "direct-list", "squid"},
    {:direct, "Direct", :clash, "Clash", "direct-list", "clash"}
  ]
  @source_defaults [
    {:remote_gfwlist, "remote-gfwlist", "Remote GFWList", "gfwlist", "GFWList"},
    {:local_proxy, "local-proxy-list", "Local proxy list", "local-proxy", "Local proxy"},
    {:local_direct, "local-direct-list", "Local direct list", "local-direct", "Local direct"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if Feature.enabled?() do
      mount_dashboard(socket)
    else
      {:ok, redirect(socket, to: ~p"/management")}
    end
  end

  defp mount_dashboard(socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(YellowDog.ManagementUI.PubSub, ProxyRulesTelemetryBridge.topic())
    end

    {:ok,
     assign(socket,
       page_title: "Proxy Rules",
       state: load_state(ProxyRules.metadata()),
       local_proxy_form: to_form(%{"domains" => ""}, as: :local_proxy),
       local_proxy_errors: [],
       local_direct_form: to_form(%{"domains" => ""}, as: :local_direct),
       local_direct_errors: []
     )}
  end

  @impl true
  def handle_event(event, params, socket) do
    if Feature.enabled?() do
      dispatch(event, params, socket)
    else
      {:noreply, redirect(socket, to: ~p"/management")}
    end
  end

  defp dispatch("refresh", _params, socket) do
    case ProxyRules.refresh() do
      {:ok, :accepted} ->
        {:noreply, assign(socket, state: %{socket.assigns.state | status: :refreshing})}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, refresh_error(reason))}
    end
  end

  defp dispatch(
         "add_local_proxy",
         %{"local_proxy" => %{"domains" => domains}},
         socket
       )
       when is_binary(domains) do
    handle_local_submission(socket, :proxy, domains)
  end

  defp dispatch("add_local_proxy", _params, socket) do
    invalid_local_submission(socket, :proxy)
  end

  defp dispatch(
         "add_local_direct",
         %{"local_direct" => %{"domains" => domains}},
         socket
       )
       when is_binary(domains) do
    handle_local_submission(socket, :direct, domains)
  end

  defp dispatch("add_local_direct", _params, socket) do
    invalid_local_submission(socket, :direct)
  end

  defp handle_local_submission(socket, target, domains) do
    case add_local_domains(target, domains) do
      {:ok, result} ->
        socket =
          socket
          |> assign(%{
            local_form_key(target) => to_form(%{"domains" => ""}, as: local_form_name(target)),
            local_errors_key(target) => []
          })
          |> put_flash(:info, add_result_message(result))
          |> push_event("proxy-rules:source-changed", %{source: local_source_name(target)})

        {:noreply, socket}

      {:error, {:invalid_batch, errors}} ->
        {:noreply,
         assign(socket, %{
           local_form_key(target) =>
             to_form(%{"domains" => domains}, as: local_form_name(target)),
           local_errors_key(target) => Enum.take(errors, @local_error_limit)
         })}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(%{
           local_form_key(target) =>
             to_form(%{"domains" => domains}, as: local_form_name(target)),
           local_errors_key(target) => []
         })
         |> put_flash(:error, add_error_message(target, reason))}
    end
  end

  defp invalid_local_submission(socket, target) do
    {:noreply,
     socket
     |> assign(local_errors_key(target), [])
     |> put_flash(:error, "The domain submission is invalid. Enter one domain per line.")}
  end

  defp add_local_domains(:proxy, domains), do: ProxyRules.add_local_proxy_domains(domains)
  defp add_local_domains(:direct, domains), do: ProxyRules.add_local_direct_domains(domains)
  defp local_form_key(:proxy), do: :local_proxy_form
  defp local_form_key(:direct), do: :local_direct_form
  defp local_errors_key(:proxy), do: :local_proxy_errors
  defp local_errors_key(:direct), do: :local_direct_errors
  defp local_form_name(:proxy), do: :local_proxy
  defp local_form_name(:direct), do: :local_direct
  defp local_source_name(:proxy), do: "local-proxy"
  defp local_source_name(:direct), do: "local-direct"

  @impl true
  def handle_info({:proxy_rules_status_changed, _measurements, _metadata}, socket) do
    if Feature.enabled?() do
      {:noreply, assign(socket, state: load_state(ProxyRules.metadata()))}
    else
      {:noreply, redirect(socket, to: ~p"/management")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app caller={@caller} flash={@flash} current_path={@current_path}>
      <div id="proxy-rules-dashboard" class="max-w-7xl space-y-8">
        <header class="flex flex-col gap-4 md:flex-row md:justify-between">
          <div class="space-y-2">
            <div class="flex items-center gap-3">
              <h1 class="text-3xl font-bold">Proxy Rules</h1>
              <.dm_badge
                id="proxy-rules-status"
                variant={status_variant(@state.status)}
                soft
              >
                {status_label(@state.status)}
              </.dm_badge>
            </div>
            <p id="proxy-rules-summary" class="text-on-surface-variant">
              {status_summary(@state.status)}
            </p>
            <p
              :if={@state.failure}
              id="proxy-rules-last-failure"
              class="text-sm text-error"
            >
              Latest failure: {failure_label(@state.failure)}
            </p>
          </div>

          <div class="space-y-2">
            <.dm_btn
              id="proxy-rules-refresh"
              variant="outline"
              disabled={!refresh_enabled?(@state)}
              phx-click={refresh_enabled?(@state) && "refresh"}
              aria-disabled={to_string(!refresh_enabled?(@state))}
              aria-describedby="proxy-rules-refresh-help"
            >
              <.dm_icon name="ui:refresh" class="h-4 w-4" /> Refresh remote source
            </.dm_btn>
            <p id="proxy-rules-refresh-help" class="text-sm text-on-surface-variant">
              {refresh_help(@state)}
            </p>
          </div>
        </header>

        <section class="grid gap-4 sm:grid-cols-2 xl:grid-cols-4" aria-label="Summary">
          <.dm_card id="proxy-rules-generation" variant="bordered">
            <:title>Generation</:title>
            <p>{display_value(@state.generation)}</p>
          </.dm_card>
          <.dm_card id="proxy-rules-compiled-at" variant="bordered">
            <:title>Compiled at</:title>
            <p>{display_datetime(@state.compiled_at)}</p>
          </.dm_card>
          <.dm_card id="proxy-rules-proxy-count" variant="bordered">
            <:title>Proxy rules</:title>
            <p>{display_value(@state.proxy_count)}</p>
          </.dm_card>
          <.dm_card id="proxy-rules-direct-count" variant="bordered">
            <:title>Direct rules</:title>
            <p>{display_value(@state.direct_count)}</p>
          </.dm_card>
        </section>

        <section class="space-y-4" aria-labelledby="proxy-rules-sources-heading">
          <h2 id="proxy-rules-sources-heading" class="text-2xl font-semibold">Sources</h2>
          <div class="grid gap-4 lg:grid-cols-3">
            <.dm_card
              :for={source <- @state.sources}
              id={"proxy-rules-source-#{source.id}"}
              variant="bordered"
              body_class="space-y-3"
            >
              <:title>{source.label}</:title>
              <.dm_badge variant={source_variant(source.availability)} soft>
                {source_label(source.availability)}
              </.dm_badge>
              <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
                <dt class="text-on-surface-variant">Version</dt>
                <dd class="min-w-0 truncate font-mono" title={source.version}>
                  {short_hash(source.version)}
                </dd>
                <dt class="text-on-surface-variant">Observed</dt>
                <dd>{display_datetime(source.observed_at)}</dd>
                <dt class="text-on-surface-variant">Last success</dt>
                <dd>{display_datetime(source.last_success_at)}</dd>
                <dt :if={source.etag} class="text-on-surface-variant">ETag</dt>
                <dd :if={source.etag} class="min-w-0 truncate font-mono" title={source.etag}>
                  {short_etag(source.etag)}
                </dd>
                <dt :if={source.last_modified} class="text-on-surface-variant">Last modified</dt>
                <dd :if={source.last_modified}>{source.last_modified}</dd>
              </dl>
            </.dm_card>
          </div>
        </section>

        <div
          id="proxy-rules-local-source-controls"
          class="space-y-4"
        >
          <section
            id="proxy-rules-local-source-forms"
            class="grid gap-4 lg:grid-cols-2"
            aria-label="Local source controls"
          >
            <.local_source_form target="proxy" form={@local_proxy_form} errors={@local_proxy_errors} />
            <.local_source_form
              target="direct"
              form={@local_direct_form}
              errors={@local_direct_errors}
            />
          </section>

          <section id="proxy-rules-source-viewer-section" aria-label="Source viewer">
            <.dm_card
              id="proxy-rules-source-viewer-card"
              variant="bordered"
              body_class="space-y-4"
            >
              <:title>Source viewer</:title>
              <div
                id="proxy-rules-source-viewer"
                phx-hook="ProxyRulesSourceViewer"
                data-page-size="200"
                data-gfwlist-url={~p"/proxy-rules/sources/gfwlist"}
                data-local-proxy-url={~p"/proxy-rules/sources/local-proxy"}
                data-local-direct-url={~p"/proxy-rules/sources/local-direct"}
                class="space-y-4"
              >
                <div class="grid gap-3 sm:grid-cols-3" aria-label="Source selection">
                  <div
                    :for={source <- @state.sources}
                    class="rounded-lg border border-outline-variant bg-surface-container p-3 text-on-surface"
                  >
                    <.dm_btn
                      id={"proxy-rules-viewer-source-#{source.viewer_id}"}
                      variant={if source.key == :remote_gfwlist, do: "secondary", else: "outline"}
                      size="sm"
                      type="button"
                      data-source={source.viewer_id}
                      data-loaded="false"
                      data-version={source.version || ""}
                      aria-controls="proxy-rules-source-content"
                      aria-pressed={to_string(source.key == :remote_gfwlist)}
                    >
                      {source.viewer_label}
                    </.dm_btn>
                    <.dm_badge
                      id={"proxy-rules-viewer-#{source.viewer_id}-status"}
                      variant={source_variant(source.availability)}
                      soft
                    >
                      {source_label(source.availability)}
                    </.dm_badge>
                    <p
                      id={"proxy-rules-viewer-#{source.viewer_id}-metadata"}
                      class="mt-2 text-xs text-on-surface-variant"
                    >
                      {source_line_count(source)} · updated {display_datetime(source.updated_at)}
                    </p>
                  </div>
                </div>

                <div class="flex flex-wrap items-center gap-3">
                  <.dm_btn
                    id="proxy-rules-view-content"
                    variant="outline"
                    type="button"
                    aria-controls="proxy-rules-source-content"
                  >
                    View content
                  </.dm_btn>
                  <p
                    id="proxy-rules-viewer-loading"
                    role="status"
                    aria-live="polite"
                    class="text-sm text-on-surface-variant"
                  >
                  </p>
                  <p
                    id="proxy-rules-viewer-error"
                    role="alert"
                    aria-live="assertive"
                    class="text-sm text-error"
                  >
                  </p>
                </div>

                <pre
                  id="proxy-rules-source-content"
                  phx-update="ignore"
                  tabindex="0"
                  role="region"
                  aria-label="Proxy rule source content"
                  class={[
                    "h-96 overflow-auto whitespace-pre rounded-lg border border-outline-variant",
                    "bg-surface-container-low p-4 font-mono text-sm text-on-surface"
                  ]}
                ></pre>
              </div>
            </.dm_card>
          </section>
        </div>

        <section class="space-y-4" aria-labelledby="proxy-rules-artifacts-heading">
          <h2 id="proxy-rules-artifacts-heading" class="text-2xl font-semibold">Artifacts</h2>
          <div id="proxy-rules-artifacts">
            <.data_grid id="proxy-rules-artifacts-table" label="Artifacts" wide>
              <thead>
                <tr>
                  <th scope="col">List</th>
                  <th scope="col">Format</th>
                  <th scope="col">Size</th>
                  <th scope="col">ETag</th>
                  <th scope="col">Last modified</th>
                  <th scope="col">Download</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={artifact <- @state.artifacts}>
                  <td>{artifact.list_label}</td>
                  <td>{artifact.format_label}</td>
                  <td>
                    {if artifact.parameterized,
                      do: "Parameterized",
                      else: format_bytes(artifact.content_length)}
                  </td>
                  <td>
                    <span :if={artifact.parameterized}>Parameterized</span>
                    <span :if={!artifact.parameterized} class="font-mono" title={artifact.etag}>
                      {short_etag(artifact.etag)}
                    </span>
                  </td>
                  <td>{display_datetime(artifact.last_modified)}</td>
                  <td>
                    <a
                      href={artifact.url}
                      class="link"
                      aria-label={"Download #{artifact.list_label} #{artifact.format_label}"}
                    >
                      Download
                    </a>
                  </td>
                </tr>
              </tbody>
              <:empty :if={@state.artifacts == []}>
                <p id="proxy-rules-artifacts-empty">No artifacts have been published.</p>
              </:empty>
            </.data_grid>
          </div>
        </section>

        <section class="space-y-4" aria-labelledby="proxy-rules-diagnostics-heading">
          <h2 id="proxy-rules-diagnostics-heading" class="text-2xl font-semibold">
            Diagnostics
          </h2>
          <div id="proxy-rules-diagnostics" class="grid gap-4 sm:grid-cols-2 xl:grid-cols-5">
            <.dm_card
              :for={diagnostic <- @state.diagnostic_counts}
              id={"proxy-rules-diagnostic-#{diagnostic.id}"}
              variant="bordered"
            >
              <:title>{diagnostic.label}</:title>
              <p>{display_value(diagnostic.value)}</p>
            </.dm_card>
          </div>
          <ul
            :if={@state.diagnostic_samples != []}
            id="proxy-rules-diagnostic-samples"
            class="space-y-2 text-sm"
          >
            <li
              :for={sample <- @state.diagnostic_samples}
              class="rounded border border-outline-variant p-3"
            >
              <span class="font-medium">
                {atom_label(sample.kind)} · {atom_label(sample.source)}
              </span>
              <span class="text-on-surface-variant">
                · {atom_label(sample.reason)} · {display_value(sample.location)}
              </span>
              <code :if={sample.sample} class="mt-1 block break-all">{sample.sample}</code>
            </li>
          </ul>
          <p
            :if={@state.diagnostic_samples == []}
            id="proxy-rules-diagnostic-sample-empty"
            class="text-sm text-on-surface-variant"
          >
            No diagnostic entries are available.
          </p>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :target, :string, required: true, values: ~w(proxy direct)
  attr :form, Phoenix.HTML.Form, required: true
  attr :errors, :list, required: true

  defp local_source_form(assigns) do
    ~H"""
    <.dm_card
      id={"proxy-rules-local-#{@target}-card"}
      variant="bordered"
      body_class="space-y-4"
    >
      <:title>Add Local {String.capitalize(@target)}</:title>
      <p class="text-sm text-on-surface-variant">
        Add domains to the Local {@target} source. The whole batch is rejected if any line is
        invalid.
      </p>

      <.dm_form
        for={@form}
        id={"proxy-rules-add-local-#{@target}"}
        class="space-y-3"
        phx-submit={"add_local_#{@target}"}
      >
        <.dm_textarea
          field={@form[:domains]}
          id={"proxy-rules-local-#{@target}-domains"}
          name={@form[:domains].name}
          label="One domain per line"
          rows={8}
          placeholder="example.com\nsubdomain.example.net"
          aria-describedby={"proxy-rules-local-#{@target}-help proxy-rules-local-#{@target}-errors"}
          aria-invalid={to_string(@errors != [])}
        />
        <p id={"proxy-rules-local-#{@target}-help"} class="text-sm text-on-surface-variant">
          Enter one domain per line. One leading <code>.</code> or <code>*.</code> prefix is
          accepted and removed. URLs, other wildcard forms, IP addresses, CIDRs, and comments
          are not accepted.
        </p>
        <ul
          id={"proxy-rules-local-#{@target}-errors"}
          role={@errors != [] && "alert"}
          aria-live="polite"
          class="space-y-1 text-sm text-error"
        >
          <li :for={error <- @errors}>
            Line {display_value(error.line)}: {local_domain_error_label(error.reason)}
          </li>
        </ul>
        <:actions>
          <.dm_btn id={"proxy-rules-add-local-#{@target}-submit"} variant="primary" type="submit">
            Add {@target} domains
          </.dm_btn>
        </:actions>
      </.dm_form>
    </.dm_card>
    """
  end

  defp load_state({:ok, metadata}) do
    statistics = Map.get(metadata, :statistics, %{})
    source_statistics = Map.get(statistics, :sources, %{})
    sources = source_rows(Map.get(metadata, :sources, %{}))

    %{
      status: Map.get(metadata, :readiness, :not_ready),
      refresh_available: Map.has_key?(metadata, :sources),
      generation: Map.get(metadata, :generation),
      compiled_at: Map.get(metadata, :compiled_at),
      proxy_count: Map.get(statistics, :proxy_rule_count),
      direct_count: Map.get(statistics, :direct_rule_count),
      sources: sources,
      artifacts:
        artifact_rows(
          Map.get(metadata, :rendered_outputs, %{}),
          Map.get(metadata, :compiled_at)
        ),
      diagnostic_counts: diagnostic_counts(statistics, source_statistics),
      diagnostic_samples:
        metadata |> Map.get(:diagnostics, []) |> Enum.take(@diagnostic_sample_limit),
      failure: Map.get(metadata, :operational_status) || Map.get(metadata, :last_error)
    }
  end

  defp load_state({:error, :not_available}) do
    load_state({:ok, %{readiness: :not_ready}})
  end

  defp source_rows(sources) do
    Enum.map(@source_defaults, fn {key, id, label, viewer_id, viewer_label} ->
      source = Map.get(sources, key, %{})

      %{
        key: key,
        viewer_id: viewer_id,
        viewer_label: viewer_label,
        id: id,
        label: label,
        availability: Map.get(source, :availability, :missing),
        version: Map.get(source, :version),
        line_count: Map.get(source, :line_count, 0),
        observed_at: Map.get(source, :observed_at),
        last_success_at: Map.get(source, :last_success_at),
        updated_at:
          Map.get(source, :fetched_at) || Map.get(source, :last_success_at) ||
            Map.get(source, :observed_at),
        etag: Map.get(source, :etag),
        last_modified: Map.get(source, :last_modified)
      }
    end)
  end

  defp artifact_rows(outputs, compiled_at) do
    base_url = Feature.public_url()

    fixed_rows =
      Enum.flat_map(@artifact_paths, fn
        {list, list_label, format, format_label, list_path, format_path} ->
          case get_in(outputs, [list, format]) do
            output when is_map(output) ->
              [
                %{
                  list_label: list_label,
                  format_label: format_label,
                  content_length: Map.get(output, :content_length),
                  etag: Map.get(output, :etag),
                  last_modified: Map.get(output, :last_modified),
                  parameterized: false,
                  url: "#{base_url}/api/proxy-rules/#{list_path}/#{format_path}"
                }
              ]

            _missing ->
              []
          end
      end)

    if fixed_rows == [] do
      []
    else
      fixed_rows ++ parameterized_artifact_rows(base_url, compiled_at)
    end
  end

  defp parameterized_artifact_rows(base_url, compiled_at) do
    [
      %{
        list_label: "Proxy + Direct",
        format_label: "Switchy result",
        content_length: nil,
        etag: nil,
        last_modified: compiled_at,
        parameterized: true,
        url:
          "#{base_url}/rules/zeroomega/switchy?" <>
            "mode=result&match_profile=squid&default_profile=direct"
      },
      %{
        list_label: "Proxy + Direct",
        format_label: "PAC",
        content_length: nil,
        etag: nil,
        last_modified: compiled_at,
        parameterized: true,
        url: "#{base_url}/rules/zeroomega/pac?proxy=10.100.0.1:3128"
      }
    ]
  end

  defp add_result_message(result) do
    added_count = Map.get(result, :added_count, 0)
    duplicate_count = Map.get(result, :duplicate_count, 0)

    add_count_message(added_count)
    |> append_duplicate_message(duplicate_count)
    |> append_durability_warning(Map.get(result, :durability))
    |> append_reconciliation_warning(Map.get(result, :reconciliation))
  end

  defp add_count_message(0), do: "No domains were added."
  defp add_count_message(1), do: "Added 1 domain."
  defp add_count_message(count), do: "Added #{count} domains."

  defp append_duplicate_message(message, 0), do: message

  defp append_duplicate_message(message, 1),
    do: message <> " The batch ignored 1 duplicate."

  defp append_duplicate_message(message, count),
    do: message <> " The batch ignored #{count} duplicates."

  defp append_durability_warning(message, :unknown),
    do: message <> " The source was saved, but durable storage confirmation is unknown."

  defp append_durability_warning(message, _durability), do: message

  defp append_reconciliation_warning(message, {:error, _reason}),
    do:
      message <>
        " The source was saved, but the viewer may be stale because reconciliation failed."

  defp append_reconciliation_warning(message, _reconciliation), do: message

  defp add_error_message(_target, :empty_batch), do: "Enter at least one domain."

  defp add_error_message(_target, :body_too_large),
    do: "The submitted domains exceed the 8 MiB limit."

  defp add_error_message(_target, :too_many_domains),
    do: "Submit at most 10,000 distinct domains at a time."

  defp add_error_message(target, :not_available),
    do: "#{local_target_label(target)} source is not available right now."

  defp add_error_message(_target, :outcome_unknown),
    do: "The request timed out and its outcome is unknown. Check the source before retrying."

  defp add_error_message(target, :permission_denied),
    do: "#{local_target_label(target)} source could not be written: permission denied."

  defp add_error_message(target, reason)
       when reason in [
              :open_failed,
              :write_failed,
              :sync_failed,
              :close_failed,
              :mode_failed,
              :rename_failed,
              :invalid_target,
              :target_probe_failed
            ],
       do:
         "#{local_target_label(target)} source could not be written. The existing source was left unchanged."

  defp add_error_message(target, _reason),
    do: "#{local_target_label(target)} domains could not be added."

  defp local_target_label(:proxy), do: "Local proxy"
  defp local_target_label(:direct), do: "Local direct"

  defp local_domain_error_label(:leading_dot_not_allowed),
    do: "Only one optional leading dot is allowed"

  defp local_domain_error_label(:trailing_dot_not_allowed),
    do: "Trailing dots are not allowed"

  defp local_domain_error_label(:comment_not_allowed), do: "Comments are not allowed"
  defp local_domain_error_label(:url_not_allowed), do: "URLs are not allowed"
  defp local_domain_error_label(:path_not_allowed), do: "Paths and CIDRs are not allowed"

  defp local_domain_error_label(:wildcard_not_allowed),
    do: "Only a leading *. wildcard prefix is allowed"

  defp local_domain_error_label(:invalid_utf8), do: "The domain is not valid UTF-8"

  defp local_domain_error_label(:too_many_errors),
    do: "Additional invalid lines were omitted"

  defp local_domain_error_label(:ip_literal), do: "IP addresses are not allowed"
  defp local_domain_error_label(:domain_too_long), do: "The domain is too long"
  defp local_domain_error_label(:empty_label), do: "Domain labels cannot be empty"
  defp local_domain_error_label(:label_too_long), do: "A domain label is too long"
  defp local_domain_error_label(:invalid_idna), do: "The international domain is invalid"
  defp local_domain_error_label(:invalid_label), do: "The domain contains an invalid label"
  defp local_domain_error_label(_reason), do: "The domain is invalid"

  defp source_line_count(%{line_count: 1}), do: "1 line"
  defp source_line_count(%{line_count: count}) when is_integer(count), do: "#{count} lines"
  defp source_line_count(_source), do: "0 lines"

  defp diagnostic_counts(statistics, source_statistics) do
    [
      %{id: "invalid", label: "Invalid", value: sum_source_stat(source_statistics, :invalid)},
      %{
        id: "unsupported",
        label: "Unsupported",
        value: sum_source_stat(source_statistics, :unsupported)
      },
      %{id: "duplicate", label: "Duplicate", value: Map.get(statistics, :duplicate_count)},
      %{id: "collapsed", label: "Collapsed", value: Map.get(statistics, :collapsed_count)},
      %{id: "conflict", label: "Conflict", value: Map.get(statistics, :conflict_count)}
    ]
  end

  defp sum_source_stat(source_statistics, _key) when map_size(source_statistics) == 0, do: nil

  defp sum_source_stat(source_statistics, key) do
    Enum.reduce([:gfwlist, :local_proxy, :local_direct], 0, fn source, total ->
      total + (get_in(source_statistics, [source, key]) || 0)
    end)
  end

  defp refresh_enabled?(state),
    do: state.refresh_available and state.status != :refreshing

  defp status_label(:not_ready), do: "Not ready"
  defp status_label(:refreshing), do: "Refreshing"
  defp status_label(:ready), do: "Ready"
  defp status_label(:stale), do: "Stale"
  defp status_label(_status), do: "Not ready"

  defp status_variant(:ready), do: "success"
  defp status_variant(:refreshing), do: "info"
  defp status_variant(:stale), do: "warning"
  defp status_variant(_status), do: "warning"

  defp status_summary(:not_ready),
    do: "No artifact has been published. Source and compilation details may still be available."

  defp status_summary(:refreshing),
    do:
      "A source refresh or compilation is in progress. Published artifacts, if any, remain available."

  defp status_summary(:ready), do: "The latest successful generation is ready for download."

  defp status_summary(:stale),
    do: "The last successful generation remains available while a source or operation is stale."

  defp status_summary(_status), do: status_summary(:not_ready)

  defp refresh_help(%{refresh_available: false}),
    do: "Remote source service is not available."

  defp refresh_help(%{status: :refreshing}), do: "A refresh is already in progress."
  defp refresh_help(_state), do: "Fetch the remote source and compile a new generation."

  defp source_label(:ready), do: "Ready"
  defp source_label(:stale), do: "Stale"
  defp source_label(:missing), do: "Missing"
  defp source_label(_availability), do: "Missing"

  defp source_variant(:ready), do: "success"
  defp source_variant(:stale), do: "warning"
  defp source_variant(_availability), do: "ghost"

  defp refresh_error(:not_available), do: "Refresh is not available right now."
  defp refresh_error(_reason), do: "Refresh could not be started."

  defp failure_label(%{kind: kind, reason: reason}),
    do: "#{atom_label(kind)}: #{atom_label(reason)}"

  defp failure_label(_failure), do: "Operation failed"

  defp display_value(nil), do: "Not available"
  defp display_value(:system), do: "System"
  defp display_value(value), do: to_string(value)

  defp display_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%SZ")

  defp display_datetime(_value), do: "Not available"

  defp short_hash(nil), do: "Not available"
  defp short_hash(value) when is_binary(value), do: String.slice(value, 0, 12)

  defp short_etag(nil), do: "Not available"
  defp short_etag(value) when is_binary(value), do: String.slice(value, 0, 20)

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 0, do: "#{bytes} B"
  defp format_bytes(_bytes), do: "Not available"

  defp atom_label(value) when is_atom(value) do
    value
    |> Atom.to_string()
    |> String.replace("_", " ")
  end

  defp atom_label(_value), do: "unknown"
end
