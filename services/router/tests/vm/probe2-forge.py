# probe2 (review 2026-11-29, throwaway): hostile packet shapes, tagged.
# forge.py IFACE DST_MAC SRC4 DST4 SRC6 DST6 BASE
# IPv4 id and IPv6 flow label = BASE + index of the shape.
import json
import sys

from scapy.all import (
    GRE,
    ICMP,
    IP,
    SCTP,
    TCP,
    UDP,
    Ether,
    ICMPv6EchoRequest,
    ICMPv6ND_NA,
    ICMPv6Unknown,
    IPOption_Router_Alert,
    IPv6,
    IPv6ExtHdrDestOpt,
    IPv6ExtHdrFragment,
    IPv6ExtHdrHopByHop,
    IPv6ExtHdrRouting,
    Raw,
    SCTPChunkInit,
    fragment,
    fragment6,
    sendp,
)

iface, mac, s4, d4, s6, d6 = sys.argv[1:7]
base = int(sys.argv[7], 0)


def b4(i, **kw):
    return Ether(dst=mac) / IP(src=s4, dst=d4, id=base + i, ttl=64, **kw)


def b6(i, **kw):
    return Ether(dst=mac) / IPv6(src=s6, dst=d6, fl=base + i, hlim=64, **kw)


udp = UDP(sport=40000, dport=9999) / Raw(b"probe2")
shapes4 = [
    ("udp", lambda i: [b4(i) / udp]),
    ("tcp-syn", lambda i: [b4(i) / TCP(sport=40001, dport=80, flags="S")]),
    ("tcp-ack", lambda i: [b4(i) / TCP(sport=40002, dport=80, flags="A")]),
    ("sctp-init", lambda i: [b4(i) / SCTP(sport=40003, dport=80) / SCTPChunkInit()]),
    ("icmp-echo", lambda i: [b4(i) / ICMP(id=7, seq=1)]),
    ("icmp-timestamp", lambda i: [b4(i) / ICMP(type=13)]),
    ("frag-udp", lambda i: fragment(b4(i) / UDP(sport=40004, dport=9999) / Raw(b"f" * 2000), fragsize=1000)),
    ("frag-nonfirst-only", lambda i: [b4(i, frag=100, proto=17) / Raw(b"n" * 64)]),
    ("ip-option+udp", lambda i: [b4(i, options=[IPOption_Router_Alert()]) / udp]),
    ("gre", lambda i: [b4(i) / GRE() / IP(src="10.9.9.9", dst=d4) / ICMP()]),
    ("ipip", lambda i: [b4(i) / IP(src="10.9.9.9", dst=d4) / ICMP()]),
    ("6in4", lambda i: [b4(i) / IPv6(src=s6, dst=d6) / ICMPv6EchoRequest()]),
    ("esp", lambda i: [b4(i, proto=50) / Raw(b"e" * 24)]),
    ("ah", lambda i: [b4(i, proto=51) / Raw(b"a" * 24)]),
    ("udplite", lambda i: [b4(i, proto=136) / Raw(b"u" * 24)]),
    ("dccp", lambda i: [b4(i, proto=33) / Raw(b"d" * 24)]),
    ("proto253", lambda i: [b4(i, proto=253) / Raw(b"x" * 24)]),
]
shapes6 = [
    ("udp", lambda i: [b6(i) / udp]),
    ("tcp-syn", lambda i: [b6(i) / TCP(sport=40001, dport=80, flags="S")]),
    ("tcp-ack", lambda i: [b6(i) / TCP(sport=40002, dport=80, flags="A")]),
    ("sctp-init", lambda i: [b6(i) / SCTP(sport=40003, dport=80) / SCTPChunkInit()]),
    ("icmp6-echo", lambda i: [b6(i) / ICMPv6EchoRequest(id=7, seq=1)]),
    ("icmp6-na", lambda i: [b6(i) / ICMPv6ND_NA(tgt=s6)]),
    ("icmp6-type200", lambda i: [b6(i) / ICMPv6Unknown(type=200)]),
    ("hbh+udp", lambda i: [b6(i) / IPv6ExtHdrHopByHop() / udp]),
    ("dstopt+udp", lambda i: [b6(i) / IPv6ExtHdrDestOpt() / udp]),
    ("rh0-segleft0+udp", lambda i: [b6(i) / IPv6ExtHdrRouting(type=0, segleft=0, addresses=[]) / udp]),
    ("rh2-segleft0+udp", lambda i: [b6(i) / IPv6ExtHdrRouting(type=2, segleft=0, addresses=[d6]) / udp]),
    ("hbh+dstopt+tcp-syn", lambda i: [b6(i) / IPv6ExtHdrHopByHop() / IPv6ExtHdrDestOpt() / TCP(sport=40005, dport=80, flags="S")]),
    ("atomic-frag+udp", lambda i: [b6(i) / IPv6ExtHdrFragment(offset=0, m=0, id=base + i) / udp]),
    ("frag-udp", lambda i: fragment6(b6(i) / IPv6ExtHdrFragment(id=base + i) / UDP(sport=40004, dport=9999) / Raw(b"f" * 2000), 1280)),
    ("frag-nonfirst-only", lambda i: [b6(i) / IPv6ExtHdrFragment(offset=100, m=0, nh=17, id=base + i) / Raw(b"n" * 64)]),
    ("gre", lambda i: [b6(i) / GRE() / IP(src="10.9.9.9", dst=d4) / ICMP()]),
    ("4in6", lambda i: [b6(i) / IP(src="10.9.9.9", dst=d4) / ICMP()]),
    ("6in6", lambda i: [b6(i) / IPv6(src=s6, dst=d6) / ICMPv6EchoRequest()]),
    ("esp", lambda i: [b6(i, nh=50) / Raw(b"e" * 24)]),
    ("ah", lambda i: [b6(i, nh=51) / Raw(b"a" * 24)]),
    ("udplite", lambda i: [b6(i, nh=136) / Raw(b"u" * 24)]),
    ("dccp", lambda i: [b6(i, nh=33) / Raw(b"d" * 24)]),
    ("proto253", lambda i: [b6(i, nh=253) / Raw(b"x" * 24)]),
    ("nonxt", lambda i: [b6(i, nh=59)]),
]
sent = {"4": {}, "6": {}}
for family, shapes in [("4", shapes4), ("6", shapes6)]:
    for index, (name, make) in enumerate(shapes):
        try:
            packets = make(index)
            sendp(packets, iface=iface, verbose=False)
            sent[family][str(base + index)] = [name, len(packets)]
        except Exception as error:  # a shape scapy cannot build is reported, not hidden
            sent[family][str(base + index)] = [name + " BUILD-ERROR " + str(error)[:60], 0]
print(json.dumps(sent))
