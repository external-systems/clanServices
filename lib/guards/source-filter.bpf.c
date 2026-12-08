// The source filter (specs/data-plane-contract.md DP-S1). A tcx program
// on the ingress of a link that carries outside senders. It drops a
// packet whose source address lies in the deny sets: the fabric pools,
// the pod CIDRs and the fabric origins. No outside sender may claim an
// inside address, and Cilium (which names a sender by its source
// address, ahead of netfilter) never sees such a packet.
//
// A link may have an allow set of its own: sources that are at home on
// that link (a router's fabric zone sends from its own origin there).
// It is looked up first, by the link's index.
//
// The destination guard (DP-K1, DP-F21): on every link the program is
// on, a packet to a guarded destination (a cluster's Service CIDRs)
// passes only from a guarded source (the fabric's `admin` leaves). It
// runs ahead of Cilium, so it judges the sender BEFORE Cilium answers a
// ClusterIP and, for a backend on another node, hides the sender behind
// its own address. A link marked inside (a fabric link) skips the
// source deny sets: its senders are inside by definition.
//
// A link may also admit only some destinations (DP-F26): on such a link
// a packet to any other destination is dropped and counted on the link.
// An edge tunnel carries outside sources to entry addresses only; Cilium
// would hand a packet to a pod's own address straight to the pod.
//
// No outside sender may claim one of this host's own addresses either
// (DP-S1): Cilium names such a source `host`, which a pod guard admits.
// On every link that is not inside, a source the kernel's FIB calls
// local (or broadcast, multicast, anycast) is dropped and counted per
// link. Dynamic: an address that DHCP gave a minute ago is covered, with
// no list built at eval. The unspecified address passes (DHCP discover,
// DAD).
//
// The address is read relative to the NETWORK header, so one program
// fits a link with an Ethernet header and a link without one (WireGuard).
// Each deny and each guarded destination entry counts its hits (DP-H2).
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_endian.h>

#define TCX_NEXT -1
#define TCX_DROP 2

struct key4 {
	__u32 prefixlen;
	__u32 addr;
};
struct key6 {
	__u32 prefixlen;
	__u8 addr[16];
};
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key4);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 4096);
} deny4 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key6);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 4096);
} deny6 SEC(".maps");

/* per link: the key starts with the link's index (always matched in
 * full), then the address */
struct linkkey4 {
	__u32 prefixlen;
	__u32 ifindex;
	__u32 addr;
};
struct linkkey6 {
	__u32 prefixlen;
	__u32 ifindex;
	__u8 addr[16];
};
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct linkkey4);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1024);
} allow4 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct linkkey6);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1024);
} allow6 SEC(".maps");

/* the destination guard: guarded destinations (counted) and the
 * sources that may reach them */
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key4);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1024);
} gdst4 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key6);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1024);
} gdst6 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key4);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 4096);
} gsrc4 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key6);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 4096);
} gsrc6 SEC(".maps");
/* the admitted destinations of a link (key: index, then address), and
 * the links that admit only those, by index (value: the drop count) */
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct linkkey4);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1024);
} admit4 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct linkkey6);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 1024);
} admit6 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__type(key, __u32);
	__type(value, __u64);
	__uint(max_entries, 1024);
} admitting SEC(".maps");
/* per link, by index: packets dropped for a source that is one of this
 * host's own addresses */
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__type(key, __u32);
	__type(value, __u64);
	__uint(max_entries, 1024);
} ownsrc SEC(".maps");
/* links whose senders are inside (no source deny), by index */
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__type(key, __u32);
	__type(value, __u64);
	__uint(max_entries, 1024);
} inside SEC(".maps");

/* The source as a destination. A full lookup (the rules, the local
 * table first) says NOT_FWDED for a local, broadcast, multicast or
 * anycast address, and also when no route exists at all. The main table
 * alone tells the two apart: a host's own address is in the local table
 * only, so there a route covers it (its subnet, a default route) or
 * nothing does. A source with no route at all passes, as before. A link
 * with forwarding off answers FWD_DISABLED: no judgement there (every
 * kube node and gateway forwards). */
static __always_inline int own_source(struct __sk_buff *skb, struct bpf_fib_lookup *fib)
{
	if (bpf_fib_lookup(skb, fib, sizeof(*fib), 0) != BPF_FIB_LKUP_RET_NOT_FWDED)
		return 0;
	return bpf_fib_lookup(skb, fib, sizeof(*fib), BPF_FIB_LOOKUP_DIRECT) != BPF_FIB_LKUP_RET_NOT_FWDED;
}

static __always_inline int count_own(__u32 ifindex)
{
	__u64 one = 1;
	__u64 *count = bpf_map_lookup_elem(&ownsrc, &ifindex);

	if (count)
		__sync_fetch_and_add(count, 1);
	else
		bpf_map_update_elem(&ownsrc, &ifindex, &one, BPF_NOEXIST);
	return TCX_DROP;
}

SEC("tcx/ingress")
int clan_src_filter(struct __sk_buff *skb)
{
	__u64 *hits;
	__u32 ifindex = skb->ifindex;

	if (skb->protocol == bpf_htons(ETH_P_IP)) {
		struct key4 key = {.prefixlen = 32};
		struct key4 dst = {.prefixlen = 32};
		struct linkkey4 own = {.prefixlen = 64, .ifindex = skb->ifindex};

		if (bpf_skb_load_bytes_relative(skb, __builtin_offsetof(struct iphdr, saddr), &key.addr, 4, BPF_HDR_START_NET) < 0)
			return TCX_NEXT;
		if (bpf_skb_load_bytes_relative(skb, __builtin_offsetof(struct iphdr, daddr), &dst.addr, 4, BPF_HDR_START_NET) < 0)
			return TCX_NEXT;
		hits = bpf_map_lookup_elem(&gdst4, &dst);
		if (hits && !bpf_map_lookup_elem(&gsrc4, &key)) {
			__sync_fetch_and_add(hits, 1);
			return TCX_DROP;
		}
		hits = bpf_map_lookup_elem(&admitting, &ifindex);
		if (hits) {
			own.addr = dst.addr;
			if (!bpf_map_lookup_elem(&admit4, &own)) {
				__sync_fetch_and_add(hits, 1);
				return TCX_DROP;
			}
		}
		if (bpf_map_lookup_elem(&inside, &ifindex))
			return TCX_NEXT;
		if (key.addr) {
			struct bpf_fib_lookup fib;

			/* every byte set: the verifier refuses a helper that
			 * reads unset stack (a union's tail) */
			__builtin_memset(&fib, 0, sizeof(fib));
			fib.family = 2;
			fib.ifindex = ifindex;
			fib.ipv4_dst = key.addr;
			if (own_source(skb, &fib))
				return count_own(ifindex);
		}
		own.addr = key.addr;
		if (bpf_map_lookup_elem(&allow4, &own))
			return TCX_NEXT;
		hits = bpf_map_lookup_elem(&deny4, &key);
	} else if (skb->protocol == bpf_htons(ETH_P_IPV6)) {
		struct key6 key = {.prefixlen = 128};
		struct key6 dst = {.prefixlen = 128};
		struct linkkey6 own = {.prefixlen = 160, .ifindex = skb->ifindex};

		if (bpf_skb_load_bytes_relative(skb, __builtin_offsetof(struct ipv6hdr, saddr), key.addr, 16, BPF_HDR_START_NET) < 0)
			return TCX_NEXT;
		if (bpf_skb_load_bytes_relative(skb, __builtin_offsetof(struct ipv6hdr, daddr), dst.addr, 16, BPF_HDR_START_NET) < 0)
			return TCX_NEXT;
		hits = bpf_map_lookup_elem(&gdst6, &dst);
		if (hits && !bpf_map_lookup_elem(&gsrc6, &key)) {
			__sync_fetch_and_add(hits, 1);
			return TCX_DROP;
		}
		hits = bpf_map_lookup_elem(&admitting, &ifindex);
		if (hits) {
			__builtin_memcpy(own.addr, dst.addr, 16);
			if (!bpf_map_lookup_elem(&admit6, &own)) {
				__sync_fetch_and_add(hits, 1);
				return TCX_DROP;
			}
		}
		if (bpf_map_lookup_elem(&inside, &ifindex))
			return TCX_NEXT;
		{
			struct bpf_fib_lookup fib;

			__builtin_memset(&fib, 0, sizeof(fib));
			fib.family = 10;
			fib.ifindex = ifindex;
			__builtin_memcpy(fib.ipv6_dst, key.addr, 16);
			if ((fib.ipv6_dst[0] | fib.ipv6_dst[1] | fib.ipv6_dst[2] | fib.ipv6_dst[3]) && own_source(skb, &fib))
				return count_own(ifindex);
		}
		__builtin_memcpy(own.addr, key.addr, 16);
		if (bpf_map_lookup_elem(&allow6, &own))
			return TCX_NEXT;
		hits = bpf_map_lookup_elem(&deny6, &key);
	} else {
		return TCX_NEXT;
	}
	if (!hits)
		return TCX_NEXT;
	__sync_fetch_and_add(hits, 1);
	return TCX_DROP;
}

char _license[] SEC("license") = "GPL";
