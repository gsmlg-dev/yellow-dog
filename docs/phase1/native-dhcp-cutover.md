# Native DHCP physical LAN acceptance and rollback

Rehearse on an isolated switch or VLAN with a dedicated Linux Worker, router
and representative clients. Keep the operator console reachable independently
of DHCP. Record **pass**, **fail** or **untested** per family and per check.
An untested physical link or storage path remains a deployment gate.

## Before enabling replies

- [ ] Identify the intended interface, VLAN, router, server addresses and
  one allocator per family. Check for other responders, including relays and
  standby servers that could resume automatically. YellowDog serves directly
  attached clients. Relay and prefix delegation are unsupported.
- [ ] Keep the incumbent configuration and lease database. Choose a distinct
  free range for the handoff, including any reservations. Otherwise protect
  every unexpired lease, quarantine and static address from reassignment.
  Include server, router and DNS addresses. Use `excluded` only inside the
  dynamic range. Check reservations outside it separately. YellowDog has no
  lease import or automatic conflict probe. If ownership is unclear, stop here.
- [ ] For OPNsense Kea, run the [offline preflight](dhcp-preflight.md)
  against the candidate and a fresh, complete inventory. Resolve conflicts
  and unknown results before serving. Verify that no leases changed after capture.
- [ ] Prepare a rollback range that excludes all possible new grants. Verify
  clients can reacquire addresses when changing servers. Existing bindings
  from another server may fail to renew.
- [ ] Check synchronized time, a private persistent local `data_dir`, support
  for file and directory sync, and a consistent backup. Never share this
  directory between Workers. Confirm the interface is up with the configured
  `server_id` for each family, an IPv6 link-local address and permission to
  bind the device, ports and multicast group.
- [ ] Deploy matching releases. Set `YELLOW_DOG_WORKER_BOOTSTRAP` to the
  [Worker bootstrap](../../apps/yellow_dog_worker/README.md#build-and-run).
  Stage both families as `stopped`. For local TOML, change the complete source
  plan and invoke `YellowDog.Worker.reload()` when local runtime access
  is available. The [NixOS module](../deployment/worker-nixos.md) disables
  Erlang distribution. Use `systemctl reload yellow-dog-worker` for its
  standalone plan. Connected Workers accept changes through Management.
  For [Management](../../apps/yellow_dog_management/README.md#native-dhcp), use WSS,
  preview and publish the complete target, then verify applied revision and
  digest. Restarting restores the committed plan. Disconnecting Management
  leaves the Worker serving that plan.

## Exercise the isolated link

Stop the incumbent for the family under test and verify silence with a fresh
client before committing `running`. Leave the router's IPv6 advertisements
active. Check `YellowDog.Worker.status().services[id].active` for `ready` and
lease counters. Verify the applied plan even when the Worker is ready, since
a rejected change may leave the previous plan running.

| Check | Required evidence |
| --- | --- |
| DHCPv4 | Capture DISCOVER, OFFER, REQUEST and ACK over UDP 68/67. Confirm initial broadcast delivery, server identifier, address, mask, configured router, DNS and lease lifetime. Renew by unicast from the bound address with `ciaddr` set and verify the ACK to that address. |
| DHCPv6 | Observe SOLICIT and REQUEST to `ff02::1:2` on the expected link and ADVERTISE and REPLY back to the client over UDP 547/546. Verify DUID, IAID, IA_NA address, preferred and valid lifetimes, DNS and RENEW. |
| Router and DNS | Verify actual router advertisements, managed address configuration, prefix and default route on the client. YellowDog DHCPv6 does not send RAs. Test reachability and DNS resolution using the advertised settings. |
| Isolation | Probe a separate test link and confirm no Worker replies there. Verify a reserved client and a different dynamic client receive distinct eligible addresses. Compare client addresses and expiry with live Worker leases. An unavailable page gives no evidence of an empty pool. |
| Recovery | After confirmed grants, restart with the same data directory and Management disconnected. Verify both bindings and the server DUID persist, another client cannot obtain either address and the original clients can renew. Test abrupt process termination separately from power loss on authorized disposable hardware with the intended storage. |

## Roll back and decide

1. Rehearse withdrawal before production. On a competing reply, duplicate
   address, wrong interface, missing route, failed renewal or uncertain
   storage, halt the rollout. Record outstanding grants and quarantine the
   entire new range and reservations if the final inventory is uncertain.
2. Commit `stopped` for the affected families. Verify the Worker is silent.
   If the plan cannot be applied, isolate its service link and prevent
   automatic restart on that link. A failed publish is insufficient.
3. Restore the incumbent only with the new grants protected through their
   valid lifetimes. Check a fresh acquisition and renewal, routes and DNS.
   Retain both servers' state for reconciliation. Rolling back configuration
   does not rewind leases. A plan incompatible with active bindings may fail.
4. After storage loss, isolate the Worker. Restore a consistent data directory
   including the initialized families' snapshots (`dhcpv4/leases.v1`,
   `dhcpv6/leases.v1`) and markers (`dhcpv4.initialized`, `dhcpv6.initialized`).
   Account for grants since the backup. Losing both a family directory and its
   marker can look like first boot. Never clear either to force startup.

Record release, applied revision, link, client OS, UTC times, expiry bounds,
results and rollback outcome. Restrict access to captures, MACs, DUIDs, IP
addresses and backups. Share redacted evidence only. Repeat the handoff on
the intended LAN during its approved change window after the rehearsal passes.
