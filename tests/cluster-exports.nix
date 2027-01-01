# An eval fixture: what a k3s or rke2 cluster exports about its pools, for
# the nix-unit tests of the services that read it (edge, floating-ip). It
# renders nothing. Every member of an instance exports the same facts.
{
  _class = "clan.service";
  manifest = {
    name = "cluster-exports";
    description = "Eval fixture: a cluster's exports";
    categories = ["System"];
    readme = "Eval fixture only.";
    exports.out = ["kube_cluster"];
  };
  roles.server = {
    description = "The fixture's server.";
    interface = {lib, ...}: {
      options.pools = lib.mkOption {
        type = lib.types.attrsOf lib.types.raw;
        default = {};
        description = "The exported pools.";
      };
    };
    perInstance = {
      instanceName,
      settings,
      mkExports,
      ...
    }: {
      exports = mkExports {
        kube_cluster = {
          name = instanceName;
          inherit (settings) pools;
        };
      };
      nixosModule = {};
    };
  };
}
