"""Review probe (KUBE-9, KUBE-10): one packet of every kind to one target.

probe-send.py DST SRC [INNER_DST]
Stdlib only. Every send is tried on its own; a line says what left.
"""

import socket
import struct
import sys

spoof = sys.argv[1] == "spoof"
dst = sys.argv[2] if spoof else sys.argv[1]
src = sys.argv[3] if spoof else sys.argv[2]
v6 = ":" in dst
fam = socket.AF_INET6 if v6 else socket.AF_INET


def csum(data):
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return (~total) & 0xFFFF


def addr(host, port=0):
    return (host, port, 0, 0) if v6 else (host, port)


def raw(proto, payload, name, hdrincl=False):
    try:
        s = socket.socket(fam, socket.SOCK_RAW, proto)
        if hdrincl:
            s.setsockopt(socket.IPPROTO_IP, socket.IP_HDRINCL, 1)
        else:
            s.bind(addr(src))
        s.sendto(payload, addr(dst))
        s.close()
        print(f"sent {name}")
    except OSError as error:
        print(f"NOT sent {name}: {error}")


def udp(port, size, name, opts=()):
    try:
        s = socket.socket(fam, socket.SOCK_DGRAM)
        s.bind(addr(src))
        for level, opt, value in opts:
            s.setsockopt(level, opt, value)
        s.sendto(b"p" * size, addr(dst, port))
        s.close()
        print(f"sent {name}")
    except OSError as error:
        print(f"NOT sent {name}: {error}")


def tcp_syn(port, name, opts=()):
    try:
        s = socket.socket(fam, socket.SOCK_STREAM)
        s.bind(addr(src))
        for level, opt, value in opts:
            s.setsockopt(level, opt, value)
        s.settimeout(2)
        try:
            s.connect(addr(dst, port))
            print(f"sent {name}: CONNECTED")
        except OSError as error:
            print(f"sent {name}: {error}")
        s.close()
    except OSError as error:
        print(f"NOT sent {name}: {error}")


def tcp_segment(port, flags):
    """A TCP header with no payload and a valid checksum."""
    sport = 40000 + port % 1000
    head = struct.pack("!HHIIBBHHH", sport, port, 1000, 2000 if flags & 0x10 else 0, 5 << 4, flags, 1024, 0, 0)
    a, b = socket.inet_pton(fam, src), socket.inet_pton(fam, dst)
    pseudo = a + b + (struct.pack("!IHBB", len(head), 0, 0, 6) if v6 else struct.pack("!BBH", 0, 6, len(head)))
    return head[:16] + struct.pack("!H", csum(pseudo + head)) + head[18:]


def inner_udp4(inner_src, inner_dst):
    """An IPv4 header plus 8 bytes of UDP: the quote of an ICMP error."""
    head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 28, 7, 0, 64, 17, 0, socket.inet_aton(inner_src), socket.inet_aton(inner_dst))
    head = head[:10] + struct.pack("!H", csum(head)) + head[12:]
    return head + struct.pack("!HHHH", 33333, 9, 8, 0)


def inner_udp6(inner_src, inner_dst):
    head = struct.pack("!IHBB", 6 << 28, 8, 17, 64) + socket.inet_pton(socket.AF_INET6, inner_src) + socket.inet_pton(socket.AF_INET6, inner_dst)
    return head + struct.pack("!HHHH", 33333, 9, 8, 0)


def icmp4(kind, code, rest, body):
    packet = struct.pack("!BBH", kind, code, 0) + rest + body
    return packet[:2] + struct.pack("!H", csum(packet)) + packet[4:]


if spoof:
    # echo requests whose IPv4 source is forged (CAP_NET_RAW is enough)
    body = icmp4(8, 0, struct.pack("!HH", 7, 1), b"probe-spoof")
    head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(body), 9, 0, 64, 1, 0, socket.inet_aton(src), socket.inet_aton(dst))
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
        for _ in range(3):
            s.sendto(head + body, (dst, 0))
        print("sent 3 forged echo requests")
    except OSError as error:
        print(f"NOT sent: {error}")
    sys.exit(0)

# an SCTP INIT chunk (the checksum is not valid: the capture inside the
# pod shows delivery, not acceptance)
sctp = struct.pack("!HHII", 40132, 8080, 0, 0) + struct.pack("!BBHIIHHI", 1, 0, 20, 1, 65535, 1, 1, 1)
PAD8 = b"\x00\x00\x01\x04\x00\x00\x00\x00"

tcp_syn(8080, "tcp-syn")
udp(9001, 16, "udp")
udp(9002, 3000, "udp-fragmented")
raw(6, tcp_segment(9004, 0x10), "tcp-ack-only")
raw(6, tcp_segment(9005, 0x00), "tcp-null")
raw(6, tcp_segment(9006, 0x04), "tcp-rst")
raw(132, sctp, "sctp-init")
raw(253, b"probe-253", "proto-253")
raw(47, struct.pack("!HH", 0, 0x86DD if v6 else 0x0800) + b"probe-gre", "gre")
raw(136, struct.pack("!HHHH", 40136, 9001, 8, 0) + b"udplite", "udplite")
raw(33, struct.pack("!HHBBHBBH", 40033, 9001, 4, 0, 0, 0, 0, 0) + b"\0" * 8, "dccp")
raw(50, struct.pack("!II", 0x1000, 1) + b"\0" * 16, "esp")
if v6:
    quote = inner_udp6(dst, src)
    raw(58, struct.pack("!BBHI", 128, 0, 0, 0x00010001) + b"probe-echo", "icmp6-echo")
    raw(58, struct.pack("!BBHI", 1, 4, 0, 0) + quote, "icmp6-unreachable")
    raw(58, struct.pack("!BBHI", 2, 0, 0, 1280) + quote, "icmp6-too-big")
    raw(58, struct.pack("!BBHI", 3, 0, 0, 0) + quote, "icmp6-time-exceeded")
    raw(41, quote, "ip6-in-ip6")
    udp(9003, 16, "udp-hop-by-hop", [(socket.IPPROTO_IPV6, socket.IPV6_HOPOPTS, PAD8)])
    udp(9007, 16, "udp-destination-options", [(socket.IPPROTO_IPV6, socket.IPV6_DSTOPTS, PAD8)])
    route2 = struct.pack("!BBBBI", 0, 2, 2, 1, 0) + socket.inet_pton(socket.AF_INET6, dst)
    udp(9008, 16, "udp-routing-header-2", [(socket.IPPROTO_IPV6, socket.IPV6_RTHDR, route2)])
    tcp_syn(8080, "tcp-syn-destination-options", [(socket.IPPROTO_IPV6, socket.IPV6_DSTOPTS, PAD8)])
    udp(9009, 3000, "udp-fragmented-hop-by-hop", [(socket.IPPROTO_IPV6, socket.IPV6_HOPOPTS, PAD8)])
else:
    quote = inner_udp4(dst, src)
    raw(1, icmp4(8, 0, struct.pack("!HH", 1, 1), b"probe-echo"), "icmp-echo")
    raw(1, icmp4(3, 3, struct.pack("!I", 0), quote), "icmp-port-unreachable")
    raw(1, icmp4(3, 4, struct.pack("!HH", 0, 1200), quote), "icmp-fragmentation-needed")
    raw(1, icmp4(5, 1, socket.inet_aton(src), quote), "icmp-redirect")
    raw(1, icmp4(11, 0, struct.pack("!I", 0), quote), "icmp-time-exceeded")
    raw(4, quote, "ip-in-ip")
    # record route: type 7, length 7, pointer 4, one empty slot, end of list
    udp(9003, 16, "udp-ip-options", [(socket.IPPROTO_IP, socket.IP_OPTIONS, b"\x07\x07\x04\x00\x00\x00\x00\x00")])
