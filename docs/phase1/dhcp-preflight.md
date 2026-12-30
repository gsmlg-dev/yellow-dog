# Offline DHCP handoff preflight

Run this check on the complete candidate WorkerPlan before enabling replies.
It also examines pools staged as `stopped`. It reads two local files and exits
without starting services, contacting OPNsense or modifying either lease store.

## Prepare the inventory

1. Verify that the incumbent, VLAN and plan refer to the same link. Freeze
   allocation before the final capture. A new grant or renewal invalidates the
   result. Use synchronized clocks. Keep the files private.
2. Save the unfiltered Kea grids for each configured family from
   `/api/kea/leases4/search` and/or `/api/kea/leases6/search` with the search
   body `{"current":1,"rowCount":-1}`. Keep the full JSON response as `leases`.
   A Flow Audit identity feed omits some bindings and cannot stand in for it.
3. Record the earliest capture time in Unix seconds. Include exactly the
   families configured in the plan. For each, supply a `protected` list of
   addresses held by static devices, incumbent reservations, infrastructure,
   outstanding offers and quarantines missing from the grid. Use an empty list
   only after confirming there are no additional holds.

Example inventory for a single IPv4 pool. The timestamps are illustrative.

```json
{
  "captured_at": 1800000000,
  "dhcpv4": {
    "leases": {
      "current": 1, "total": 1, "rowCount": 1,
      "rows": [
        {"address": "192.168.1.101", "state": 0, "expire": 1800000600, "valid_lifetime": 3600}
      ]
    },
    "protected": ["192.168.1.50"]
  }
}
```

For dual stack add a sibling `dhcpv6` object with the same keys. IPv6 rows
require `"type": "IA_NA"`. Keep the plan within 1 MiB and inventory within
8 MiB. Each family accepts up to 8,192 rows and 8,192 additional addresses.

## Run and interpret

```sh
bin/yellow_dog_worker eval 'YellowDog.Worker.Dhcp.Preflight.main()' \
  /private/plan.toml /private/inventory.json
```

| Exit | Verdict | Operator action |
| --- | --- | --- |
| 0 | `clear` | Verify the revision and digest match the checked plan. Repeat after changes. Continue the [physical handoff checklist](native-dhcp-cutover.md). |
| 1 | `conflict` | Inspect the indicated rows locally. Choose a disjoint range, add exclusions or revise reservations. Rerun the check. |
| 2 | `unknown` | Stop and resolve the missing or ambiguous evidence. An empty grid can also indicate an unavailable backend. |

The JSON report counts conflicting rows per family. Up to 20 examples give
one-based positions in `leases.rows`, `protected` or the plan's `dns_servers`.
Reservations are checked inside and outside the dynamic range, even for
apparently matching clients. The check also flags leases on the planned
server, router or DNS addresses. An exclusion prevents dynamic allocation only.

The check protects leases still valid at capture, declined addresses and
infinite leases regardless of client identifiers. It rejects partial grids,
unsupported states, delegated prefixes, inconsistent times and captures in
the future or older than five minutes. It cannot detect an omitted static
device, a filtered export or a second responder. Retain both servers' state
and protect rollback ranges through the last possible lease expiry.
