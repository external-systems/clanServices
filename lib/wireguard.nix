# The pieces every WireGuard link of this flake shares (edge,
# routed-fabric): its sysctl hardening and its clan vars generators.
let
  baseline = import ./sysctl-baseline.nix;
in {
  # The netif link hardening (N47) on a WireGuard link: no redirect, no
  # source route, no router advertisement.
  linkSysctl = {
    ipv4 = baseline.everyLink4;
    ipv6 = baseline.everyLink6 // {accept_ra = 0;};
  };

  # A WireGuard key pair: the private key is deployed, the public one is
  # read by the other end at evaluation.
  keyPairGenerator = pkgs: {
    files.privatekey = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = ["ifstate.service"];
    };
    files.publickey = {
      secret = false;
      deploy = false;
    };
    runtimeInputs = [pkgs.wireguard-tools];
    script = ''
      wg genkey > "$out"/privatekey
      wg pubkey < "$out"/privatekey > "$out"/publickey
    '';
  };

  # The shared secret of one link's two ends.
  pskGenerator = pkgs: {
    share = true;
    files.psk = {
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = ["ifstate.service"];
    };
    runtimeInputs = [pkgs.wireguard-tools];
    script = ''
      wg genpsk > "$out"/psk
    '';
  };
}
