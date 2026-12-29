defmodule YellowDog.ManagementUI.FlowAuditSettings do
  @moduledoc false
  use YellowDog.ManagementUI, :html

  @defaults YellowDog.ConfigSpec.flow_audit_defaults()
  @thresholds [
    {"upload_threshold_bytes", "Minimum upload (bytes)", 1..1_099_511_627_776},
    {"upload_ratio", "Minimum upload to download ratio", 2..1_000},
    {"quiet_start_utc", "Start hour (UTC, inclusive)", 0..23},
    {"quiet_end_utc", "End hour (UTC, exclusive)", 0..23}
  ]
  @numeric_fields [{"history_days", "Alert retention (days)", 0..30} | @thresholds]

  def form_params(service) do
    config = Map.merge(@defaults, (service && service["config"]) || %{})

    numbers =
      Map.new(@numeric_fields, fn {key, _, _} ->
        {key, to_string(config[key])}
      end)

    Map.merge(numbers, %{
      "listen_address" => config["listen_address"] || "",
      "port" => to_string(config["port"] || 2055),
      "exporter" => config["exporter"] || "",
      "networks" => Enum.join(config["networks"] || [], "\n"),
      "devices" =>
        Enum.map_join(Enum.sort(config["devices"] || %{}), "\n", fn {ip, label} ->
          "#{ip} #{label}"
        end),
      "lease_source" => config["lease_source"],
      "response_mode" => config["response_mode"],
      "exclude_peers" => Enum.join(config["exclude_peers"], "\n"),
      "desired_state" => (service && service["desired_state"]) || "stopped"
    })
  end

  def settings(params) do
    with true <-
           Enum.all?(~w(listen_address port exporter networks devices), &is_binary(params[&1])),
         true <- byte_size(params["port"]) in 1..5,
         {port, ""} when port in 1..65_535 <- Integer.parse(params["port"]),
         {:ok, devices} <- devices(lines(params["devices"])),
         {:ok, options} <- options(params) do
      config = %{
        "listen_address" => String.trim(params["listen_address"]),
        "port" => port,
        "exporter" => String.trim(params["exporter"]),
        "networks" => lines(params["networks"]),
        "devices" => devices
      }

      {:ok,
       Map.merge(config, Map.reject(options, fn {key, value} -> @defaults[key] == value end)),
       params["desired_state"]}
    else
      {:error, _} = error -> error
      _ -> {:error, "Complete all fields and choose a UDP port between 1 and 65535."}
    end
  end

  defp options(params) do
    source = Map.get(params, "lease_source", @defaults["lease_source"])
    mode = Map.get(params, "response_mode", @defaults["response_mode"])
    peers = Map.get(params, "exclude_peers", "")

    with true <- source in ["disabled", "native", "local", "opnsense"],
         true <- mode in ~w(disabled dns alias both),
         true <- is_binary(peers),
         cidrs = lines(peers),
         true <- length(cidrs) <= 128 do
      options = %{"lease_source" => source, "response_mode" => mode, "exclude_peers" => cidrs}

      Enum.reduce_while(@numeric_fields, {:ok, options}, fn {key, label, range}, {:ok, acc} ->
        raw = Map.get(params, key, to_string(@defaults[key]))

        with true <- is_binary(raw) and byte_size(raw) in 1..13,
             {value, ""} <- Integer.parse(raw),
             true <- value in range do
          {:cont, {:ok, Map.put(acc, key, value)}}
        else
          _ ->
            {:halt,
             {:error, "#{label} must be an integer between #{range.first} and #{range.last}."}}
        end
      end)
    else
      _ -> {:error, "Choose a lease source, a response mode and at most 128 excluded networks."}
    end
  end

  defp lines(value),
    do:
      String.split(value, ~r/\R/, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

  defp devices(lines) do
    Enum.reduce_while(lines, {:ok, %{}}, fn line, {:ok, acc} ->
      case String.split(line) do
        [address, label] when not is_map_key(acc, address) ->
          {:cont, {:ok, Map.put(acc, address, label)}}

        _ ->
          {:halt, {:error, "Use one unique IP address followed by a device label per line."}}
      end
    end)
  end

  attr :form, :any, required: true
  attr :intent, :string, required: true

  def editor(assigns) do
    assigns = assign(assigns, :thresholds, @thresholds)

    ~H"""
    <.form
      for={@form}
      id="flow-audit-form"
      phx-submit="save_service"
      phx-change="validate_service"
      class="grid gap-4"
    >
      <input type="hidden" name="_submission" value={@intent} />
      <label class="form-control">
        <span class="label">Worker listening IP</span>
        <input
          class="input input-bordered"
          name="service[listen_address]"
          value={@form[:listen_address].value}
          required
        />
      </label>
      <label class="form-control">
        <span class="label">UDP port</span>
        <input
          class="input input-bordered"
          type="number"
          min="1"
          max="65535"
          name="service[port]"
          value={@form[:port].value}
          required
        />
      </label>
      <label class="form-control">
        <span class="label">Allowed NetFlow v9 exporter IP</span>
        <input
          class="input input-bordered"
          name="service[exporter]"
          value={@form[:exporter].value}
          required
        />
      </label>
      <label class="form-control">
        <span class="label">Local networks (one CIDR per line)</span>
        <textarea
          class="textarea textarea-bordered"
          name="service[networks]"
          rows="3"
          placeholder="192.168.1.0/24"
          required
        >{@form[:networks].value}</textarea>
      </label>
      <label class="form-control">
        <span class="label">Static device labels (optional, one IP and label per line)</span>
        <textarea
          class="textarea textarea-bordered"
          name="service[devices]"
          rows="3"
          placeholder="192.168.1.2 laptop"
        >{@form[:devices].value}</textarea>
      </label>
      <label class="form-control">
        <span class="label">DHCP identity source</span>
        <select class="select select-bordered" name="service[lease_source]">
          <option value="disabled" selected={@form[:lease_source].value == "disabled"}>
            Disabled
          </option>
          <option value="native" selected={@form[:lease_source].value == "native"}>
            Native DHCPv4 and DHCPv6 on this Worker
          </option>
          <option value="local" selected={@form[:lease_source].value == "local"}>
            Local Worker lease file
          </option>
          <option value="opnsense" selected={@form[:lease_source].value == "opnsense"}>
            OPNsense Kea API
          </option>
        </select>
      </label>
      <p :if={@form[:lease_source].value == "native"} class="management-help">
        Requires an active native DHCP service on this Worker. Committed leases provide
        pseudonymous device labels until expiry. Static labels take precedence.
      </p>
      <p :if={@form[:lease_source].value == "local"} class="management-help">
        Supply <code>flow-audit-leases.json</code> in the Worker data directory.
        The Worker keeps MAC addresses local.
      </p>
      <p :if={@form[:lease_source].value == "opnsense"} class="management-help">
        Configure the gateway and read-only credentials in
        <code>data_dir/flow-audit-opnsense.json</code> on the Worker.
        Credentials and raw MAC addresses stay out of Management.
      </p>
      <fieldset class="grid gap-4 border border-outline-variant rounded-lg p-4">
        <legend>Asymmetric upload</legend>
        <label :for={{key, label, range} <- @thresholds} class="form-control">
          <span class="label">{label}</span>
          <input
            class="input input-bordered"
            type="number"
            min={range.first}
            max={range.last}
            name={"service[#{key}]"}
            value={@form.params[key]}
            required
          />
        </label>
        <p class="management-help">
          Quiet hours can cross midnight. Set the same start and end hour to check all day.
        </p>
      </fieldset>
      <label class="form-control">
        <span class="label">Exclude peers from alerts only (one CIDR per line)</span>
        <textarea
          class="textarea textarea-bordered"
          name="service[exclude_peers]"
          rows="3"
          placeholder="192.0.2.0/24"
        >{@form[:exclude_peers].value}</textarea>
      </label>
      <label class="form-control">
        <span class="label">Alert retention (days)</span>
        <input
          class="input input-bordered"
          name="service[history_days]"
          type="number"
          value={@form[:history_days].value}
          min="0"
          max="30"
          required
        />
      </label>
      <p class="management-help">
        Set 1–30 days to save alerts in Management and notify audit readers viewing this Worker.
        Alerts include device identifiers, peer IPs and detection evidence. Set 0 to stop saving
        new alerts and sending notifications. Previously saved alerts keep their expiry dates.
      </p>
      <label class="form-control">
        <span class="label">Manual response</span>
        <select class="select select-bordered" name="service[response_mode]">
          <option
            :for={
              {mode, label} <- [
                {"disabled", "Disabled"},
                {"dns", "DNS sinkhole"},
                {"alias", "OPNsense Alias"},
                {"both", "DNS sinkhole and OPNsense Alias"}
              ]
            }
            value={mode}
            selected={mode == @form[:response_mode].value}
          >
            {label}
          </option>
        </select>
      </label>
      <p class="management-help">
        Alerts never trigger a block automatically. Each temporary block requires an administrator to
        review and confirm it. Publishing a new configuration revision retires previous blocks.
      </p>
      <p :if={@form[:response_mode].value in ["alias", "both"]} class="management-help">
        Configure a dedicated external alias, firewall rule and separate Worker credentials in
        <code>data_dir/flow-audit-alias.json</code> before enabling IP blocks.
      </p>
      <label class="form-control">
        <span class="label">Desired state after publication</span>
        <select class="select select-bordered" name="service[desired_state]">
          <option
            :for={state <- ~w(stopped running)}
            value={state}
            selected={state == @form[:desired_state].value}
          >
            {String.capitalize(state)}
          </option>
        </select>
      </label>
      <p class="management-help">
        When running, the Worker sends five-minute traffic summaries and alerts with device labels, lease IDs or IPs, peer IPs and candidate domain names. Save the draft, then review and publish it from Configuration target.
      </p>
      <button type="submit" class="btn btn-primary" phx-disable-with="Saving…">Save Flow Audit settings</button>
    </.form>
    """
  end

  attr :sample, :any, required: true

  def summary(assigns) do
    ~H"""
    <.analysis :if={@sample && @sample.version == 2} sample={@sample} />
    <.card title="Recent traffic">
      <p :if={is_nil(@sample)} role="status">No current snapshot from this Worker.</p>
      <div :if={@sample} id="flow-audit-summary">
        <p>
          Five minutes ending {time(@sample.captured_at_ms)} UTC · Revision {@sample.revision} ·
          Dropped since start {@sample.dropped}
        </p>
        <p class="management-help">
          Up to 32 device and peer pairs. Candidate names come from this device’s DNS responses. A missing match alone cannot establish DNS bypass.
        </p>
        <p :if={@sample.rows == []}>No external traffic observed in this window.</p>
        <.table
          :if={@sample.rows != []}
          id="flow-audit-rows"
          label="Recent Worker traffic"
          rows={@sample.rows}
          zebra
        >
          <:col :let={row} label="Device">
            {row["device"]} <span :if={row["identity"]}>({source_label(row["identity"])})</span>
          </:col>
          <:col :let={row} label="Peer IP">{row["peer"]}</:col>
          <:col :let={row} label="DNS candidates">
            {if row["domains"] == [], do: "No match", else: Enum.join(row["domains"], ", ")}
          </:col>
          <:col :let={row} label="Upload (B)">{row["upload_bytes"]}</:col>
          <:col :let={row} label="Download (B)">{row["download_bytes"]}</:col>
          <:col :let={row} label="Flows">{row["flows"]}</:col>
          <:col :let={row} label="Last seen (UTC)">{time(row["last_seen_ms"])}</:col>
        </.table>
      </div>
    </.card>
    """
  end

  defp analysis(assigns) do
    ~H"""
    <.card title="Alerts in the last five minutes">
      <div id="flow-audit-alerts">
        <p>{lease_status(@sample.lease_status)}</p>
        <p>{dns_status(@sample.dns_status)}</p>
        <p :if={@sample.alerts == []} role="status">No alerts in this snapshot.</p>
        <p :if={@sample.alerts != []} class="management-help">
          Up to 24 patterns for review. Backups, cached lookups and scheduled updates can also trigger alerts. Alerts alone never block traffic.
        </p>
        <.alert_table
          :if={@sample.alerts != []}
          id="flow-audit-alert-rows"
          label="Current flow alerts"
          rows={@sample.alerts}
        />
      </div>
    </.card>
    """
  end

  attr :alerts, :list, required: true

  def history(assigns) do
    ~H"""
    <.card title="Alert history">
      <p :if={@alerts == []} role="status">No saved alerts to show for this Worker.</p>
      <p :if={@alerts != []} class="management-help">
        Showing the latest 24 alerts. Management groups repeated observations within five minutes
        and keeps up to 512 alerts per Worker. Times are in UTC.
      </p>
      <.alert_table
        :if={@alerts != []}
        id="flow-audit-history"
        label="Saved flow alerts"
        rows={@alerts}
        history
      />
    </.card>
    """
  end

  attr :rows, :list, required: true
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :history, :boolean, default: false

  defp alert_table(assigns) do
    ~H"""
    <.table id={@id} label={@label} rows={@rows} zebra>
      <:col :let={alert} label="Pattern">{pattern(alert["kind"])}</:col>
      <:col :let={alert} label="Device">
        {alert["device"]} ({source_label(alert["identity"])})
      </:col>
      <:col :let={alert} label="Peer">{alert["peer"] || "All included peers"}</:col>
      <:col :let={alert} label="Evidence">{evidence(alert["kind"], alert["evidence"])}</:col>
      <:col :let={alert} :if={@history} label="Service">
        {alert["service_id"]} · Revision {alert["revision"]}
      </:col>
      <:col :let={alert} :if={@history} label="First seen (UTC)">
        {timestamp(alert["first_seen_ms"])}
      </:col>
      <:col :let={alert} label={if @history, do: "Last seen (UTC)", else: "Observed (UTC)"}>
        {if @history, do: timestamp(alert["observed_at_ms"]), else: time(alert["observed_at_ms"])}
      </:col>
    </.table>
    """
  end

  defp source_label("static"), do: "static label"
  defp source_label("lease"), do: "DHCP lease"
  defp source_label("ip"), do: "IP only"

  defp lease_status("disabled"), do: "DHCP lease matching is off."
  defp lease_status("ready"), do: "The Worker loaded its DHCP leases."
  defp lease_status("unavailable"), do: "The Worker cannot read its DHCP lease source."
  defp lease_status("invalid"), do: "The Worker rejected invalid DHCP lease data."

  defp dns_status("disabled"), do: "DNS bypass checks are off because local DNS is disabled."
  defp dns_status("warming"), do: "DNS bypass checks are waiting for more DNS history."

  defp dns_status("degraded"),
    do: "DNS bypass checks are paused because DNS evidence is incomplete."

  defp dns_status("ready"), do: "DNS bypass checks are active."

  defp pattern("dns_bypass"), do: "Possible DNS bypass"
  defp pattern("asymmetric_upload"), do: "Asymmetric upload"
  defp pattern("beaconing"), do: "Possible beaconing"

  defp evidence("dns_bypass", data),
    do: "#{data["connections"]} connections without a matching DNS response"

  defp evidence("asymmetric_upload", data),
    do: "#{data["upload_bytes"]} B up and #{data["download_bytes"]} B down during quiet hours"

  defp evidence("beaconing", data),
    do:
      "#{data["connections"]} #{String.upcase(data["protocol"])} connections to port #{data["port"]}, mean interval #{data["interval_ms"]} ms, jitter #{data["jitter_ms"]} ms"

  defp time(ms), do: Calendar.strftime(DateTime.from_unix!(ms, :millisecond), "%H:%M:%S")

  defp timestamp(ms),
    do: Calendar.strftime(DateTime.from_unix!(ms, :millisecond), "%Y-%m-%d %H:%M:%S")
end
