"""Loopback-only tests. Run with python3 scripts/e2e/test_flow_audit_client.py."""

import contextlib
import io
import ipaddress
import json
import socket
import struct
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch

import flow_audit_client as client


class ClientTest(unittest.TestCase):
    def observe(self, phase, reply="peer", peer="127.0.0.1", listening=True):
        ip = ipaddress.ip_address(peer)
        qtype = 1 if ip.version == 4 else 28
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dns, \
                socket.socket(client.family(ip), socket.SOCK_STREAM) as tcp:
            dns.settimeout(2)
            dns.bind(("127.0.0.1", 0))
            tcp.settimeout(2)
            tcp.bind((peer, 0))
            if listening:
                tcp.listen(1)

            def respond():
                query, sender = dns.recvfrom(512)
                self.assertEqual(query[12:], b"\x07private\x04test\x00" + struct.pack("!HH", qtype, 1))
                token = struct.unpack_from("!H", query)[0]
                flags, count = (0x8183, 0) if reply == "nx" else (0x8180, 1)
                packet = struct.pack("!6H", token, flags, 1, count, 0, 0) + query[12:]
                if count:
                    data = ip.packed if reply != "wrong" else socket.inet_aton("127.0.0.2")
                    owner = query[12:-4] if reply == "plain" else b"\xc0\x0c"
                    packet += owner + struct.pack("!HHIH", qtype, 1, 60, len(data)) + data
                if reply == "token":
                    packet = bytes([packet[0] ^ 1]) + packet[1:]
                elif reply == "truncated":
                    packet = packet[:6]
                dns.sendto(packet, sender)

            output = io.StringIO()
            args = ["--resolver", "127.0.0.1", "--dns-port", str(dns.getsockname()[1]),
                    "--peer", peer, "--port", str(tcp.getsockname()[1]),
                    "--domain", "Private.Test.", "--phase", phase]
            with ThreadPoolExecutor(max_workers=1) as executor, contextlib.redirect_stdout(output):
                task = executor.submit(respond)
                status = client.main(args)
                task.result()
            if listening:
                with tcp.accept()[0] as connection:
                    self.assertEqual(connection.recv(1), b"")
                tcp.setblocking(False)
                with self.assertRaises(BlockingIOError):
                    tcp.accept()
            self.assertNotIn(peer, output.getvalue())
            self.assertNotIn("private", output.getvalue().lower())
            return status, json.loads(output.getvalue())

    def test_baseline_sinkhole_and_recovery(self):
        for phase, reply in (("baseline", "peer"), ("dns-blocked", "nx"), ("restored", "plain")):
            status, result = self.observe(phase, reply)
            self.assertEqual(status, 0)
            self.assertEqual(result["tcp"], "connected")
            self.assertEqual(result["dns"], "nxdomain" if reply == "nx" else "peer")

    @unittest.skipUnless(socket.has_ipv6, "requires IPv6 loopback")
    def test_aaaa(self):
        status, result = self.observe("baseline", peer="::1")
        self.assertEqual((status, result["query"]), (0, "AAAA"))

    def test_alias_requires_independent_evidence(self):
        status, result = self.observe("alias-blocked", listening=False)
        self.assertEqual((status, result["result"]), (3, "needs_firewall_evidence"))
        self.assertEqual(client.outcome("alias-blocked", "peer", "timeout")[0], 3)
        self.assertEqual(self.observe("alias-blocked")[0], 1)
        self.assertEqual(self.observe("dns-blocked", "nx", listening=False)[0], 1)

    def test_bad_answer_cannot_redirect_tcp_or_pass(self):
        for reply in ("wrong", "token", "truncated", "nx"):
            status, result = self.observe("baseline", reply)
            self.assertEqual((status, result["tcp"]), (1, "connected"))

    def test_rejects_invalid_targets_before_opening_sockets(self):
        args = ["--phase", "baseline", "--resolver", "127.0.0.1", "--dns-port", "53",
                "--domain", "private.test", "--peer", "127.0.0.1", "--port", "443"]
        for index, value in [(3, "not.an.ip"), (5, "0"), (7, "a" * 64 + ".test"),
                             (9, "224.0.0.1"), (11, "65536")]:
            errors = io.StringIO()
            with patch.object(socket, "socket") as network, contextlib.redirect_stderr(errors):
                with self.assertRaises(SystemExit) as exc:
                    client.main(args[:index] + [value] + args[index + 1:])
            self.assertEqual(exc.exception.code, 2)
            self.assertEqual(json.loads(errors.getvalue()), {"result": "invalid_arguments"})
            network.assert_not_called()


if __name__ == "__main__":
    unittest.main()
