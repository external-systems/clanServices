# A service that asks something of the tailnet, as a cluster does
# (lib/tailnet-interface.nix): servers and workers, and one pod range.
_: {
  _class = "clan.service";
  manifest = {
    name = "cluster-stub";
    description = "Test stub: exports tags, grants and a route";
    readme = "Test stub.";
    exports.out = ["tailnet"];
  };
  exports = {};
  roles = let
    role = name: {
      description = "Machines tagged ${name}";
      interface = {};
      perInstance = {
        instanceName,
        mkExports,
        ...
      }: {
        exports = mkExports {
          tailnet = {
            tags = ["tag:${instanceName}-${name}"];
            grants = [
              {
                src = ["tag:${instanceName}-worker"];
                dst = ["tag:${instanceName}-server"];
                ip = ["tcp:6443"];
              }
            ];
            routes."10.42.0.0/16" = ["tag:${instanceName}-worker"];
          };
        };
        nixosModule = {};
      };
    };
  in {
    server = role "server";
    worker = role "worker";
  };
}
