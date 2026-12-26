# A cold standby (D217, D225): an entry machine whose instance rests until
# something gives it the instance's addresses.
#
#   ingress-<instance>-serve      start: serve; stop: rest again
#   ingress-<instance>-redirects  the instance's nftables table
#
# At rest nothing of the instance runs and none of its rules is loaded:
# a redirect without a Traefik would refuse the machine's own requests to
# the instance's addresses, which another machine serves.
{
  lib,
  pkgs,
  unit,
  instance,
  # the addresses written in the settings, plain
  addresses,
  # the content of the table `unit`
  table,
  # what starts beside Traefik
  extra,
  # the machine's CrowdSec engine rests with its instances
  engine,
}: let
  # A unit starts at rest for reasons of its own: NixOS starts one whose
  # secret changed. The mark is gone after a reboot.
  mark = "/run/ingress-serve/${instance}";
  isV6 = lib.hasInfix ":";
  rules = pkgs.writeText "${unit}.nft" ''
    table inet ${unit}
    delete table inet ${unit}
    table inet ${unit} {
    ${table}
    }
  '';
  # On the loopback interface: replies need no address on the link, and a
  # packet that comes before Traefik runs is dropped here, not sent back
  # to the provider. `preferred_lft 0`: never the sender of the machine's
  # own traffic.
  add = a:
    if isV6 a
    then "ip -6 addr replace ${a}/128 dev lo nodad preferred_lft 0"
    else "ip addr replace ${a}/32 dev lo";
  remove = a:
    if isV6 a
    then "ip -6 addr del ${a}/128 dev lo 2>/dev/null || true"
    else "ip addr del ${a}/32 dev lo 2>/dev/null || true";
  resting = ["${unit}.service"] ++ extra;
  serve = ''
    mkdir -p /run/ingress-serve
    touch ${mark}
    ${lib.concatMapStringsSep "\n" add addresses}
  '';
in {
  inherit mark;
  # for every unit of the instance
  rests = {
    wantedBy = lib.mkForce ["${unit}-serve.service"];
    partOf = ["${unit}-serve.service"];
    unitConfig.ConditionPathExists = mark;
  };
  services = {
    "${unit}-serve" = {
      description = "This standby serves the ingress instance ${instance}";
      wants = lib.optional engine "ingress-crowdsec.service";
      before = resting ++ ["${unit}-redirects.service"] ++ lib.optional engine "ingress-crowdsec.service";
      path = [pkgs.iproute2];
      # a deploy does not interrupt a machine that serves
      reloadIfChanged = true;
      script = serve;
      reload = serve;
      postStop = ''
        rm -f ${mark}
        ${lib.concatMapStringsSep "\n" remove addresses}
        ${lib.optionalString engine ''
          # the engine is every instance's
          if [ -z "$(ls -A /run/ingress-serve)" ]; then
            ${pkgs.systemd}/bin/systemctl stop --no-block ingress-crowdsec.service
          fi
        ''}
      '';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
    };
    # After Traefik: a client's first packet is dropped until then, and
    # it tries again. A redirect to nobody would refuse it.
    "${unit}-redirects" = {
      description = "The redirects of the ingress instance ${instance}";
      wantedBy = ["${unit}-serve.service"];
      partOf = ["${unit}-serve.service"];
      after = ["nftables.service" "${unit}.service"];
      reloadIfChanged = true;
      unitConfig.ConditionPathExists = mark;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.nftables}/bin/nft -f ${rules}";
        ExecReload = "${pkgs.nftables}/bin/nft -f ${rules}";
        ExecStop = "${pkgs.nftables}/bin/nft delete table inet ${unit}";
      };
    };
  };
}
