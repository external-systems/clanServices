// Probe XDP (2026-12-07): the smallest XDP program. Attached in driver
// mode to each link kind to learn which kinds take native XDP.
#include <linux/bpf.h>

#define SEC(name) __attribute__((section(name), used))

SEC("xdp")
int xdp_pass(struct xdp_md *ctx)
{
	return XDP_PASS;
}

char _license[] SEC("license") = "GPL";
