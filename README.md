# Yellow Dog

![Yellow Dog](./priv/yellow_dog.png)

Phase 1 has exactly two independent business releases:

- `yellow_dog_management`: PostgreSQL-backed DNS data UI/API, reviewed
  [Route 53 and Cloudflare synchronization](docs/phase1/management-data-workflow.md#cloud-dns),
  logical Workers, immutable resource versions, target publication and TOML export.
  Optional [proxy rule subscriptions](apps/yellow_dog_proxy_rules/README.md) compile
  GFWList and local domains into raw, Squid, Clash, Switchy and PAC downloads.
- `yellow_dog_worker`: local TOML or authenticated Management WebSocket target push, durable
  committed snapshots, explicit reload, and DNS over UDP/TCP (authoritative zones, forward
  zones and optional recursion). Optional [Flow Audit](apps/yellow_dog_worker/README.md#flow-audit)
  associates NetFlow v9 traffic with static labels, native, file or OPNsense Kea leases
  and recent DNS answers. It runs inside the Worker and shows possible DNS
  bypass, asymmetric uploads and periodic connections in the Management console.
  [Alert history and notifications](apps/yellow_dog_management/README.md#flow-audit-history)
  and [operator-confirmed temporary blocks](apps/yellow_dog_management/README.md#manual-response)
  are independently disabled by default.
  Standalone and managed Workers support opt-in [DHCPv4 and DHCPv6](apps/yellow_dog_worker/README.md#native-dhcp)
  for a directly attached network using the local `ex_dhcp` protocol library.
  Management can [publish pools and reservations and inspect live leases](apps/yellow_dog_management/README.md#native-dhcp).
  Both services default to off.

Service configuration belongs to Management; network services execute on Worker.
Netboot and Identity are exclusively Worker capabilities, not Management boot
servers or a central identity/trust authority. Their implementation is deferred.
The architecture-only slice is verified. The current task transfers original UI
source directly into Management's compiled `ManagementUI.Redesign` tree for later
redesign, with compilation/runtime failure accepted. Source coverage and provenance
are in `docs/phase1/ui-source-migration.md`; backend redevelopment and Worker
runtime failures remain deferred and are not claimed fixed.

Management can create data without any Worker records. Under Management → Workers
(`/management/servers`), create a Worker using its name and copy the generated token
configuration to the Worker host. Workers connect over a WebSocket, receive confirmed
targets as they are published and report actual execution state. Local exported TOML remains supported. Legacy business-data
migration and mixed-runtime compatibility are excluded.

## Download Worker for Linux x86_64

The [GitHub Releases page](https://github.com/gsmlg-dev/yellow-dog/releases) provides
`yellow-dog-worker-vVERSION-linux-x86_64.tar.gz` and its `.sha256` checksum.
The package includes the Erlang runtime, native socket library, configuration
examples and startup instructions. It does not require Elixir or Nix on the host.
The supported baseline is Debian 12 x86_64 (glibc 2.36/OpenSSL 3), with the system
libraries and `flock`/GNU `sync` listed in the packaged README.
See the [Worker DNS configuration guide](apps/yellow_dog_worker/README.md#supported-configuration)
for authoritative zones, forwarding and recursive resolution.

See [Worker download instructions](scripts/release/worker-linux-README.md).
The release workflow builds this package in Debian and verifies its extracted
executable, DNS UDP/TCP, committed recovery, stopped state and managed bootstrap
inside a clean Linux container before uploading the Worker asset.

## Build From This Checkout

Run Mix commands inside the repository's Nix devenv:

```sh
devenv shell
mix deps.get
mix compile --warnings-as-errors
MIX_ENV=prod mix release yellow_dog_management
MIX_ENV=prod mix release yellow_dog_worker
```

The Management release builds its [local CSS and LiveView client](apps/yellow_dog_management/README.md#asset-build)
with DuskmoonBundler. Run `mix assets.build` to regenerate them during development.
The generated files stay out of Git. Asset builds require no Node.js, Bun or npm CLI.

The Management release includes database commands that work without Mix:

```sh
_build/prod/rel/yellow_dog_management/bin/yellow_dog_management setup
_build/prod/rel/yellow_dog_management/bin/yellow_dog_management migrate
```

Both require `YELLOW_DOG_MANAGEMENT_DATABASE_URL`. `setup` creates the database if
missing and applies all pending migrations; the database role needs `CREATEDB`
permission when creation is necessary. `migrate` only applies pending migrations
to an existing database. Repeated runs preserve existing data and report
`applied_migrations=0` when up to date. These commands do not start the UI or
Worker services, and normal `start` does not automatically migrate or create a
database. There is no sample-data seed step.

The products share `yellow_dog_config_spec`. Worker uses `ex_dns`, `ex_dhcp`
and Hex `abyss` (`~> 1.0`) for UDP services without a DHCP Rust NIF. Management serves HTTP/LiveView through Hex
`gaoxy_http` and its `gaoxy_websock_adapter`, using Hell TCP and core Abyss
infrastructure without starting Worker services. Neither product requires Bandit
or ThousandIsland. See [the HTTP migration guide](docs/phase1/gaoxy-http-migration.md).
The retained, excluded DHCP client selects
Hex `abyss_raw` 0.9.0 only in production; neither default product selects or ships
that native package. See [the migration and validation guide](docs/phase1/abyss-raw-migration.md).
Both products use the same ConfigSpec and fixtures under
`apps/yellow_dog_config_spec/`. No source assembly, pending documentation patch,
Node/console asset build, or legacy service startup is needed.

Legacy applications remain reusable source, not supported business releases.
`yellow_dog_management_core`, `yellow_dog_server`, the combined `yellow_dog`
release, and their console/server startup aliases are retired. The cancelled
Netman product, Agent, node domain and UI have been removed; Worker is the only
node type. Shared DHCP client and resolver libraries remain retained source.
See [Netman removal and database cleanup](docs/phase1/netman-removal.md).
Historical Track A/B reports describe pre-integration runs; they are not current
acceptance evidence.

## Management

Use a dedicated PostgreSQL database. Database credentials are read at runtime,
not during compilation. Normal Ecto migrations are explicit:

```sh
export YELLOW_DOG_MANAGEMENT_DATABASE_URL=postgres://postgres@127.0.0.1:5432/yellow_dog_management
export YELLOW_DOG_MANAGEMENT_PORT=4270
_build/prod/rel/yellow_dog_management/bin/yellow_dog_management eval 'YellowDog.Management.Release.migrate()'
_build/prod/rel/yellow_dog_management/bin/yellow_dog_management start
```

Open `http://127.0.0.1:4270` directly; there is no login or UI/API authentication.
The default listener is loopback (`127.0.0.1`) on port `4270`. Anyone who can reach
it can read, modify, and export business data. Use an external authentication/TLS
reverse proxy for remote access. All-interface development binding is explicit
and must be restricted to a trusted network or protected by that proxy.
See `apps/yellow_dog_management/README.md` for
the API, concurrency controls, immutable targets, and supported DNS data.

For development, devenv supplies a project-specific PostgreSQL Unix socket and
database environment variables; it does not bind a TCP port:

```sh
devenv processes up -d
devenv processes list
```

This starts PostgreSQL, initializes/migrates the development database, then starts
Management on `127.0.0.1:4270` and a separate Worker that automatically connects
to it. Open `http://127.0.0.1:4270/management` locally.
The first start creates **Devenv Worker** using the existing token
enrollment flow; anonymous initialization remains controlled by the Workers page.
Its private bootstrap and durable state persist under `.devenv/state/worker/`,
and subsequent starts reuse the same identity and token. Configure and confirm a
target in Management to start its services.

Database data persists under `.devenv/state/postgres/`; Management artifacts and
backups stay under `.devenv/state/management/`. Stop all three processes with
`devenv processes down`. To run Management alone, use
`devenv processes up -d management`.

For explicit LAN UI development, create a machine-local `devenv.local.nix`
(automatically loaded by devenv and ignored by Git), using your server address
and trusted private network:

```nix
{lib, ...}: {
  processes.management.env = {
    YELLOW_DOG_MANAGEMENT_BIND_ADDRESS = lib.mkForce "0.0.0.0";
    YELLOW_DOG_MANAGEMENT_AUTH_MODE = lib.mkForce "trusted_lan";
    YELLOW_DOG_MANAGEMENT_RESOURCE = "http://10.100.10.15:4270";
    YELLOW_DOG_MANAGEMENT_TRUSTED_LAN_NETWORK = "10.100.0.0/20";
  };
}
```

Run `devenv processes down` followed by `devenv processes up -d` to load changed
process configuration; a process restart alone retains its previous environment.
LAN UI trust is limited to direct peers in the configured network. HTTP v1 and
MCP stay unavailable in this mode. See [Management integration security](docs/phase1/management-integration-security.md)
for its Host, Origin, session and legacy-route boundaries.

### Management Overview and Events

The overview displays real logical Worker/Zone counts, six read-only
Worker presets and the latest five durable PostgreSQL audit events.
Refresh is read-only. `/management/events` shows desired Worker events
and exposes committed/rejected transaction outcomes and JSON details for the
latest 100 retained audits. These are not remote execution, Worker application
or task-completion claims; nonpersisted requests are not invented into history.

Run only this feature's real PostgreSQL/Chromium/restart acceptance with:

```sh
devenv shell -- scripts/e2e/phase1_postgres.sh scripts/e2e/management_overview.sh
```

### Management Backups

`/system/backups` provides optional labels (at most 128 UTF-8 bytes), catalog
metadata, durable Styx creation/deletion jobs, asynchronous verification, and
downloads at `/api/backups/:id/download`. Pending/deleting states refresh
automatically; queued work is not successful completion. Deletion requires
confirmation, can be canceled, and removes only the selected backup package,
not live business data or selected GeoIP artifacts.

Each private current-format package contains a PostgreSQL custom-format dump,
a JSON manifest with per-table counts and digests, and the immutable GeoIP
artifact files referenced by the captured catalog. Ordinary concurrent writers
may continue: manifest counts, artifact references and `pg_dump --snapshot`
use the same exported PostgreSQL snapshot. Concurrent schema migration/DDL and
schema/software-version conversion are outside this backup scope. Worker local
state, live Logger/ETS/socket/process state, deployment credentials, and the bytes
of earlier backup archives are excluded.

The snapshot may include this backup's own pending catalog row and in-progress
job state; it precedes their later ready/completed receipts. Verification reports
`byte_integrity`, not full recoverability or a successful restore.
`/system/backups/restore` supports selection, byte verification and acknowledgment
of destructive downtime requirements, but **restore execution remains
unavailable**. There is no executable restore CLI or live-database restore action.

The parent reports the final 33 scoped tests, owned-file formatting and the
current native/release/Chromium E2E passing, including isolated staging PostgreSQL
restore and identical-archive adoption on retry after publication but before the
ready catalog commit. Destructive live/offline restore execution was not
exercised and remains unimplemented. See the backup section of
`docs/phase1/ui-migration-matrix.md` for exact evidence, development deployment
observations and remaining destructive-recovery gates.

## Worker

The Linux Worker requires `flock` from util-linux, GNU coreutils `sync` (including
`sync -f`), and `/bin/sh`. The devenv includes these tools. A packaged runtime must
put them on `PATH`; no database, Management URL, Agent, or credential is required.

```toml
worker_id = "edge-01"
data_dir = "/var/lib/yellowdog-worker"
source = "/etc/yellowdog-worker/target.toml"
```

Save this machine-local bootstrap separately from the Management-exported target.
The target's `worker_id` must match it. Start with:

```sh
YELLOW_DOG_WORKER_BOOTSTRAP=/etc/yellowdog-worker/bootstrap.toml \
  _build/prod/rel/yellow_dog_worker/bin/yellow_dog_worker start
```

For development, `mix worker.run` starts only Worker and its dependencies. See
`apps/yellow_dog_worker/README.md` for explicit lifecycle/reload commands, local
snapshot recovery, file permissions, and SOA/NS/A configuration.

## Architecture Validation

From the repository root, run the dedicated architecture-split gate:

```sh
devenv shell -- scripts/e2e/architecture_smoke.sh
```

It compiles the production root with warnings-as-errors, builds exactly the two
business releases, and checks root app/release selection, isolated runtime config,
full artifact dependencies, and the purity and byte equality of shared ConfigSpec.
It does not start Management, PostgreSQL, or Worker services and is separate from
full service/UI acceptance.

## Scoped Service and Contract Validation

Run the following commands from the repository root inside `devenv shell`:

```sh
mix cmd --app ex_dhcp --app yellow_dog_config_spec --app yellow_dog_worker mix test
scripts/e2e/phase1_postgres.sh mix cmd --app yellow_dog_management mix test
mix format --check-formatted mix.exs config/config.exs apps/yellow_dog_management/mix.exs apps/yellow_dog_worker/mix.exs
(cd apps/yellow_dog_config_spec && mix format --check-formatted)
```

Run actual release smokes against disposable state, not an operator's database:

```sh
scripts/e2e/phase1_postgres.sh scripts/e2e/release_smoke.sh yellow_dog_management
scripts/e2e/release_smoke.sh yellow_dog_worker
```

The PostgreSQL helper starts an isolated cluster on a temporary loopback port,
exports its fresh database URL only to the command, stops it on exit, and retains
its data/logs under the printed temporary directory. Release tests inspect complete
transitive application contents and actual process-owned listeners.

Release smokes and fixture tests do not replace the final file-only interoperability
gate: Management's actual export must boot/recover Worker after both
Management and PostgreSQL stop. This is a separate service integration check, not
the dedicated architecture gate. Known runtime/UI defects and external-resource
source-format work are explicitly deferred while completing the architecture
split; failures must not be hidden with new test skips. Current evidence and
remaining work are tracked in `docs/phase1/integration-progress.md`.

Run the real file-only gate from the same checkout:

```sh
devenv shell -- scripts/e2e/file_gate.sh
```

It builds both products without assembling source trees, creates and confirms
targets through HTTP without authentication, and stops both Management and its disposable
PostgreSQL cluster before booting Worker. Its selected exports and process logs
are retained under `/tmp/yellow-dog-file-gate-*`. The gate compares actual UDP/TCP
SOA/NS/A content to those exports and exercises local recovery, stopped intent,
zone change/removal and equivalent no-write reloads. It does not replace the
separate blocked-shutdown, TCP concurrency or negative-SOA-TTL regressions.

## Linux Packages

The pinned Nix flake exposes two independent packages and two images:

```sh
nix build .#yellow_dog_management
nix build .#yellow_dog_worker
nix build .#docker-management
nix build .#docker-worker
```

The flake also exports `nixosModules.worker` for managed Worker deployment:

```nix
imports = [ inputs.yellow-dog.nixosModules.worker ];
services.yellow-dog-worker = {
  enable = true;
  bootstrapFile = "/run/secrets/yellow-dog-worker-bootstrap";
};
```

For VPN deployment, enable **Allow anonymous Worker initialization** on Management's
Workers page and use a bootstrap containing only
`management_url = "http://VPN_MANAGEMENT_ADDRESS:4270"`. Worker saves its identity
and credential before registration and reuses them across retries and restarts.
The module defaults state to `/var/lib/yellow-dog-worker`; set explicit `data_dir`
to that absolute path for manually provisioned bootstrap configurations.
Keep credentials outside the Nix store. The module supplies a dedicated systemd service,
runtime credentials and release cookie, persistent state and DNS low-port access.
See [NixOS deployment instructions](docs/deployment/worker-nixos.md) for flake
pinning, SOPS, private CA/mTLS, Management prerequisites and actual DNS validation.
The scoped VM check is `nix build .#checks.x86_64-linux.worker`.

`default` aliases Worker; it is not a third product. Both x86_64 and aarch64 Linux
are supported. The Management Nix wrapper supplies `inotifywait` for proxy rule
updates. The Worker wrapper supplies util-linux, GNU coreutils and Bash.
These tools are on each release's `PATH` inside its Nix image as well. Both
images provide `/bin/sh` and omit PostgreSQL servers and deployment credentials.

When running a package or image directly, set `RELEASE_COOKIE` to a deployment-specific secret before running either Nix
package, including `setup` or `migrate`. The immutable Nix store cannot generate
`releases/COOKIE` at startup; `RELEASE_DISTRIBUTION=none` does not remove this
bootstrap requirement. Do not bake the cookie into an image.

The Debian Dockerfile selects one product using `MIX_RELEASE_NAME`. Build locally
without publishing using the devenv:

```sh
devenv shell -- ./build_img.sh 1.2.0 yellow_dog_management --load
devenv shell -- ./build_img.sh 1.2.0 yellow_dog_worker --load
```

Worker containers need a writable local state directory and a mounted bootstrap
and target; Management containers need a dedicated external PostgreSQL database
and network access restricted to trusted hosts or an external authentication/TLS
proxy. Use the explicit release commands above for migrations.

For a local Management image and persistent files:

```sh
docker build --build-arg MIX_RELEASE_NAME=yellow_dog_management \
  -t yellow-dog-management:latest .
docker volume create yellow-dog-management-data
```

Create `.env.management` with the connection to your dedicated PostgreSQL database
and a stable secret generated with `openssl rand -base64 64`:

```dotenv
YELLOW_DOG_MANAGEMENT_DATABASE_URL=postgres://user:password@database-host:5432/yellow_dog_management
YELLOW_DOG_MANAGEMENT_SECRET_KEY_BASE=replace-with-your-generated-secret
YELLOW_DOG_MANAGEMENT_BIND_ADDRESS=0.0.0.0
YELLOW_DOG_MANAGEMENT_PORT=4270
YELLOW_DOG_MANAGEMENT_ARTIFACT_DIRECTORY=/data/artifacts
YELLOW_DOG_MANAGEMENT_BACKUP_DIRECTORY=/data/backups
```

The database host must be reachable from the container. Run schema migrations
explicitly using the built-in `setup` command, then start the UI/API on
`http://localhost:4270`:

```sh
docker run --rm --env-file .env.management \
  -v yellow-dog-management-data:/data yellow-dog-management:latest setup
docker run -d --name yellow-dog-management --restart unless-stopped \
  --env-file .env.management -p 127.0.0.1:4270:4270 \
  -v yellow-dog-management-data:/data yellow-dog-management:latest
```

For upgrades or a pre-created database, use `migrate` instead of `setup`:

```sh
docker run --rm --env-file .env.management \
  -v yellow-dog-management-data:/data yellow-dog-management:latest migrate
# The same command is available inside a running container:
docker exec yellow-dog-management /usr/local/bin/yellow_dog_release migrate
```

The image entrypoint is the release binary and its default command is `start`.
To run a shell for diagnostics, use `docker run --rm --entrypoint sh IMAGE`.

Verify the packaged commands against disposable PostgreSQL with:

```sh
python3 scripts/e2e/management_release_commands.py --image yellow-dog-management:latest
```

The Management Debian image includes PostgreSQL 17 client tools for native backups;
its `pg_dump` supports PostgreSQL servers up to major version 17. PostgreSQL runs
separately from Management. The volume retains synchronized artifacts and backups
when the Management container is replaced.

Release tarballs contain ERTS but need the host's compatible Linux shared libraries;
Worker tarball hosts must also install util-linux/coreutils and provide `/bin/sh`.
Only the two products have tarball/image release matrices. Image publication is
explicitly opt-in on the manual image workflows; the existing release workflow
publishes only when manually dispatched. No workflow is dispatched by these
local validation commands.

## License

See `LICENSE`.
