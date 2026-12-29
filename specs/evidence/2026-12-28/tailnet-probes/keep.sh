#!/usr/bin/env bash
# shellcheck disable=all
# keep.sh <v4 address> <v6 address>: runs on an entry. FRR decides who is a next hop (its route, metric 20); this copies the
# list into ONE resilient group that is edited in place, and routes the address to it in table 7400. (Not in main: FRR would see a better route there and withdraw its own.) Known flows stay put.
# The group never goes empty by itself: with no hop left the route goes away and FRR's state counts.
V4=$1; V6=$2; G=9000; declare -A id; next=9001; old=
for r in "-4 $V4/32" "-6 $V6/128"; do ip ${r% *} rule del pref 82 2>/dev/null; ip ${r% *} rule add pref 82 to ${r#* } iif ${IN:-enp1s0} lookup 7400; done
while :; do
  hops=$(ip -6 route show $V6 proto bgp | grep -oE 'via [0-9a-f:]+ dev [a-z0-9]+' | awk '{print $2"%"$4}' | sort | tr '\n' ' ')
  if [ "$hops" != "$old" ]; then
    if [ -z "$hops" ]; then for r in "-4 $V4/32" "-6 $V6/128"; do ip ${r% *} route del ${r#* } table 7400 2>/dev/null; done
    else # a hop that left is deleted: its flows move at once. Leaving it out of the group would keep its busy buckets on it.
      for h in $old; do [[ " $hops " == *" $h "* ]] || { ip nexthop del id ${id[$h]}; unset "id[$h]"; }; done
      g=; for h in $hops; do [ -n "${id[$h]:-}" ] || { id[$h]=$next; next=$((next+1)); }; ip nexthop replace id ${id[$h]} via inet6 ${h%\%*} dev ${h#*%} onlink; g=$g/${id[$h]}; done
      ip nexthop replace id $G group ${g#/} type resilient buckets 1024 idle_timer 20 unbalanced_timer 0
      ip -4 route replace $V4/32 nhid $G table 7400; ip -6 route replace $V6/128 nhid $G table 7400; fi
    echo "$(date +%T.%N | cut -c1-12) hops: $hops"; old=$hops; fi
  sleep 0.05
done
