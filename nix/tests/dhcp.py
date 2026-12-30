"""NixOS guest only. Exercise the real systemd service without distribution or RPC."""
from concurrent.futures import Future
import json
import os
from pathlib import Path
import secrets
import ssl
import subprocess
import sys
from threading import Thread
import time
import tomllib

from websockets.sync.server import serve

from worker_dhcp_lan import LAN, assign_server, client, client_link, detach, plan, run


UNIT = "yellow-dog-worker"
ROOT = Path("/var/lib/yellow-dog-worker")
SECRET = Path("/run/dhcp-test")
BOOT = SECRET / "bootstrap.toml"
SOURCE = Path("/run/dhcp-plan.toml")
CA = Path("/run/dhcp-ca.pem")


def service(action):
    run("systemctl", action, UNIT)


def reject_reload():
    result = subprocess.run(["systemctl", "reload", UNIT], timeout=20)
    assert result.returncode != 0, "unexpected local reload success"
    service("is-active")


def check_worker():
    pid = run("systemctl", "show", UNIT, "-p", "MainPID", "--value").strip()
    proc = Path("/proc") / pid
    assert b"RELEASE_DISTRIBUTION=none" in (proc / "environ").read_bytes().split(b"\0")
    fields = dict(row.split(":", 1) for row in (proc / "status").read_text().splitlines())
    assert int(fields["Uid"].split()[1]) != 0
    assert int(fields["CapEff"], 16) == 1 << 10  # CAP_NET_BIND_SERVICE
    return pid


def wait_for_commit(root, revision, outcome="committed"):
    for _ in range(300):
        if (root / "current").exists():
            active = (root / "current").read_text().split()[1]
            snapshot = tomllib.loads((root / "snapshots" / f"{active}.toml").read_text())
            log = tomllib.loads((root / "journal/transition.toml").read_text())
            if (snapshot["revision"] == revision and log["phase"] == "complete"
                    and log["outcome"] == outcome and log["candidate_hash"] == active):
                return
        time.sleep(0.1)
    raise AssertionError(f"timed out awaiting revision {revision} ({outcome})")


def local(enter):
    BOOT.write_text(f'worker_id = "lan-node"\ndata_dir = "{ROOT}"\nsource = "{SOURCE}"\n')
    for revision, state in [(1, "stopped"), (2, "running"), (4, "stopped")]:
        SOURCE.write_text(plan(100, 100, revision).replace('"running"', f'"{state}"'))
        SOURCE.chmod(0o644)
        service("start" if revision == 1 else "reload")
        wait_for_commit(ROOT, revision)
        if revision == 1:
            pid = check_worker()
            client(enter, "quiet")
            assert Path("/run/yellow-dog-worker/reload.sock").is_socket()
        elif revision == 2:
            binding = client(enter, "acquire")
            assert binding[:2] == ["192.0.2.100", "fd42:1::100"]
            before = (ROOT / "current").read_bytes()
            SOURCE.write_text(plan(101, 108, 3))
            reject_reload()
            assert (ROOT / "current").read_bytes() == before
            client(enter, "renew", *binding)
        else:
            detach(enter, binding)
    assert check_worker() == pid
    service("stop")
    SOURCE.unlink()
    print("PASS standalone reload, rejected pool rollback and stop without replacing BEAM")


def tls_context():
    # A guest-local test CA. Only the public root is readable by the Worker.
    leaf, key = SECRET / "leaf.pem", SECRET / "leaf.key"
    ca_key, csr, ext = SECRET / "ca.key", SECRET / "leaf.csr", SECRET / "ext"
    ext.write_text("subjectAltName=DNS:management.test\nextendedKeyUsage=serverAuth\n")
    req = ["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-batch"]
    run(*req, "-x509", "-days", "1", "-subj", "/CN=test-root", "-keyout", ca_key,
        "-addext", "basicConstraints=critical,CA:TRUE", "-out", CA)
    run(*req, "-subj", "/CN=management.test", "-keyout", key, "-out", csr)
    run("openssl", "x509", "-req", "-days", "1", "-in", csr, "-CA", CA, "-CAkey", ca_key,
        "-set_serial", "2", "-extfile", ext, "-out", leaf)
    CA.chmod(0o644)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(leaf, key)
    return context


def targets(binary):
    # Stateless release eval uses exactly the shared plan codec Management uses.
    # It has no connection to the running node or its private storage.
    plans = [plan(101, 108, 1), plan(102, 108, 2),
             plan(101, 108, 3).replace('"running"', '"stopped"'), plan(101, 108, 4)]
    expression = """
    targets = for text <- Jason.decode!(System.fetch_env!("TEST_PLANS")) do
      {:ok, plan} = YellowDog.ConfigSpec.decode(text)
      {:ok, digest} = YellowDog.ConfigSpec.plan_digest(plan)
      %{revision: plan["revision"], plan: plan, digest: digest}
    end
    IO.puts(Jason.encode!(targets))
    """
    env = dict(os.environ, RELEASE_DISTRIBUTION="none", RELEASE_COOKIE=secrets.token_hex(32),
               TEST_PLANS=json.dumps(plans))
    output = subprocess.check_output([binary, "eval", expression], text=True, env=env, timeout=30)
    return json.loads(output.splitlines()[-1])


def channel(ws, token, enter, plans):
    # Minimal Phoenix v2 Management peer. Answer heartbeats and tolerate periodic reports.
    topic = "worker:lan-node"

    def receive(expected):
        while True:
            join, ref, name, event, data = json.loads(ws.recv(timeout=20))
            assert (name, event) in [(topic, expected), ("phoenix", "heartbeat")]
            ws.send(json.dumps([join, ref, name, "phx_reply", {"status": "ok", "response": {}}]))
            if name == topic:
                return join, data

    assert ws.request.path == "/api/worker/connect?vsn=2.0.0&worker_id=lan-node"
    join, payload = receive("phx_join")
    assert payload["token"] == token and payload["report"]["applied_revision"] is None

    def publish(target, expected, error=None):
        ws.send(json.dumps([join, None, topic, "target", {"target": target}]))
        for _ in range(3):
            _, report = receive("report")
            if report["applied_revision"] == expected["revision"] and report["apply_error"] == error:
                assert report["applied_digest"] == expected["digest"]
                for service_plan in expected["plan"]["services"]:
                    observed = report["services"][service_plan["id"]]
                    assert observed["state"] == service_plan["desired_state"], observed
                return report
        raise AssertionError(f"unexpected report for revision {target['revision']}: {report}")

    running, incompatible, stopped, resumed = plans
    pid = check_worker()
    publish(running, running)
    assert not Path("/run/yellow-dog-worker/reload.sock").exists()
    reject_reload()
    active = client(enter, "acquire")
    assert active[:2] == ["192.0.2.101", "fd42:1::101"]
    report = publish(incompatible, running, "apply_failed")
    assert all(report["services"][key]["dhcp"]["leases"] == 1 for key in ("lan4", "lan6"))
    client(enter, "renew", *active)
    publish(stopped, stopped)
    detach(enter, active)
    publish(resumed, resumed)
    assert client(enter, "acquire") == active
    assert check_worker() == pid
    print("PASS WSS start, failed pool rollback, stop and resume with original addresses and DUID")
    return active


def managed(enter, plans):
    token = secrets.token_hex(32)
    state = ROOT / "managed"
    BOOT.write_text(f'worker_id = "lan-node"\ndata_dir = "{state}"\ntoken = "{token}"\n'
                    f'management_url = "https://management.test:4270"\ntls_ca_file = "{CA}"\n')
    result = Future()

    def handler(ws):
        try:
            result.set_result(channel(ws, token, enter, plans))
        except Exception as exc:
            result.set_exception(exc)

    with serve(handler, "127.0.0.1", 4270, ssl=tls_context(), compression=None) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        service("start")
        active = result.result(timeout=90)
    thread.join(timeout=5)
    assert not thread.is_alive()
    client(enter, "renew", *active)
    leases = [state / family / "leases.v1" for family in ("dhcpv4", "dhcpv6")]
    before = [path.read_bytes() for path in leases]
    service("restart")
    wait_for_commit(state, 4, "repaired")
    check_worker()
    assert [path.read_bytes() for path in leases] == before
    client(enter, "renew", *active)
    service("stop")
    detach(enter, active)
    print("PASS disconnected restart preserved both lease snapshots, DUID and renewals")


if __name__ == "__main__":
    if not __debug__ or not SECRET.is_dir() or ROOT.exists() or BOOT.exists():
        raise RuntimeError("requires a fresh disposable NixOS DHCP guest")
    os.umask(0o077)
    with client_link(LAN) as peer:
        assign_server()
        local(peer)
        managed(peer, targets(sys.argv[1]))
