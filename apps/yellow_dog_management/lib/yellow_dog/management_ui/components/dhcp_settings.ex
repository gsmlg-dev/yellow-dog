defmodule YellowDog.ManagementUI.DhcpSettings do
  @moduledoc false
  use YellowDog.ManagementUI, :html

  alias YellowDog.ConfigSpec.Dhcp

  @defaults %{
    "dhcpv4" => %{
      "listen_address" => "0.0.0.0",
      "port" => "67",
      "client_port" => "68",
      "router" => ""
    },
    "dhcpv6" => %{
      "listen_address" => "::",
      "port" => "547",
      "client_port" => "546",
      "preferred_lifetime" => "1800"
    }
  }
  @network ~w(interface server_id subnet range_start range_end)
  @integer_fields ~w(port client_port lease_time preferred_lifetime)

  def label("dhcpv4"), do: "DHCPv4"
  def label("dhcpv6"), do: "DHCPv6"

  def form_params(type, service) do
    config = (service && service["config"]) || %{}

    @defaults[type]
    |> Map.merge(Map.new(@network, &{&1, ""}))
    |> Map.put("lease_time", "3600")
    |> Map.merge(Map.drop(config, ~w(excluded reservations dns_servers)))
    |> Map.new(fn {key, value} -> {key, to_string(value)} end)
    |> Map.merge(%{
      "desired_state" => (service && service["desired_state"]) || "stopped",
      "excluded" => Enum.join(config["excluded"] || [], "\n"),
      "dns_servers" => Enum.join(config["dns_servers"] || [], "\n"),
      "reservations" => Enum.map_join(config["reservations"] || [], "\n", &reservation_line/1)
    })
  end

  defp reservation_line(%{"mac" => mac, "ip" => ip}), do: "#{mac} #{ip}"

  defp reservation_line(%{"duid" => duid, "iaid" => iaid, "ip" => ip}),
    do: "#{duid} #{iaid} #{ip}"

  def settings(type, params) do
    keys = Map.keys(form_params(type, nil))

    with true <- Enum.all?(keys, &is_binary(params[&1])),
         state when state in ["stopped", "running"] <- params["desired_state"],
         {:ok, reservations} <- reservations(type, params["reservations"]) do
      config =
        params
        |> Map.take(keys -- ["desired_state"])
        |> Map.new(fn
          {field, value} when field in @integer_fields -> {field, number(value)}
          {field, value} when field in ["excluded", "dns_servers"] -> {field, lines(value)}
          {field, value} -> {field, String.trim(value)}
        end)
        |> Map.reject(fn {key, value} -> key == "router" and value == "" end)
        |> Map.put("reservations", reservations)

      with {:ok, normalized} <- Dhcp.normalize(type, config, ["config"]) do
        {:ok, normalized, state}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, "Complete the DHCP settings and choose a valid service state."}
    end
  end

  # Out-of-range and malformed numbers use the same field errors as the saved plan.
  defp number(value) do
    if byte_size(value) <= 10 do
      case Integer.parse(value) do
        {n, ""} -> n
        _ -> nil
      end
    end
  end

  defp lines(text) do
    text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp reservations(type, text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {line, n}, {:ok, entries} = acc ->
      case {type, String.split(line)} do
        {_, []} ->
          {:cont, acc}

        {"dhcpv4", [mac, ip]} ->
          {:cont, {:ok, [%{"mac" => mac, "ip" => ip} | entries]}}

        {"dhcpv6", [duid, iaid, ip]} ->
          entry = %{"duid" => duid, "iaid" => number(iaid), "ip" => ip}
          {:cont, {:ok, [entry | entries]}}

        _ ->
          {:halt, {:error, "Reservation line #{n} must contain #{reservation_format(type)}."}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp reservation_format("dhcpv4"), do: "MAC and IPv4 address"
  defp reservation_format("dhcpv6"), do: "hex DUID, decimal IAID and IPv6 address"

  attr :form, :any, required: true
  attr :type, :string, required: true
  attr :intent, :string, required: true
  attr :writable, :boolean, required: true

  def editor(assigns) do
    assigns = assign(assigns, :v4, assigns.type == "dhcpv4")

    ~H"""
    <.form for={@form} id="service-form" phx-submit="save_service" phx-change="validate_service">
      <input type="hidden" name="_submission" value={@intent} />
      <fieldset class="grid gap-4" disabled={!@writable}>
        <p class="management-help">
          Use a directly attached LAN. Check for other DHCP servers before starting this service.
          Saving stages the settings for review and publication.
        </p>
        <label class="form-control">
          <span class="label">Desired state after publication</span>
          <select class="select select-bordered" name="service[desired_state]">
            <option
              :for={state <- ["stopped", "running"]}
              value={state}
              selected={@form[:desired_state].value == state}
            >
              {String.capitalize(state)}
            </option>
          </select>
        </label>

        <h3 class="font-bold">Worker listener</h3>
        <div class="grid gap-4 md:grid-cols-2">
          <.address field={@form[:interface]} label="Network interface" example="eth0" />
          <.address
            field={@form[:server_id]}
            label="Server IP"
            example={if @v4, do: "192.168.1.2", else: "fd00:1::2"}
          />
          <.address
            field={@form[:listen_address]}
            label="Listening IP (wildcard on LAN)"
            example={if @v4, do: "0.0.0.0", else: "::"}
          />
          <.address
            field={@form[:subnet]}
            label="Subnet (CIDR)"
            example={if @v4, do: "192.168.1.0/24", else: "fd00:1::/64"}
          />
          <.numeric field={@form[:port]} label="Server UDP port" min={1} max={65_535} />
          <.numeric field={@form[:client_port]} label="Client UDP port" min={1} max={65_535} />
        </div>

        <h3 class="font-bold">Address pool</h3>
        <p class="management-help">
          The inclusive range can contain up to 4,096 addresses. Exclude any server or router address within the range.
        </p>
        <div class="grid gap-4 md:grid-cols-2">
          <.address
            field={@form[:range_start]}
            label="First address"
            example={if @v4, do: "192.168.1.100", else: "fd00:1::100"}
          />
          <.address
            field={@form[:range_end]}
            label="Last address"
            example={if @v4, do: "192.168.1.199", else: "fd00:1::1ff"}
          />
          <.numeric
            field={@form[:lease_time]}
            label={if @v4, do: "Lease time (seconds)", else: "Valid lifetime (seconds)"}
            min={60}
            max={31_536_000}
          />
          <.numeric
            :if={!@v4}
            field={@form[:preferred_lifetime]}
            label="Preferred lifetime (seconds)"
            min={1}
            max={31_536_000}
          />
          <.address
            :if={@v4}
            field={@form[:router]}
            label="Router (optional)"
            example="192.168.1.1"
            required={false}
          />
          <label class="form-control">
            <span class="label">DNS servers (1–4, one per line)</span>
            <textarea class="textarea textarea-bordered" name="service[dns_servers]" rows="3" required>{@form[:dns_servers].value}</textarea>
          </label>
          <label class="form-control">
            <span class="label">Excluded addresses (one per line)</span>
            <textarea class="textarea textarea-bordered" name="service[excluded]" rows="3">{@form[:excluded].value}</textarea>
          </label>
        </div>
        <label class="form-control">
          <span class="label">Reservations (one {reservation_format(@type)} per line)</span>
          <textarea
            class="textarea textarea-bordered"
            name="service[reservations]"
            rows="4"
            placeholder={
              if @v4, do: "02:00:00:00:00:01 192.168.1.50", else: "00030001020000000001 1 fd00:1::50"
            }
          >{@form[:reservations].value}</textarea>
        </label>
        <div :if={@writable} class="management-actions">
          <button class="btn btn-primary" type="submit" phx-disable-with="Saving…">
            Save {label(@type)} settings
          </button>
        </div>
      </fieldset>
    </.form>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :example, :string, required: true
  attr :required, :boolean, default: true

  defp address(assigns) do
    ~H"""
    <label class="form-control">
      <span class="label">{@label}</span>
      <input
        class="input input-bordered"
        name={@field.name}
        value={@field.value}
        placeholder={@example}
        required={@required}
      />
    </label>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :min, :integer, required: true
  attr :max, :integer, required: true

  defp numeric(assigns) do
    ~H"""
    <label class="form-control">
      <span class="label">{@label}</span>
      <input
        class="input input-bordered"
        type="number"
        name={@field.name}
        value={@field.value}
        min={@min}
        max={@max}
        required
      />
    </label>
    """
  end
end
