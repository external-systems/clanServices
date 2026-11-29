# A gateway's health beacon address (specs/gateway.md G33): the RFC 7050
# address inside its own /96, `<pool6>::192.0.0.170`. The gateway turns a
# query to it into one for its beacon (a DNAT before the packet is routed
# into the translator), so an answer proves that the pool6 route to that
# gateway works. The services and the CLAT read it from here.
{lib}: pool6: (import ../kube-cluster/cidr.nix {inherit lib;}).addressAtV6 pool6 3221225642
