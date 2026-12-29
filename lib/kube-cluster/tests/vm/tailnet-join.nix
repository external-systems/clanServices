# <distro>-tailnet-join: a cluster on the clan's tailnet
# (specs/tailnet-services.md §5, §8). No node address is written down:
# Headscale assigns them, and every node finds the others by tag.
#
#   head     Headscale
#   alpha    the server
#   beta     a worker
#   guest    on the same tailnet, no member of the cluster
{distro}: let
  kubeconfig = "/etc/rancher/${distro}/${distro}.yaml";
  certs = pkgs:
    pkgs.runCommand "tailnet-join-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out cert.pem -keyout key.pem -subj '/CN=head' \
        -addext "subjectAltName=DNS:head"
      mkdir -p $out
      cp key.pem cert.pem $out
    '';
  keyFile = "/var/lib/headscale-test/authkey";
  clusterSettings = {
    network.tailnet = "tailnet";
    cilium.id = 1;
  };
in {
  name = "${distro}-tailnet-join";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      meta.domain = "test.clan";
      machines = {
        head = {};
        alpha = {};
        beta = {};
        guest = {};
      };
      instances = {
        tailnet = {
          module.name = "headscale";
          module.input = "self";
          roles = {
            server.machines.head.settings = {
              serverUrl = "https://head";
              baseDomain = "tail.test";
              overrideLocalDns = false;
              tls = {
                mode = "files";
                certFile = "/etc/headscale-test/cert.pem";
                keyFile = "/etc/headscale-test/key.pem";
              };
            };
            client = {
              settings.authKeyFile = keyFile;
              machines = {
                alpha = {};
                beta = {};
                guest = {};
              };
            };
          };
        };
        ${distro} = {
          module.name = distro;
          module.input = "self";
          roles = {
            server = {
              settings = clusterSettings;
              machines.alpha.settings.clusterInit = true;
            };
            agent = {
              settings = clusterSettings;
              machines.beta = {};
            };
          };
        };
      };
    };
  };

  nodes = let
    trust = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.jq];
    };
    node = {pkgs, ...}: {
      imports = [trust];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 8192;
      };
      environment.systemPackages = [pkgs.kubectl];
    };
  in {
    head = {pkgs, ...}: {
      imports = [trust];
      environment.etc = {
        "headscale-test/cert.pem".source = "${certs pkgs}/cert.pem";
        "headscale-test/key.pem".source = "${certs pkgs}/key.pem";
      };
    };
    alpha = node;
    beta = node;
    guest = trust;
  };

  testScript = ''
    KUBECTL = "KUBECONFIG=${kubeconfig} kubectl"
    TABLE = "inet kube-${distro}-tailnet"

    start_all()

    def join(machine, key):
        machine.wait_for_unit("tailscaled.service")
        machine.succeed(f"mkdir -p /var/lib/headscale-test && printf %s '{key}' > ${keyFile} && sync")
        machine.succeed("systemctl restart --no-block tailscaled-autoconnect.service")
        machine.wait_until_succeeds("test \"$(tailscale ip | wc -l)\" = 2", timeout=120)
        return machine.succeed("tailscale ip").split()

    def opens(machine, address, port):
        host = f"[{address}]" if ":" in address else address
        return machine.execute(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{host.strip('[]')}/{port}'")[0] == 0

    head.wait_for_unit("headscale-tailnet-users.service")
    keys = {name: head.succeed(f"headscale-tailnet-key {name}").strip() for name in ["alpha", "beta"]}
    plain = head.succeed("headscale auth keys create tailnet --expiry 1h").strip()

    with subtest("the cluster comes up on addresses nobody wrote down"):
        verdict("KT01 the server does not start without its address", alpha.execute("systemctl is-active ${distro}.service")[1].strip() != "active", alpha.execute("systemctl is-active ${distro}.service")[1].strip())
        at = {"alpha": join(alpha, keys["alpha"]), "beta": join(beta, keys["beta"])}
        alpha.wait_for_unit("${distro}.service", timeout=600)
        beta.wait_for_unit("${distro}.service", timeout=600)
        alpha.wait_until_succeeds(f"{KUBECTL} wait --for=condition=Ready node/alpha node/beta --timeout=20s", timeout=900)
        for name in ["alpha", "beta"]:
            found = alpha.succeed(f"{KUBECTL} get node {name} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'").split()
            control(f"KT01 {name} is Ready with its tailnet addresses", sorted(found) == sorted(at[name]), f"{found}")

    with subtest("a machine of the tailnet that is no member"):
        at["guest"] = join(guest, plain)
        guest.wait_until_succeeds(f"tailscale ping -c 1 --timeout 3s {at['alpha'][0]} || tailscale status | grep -F {at['alpha'][0]}", timeout=60)
        for address in at["alpha"]:
            control(f"KT02 the worker reaches the API at {address}", opens(beta, address, 6443), "open")
            verdict(f"KT02 the guest does not reach the API at {address}", not opens(guest, address, 6443), "closed")
            verdict(f"KT02 the guest does not reach etcd at {address}", not opens(guest, address, 2379), "closed")
            verdict(f"KT02 the worker does not reach etcd at {address}", not opens(beta, address, 2379), "closed")
        for address in at["beta"]:
            control(f"KT02 the server reaches the kubelet at {address}", opens(alpha, address, 10250), "open")
            verdict(f"KT02 the guest does not reach the kubelet at {address}", not opens(guest, address, 10250), "closed")

    with subtest("a reload of the firewall"):
        beta.succeed("systemctl reload nftables.service")
        members = beta.succeed(f"nft list set {TABLE} members4")
        fact("KT03 the sets are full again", all(at[name][0] in members for name in ["alpha", "beta"]), members)
        fact("KT03 the server still reaches the kubelet", opens(alpha, at["beta"][0], 10250), "open")

    with subtest("the finder restarts"):
        before = beta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${distro}.service")
        beta.succeed("systemctl restart tailnet-peers.service")
        beta.sleep(5)
        after = beta.succeed("systemctl show -p ActiveEnterTimestampMonotonic ${distro}.service")
        fact("KT04 the cluster's unit keeps running", before == after, after.strip())

    hostile_finish()
    print("TAILNET_JOIN_OK")
  '';
}
