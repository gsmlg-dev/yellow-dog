# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

YellowDogConsole is the Phoenix LiveView web console for managing and monitoring YellowDog network services (DNS, mDNS, DHCPv4, DHCPv6). It uses the DuskMoon design system (`@duskmoon-dev/core` + `duskmoon_phoenix`) and DuskmoonBundler for JavaScript/CSS bundling.

This is retained source outside the supported Management/Worker root build.
Its development and test listener definitions select `Gaoxy.PhoenixAdapter`,
limit active requests with `limits: %{max_active: 128}`, and list the existing
LiveView and Server WebSocket transport paths explicitly. These source
settings do not enable the Console in either supported product.

## Common Commands

```bash
# Start the Phoenix server (development mode)
mix phx.server
# Or with IEx for debugging
iex -S mix phx.server

# Visit http://localhost:4270

# Run tests
mix test

# Run a specific test file
mix test test/yellow_dog/console/live/settings_live_test.exs

# Run tests matching a pattern
mix test --only capture_log

# Build assets (DuskmoonBundler)
mix assets.build

# Build production assets
mix assets.deploy

# Setup dependencies and assets
mix setup

# Format code
mix format

# Lint with Credo
mix credo --strict
```

## Architecture

### Module Pattern
Use `YellowDog.Console` for the entrypoint with these uses:
- `use YellowDog.Console, :controller` - Controllers
- `use YellowDog.Console, :live_view` - LiveViews
- `use YellowDog.Console, :live_component` - LiveComponents
- `use YellowDog.Console, :html` - Function components

All views auto-import `DuskmoonPhoenix.Component` (`dm_*` components). Existing pages also import `YellowDog.Console.CoreComponents` for project-specific helpers during the component migration.

### Directory Structure
```
lib/yellow_dog/console/
├── application.ex            # Application supervisor
├── endpoint.ex              # Phoenix endpoint
├── router.ex                # Routes definition
├── components/
│   ├── core_components.ex   # Legacy project helpers still used by existing pages
│   └── layouts.ex           # Layout components (app, navbar, sidebar)
├── live/
│   ├── dashboard_live.ex    # Service overview
│   ├── dns_live/           # DNS management pages
│   ├── dhcpv4_live/        # DHCPv4 management pages
│   ├── dhcpv6_live/        # DHCPv6 management pages
│   ├── mdns_live/          # mDNS management pages
│   ├── settings_live.ex    # Configuration settings
│   ├── diagnostics_live/   # Service diagnostics
│   ├── logs_live.ex        # Real-time logs
│   └── process_map_live.ex # Process visualization
├── diagnostics/            # Protocol-specific diagnostic clients
├── settings/               # Configuration data structures
├── services/               # Service introspection
└── plugs/                  # Authentication and rate limiting
```

### UI Design System

**Stack:**
- `@duskmoon-dev/core` — CSS component library (TailwindCSS v4 plugin, MD3 color system)
- `duskmoon_phoenix` — Phoenix HEEX components (`dm_*` prefix)
- `@duskmoon-dev/elements` — Custom elements (`<el-dm-*>`)

**Themes:** `sunshine` (light) / `moonlight` (dark), set via `data-theme` attribute on `<body>`.

**Icons:** Use DuskMoon originals through `<.dm_icon name="ui:home" />` and canonical `ui:` IDs in menus. Request missing icons in `duskmoon-dev/design` through the upstream issue workflow. Do not copy SVGs or use third-party icon sets.

**Color tokens:**
- Surfaces: `bg-surface`, `bg-surface-container`, `bg-surface-container-high`
- Text: `text-on-surface`, `text-on-surface-variant`
- Borders: `border-outline`, `border-outline-variant`
- Semantic: `text-primary`, `text-secondary`, `text-success`, `text-error`, `text-warning`, `text-info`

**Components (from duskmoon_phoenix):**
```heex
<.dm_btn variant="primary" size="md">Save</.dm_btn>
<.dm_card variant="bordered"><:title>Title</:title>Content</.dm_card>
<.dm_icon name="ui:home" class="w-6 h-6" />
<.dm_navbar><:start>...</:start><:end>...</:end></.dm_navbar>
<.dm_theme_switcher id="theme-toggle" />
<.dm_modal id="my-modal"><:trigger>...</:trigger><:body>...</:body></.dm_modal>
<.dm_tab id="tabs" active_tab_index={0}><:tab name="a">A</:tab><:tab_content name="a">...</:tab_content></.dm_tab>
```

**Project helpers still provided by CoreComponents:**
```heex
<.stat title="..." value="..." desc="..." />
<.badge color="success" size="sm">Active</.badge>
<.card title="..."><:actions>...</:actions></.card>
<.modal id="..." title="..." show={@show}>...</.modal>
<.table id="..." rows={@items}><:col :let={item} label="Name">{item.name}</:col></.table>
<.progress value={50} color="success" />
<.status_indicator status="running" label="..." pulse />
```

Modal helpers: `show_modal(id)`, `hide_modal(id)` (use `dialog-backdrop-show` class).

### Layout System
Phoenix 1.8 function component layouts in `layouts.ex`:
- `root.html.heex` - HTML skeleton (in `layouts/` directory)
- `app/1` - Main app layout with drawer navigation
- `navbar/1` - Top navigation bar with theme switcher
- `sidebar/1` - Collapsible sidebar using `nested-menu` CSS classes
- `flash_group/1` - Flash message display

### LiveView Patterns
1. **Page wrapper**: Always wrap LiveView content in `<Layouts.app flash={@flash}>`:
   ```heex
   def render(assigns) do
     ~H"""
     <Layouts.app flash={@flash}>
       <!-- Page content here -->
     </Layouts.app>
     """
   end
   ```
2. **Tab navigation with URL routes**: Each tab is a separate route
3. **Form validation**: Use Ecto changesets with `YellowDog.Console.Validators`
4. **Real-time updates**: Subscribe to PubSub topics in `mount/3` when `connected?(socket)`
5. **Modal forms**: Control visibility with socket assigns (e.g., `@show_form`)
6. **Configuration persistence**: Use `ConfigManager` for TOML config file operations

### JavaScript Hooks
Located in `assets/js/app.js`:
- Duskmoon hooks: `ThemeSwitcher`, `PageHeader`, `Spotlight` (from `duskmoon_phoenix/hooks`)
- Custom hooks: `CopyToClipboard`, `CsvDownload`, `LogAutoScroll`

## Testing Patterns

### LiveView Tests
```elixir
use YellowDog.Console.ConnCase, async: false
import Phoenix.LiveViewTest

test "mounts successfully", %{conn: conn} do
  {:ok, view, html} = live(conn, ~p"/settings")
  assert html =~ "Service Settings"
  assert has_element?(view, "a[href='/settings/dns']")
end

test "validates form", %{conn: conn} do
  {:ok, view, _html} = live(conn, ~p"/settings")
  html = view
    |> form("form", service_configuration: %{listen: "invalid"})
    |> render_change()
  assert html =~ "must be a valid IP address"
end
```

### Test Setup with Temporary Config
```elixir
setup do
  config_path = Path.join(System.tmp_dir!(), "test_config_#{:rand.uniform(100_000)}.toml")
  File.write!(config_path, default_config)
  Application.put_env(:yellow_dog_console, :config_path, config_path)
  on_exit(fn -> File.rm_rf(config_path) end)
  %{config_path: config_path}
end
```

## Asset Building

Uses DuskmoonBundler for JavaScript and CSS bundling:
- Entry point: `assets/js/app.js`
- CSS entry: `assets/css/app.css`
- Output: `priv/static/assets/`

On x86-64 GNU/Linux, the precompiled Vize library in Bundler 10.1.18 needs
[glibc 2.43 or newer](https://github.com/duskmoon-dev/duskmoon-bundler/issues/9#issuecomment-6396025627).
The repository's `devenv shell` uses Erlang with glibc 2.44 from Nixpkgs 26.11.
Check the libc used by Erlang when updating this input. It can differ from the
host's libc. Run `mix assets.build` to verify native CSS compilation.

```bash
# Development build
mix assets.build
# Production build (minified + digested)
mix assets.deploy
# Install npm packages
mix npm.install
```

## Key Dependencies

- `phoenix` ~> 1.8, `phoenix_live_view` ~> 1.0
- `gaoxy_http` ~> 0.16 (HTTP server), with `Gaoxy.PhoenixAdapter`
- `websock_adapter` ~> 0.16 from Hex `gaoxy_websock_adapter` (`override: true`)
- `duskmoon_phoenix` ~> 2.8 with `duskmoon_icons`
- `duskmoon_bundler_runtime` ~> 10.1, `duskmoon_bundler` ~> 10.1 (runtime in dev and test)
- `@duskmoon-dev/core`, `@duskmoon-dev/elements`, `@duskmoon-dev/css-art`, `@duskmoon-dev/art-elements` (npm)
- In-umbrella: `yellow_dog`, `yellow_dog_mdns`, `yellow_dog_dhcpv4`, `yellow_dog_dhcpv6`, `yellow_dog_dns`
