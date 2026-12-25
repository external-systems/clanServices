# Who an `ingress` instance is to its cluster's API server
# (specs/ingress.md §6.3; D186, D192): one user per instance and one
# bearer token, a shared clan var. The entry machines and the cluster's
# servers both declare the generator, so it has one definition: this one.
{
  user = instance: "clan-ingress-${instance}";
  group = "clan-ingress";
  # what opens a pod, a namespace or a route to an instance
  label = instance: "clan.lol/ingress-${instance}";
  class = instance: "ingress-${instance}";
  # The routers of the entry machine's own sites start here, and no object
  # of a cluster may ask for as much.
  hostPriority = 1000000000;
  generatorName = instance: "ingress-${instance}-token";
  generator = {
    pkgs,
    instance,
  }: {
    "ingress-${instance}-token" = {
      share = true;
      files.token = {};
      runtimeInputs = [pkgs.coreutils pkgs.openssl];
      script = ''openssl rand -hex 32 | tr -d '\n' > "$out/token"'';
    };
  };
}
