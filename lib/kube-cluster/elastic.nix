# What the servers do for elastic workers (specs/tailnet-services.md §9):
# they make the user data of one machine, and delete the Node of one that
# is gone.
_: let
  inherit (import ../elastic {}) label;
in {
  mkServer = {
    pkgs,
    instanceName,
    namePrefix,
    nodeName,
    serverUnit,
    kubeconfigPath,
    distroPackage,
    distroName,
    nodeTimeout,
    caCrt,
    clientPem,
  }: let
    cleanUp = "${namePrefix}-elastic-cleanup";
  in {
    environment.systemPackages = [
      (pkgs.writeShellApplication {
        name = "${namePrefix}-user-data";
        runtimeInputs = [distroPackage pkgs.jq pkgs.coreutils];
        text = ''
          # The join key comes on stdin, from the Headscale server:
          #   headscale-<tailnet>-key <image> | ${namePrefix}-user-data
          if [ -t 0 ]; then
            echo "usage: headscale-<tailnet>-key <image> | ${namePrefix}-user-data > user-data.json" >&2
            exit 1
          fi
          umask 077
          key=$(tr -d '[:space:]')
          [ -n "$key" ] || { echo "no join key on stdin" >&2; exit 1; }
          export KUBECONFIG=${kubeconfigPath}
          token=$(${distroName} token create --ttl 1h --description "one elastic worker")
          # never an argument of a program: other users could read it
          KEY=$key TOKEN=$token jq -n --rawfile ca ${caCrt} --rawfile client ${clientPem} \
            '{clanElastic: 1, cluster: "${instanceName}", authKey: env.KEY, token: env.TOKEN, apiCa: $ca, apiClient: $client}'
        '';
      })
    ];

    systemd = {
      timers.${cleanUp} = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitInactiveSec = "1min";
          AccuracySec = "5s";
        };
      };
      services.${cleanUp} = {
        description = "Delete the Nodes of elastic workers that are gone (${instanceName})";
        after = [serverUnit];
        path = [pkgs.kubectl pkgs.jq];
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "2min";
        };
        # one server does it: the one that leads the controllers
        script = ''
          export KUBECONFIG=${kubeconfigPath}
          k() { kubectl --request-timeout=20s "$@"; }
          holder=$(k get lease -n kube-system kube-controller-manager -o jsonpath='{.spec.holderIdentity}') || exit 0
          case "$holder" in
            ${nodeName}_* | ${nodeName}) ;;
            *) exit 0 ;;
          esac
          k get nodes -l ${label}=true -o json | jq -r '.items[]
            | select(any(.status.conditions[]?; .type == "Ready" and .status != "True"
                and (now - (.lastTransitionTime | fromdate)) > ${toString nodeTimeout}))
            | .metadata.name' | while read -r node; do
            echo "gone for more than ${toString nodeTimeout} s: $node"
            k delete node "$node" --wait=false
          done
        '';
      };
    };
  };
}
