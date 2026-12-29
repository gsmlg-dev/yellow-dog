#!/usr/bin/env python3
"""Observe one controlled test service from a LAN client. Makes no policy changes.

Use a single direct A or AAAA record for the peer. Run the DNS and alias tests
separately. Exit 0 means expected client observations, 1 unexpected results,
2 invalid arguments, 3 requires independent firewall rule evidence.
"""

import argparse
import ipaddress
import json
import re
import secrets
import socket
import struct
from datetime import datetime, timezone

TIMEOUT = 3
PHASES = ("baseline", "dns-blocked", "alias-blocked", "restored")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, '{"result":"invalid_arguments"}\n')


def address(value):
    ip = ipaddress.ip_address(value)
    if ip.version == 6 and ip.ipv4_mapped is not None:
        raise ValueError
    if ip.is_unspecified or ip.is_multicast or "%" in value or str(ip) == "255.255.255.255":
        raise ValueError
    return ip


def port(value):
    number = int(value)
    if not 1 <= number <= 65535:
        raise ValueError
    return number


def domain(value):
    name = value.removesuffix(".").lower()
    labels = name.split(".")
    if not value.isascii() or len(name) > 253 or len(labels) < 2 or labels[-1].isdigit():
        raise ValueError
    if not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", s) for s in labels):
        raise ValueError
    return b"".join(bytes([len(s)]) + s.encode("ascii") for s in labels) + b"\x00"


def family(ip):
    return socket.AF_INET if ip.version == 4 else socket.AF_INET6


def dns(args, qtype):
    token = secrets.randbits(16)
    question = args.domain + struct.pack("!HH", qtype, 1)
    query = struct.pack("!6H", token, 0x0100, 1, 0, 0, 0) + question
    try:
        with socket.socket(family(args.resolver), socket.SOCK_DGRAM) as sock:
            sock.settimeout(TIMEOUT)
            sock.connect((str(args.resolver), args.dns_port))
            sock.send(query)
            data = sock.recv(4097)
    except OSError:
        return "unavailable"

    # Accept one echoed question, an untruncated standard response and either
    # YellowDog's empty NXDOMAIN or a direct address RR for this owner.
    if len(data) > 4096 or data[12:12 + len(question)] != question:
        return "invalid"
    reply, flags, qd, an, ns, ar = struct.unpack_from("!6H", data)
    if reply != token or (flags & 0xFA40) != 0x8000 or qd != 1:
        return "invalid"
    pos = len(query)
    if (flags & 15) == 3 and an == ns == ar == 0 and pos == len(data):
        return "nxdomain"
    if flags & 15 or an != 1:
        return "unexpected_answer"
    owner = b"\xc0\x0c" if data[pos:pos + 2] == b"\xc0\x0c" else args.domain
    if not data.startswith(owner, pos) or len(data) < pos + len(owner) + 10:
        return "invalid"
    pos += len(owner)
    kind, cls, _, size = struct.unpack_from("!HHIH", data, pos)
    if (kind, cls, size) != (qtype, 1, len(args.peer.packed)):
        return "unexpected_answer"
    trailing = len(data) - (pos + 10 + size)
    if trailing < 11 * (ns + ar) or (ns + ar == 0 and trailing != 0):
        return "invalid"
    return "peer" if data[pos + 10:pos + 10 + size] == args.peer.packed else "mismatch"


def tcp(args):
    # Never follow a DNS answer. A new connection avoids reusing existing state.
    try:
        with socket.socket(family(args.peer), socket.SOCK_STREAM) as sock:
            sock.settimeout(TIMEOUT)
            sock.connect((str(args.peer), args.port))
            return "connected"
    except (socket.timeout, TimeoutError):
        return "timeout"
    except ConnectionRefusedError:
        return "refused"
    except OSError:
        return "unavailable"


def outcome(phase, answer, connection):
    expected = "nxdomain" if phase == "dns-blocked" else "peer"
    if answer == expected:
        if phase == "alias-blocked" and connection in ("timeout", "refused"):
            return 3, "needs_firewall_evidence"
        if phase != "alias-blocked" and connection == "connected":
            return 0, "as_expected"
    return 1, "unexpected"


def main(argv=None):
    parser = Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--resolver", required=True, type=address)
    parser.add_argument("--dns-port", required=True, type=port)
    parser.add_argument("--domain", required=True, type=domain)
    parser.add_argument("--peer", required=True, type=address)
    parser.add_argument("--port", required=True, type=port)
    parser.add_argument("--phase", required=True, choices=PHASES)
    args = parser.parse_args(argv)
    qtype = 1 if args.peer.version == 4 else 28
    answer = dns(args, qtype)
    attempted = datetime.now(timezone.utc).isoformat(timespec="seconds")
    connection = tcp(args)
    code, result = outcome(args.phase, answer, connection)
    print(json.dumps({"phase": args.phase, "query": "A" if qtype == 1 else "AAAA",
                      "dns": answer, "tcp": connection, "tcp_at_utc": attempted, "result": result}))
    return code


if __name__ == "__main__":
    raise SystemExit(main())
