# Yellow Dog Worker (Phase 1)

An independent Linux service host. It obtains the shared ConfigSpec WorkerPlan from
local TOML or Management, runs DNS (authoritative zones, forward zones and optional
recursion), and recovers from its own committed snapshots.
It has no PostgreSQL or Management application dependency. It supports either
local TOML or an opt-in authenticated Management connection. Both submit complete
WorkerPlans through `YellowDog.Worker.submit_plan/2`, the same path as local reload.

Worker owns network-service execution, including Netboot and Identity. Management
authors service configuration but does not run provisioning or identity/trust
services. The Worker executes DNS, optional Flow Audit and
optional DHCPv4 and DHCPv6.

## Build and run

### Linux x86_64 download

Download `yellow-dog-worker-vVERSION-linux-x86_64.tar.gz` and its `.sha256` from
[GitHub Releases](https://github.com/gsmlg-dev/yellow-dog/releases). The package
bundles ERTS and the native socket library; no Elixir/Nix installation is needed.
Debian 12 x86_64 (glibc 2.36/OpenSSL 3) is the supported baseline.
Follow its included `README.md` for system libraries, checksum verification,
extraction and the generated Management bootstrap. The same instructions are in
[`scripts/release/worker-linux-README.md`](../../scripts/release/worker-linux-README.md).

From the repository, build the committed HEAD and validate the downloadable package with:

```sh
devenv shell -- scripts/release/build_worker_linux.sh 1.2.6 /tmp/worker-release
devenv shell -- scripts/e2e/worker_linux_package.sh \
  /tmp/worker-release/yellow-dog-worker-v1.2.6-linux-x86_64.tar.gz
```

### Managed connection

Create a Worker under Management → Workers using its name, then save the generated
bootstrap on the Worker host and set `YELLOW_DOG_WORKER_BOOTSTRAP` to that file.
The managed file uses `worker_id`, `data_dir`, `management_url`, and `token`; it has
no `source`. See `examples/managed-bootstrap.toml`. Protect this file as a credential.

The Worker opens a WebSocket to `GET /api/worker/connect` (`ws://` for `http`,
`wss://` for `https`) and joins the Phoenix channel `worker:<worker_id>`. The
upgrade request carries only the Worker ID; the token is sent only in the join
payload, so proxy access logs never record it. Management pushes each confirmed
target as soon as it is published; the Worker applies it, reports observed service
states immediately and every 15 seconds within Management's 45-second contact
expiry. Lost connections and rejected joins reconnect with exponential backoff
from 1 to 30 seconds. There is no HTTP polling; `poll_interval_ms` is no longer
accepted. HTTPS verifies the server certificate and
hostname. Optional `tls_ca_file`, `tls_cert_file`, and `tls_key_file` configure a
private CA and client certificate; client certificate and key must be provided
together. TLS file paths resolve relative to the bootstrap. Use HTTPS for remote
Workers. Plain HTTP (`ws://`) sends the join token in clear text. The Worker
rejects DHCP plans, lease queries and Flow Audit policies on remote plaintext
connections, even over a VPN.
Redirects are refused. Inbound messages are bounded to 1 MiB.

An empty first boot waits for Management without starting services. Restart restores
the last committed snapshot before reconnecting. Connection loss or a rejected
target leaves existing services running; a committed stopped service stays stopped.
Target identity, semantic digest, and monotonic revision are checked before applying.
Token rotation requires replacing the token in the bootstrap and restarting Worker.
Management saves and target preparation are distinct from real execution reports.

### Local TOML

The integrated root build uses the same `apps/yellow_dog_config_spec/` as Management.
Build the real product directly from the repository root in the devenv shell:

```sh
mix deps.get
MIX_ENV=prod mix release yellow_dog_worker --overwrite
```

Check the architecture split separately from service/UI acceptance:

```sh
devenv shell -- scripts/e2e/architecture_smoke.sh
```

`devenv shell -- docs/phase1/prepare-worker-validation.sh /tmp/yellow-dog-worker-build`
optionally selects build output at `/tmp/yellow-dog-worker-build/_build/prod/`
and prints the release binary path. It builds the same checkout, not a copied
source assembly, and is not an acceptance gate.

Copy `apps/yellow_dog_worker/examples/bootstrap.toml` and
`apps/yellow_dog_worker/examples/plan.toml` to a local configuration
directory. Adjust `worker_id` in both files and the DNS listen address/port in the
plan. The sample binds loopback port 1053. Bootstrap paths are relative to the
bootstrap file. Bootstrap has exactly three required fields: `worker_id`, `source`,
and `data_dir`. Its identity and machine-local paths never come from a managed plan.

```sh
YELLOW_DOG_WORKER_BOOTSTRAP=/etc/yellow-dog/bootstrap.toml \
  _build/prod/rel/yellow_dog_worker/bin/yellow_dog_worker start
```

Linux runtime tools `flock`, POSIX `sh`, `cat`, and GNU `sync` must be on PATH.
The release contains the Erlang runtime. DNS ports below 1024 need the appropriate
OS permission; use an unprivileged port for validation. The source and data directory
must be owned by the trusted local operator; symlink paths are rejected. Do not use
a network filesystem: this implementation relies on local Linux flock/rename/syncfs
semantics. It does not claim safety against a malicious writer with the same UID.

## Local control and precedence

In the release's remote console (`bin/yellow_dog_worker remote`) or with its local
`rpc` command:

```elixir
YellowDog.Worker.status()
YellowDog.Worker.check()
YellowDog.Worker.reload()
```

For example, `bin/yellow_dog_worker rpc 'IO.inspect(YellowDog.Worker.reload())'`.
Release RPC uses normal Erlang distribution and its cookie; it is local operator
control, not a Management Agent. Standard release node/cookie settings must match
between `start` and `rpc`. Use `RELEASE_DISTRIBUTION=none` when RPC is not needed.

First boot with no committed snapshot reads the source. Invalid first-boot source
leaves Worker alive and explicitly not ready, with the validation error available
in status. A missing/invalid bootstrap or unavailable data-directory lock fails boot.

Once a plan is committed, restart always restores that snapshot, even if the source
is missing, invalid, or contains uncommitted changes. Edit source and explicitly
invoke `reload()` to change the desired state. There is no file watcher or implicit
source overwrite on restart. To stop/start DNS, change its `desired_state` to
`stopped`/`running` and reload. There are no memory-only lifecycle overrides.
Updating a stopped service persists its data without creating listeners. Removing
an instance from the complete plan stops it. Required explicit empty service and
resource arrays are valid; missing arrays are invalid.

A reload validates the entire plan and target identity, stages an immutable snapshot,
serializes each service's change, and commits one pointer only after all applications
succeed. Failures restore the recoverable committed target and report the rejection,
attempted per-service outcomes and rollback outcome. Cross-service cutover is not
simultaneous; each DNS query sees one complete in-memory zone snapshot. DNS data
updates with an unchanged binding keep the listener process running. Resource
versions and DNS SOA serials are explicit input fields, separate from plan revision.

Equivalent semantic reloads retain the existing committed revision, snapshot and
healthy service PID. A missing runtime is repaired through the same controller;
missing/corrupt persisted data can be reinstalled on explicit reload. Status has
separate desired, prepared, persisted, active, readiness and error fields; `check()`
returns structured runtime/content/disk differences and does not execute repair.
A rejected reload can coexist with a ready last-valid service; inspect `error`.

## Supported configuration

Plans use the one shared C0 schema described in
`docs/phase1/shared-baseline/README.md`. The checked-in example is the shared complete
SOA/NS/A fixture. Resources are self-contained in the plan's TOML; external resource
file references are not defined by C0 and are rejected, rather than interpreted as
an alternate format. Service resource references select IDs in that complete plan.

The Worker runs one DNS service per host. Listener settings cover IPv4 and
IPv6, UDP, TCP and optional DoT, DoH and DoQ. Direct TLS listeners use managed
certificates. DoH can also run [behind a reverse proxy](#doh-behind-a-reverse-proxy).
Verify each protocol in the Worker report. A failed bind can leave other
protocols running.

Authoritative zones support SOA, NS, A, AAAA, CNAME, MX, TXT, PTR, SRV, CAA,
HTTPS and SVCB. A non-apex NS set delegates a child. The Worker returns
referrals with available in-zone glue, preferring a locally hosted child for
ordinary queries. Wildcard NS delegations, transfers and DNSSEC signing or
validation are unsupported. The Worker serves loaded snapshots from memory.

For each client View the Worker checks authoritative zones first, then the
longest matching forwarding suffix. A forward-only failure returns SERVFAIL.
With recursion enabled and RD set, remaining names resolve iteratively from
root hints. The Worker follows referrals and CNAMEs, retries truncated UDP
replies over TCP and caches answers and SOA-bounded negative replies by View.
Use a network allow rule for trusted clients and an explicit deny for others.
See [DNS Views and cloud synchronization](../../docs/phase1/management-data-workflow.md#cloud-dns).

C0 bounds a plan to 1 MiB, 64 services, 256 resources and 1,024 records per zone;
IDs and domain/record fields have additional shared bounds. Input digests are
recomputed. No configuration string is converted to an executable module or atom.

### Native DHCP

A Linux Worker can run one `dhcpv4` and one `dhcpv6` service, independently
or together with DNS and Flow Audit. Both are off when omitted. Use local TOML or a
[confirmed Management target](../yellow_dog_management/README.md#native-dhcp).
Use HTTPS for remote Management. The Worker accepts DHCP targets and answers
live lease queries only over WSS or the numeric loopback addresses `127.0.0.1`
and `::1`. A disconnected Worker keeps running the committed plan and recovers
its private leases on restart. No dynamic DNS records are created.

Start with the [loopback plan](examples/dhcp-loopback.toml) using a private test
data directory. It only accepts packets from the specified client ports and sends
replies to loopback. The [LAN configuration fixture](../yellow_dog_config_spec/test/fixtures/standalone_dhcp.toml)
shows reservations and exclusions for both families. Use that fixture only as a
reference. Before any live cutover, test in an isolated network and account for
existing leases. Keep one allocator per pool. Never run two Workers against the
same lease directory or share a pool with another server.

| Setting | DHCPv4 | DHCPv6 |
| --- | --- | --- |
| LAN socket | UDP 67 to client 68, broadcast before address configuration | UDP 547 to client 546, join `ff02::1:2`, scoped unicast replies |
| Server identity | `server_id` is the IPv4 address advertised in Option 54 | `server_id` checks the local IPv6 address. The protocol uses a persistent DUID-UUID |
| Client identity | Opaque Option 61, otherwise Ethernet MAC | DUID and IAID, one address per IA_NA |
| Reservation | `mac` and `ip` | Hex `duid`, numeric `iaid` and `ip` |
| Lifetime | `lease_time` in seconds | `lease_time` is valid lifetime, `preferred_lifetime` cannot exceed it |

Use an up interface with the configured server address, one aligned `subnet`,
an inclusive `range_start` through `range_end` of at most 4,096 addresses,
one to four `dns_servers` and empty service `resources`. Static reservations may
sit outside the dynamic range within the same subnet. Use `excluded` to protect
addresses inside the range, including the server or IPv4 `router`. LAN listeners
use wildcard addresses restricted to the named device. The host must permit
device binding, low ports and IPv6 multicast membership. Failure to prepare
a listener rejects the plan. IPv6 router advertisements remain the router's
responsibility. Relay, prefix delegation, automatic conflict probes and HA
are outside this direct-link implementation.

The Worker prepares sockets silently and authorizes replies only after the
plan commits. Check `YellowDog.Worker.status().services[id].active` for
`prepared`, `ready`, `leases`, `offers` and `declined`. A tentative offer lasts
60 seconds in memory. A matching DECLINE quarantines an address for 600 seconds.
Each family has a single writer. It syncs the lease snapshot, replaces it
atomically, syncs the directory and verifies the result before sending a grant.
The filesystem must support directory fsync. Files under
`dhcpv4/leases.v1` and `dhcpv6/leases.v1` contain private client identifiers.
Keep them with the Worker data directory, maintain accurate system time, and
preserve them across upgrades, service renames, stops and plan rollbacks.

For a running LAN service, the Worker samples carrier, interface index,
server address and IPv6 link-local availability every second. The first
failed observation invalidates the listener token. Two matching healthy
observations allow a fresh binding and multicast join, preserving the writer,
leases and DUID. The committed plan must still authorize replies. Polling
can miss a change shorter than the sampling interval. Initial startup still
requires a valid link. Verify the intended network before reusing a device name.

`capacity` counts dynamic addresses after exclusions and reservations.
`available` subtracts distinct active leases, offers and declines in that
space. Per-family counters survive listener repairs and reset when the Worker
service manager restarts. `packets` counts handler invocations, `dropped_packets`
counts rejected or failed invocations, `persistence_errors` counts failed lease
commits and `max_latency_us` is the peak handler time including commit.
These observations exclude kernel and queue losses. A protocol decision to
remain silent on a valid message is separate from a handler failure.

A clock step of more than five seconds relative to the runtime's monotonic
clock suspends replies with `dhcp_clock_changed`. Correct the system clock
before reloading. Recovery refuses a clock earlier than the last snapshot
write. A clock that is too far ahead after a reboot can still expire leases
early, so ensure the host has synchronized time before starting the Worker.

A failed lease write suppresses the response and forces recovery. Missing or
corrupt snapshots stop the service. Keep the zero-length `dhcpv4.initialized`
and `dhcpv6.initialized` markers in the parent data directory. A marker
prevents silently starting an empty pool after loss of a family directory.
Existing snapshots are validated before creating markers on upgrade. Losing
both the marker and the directory looks like a first boot and risks duplicate
leases. Restore a consistent backup of the entire Worker data directory
before resuming service. A changed pool that would invalidate a live binding
is rejected. Revert the configuration or wait for expiry.

#### Loopback load and recovery checks

Run these from the umbrella root on Linux. Use a private `TMPDIR` on the
intended storage class to include its write latency. The load script creates
its own temporary Worker and uses only unprivileged loopback ports.

```sh
MIX_ENV=test DHCP_CLIENTS=512 DHCP_BATCH=32 mix run --no-start scripts/e2e/managed_dhcp_load.exs
mix test apps/yellow_dog_worker/test/dhcp{,_store,_lease_binding}_test.exs apps/yellow_dog_worker/test/connection_test.exs
```

Both settings are per family. The script verifies offers, committed leases,
replayed requests, reservations, exclusions and exhausted pools. Its last
phase uses IPv4 INIT-REBOOT and IPv6 RENEW. Each phase reports combined
exchanges per second and per-family latency percentiles. The run fails on
missing or unexpected replies. Recovery tests also cover process termination,
loss of volatile offers, persistent declines, DUID stability and disk errors.

#### Isolated Linux LAN acceptance

The [packaged Worker exercise](../../scripts/e2e/worker_dhcp_lan.py) uses
fresh Linux network and PID namespaces and two veth pairs. The runner
refuses to start outside an empty network namespace as PID 1. On a disposable
Linux host with user namespaces enabled, iproute2, util-linux, procps,
Python 3.10+ and BusyBox with both DHCP clients, run from the umbrella root
after building the Worker release.

```sh
unshare --map-root-user --net --pid --fork --kill-child --mount-proc -- \
  python3 -B scripts/e2e/worker_dhcp_lan.py \
  _build/prod/rel/yellow_dog_worker/bin/yellow_dog_worker "$(command -v busybox)"
```

On the GitHub-hosted runner the fixture creates the network, then runs the
release as the original unprivileged user and verifies its only effective
capability is `CAP_NET_BIND_SERVICE`. The local user-namespace command above
uses namespace root for the release.

The test checks a managed RA from a separate test sender, DHCPv4 broadcast
and unicast renewal, DHCPv6 multicast and link-local delivery, silence on
the other link, address removal, link flaps, same-name interface recreation,
recovery after SIGKILL and a rollback between two independent
Worker stores with disjoint address pools. It also checks stock clients with
address and resolver hooks disabled. These are synthetic LANs. Run the
[offline lease preflight](../../docs/phase1/dhcp-preflight.md) and the
[physical acceptance and rollback checklist](../../docs/phase1/native-dhcp-cutover.md)
before enabling service on a real link.

### Flow Audit

Use the [OPNsense acceptance guide](../../docs/phase1/flow-audit-acceptance.md)
to check a live collector with `YellowDog.Worker.flow_audit_check/0`, correlate
one test connection and verify expiry and cleanup in an isolated lab.

A plan can include one `flow_audit` alongside DNS. Omit it or select
`stopped` to disable collection. See [the complete loopback plan](examples/flow_audit.toml).
The collector uses Abyss UDP, requires an empty service resource list and never
changes resolver policy or firewall rules.

1. Set `listen_address` to the Worker's LAN address, `port` to a free UDP port
   and `exporter` to the exact source IP used by the gateway. Use the same
   address family for both endpoints. Limit access to the gateway at the network
   boundary. A UDP source address alone cannot authenticate the sender.
2. List the local IPv4 and IPv6 CIDRs in `networks`. Only records crossing this
   boundary count. Map stable client addresses to optional `devices` labels
   (up to 1,024 addresses). A shared label explicitly groups addresses and their
   DNS evidence, including IPv4 and IPv6 addresses of a dual-stack device.
   Give unrelated clients distinct labels.
   Unbound clients and flows starting before a binding was active use their IP.
3. On OPNsense export NetFlow **v9** to this listener from a single observation
   point that sees original client addresses in both directions. Avoid counting
   the same traffic on multiple interfaces. Synchronize clocks. A data set
   arriving before its template is counted and dropped. Check for template
   refresh and active/inactive export timeouts if there are no recent rows.
4. To see domain candidates, serve DNS on this Worker and preserve each
   client's source address. A cache hit counts for the client receiving it.
   Only successful local sends or UDP handoffs of complete A/AAAA answers
   qualify. A CNAME chain uses its shortest TTL. The lookup uses the flow
   start time with 999 ms tolerance for the v9 timestamp precision. A match
   cannot prove which site the client visited. An empty list is inconclusive.

Use `YellowDog.Worker.flow_audit/0` on the Worker or open **Services → Flow Audit**
in Management. Rows cover flows ending within five minutes, ordered by recency,
up to 32 device/peer pairs and three names each. Upload and download sum the
one-way byte counters in each direction. A long flow contributes its entire
count when exported. This view can miss late, sampled or dropped traffic.

The listener requests a 1 MiB UDP buffer (subject to OS limits) and uses
one ordered Abyss endpoint with a 128-item queue. The Worker keeps at most
512 pending inputs, 16,384 flow keys and 8,192
client/peer DNS histories of eight answers each. At capacity, a strictly newer
flow end or DNS observation displaces the oldest key. Ties retain the existing
key. Either displacement or rejection counts as a drop and degrades coverage.
The DNS age index holds one entry per history. Answer TTLs are capped at
one day. Expired history can remain for 35 more minutes for delayed exports
without extending validity. Cleanup runs every 15 seconds. Inspect the active
service counters in `YellowDog.Worker.status/0` for source rejections,
missing templates and overload. The displayed drop count combines discarded
inputs, sets and evictions. It cannot measure packets lost before receipt.
The local check separates `transport_received` and `transport_dropped` for
the current socket generation from Worker `pending` and `overload` (including
DNS observations). Compare deltas only while the listener stays up.

#### Reproduce the collector load test

From the umbrella root in the development shell, run
`MIX_ENV=test mix run --no-start scripts/e2e/flow_audit_load.exs`.
The script starts a temporary collector on IPv4 loopback and seeds 8,192 DNS
keys. Each NetFlow v9 datagram has six IPv4 and four IPv6 TCP pairs. The
default run targets 250 datagrams per second for 30 seconds, then sends an
unpaced burst of 5,000. Set `FLOW_AUDIT_PPS` (1–10,000), `FLOW_AUDIT_SECONDS`
(1–900) and `FLOW_AUDIT_BURST` (1–100,000) to vary the load.

Each JSON result separates packets missing before Abyss, transport drops,
queue rejections, decoded records and window drops. After both queues drain,
any received packets missing from the admission and rejection counters appear
in `unaccounted_after_receive` and fail the run. Compare sent and admitted
counts over elapsed time plus drain time. A saturated window can discard older
records even at zero packet loss. The script checks the counter balance, size
limits, queue drain and attribution of a fresh connection after overload.
It reports the collector process memory sampled every 25 ms, separate ETS
storage and snapshot durations including completions beyond the one-second
production deadline. These are local test observations, not sizing guarantees.

Stopping, changing collector settings or restarting discards observations.
The committed plan still contains static device labels and addresses.
On a managed Worker the summary travels in a separate `flow_audit` event
after service reports. Use HTTPS/WSS and restrict audit access. DNS log
redaction and sampling are independent of this explicitly enabled feature.

#### DHCP identities

The default `lease_source` is `disabled`. Select `native` to correlate flows
with confirmed leases owned by this Worker. No lease export file is required.
Each DHCP runtime generates its own temporary `dhcp-…` labels. IPv4 uses
the allocation identity and IPv6 uses DUID and IAID. Labels rotate on runtime
replacement. They do not link the same client across protocols. The in-memory
index uses event timestamps to distinguish address reuse. It retains up to eight
intervals per address, pruning old intervals on subsequent writes. A restart
begins a new observation interval, even for a restored lease.

Sampled DNS query and response diagnostics can include `dhcp_client` when
`reveal_clients` is explicitly enabled in a live diagnostic window. This
lookup is independent of the Flow Audit source. Neither feature copies raw
lease identifiers into the DNS log or Flow Audit. Static device labels configured
by the operator still take precedence for Flow Audit.

Set `lease_source` to `local` to read `flow-audit-leases.json` in the private
Worker `data_dir` at startup and every 15 seconds.
Use a trusted producer to atomically rename a full snapshot into place. Give
only the Worker and producer access to the file. This mode is file-only.
The Worker leaves the input in place on shutdown.

The normalized JSON format is a list of objects with exactly four fields.

| Field | Meaning |
| --- | --- |
| `ip` | IPv4 or IPv6 unicast address in `networks`, unique within the snapshot |
| `mac` | Six-byte unicast address such as `02:00:00:00:00:08` |
| `starts_at_ms` | Inclusive Unix timestamp in milliseconds, no later than import time |
| `expires_at_ms` | Exclusive Unix timestamp in milliseconds, at most 366 days into the future |

A complete [Kea lease command response](https://kea.readthedocs.io/en/latest/arm/hooks.html#the-lease4-get-all-lease6-get-all-commands)
from `lease4-get-all` or `lease6-get-all` also works. Supply one reply object or
an array with one reply per family. Restrict exports to the monitored subnets
and supported finite lifetimes. The importer maps `ip-address`, `hw-address`,
`cltt` and `valid-lft`, where the last two fields are seconds. It skips inactive
leases, delegated prefixes and leases without a MAC. It never infers identity
from DUIDs or hostnames. Merge pages at the producer before publishing a
normalized snapshot. A page is incomplete and is rejected.

A snapshot is limited to 512 KiB and 1,024 lease rows. An empty list ends all
active leases. A missing or rejected file leaves the previous intervals in
effect until expiry and pauses DNS bypass detection. A successful import
resumes matching. Producer freshness matters because a missed early release
can otherwise leave an address associated with its old owner until expiry.

Static labels take precedence. On unlabelled addresses, the Worker looks up
the owner independently at DNS response time and flow start time. It tracks
renewals, handovers and gaps. The same MAC gets the same temporary device
ID across IPs and address families. IDs change on collector restart. The raw
MAC remains local to the input. Ended leases remain available for 40 minutes
to attribute delayed flows, with limits of 64 intervals per address and 8,192
intervals total. The Worker keeps a boundary timestamp for older gaps while
DNS history could still exist.

#### OPNsense Kea synchronization

Select `lease_source = "opnsense"` to poll the gateway directly. The Worker
needs no lease export job. Configure a dedicated [OPNsense API key](https://docs.opnsense.org/development/how-tos/api.html)
with the narrowest available lease search privileges. Restrict its use to
the Worker network. Keep the private data directory accessible only to the
service owner. Atomically install a regular file `flow-audit-opnsense.json`
there with mode 0600 or 0400, at most 8 KiB. Do not put secrets in the plan.

| JSON property | Value |
| --- | --- |
| `url` | HTTPS origin such as `https://gateway.example.test:8443`. No credentials, base path, query or fragment. |
| `key`, `secret` | Strings from the dedicated API credential. |
| `ca_file` | Optional absolute path to a trusted PEM CA file. Omit to use system trust. The hostname or IP must match the certificate. |
| `families` | Optional array of monitored families, e.g. `[4]`, `[6]` or `[4,6]`. Defaults to the families in `networks`. |

The Worker rereads the file at start and every 15 seconds. One linked task
per collector makes read-only POST searches to `/api/kea/leases4/search`
and/or `/api/kea/leases6/search`. TLS verification is mandatory. Redirects
are rejected. The request budget is eight seconds across both families,
with a hard ten-second timeout. Stopping the collector cancels the request.

Each [search response](https://github.com/opnsense/core/blob/26.7/src/opnsense/mvc/app/controllers/OPNsense/Kea/Api/LeasesController.php)
must be a complete first page with matching counts, up to 1 MiB per family.
The Worker computes the last lease start from
[`expire - valid_lifetime` in seconds](https://github.com/opnsense/core/blob/26.7/src/opnsense/scripts/kea/get_kea_leases.py)
and imports at most 1,024 active finite leases with MACs on monitored
networks. It ignores delegated prefixes, inactive entries and hostnames.
If any selected family fails, the Worker rejects the entire refresh.
An empty grid can also indicate a backend failure. The Worker reports it
as unavailable and preserves previous leases until expiry. Select only
families served by Kea. During an outage an early release may go unseen.
DNS bypass checks pause and require another 60 seconds of healthy coverage
after recovery. Other collection continues.

#### Interpreting alerts

Every snapshot rechecks all five minutes of traffic before limiting the display
to 32 pairs and 24 recent alerts. A corrected lease or delayed DNS evidence can
clear an alert. The Worker keeps this state in memory. A managed Worker
can opt into [incident history](../yellow_dog_management/README.md#flow-audit-history)
with `history_days` in the published configuration. Standalone Workers
have no database or durable alert queue. All settings below belong to the
audit service's `config`.

| Pattern | Condition for review |
| --- | --- |
| Possible DNS bypass | At least three distinct outbound starts to one peer spanning 30 seconds, with no matching DNS evidence for that device and peer. Only starts after a 60-second warm-up count. A functioning local DNS service and recent address responses are required. |
| Asymmetric upload | Sum bytes for each device across peers. The default requires at least 10 MiB uploaded and upload at least eight times download. Only flows fully inside the quiet period count. |
| Possible beaconing | At least six distinct starts to a peer on the same transport and destination port over at least one minute. Across the last 64 starts, interval standard deviation must be at most 10% of the mean and each interval within 20% of it. |

Set `upload_threshold_bytes` (1 through 1 TiB), `upload_ratio` (2 through
1,000), `quiet_start_utc` and `quiet_end_utc` (0 through 23). The default
period runs from 00:00 to 06:00 UTC, excluding the end. Midnight wrap is
supported. Equal hours select the whole day. The configured period is a
proxy for inactivity. The collector has no access to screen-lock state.

`exclude_peers` accepts up to 128 CIDRs and only affects alerts. The two
connection-based rules also skip remote ports 53 and 123. They use TCP flows
with SYN or UDP conversations with known ports. Abutting exports for the
same five-tuple are collapsed. The decoder ignores exact retransmissions
among the last 32 accepted data packets per exporter and Source ID.

Missing observations can cause false positives. Queue or table capacity loss
pauses bypass detection for five minutes. A saturated answer history suppresses
this check for the affected pair. Check gateway clock sync, DNS visibility,
NAT, background backups and keepalives before interpreting an alert. The
collector cannot prove intent. Alerts never trigger blocks automatically.

#### Temporary blocks

`response_mode` defaults to `disabled`. On a managed Worker, publish `dns`,
`alias` or `both` to allow [manual response](../yellow_dog_management/README.md#manual-response).
Use a verified HTTPS Management URL (WSS). Plain WebSocket policy delivery is
limited to literal loopback addresses `127.0.0.1` and `::1` for local tests.
Keep the clocks synchronized. The Worker accepts full sets for its applied
revision, issued up to 60 seconds ago or at most five seconds ahead.
Standalone TOML and committed snapshots never carry live policies.

DNS returns NXDOMAIN for **exact names** on forwarded and recursive lookups
across clients of this Worker. Query ACLs and authoritative data take
precedence. The Worker checks the rule before consulting its upstream cache
and again after resolution. The synthetic reply stays out of that cache.
Expiry is checked per query even during a Management outage. Clients can
still use cached results, direct connections and other resolvers.

#### OPNsense external alias

1. Create and enable a dedicated **External (advanced)** alias on OPNsense.
   Install and test a destination block rule for the intended clients,
   interfaces and IP families. Make this Worker the sole writer. Ensure that
   losing access to a shared destination cannot cut off gateway management.
2. Create a separate API credential from the read-only Kea credential.
   Limit access to the Worker and required [firewall API](https://docs.opnsense.org/development/api/core/firewall.html)
   operations under `/api/firewall/`. The Worker reads `alias/get_alias_u_u_i_d`,
   `alias/get_item`, `alias_util/aliases` and `alias_util/list`. It POSTs to
   `alias_util/find_references`, `alias_util/add` and `alias_util/delete`.
3. Atomically install `flow-audit-alias.json` in the private Worker `data_dir`
   as a regular file with mode 0400 or 0600, at most 8 KiB. Set the JSON
   properties `url`, `key`, `secret`, optional `ca_file` as described for
   [Kea](#opnsense-kea-synchronization), and `alias` to the exact table name.
   Omit `families`. Keep all gateway credentials out of published plans.
4. Confirm a short block against a controlled test IP. Verify the table,
   rule hits and a new connection, then revoke and check removal. Alias
   acknowledgement verifies membership only. The Worker never creates rules,
   reloads the firewall, flushes the table or terminates existing sessions.

The Worker checks the alias type, UUID and active table, skips pre-existing
addresses and reads changes back. It journals the gateway scope and addresses
in `flow-audit-alias-state.json` before adding them. Preserve this private file
and directory across upgrades. Never run two Workers with the same identity
or share the alias with another writer. After journal loss, inspect the alias
and remove any orphaned addresses manually.

The Worker reconciles changes, expiry and outstanding cleanup approximately
every 15 seconds, with an immediate attempt when the desired set changes.
If the Worker stops or the gateway is unreachable, an address can outlive
its expiry. On restart the journal authorizes cleanup only. Management must
resend current policies to apply them. Keep the original gateway, alias UUID,
credentials and data directory available until withdrawals are acknowledged.
Before retiring a Worker, revoke all policies and verify the live table.

### DoH behind a reverse proxy

By default, enabled DoH requires a Worker `certificate_id` and uses the socket
peer for DNS policy. To terminate HTTPS at a reverse proxy, open **DNS settings →
DoH**, choose **Reverse proxy (HTTP to Worker)**, and set a dedicated backend
address and port such as `127.0.0.1:8053`. Enter only the proxy source networks
under **Trusted proxy CIDRs**, save and publish the target. The proxy holds the
certificate. Keep the plaintext hop on loopback or an isolated network.

For a local plan, replace the `config = ...` line under `[[services]]` in
`examples/plan.toml` with the following DoH-only configuration. Adjust
`allow_query` to the intended **client** networks.

```toml
[services.config]
listen = { mode = "specific", addresses = ["127.0.0.1"] }
allow_query = ["192.0.2.0/24", "2001:db8::/32"]

[services.config.transports]
udp = { enabled = false }
tcp = { enabled = false }
doh = { enabled = true, port = 8053, reverse_proxy = { trusted_cidrs = ["127.0.0.1/32"] } }
```

For Caddy on the same host, use this Caddyfile with your public hostname.

```caddyfile
dns.example.com {
    reverse_proxy /dns-query 127.0.0.1:8053
}
```

The proxy must preserve the GET query string or the POST body with
`Content-Type: application/dns-message` and `Content-Length`. Use HTTP/1.1 to
the Worker. At the public edge, overwrite client-supplied forwarding headers.
Caddy sets these headers by default. For nginx, use the following location
inside the HTTPS server block.

```nginx
location = /dns-query {
    proxy_pass http://127.0.0.1:8053;
    proxy_http_version 1.1;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $remote_addr;
}
```

The Worker rejects peers outside `trusted_cidrs` with HTTP 403. It requires
one `X-Forwarded-Proto: https` header and one `X-Forwarded-For` header containing
IP addresses without ports. For a chain of up to 32 addresses it walks from
right to left past trusted proxies. The resulting client address selects the
DNS View or `allow_query` policy. Missing or invalid forwarding information
returns HTTP 400. Direct HTTPS ignores these headers.

## Local DNS logging

The Worker emits five versioned event categories. Use `worker_id`, `service_id`,
`config_revision` and `request_id` to follow one question, then order its events
by `sequence`. A TCP session can carry many requests and DoQ uses wire ID zero.
Timestamps are UTC. Durations use a monotonic clock and are in microseconds.

| Category | What it tells you |
| --- | --- |
| `general` | Lifecycle, binding, certificate reload or fallback, commit and recovery, internal errors, early rejection and overload. |
| `query` | One decoded question after client selection, including denied questions. Shows protocol, effective client, verified proxy peer when applicable, type, class, RD, View and policy decision. |
| `response` | Final DNS bytes, extended RCODE, flags, counts, path, cache outcome, transport attempts, elapsed time and local write result. A local CNAME can have both authoritative and upstream stages. |
| `forward` | Forward zone, ordered attempts, retry cause and terminal failure. |
| `recursive` | Root start, referrals, address lookups, aliases, delegation and answer cache hits, fallback and budget failures. |

A transport attempt has its own `transport` and `duration_us`. UDP truncation
followed by TCP uses the same server ordinal but contributes two attempts.
An answer cache hit contributes zero. `handed_off` means Abyss received a UDP
reply action. `sent` records a successful local stream write. Neither confirms
remote receipt. `send_failed` preserves the generated DNS result. A failed
resolution without a packet uses `no_reply` and a null RCODE. HTTP and framing
rejections before DNS admission have no query/response pair.

### Service logging policy

The optional `config.logging` table applies to a single DNS service, with
either listener format. This example uses a table for `config`. If your
service already defines an inline `config = { ... }`, add `logging` inside
that inline table instead.

```toml
[services.config.logging]
categories = ["general", "query", "response", "forward", "recursive"]
sample_ppm = 10_000
slow_ms = 500

# Optional one-minute diagnostic window. Replace the example UTC timestamps.
[services.config.logging.diagnostics]
starts_at = 1_700_000_000
expires_at = 1_700_000_060
sample_ppm = 1_000_000
details = true
reveal_names = false
reveal_clients = false
```

The first table shows the defaults. Choose unique categories or use `[]` to
keep only counters. Sampling is an integer from 0 to 1,000,000 requests per
million (10,000 means 1%). A zero rate still allows rate-limited summaries
for errors and slow requests. The slow threshold ranges from 0 to 86,400,000 ms.

Only `diagnostics` can enable step details or reveal names and addresses.
These three switches default to false. The window inherits the categories
and slow threshold, and defaults to full sampling. Both endpoints are required
Unix seconds in UTC. The start is inclusive, the end exclusive, and the
interval must last 1–3,600 seconds. Keep Worker clocks synchronized.
Late delivery, rollback or restart uses the original deadline. Outside the
window the Worker resumes masked baseline logging. Unsampled summaries
always mask names and client addresses.

The policy participates in the plan digest. Increment the plan revision on
local reload or publish the service draft from Management. Changing only
logging keeps the listeners, existing TCP sessions and answer cache. Each
request keeps its sampling and disclosure decisions through delivery.
Output paths, disk limits and retention stay under local operator control.

### Inspecting a request

Use the local release console described above. Select a service for one minute
of full sampling and upstream details, keeping names and clients masked.

```elixir
alias YellowDog.Worker.{Dns.Log, EventLog}
Log.configure(%{service_id: "dns-primary", sample_rate: 1.0, details: true}, 60)
EventLog.stats()
EventLog.recent() |> Enum.filter(&(&1[:service_id] == "dns-primary")) |> Enum.take(-20)
Log.reset()
```

Each `configure/2` call replaces a single local override for 1–3600 seconds.
Matching requests use this override in full. Unmatched requests continue
using the service policy. Expiry or reset restores the service policy for
new requests, including any diagnostic window still active. The override does not
change a plan, restart a listener, clear an answer cache or survive VM restart.

| Option | Default | Meaning |
| --- | --- | --- |
| `categories` | All five atoms | Select categories independently. An empty list keeps counters and disables DNS events. The sink can still report its own overload. |
| `sample_rate` | `0.01` | Fraction from 0 to 1. Query and response share one sampling decision. |
| `slow_ms` | `500` | Unsampled slow or failed requests can produce a masked response summary. NXDOMAIN alone is a normal result. |
| `details` | `false` | Include individual upstream steps on sampled requests. Failures and retries can still emit rate-limited summaries. |
| `service_id`, `protocol` | `nil` | Optional service string and protocol atom (`:udp`, `:tcp`, `:dot`, `:doh`, `:doq`) restrict the override. |
| `reveal_names`, `reveal_clients` | `false` | Explicit opt-ins for sampled DNS names (including zones and subqueries) and client/proxy addresses. Default masking uses IPv4 /24 and IPv6 /48. |

No raw packets, answer records, HTTP URLs, proxy headers or credentials are
included in DNS events. Treat logs as sensitive, including upstream addresses.
Previously emitted fields stay in the recent window and any external collector
until evicted. Resetting the policy only affects future requests.

### Capacity and failure handling

General events use OTP Logger. Other events use JSON Lines on stdout, which
may also carry normal release output. The producer admits at most 2,048 queued
events plus 128 reserved warning/error slots, with a 4 KiB per-event limit.
A separate process encodes up to 128 at a time. A blocked writer can lose
events without growing an inbox of DNS requests. Repeated warnings and
unsampled summaries are limited to ten per key per second. The next admitted
summary reports the previous window's suppressed count.

`EventLog.recent/0` is an asynchronous, oldest-first window of at most 1,024
events and 1 MiB of accounted payload. `EventLog.stats/0` tracks queries,
delivery outcomes, RCODEs, cache hits, upstream transports, rejections and
duration buckets independently of sampling. Check `sampled_out`, `rate_limited`,
`dropped_overload`, `dropped_oversize` and `output_errors` before interpreting a
gap. Counters and recent events reset if the log process restarts. Use the host
collector for retention. WorkerPlan and Management reports carry no log data.

## Persistence and recovery

`data_dir` is owned by one LocalStore. A kernel flock held by a child process is
released when its owning process/VM dies; a second Worker is refused. The snapshots
are complete generated TOML, addressed by SHA-256 of canonical encoded bytes. These
storage hashes are distinct from shared semantic resource/plan digests.

The store writes a uniquely named temporary file, checks file sync and close,
reads/validates the generated TOML, renames it to the immutable snapshot name, and
checks directory/filesystem synchronization with GNU `sync -f` (Linux syncfs).
Only then does it write/sync/read back a temporary commit pointer and atomically
replace `current`, followed by synchronization. The pointer names both active and
previous snapshots. Prepared but uncommitted files never become startup state.
A post-rename synchronization error attempts a synchronized pointer rollback;
failure of rollback is explicitly `commit_uncertain`, never success.

LocalStore also atomically replaces one bounded, checksummed
`journal/transition.toml` under the same directory lock. It retains the latest
attempt, exact base pointer/last-valid hash, candidate hash, phase and ordered
forward/recovery service outcomes, without duplicating plans or storing PIDs.
Complete-plan adapter validation precedes staging. Durable intent precedes effects;
each dispatch is recorded before execution and its observed acceptance or confirmed
owned termination afterward. Lost outcome persistence stops forward work and
reports uncertainty. Commit intent, synchronized pointer replacement,
`pointer_committed` and completed finalization all precede a successful reply.

Restart chooses the base for incomplete application/commit intent, even when a
candidate pointer is readable. Only a matching pointer and `pointer_committed` or
completed-commit checkpoint permit candidate recovery, after checked synchronization
and real runtime reconciliation. Interrupted first boot without a base stays not
ready until explicit reload; it never implicitly retries editable source. Invalid,
unsupported or unrelated journals fail explicitly. Journal-free directories remain
compatible. Completed historical rejection is diagnostic rather than permanent
storage uncertainty; finalization failures still return errors, never retroactive
success. Status/check only observe; managed controller repair is coordinated through
the same manager/journal path. Healthy semantic no-ops perform zero persistence
operations, including journal writes; projection repair preserves sound snapshots
and `current`.

An explicit retry first reconciles an unfinished attempt and checkpoints its
recovery before staging another plan or returning unchanged. A failed recovery
checkpoint halts further actions and remains visible as persistence uncertainty;
a later explicit retry must reconcile again. Journal APIs reject missing or
out-of-order transitions without advancing durable state. Recovery through a
valid previous snapshot retains the corrupted-active warning in status/check.

Recovery verifies snapshot bytes and parses the full shared plan. If the active
snapshot is damaged and the previous one is valid, status reports recovery on the
previous version. Corrupt commit records fail explicitly. No garbage collection is
implemented: active, previous and staged snapshots are all retained. Operators must
monitor disk usage. The fault tests exercise write/permission/sync failures and
process interruption; they do not simulate every filesystem or physical power loss.

## Verification

Run from the repository root. These service checks are separate from the dedicated
architecture gate. Known runtime/UI defects and external-resource source-format
work are deferred while completing the split; do not add skips to hide failures.

```sh
devenv shell -- mix cmd --app yellow_dog_worker mix test
devenv shell -- scripts/e2e/release_smoke.sh yellow_dog_worker
devenv shell -- env MIX_ENV=prod mix release yellow_dog_worker --overwrite
devenv shell -- python3 apps/yellow_dog_worker/test/worker_transition_crash.py \
  _build/prod/rel/yellow_dog_worker/bin/yellow_dog_worker
```

The release smoke uses real sockets and independent OS restarts, including SIGKILL.
It unsets Management/database environment settings, checks release dependencies,
serves SOA/NS/A on UDP and TCP, reloads during queries, verifies no-op file/PID
stability, rejects a second directory owner, and proves stopped-state persistence
and later explicit start with updated data. See `docs/phase1/track-b-report.md` for
historical isolated results. Current integrated evidence and remaining acceptance
gates are in `docs/phase1/integration-progress.md`.

The dedicated journal crash harness installs test-only barriers in the actual
release through local RPC, blocks at precise dispatch/action/commit boundaries,
and SIGKILLs independent OS processes. It checks source-absent recovery using an
independent UDP/TCP SOA/NS/A client, stopped intent and explicit first-boot reload.
These are process-crash tests, not proof against physical power loss. Unit faults
exercise the actual FileOps open/write/file-sync/close wrapper and store readback,
rename and directory synchronization paths. Test logs/data stay under `/tmp`.
