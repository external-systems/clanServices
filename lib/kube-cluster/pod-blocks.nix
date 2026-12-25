# The pod blocks a node of an `hcloud` site writes on its own Node
# object (specs/site.md §4.2, D148, D170). No allocator runs there: the
# blocks follow from the node's own addresses, so a node needs nothing
# but itself to know them and no other node changes when one joins.
#   IPv4  block number N of the cluster's IPv4 pod range, N the host
#         part of the node's private address in a node subnet of a /24
#         at most (its last octet). Two nodes with one host part would
#         hold one block: the site refuses them at evaluation.
#   IPv6  the /80 numbered 1 of the node's own routed /64. The /80
#         numbered 0 keeps the node's own addresses.
{lib}: let
  cidr = import ./cidr.nix {inherit lib;};
  podMask = import ./pod-mask.nix;
  # the addresses of one IPv4 block
  size = lib.foldl' (acc: _: acc * 2) 1 (lib.range 1 (32 - podMask.ipv4));
in rec {
  inherit (cidr) contains;

  # The host part of an IPv4 address in a /24: the block's number.
  number = ipv4: lib.mod (cidr.parse "${ipv4}/32").start size;

  # The /64 an address with its prefix length lies in, canonical.
  prefix6Of = address: "${cidr.v6Canonical (cidr.parse "${builtins.head (lib.splitString "/" address)}/64").start}/64";

  # The IPv6 pod block of a node: the /80 numbered 1 of its routed /64.
  block6 = prefix6: "${cidr.v6Canonical (lib.imap0 (i: g:
      if i == 4
      then 1
      else g)
    (cidr.parse prefix6).start)}/80";

  ofNode = {
    # the cluster's IPv4 pod range
    podRange4,
    # the node's private address, without a prefix length
    ipv4,
    # the node's routed /64
    prefix6,
  }: let
    range = cidr.parse podRange4;
    n = number ipv4;
    start = range.start + n * size;
  in {
    number = n;
    # the range holds block N whole
    fits = cidr.prefixOf podRange4 <= podMask.ipv4 && start + size - 1 <= range.end;
    ipv4 = "${cidr.v4ToString start}/${toString podMask.ipv4}";
    ipv6 = block6 prefix6;
  };
}
