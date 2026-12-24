defmodule YellowDog.ManagementUI.Redesign.OriginalSidebar do
  @moduledoc """
  Stateful left navigation for the app layout.

  Keeping the left menu in a LiveComponent gives it a stable component boundary,
  while the PreserveScroll hook keeps the menu's scroll position across live
  navigation between pages in the same section.
  """
  use YellowDog.ManagementUI.Redesign, :live_component

  @section_prefixes %{
    "Management" => ["/management"],
    "Servers" => ["/server/"],
    "Tools" => ["/tool/"],
    "System" => ["/system/"],
    nil => ["/"]
  }

  @impl true
  def update(assigns, socket) do
    current_path = Map.get(assigns, :current_path)
    section = section_for_path(current_path)

    {:ok,
     socket
     |> assign(assigns)
     |> assign(:section, section)
     |> assign(:scroll_key, scroll_key(section))}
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
          <.sidebar_servers :if={@section == "Servers"} current_path={@current_path} />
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
    ~H"""
    <!-- Dashboard -->
    <li class="nested-menu-title">Dashboard</li>
    <li>
      <.link navigate="/server/dashboard" class={active?(@current_path, "/server/dashboard")}>
        <.dm_icon name="ui:dashboard" class="w-5 h-5" />
        <span>Services</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/settings" class={active?(@current_path, "/server/settings")}>
        <.dm_icon name="ui:settings" class="w-5 h-5" />
        <span>Settings</span>
      </.link>
    </li>
    <!-- DNS -->
    <li class="nested-menu-title mt-4">DNS</li>
    <li>
      <.link navigate="/server/dns" class={active?(@current_path, "/server/dns", :exact)}>
        <.dm_icon name="ui:globe" class="w-5 h-5" />
        <span>Overview</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/dns/zones" class={active?(@current_path, "/server/dns/zones")}>
        <.dm_icon name="ui:folder" class="w-5 h-5" />
        <span>Zones</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/dns/views" class={active?(@current_path, "/server/dns/views")}>
        <.dm_icon name="ui:eye" class="w-5 h-5" />
        <span>Views</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/dns/acl" class={active?(@current_path, "/server/dns/acl")}>
        <.dm_icon name="ui:shield-lock" class="w-5 h-5" />
        <span>ACL</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/dns/metrics" class={active?(@current_path, "/server/dns/metrics")}>
        <.dm_icon name="ui:chart-line" class="w-5 h-5" />
        <span>Metrics</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/dns/providers"
        class={active?(@current_path, "/server/dns/providers")}
      >
        <.dm_icon name="ui:cloud-sync" class="w-5 h-5" />
        <span>Providers</span>
      </.link>
    </li>
    <!-- DHCPv4 -->
    <li class="nested-menu-title mt-4">DHCPv4</li>
    <li>
      <.link navigate="/server/dhcpv4" class={active?(@current_path, "/server/dhcpv4", :exact)}>
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>Overview</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/dhcpv4/leases"
        class={active?(@current_path, "/server/dhcpv4/leases")}
      >
        <.dm_icon name="ui:file-text" class="w-5 h-5" />
        <span>Leases</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/dhcpv4/pools" class={active?(@current_path, "/server/dhcpv4/pools")}>
        <.dm_icon name="ui:network" class="w-5 h-5" />
        <span>Pools</span>
      </.link>
    </li>
    <!-- DHCPv6 -->
    <li class="nested-menu-title mt-4">DHCPv6</li>
    <li>
      <.link navigate="/server/dhcpv6" class={active?(@current_path, "/server/dhcpv6", :exact)}>
        <.dm_icon name="ui:server-network" class="w-5 h-5" />
        <span>Overview</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/dhcpv6/leases"
        class={active?(@current_path, "/server/dhcpv6/leases")}
      >
        <.dm_icon name="ui:file-text" class="w-5 h-5" />
        <span>Leases</span>
      </.link>
    </li>
    <li>
      <.link navigate="/server/dhcpv6/pools" class={active?(@current_path, "/server/dhcpv6/pools")}>
        <.dm_icon name="ui:network" class="w-5 h-5" />
        <span>Pools</span>
      </.link>
    </li>
    <!-- mDNS -->
    <li class="nested-menu-title mt-4">mDNS</li>
    <li>
      <.link navigate="/server/mdns" class={active?(@current_path, "/server/mdns", :exact)}>
        <.dm_icon name="ui:wifi" class="w-5 h-5" />
        <span>Overview</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/mdns/services"
        class={active?(@current_path, "/server/mdns/services")}
      >
        <.dm_icon name="ui:hub" class="w-5 h-5" />
        <span>Services</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/mdns/discovery"
        class={active?(@current_path, "/server/mdns/discovery")}
      >
        <.dm_icon name="ui:radar" class="w-5 h-5" />
        <span>Discovery</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/mdns/monitor"
        class={active?(@current_path, "/server/mdns/monitor")}
      >
        <.dm_icon name="ui:monitor-eye" class="w-5 h-5" />
        <span>Monitor</span>
      </.link>
    </li>
    <!-- Netboot -->
    <li class="nested-menu-title mt-4">Netboot</li>
    <li>
      <.link navigate="/server/netboot" class={active?(@current_path, "/server/netboot", :exact)}>
        <.dm_icon name="ui:bolt" class="w-5 h-5" />
        <span>Dashboard</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/netboot/devices"
        class={active?(@current_path, "/server/netboot/devices")}
      >
        <.dm_icon name="ui:devices" class="w-5 h-5" />
        <span>Devices</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/netboot/profiles"
        class={active?(@current_path, "/server/netboot/profiles")}
      >
        <.dm_icon name="ui:list-check" class="w-5 h-5" />
        <span>Boot Profiles</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/netboot/tftp"
        class={active?(@current_path, "/server/netboot/tftp")}
      >
        <.dm_icon name="ui:folder-network" class="w-5 h-5" />
        <span>TFTP Server</span>
      </.link>
    </li>
    <!-- Identity -->
    <li class="nested-menu-title mt-4">Identity</li>
    <li>
      <.link
        navigate="/server/identity"
        class={active?(@current_path, "/server/identity", :exact)}
      >
        <.dm_icon name="ui:key" class="w-5 h-5" />
        <span>Overview</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/identity/hosts"
        class={active?(@current_path, "/server/identity/hosts")}
      >
        <.dm_icon name="ui:monitor" class="w-5 h-5" />
        <span>All Hosts</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/identity/approvals"
        class={active?(@current_path, "/server/identity/approvals")}
      >
        <.dm_icon name="ui:check-circle" class="w-5 h-5" />
        <span>Pending Approvals</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/identity/tokens"
        class={active?(@current_path, "/server/identity/tokens")}
      >
        <.dm_icon name="ui:account-token" class="w-5 h-5" />
        <span>Tokens</span>
      </.link>
    </li>
    <li>
      <.link
        navigate="/server/identity/policies"
        class={active?(@current_path, "/server/identity/policies")}
      >
        <.dm_icon name="ui:shield-check" class="w-5 h-5" />
        <span>Policies</span>
      </.link>
    </li>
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

  defp active?(nil, _target), do: nil
  defp active?(current, target), do: if(String.starts_with?(current, target), do: "active")

  defp active?(nil, _target, _mode), do: nil

  defp active?(current, target, :exact),
    do: if(current == target, do: "active")
end
