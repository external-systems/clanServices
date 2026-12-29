#!/usr/bin/env bash
# shellcheck disable=all
# FRR on an entry and two workers in throwaway namespaces: does the entry
# install ECMP over the multipoint device, and what does a change do to it?
# usage: unshare -Urnm bash frrlab.sh <frr store path>
F=$1; set -u; D=$(mktemp -d)
P=; for t in ip sysctl unshare nsenter bash grep awk sort timeout mount; do P=$P:$(dirname $(readlink -f $(command -v $t))); done; export PATH=${P#:}:$PATH
printf 'root:x:0:\nfrr:x:0:\nfrrvty:x:0:\n' > $D/group; mount --bind $D/group /etc/group; mount -t tmpfs t /var/lib; mount -t tmpfs t /run; mkdir -p /run/frr /var/lib/frr; mkdir -p $D/etc/w1 $D/etc/w2 $D/etc/w3 $D/etc/e; for x in w1 w2 w3 e; do echo "service integrated-vtysh-config" > $D/etc/$x/vtysh.conf; done; ip link set lo up
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv4.fib_multipath_hash_policy=1 net.ipv6.fib_multipath_hash_policy=1
ip link add br0 type bridge; ip link set br0 up; ip a add 100.64.0.1/32 dev br0; ip a add fd7a:115c:a1e0::1/128 dev br0 nodad
ip rule add pref 5270 lookup 52; ip -6 rule add pref 5270 lookup 52
t0() { ip link add t0 type ip6tnl mode any local $1 remote :: encaplimit none ttl 64; ip link set t0 mtu 1320 up; ip -6 r add fd7a:115c:a1e0::/48 dev t0; }
t0 fd7a:115c:a1e0::1
daemons() { # name config
  mkdir -p /run/frr/$1 /var/lib/frr/$1; local d; for d in mgmtd zebra bgpd bfdd; do [ -x $F/libexec/frr/$d ] && $F/libexec/frr/$d -d -u root -g root -N $1 -i /run/frr/$1/$d.pid $([ $d = bgpd ] && echo "-p 179") --log file:$D/$1.$d.log >>$D/start.log 2>&1 </dev/null; done; sleep 0.5; $F/bin/vtysh --config_dir $D/etc -N $1 -f $2 2>&1 | grep -v '^\[' | head -20; }
cat > $D/entry.conf <<C
$(cat ${ENTRY:-entry.conf})
C
worker() { # number
  unshare -n sh -c 'sleep 200 >/dev/null 2>&1 & echo $! > '$D/p$1; local p=$(cat $D/p$1); ip link add v$1 type veth peer name ts; ip link set ts netns $p; ip link set v$1 master br0 up
  ip -6 r add fd7a:115c:a1e0::1$1/128 dev br0 table 52
  cat > $D/w$1.conf <<C
router bgp 64601
 bgp router-id 100.64.0.1$1
 no bgp default ipv4-unicast
 no bgp ebgp-requires-policy
 no bgp network import-check
 neighbor fd7a:115c:a1e0::1 remote-as 64600
 neighbor fd7a:115c:a1e0::1 timers 3 9
 neighbor fd7a:115c:a1e0::1 timers connect 1
 neighbor fd7a:115c:a1e0::1 disable-connected-check
 neighbor fd7a:115c:a1e0::1 capability extended-nexthop
 address-family ipv4 unicast
  neighbor fd7a:115c:a1e0::1 activate
  network 203.0.113.10/32
 address-family ipv6 unicast
  neighbor fd7a:115c:a1e0::1 activate
  network 2001:db8:f::10/128
C
  nsenter -t $p -n bash -c "$(declare -f t0 daemons); PATH=$PATH; F=$F; D=$D; ip link set lo up; ip link set ts up; ip a add fd7a:115c:a1e0::1$1/128 dev ts nodad; ip -6 rule add pref 5270 lookup 52; ip -6 r add fd7a:115c:a1e0::1/128 dev ts table 52; t0 fd7a:115c:a1e0::1$1; daemons w$1 $D/w$1.conf"; }
show() { echo "--- $1"; ip r show 203.0.113.10; ip -6 r show 2001:db8:f::10; ip nexthop show | grep -E 'group|t0'; }
buckets() { local id=$(ip r show 203.0.113.10 | grep -oE 'nhid [0-9]+' | cut -d' ' -f2); ip nexthop bucket show id $id 2>/dev/null | grep -oE 'index [0-9]+ .* nhid [0-9]+|nhid [0-9]+' | sort | uniq -c | sort -rn | head -${1:-6}; }
where() { for i in $(seq 40); do ip route get 203.0.113.10 from 192.0.2.7 iif br0 ipproto tcp sport $((40000 + i * 37)) dport 80 2>/dev/null | grep -oE 'fd7a:[0-9a-f:]+' | tail -c 2; done | tr -d '\n'; }
sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.br0.rp_filter=0; ip r add 192.0.2.0/24 dev br0
daemons e $D/entry.conf; worker 1; worker 2; sleep 5; show "two workers"
$F/bin/vtysh --config_dir $D/etc -N e -c 'show bgp ipv4 unicast 203.0.113.10/32' | head -12
a0=$(where); worker 3; sleep 5; show "a third joins"
a=$(where); echo "flows, 2 workers: $a0"; echo "flows, 3 workers: $a"; kill -9 $(cat /run/frr/w3/bgpd.pid) ; sleep 2; show "the third is gone"; b=$(where); echo "flows, 2 workers: $b"
echo "$a0 $a" | awk '{m=0; for(i=1;i<=length($1);i++){y=substr($2,i,1); if(y!=3 && y!=substr($1,i,1)) m++; if(y==3) n++} print "on the join: " n " of 40 went to the new worker, moved between the old ones: " m}'
echo "$a $b" | awk '{m=0;k=0; for(i=1;i<=length($1);i++){x=substr($1,i,1);y=substr($2,i,1); if(x!=3){k++; if(x!=y)m++}} print "flows of the workers that stayed: " k ", moved for nothing: " m}'
for f in /run/frr/*/*.pid $D/p*; do kill $(cat $f) 2>/dev/null; done; grep -hiE 'error|fail' $D/e.*.log | head
