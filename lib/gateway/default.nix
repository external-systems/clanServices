# lib/gateway: the private implementation of the `router` service
# (specs/gateway.md G1). Not a clan service. The service sets
# `clanServices.gateway.router`; a VM suite may import this module
# directly.
{
  key = "clanServices:lib/gateway";
  imports = [
    ./router.nix
    # the forward table and the guard verifier
    ../guards
  ];
}
