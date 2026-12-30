"""Independent wire checks for the disposable Linux DHCP client namespace."""

import ipaddress
import json
import secrets
import select
import socket
import struct
import subprocess
from contextlib import contextmanager


IFACE = "ydclient0"
MAC = bytes.fromhex("020000000002")
CLIENT6 = "fe80::2"
SERVER4 = "192.0.2.1"
BROADCAST = "255.255.255.255"
COOKIE = b"\x63\x82\x53\x63"
DUID = struct.pack("!HH", 3, 1) + MAC
IAID = 7
IP_PKTINFO = getattr(socket, "IP_PKTINFO", 8)  # Linux, including older Python


def _check_namespace(ip4=None, ip6=None):
    links = json.loads(subprocess.check_output(["ip", "-j", "-d", "addr", "show"]))
    by_name = {link["ifname"]: link for link in links}
    if not __debug__ or set(by_name) != {"lo", IFACE}:
        raise RuntimeError("expected the isolated DHCP test namespace with assertions enabled")
    link = by_name[IFACE]
    v4 = {a["local"] for a in link["addr_info"] if a["family"] == "inet"}
    v6 = {a["local"] for a in link["addr_info"] if a["family"] == "inet6"}
    if (
        link["address"] != MAC.hex(":")
        or link.get("linkinfo", {}).get("info_kind") != "veth"
        or v4 != ({ip4} if ip4 else set())
        or CLIENT6 not in v6
        or (ip6 and ip6 not in v6)
    ):
        raise RuntimeError("unexpected DHCP test interface, MAC or local addresses")


@contextmanager
def _socket(family, bound="0.0.0.0"):
    with socket.socket(family, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, IFACE.encode() + b"\0")
        sock.settimeout(5)
        if family == socket.AF_INET:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            sock.setsockopt(socket.IPPROTO_IP, IP_PKTINFO, 1)
            sock.bind((bound, 68))
        else:
            index = socket.if_nametoindex(IFACE)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_RECVPKTINFO, 1)
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, index)
            sock.bind((CLIENT6, 546, 0, index))
        yield sock


def _exchange(sock, packet, target, expected, stage):
    sock.sendto(packet, target)
    try:
        data, ancillary, flags, peer = sock.recvmsg(4096, 256)
    except socket.timeout as exc:
        raise AssertionError(f"{stage} timed out after sending to {target}") from exc
    assert not flags & (socket.MSG_TRUNC | socket.MSG_CTRUNC), f"{stage} truncated reply"
    info = {(level, code): value for level, code, value in ancillary}
    if sock.family == socket.AF_INET:
        assert peer == (SERVER4, 67), (stage, peer)
        index, dst = struct.unpack("=I4x4s", info[socket.IPPROTO_IP, IP_PKTINFO])
    else:
        assert peer[1] == 547 and ipaddress.IPv6Address(peer[0]).is_link_local, (stage, peer)
        dst, index = struct.unpack("=16sI", info[socket.IPPROTO_IPV6, socket.IPV6_PKTINFO])
    assert index == socket.if_nametoindex(IFACE), (stage, index)
    assert socket.inet_ntop(sock.family, dst) == expected, (stage, dst, expected)
    return data


def _options(data, v4=False):
    opts = {}
    header = struct.Struct("!BB" if v4 else "!HH")
    while data:
        if v4 and data[0] == 255:
            return opts
        if v4 and data[0] == 0:
            data = data[1:]
            continue
        code, size = header.unpack_from(data)
        data = data[header.size:]
        assert code not in opts and size <= len(data), ("invalid DHCP option", code, size)
        opts[code], data = data[:size], data[size:]
    assert not v4, "missing DHCPv4 END"
    return opts


def _packet4(xid, requested=None, bound=None):
    header = struct.pack("!4B4sHH4s12x16s192x", 1, 1, 6, 0, xid, 0, 0 if bound else 0x8000,
                         socket.inet_aton(bound or "0.0.0.0"), MAC)
    opts = bytes([53, 1, 3 if requested or bound else 1, 61, 7, 1]) + MAC
    if requested:
        opts += bytes([50, 4]) + socket.inet_aton(requested) + bytes([54, 4]) + socket.inet_aton(SERVER4)
    return (header + COOKIE + opts + bytes([55, 3, 1, 3, 6, 255])).ljust(300, b"\0")


def _request4(sock, xid, requested=None, bound=None):
    kind = 5 if requested or bound else 2
    stage = "DHCPACK unicast" if bound else "DHCPACK broadcast" if requested else "DHCPOFFER"
    target = (SERVER4 if bound else BROADCAST, 67)
    data = _exchange(sock, _packet4(xid, requested, bound), target, bound or BROADCAST, stage)
    assert data[:8] == bytes([2, 1, 6, 0]) + xid and data[28:34] == MAC, stage
    assert data[12:16] == socket.inet_aton(bound or "0.0.0.0") and data[236:240] == COOKIE, stage
    address = socket.inet_ntoa(data[16:20])
    assert address in {f"192.0.2.{n}" for n in range(100, 111)}, (stage, address)
    if bound or requested:
        assert address == (bound or requested), (stage, address, bound, requested)
    opts = _options(data[240:], v4=True)
    assert opts[53] == bytes([kind]) and opts[61] == b"\x01" + MAC, stage
    assert opts[54] == opts[3] == opts[6] == socket.inet_aton(SERVER4), stage
    assert opts[1] == socket.inet_aton("255.255.255.0") and opts[51] == struct.pack("!I", 3600), stage
    return address


def _option6(code, value):
    return struct.pack("!HH", code, len(value)) + value


def _packet6(kind, xid, address=None, server=None):
    ia = struct.pack("!III", IAID, 0, 0)
    opts = _option6(1, DUID) + _option6(6, struct.pack("!H", 23)) + _option6(8, b"\0\0")
    if address:
        ia += _option6(5, ipaddress.IPv6Address(address).packed + bytes(8))
        opts += _option6(2, server)
    return bytes([kind]) + xid + opts + _option6(3, ia)


def _request6(sock, kind, address=None, server=None):
    xid = secrets.token_bytes(3)
    stage = {1: "SOLICIT", 3: "REQUEST", 5: "RENEW"}[kind]
    target = ("ff02::1:2", 547, 0, socket.if_nametoindex(IFACE))
    data = _exchange(sock, _packet6(kind, xid, address, server), target, CLIENT6, stage)
    assert data[:4] == bytes([2 if kind == 1 else 7]) + xid, stage
    opts = _options(data[4:])
    assert opts[1] == DUID and opts[23] == ipaddress.IPv6Address("fd42:1::1").packed, stage
    assert len(opts[2]) == 18 and opts[2][:2] == b"\0\x04", "expected server DUID-UUID"
    assert server is None or server == opts[2], "DHCPv6 server identity changed"
    assert struct.unpack_from("!III", opts[3]) == (IAID, 900, 1440), stage
    iaaddr = _options(opts[3][12:])[5]
    raw, preferred, valid = struct.unpack("!16sII", iaaddr)
    assert (preferred, valid) == (1800, 3600), (stage, preferred, valid)
    ip = str(ipaddress.IPv6Address(raw))
    assert ip in {f"fd42:1::{n:x}" for n in range(0x100, 0x111)}, (stage, ip)
    assert address is None or ip == address, (stage, ip, address)
    return ip, opts[2]


def acquire():
    _check_namespace()
    with _socket(socket.AF_INET) as sock:
        xid = secrets.token_bytes(4)
        ip4 = _request4(sock, xid)
        _request4(sock, xid, requested=ip4)
    with _socket(socket.AF_INET6) as sock:
        ip6, server = _request6(sock, 1)
        _request6(sock, 3, ip6, server)
    subprocess.run(["ip", "addr", "add", f"{ip4}/24", "dev", IFACE], check=True)
    subprocess.run(["ip", "-6", "addr", "add", f"{ip6}/128", "dev", IFACE, "nodad"], check=True)
    return ip4, ip6, server


def renew(ip4, ip6, server_duid):
    _check_namespace(ip4, ip6)
    with _socket(socket.AF_INET, ip4) as sock:
        _request4(sock, secrets.token_bytes(4), bound=ip4)
    with _socket(socket.AF_INET6) as sock:
        _request6(sock, 5, ip6, server_duid)


def quiet():
    _check_namespace()
    with _socket(socket.AF_INET) as four, _socket(socket.AF_INET6) as six:
        four.sendto(_packet4(secrets.token_bytes(4)), (BROADCAST, 67))
        target = ("ff02::1:2", 547, 0, socket.if_nametoindex(IFACE))
        six.sendto(_packet6(1, secrets.token_bytes(3)), target)
        readable, _, _ = select.select([four, six], [], [], 1)
        assert not readable, f"unexpected DHCP traffic on {readable}"
