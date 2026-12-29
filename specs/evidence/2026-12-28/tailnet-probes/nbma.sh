#!/usr/bin/env bash
# shellcheck disable=all
# Which multipoint tunnel device reaches a worker with NO neighbour entry?
# Namespaces: E(ntry), W1, W2, joined by a bridge that plays the tailnet.
# table 52 (rule 5270) holds the "tailnet" peers, main holds the tunnel device.
set -u
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1; ip link set lo up
mk() { unshare -n sh -c 'sleep 300 >/dev/null 2>&1 & echo $!'; }
W1=$(mk); W2=$(mk); sleep .3
w() { local p=$1; shift; nsenter -t "$p" -n "$@"; }
ip link add br0 type bridge; ip link set br0 up
for i in 1 2; do eval p=\$W$i; ip link add v$i type veth peer name ts; ip link set ts netns $p; ip link set v$i master br0 up
 w $p sh -c "ip link set lo up; sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0; ip link set ts up; ip a add 100.64.0.1$i/32 dev ts; ip a add fd7a:115c:a1e0::1$i/128 dev ts nodad; ip a add 203.0.113.10/32 dev lo; ip a add 2001:db8:f::10/128 dev lo nodad"
 w $p sh -c "ip rule add pref 5270 lookup 52; ip -6 rule add pref 5270 lookup 52; ip r add 100.64.0.1/32 dev ts table 52; ip -6 r add fd7a:115c:a1e0::1/128 dev ts table 52"; done
ip a add 100.64.0.1/32 dev br0; ip a add fd7a:115c:a1e0::1/128 dev br0 nodad
ip rule add pref 5270 lookup 52; ip -6 rule add pref 5270 lookup 52
for i in 1 2; do ip r add 100.64.0.1$i/32 dev br0 table 52; ip -6 r add fd7a:115c:a1e0::1$i/128 dev br0 table 52; done
ip link add c0 type dummy; ip link set c0 up; ip a add 192.0.2.1/32 dev c0; ip a add 2001:db8:c::1/128 dev c0 nodad
sleep 1
t() { # label, cmd to make the device on entry, on worker, nh4, nh6
 ip link del t0 2>/dev/null; for p in $W1 $W2; do w $p ip link del t0 2>/dev/null; done
 sh -c "$2" ; for i in 1 2; do eval p=\$W$i; w $p sh -c "I=$i; $3"; done
 ip r add 100.64.0.0/10 dev t0 2>&1; ip -6 r add fd7a:115c:a1e0::/48 dev t0 2>&1
 for i in 1 2; do eval p=\$W$i
  w $p sh -c "ip r add 100.64.0.0/10 dev t0; ip -6 r add fd7a:115c:a1e0::/48 dev t0; ip r replace 192.0.2.1 $(echo "$6"); ip -6 r replace 2001:db8:c::1 $7" 2>&1
  ip r replace 203.0.113.10 $(printf "$4" $i) 2>&1; ip -6 r replace 2001:db8:f::10 $(printf "$5" $i) 2>&1
  a=$(ping -c1 -W1 -I 192.0.2.1 203.0.113.10 >/dev/null 2>&1 && echo ok || echo no); b=$(ping -c1 -W1 -I 2001:db8:c::1 2001:db8:f::10 >/dev/null 2>&1 && echo ok || echo no)
  echo "$1 | worker $i: IPv4 $a, IPv6 $b"; done; }
t "ip6tnl any, NBMA both ends" "ip link add t0 type ip6tnl mode any local fd7a:115c:a1e0::1 remote :: encaplimit none ttl 64; ip link set t0 up mtu 1320" "ip link add t0 type ip6tnl mode any local fd7a:115c:a1e0::1\$I remote :: encaplimit none ttl 64; ip link set t0 up mtu 1320" \
 "via inet6 fd7a:115c:a1e0::1%d dev t0" "via fd7a:115c:a1e0::1%d dev t0" "via inet6 fd7a:115c:a1e0::1 dev t0" "via fd7a:115c:a1e0::1 dev t0"
t "sit any, NBMA both ends" "ip link add t0 type sit mode any local 100.64.0.1 ttl 64; ip link set t0 up mtu 1340" "ip link add t0 type sit mode any local 100.64.0.1\$I ttl 64; ip link set t0 up mtu 1340" \
 "via 100.64.0.1%d dev t0" "via ::100.64.0.1%d dev t0 onlink" "via 100.64.0.1 dev t0" "via ::100.64.0.1 dev t0 onlink"
kill $W1 $W2
