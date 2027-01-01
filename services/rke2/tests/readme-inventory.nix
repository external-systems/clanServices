{
  instances = {
    # The clan's tailnet: the machines reach each other over it.
    tailnet = {
      module.name = "headscale";
      module.input = "self";
      roles.server.machines.alpha.settings = {
        serverUrl = "https://hs.example.org";
        baseDomain = "tail.example.org";
      };
      roles.client.machines.alpha = {};
    };
    # The machine's own network: the cluster asks which link is its uplink.
    wan = {
      module.name = "netif";
      module.input = "self";
      roles.default.machines.alpha.settings.links.wan = {
        interface = "eth0";
        static.ipv4 = ["192.0.2.2/24"];
        gateway.ipv4 = "192.0.2.1";
      };
    };
    kube = {
      module.name = "rke2";
      module.input = "self";
      roles.server = {
        settings.network.tailnet = "tailnet";
        machines.alpha.settings.clusterInit = true;
      };
    };
  };
}
