defmodule YellowDog.ManagementUI.DnsSettings do
  @moduledoc false
  use YellowDog.ManagementUI, :html

  alias YellowDog.ConfigSpec

  @transports [
    {"udp", "UDP", 53},
    {"tcp", "TCP", 53},
    {"dot", "DoT", 853},
    {"doq", "DoQ", 853},
    {"doh", "DoH", 443}
  ]
  @modes [
    {"All IP addresses", "all"},
    {"All IPv4", "all_ipv4"},
    {"All IPv6", "all_ipv6"},
    {"Specific IP addresses", "specific"}
  ]
  @policy_fields ~w(recursion allow_query forward_zones views logging)

  def form_params(service) do
    config = (service && service["config"]) || %{}
    listen = config["listen"] || legacy_scope(config["listen_address"])

    transports =
      Map.new(@transports, fn {protocol, _name, port} ->
        transport = get_in(config, ["transports", protocol]) || %{}
        legacy_port = if protocol in ~w(udp tcp), do: config["port"], else: nil

        params =
          scope_params(transport["listen"], "inherit")
          |> Map.merge(%{
            "enabled" => to_string(Map.get(transport, "enabled", protocol in ~w(udp tcp))),
            "port" => to_string(transport["port"] || legacy_port || port)
          })
          |> Map.merge(security_params(transport))

        {protocol, params}
      end)

    Map.merge(scope_params(listen, "all"), %{
      "desired_state" => (service && service["desired_state"]) || "running",
      "transports" => transports,
      "logging" => logging_params(config["logging"])
    })
  end

  defp logging_params(logging) do
    policy = Map.merge(ConfigSpec.dns_logging_defaults(), logging || %{})

    %{
      "categories" => policy["categories"],
      "sample_ppm" => to_string(policy["sample_ppm"]),
      "slow_ms" => to_string(policy["slow_ms"])
    }
  end

  defp security_params(%{"reverse_proxy" => %{"trusted_cidrs" => cidrs}}),
    do: %{"tls_termination" => "reverse_proxy", "trusted_cidrs" => Enum.join(cidrs, "\n")}

  defp security_params(transport), do: %{"certificate_id" => transport["certificate_id"] || ""}

  def config(params, previous, previous_state \\ nil) do
    with {:ok, listeners} <- listener_config(params),
         {:ok, config} <- update_logging(previous, params["logging"]) do
      # A logging-only edit must not migrate a legacy listener to another adapter.
      if previous != %{} and previous_state in [nil, params["desired_state"]] and
           listener_config(form_params(%{"config" => previous})) == {:ok, listeners} do
        {:ok, config}
      else
        {:ok, Map.merge(Map.take(config, @policy_fields), listeners)}
      end
    end
  end

  defp update_logging(config, nil), do: {:ok, config}

  defp update_logging(config, %{"sample_ppm" => sample, "slow_ms" => slow} = params)
       when is_binary(sample) and is_binary(slow) do
    with {sample, ""} <- Integer.parse(sample),
         {slow, ""} <- Integer.parse(slow),
         categories when is_list(categories) <- Map.get(params, "categories", []) do
      previous = Map.merge(ConfigSpec.dns_logging_defaults(), config["logging"] || %{})

      # Browsers submit checkboxes in document order, regardless of the saved order.
      categories =
        if Enum.sort(categories) == Enum.sort(previous["categories"]),
          do: previous["categories"],
          else: categories

      policy = %{
        previous
        | "categories" => categories,
          "sample_ppm" => sample,
          "slow_ms" => slow
      }

      # Only the stored diagnostic window is trusted. Form edits cannot extend it.
      policy =
        if params["remove_diagnostics"] == "true",
          do: Map.delete(policy, "diagnostics"),
          else: policy

      {:ok, if(policy == previous, do: config, else: Map.put(config, "logging", policy))}
    else
      :error -> {:error, "DNS log sampling and slow query threshold must be integers"}
      _ -> {:error, "Invalid DNS log settings"}
    end
  end

  defp update_logging(_, _), do: {:error, "Invalid DNS log settings"}

  defp listener_config(params) do
    submitted = if is_map(params["transports"]), do: params["transports"], else: %{}

    transports =
      Enum.reduce_while(@transports, {:ok, %{}}, fn {protocol, label, _}, {:ok, acc} ->
        case transport(submitted[protocol]) do
          {:ok, value} -> {:cont, {:ok, Map.put(acc, protocol, value)}}
          :error -> {:halt, {:error, "#{label} port must be an integer"}}
        end
      end)

    with {:ok, transports} <- transports do
      {:ok, %{"listen" => scope(params), "transports" => transports}}
    end
  end

  def listener_label(%{"listen" => %{"mode" => "specific", "addresses" => addresses}}),
    do: Enum.join(addresses, ", ")

  def listener_label(%{"listen" => %{"mode" => mode}}),
    do: Enum.find_value(@modes, "", fn {label, key} -> if key == mode, do: label end)

  def listener_label(%{"listen_address" => ip, "port" => port}), do: "#{ip}:#{port}"

  def listener_summary(%{"listen" => listen, "transports" => transports}) do
    entries =
      for {protocol, label, _} <- @transports,
          %{"enabled" => true, "port" => port} = options <- [transports[protocol]] do
        address = listener_label(%{"listen" => options["listen"] || listen})

        case options["reverse_proxy"] do
          %{"trusted_cidrs" => cidrs} ->
            "#{label} (reverse proxy) #{address}, port #{port}, trusted proxies #{Enum.join(cidrs, ", ")}"

          nil ->
            "#{label} #{address}, port #{port}"
        end
      end

    if entries == [], do: "No enabled protocols", else: Enum.join(entries, " · ")
  end

  def listener_summary(config), do: listener_label(config)

  def logging_summary(nil), do: "Default DNS logging"

  def logging_summary(policy) do
    policy = Map.merge(ConfigSpec.dns_logging_defaults(), policy)

    categories =
      if policy["categories"] == [], do: "off", else: Enum.join(policy["categories"], ", ")

    [
      "DNS logs #{categories}",
      "#{policy["sample_ppm"]} ppm",
      "slow ≥ #{policy["slow_ms"]} ms",
      diagnostic_summary(policy["diagnostics"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp diagnostic_summary(nil), do: nil

  defp diagnostic_summary(window) do
    [
      "Diagnostics from #{utc(window["starts_at"])} to #{utc(window["expires_at"])}",
      "#{window["sample_ppm"] || 1_000_000} ppm",
      if(window["details"], do: "Detailed events"),
      if(window["reveal_names"], do: "Reveals query names"),
      if(window["reveal_clients"], do: "Reveals client addresses")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp utc(seconds), do: seconds |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp scope_params(nil, default), do: %{"mode" => default, "addresses" => ""}

  defp scope_params(scope, default) do
    %{
      "mode" => scope["mode"] || default,
      "addresses" => Enum.join(scope["addresses"] || [], "\n")
    }
  end

  defp legacy_scope("0.0.0.0"), do: %{"mode" => "all_ipv4"}
  defp legacy_scope(nil), do: nil
  defp legacy_scope(ip), do: %{"mode" => "specific", "addresses" => [ip]}

  defp scope(%{"mode" => "specific", "addresses" => text}) when is_binary(text) do
    %{"mode" => "specific", "addresses" => entries(text)}
  end

  defp scope(params), do: %{"mode" => params["mode"]}

  defp entries(text) when is_binary(text), do: String.split(text, ~r/[\s,]+/, trim: true)
  defp entries(_), do: []

  defp transport(%{"port" => port} = params) when is_binary(port) do
    with {port, ""} <- Integer.parse(port) do
      config = %{"port" => port, "enabled" => params["enabled"] == "true"}

      config =
        if params["mode"] == "inherit", do: config, else: Map.put(config, "listen", scope(params))

      {:ok, Map.merge(config, security_config(params))}
    else
      _ -> :error
    end
  end

  defp transport(_), do: :error

  defp security_config(%{"tls_termination" => "reverse_proxy"} = params),
    do: %{"reverse_proxy" => %{"trusted_cidrs" => entries(params["trusted_cidrs"])}}

  defp security_config(%{"certificate_id" => id}) when id not in [nil, ""],
    do: %{"certificate_id" => id}

  defp security_config(_), do: %{}

  attr :form, Phoenix.HTML.Form, required: true
  attr :intent, :string, required: true
  attr :certificates, :list, required: true
  attr :logging, :map, default: nil

  def editor(assigns) do
    assigns = assign(assigns, modes: @modes, protocols: @transports)

    ~H"""
    <.form
      for={@form}
      id="service-form"
      phx-submit="save_service"
      phx-change="validate_service"
      class="grid gap-4"
    >
      <input type="hidden" name="_submission" value={@intent} />
      <input type="hidden" name="service[desired_state]" value="stopped" />
      <label class="form-control">
        <span class="label">Enable DNS service</span>
        <input
          type="checkbox"
          class="checkbox"
          name="service[desired_state]"
          value="running"
          checked={@form[:desired_state].value == "running"}
        />
      </label>
      <.listening_scope
        name="service"
        label="Default listening IPs"
        params={@form.params}
        modes={@modes}
      />
      <fieldset
        :for={{protocol, label, _} <- @protocols}
        class="grid gap-4 border border-outline-variant rounded-lg p-4"
        id={"dns-#{protocol}-settings"}
      >
        <legend>{label}</legend>
        <% current = get_in(@form.params, ["transports", protocol]) || %{} %>
        <% name = "service[transports][#{protocol}]" %>
        <input type="hidden" name={"#{name}[enabled]"} value="false" />
        <label class="form-control">
          <span class="label">Enable {label}</span>
          <input
            type="checkbox"
            class="checkbox"
            name={"#{name}[enabled]"}
            value="true"
            checked={current["enabled"] == "true"}
          />
        </label>
        <label class="form-control">
          <span class="label">Port</span>
          <input
            type="number"
            class="input input-bordered"
            name={"#{name}[port]"}
            value={current["port"]}
            min="1"
            max="65535"
            required
          />
        </label>
        <.listening_scope
          name={name}
          label={"#{label} listening IPs"}
          params={current}
          modes={[{"Use default listening IPs", "inherit"} | @modes]}
        />
        <.dm_select
          :if={protocol == "doh"}
          id="dns-doh-tls-termination"
          name={"#{name}[tls_termination]"}
          label="TLS termination"
          options={[{"worker", "Worker (HTTPS)"}, {"reverse_proxy", "Reverse proxy (HTTP to Worker)"}]}
          value={current["tls_termination"] || "worker"}
        />
        <% proxy? = protocol == "doh" and current["tls_termination"] == "reverse_proxy" %>
        <.dm_textarea
          :if={proxy?}
          id="dns-doh-trusted-cidrs"
          name={"#{name}[trusted_cidrs]"}
          label="Trusted proxy CIDRs (one per line)"
          value={current["trusted_cidrs"] || ""}
          placeholder="127.0.0.1/32"
          rows={3}
          required
          helper="Bind the HTTP port to loopback or a private interface. Forward /dns-query with X-Forwarded-Proto set to https and X-Forwarded-For set to the client IP."
        />
        <label :if={protocol in ~w(dot doq doh) and not proxy?} class="form-control">
          <span class="label">Certificate</span>
          <select class="select select-bordered" name={"#{name}[certificate_id]"}>
            <option value="">Select a certificate</option>
            <option
              :for={item <- @certificates}
              value={item.id}
              selected={item.id == current["certificate_id"]}
            >
              {item.name}
            </option>
          </select>
        </label>
      </fieldset>
      <.logging_fields params={@form.params["logging"]} saved={@logging} />
      <button class="btn btn-primary" type="submit" phx-disable-with="Saving…">Save DNS settings</button>
    </.form>
    """
  end

  attr :params, :map, required: true
  attr :saved, :map, required: true

  defp logging_fields(assigns) do
    options =
      for key <- ConfigSpec.dns_logging_defaults()["categories"],
          do: {String.capitalize(key), key}

    assigns =
      assign(assigns,
        options: options,
        values:
          if(is_map(assigns.params), do: assigns.params, else: logging_params(assigns.saved)),
        diagnostics: assigns.saved["diagnostics"]
      )

    ~H"""
    <fieldset
      class="grid gap-4 border border-outline-variant rounded-lg p-4"
      id="dns-logging-settings"
    >
      <legend>DNS logging</legend>
      <.dm_input
        id="dns-log-categories"
        type="checkbox_group"
        label="Log categories"
        name="service[logging][categories]"
        options={@options}
        value={@values["categories"] || []}
        helper="Clear all categories to disable DNS logs."
      />
      <.dm_input
        id="dns-log-sample"
        type="number"
        label="Sampled requests per million"
        name="service[logging][sample_ppm]"
        value={@values["sample_ppm"]}
        min="0"
        max="1000000"
        required
        helper="Set 10,000 for 1% sampling. Slow requests and errors can still produce response logs."
      />
      <.dm_input
        id="dns-log-slow"
        type="number"
        label="Slow query threshold (ms)"
        name="service[logging][slow_ms]"
        value={@values["slow_ms"]}
        min="0"
        max="86400000"
        required
      />
      <div :if={@diagnostics} id="dns-log-diagnostics">
        <p>{diagnostic_summary(@diagnostics)}</p>
        <.dm_checkbox
          id="dns-log-remove-diagnostics"
          name="service[logging][remove_diagnostics]"
          label="Remove diagnostic window from this draft"
          checked={@values["remove_diagnostics"] == "true"}
        />
      </div>
    </fieldset>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :params, :map, required: true
  attr :modes, :list, required: true

  defp listening_scope(assigns) do
    ~H"""
    <label class="form-control">
      <span class="label">{@label}</span>
      <select class="select select-bordered" name={"#{@name}[mode]"}>
        <option :for={{label, value} <- @modes} value={value} selected={value == @params["mode"]}>
          {label}
        </option>
      </select>
    </label>
    <label :if={@params["mode"] == "specific"} class="form-control">
      <span class="label">IPv4 or IPv6 addresses (one per line)</span>
      <textarea class="textarea textarea-bordered" name={"#{@name}[addresses]"} rows="3" required>{@params["addresses"]}</textarea>
    </label>
    """
  end
end
