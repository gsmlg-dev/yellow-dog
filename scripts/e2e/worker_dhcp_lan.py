"""Packaged Worker wire acceptance. Requires fresh Linux PID and network namespaces."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

LAN = "ydlan0"
CLIENT = "ydclient0"


def run(*argv):
    return subprocess.run(argv, check=True, text=True, stdout=subprocess.PIPE, timeout=20).stdout


def setup_interface(prefix, iface, address):
    run(*prefix, "ip", "link", "set", iface, "addrgenmode", "none")
    run(*prefix, "ip", "link", "set", iface, "up")
    run(*prefix, "ip", "-6", "addr", "add", address + "/64", "dev", iface, "nodad")
    for name in ("all", iface):
        run(*prefix, "sysctl", "-qw", f"net.ipv4.conf.{name}.rp_filter=0")


def broadcast_route(enter):
    run(*enter, "ip", "route", "replace", "255.255.255.255/32", "dev", CLIENT, "scope", "link")


@contextmanager
def client_link(server_iface):
    """Keep the client namespace alive by PID. Never attach a host interface."""
    child = subprocess.Popen(["unshare", "--net", "sleep", "600"])
    try:
        for _ in range(100):
            if child.poll() is not None:
                raise RuntimeError("client namespace failed")
            if not os.path.samefile(f"/proc/{child.pid}/ns/net", "/proc/self/ns/net"):
                break
            time.sleep(0.02)
        else:
            raise RuntimeError("client network namespace creation timed out")

        enter = ["nsenter", "--net", "--target", str(child.pid), "--"]
        connect_link(enter, server_iface)
        yield enter
    finally:
        child.terminate()
        child.wait(timeout=5)


def connect_link(enter, server_iface):
    run("ip", "link", "add", server_iface, "type", "veth", "peer", "name", CLIENT,
        "netns", enter[enter.index("--target") + 1])
    run(*enter, "ip", "link", "set", "lo", "up")
    run(*enter, "ip", "link", "set", CLIENT, "address", "02:00:00:00:00:02")
    setup_interface([], server_iface, "fe80::1")
    setup_interface(enter, CLIENT, "fe80::2")
    broadcast_route(enter)
    run(*enter, "ip", "-6", "route", "replace", "ff02::/16", "dev", CLIENT)
    run(*enter, "sysctl", "-qw", f"net.ipv6.conf.{CLIENT}.accept_ra=2")


def assign_server():
    run("ip", "addr", "replace", "192.0.2.1/24", "dev", LAN)
    run("ip", "-6", "addr", "replace", "fd42:1::1/64", "dev", LAN, "nodad")
    run("ip", "-6", "addr", "replace", "fe80::1/64", "dev", LAN, "nodad")


def check_router(enter):
    # Independent test router with managed RA and an on-link prefix, no SLAAC.
    index = socket.if_nametoindex(LAN)
    ra = struct.pack("!BBHBBHII", 134, 0, 0, 64, 0xc0, 1200, 0, 0)
    prefix = socket.inet_pton(socket.AF_INET6, "fd42:1::")
    ra += struct.pack("!BBBBIII16s", 3, 4, 64, 0x80, 3600, 1800, 0, prefix)
    with socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6) as sock:
        sock.bind(("fe80::1", 0, 0, index))
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
        for _ in range(5):
            sock.sendto(ra, ("ff02::1", 0, 0, index))
            time.sleep(0.2)
            routes = json.loads(run(*enter, "ip", "-j", "-6", "route", "show", "proto", "ra"))
            if any(r.get("dst") == "default" and r.get("gateway") == "fe80::1"
                   and r.get("dev") == CLIENT for r in routes):
                print("PASS Linux installed the test router's IPv6 default route", flush=True)
                return
    raise AssertionError("kernel did not install the route from the test RA")


def client(enter, action, *args):
    result = run(*enter, sys.executable, "-B", str(Path(__file__).resolve()), "--client", action, *args)
    return json.loads(result)


def client_command(action, *args):
    if os.path.samefile("/proc/self/ns/net", "/proc/1/ns/net"):
        raise RuntimeError("expected a separate disposable client network namespace")
    import dhcp_lan_client as wire

    if action == "acquire":
        ip4, ip6, duid = wire.acquire()
        return [ip4, ip6, duid.hex()]
    if action == "quiet":
        return wire.quiet()
    if action == "renew":
        return wire.renew(args[0], args[1], bytes.fromhex(args[2]))
    raise ValueError(action)


def plan(first, last, revision=1):
    return f'''schema_version = 1
worker_id = "lan-node"
revision = {revision}
resources = []

[[services]]
id = "lan4"
type = "dhcpv4"
desired_state = "running"
resources = []
[services.config]
interface = "{LAN}"
server_id = "192.0.2.1"
router = "192.0.2.1"
subnet = "192.0.2.0/24"
range_start = "192.0.2.{first}"
range_end = "192.0.2.{last}"
dns_servers = ["192.0.2.1"]
lease_time = 3600

[[services]]
id = "lan6"
type = "dhcpv6"
desired_state = "running"
resources = []
[services.config]
interface = "{LAN}"
server_id = "fd42:1::1"
subnet = "fd42:1::/64"
range_start = "fd42:1::{first}"
range_end = "fd42:1::{last}"
dns_servers = ["fd42:1::1"]
lease_time = 3600
preferred_lifetime = 1800
'''


def prepare(root, first, last):
    root.mkdir(mode=0o700)
    (root / "plan.toml").write_text(plan(first, last))
    (root / "bootstrap.toml").write_text(
        'worker_id = "lan-node"\ndata_dir = "state"\nsource = "plan.toml"\n'
    )


def release_command(binary, root):
    # In the hosted VM only the fixtures need network administration.
    # Give the release the same single capability as the NixOS unit.
    uid = int(os.environ.get("SUDO_UID", 0))
    if not uid:
        return [binary]
    gid = int(os.environ["SUDO_GID"])
    root.parent.chmod(0o711)
    for path in [root, root / "bootstrap.toml", root / "plan.toml"]:
        if path.exists():
            os.chown(path, uid, gid, follow_symlinks=False)
    return ["setpriv", "--reuid", str(uid), "--regid", str(gid), "--clear-groups",
            "--bounding-set=-all,+net_bind_service", "--inh-caps=+net_bind_service",
            "--ambient-caps=+net_bind_service", "--no-new-privs", binary]


@contextmanager
def worker(binary, root, origin):
    command = release_command(binary, root)
    env = dict(PATH=os.environ["PATH"], HOME=str(root), LANG="C.UTF-8",
               YELLOW_DOG_WORKER_BOOTSTRAP=str(root / "bootstrap.toml"),
               RELEASE_DISTRIBUTION="name", RELEASE_NODE=f"yd_{root.name}@127.0.0.1",
               RELEASE_COOKIE=secrets.token_hex(32), ERL_FLAGS="+S 2:2 +A 2")

    def rpc(code):
        result = subprocess.run([*command, "rpc", code], env=env, text=True, capture_output=True,
                                timeout=15)
        if result.returncode:
            raise RuntimeError(result.stderr[-1200:] or result.stdout[-1200:])
        return result.stdout.strip()

    proc = subprocess.Popen([*command, "start"], env=env, start_new_session=True)
    try:
        deadline = time.monotonic() + 40
        error = "not ready"
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                raise RuntimeError(f"{root.name} exited with {proc.returncode}")
            try:
                error = rpc('s = YellowDog.Worker.status(); IO.inspect({s.ready, s.origin, s.error})')
                if f"{{true, :{origin}, nil}}" in error:
                    break
            except RuntimeError as exc:
                error = str(exc)
            time.sleep(0.25)
        else:
            raise RuntimeError(f"{root.name} not ready from {origin}: {error}")

        if len(command) > 1:
            status = Path(f"/proc/{proc.pid}/status").read_text()
            fields = dict(line.split(":", 1) for line in status.splitlines())
            assert int(fields["Uid"].split()[1]) != 0
            assert int(fields["CapEff"], 16) == 1 << 10  # CAP_NET_BIND_SERVICE
            print("PASS non-root Worker with CAP_NET_BIND_SERVICE only", flush=True)
        print(f"PASS {root.name} ready from {origin}", flush=True)
        yield proc, rpc
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=20)


def assert_leases(rpc, binding):
    output = rpc('''
    s = YellowDog.Worker.status()
    true = s.ready
    1 = s.desired["revision"]
    rows = for type <- ["dhcpv4", "dhcpv6"] do
      {:ok, %{"total" => 1, "leases" => [row]}} = YellowDog.Worker.dhcp_leases(type)
      [row["ip"], row["expires_at"]]
    end
    IO.puts(Jason.encode!(rows))
    ''')
    rows = json.loads(output.splitlines()[-1])
    assert [row[0] for row in rows] == binding[:2], rows
    return [row[1] for row in rows]


def detach(enter, binding):
    run(*enter, "ip", "addr", "del", binding[0] + "/24", "dev", CLIENT)
    run(*enter, "ip", "-6", "addr", "del", binding[1] + "/128", "dev", CLIENT)
    broadcast_route(enter)
    client(enter, "quiet")


def expect_links(rpc, v4, v6):
    # Check both manager readiness and the runtime error. An old wildcard
    # socket alone does not establish that either service is operational.
    expected = ", ".join("{true, nil}" if up else "{false, :dhcp_interface_unavailable}"
                         for up in [v4, v6])
    rpc("""
    :ok = Enum.reduce_while(1..50, nil, fn _, _ ->
      s = YellowDog.Worker.status()
      links = for id <- ["lan4", "lan6"] do
        service = s.services[id]
        {service.ready, service.active[:error]}
      end
      if links == [%s] and s.ready == %s do
        {:halt, :ok}
      else
        Process.sleep(150)
        {:cont, {s.ready, links}}
      end
    end)
    """ % (expected, str(v4 and v6).lower()))


def exercise_link_faults(rpc, enter, other, active):
    run("ip", "addr", "del", "192.0.2.1/24", "dev", LAN)
    expect_links(rpc, False, True)
    run("ip", "-6", "addr", "del", "fe80::1/64", "dev", LAN)
    expect_links(rpc, False, False)
    detach(enter, active)
    client(other, "quiet")
    assign_server()
    expect_links(rpc, True, True)
    assert client(enter, "acquire") == active
    print("PASS server and IPv6 link-local loss suspend only the affected family", flush=True)

    run("ip", "link", "set", LAN, "down")
    expect_links(rpc, False, False)
    run("ip", "link", "set", LAN, "up")
    assign_server()
    expect_links(rpc, True, True)
    client(enter, "renew", *active)
    assert_leases(rpc, active)

    old_index = socket.if_nametoindex(LAN)
    run("ip", "link", "del", LAN)
    expect_links(rpc, False, False)
    connect_link(enter, LAN)
    assert socket.if_nametoindex(LAN) != old_index
    assign_server()
    expect_links(rpc, True, True)
    assert client(enter, "acquire") == active
    client(enter, "renew", *active)
    assert_leases(rpc, active)
    client(other, "quiet")
    print("PASS link flap and same-name recreation retained both bindings and DUID", flush=True)


def preflight(binary, root, original):
    command = release_command(binary, root)
    env = dict(PATH=os.environ["PATH"], HOME=str(root), LANG="C.UTF-8",
               RELEASE_DISTRIBUTION="none", RELEASE_COOKIE=secrets.token_hex(32),
               ERL_FLAGS="+S 2:2 +A 2")
    now = int(time.time())
    inventory = {"captured_at": now}
    for family, address in zip(("dhcpv4", "dhcpv6"), original):
        row = {"type": "IA_NA", "address": address, "state": 0, "expire": now + 3500,
               "valid_lifetime": 3600}
        grid = {"current": 1, "total": 1, "rowCount": 1, "rows": [row]}
        inventory[family] = {"leases": grid, "protected": []}

    path = root / "inventory.json"
    for status, verdict in enumerate(("clear", "conflict", "unknown")):
        if status == 1:
            inventory["dhcpv6"]["protected"] = ["fd42:1::101"]
        elif status == 2:
            inventory["captured_at"] -= 600
        path.write_text(json.dumps(inventory))
        path.chmod(0o644)  # synthetic inputs inside a private per-test directory
        result = subprocess.run([*command, "eval", "YellowDog.Worker.Dhcp.Preflight.main()",
                                 root / "plan.toml", path], env=env, text=True, capture_output=True,
                                timeout=20)
        assert result.returncode == status, (result.returncode, result.stderr[-500:])
        assert json.loads(result.stdout)["verdict"] == verdict
        assert not any(value in result.stdout for value in original[:2])
        assert not (root / "state").exists()
    print("PASS packaged offline preflight distinguishes clear, overlap and stale evidence")


def exercise(binary, root, enter, other, busybox):
    # Two independent local installations model a non-overlapping handoff.
    old, new = root / "old", root / "new"
    prepare(old, 100, 100)
    prepare(new, 101, 108)
    with worker(binary, old, "source") as (_, rpc):
        original = client(enter, "acquire")
        assert original[:2] == ["192.0.2.100", "fd42:1::100"], original[:2]
        assert_leases(rpc, original)
    detach(enter, original)
    print("PASS old allocator stopped, both families silent", flush=True)

    preflight(binary, new, original)
    with worker(binary, new, "source") as (proc, rpc):
        client(other, "quiet")
        active = client(enter, "acquire")
        assert active[:2] == ["192.0.2.101", "fd42:1::101"] and original[2] != active[2]
        expiry = assert_leases(rpc, active)
        print("PASS interface isolation, broadcast DORA and multicast DHCPv6 IA_NA", flush=True)
        time.sleep(1.1)
        client(enter, "renew", *active)
        renewed = assert_leases(rpc, active)
        assert all(a > b for a, b in zip(renewed, expiry))
        print("PASS IPv4 bound unicast and DHCPv6 link-local renewal", flush=True)
        os.killpg(proc.pid, signal.SIGKILL)
        assert proc.wait(timeout=10) == -signal.SIGKILL
    (new / "plan.toml").unlink()
    with worker(binary, new, "snapshot") as (_, rpc):
        assert assert_leases(rpc, active) == renewed
        client(enter, "renew", *active)
        print("PASS snapshot-only restart retained both leases and the DUID", flush=True)
        candidate = new / "plan.toml"
        candidate.write_text(plan(102, 108, revision=2))
        candidate.chmod(0o644)
        rpc('{:error, %{recovery: :ok}} = YellowDog.Worker.reload()')
        assert_leases(rpc, active)
        client(enter, "renew", *active)
        print("PASS incompatible pool rejected and active plan restored", flush=True)
        exercise_link_faults(rpc, enter, other, active)
    detach(enter, active)

    with worker(binary, old, "snapshot") as (_, rpc):
        assert client(enter, "acquire") == original
        client(enter, "renew", *original)
        assert_leases(rpc, original)
        print("PASS rollback reacquired original leases with original server identity", flush=True)
    detach(enter, original)

    # A distribution client independently checks the packaged server. Its
    # hook never modifies routes, addresses or the host's resolver file.
    stock = root / "stock"
    prepare(stock, 109, 110)
    with worker(binary, stock, "source") as (_, rpc):
        for applet, family in [("udhcpc", "dhcpv4"), ("udhcpc6", "dhcpv6")]:
            run(*enter, busybox, applet, "-f", "-q", "-n", "-t", "3", "-T", "2",
                "-i", CLIENT, "-s", "/bin/true")
            rpc(f'{{:ok, %{{"total" => 1}}}} = YellowDog.Worker.dhcp_leases("{family}")')
            print(f"PASS BusyBox {applet} acquired a {family} lease", flush=True)


def main(binary, busybox):
    if not __debug__ or os.getpid() != 1 or socket.if_nameindex() != [(1, "lo")]:
        raise RuntimeError("requires a new PID and network namespace containing only loopback")
    run("ip", "link", "set", "lo", "up")
    with (tempfile.TemporaryDirectory(prefix="yd-dhcp-") as tmp,
          client_link(LAN) as enter, client_link("ydother0") as other):
        assign_server()
        run("ip", "addr", "add", "198.51.100.1/24", "dev", "ydother0")
        check_router(enter)
        exercise(Path(binary).resolve(strict=True), Path(tmp), enter, other,
                 Path(busybox).resolve(strict=True))
    print("DHCP LAN ACCEPTANCE PASSED", flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--client"]:
        print(json.dumps(client_command(*sys.argv[2:])))
    else:
        main(*sys.argv[1:])
