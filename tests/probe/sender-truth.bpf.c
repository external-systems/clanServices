// Throwaway probe (review part 2, sender-truth): drop packets whose
// source lies in a deny set, ahead of Cilium, as XDP or as a tcx program.
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_endian.h>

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
	__uint(max_entries, 256);
} deny4 SEC(".maps");
struct {
	__uint(type, BPF_MAP_TYPE_LPM_TRIE);
	__type(key, struct key6);
	__type(value, __u64);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__uint(max_entries, 256);
} deny6 SEC(".maps");

static __always_inline int forged(void *data, void *data_end)
{
	struct ethhdr *eth = data;
	__u64 *hits;

	if ((void *)(eth + 1) > data_end)
		return 0;
	if (eth->h_proto == bpf_htons(ETH_P_IP)) {
		struct iphdr *ip = (void *)(eth + 1);
		struct key4 key = {.prefixlen = 32};

		if ((void *)(ip + 1) > data_end)
			return 0;
		key.addr = ip->saddr;
		hits = bpf_map_lookup_elem(&deny4, &key);
	} else if (eth->h_proto == bpf_htons(ETH_P_IPV6)) {
		struct ipv6hdr *ip6 = (void *)(eth + 1);
		struct key6 key = {.prefixlen = 128};

		if ((void *)(ip6 + 1) > data_end)
			return 0;
		__builtin_memcpy(key.addr, &ip6->saddr, 16);
		hits = bpf_map_lookup_elem(&deny6, &key);
	} else {
		return 0;
	}
	if (!hits)
		return 0;
	__sync_fetch_and_add(hits, 1);
	return 1;
}

SEC("xdp")
int st_xdp(struct xdp_md *ctx)
{
	return forged((void *)(long)ctx->data, (void *)(long)ctx->data_end) ? XDP_DROP : XDP_PASS;
}

SEC("tcx/ingress")
int st_tcx(struct __sk_buff *skb)
{
	/* 2 = TC_ACT_SHOT, -1 = TCX_NEXT */
	return forged((void *)(long)skb->data, (void *)(long)skb->data_end) ? 2 : -1;
}

/* Round 5 (probe G9): the same filter for links without an Ethernet
 * header (WireGuard: the edge tunnels). It reads the source address
 * relative to the network header, so it fits layer-2 and layer-3 links. */
SEC("tcx/ingress")
int st_tcx_net(struct __sk_buff *skb)
{
	__u64 *hits;

	if (skb->protocol == bpf_htons(ETH_P_IP)) {
		struct key4 key = {.prefixlen = 32};

		if (bpf_skb_load_bytes_relative(skb, __builtin_offsetof(struct iphdr, saddr), &key.addr, 4, BPF_HDR_START_NET) < 0)
			return -1;
		hits = bpf_map_lookup_elem(&deny4, &key);
	} else if (skb->protocol == bpf_htons(ETH_P_IPV6)) {
		struct key6 key = {.prefixlen = 128};

		if (bpf_skb_load_bytes_relative(skb, __builtin_offsetof(struct ipv6hdr, saddr), key.addr, 16, BPF_HDR_START_NET) < 0)
			return -1;
		hits = bpf_map_lookup_elem(&deny6, &key);
	} else {
		return -1;
	}
	if (!hits)
		return -1;
	__sync_fetch_and_add(hits, 1);
	return 2;
}

char _license[] SEC("license") = "GPL";
