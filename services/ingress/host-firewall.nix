# What an entry machine's own firewall refuses beside the instances' rules
# (D228): ahead of NixOS's, so a port something else opened is shut too.
{
  lib,
  # null: SSH is left alone
  sshSources,
  sshPorts,
}: let
  isV6 = lib.hasInfix ":";
  set = list: "{ ${lib.concatMapStringsSep ", " toString list} }";
  private = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "198.18.0.0/15"
    "fc00::/7"
    "fe80::/10"
  ];
  named = name: list:
    lib.concatMapStringsSep "\n" ({
      family,
      v6,
    }: let
      found = builtins.filter (a: isV6 a == v6) list;
    in "set ${name}${family} { type ipv${family}_addr; flags interval; auto-merge; ${lib.optionalString (found != []) "elements = ${set found}; "}}") [
      {
        family = "4";
        v6 = false;
      }
      {
        family = "6";
        v6 = true;
      }
    ];
  ssh = sshSources != null && sshPorts != [];
in ''
  ${named "private" private}
  ${lib.optionalString ssh (named "admins" sshSources)}
  chain input {
    type filter hook input priority filter - 5; policy accept;
    iifname "lo" accept
    ip saddr @private4 accept
    ip6 saddr @private6 accept
    udp dport 5353 counter drop comment "mDNS"
    ${lib.optionalString ssh ''
    tcp dport ${set sshPorts} ct state new ip saddr != @admins4 counter drop comment "SSH"
    tcp dport ${set sshPorts} ct state new ip6 saddr != @admins6 counter drop comment "SSH"
  ''}
  }
''
