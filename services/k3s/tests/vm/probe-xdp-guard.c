// Probe XDP (2026-12-07): a prototype of the border guard (DP-S6) in XDP
// on a border's uplink. A packet for an entry address whose source is an
// inside address is dropped before the kernel allocates an skb. Ranges are
// the edge suite's, fixed at compile time (a real one reads a map).
//
//   entries  203.0.113.16/28, 2001:db8:5::100/120
//   inside   10.0.0.0/8, 192.168.77.0/24 (v4); fd00::/8 (v6)
//
// counters[0] dropped, counters[1] passed (entry traffic), counters[2] other.
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/ipv6.h>

#define SEC(name) __attribute__((section(name), used))
#define __uint(name, val) int(*name)[val]
#define __type(name, val) typeof(val) *name

static long (*bpf_map_lookup_elem_)(void *map, const void *key) = (void *)1;

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, 3);
	__type(key, __u32);
	__type(value, __u64);
} counters SEC(".maps");

static __attribute__((always_inline)) int count(__u32 slot, int verdict)
{
	__u64 *value = (__u64 *)bpf_map_lookup_elem_(&counters, &slot);

	if (value)
		*value += 1;
	return verdict;
}

#define NET4(a, b, c, d) ((__u32)(((a) << 24) | ((b) << 16) | ((c) << 8) | (d)))

static __attribute__((always_inline)) int in4(__u32 be, __u32 net, int len)
{
	__u32 host = __builtin_bswap32(be);
	__u32 mask = len == 0 ? 0 : ~0U << (32 - len);

	return (host & mask) == (net & mask);
}

SEC("xdp")
int xdp_guard(struct xdp_md *ctx)
{
	void *data = (void *)(long)ctx->data;
	void *end = (void *)(long)ctx->data_end;
	struct ethhdr *eth = data;

	if ((void *)(eth + 1) > end)
		return XDP_PASS;

	if (eth->h_proto == __builtin_bswap16(ETH_P_IP)) {
		struct iphdr *ip = (void *)(eth + 1);

		if ((void *)(ip + 1) > end)
			return XDP_PASS;
		if (!in4(ip->daddr, NET4(203, 0, 113, 16), 28))
			return count(2, XDP_PASS);
		if (in4(ip->saddr, NET4(10, 0, 0, 0), 8) ||
		    in4(ip->saddr, NET4(192, 168, 77, 0), 24))
			return count(0, XDP_DROP);
		return count(1, XDP_PASS);
	}

	if (eth->h_proto == __builtin_bswap16(ETH_P_IPV6)) {
		struct ipv6hdr *ip6 = (void *)(eth + 1);
		const __u8 *d, *s;

		if ((void *)(ip6 + 1) > end)
			return XDP_PASS;
		d = ip6->daddr.s6_addr;
		s = ip6->saddr.s6_addr;
		// 2001:db8:5::100/120: the first 15 bytes
		if (!(d[0] == 0x20 && d[1] == 0x01 && d[2] == 0x0d && d[3] == 0xb8 &&
		      d[4] == 0x00 && d[5] == 0x05 && d[6] == 0 && d[7] == 0 &&
		      d[8] == 0 && d[9] == 0 && d[10] == 0 && d[11] == 0 &&
		      d[12] == 0 && d[13] == 0 && d[14] == 0x01))
			return count(2, XDP_PASS);
		if (s[0] == 0xfd)
			return count(0, XDP_DROP);
		return count(1, XDP_PASS);
	}

	return count(2, XDP_PASS);
}

char _license[] SEC("license") = "GPL";
