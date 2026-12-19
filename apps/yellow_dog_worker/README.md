# Yellow Dog Worker (Phase 1)

An independent Linux service host. It obtains the shared ConfigSpec WorkerPlan from
local TOML or Management, runs DNS (authoritative zones, forward zones and optional
recursion), and recovers from its own committed snapshots.
It has no PostgreSQL or Management application dependency. It supports either
local TOML or an opt-in authenticated Management connection. Both submit complete
WorkerPlans through `YellowDog.Worker.submit_plan/2`, the same path as local reload.

Worker owns network-service execution, including Netboot and Identity. Management
authors service configuration but does not run provisioning or identity/trust
services. Only DNS is currently implemented here; restoring the
architecture does not require adding the remaining services or fixing runtime
failures. This ownership decision is not a claim of functional acceptance.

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
target as soon as it is published; the Worker applies it, reports observed DNS
states immediately and every 15 seconds within Management's 45-second contact
expiry. Lost connections and rejected joins reconnect with exponential backoff
from 1 to 30 seconds. There is no HTTP polling; `poll_interval_ms` is no longer
accepted. Only DNS is executable. HTTPS verifies the server certificate and
hostname. Optional `tls_ca_file`, `tls_cert_file`, and `tls_key_file` configure a
private CA and client certificate; client certificate and key must be provided
together. TLS file paths resolve relative to the bootstrap. Plain HTTP (`ws://`)
is not restricted by the Worker; use it only on loopback or a private network
such as a VPN, because the join payload (and token) then travels unencrypted. Redirects are refused; inbound messages are bounded to 1 MiB.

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
