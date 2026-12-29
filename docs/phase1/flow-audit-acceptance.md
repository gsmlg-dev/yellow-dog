# Flow Audit acceptance on OPNsense

Run this on an isolated LAN with a dedicated Worker and one authorized test
service. The local check never publishes policy. The optional gateway check
reads the configured alias. Only the manual response steps below change
policy. Record each result separately as passed, failed or untested.

## Prepare the lab

1. Upgrade both YellowDog releases together. On the **lab** Management
   database run `bin/yellow_dog_management eval 'YellowDog.Management.Release.migrate()'`
   with the release environment. Confirm the Worker is connected over WSS.
2. Publish a running [Flow Audit service](../../apps/yellow_dog_worker/README.md#flow-audit)
   with response disabled. Preserve client addresses at DNS and before NAT.
   Use [NetFlow v9](https://docs.opnsense.org/manual/netflow.html) at one
   observation point that sees both directions. Set the exact exporter source
   and local CIDRs. Synchronize the gateway, Worker, Management and client clocks.
3. Use a dedicated external IP with one direct, positive-TTL A or AAAA record
   and a listening TCP service. Use forwarding or recursion on this Worker.
   Avoid shared destinations and authoritative overrides. The LAN client's DNS
   and TCP connections must use the same source IP. Test each IP family
   separately. The addresses and domain below are documentation placeholders.
4. For dynamic identity, set up [Kea](../../apps/yellow_dog_worker/README.md#opnsense-kea-synchronization)
   and wait for a current lease before testing. Remove any static label for
   the test IP. Static labels take precedence.

## Establish a read-only baseline

Run from the Worker release directory on the host. The default check makes
no gateway requests. It returns aggregate counters and timestamps.

```sh
bin/yellow_dog_worker rpc 'IO.puts(Jason.encode!(YellowDog.Worker.flow_audit_check()))'
```

Check `revision` against the published target. Compare counters between reads
on the same revision and `collector_since_ms`. An ingress status describes the
latest accepted datagram. Use the counter changes for mixed packets.

| Observation | Next check |
| --- | --- |
| `not_running`, `unavailable`, `binding_changed` | Verify service readiness and publication. Start over on a stable binding. |
| `no_datagrams`, `quiet`, `exporter_rejected` | Check traffic, UDP destination and exporter source. Quiet means no accepted input for over five minutes. |
| `waiting_for_template`, rising `missing_template` | Keep test traffic flowing until the next template refresh. Data received before a template is discarded. |
| `waiting_for_data` | Generate a fresh, short connection. Wait for the exporter's inactive timeout. |
| `stale_packet`, `future_packet` | Compare clocks and export delay. |
| `unsupported_template`, `invalid_packet` | Verify v9, the field layout and packet lengths. |
| `decoded` with rising `excluded` | Check the LAN CIDRs, direction and observation point. |

The [26.7 exporter fixture](../../apps/yellow_dog_worker/test/flow_audit_opnsense_export_test.exs)
models IPv4 and IPv6 from [ng_netflow](https://github.com/opnsense/src/blob/stable/26.7/sys/netgraph/netflow/netflow_v9.c).
It includes a 600-second template refresh scenario. Use the deployed
exporter's settings when timing the test. Once templates are live, take a
**new** baseline and copy its integer `captured_at_ms`. Wait at least one
second for the v9 clock boundary.

On the LAN client use Python 3.9+ with the standard library. From the source
or kit root, replace the example values and run the client once.

```sh
probe_client() {
  python3 scripts/e2e/flow_audit_client.py \
    --resolver 192.168.50.2 --dns-port 53 --domain probe.example.test \
    --peer 203.0.113.42 --port 443 --phase "$1"
}
probe_client baseline
```

Expect `peer` and `connected`. The client queries the given resolver and
connects only to the supplied literal address. After export, repeat the
following check on the Worker with the actual values and baseline timestamp.
Use trusted literals only. Release RPC evaluates Elixir on the node.

```sh
bin/yellow_dog_worker rpc 'IO.puts(Jason.encode!(YellowDog.Worker.flow_audit_check(
  probe: %{client: "192.168.50.32", peer: "203.0.113.42", port: 443,
           domain: "probe.example.test", since_ms: 1798300000000}
)))'
```

- Require rising `records`, fresh DNS evidence and two matching TCP directions.
  `matched_lease` verifies lease attribution, `matched_static` verifies the
  configured label and `matched_ip` confirms only address attribution.
  Cross-check the device, name and byte counts in **Services → Flow Audit**.
  The check reads the five-minute window even if the UI's 32 rows omit the pair.
- `no_flow` or `unpaired` can indicate export delay, sampling, NAT or a missing
  return path. `no_matching_dns` means the pair lacks a matching answer on this
  client within the TTL and baseline. Check the DNS path and source IP.
  Correct `wrong_network` or `invalid_options` before retrying. For
  `invalid_baseline`, a restart or a revision change, repeat the baseline
  and connection. A baseline expires after five minutes.
- Check `dns` after the 60-second warmup and a fresh lookup. Expect `ready`
  and, for Kea, `leases` equal to `ready`. Investigate degraded coverage,
  sequence gaps or increasing overload, transport or window drops before
  accepting the result. A flow match cannot establish user intent.

## Verify manual response and recovery

Proceed only with permission for this lab. Provision the [dedicated External
alias](../../apps/yellow_dog_worker/README.md#opnsense-external-alias) and
an enabled logged destination block rule scoped to the lab client. Keep
out-of-band access. Store the separate alias credential in the Worker's private
`data_dir/flow-audit-alias.json` with mode 0400 or 0600. Keep credentials,
journal contents and raw network logs out of tickets and test reports.

Enable only the required [manual response](../../apps/yellow_dog_management/README.md#manual-response)
mode, publish and re-establish the baseline after each publication. Use a
fresh v2 row. Review the exact target and scope, select five minutes and
confirm within 60 seconds. Do one test at a time.

1. **DNS.** Confirm the exact-name block. Run `probe_client dns-blocked`.
   Expect an empty NXDOMAIN and a successful literal TCP connection. Revoke,
   wait for acknowledgement and run `probe_client restored`. Require the
   original address and a successful new connection.
2. **Alias preflight.** Add `gateway: true,` just before `probe:` in the RPC.
   This checks the enabled External alias, UUID and active table. It may POST
   a read-only `find_references` query. Allow up to eight seconds for HTTPS.
   Require `alias.table=readable`, `entries=0`, `journal_present=false` and
   `peer=absent` on the fresh lab table. Stop on unknown or unavailable
   status, an existing entry or pending cleanup. Preserve the original journal.
3. **Alias.** Confirm a block of the observed IP. Check the Worker receipt,
   `peer=present` and journal presence. Run `probe_client alias-blocked`.
   Require a positive DNS answer, a fresh TCP refusal or timeout **and**
   the corresponding logged block on the intended rule for the client,
   destination, port and UTC time. Independently confirm the service is up.
   Revoke, wait for removal acknowledgement and verify the table and journal
   are back at baseline. Require `probe_client restored` to succeed.
4. **Offline expiry.** Repeat the five-minute alias block. Once confirmed,
   temporarily interrupt only the lab Worker's API path to the gateway.
   Keep forwarding, the Worker and Management online. Wait past expiry.
   Expect removal pending and an unavailable gateway check. The live block
   can persist. Restore API access even if the test fails. Allow reconciliation
   (approximately every 15 seconds), then verify acknowledgement, empty table,
   absent peer, cleared journal and a successful new connection. Take a fresh
   timestamp for the membership check after the original baseline expires.

Exit 0 means the client observed the expected DNS and TCP results. Exit 1
indicates unexpected observations and 2 indicates invalid arguments. Exit 3
(`needs_firewall_evidence`) always requires independent verification. A stopped
service can produce the same client result. Alias membership alone cannot
establish filtering.

Before leaving the lab, revoke outstanding tests, verify cleanup and restore
the original response settings. If cleanup stalls, retain the data directory,
gateway identity, credential and alias UUID. Investigate the receipt and live
table before retiring the Worker. Never flush the table to force a pass.
Keep the revision, UTC times, counter deltas, probe verdict, receipt state,
rule-hit confirmation and recovery delay with the test results.
