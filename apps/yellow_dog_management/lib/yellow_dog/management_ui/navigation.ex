defmodule YellowDog.ManagementUI.Navigation do
  @moduledoc """
  Shared navigation outline and ownership of supported Management routes.

  Route ownership is independent of the selection returned by
  `YellowDog.ManagementUI.Hooks.CurrentPath.selection_for_path/1`.
  """

  alias YellowDog.ManagementUI.Hooks.CurrentPath
  alias YellowDog.ManagementUI.ServicePaths

  @sections [
    %{
      id: :nodes,
      label: "Node Management",
      path: "/management/servers",
      icon: "ui:server-network"
    },
    %{id: :data, label: "Data Configuration", path: "/management/dns/views", icon: "ui:database"},
    %{id: :monitoring, label: "Monitoring", path: "/management", icon: "ui:activity"},
    %{
      id: :system,
      label: "System Configuration",
      path: "/system/process-map",
      icon: "ui:settings"
    }
  ]

  @zone_suffixes [
    [],
    ["new"],
    ["import"],
    [:zone_id, "edit"],
    [:zone_id, "versions"],
    [:zone_id, "application"],
    [:zone_id, "records"],
    [:zone_id, "records", "new"],
    [:zone_id, "records", "bulk"],
    [:zone_id, "records", :rr_index, "edit"]
  ]

  @routes [
    {:data, :dns_views,
     [
       ["management", "dns", "views"],
       ["server", :server_id, "dns", "views"],
       ["server", :server_id, "dns", "views", :service_id],
       ["management", "zones", "new", "cloud"],
       ["management", "zones", :zone_id, "sync"],
       ["management", "dns", "forward-zones"]
     ] ++
       for(
         prefix <- [["management", "zones"], ["server", :server_id, "dns", "zones"]],
         suffix <- @zone_suffixes,
         do: prefix ++ suffix
       ) ++
       for(
         suffix <- [["new", "cloud"], ["forwarding"], [:zone_id, "sync"] | @zone_suffixes],
         suffix != ["new"],
         do: ["management", "dns", "views", :view_id, "zones" | suffix]
       )},
    {:data, :dns_acls,
     [
       ["management", "dns", "acl"],
       ["server", :server_id, "dns", "acl"],
       ["server", :server_id, "dns", "acl", :service_id]
     ]},
    {:data, :dns_policy, [["server", :server_id, "dns", "policy"]]},
    {:data, :dhcpv4_data, [["server", :server_id, "dhcpv4"]]},
    {:data, :dhcpv6_data, [["server", :server_id, "dhcpv6"]]},
    {:nodes, :workers, [["management", "servers"], ["server"]]},
    {:nodes, :enrollment, [["management", "servers", "enrollment"]]},
    {:nodes, :worker_services,
     [
       ["server", :server_id, "dashboard"],
       ["server", :server_id, "connection"],
       ["server", :server_id, "services"],
       ["server", :server_id, "services", "new"],
       ["server", :server_id, "services", :service_id, "edit"],
       ["server", :server_id, "targets"],
       ["server", :server_id, "targets", :revision],
       ["server", :server_id, "flow-audit"],
       ["server", :server_id, "dns"]
     ]},
    {:nodes, :config_targets, [["management", "config"]]},
    {:data, :proxy_rules, [["proxy-rules"]]},
    {:data, :ip_database, [["system", "ip-database"]]},
    {:data, :mac_database, [["system", "mac-database"]]},
    {:monitoring, :overview, [[], ["management"]]},
    {:monitoring, :events, [["management", "events"]]},
    {:monitoring, :tasks, [["system", "tasks"], ["system", "tasks", :task]]},
    {:monitoring, :logs,
     [["system", "logs"], ["system", "logs", "realtime"], ["system", "logs", "tasks"]]},
    {:monitoring, :tool_mac, [["tool", "mac"]]},
    {:monitoring, :tool_whois, [["tool", "whois"]]},
    {:monitoring, :tool_geoip, [["tool", "geoip"]]},
    {:system, :api_mcp, [["system", "integrations"]]},
    {:system, :certificates, [["system", "certificates"]]},
    {:system, :cloud_providers, [["system", "cloud-providers"]]},
    {:system, :backups, [["system", "backups"], ["system", "backups", "restore"]]},
    {:system, :process_map, [["system", "process-map"]]}
  ]

  def sections, do: @sections

  def section_for_path(path) do
    case owner_for_path(path) do
      {section, _item} -> section
      nil -> nil
    end
  end

  def item_for_path(path) do
    case owner_for_path(path) do
      {_section, item} -> item
      nil -> nil
    end
  end

  def groups(section, selection, current_path \\ nil)

  def groups(:nodes, selection, _current_path) do
    [
      group("Workers", [
        available(:workers, "Workers", "ui:server-network", "/management/servers"),
        available(
          :enrollment,
          "Enrollment policy",
          "ui:shield-lock",
          "/management/servers/enrollment"
        ),
        scoped(
          :worker_services,
          "Selected Worker",
          "ui:settings",
          selection,
          :server,
          :dashboard,
          "Select a Worker for identity, authentication and connections, DNS and Flow Audit settings, desired state, listen addresses and configuration targets."
        ),
        available(
          :config_targets,
          "Configuration history",
          "ui:history",
          "/management/config",
          "Prepared configuration targets and history; these do not establish applied runtime state."
        )
      ])
    ]
  end

  def groups(:data, selection, current_path) do
    acls_destination = service_destination(:dns_acl, selection, current_path)

    [
      group("DNS", [
        available(:dns_views, "Views", "ui:eye", "/management/dns/views"),
        contextual(
          :dns_acls,
          "ACLs / matching rules",
          "ui:shield-lock",
          selection,
          acls_destination,
          "/management/dns/acl"
        ),
        scoped(
          :dns_policy,
          "Resolution policy",
          "ui:settings",
          selection,
          :server,
          :dns_policy,
          "Select a Worker"
        )
      ]),
      group(
        "Service data",
        proxy_rules_items() ++
          [
            scoped(
              :dhcpv4_data,
              "DHCPv4",
              "ui:server-network",
              selection,
              :server,
              :dhcpv4,
              "Select a Worker"
            ),
            scoped(
              :dhcpv6_data,
              "DHCPv6",
              "ui:server-network",
              selection,
              :server,
              :dhcpv6,
              "Select a Worker"
            ),
            planned(:mdns_data, "mDNS data", "ui:wifi")
          ]
      ),
      group("Databases", [
        available(:ip_database, "IP Database", "ui:globe", "/system/ip-database"),
        available(:mac_database, "MAC Database", "ui:ethernet", "/system/mac-database")
      ])
    ]
  end

  def groups(:monitoring, _selection, _current_path) do
    [
      group("Observed state", [
        available(:overview, "Overview", "ui:dashboard", "/management"),
        planned(:node_status, "Node status", "ui:server-network"),
        planned(:service_status, "Service status", "ui:monitor-eye"),
        planned(:delivery_status, "Configuration delivery", "ui:cloud-sync")
      ]),
      group("History", [
        available(
          :tasks,
          "Tasks & history",
          "ui:list-check",
          "/system/tasks",
          "Existing task pages include task settings and execution history."
        ),
        available(:logs, "Logs", "ui:logs", "/system/logs"),
        available(:events, "Events and audit", "ui:timeline", "/management/events")
      ]),
      group("Network tools", [
        available(:tool_mac, "MAC lookup", "ui:ethernet", "/tool/mac"),
        available(:tool_whois, "Whois", "ui:search", "/tool/whois"),
        available(:tool_geoip, "GeoIP", "ui:globe", "/tool/geoip")
      ])
    ]
  end

  def groups(:system, _selection, _current_path) do
    [
      group("Management platform", [
        planned(:platform_settings, "Platform settings", "ui:settings"),
        available(:api_mcp, "API & MCP integration", "ui:api", "/system/integrations"),
        available(
          :certificates,
          "Certificate management",
          "ui:shield-lock",
          "/system/certificates"
        ),
        available(
          :cloud_providers,
          "Cloud Providers",
          "ui:cloud-sync",
          "/system/cloud-providers"
        ),
        planned(
          :platform_access,
          "Access & authentication",
          "ui:shield-lock"
        ),
        planned(:storage_retention, "Storage & retention", "ui:database")
      ]),
      group("Maintenance", [
        available(:backups, "Backups and restore", "ui:archive-restore", "/system/backups"),
        available(
          :process_map,
          "System diagnostics",
          "ui:process-tree",
          "/system/process-map"
        )
      ])
    ]
  end

  def groups(_section, _selection, _current_path), do: []

  defp proxy_rules_items do
    if YellowDog.Management.ProxyRules.enabled?() do
      [available(:proxy_rules, "Proxy Rules", "ui:list-check", "/proxy-rules")]
    else
      []
    end
  end

  defp owner_for_path(path) when is_binary(path) do
    segments = String.split(URI.parse(path).path || "/", "/", trim: true)

    Enum.find_value(@routes, fn {section, item, patterns} ->
      if Enum.any?(patterns, &matches?(&1, segments)), do: {section, item}
    end)
  end

  defp owner_for_path(_path), do: nil

  defp matches?([], []), do: true

  defp matches?([parameter | pattern], [_segment | segments]) when is_atom(parameter),
    do: matches?(pattern, segments)

  defp matches?([segment | pattern], [segment | segments]), do: matches?(pattern, segments)
  defp matches?(_pattern, _segments), do: false

  defp group(label, items), do: %{label: label, items: items}

  defp available(id, label, icon, path, description \\ nil),
    do: %{
      id: id,
      label: label,
      icon: icon,
      path: path,
      status: :available,
      description: description
    }

  defp planned(id, label, icon),
    do: %{
      id: id,
      label: label,
      icon: icon,
      path: nil,
      status: :planned,
      description: "#{label} is planned; no supported destination is available yet."
    }

  defp contextual(id, label, icon, {:server, server_id}, destination, fallback) do
    path =
      if ServicePaths.valid_server_id?(server_id),
        do: ServicePaths.server_path(server_id, destination),
        else: fallback

    available(id, label, icon, path)
  end

  defp contextual(id, label, icon, _selection, _destination, fallback),
    do: available(id, label, icon, fallback)

  defp scoped(id, label, icon, selection, type, destination, description) do
    path = scoped_path(selection, type, destination)

    %{
      id: id,
      label: label,
      icon: icon,
      path: path,
      status: if(path, do: :available, else: :requires_scope),
      description:
        description ||
          "Select a Worker to open #{label}."
    }
  end

  defp scoped_path({:server, id}, :server, destination) do
    if ServicePaths.valid_server_id?(id), do: ServicePaths.server_path(id, destination)
  end

  defp scoped_path(_selection, _type, _destination), do: nil

  defp service_destination(destination, {:server, _id} = selection, path) when is_binary(path) do
    segments = String.split(URI.parse(path).path || "/", "/", trim: true)

    with ^selection <- CurrentPath.selection_for_path(path),
         ["server", _worker, "dns", kind, service] when kind in ["views", "acl"] <- segments do
      service_id = URI.decode(service)
      scoped_destination = {service_destination_name(destination), service_id}
      {:server, server_id} = selection
      ServicePaths.server_path(server_id, scoped_destination)
      scoped_destination
    else
      _ -> destination
    end
  rescue
    ArgumentError -> destination
  end

  defp service_destination(destination, _selection, _path), do: destination
  defp service_destination_name(:dns_acl), do: :dns_acl_service
end
