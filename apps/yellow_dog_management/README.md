# Independent Yellow Dog Management (Phase 1 Track A)

Management owns editable DNS data in PostgreSQL and publishes complete confirmed
configuration. Workers actively connect over a WebSocket, authenticate with their
own tokens in the channel join payload, receive pushed targets and report runtime
observations. Network services execute on Worker.

Management owns configuration authoring; network services run exclusively on
Worker. Netboot provisioning and Identity enrollment/trust authority belong to
Worker, not Management. A future configuration UI does not transfer ownership of
those services or their observed state to Management. After architecture
verification, the user authorized source-only UI migration for later redesign.

### UI source for redesign

Original UI source is migrated directly into the compiled
`lib/yellow_dog/management_ui/redesign/` tree under `ManagementUI.Redesign`,
without overwriting existing native pages. It includes the full current/original
page source union, shared components, helpers, forms and frontend source. No old
backend, authentication, service runtime or route compatibility layer is connected.
Compilation/runtime failure is accepted for this transfer; full functional
redesign and Worker runtime health remain separate work. Exact provenance and
source-only checks are in `docs/phase1/ui-source-migration.md` and its JSON manifest.

## Integrated shared baseline

Management and Worker now depend on `apps/yellow_dog_config_spec/` in the normal
umbrella. PostgreSQL dependencies are in the root lockfile. No documentation patch
or temporary source assembly is required. From the repository root in devenv:

```sh
mix deps.get
MIX_ENV=prod mix release yellow_dog_management
```

For the dedicated architecture gate (no database or service/UI acceptance):

```sh
devenv shell -- scripts/e2e/architecture_smoke.sh
```

`devenv shell -- docs/phase1/prepare-validation.sh /tmp/yellow-dog-management-build`
optionally selects build output at `/tmp/yellow-dog-management-build/_build/prod/`
and prints the release binary path. It builds the same checkout, not a copied
source assembly, and is not an acceptance gate. Historical Track A reports remain
historical evidence, not proof of current cross-product interoperability.

## Asset build

Management uses DuskmoonBundler for Tailwind CSS and the LiveView client.
`devenv up`, `mix management.run`, Management tests and the Management release
build the assets automatically. To rebuild after editing HEEx, CSS or JavaScript,
run these commands from the repository root.

```sh
devenv shell -- mix deps.get
devenv shell -- mix assets.build
```

Edit `assets/app.js`, its imports and `assets/management.css`. The stylesheet
declares the Management and DuskMoon sources to scan. The client imports Phoenix
and LiveView from the locked Hex packages. Commit source and lockfile changes.
Git ignores the generated `priv/static/management.css` and
`priv/static/management-live.js`.

`mix assets.setup` uses the Elixir task `mix npm.ci` from `duskmoon_npm` to
install the root `package-lock.json` without changing it. For an intentional
manifest update, run `devenv shell -- env MIX_ENV=assets mix npm.install`.
`mix assets.build` and `mix assets.deploy` both include setup. The native tools
run in `MIX_ENV=assets` and stay out of both releases. On GNU/Linux, use the
repository's devenv or a builder with [glibc 2.43 or newer](https://github.com/duskmoon-dev/duskmoon-bundler/issues/9#issuecomment-6396025627).
Docker and Nix build the files separately and pass their directory to the release
through `YELLOW_DOG_MANAGEMENT_ASSETS`. Worker builds skip this step.

Asset builds and the running services need no Node.js, Bun or npm CLI.
The JavaScript tests, browser driver, Redocly and MCP SDK still use Node.js.

Use `<.dm_icon name="ui:search" />` and canonical `ui:` menu IDs from the
[Duskmoon UI icon catalog](https://duskmoon-dev.github.io/design/icons/).
The [original icons](https://github.com/duskmoon-dev/design/tree/main/icons/ui)
by Duskmoon design / OpenAI are licensed under
[CC BY-NC-ND 4.0](https://creativecommons.org/licenses/by-nc-nd/4.0/).
Request missing artwork in the design repository. The network, monitoring,
identity and database icons from [design#14](https://github.com/duskmoon-dev/design/issues/14)
are included in [DuskMoon Web 2.8.0](https://github.com/duskmoon-dev/duskmoon-web/issues/18).

## Console page migration

The default UI is now Phoenix LiveView, using the original Console's DuskMoon
navigation, sidebar, theme switcher, and shared components under the independent
`YellowDog.ManagementUI` namespace. It does not start or depend on the Console app
or its legacy Agents. `/management`, `/server`, and the DNS Zone routes adapt
existing PostgreSQL domain operations rather than calling a legacy Server.
Logical Worker service configuration, version assignments, prepared targets,
TOML export, and `/management/events` remain available without a live Worker.
Worker presets remain descriptive metadata in the Worker editor;
there is no separate Management Profiles page. Worker is the only node type.
Worker registration requires only a name and defaults descriptive `profile_name`
metadata to `custom`. Dashboard editing retains the six Server catalog profiles.
Profile edits use the existing Worker revision CAS and never change capabilities,
services, assignments, immutable targets or historical TOML exports. They do not
enable the services described by a preset. Arbitrary Worker metadata editing is
not implemented.

Focused metadata and registration tests use disposable PostgreSQL:

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh mix do --app yellow_dog_management cmd mix test test/worker_profiles_test.exs test/worker_profiles_live_test.exs
```

The release check covers registration/reset, persisted display/editing, concurrent
CAS and invalid-profile rejection, immutable export preservation and SIGKILL
recovery, with desktop/mobile styling and no-login checks.

Acceptance preserves and redevelops original business functions, not old routes,
exact API payloads, legacy identifiers or software-version compatibility. Legacy
redirects, the reserved `settings` escape workaround and the old static workspace
are removed. Worker navigation uses explicit registered identity; it must never
infer a selection from existing records or query parameters.
Global Zone, record and import pages ignore query-only identity parameters;
scoped pages derive Worker/Zone/record IDs from the matched path, including when
queries contain conflicting scalar, list or map values. Unknown scoped Workers
cannot mutate shared Zones. Wider service functions remain pending;
their historical URLs are not current functionality promises.

`/management/config` lists every immutable prepared target revision, its genuine
digest, preparation time and Worker link directly from PostgreSQL. It does not
load plan bodies to render the history or infer application, failure or rollback
observations. Genuine runtime observations remain unknown.

### Named DNS ordered-rule ACL data

`/server/:server_id/dns/acl` selects an existing DNS Service explicitly; it never
infers the first Service, even for a single-Service Worker. Its scoped page at
`/server/:server_id/dns/acl/:service_id` persists named ACLs, edits/renames them,
confirms deletion and performs read-only refresh. Names, descriptions and ordered
`allow|deny` rules use native UUID identity, independent revision CAS,
PostgreSQL constraints and the existing audit/idempotency transaction.
The API is `/api/workers/:worker_id/dns-services/:service_id/acls`, with optional
`/:id` for an individual record. Commands are `create_dns_acl`, `update_dns_acl`
and `delete_dns_acl`. Names are 1–128 ASCII identifier characters; each ACL
contains at most 128 rules and 128 total IP/CIDR entries. Exact IPs normalize to
host CIDRs. Each rule matches networks, uppercase ISO countries, or explicit
`any`; mixed rules keep their order. Empty lists/network sets stay empty, never
catch-all. Country values normalize within their own rule only. Descriptions
are limited to 255 Unicode codepoints. No old flat-payload adapter is retained.

The multiline editor uses one rule per line: `deny networks 192.0.2.7`,
`allow countries CA, US`, or `deny any`. Inline validation retains rejected
fields. Country search/checkboxes/badges append an explicit country rule without
discarding typed rules. Built-in recipes (`any`, `none`, `localhost`, `localnets`)
fill an empty editor only; they persist as ordinary rules, not global references.
Name/description search filters the list; CSV exports all ACLs in the selected
Service regardless of the filter, with spreadsheet-safe escaping.

These are desired metadata only: no ACL attachment, enforcement or WorkerPlan
export is claimed. Existing Worker revisions, services, assignments and immutable
DNS history/export remain unchanged. View ACL editing/attachment,
actual first-match evaluation, Geo matching and enforcement
remain pending; rich desired-data CRUD is not full ACL execution parity.
No software-version compatibility layer is introduced.

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh mix do --app yellow_dog_management cmd mix test test/dns_acls_test.exs test/dns_acls_live_test.exs test/dns_acls_web_test.exs
devenv shell -- scripts/e2e/phase1_postgres.sh scripts/e2e/management_dns_acls.sh
```

The scoped release check uses actual Chromium, independent concurrent HTTP/PG
requests and SIGKILL recovery to verify desired CRUD, confirmation/cancellation,
validation, scoped isolation, immutable export preservation and desktop/mobile
no-login UI. It does not test or imply ACL execution.

### Worker-only node domain

The cancelled Netman product, Agent, node/configuration/version schemas and
UI/API entries have been removed. `/management/netman`, `/netman/...` and
`/api/netmans/...` return 404; generic commands reject retired operations.
The cleanup migration is reviewed and verified only against disposable databases;
see [schema cleanup and retained boundaries](../../docs/phase1/netman-removal.md).
Retained DHCP client/Resolved libraries have not been implemented in Worker.

### DNS Zone editing

Zone draft forms validate current SOA/NS/A content on change through the same
pure ConfigSpec contract as Domain. Invalid candidates show field paths/messages
and disable Save; adding/removing rows revalidates while retaining entered fields.
Validation and cancellation write no drafts or audit/idempotency receipts.
Submission remains independently validated with the editor's original revision;
history refresh does not rebase unsaved edits or alter immutable exports.

`/management/zones/:zone_id/records` and matching Worker-scoped routes provide
SOA/NS/A record creation, editing, deletion, live bulk preview and atomic JSON
bulk append. Bulk input is a nonempty array of canonical record objects, limited
to 1 MiB. The pure shared validator checks the complete existing-plus-appended
candidate, including its 1024-record limit, before showing canonical appended
rows, per-type counts, total count and original draft revision. Preview writes
no business data or audit receipts. Append requires the exact reviewed source
and original revision; invalid input clears the preview, and concurrent edits
are rejected without rebasing or retrying. All updates leave confirmed versions
unchanged. BIND bulk preview/import remains blocked by upstream parser issues,
not implemented by this canonical-JSON editor.
`/management/zones/import` accepts a complete exported WorkerPlan TOML (1 MiB
maximum), validates it through the shared ConfigSpec, previews its DNS resources,
and imports one selected Zone into a new audited draft. It does not confirm a
version, assign it to the selected Worker, or apply anything to a runtime. Name
conflicts never replace an existing Zone. Provider-source import and other
original record types remain pending.

Track business-function coverage and pending backend work in
`docs/phase1/ui-migration-matrix.md`; its historical route/action inventory is
reference-only. Retaining a menu entry or passing unrelated checks does not
complete a function. In particular, DHCP/mDNS/Netboot/Identity runtime
observations cannot be fabricated or obtained by reconnecting legacy Agents.
Control/operations proposals remain designs, not implemented features. Ordinary
PostgreSQL additions have no blanket table-approval requirement; unresolved
ownership and shared-contract decisions still need coordination. Explicit Mnesia,
shared-protocol and global-loading confirmation rules remain applicable.

### Management logs and GeoIP artifacts

`/system/logs/realtime` observes actual OTP Logger events from the Management VM
and its dependencies. It supports application/severity filters, retained-message
search, metadata expansion, pause/resume, view-only clearing and CSV download.
The process-local replay retains 1,000 entries and resets on restart; paused views
retain at most 500 pending entries and display the dropped count. Logger's primary
level still controls which events exist; the page cannot recover filtered-out
debug events. Worker/service logs remain pending. Task logs read real PostgreSQL
job attempts, errors and immutable artifact-selection receipts.

`/tool/geoip` reads real MMDB artifacts through the pure `mmdb2_decoder` library.
Configure optional paths before startup:

```sh
export YELLOW_DOG_MANAGEMENT_GEOIP_CITY_PATH=/absolute/path/city.mmdb
export YELLOW_DOG_MANAGEMENT_GEOIP_COUNTRY_PATH=/absolute/path/country.mmdb
```

Unset paths leave their fixed slots unconfigured, without blocking startup.
Relative paths resolve against the process working directory. The IP Database
page at `/system/ip-database` inspects actual metadata and file information,
reloads configured files, and unloads in-memory snapshots after confirmation.
Unloading leaves the file on disk; Reload restores it. Loading is asynchronous,
limited to 256 MiB and 30 seconds. An invalid replacement preserves the last valid
snapshot. These disposable artifacts are not PostgreSQL business configuration.
Queue IP City/Country directly enqueues the corresponding durable synchronization
task; Sync History opens its actual job history. Queueing reports a real job ID,
not successful completion, and does not enable schedules or reload the lookup
snapshot. Task identity and download source are server-controlled. The bundled
synthetic MaxMind fixture is for tests only, never a development database default.

`/system/mac-database` uses a Management-owned runtime OUI snapshot, shared with
`/tool/mac`. The default source is the actual compiled `yellow_dog_mac` dataset. Set
`YELLOW_DOG_MANAGEMENT_MAC_DATABASE_PATH` before startup to load a local Wireshark
`manuf.txt` artifact instead. The page displays source, entry count, load time and
file information, supports configured-file reload and test lookups, and retains
the last valid snapshot on replacement failures. This optional path follows the
same working-directory resolution as GeoIP paths. MAC/OUI download jobs remain
unavailable; task history is implemented for City/Country synchronization. This
is not full original page parity.
Lossless overlapping-prefix file import is also blocked by upstream
[`gsmlg-dev/gsmlg_umbrella#8`](https://github.com/gsmlg-dev/gsmlg_umbrella/issues/8):
the locked compiler drops different prefix lengths sharing an OUI. Management
rejects those files and preserves the last valid snapshot; it does not substitute
a local compiler. The packaged-file parity test remains failing until the
dependency is fixed. Compatible single-width artifacts can still reload.

The restored `/tool/whois` page keeps asynchronous raw Domain/IP/ASN results and
error feedback. Each lookup has a 30-second UI deadline; expiry cancels the task,
closes its owned TCP sockets, retains the query and enables retry. Replacement,
blank submissions and normal page shutdown also cancel pending work. This is a
temporary callsite workaround for
[`gsmlg-dev/gsmlg_umbrella#9`](https://github.com/gsmlg-dev/gsmlg_umbrella/issues/9):
the locked WHOIS client has no bounded receive/referral deadline. Local TCP peer
tests verify cancellation/cleanup; they do not prove external WHOIS availability.
A read-only LAN Chromium probe also confirms a real `example.com` raw lookup
result and re-enabled form; peer availability remains external to Management.

### Management synchronization tasks

`/system/tasks` and individual task pages support revision-checked enable/UTC cron
edits, manual runs even with schedules disabled, actual queue states and history.
`/system/logs/tasks` exposes actual attempts, timestamps, errors and result receipts;
it does not invent worker stdout. Reads do not enqueue jobs or create audit entries.
Commands, including rejected commands, retain the durable audit/idempotency contract.
All schedules start disabled. Cloud-provider tasks remain unimplemented; MAC
synchronization is unavailable pending upstream issue #8.

City/Country synchronization uses Styx with a PostgreSQL `management_jobs` prefix,
one `management_sync` consumer, three attempts and crash-claim recovery. Repeated
active runs deduplicate by task; scheduler occurrence IDs deduplicate each UTC
minute. Job history is retained, with no automatic pruning.

The current migrations initialize `management_jobs.styx_jobs` and its receipt and
backup foreign keys on a fresh PostgreSQL database. Development databases created
with the previous queue dependency must be recreated; no legacy queue migration
is provided during this design stage.

Mint streams the actual HTTP response with peer/hostname-verified HTTPS. Downloads
require status 200, reject redirects/partial responses, and enforce 64 MiB compressed,
256 MiB decompressed and 120-second limits. Validated dataset-specific MMDB files
are immutable SHA-256-addressed artifacts. A fenced current job claim commits the
artifact selection and immutable receipt only after the real loader verifies its
bytes. Failed downloads/loads preserve the previous selection and lookup snapshot.
Selected paths and digests restore on restart; tampered artifacts fail closed.

The default source is the current monthly DB-IP Lite URL. Operator startup settings
`YELLOW_DOG_MANAGEMENT_GEOIP_CITY_URL` and `YELLOW_DOG_MANAGEMENT_GEOIP_COUNTRY_URL`
can override it; public command payloads cannot supply source URLs or file paths.
`YELLOW_DOG_MANAGEMENT_ARTIFACT_DIRECTORY` defaults to
`~/.local/share/yellow-dog-management/artifacts`. Preserve that directory alongside
PostgreSQL; a database-only copy does not preserve artifact bytes.

Meaningful scoped queue/loader/UI checks and real release/Chromium/SIGKILL recovery
against controlled local HTTP fixtures use disposable PostgreSQL:

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh bash -lc 'cd apps/yellow_dog_management && mix test test/tasks_test.exs test/task_artifacts_test.exs test/geo_ip_test.exs test/ip_database_live_test.exs test/tasks_live_test.exs test/geo_ip_download_test.exs'
devenv shell -- scripts/e2e/phase1_postgres.sh scripts/e2e/management_tasks.sh
```

The app's `mix test` alias creates/migrates its test database before application
startup so Styx can verify its schema. It does not run unrelated application tests.

LiveView uses a signed session for CSRF protection, not login authentication.
WebSocket origins must match the request connection, including when browsing via
a LAN address. Set `YELLOW_DOG_MANAGEMENT_SECRET_KEY_BASE` to at least 64 bytes
for stable sessions across restarts; without it startup generates an ephemeral
key and existing browser sessions reconnect after a reload.

For HTTPS terminated by a local Caddy proxy, configure the public origin and the
exact proxy socket peer before startup:

```sh
export YELLOW_DOG_MANAGEMENT_EXTERNAL_ORIGIN=https://yellow-dog.gsmlg.net
export YELLOW_DOG_MANAGEMENT_TRUSTED_PROXY_IP=127.0.0.1
```

The origin must be HTTPS without a path, credentials, query or fragment; include
the explicit port if it is not 443. This sets the Endpoint URL and a precise
WebSocket Origin allowlist. Foreign hosts, schemes and ports remain rejected.
Without an external origin, connection-based Origin checking remains unchanged.

Proxy trust is disabled by default and accepts only `127.0.0.1` or `::1`, compared
against the actual socket peer, independently of client/forwarded IP headers.
Trusted HTTP requests rewrite only scheme and port; the proxy must overwrite
`X-Forwarded-Proto` with `https` and `X-Forwarded-Port` with the public port instead
of forwarding client-supplied values. Preserve the public Host header. Management
does not trust `X-Forwarded-For` or `X-Forwarded-Host`; WebSockets use the explicit
origin allowlist independently of these HTTP rewrites.

Keep the backend bound to loopback. Caddy authentication, such as mandatory client
certificates, must protect every UI, WebSocket, API, export and download route;
these settings do not add application login or make plain TLS an access control.

The browser CSP permits same-origin scripts/styles, inline style attributes
needed by LiveView/native anchor positioning, and only the exact hash of the
upstream dropdown toggle handler. The latter is a temporary integration allowance
tracked by `duskmoon-dev/phoenix-duskmoon-ui#172`, not general inline-script access.

## Run and initialize the database

### Local development database

devenv manages PostgreSQL 16 for this checkout. It disables TCP and exports
`PGHOST`, `PGPORT`, `PGDATA`, `PGDATABASE` and
`YELLOW_DOG_MANAGEMENT_DATABASE_URL`. The URL's `socket_dir` selects the
project-specific Unix socket; `localhost` is only the URL parser's required host,
not a TCP connection. Existing PostgreSQL services on TCP port 5432 are untouched.

```sh
# From the repository root:
devenv processes up -d
devenv processes list
devenv shell -- psql -U yellow_dog
devenv processes down
```

Startup waits for PostgreSQL, creates `yellow_dog_management_dev` if needed and
applies pending migrations, then runs Management and Worker as separate processes.
The first start registers **Devenv Worker** and saves its private token bootstrap
under `.devenv/state/worker/`; subsequent starts reuse that identity. The Worker
automatically connects to Management. PostgreSQL creates the local `yellow_dog`
role with database-creation permission on first initialization. Data persists in
`.devenv/state/postgres/` after stopping the processes.

Local socket authentication uses trust with owner-only socket permissions (`0700`);
this is a development-only configuration, not a production authentication policy.
To start only PostgreSQL and Management, use `devenv processes up -d management`.
Open `http://127.0.0.1:4270` directly.
The UI/API has no authentication or login and requires no operator token.

`YELLOW_DOG_MANAGEMENT_BIND_ADDRESS` defaults to `127.0.0.1` and
`YELLOW_DOG_MANAGEMENT_PORT` defaults to `4270`. With PostgreSQL
running, test/development startup on all IPv4 interfaces is:

```sh
devenv shell -- env YELLOW_DOG_MANAGEMENT_BIND_ADDRESS=0.0.0.0 mix management.run
```

Non-loopback binding exposes the unauthenticated UI/API to reachable hosts. Anyone
who can reach it can read, modify, and export business data. Use this explicit
all-interface development mode only on a trusted network or behind an external
authentication/TLS reverse proxy. For production remote access, protect the
loopback listener with that proxy rather than exposing plain HTTP directly.

Choose focused business tests and use disposable PostgreSQL rather than the
development database. For desired-data, UI and record/import workflows:

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh mix do --app yellow_dog_management cmd mix test test/domain_test.exs test/ui_test.exs test/records_live_test.exs test/zone_import_live_test.exs
```

For real Chromium acceptance against a freshly built release and temporary
GeoIP/OUI artifacts, with no development database mutations:

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh scripts/e2e/management_browser.sh
```

The historical profile browser workflow assumes the superseded ID/Profile
registration form. Current registration and real connection acceptance use the
Worker connection workflow below.

## Worker management and connection

Open `/management/servers` under Management. **Add Worker** requires only its
name; the ID and random token are generated automatically. Save the displayed
`bootstrap.toml` on the Worker with mode `0600`. The token is shown once. **Reset
token** revokes the old token and displays a replacement configuration.

```toml
worker_id = "generated-worker-id"
data_dir = "data"
management_url = "https://yellow-dog.gsmlg.net"
token = "generated-worker-token"
# Optional local PEM files for a private CA or mutual-TLS gateway:
# tls_ca_file = "/etc/yellow-dog/ca.pem"
# tls_cert_file = "/etc/yellow-dog/client.pem"
# tls_key_file = "/etc/yellow-dog/client-key.pem"
```

Start the independent Worker release:

```sh
YELLOW_DOG_WORKER_BOOTSTRAP=/absolute/path/bootstrap.toml bin/yellow_dog_worker start
```

New Workers have no services. Configure a DNS instance and its Zone assignments,
save the desired state, then **Publish configuration**. Saving a service draft
does not publish it. The Worker validates and applies the complete confirmed
target through its existing durable execution path.

Under **DNS logging**, select categories and set the sampling rate and slow
query threshold. The editor shows any diagnostic window configured through
the service API and can remove it from the draft. Saving other settings keeps
the original expiry. See the [service logging policy](../yellow_dog_worker/README.md#service-logging-policy)
for the `config.logging` fields and limits. After publishing, compare the
Worker's reported revision and digest with the confirmed target. Only the
Worker emits DNS events.

### Native DHCP

Upgrade Management and the Worker together. Configure an HTTPS Management URL
for remote Workers. Use an isolated link for initial acceptance and check that
no other DHCP server is active on that link before enabling a family.
Management only sends targets containing DHCP and live lease queries over
TLS or to an immediate loopback peer. For a local reverse proxy, terminate
TLS at the proxy and bind the upstream to loopback. A remote plaintext
connection receives `dhcp_requires_tls` instead of the complete target,
even if the DHCP service is stopped. Other services in that target also
remain at their previous revision.

1. Open **Services → DHCPv4** or **DHCPv6** for the Worker. Each family is
   optional and has one directly attached pool. Start with a stopped service.
2. Set the interface, server address, subnet, range, exclusions, DNS servers,
   lifetimes and reservations. Use MAC for IPv4 and DUID plus IAID for IPv6.
   See the [Worker limits and examples](../yellow_dog_worker/README.md#native-dhcp).
3. Save the draft, select the desired state, preview the complete target and
   publish it. Check the applied revision, digest, service state, lease count,
   outstanding offers and declined addresses. Saving a draft alone leaves the
   current Worker unchanged.
4. Inspect or refresh the current lease page. A stopped, offline, stale or
   unresponsive Worker cannot supply live rows. An empty successful page has
   a separate meaning. There are no remote lease mutation operations.

The lease panel and the `dhcp_leases` HTTP/MCP query require both `config:read`
and `audit:read`. The HTTP path is `GET /api/v1/workers/{worker_id}/dhcp/{type}/leases`
with type `dhcpv4` or `dhcpv6`. Optional parameters are `page` (from 1),
`limit` (1–100, default 50) and `q` (IP or client substring, up to 128 bytes).
A `ready` response contains a page with the matching total and live rows sorted
by address. Each row includes the IP, MAC or DUID/IAID, reservation flag and
Unix expiry in seconds. A request times out after three seconds. Each Worker
connection permits four concurrent readers, with a 2.5 second deadline.
When readers are busy, retry later. Pages are independent snapshots, so
the total may change between reads.

Treat displayed client identifiers, configured reservations and exports as
private. Keep HTTP query strings out of proxy logs. Only counters, state
and allowlisted fault codes go into routine Worker reports. Management does
not persist live lease rows. The lease panel shows dynamic space separately
from reserved grants, warns at 10% or less remaining and flags exhaustion
and storage errors. The counters cover handler traffic since Worker service
manager startup. Loss of the current binding clears the displayed page and
capacity figures. An error report cannot authorize live lease reads.
Pool and reservation configuration is part of the versioned plan. Rolling
back a plan does not rewind the Worker's lease files.

### Flow Audit

**Services → Flow Audit** opens `/server/:server_id/flow-audit` for users with
`config:read` and `audit:read`. The optional collector defaults to stopped.
Save the [Worker settings](../yellow_dog_worker/README.md#flow-audit), select
Running and publish the complete configuration target. A running Worker sends
a bounded five-minute summary separately from its persistent service report.
This data includes client labels or IPs, remote IPs and DNS candidates. Protect
the management connection with TLS. Snapshot rows stay in Management process
memory for up to 60 seconds of freshness, with a capacity of 128 Workers per
node. The view refreshes every five seconds. Only current, successfully applied
targets on connected Workers qualify. Static labels remain configuration data.

The v2 snapshot shows up to 32 device/peer pairs and 24 current alerts. Each
row distinguishes a static label, a temporary DHCP device ID or an IP address.
For lease matching, select native DHCP on the same Worker, the local Worker file or
[OPNsense Kea synchronization](../yellow_dog_worker/README.md#opnsense-kea-synchronization).
Provision the selected source on the Worker. Management receives temporary
device IDs and has no access to the gateway credentials or raw lease files.

Possible DNS bypass requires repeated starts without matching DNS evidence.
The Worker pauses this check while DNS is disabled, warming up or degraded.
Possible beaconing reports the remote port, protocol, connection count,
mean interval and jitter. Asymmetric upload checks per-device bytes and ratios
during the configured UTC hours. Quiet hours can cross midnight, and equal
start and end hours cover the entire day. The defaults are 10 MiB, an 8:1
ratio and 00:00–06:00 UTC. Excluding a peer CIDR from alerts keeps its traffic
visible in the table. Alerts help operators investigate traffic and do not
change DNS responses or firewall policy.

#### Manual response

Follow the [OPNsense acceptance guide](../../docs/phase1/flow-audit-acceptance.md)
on an isolated Worker before the first rollout.

Run the Management migrations and upgrade both releases before enabling this
feature. Under **Services → Flow Audit → Manual response**, choose DNS
sinkhole, OPNsense Alias or both and publish the running configuration. The
default is disabled. First provision the [Worker and gateway](../yellow_dog_worker/README.md#temporary-blocks).
Only UI administrators with `ui:admin`, `config:read`, `audit:read` and
`targets:publish` can review responses. Alert retention is independent.

Choose a domain from a current v2 traffic row or a remote IP from a row or
alert. Review the Worker, published revision, impact and expiry, then confirm
within 60 seconds. The duration is 5, 15 or 60 minutes from preview. Verify
the affected clients first. Exact-name DNS policies apply to all clients of
the Worker. A gateway IP rule can cover multiple domains and clients.

Management records intent and waits for an authenticated Worker receipt.
**Applied to alias** confirms table membership. Check the firewall rule and
its scope separately. A pre-existing entry is preserved on withdrawal.
Revoke through the same two-step review, including while a Worker is offline.
Expiry, revocation and publication of another revision all retire old rules.
The UI shows removal pending until the Worker acknowledges cleanup. A failed
application permits cleanup and suspends new blocks. An offline Worker
receives changes on reconnect. Local DNS expiry continues independently.
Gateway cleanup may take longer than the requested duration.

Up to 16 outstanding policies per Worker include those awaiting removal.
The last 48 policies are visible. PostgreSQL stores the exact target during
the policy lifecycle. The scheduler prunes acknowledged removals one day
after scheduled expiry. Audit records retain actor, operation and policy
references without the target. Built-in backups omit policy rows. Protect
independent backups, and verify outstanding gateway cleanup after a restore.

#### Flow Audit history

Run the Management migrations before rollout. In **Services → Flow Audit**,
set **Alert retention (days)** and publish the target. The default `history_days`
of zero disables storage and new notifications. Select 1 through 30 days to
retain incidents in Management PostgreSQL. Retention starts at the most
recent observation. Changing the setting affects new target revisions.
Stopping the service or turning history off leaves earlier incidents
readable until their original expiry, subject to capacity limits.

Only the current authenticated Worker and applied, running target qualify.
Management stores the Worker, service, revision, pattern, device identifier
(possibly a client IP), peer if present, timestamps and rule evidence.
Raw rows, DNS names and lease data stay out of the incident table.
Identical signals up to five minutes apart update one incident. Beaconing
also distinguishes protocol and port. Each Worker keeps at most 512
incidents and the page shows its latest 24. Expired entries are hidden on
read. The Management scheduler removes expired rows each minute. Built-in
backups include the table schema and omit its data. Apply appropriate
retention to any independent database backups.

New incidents trigger a count-only LiveView notice after commit for users
viewing that Worker with both read permissions. Dismissing the notice leaves
history intact. Existing incidents refresh within 30 seconds. This is an
in-app notification with no external delivery or offline replay. During
disconnection, incidents that leave the Worker's window before reconnect
may never reach Management.

The table and dashboard refresh connection and actual service reports. No contact
for 45 seconds changes the connection to Offline; older service reports are
labelled as the last report. Desired state, applied revision and actual state
remain distinct. An outage leaves the last committed Worker configuration running;
Worker restart restores that snapshot even when Management is unavailable.

`GET /api/worker/connect?vsn=2.0.0&worker_id=<uuid>` is a dedicated machine
WebSocket endpoint (Phoenix channel topic `worker:<worker_id>`); HTTP polling is
not served. The upgrade request carries no `Authorization` or custom token
header: the token travels only in the channel join payload `{"token", "report"}`,
so gateway access logs never record it. Management pushes each confirmed target
over the channel. The credential permits only its own Worker identity, target and
report. Tokens are SHA-256 hashes in PostgreSQL and are excluded from ordinary
Worker queries, audit and idempotency records. Configure an external gateway to
pass the WebSocket upgrade for this route (any query string) with any required
TLS client certificate; browser session authentication cannot be supplied by the
machine client.

Verify separate releases and real DNS UDP/TCP behavior with disposable PostgreSQL:

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh scripts/e2e/worker_connection_smoke.sh
```

### Deployment database

Use a dedicated PostgreSQL database. The UI and operator API routes are unauthenticated:
there is no login or operator token, and reachable clients have full
read/write/export access. The dedicated Worker machine API requires its own token.
The listener binds to loopback on port `4270` by default; use an external
authentication/TLS reverse proxy for non-local browser or API access.

```sh
export YELLOW_DOG_MANAGEMENT_DATABASE_URL=postgres://postgres@127.0.0.1:5432/yellow_dog_management
export YELLOW_DOG_MANAGEMENT_PORT=4270
# From the repository root, inside devenv shell:
MIX_ENV=prod mix deps.get
MIX_ENV=prod mix compile --warnings-as-errors
MIX_ENV=prod mix release yellow_dog_management
_build/prod/rel/yellow_dog_management/bin/yellow_dog_management eval 'YellowDog.Management.Release.migrate()'
_build/prod/rel/yellow_dog_management/bin/yellow_dog_management start
```

Open `http://127.0.0.1:4270`, create a complete SOA/NS/A zone, save and
confirm its version. This works with an empty Worker list. Then create any number
of logical Workers, define their DNS service instance, select an explicit version,
and check one or more Worker targets. Each selected Worker assignment is a separate
transaction; the UI reports how many completed if a later assignment fails.
Preview the complete target, confirm it, and download its selected revision.

For development, `mix management.run` from the root starts only Management and its
dependencies; it does not start Worker or the legacy Phoenix console.

The editor supports SOA, NS, A, AAAA, CNAME, MX, TXT, PTR, SRV, CAA, HTTPS
and SVCB. Use fully qualified names. SOA field order is
`mname rname serial refresh retry expire minimum`. See the
[DNS data workflow](../../docs/phase1/management-data-workflow.md#cloud-dns)
for Route 53 and Cloudflare synchronization, selective forwarding and recursion.

An authorized local release operator can use `Domain.mutate/4` with
`create_dns_view_resource` and `create_forward_zone` to provision a shared View
and its forwarding rule. Supply the same `worker_ids` and the returned `view_id`
for the zone. Each operation records an audited, idempotent receipt. These
internal operations add no HTTP or MCP routes. Review and confirm each Worker
target separately.

## API

No `Authorization` header or login is required for `/api` requests. All JSON mutations
use `POST /api/commands/<operation>` and require `Idempotency-Key: <1..128 bytes>`.
Success is `{"data": ...}`; failure is `{"error":{"code":...,"message":...,"details":...}}`.
Revision/idempotency conflicts return HTTP 409, missing data 404, invalid data 422,
malformed JSON 400, and oversized bodies 413 (1 MiB maximum).

Read routes:

- `GET /api/workers`, `/api/workers/:id` (includes services and assignments)
- `GET /api/zones`, `/api/zones/:id`, `/api/zones/:id/versions`
- `GET /api/workers/:id/preview` (complete next plan and previous-target diff)
- `GET /api/workers/:id/targets/:revision` (`latest` also accepted)
- `GET /api/workers/:id/targets/:revision/export` (TOML attachment)

Operations and required parameters:

| Operation | Parameters |
| --- | --- |
| `create_worker` | `id`, `name`, `expected_capabilities: ["dns"]` |
| `update_worker` | `id`, `expected_revision`, editable name/capabilities (`dns`, `flow_audit`) |
| `create_zone` | `name`, `records` |
| `update_zone` | `id`, `expected_revision`, `name`, complete `records` |
| `delete_zone`, `confirm_zone` | `id`, `expected_revision` |
| `put_service` | `worker_id`, `expected_revision`, `id` (instance ID), `type` of `dns` or `flow_audit`, `desired_state`, `config` |
| `assign` | `worker_id`, `expected_revision`, `service_id`, `resource_version_id` |
| `unassign` | `worker_id`, `expected_revision`, `service_id`, `resource_id` |
| `confirm_target` | `worker_id`, `expected_revision` |

For Worker operations, fetch the current Worker `revision`; it is the aggregate
compare-and-swap revision, separate from confirmed plan revision, Zone draft revision,
resource version, and SOA serial. Savepoint rollback persists a failed mutation's
idempotency outcome too. Retry the exact same request/key after a lost response;
use a new key for a corrected request. No key expiry is implemented in Phase 1.

For example, to confirm and export a selected prepared target:

```sh
curl --fail-with-body \
  -H 'Content-Type: application/json' -H 'Idempotency-Key: prepare-worker-one-r3' \
  -d '{"worker_id":"worker-one","expected_revision":3}' \
  http://127.0.0.1:4270/api/commands/confirm_target
curl --fail-with-body \
  http://127.0.0.1:4270/api/workers/worker-one/targets/1/export > worker-one-1.toml
```

## Data and transaction boundaries

Relational tables cover Workers, services, Zones, RRsets, immutable resource
versions, assignments, immutable target plans, audit events, and idempotency outcomes.
RRset records are stored together by `(zone_id, name, type)` with one TTL. Immutable
content and complete confirmed targets use validated JSONB snapshots; editable
business data is not a giant JSONB store. Foreign keys and unique indexes constrain
relationships. PostgreSQL triggers prevent update/delete of confirmed versions and
targets, including direct SQL writes.

A mutation locks its idempotency row, then its aggregate rows, validates the complete
candidate, and commits business effects, audit, and durable response together. Zone
edits and Worker mutations require expected revisions. Conflicting concurrent edits
return an explicit conflict; the caller reloads and retries with a new key.

Assignments reference one immutable version, shared across Workers. A Zone cannot
be deleted while assigned: explicitly unassign it first. Deleting an unassigned
Zone soft-deletes its draft and retains immutable versions and target snapshots.
Unassignment changes the next complete target only. Editing a draft never updates
an assigned version implicitly, and no operation starts a stopped service.

Exports use the committed target JSONB snapshot outside a write transaction, pass it
through ConfigSpec encoding and decoding, and check normalized equality and semantic
digests. A failed export can be retried for the same revision. This verifies
PostgreSQL/export consistency, not a physical Worker's disk or runtime.

## Business acceptance evidence

### Global DNS catalog controls

The reusable Zone library provides name filters/counts, read-only refresh,
filtered CSV and explicit draft-delete confirmation/cancellation. Refresh keeps
entered editor data and its original revision; deletion archives drafts and
retains confirmed history. Unknown runtime query counts are marked unavailable.

Records provide owner/type filters, filtered CSV and full-Zone BIND download.
Filtering never changes record action ordinals. BIND exports every current
SOA/NS/A draft record regardless of filters; it is not a runtime snapshot.
Refreshing a changed draft during editing preserves the unsaved form and blocks
stale saves until explicitly reloaded. View ownership, more types and BIND import
remain separate pending functions.

Bulk Add previews the full candidate through the same pure ConfigSpec validator
used by draft mutation, and shows only the canonical appended rows and their
type counts. Save stays disabled without a valid current-source preview; a
changed revision invalidates the preview while retaining the entered text.
The existing record-delete browser confirmation retains cancellation and
cached-revision CAS. Filtered row actions continue to use original ordinals.
See `docs/phase1/dns-bind-import-audit.md` for the separate BIND parser blockers;
this JSON workflow is not a substitute for required BIND create/append support.

Current scoped acceptance (2026-10-02): 83 Zone/Records/bulk-preview/export/import
checks pass. The prepared-export regression uses a nonempty logical Worker,
stopped Service, assigned immutable version and prepared target, preserving exact
TOML/plan/digest after draft append. Real Chromium release evidence at
`/tmp/management-dns-catalog-release-6s8t3z46` verifies preview/append/edit,
native record-delete cancel/accept and stale CAS, exact PostgreSQL effects,
desktop/mobile bulk-preview rendering and SIGKILL read-only replay. Development
deployment `/tmp/management-bulk-preview-deploy.9I2VHh` preserves all 21 persistent
tables and inserts no fixtures; the listener remains `0.0.0.0:4270` without login.

```sh
scripts/e2e/phase1_postgres.sh scripts/e2e/management_dns_catalog.sh
```

### DNS Views desired configuration

Select a Worker, then an explicit DNS Service at
`/server/:server_id/dns/views/:service_id`. Views retain name/status filtering,
filtered CSV, create/edit/cancel, desired enable toggles and confirmed deletion.
The native editor includes priority, recursion, ECS, ordered inline client rules,
country selection/recipes and ordered IPv4/IPv6 fallback endpoints with timeout
and retries. Names are immutable; View edits use independent revisions and
preserve omitted settings.

A DNS Service creation atomically provisions its default View; migration
provisions existing DNS Services. Read/refresh/startup do not create records.
Default has infinite priority and unconditional allow policy, neither editable;
it cannot be deleted. Its desired enabled, recursion, ECS and fallback fields
remain editable. These are PostgreSQL desired data, not execution or observation.
View-Zone/RPZ bindings and matching/recursion/forwarding/WorkerPlan integration
remain pending. View edits do not change Service configs or Worker exports.

```sh
scripts/e2e/phase1_postgres.sh bash scripts/e2e/management_dns_views.sh
```

Verify the function being delivered: durable desired-data changes/restart,
stale-input rejection and atomic rollback, immutable business history/export,
actual local lookup/log/effect observations, and meaningful interactive success/
error behavior. Whole-suite all-green totals, old-route counts and exact legacy
API reproduction are not completion criteria. Relevant failed checks remain real
failures and cannot be skipped or weakened; unrelated failures are reported
separately. Pending functions stay pending.

Run selected checks from the repository root inside `devenv shell`. The PostgreSQL
helper supplies a disposable database; current schema setup and SQL Sandbox are
test infrastructure, not a requirement to migrate old software/data versions:

```sh
scripts/e2e/phase1_postgres.sh mix cmd --app yellow_dog_management mix test test/domain_test.exs test/ui_test.exs test/records_live_test.exs test/zone_import_live_test.exs
mix cmd --app yellow_dog_management mix compile --warnings-as-errors
(cd apps/yellow_dog_management && mix format --check-formatted)
mix cmd --app yellow_dog_config_spec mix test
```

The release helper builds the root production release and migrates a **fresh empty
disposable DB** before invoking `apps/yellow_dog_management/test/release_smoke.py`.
It starts/stops the actual release twice, asserts its dependency set, exercises
four-Worker allocation, and verifies restart/idempotency/historical export durability.
It intentionally fails on a populated database instead of deleting data.
Requests omit `Authorization` headers and the release receives no operator token.
The disposable smoke listener defaults to port `14280` to avoid the development
listener on `4270`; `YELLOW_DOG_MANAGEMENT_PORT` explicitly overrides the smoke port.

```sh
scripts/e2e/phase1_postgres.sh scripts/e2e/release_smoke.sh yellow_dog_management
```

Compilation/format and architecture isolation are supporting evidence, not proof
of full business-function coverage. There is no previous/forward software-version
compatibility, legacy-record adapter or old-backup import requirement. Future
backup work must instead prove current-dataset integrity, immutable history and
safe destructive restore; the operations proposal is still pending implementation.

Authenticated Worker attachment, observation reports and confirmed-target delivery
are implemented by the Worker connection workflow above. Other network services
remain deferred; the data ownership and single ConfigSpec boundary remain intact.
