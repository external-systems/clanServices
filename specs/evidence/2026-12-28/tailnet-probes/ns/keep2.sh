#!/usr/bin/env bash
# shellcheck disable=all
ip link set lo up; ip link add t0 type ip6tnl mode any local fd7a:115c:a1e0::1 remote :: encaplimit none; ip link set t0 up mtu 1320
for i in 1 2 3; do ip nexthop add id 70$i via fd7a:115c:a1e0::1$i dev t0 onlink; done
c() { ip nexthop bucket show id 7000 | grep -oE 'nhid 70[0-9]' | sort | uniq -c | tr '\n' ' '; echo "<- $1"; }
T="type resilient buckets 512 idle_timer 1 unbalanced_timer 0"
ip nexthop add id 7000 group 701/702 $T; c start; sleep 1.5
ip nexthop replace id 7000 group 701/702/703 $T; c "join, at once"; sleep 1.5; c "1.5 s later"; sleep 3; c "4.5 s later"
ip nexthop replace id 7000 group 701/702 $T; c "leave, at once"
ip nexthop replace id 7000 group 701/702/703 type resilient; sleep 2; c "join again"; ip nexthop del id 703; c "member deleted"; ip nexthop show id 7000
