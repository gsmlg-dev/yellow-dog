defmodule YellowDog.ManagementUI.Redesign.Components.Sidebar do
  @moduledoc """
  Stateful left navigation for the app layout.

  Keeping the left menu in a LiveComponent gives it a stable component boundary,
  while the PreserveScroll hook keeps the menu's scroll position across live
  navigation between pages in the same section.
  """
  use YellowDog.ManagementUI.Redesign, :live_component

  alias YellowDog.ManagementUI.Redesign.ManagementLive.Data
  alias YellowDog.ManagementUI.Redesign.ServicePaths

  @section_prefixes %{
    "Management" => ["/management"],
    "Servers" => ["/server"],
    "Tools" => ["/tool/"],
    "System" => ["/system/"],
    nil => ["/"]
  }

  @server_navigation [
    {"Dashboard",
     [
       %{label: "Services", icon: "ui:dashboard", destination: :dashboard, exact: true},
       %{label: "Settings", icon: "ui:settings", destination: :settings}
     ]},
    {"DNS",
     [
       %{label: "Overview", icon: "ui:globe", destination: :dns, exact: true},
       %{label: "Zones", icon: "ui:folder", destination: :dns_zones},
       %{label: "Views", icon: "ui:eye", destination: :dns_views},
       %{label: "ACL", icon: "ui:shield-lock", destination: :dns_acl},
       %{label: "Metrics", icon: "ui:chart-line", destination: :dns_metrics},
       %{label: "Providers", icon: "ui:cloud-sync", destination: :dns_providers}
     ]},
    {"DHCPv4",
     [
       %{label: "Overview", icon: "ui:server-network", destination: :dhcpv4, exact: true},
       %{label: "Leases", icon: "ui:file-text", destination: :dhcpv4_leases},
       %{label: "Pools", icon: "ui:network", destination: :dhcpv4_pools}
     ]},
    {"DHCPv6",
     [
       %{label: "Overview", icon: "ui:server-network", destination: :dhcpv6, exact: true},
       %{label: "Leases", icon: "ui:file-text", destination: :dhcpv6_leases},
       %{label: "Pools", icon: "ui:network", destination: :dhcpv6_pools}
     ]},
    {"mDNS",
     [
       %{label: "Overview", icon: "ui:wifi", destination: :mdns, exact: true},
       %{label: "Services", icon: "ui:hub", destination: :mdns_services},
       %{label: "Discovery", icon: "ui:radar", destination: :mdns_discovery},
       %{label: "Monitor", icon: "ui:monitor-eye", destination: :mdns_monitor}
     ]},
    {"Netboot",
     [
       %{label: "Dashboard", icon: "ui:bolt", destination: :netboot, exact: true},
       %{label: "Devices", icon: "ui:devices", destination: :netboot_devices},
       %{label: "Boot Profiles", icon: "ui:list-check", destination: :netboot_profiles},
       %{label: "TFTP Server", icon: "ui:folder-network", destination: :netboot_tftp}
     ]},
    {"Identity",
     [
       %{label: "Overview", icon: "ui:key", destination: :identity, exact: true},
       %{label: "All Hosts", icon: "ui:monitor", destination: :identity_hosts},
       %{label: "Pending Approvals", icon: "ui:check-circle", destination: :identity_approvals},
       %{label: "Tokens", icon: "ui:account-token", destination: :identity_tokens},
       %{label: "Policies", icon: "ui:shield-check", destination: :identity_policies}
     ]}
  ]

  @impl true
  def update(assigns, socket) do
    current_path = Map.get(assigns, :current_path)
    section = section_for_path(current_path)

    {records, selected_record} = navigation_records(section, Map.get(assigns, :navigation_scope))

    {:ok,
     socket
     |> assign(assigns)
     |> assign(:section, section)
     |> assign(:scroll_key, scroll_key(section))
     |> assign(:records, records)
     |> assign(:selected_record, selected_record)}
  end

  @impl true
  def handle_event("select_server", %{"selection" => %{"id" => id}}, socket) do
    navigate_to_selection(socket, :server, id)
  end

  def section_for_path(nil), do: nil
  def section_for_path("/"), do: nil

  def section_for_path(path) do
    Enum.find_value(@section_prefixes, nil, fn {section, prefixes} ->
      if section && Enum.any?(prefixes, &String.starts_with?(path, &1)), do: section
    end)
  end

  defp scroll_key(nil), do: "sidebar:none"
  defp scroll_key(section), do: "sidebar:#{section}"

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id={@id}
      class="yd-sidebar yd-sidebar-sticky"
      data-scroll-key={@scroll_key}
      phx-hook="PreserveScroll"
      role="navigation"
      aria-label="Section navigation"
      hidden={is_nil(@section)}
    >
      <div
        class="yd-sidebar-overlay"
        aria-label="close sidebar"
        phx-click={JS.remove_class("yd-sidebar-open", to: "#yd-layout")}
      >
      </div>

      <div class="yd-sidebar-panel w-80">
        <ul class="nested-menu nested-menu-bordered p-4">
          <.sidebar_management :if={@section == "Management"} current_path={@current_path} />
          <.sidebar_servers
            :if={@section == "Servers"}
            current_path={@current_path}
            myself={@myself}
            records={@records}
            selected_record={@selected_record}
          />
          <.sidebar_tools :if={@section == "Tools"} current_path={@current_path} />
          <.sidebar_system :if={@section == "System"} current_path={@current_path} />
        </ul>
      </div>
    </div>
    """
  end

  defp sidebar_management(assigns) do
    ~H"""
    <li class="nested-menu-title">Management</li>
    <li>
      <.link navigate="/management" class={active?(@current_path, "/management", :exact)}>
        <.dm_icon name="ui:dashboard" class="w-5 h-5" />
        <span>Overview</span>
      </.link>
    </li>
    <li>
      <.link navigate="/management/servers" class={active?(@current_path, "/management/servers")}>
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>Servers</span>
      </.link>
    </li>
    <li>
      <.link navigate="/management/profiles" class={active?(@current_path, "/management/profiles")}>
        <.dm_icon name="ui:list-check" class="w-5 h-5" />
        <span>Profiles</span>
      </.link>
    </li>
    <li>
      <.link navigate="/management/config" class={active?(@current_path, "/management/config")}>
        <.dm_icon name="ui:settings" class="w-5 h-5" />
        <span>Config</span>
      </.link>
    </li>
    <li>
      <.link navigate="/management/events" class={active?(@current_path, "/management/events")}>
        <.dm_icon name="ui:timeline" class="w-5 h-5" />
        <span>Events</span>
      </.link>
    </li>
    """
  end

  defp sidebar_servers(assigns) do
    assigns = assign(assigns, :navigation, @server_navigation)

    ~H"""
    <.selection_control
      id="server-selection-form"
      event="select_server"
      label="Server"
      myself={@myself}
      records={@records}
      selected_record={@selected_record}
    />

    <%= for {{title, items}, section_index} <- Enum.with_index(@navigation) do %>
      <li class={["nested-menu-title", section_index > 0 && "mt-4"]}>{title}</li>
      <.service_navigation_item
        :for={item <- items}
        target_type={:server}
        item={item}
        selected_record={@selected_record}
        current_path={@current_path}
      />
    <% end %>
    """
  end

  defp sidebar_tools(assigns) do
    ~H"""
    <li class="nested-menu-title">Network Tools</li>
    <li>
      <.link navigate="/tool/geoip" class={active?(@current_path, "/tool/geoip")}>
        <.dm_icon name="ui:globe" class="w-5 h-5" />
        <span>IP Geo Lookup</span>
      </.link>
    </li>
    <li>
      <.link navigate="/tool/whois" class={active?(@current_path, "/tool/whois")}>
        <.dm_icon name="ui:search" class="w-5 h-5" />
        <span>Whois Lookup</span>
      </.link>
    </li>
    <li>
      <.link navigate="/tool/mac" class={active?(@current_path, "/tool/mac")}>
        <.dm_icon name="ui:ethernet" class="w-5 h-5" />
        <span>MAC Lookup</span>
      </.link>
    </li>
    <!-- Service Diagnostics -->
    <li class="nested-menu-title mt-4">Diagnostics</li>
    <li>
      <.link
        navigate="/tool/diagnostics/dns"
        class={active?(@current_path, "/tool/diagnostics/dns")}
      >
        <.dm_icon name="ui:globe" class="w-5 h-5" />
        <span>DNS</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/tool/diagnostics/mdns"
        class={active?(@current_path, "/tool/diagnostics/mdns")}
      >
        <.dm_icon name="ui:wifi" class="w-5 h-5" />
        <span>mDNS</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/tool/diagnostics/dhcpv4"
        class={active?(@current_path, "/tool/diagnostics/dhcpv4")}
      >
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>DHCPv4</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/tool/diagnostics/dhcpv6"
        class={active?(@current_path, "/tool/diagnostics/dhcpv6")}
      >
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>DHCPv6</span>
      </.link>
    </li>
    """
  end

  defp sidebar_system(assigns) do
    ~H"""
    <li class="nested-menu-title">System</li>
    <li>
      <.link navigate="/system/process-map" class={active?(@current_path, "/system/process-map")}>
        <.dm_icon name="ui:process-tree" class="w-5 h-5" />
        <span>Process Map</span>
      </.link>
    </li>
    <li>
      <.link navigate="/system/tasks" class={active?(@current_path, "/system/tasks")}>
        <.dm_icon name="ui:calendar-sync" class="w-5 h-5" />
        <span>Tasks</span>
      </.link>
    </li>
    <!-- Backups -->
    <li class="nested-menu-title mt-4">Backups</li>
    <li>
      <.link navigate="/system/backups" class={active?(@current_path, "/system/backups", :exact)}>
        <.dm_icon name="ui:database-export" class="w-5 h-5" />
        <span>Data Export</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/backups/restore"
        class={active?(@current_path, "/system/backups/restore")}
      >
        <.dm_icon name="ui:archive-restore" class="w-5 h-5" />
        <span>Restore</span>
      </.link>
    </li>
    <!-- Logs -->
    <li class="nested-menu-title mt-4">Log</li>
    <li>
      <.link
        navigate="/system/logs/realtime"
        class={active?(@current_path, "/system/logs/realtime")}
      >
        <.dm_icon name="ui:activity" class="w-5 h-5" />
        <span>Realtime Logs</span>
      </.link>
    </li>
    <li>
      <.link navigate="/system/logs/tasks" class={active?(@current_path, "/system/logs/tasks")}>
        <.dm_icon name="ui:calendar-sync" class="w-5 h-5" />
        <span>Task Log</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/logs/dns-query"
        class={active?(@current_path, "/system/logs/dns-query")}
      >
        <.dm_icon name="ui:globe" class="w-5 h-5" />
        <span>DNS Query Logs</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/logs/dhcpv4-activity"
        class={active?(@current_path, "/system/logs/dhcpv4-activity")}
      >
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>DHCPv4 Activity</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/logs/dhcpv6-activity"
        class={active?(@current_path, "/system/logs/dhcpv6-activity")}
      >
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>DHCPv6 Activity</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/logs/netboot"
        class={active?(@current_path, "/system/logs/netboot")}
      >
        <.dm_icon name="ui:bolt" class="w-5 h-5" />
        <span>Netboot Log</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/logs/identity-audit"
        class={active?(@current_path, "/system/logs/identity-audit")}
      >
        <.dm_icon name="ui:key" class="w-5 h-5" />
        <span>Identity Audit</span>
      </.link>
    </li>
    <!-- Provider Data -->
    <li class="nested-menu-title mt-4">Provider</li>
    <li>
      <.link
        navigate="/system/provider/cloud-dns"
        class={active?(@current_path, "/system/provider/cloud-dns")}
      >
        <.dm_icon name="ui:cloud" class="w-5 h-5" />
        <span>Cloud DNS</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/fingerprint/devices"
        class={active?(@current_path, "/system/fingerprint/devices")}
      >
        <.dm_icon name="ui:fingerprint" class="w-5 h-5" />
        <span>Device Inventory</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/fingerprint/fingerprints"
        class={active?(@current_path, "/system/fingerprint/fingerprints")}
      >
        <.dm_icon name="ui:database" class="w-5 h-5" />
        <span>Fingerprints</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/ip-database"
        class={active?(@current_path, "/system/ip-database")}
      >
        <.dm_icon name="ui:globe" class="w-5 h-5" />
        <span>IP Database</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/system/mac-database"
        class={active?(@current_path, "/system/mac-database")}
      >
        <.dm_icon name="ui:ethernet" class="w-5 h-5" />
        <span>MAC Database</span>
      </.link>
    </li>
    """
  end

  defp selection_control(assigns) do
    ~H"""
    <li class="nested-menu-title">Selected {@label}</li>
    <li>
      <form id={@id} phx-change={@event} phx-target={@myself}>
        <label for={"#{@id}-select"} class="sr-only">Select {@label}</label>
        <select
          id={"#{@id}-select"}
          name="selection[id]"
          class="select select-sm w-full"
          aria-label={"Select #{@label}"}
        >
          <option value="" selected={is_nil(@selected_record)}>Select {@label}</option>
          <option
            :for={record <- @records}
            value={record.id}
            selected={selected_record?(@selected_record, record)}
          >
            {record_label(record)}
          </option>
        </select>
      </form>
    </li>
    """
  end

  attr :target_type, :atom, required: true
  attr :item, :map, required: true
  attr :selected_record, :any, default: nil
  attr :current_path, :string, default: nil

  defp service_navigation_item(assigns) do
    path =
      case assigns.selected_record do
        %{id: id} -> service_path(assigns.target_type, id, assigns.item.destination)
        nil -> nil
      end

    assigns =
      assigns
      |> assign(:path, path)
      |> assign(:active_class, navigation_active?(assigns.current_path, path, assigns.item))

    ~H"""
    <li>
      <.link
        :if={@path}
        navigate={@path}
        class={@active_class}
        data-service-navigation
        data-service-target={@target_type}
      >
        <.dm_icon name={@item.icon} class="w-5 h-5" />
        <span>{@item.label}</span>
      </.link>
      <button
        :if={is_nil(@path)}
        type="button"
        disabled
        aria-disabled="true"
        data-service-navigation
        data-service-target={@target_type}
      >
        <.dm_icon name={@item.icon} class="w-5 h-5" />
        <span>{@item.label}</span>
      </button>
    </li>
    """
  end

  defp navigation_records("Servers", {:server, selected_id}) do
    records = valid_records(Data.list_servers(), :server)
    {records, Enum.find(records, &(&1.id == selected_id))}
  end

  defp navigation_records("Servers", _scope),
    do: {valid_records(Data.list_servers(), :server), nil}

  defp navigation_records(_section, _scope), do: {[], nil}

  defp valid_records(records, :server),
    do: Enum.filter(records, &ServicePaths.valid_server_id?(&1.id))

  defp navigate_to_selection(socket, target_type, "") do
    {:noreply, Phoenix.LiveView.push_navigate(socket, to: selector_path(target_type))}
  end

  defp navigate_to_selection(socket, target_type, id) do
    if Enum.any?(socket.assigns.records, &(&1.id == id)) do
      {:noreply,
       Phoenix.LiveView.push_navigate(
         socket,
         to: service_path(target_type, id, selection_destination(target_type))
       )}
    else
      {:noreply, socket}
    end
  end

  defp service_path(:server, id, destination),
    do: ServicePaths.server_path(id, destination)

  defp selector_path(:server), do: "/server"
  defp selection_destination(:server), do: :dashboard
  defp selected_record?(%{id: selected_id}, %{id: id}), do: selected_id == id
  defp selected_record?(_selected_record, _record), do: false

  defp record_label(record) do
    name = Map.get(record, :name) || record.id
    status = Map.get(record, :status, :unknown)
    "#{name} (#{status})"
  end

  defp navigation_active?(_current_path, nil, _item), do: nil

  defp navigation_active?(current_path, path, %{exact: true}),
    do: active?(current_path, path, :exact)

  defp navigation_active?(current_path, path, _item),
    do: active?(current_path, path)

  # Returns "active" class when current_path matches the target path.
  # :exact mode requires exact match (for overview pages that share a prefix).
  # Default mode uses prefix matching (e.g. /dns/views/... matches /dns/views).
  defp active?(nil, _target), do: nil
  defp active?(current, target), do: if(String.starts_with?(current, target), do: "active")

  defp active?(nil, _target, _mode), do: nil

  defp active?(current, target, :exact),
    do: if(current == target, do: "active")
end
