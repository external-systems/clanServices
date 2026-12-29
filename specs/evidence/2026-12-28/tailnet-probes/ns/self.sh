#!/usr/bin/env bash
# shellcheck disable=all
# The entry is a cluster node too: can one ECMP member be the machine itself, through the same t0 device?
set -u; ip link set lo up; sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 net.ipv4.fib_multipath_hash_policy=1 net.ipv6.fib_multipath_hash_policy=1
mk() { unshare -n sh -c 'sleep 40 >/dev/null 2>&1 & echo $!'; }; C=$(mk); P=$(mk); sleep .2
c() { nsenter -t $C -n "$@"; }; p() { nsenter -t $P -n "$@"; }
# client - entry; the "pod" stands behind a veth, reached only for packets that came in through t0
ip link add u0 type veth peer name c0; ip link set c0 netns $C; ip a add 198.51.100.1/24 dev u0; ip a add 2001:db8:1::1/64 dev u0 nodad; ip link set u0 up
c ip link set lo up; c ip a add 198.51.100.2/24 dev c0; c ip a add 2001:db8:1::2/64 dev c0 nodad; c ip link set c0 up; c ip r add default via 198.51.100.1; c ip -6 r add default via 2001:db8:1::1
ip link add pod type veth peer name p0; ip link set p0 netns $P; ip link set pod up; ip a add 10.9.0.1/24 dev pod; ip a add fd09::1/64 dev pod nodad
p ip link set lo up; p ip a add 10.9.0.2/24 dev p0; p ip a add fd09::2/64 dev p0 nodad; p ip link set p0 up; p ip r add default via 10.9.0.1; p ip -6 r add default via fd09::1; p ip a add 203.0.113.10/32 dev lo; p ip a add 2001:db8:f::10/128 dev lo nodad
ip link add ts type dummy; ip link set ts up; ip a add fd7a:115c:a1e0::1/128 dev ts nodad
ip link add t0 type ip6tnl mode any local fd7a:115c:a1e0::1 remote :: encaplimit none; ip link set t0 up mtu 1320; ip -6 r add fd7a:115c:a1e0::/48 dev t0
ip link add tself type ip6tnl mode any local fd7a:115c:a1e0::1 remote fd7a:115c:a1e0::1 encaplimit none allow-localremote; ip link set tself up mtu 1320; ip -6 r add fd00:5e1f::1/128 dev tself
ip r add 203.0.113.10 via inet6 fd00:5e1f::1 dev tself; ip -6 r add 2001:db8:f::10 via fd00:5e1f::1 dev tself
# stands for Cilium's program on t0
ip rule add pref 80 iif tself to 203.0.113.10 lookup 80; ip r add 203.0.113.10 via 10.9.0.2 table 80; ip -6 rule add pref 80 iif tself to 2001:db8:f::10 lookup 80; ip -6 r add 2001:db8:f::10 via fd09::2 table 80
sleep .5
p timeout 8 tcpdump -nli p0 -c 4 'icmp or icmp6 and not (ip6[40]>=133)' > dump 2>/dev/null &
for a in 203.0.113.10 2001:db8:f::10; do c ping -c 2 -W 1 -i 0.2 $a | grep -E 'received|bytes from' | tail -1; done
ip -s link show tself | tail -4; sleep 1; cat dump | cut -c1-110
