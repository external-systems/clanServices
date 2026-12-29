# The export interfaces of the clan services here, by name. A clan that
# runs the services declares them all: flakeModules.default does, or
# without flake-parts:
#   clan.exportInterfaces = inputs.clanServices.lib.exportInterfaces;
# (`inputs.clanServices.clan.exportInterfaces` is the evaluated option,
# not a value a consumer can set.) A new interface gets its line here:
# `checks.nix-unit-export-interfaces` compares this list with what the
# services register.
{
  edge = ../services/edge/edge-interface.nix;
  fabric_origin = ../services/routed-fabric/fabric-origin-interface.nix;
  floating_ip = ../services/floating-ip/floating-ip-interface.nix;
  host_service = ./host-service-interface.nix;
  ingress = ../services/ingress/ingress-interface.nix;
  ingress_backend = ../services/ingress/ingress-backend-interface.nix;
  ingress_logs = ../services/ingress/ingress-logs-interface.nix;
  kube_cluster = ./kube-cluster/kube-cluster-interface.nix;
  netif = ../services/netif/netif-interface.nix;
  node_transport = ./node-transport-interface.nix;
  private_network = ./private-network-interface.nix;
  router = ../services/router/router-interface.nix;
  site_gateway = ./site-gateway-interface.nix;
  tailnet = ./tailnet-interface.nix;
}
