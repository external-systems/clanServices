#!/usr/bin/env bash
# shellcheck disable=SC2086,SC2015  # device options are meant to split
# multipoint GRE in throwaway network namespaces: which device setup reaches the next hop
ip link set lo up; sysctl -qw net.ipv4.ip_forward=1
P=$(unshare -n sh -c "sleep 60 >/dev/null 2>&1 & echo \$!"); sleep 0.3
n() { nsenter -t "$P" -n "$@"; }
ip link add v type veth peer name w; ip link set w netns $P; ip addr add 100.64.0.1/24 dev v; ip link set v up
n ip addr add 100.64.0.4/24 dev w; n ip link set w up; n ip link set lo up; n ip addr add 203.0.113.10/32 dev lo; n ip -6 addr add 2001:db8:f::10/128 dev lo nodad
ip addr add 192.0.2.1/32 dev lo; ip -6 addr add 2001:db8:c::1/128 dev lo nodad
n sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0; sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
try() { # name, entry device options, worker key, set-up command
  ip link del g0 2>/dev/null; n ip link del gb 2>/dev/null
  ip link add g0 type gre $2; ip link set g0 mtu 1332 up; n ip link add gb type gre local 100.64.0.4 remote 100.64.0.1 ttl 64 $3; n ip link set gb mtu 1332 up
  n ip route replace 192.0.2.1 dev gb; n ip -6 route replace 2001:db8:c::1 dev gb
  sh -c "$4"
  ip route replace 203.0.113.10 via 100.64.0.4 dev g0 onlink; ip -6 route replace 2001:db8:f::10 via ::100.64.0.4 dev g0 onlink
  a=$(ping -c 1 -W 1 -I 192.0.2.1 203.0.113.10 >/dev/null 2>&1 && echo ok || echo no); b=$(ping -c 1 -W 1 -I 2001:db8:c::1 2001:db8:f::10 >/dev/null 2>&1 && echo ok || echo no)
  echo "$1: IPv4 $a IPv6 $b | $(ip neigh show dev g0 nud all | tr "\n" ";") tx $(cat /sys/class/net/g0/statistics/tx_packets) err $(cat /sys/class/net/g0/statistics/tx_errors) rx $(cat /sys/class/net/g0/statistics/rx_packets)"
}
try "no local, key" "ttl 64 key 7" "key 7" true
try "local, key, neighbours" "local 100.64.0.1 ttl 64 key 7" "key 7" "ip neigh replace 100.64.0.4 lladdr 100.64.0.4 dev g0 nud permanent; ip -6 neigh replace ::100.64.0.4 lladdr 100.64.0.4 dev g0 nud permanent"
try "local, no key, neighbours" "local 100.64.0.1 ttl 64" "" "ip neigh replace 100.64.0.4 lladdr 100.64.0.4 dev g0 nud permanent; ip -6 neigh replace ::100.64.0.4 lladdr 100.64.0.4 dev g0 nud permanent"
try "external, no key" "external" "" true
kill $P
