# Proxy rules

Yellow Dog Management can compile GFWList and two local domain lists into a single generation of subscription files. The `yellow_dog_proxy_rules` library has no application callback. Management starts the pipeline and the telemetry bridge only when enabled. The Worker release does not include this library. Enabling it does not change DNS forwarding, access lists or Worker configuration.

## Enable and migrate

1. Choose one Management instance as the writer for the source files and snapshots. On Linux, install `inotify-tools` for the file watcher. The Management container includes it.
2. Create a private writable directory at `/var/lib/yellow-dog/proxy-rules` with `local` and `state` subdirectories. For a container, mount the directory persistently. Run Management with read and write access to both directories. Admin edits use a temporary file and an atomic rename in the same directory.
3. Copy the two plain text files from the paths in the previous deployment’s `[proxy_rules]` section to `local/proxy-list.txt` and `local/direct-list.txt`. Preserve comments and use regular files. For a new installation start with two empty files. Serialize external edits with dashboard writes. Start with an empty state directory so Management rebuilds its own snapshots.
4. Set `YELLOW_DOG_MANAGEMENT_PROXY_RULES_ENABLED=1` and restart Management. The deployment must be able to reach the configured upstream. Set `YELLOW_DOG_MANAGEMENT_PROXY_RULES_PUBLIC_URL` to an HTTP(S) origin without a trailing slash if subscribers use a different origin. It only changes the links displayed in the dashboard.
5. Open **Service data → Proxy Rules** at `/proxy-rules`. Check that both local inputs and the remote source have loaded. Verify a download and a conditional request, then update clients to use the new origin. The old service has no redirect.

The dashboard and source viewer require a Management session with both `config:read` and `ui:admin`. Raw source pages at `/proxy-rules/sources/{gfwlist,local-proxy,local-direct}` are private and uncached. Once enabled, **the compiled downloads are public on the Management listener**, including domains from local files. If subscribers access a separate gateway, expose only the download routes there. Keep the console and source routes on the protected Management origin.

With the feature disabled (the default), no fetch, watcher or compilation starts. The navigation entry is hidden and download routes return 404. Disabling it and restarting leaves the files intact.

## Deployment settings

Prefix every variable in this table with `YELLOW_DOG_MANAGEMENT_PROXY_RULES_`. Time values are milliseconds. The default public origin is the Management resource origin. Invalid settings prevent the enabled pipeline from starting.

| Variable | Default | Purpose |
| --- | --- | --- |
| `ENABLED` | `false` | Accepts `true`, `false`, `1` and `0`. |
| `PUBLIC_URL` | Management resource | Base URL shown to operators. |
| `SOURCE_URL` | `https://raw.githubusercontent.com/gfwlist/gfwlist/master/gfwlist.txt` | Base64 GFWList feed. |
| `REMOTE_REFRESH_INTERVAL` | `86400000` | Refresh after success. |
| `REMOTE_CONNECT_TIMEOUT` | `5000` | Connection timeout. |
| `REMOTE_RECEIVE_TIMEOUT` | `30000` | Response timeout. |
| `REMOTE_MAX_BODY_SIZE` | `10000000` | Encoded response limit in bytes, at most 64 MiB. |
| `RETRY_MIN_INTERVAL` | `5000` | Initial retry delay. |
| `RETRY_MAX_INTERVAL` | `300000` | Maximum retry delay. |
| `RETRY_JITTER` | `true` | Randomize retry delays. |
| `LOCAL_PROXY_LIST_PATH` | `/var/lib/yellow-dog/proxy-rules/local/proxy-list.txt` | Proxy domains. |
| `LOCAL_DIRECT_LIST_PATH` | `/var/lib/yellow-dog/proxy-rules/local/direct-list.txt` | Direct domains. |
| `LOCAL_WATCH_DEBOUNCE` | `500` | Delay after a local file event. |
| `LOCAL_RECONCILIATION_INTERVAL` | `60000` | Check for missed file events. |
| `STATE_DIRECTORY` | `/var/lib/yellow-dog/proxy-rules/state` | Durable source and artifact snapshots. |
| `CACHE_CONTROL` | `public, max-age=3600` | Cache policy for the six fixed downloads. |
| `UNSUPPORTED_RULE_SAMPLE_LIMIT` | `20` | Retain up to 1,000 samples without truncating counts. |

## Publishing and recovery

Each admin form adds one domain per line. A leading dot or `*.` is optional. The entire batch must validate before the file changes. Duplicate entries are skipped. A domain may appear in both lists. Configure consumers to evaluate the direct list first.

On startup, the last complete generation can be served as stale while the remote feed is revalidated. **Refresh remote source** starts an asynchronous fetch. Failed refreshes retain the previous generation. Without a complete generation, download requests return 503. The console shows source freshness, generation, diagnostics and the last error. Telemetry events use the prefix `[:yellow_dog, :proxy_rules]`.

## Subscription URLs

| Request path | Output |
| --- | --- |
| `/api/proxy-rules/proxy-list/{raw,squid,clash}` | Domains to proxy. |
| `/api/proxy-rules/direct-list/{raw,squid,clash}` | Direct exceptions. |
| `/rules/zeroomega/switchy` | Switchy conditions with negated direct rules. |
| `/rules/zeroomega/switchy?mode=result&match_profile=squid&default_profile=direct` | Conditions with named profiles. |
| `/rules/zeroomega/pac?proxy=proxy.example.org:3128` | PAC script that checks direct rules first and defaults to `DIRECT`. |

Raw emits bare domains, Squid adds a leading dot, and Clash emits `DOMAIN-SUFFIX` rules. Switchy defaults to binary mode. Profile names are limited to 256 bytes each. Encode spaces as `%20`. Duplicate parameters, literal plus signs and malformed escapes are rejected. PAC accepts a hostname, IPv4 address or bracketed IPv6 address with a port from 1 to 65535.

Use GET or HEAD. Responses include `ETag`, `Last-Modified`, `Cache-Control` and `X-Proxy-Rules-Generation`. Send the ETag as `If-None-Match` to revalidate. A matching representation returns 304 with an empty body. ZeroOmega responses use `no-cache`.

## Verification

Run `mix cmd --app yellow_dog_proxy_rules mix test` for the core suite and `node --test apps/yellow_dog_management/test/proxy_rules_source_viewer_test.mjs` for the viewer. Management integration tests use the normal disposable PostgreSQL harness and an isolated directory for each pipeline. The benchmark uses the vendored fixture and runs without starting Management.

```sh
devenv shell -- mix run --no-start apps/yellow_dog_proxy_rules/bench/proxy_rules_benchmark.exs 5
```
