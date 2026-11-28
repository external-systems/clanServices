# fabric_origin (SPEC.md D77): networks a service on a member asks
# routed-fabric to carry as that member's own routes and sources. The
# router publishes the static networks of its zones with `fabric = true`
# (specs/gateway.md G32), so a zone's host keeps its own address across
# the fabric (Cilium on another node sees `world`, SPEC.md H21) and the
# router stops translating it. routed-fabric reads it per member from the
# inventory: only that member may originate the prefixes, exactly; every
# other member consumes them.
{lib, ...}: let
  t = lib.types;
in {
  options = {
    prefixes = lib.mkOption {
      type = t.listOf t.str;
      default = [];
      description = "Networks (CIDRs) this machine originates into the fabric as its own routes and sources. None may overlap the fabric's own addresses, a cluster's pod or Service CIDRs, or another member's fabric origin (asserted by routed-fabric).";
    };
  };
}
