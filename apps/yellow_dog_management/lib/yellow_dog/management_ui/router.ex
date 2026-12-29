defmodule YellowDog.ManagementUI.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug YellowDog.ManagementUI.AccessPlug
    plug :fetch_live_flash
    plug :protect_from_forgery
    plug :put_root_layout, html: {YellowDog.ManagementUI.Layouts, :root}

    plug :put_secure_browser_headers, %{
      # TODO(upstream): duskmoon-dev/phoenix-duskmoon-ui#172
      # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#172
      "content-security-policy" =>
        "default-src 'none'; script-src 'self'; script-src-attr 'unsafe-hashes' 'sha256-NaIeMghFEg+ph81F//6Bd2P0/9dHc/y2X7leoJ7MLmA='; connect-src 'self'; style-src 'self'; style-src-attr 'unsafe-inline'; img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'; form-action 'self'"
    }
  end

  pipeline :rule_sources do
    plug :fetch_query_params
    plug :accepts, ["json"]
    plug :fetch_session
    plug YellowDog.ManagementUI.AccessPlug
  end

  scope "/", YellowDog.ManagementUI do
    get "/api/proxy-rules/:list/:format", ProxyRulesController, :show
    get "/rules/zeroomega/switchy", ProxyRulesController, :switchy
    get "/rules/zeroomega/pac", ProxyRulesController, :pac
  end

  scope "/", YellowDog.ManagementUI do
    pipe_through :rule_sources

    get "/proxy-rules/sources/:source", ProxyRulesSourceController, :show
  end

  scope "/", YellowDog.ManagementUI do
    pipe_through :browser

    live_session :management,
      on_mount: [
        {YellowDog.ManagementUI.Hooks.Authorization, :default},
        {YellowDog.ManagementUI.Hooks.CurrentPath, :default}
      ],
      layout: false do
      live "/", OverviewLive, :overview
      live "/management", OverviewLive, :overview
      live "/management/servers/enrollment", WorkersLive, :enrollment
      live "/management/servers", WorkersLive, :index
      live "/management/events", EventsLive, :index
      live "/management/config", ConfigLive, :index
      live "/management/dns/acl", DnsAclsLive, :selector
      live "/management/dns/views", ResourceViewsLive, :index
      live "/management/dns/views/:view_id/zones", ZonesLive, :index
      live "/management/dns/views/:view_id/zones/new/cloud", CloudDnsLive, :new
      live "/management/dns/views/:view_id/zones/import", ZoneImportLive, :import
      live "/management/dns/views/:view_id/zones/forwarding", ForwardZonesLive, :index
      live "/management/dns/views/:view_id/zones/:zone_id/sync", CloudDnsLive, :sync
      live "/management/dns/views/:view_id/zones/:zone_id/edit", ZonesLive, :edit
      live "/management/dns/views/:view_id/zones/:zone_id/versions", ZonesLive, :versions
      live "/management/dns/views/:view_id/zones/:zone_id/application", ZonesLive, :application
      live "/management/dns/views/:view_id/zones/:zone_id/records", RecordsLive, :index
      live "/management/dns/views/:view_id/zones/:zone_id/records/new", RecordsLive, :new
      live "/management/dns/views/:view_id/zones/:zone_id/records/bulk", RecordsLive, :bulk

      live "/management/dns/views/:view_id/zones/:zone_id/records/:rr_index/edit",
           RecordsLive,
           :edit

      live "/management/dns/forward-zones", ForwardZonesLive, :index
      live "/server", WorkersLive, :index
      live "/server/:server_id/dashboard", WorkerLive, :show
      live "/server/:server_id/connection", WorkerLive, :connection
      live "/server/:server_id/services/new", WorkerLive, :new_service
      live "/server/:server_id/services/:service_id/edit", WorkerLive, :edit_service
      live "/server/:server_id/services", WorkerLive, :services
      live "/server/:server_id/flow-audit", WorkerLive, :flow_audit
      live "/server/:server_id/dhcpv4", WorkerLive, :dhcpv4
      live "/server/:server_id/dhcpv6", WorkerLive, :dhcpv6
      live "/server/:server_id/targets/:revision", WorkerLive, :target
      live "/server/:server_id/targets", WorkerLive, :targets
      live "/server/:server_id/dns", WorkerLive, :dns
      live "/server/:server_id/dns/policy", WorkerLive, :dns_policy
      live "/server/:server_id/dns/acl", DnsAclsLive, :selector
      live "/server/:server_id/dns/acl/:service_id", DnsAclsLive, :index
      live "/server/:server_id/dns/views", DnsViewsLive, :selector
      live "/server/:server_id/dns/views/:service_id", DnsViewsLive, :index
      live "/management/zones", ZonesLive, :index
      live "/management/zones/new", ZonesLive, :new
      live "/management/zones/import", ZoneImportLive, :import
      live "/management/zones/new/cloud", CloudDnsLive, :new
      live "/management/zones/:zone_id/sync", CloudDnsLive, :sync
      live "/management/zones/:zone_id/edit", ZonesLive, :edit
      live "/management/zones/:zone_id/versions", ZonesLive, :versions
      live "/management/zones/:zone_id/application", ZonesLive, :application
      live "/management/zones/:zone_id/records", RecordsLive, :index
      live "/management/zones/:zone_id/records/new", RecordsLive, :new
      live "/management/zones/:zone_id/records/bulk", RecordsLive, :bulk
      live "/management/zones/:zone_id/records/:rr_index/edit", RecordsLive, :edit
      live "/server/:server_id/dns/zones", ZonesLive, :index
      live "/server/:server_id/dns/zones/new", ZonesLive, :new
      live "/server/:server_id/dns/zones/import", ZoneImportLive, :import
      live "/server/:server_id/dns/zones/:zone_id/edit", ZonesLive, :edit
      live "/server/:server_id/dns/zones/:zone_id/versions", ZonesLive, :versions
      live "/server/:server_id/dns/zones/:zone_id/application", ZonesLive, :application
      live "/server/:server_id/dns/zones/:zone_id/records", RecordsLive, :index
      live "/server/:server_id/dns/zones/:zone_id/records/new", RecordsLive, :new
      live "/server/:server_id/dns/zones/:zone_id/records/bulk", RecordsLive, :bulk
      live "/server/:server_id/dns/zones/:zone_id/records/:rr_index/edit", RecordsLive, :edit
      live "/proxy-rules", ProxyRulesLive, :index
      live "/tool/mac", ToolsLive.MacLive, :index
      live "/tool/whois", ToolsLive.WhoisLive, :index
      live "/tool/geoip", ToolsLive.GeoipLive, :index
      live "/system/logs", LogsLive, :index
      live "/system/logs/realtime", LogsLive, :realtime
      live "/system/logs/tasks", TasksLive, :logs
      live "/system/tasks", TasksLive, :index
      live "/system/tasks/:task", TasksLive, :show
      live "/system/backups", BackupsLive, :index
      live "/system/backups/restore", BackupsLive, :restore
      live "/system/process-map", ProcessMapLive, :index
      live "/system/integrations", IntegrationsLive, :index
      live "/system/certificates", CertificatesLive, :index
      live "/system/cloud-providers", CloudProvidersLive, :index
      live "/system/ip-database", IpDatabaseLive, :index
      live "/system/mac-database", MacDatabaseLive, :index
    end
  end

  forward "/api/v1", YellowDog.Management.HTTPAPI
  forward "/mcp", YellowDog.Management.MCP
  forward "/.well-known", YellowDog.Management.ResourceMetadata
  forward "/", YellowDog.Management.Web
end
