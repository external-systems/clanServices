# The per-machine half of netif (specs/netif.md N9, N16, N31–N33, N51):
# what runs beside IfState on a machine. netif's perMachine module fills
# `clanServices.netif.links` from every instance; this module renders
#
# - the bundle and `netif-apply`, the one transaction that
#   `ifstate.service` runs: apply, DHCP, DNS, check, roll back (N51);
# - one template dhcpcd unit, `netif-dhcpcd@<link>`, that reads its file
#   through /run/netif/active and never changes between generations;
# - `netif-dns.service`, the one writer of per-link DNS into resolved;
# - `netif-online.service`, which defines "online" for DHCP links.
#
# IfState stays the only writer of links, static addresses and routes.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.clanServices.netif;

  inherit (cfg) links;
  dhcpLinks = lib.filterAttrs (_: l: l.dhcp4 || l.dhcp6) links;
  dnsLinks = lib.attrNames links;
  onlineLinks = lib.filterAttrs (_: l: l.guardRole != "exempt" && (l.dhcp4 || l.dhcp6)) links;

  runtimeDir = "/run/netif-dns";
  # One file per delegating link: the delegated prefixes that the ISP
  # prefers, one per line, sorted (N16). Consumers watch it; it changes
  # only when that set does, and is absent while there is none.
  pdDir = "/run/netif/pd";
  path = lib.makeBinPath [
    pkgs.coreutils
    pkgs.systemd
    pkgs.iproute2
    pkgs.gnugrep
    pkgs.gnused
  ];

  # The bundle: everything netif applies for one generation, as one
  # store path (specs/netif.md N51; specs/design-netif.md §3.1). Its
  # path changes exactly when something netif applies changes.
  bundle = pkgs.linkFarm "netif-bundle" (
    [
      {
        name = "ifstate.yaml";
        path = config.environment.etc."ifstate/ifstate.yaml".source;
      }
      {
        name = "manifest.json";
        path = pkgs.writeText "netif-manifest.json" (builtins.toJSON cfg.guard.manifest);
      }
    ]
    # /etc/netif/dhcpcd/<link>.conf shows the same file for this generation
    ++ lib.mapAttrsToList (interface: _: {
      name = "dhcpcd/${interface}.conf";
      path = config.environment.etc."netif/dhcpcd/${interface}.conf".source;
    })
    dhcpLinks
    # the static DNS servers: a rollback puts them back with the links
    # (DP-N6); /etc/netif/dns/<link>.dns shows this generation's
    ++ lib.mapAttrsToList (interface: _: {
      name = "dns/${interface}.dns";
      path = config.environment.etc."netif/dns/${interface}.dns".source;
    }) (lib.filterAttrs (_: l: l.nameservers != []) links)
    ++ lib.optional (hotplug.interfaces != []) {
      name = "dhcpcd-hotplug.conf";
      path = hotplugConf;
    }
  );

  ifstateMode = config.clanServices.networking.mode.manager == "ifstate";
  systemctl = lib.getExe' pkgs.systemd "systemctl";

  # What belongs to the running generation and is not network state: it
  # never changes the bundle (specs/netif.md N51).
  ifstateSettings = config.networking.ifstate.settings;
  runtimeFacts = {
    mode = config.clanServices.networking.mode.name;
    inherit (cfg.guard) timeout replaces;
    preApply = ["${raMetric}"] ++ lib.optional (cfg.guestBridges != {}) "${guestPortsBefore}";
    dnsApply = "${dnsApply}";
    guestCheck =
      if cfg.guestBridges != {}
      then "${guestPortsAfter}"
      else null;
    # A link that exists before systemd-sysctl runs and that nobody
    # declares keeps the kernel's accept_ra = 1: `default` cannot reach
    # it. The transaction turns it off before each apply. Skipped: the
    # links of the IfState configuration (IfState writes their keys)
    # and every registry owner's links (iwd, Tailscale, a dock).
    raOff = {
      declared = builtins.attrNames (ifstateSettings.interfaces or {});
      keep = builtins.filter (regex: !(lib.hasPrefix "!include" regex)) (ifstateSettings.parameters.ignore.ifname or []);
    };
  };
  runtime = pkgs.writeText "netif-runtime.json" (builtins.toJSON cfg.runtime);
  applyPython = pkgs.writers.writePython3Bin "netif-apply" {
    libraries = [pkgs.python3Packages.pyyaml];
    flakeIgnore = ["E501"];
  } (builtins.readFile ./apply.py);
  apply = pkgs.writeShellScript "netif-apply" ''
    export PATH=${
      lib.makeBinPath [
        config.networking.ifstate.package
        pkgs.coreutils
        pkgs.iproute2
        pkgs.iputils
        pkgs.ndisc6
        pkgs.systemd
        # ifstatecli mounts a namespace's /run/netns entry
        pkgs.util-linux
      ]
    }:/run/wrappers/bin
    exec ${lib.getExe applyPython} "$@"
  '';
  # RA defaults get netif's metric too (N18). IfState's schema has no key
  # for this sysctl, so it is written before each apply, while a new
  # link is still down; links IfState creates take the 'default' value.
  raMetric = pkgs.writeShellScript "netif-ra-metric" ''
    for f in /proc/sys/net/ipv6/conf/*/ra_defrtr_metric; do${
      lib.optionalString (hotplugPrefixes != []) ''

        # a hot-plugged link keeps the metric its own unit wrote (N12)
        n=''${f%/ra_defrtr_metric}
        case "''${n##*/}" in
          ${lib.concatMapStringsSep "|" (prefix: "${prefix}*") hotplugPrefixes}) continue ;;
        esac''
    }
      [ -w "$f" ] && echo ${toString cfg.routeMetric} > "$f"
    done
    exit 0
  '';
  # A clean slate after every stop, crash or not: a dhcpcd that found
  # its address already on the link does not remove it on exit. IPv4
  # only; IPv6 "dynamic" addresses include the kernel's own SLAAC ones.
  dhcpcdCleanup = pkgs.writeShellScript "netif-dhcpcd-cleanup" ''
    export PATH=${path}
    [ -n "$1" ] || exit 0
    ip -4 addr flush dev "$1" dynamic 2>/dev/null || true
    rm -f "${runtimeDir}/$1".dhcp4.* "${runtimeDir}/$1".dhcp6.*
    ${dnsApply} "$1"
  '';

  # A stable 28-bit identity association id per link (N33): it does not
  # change when the link's MAC address does.
  iaidOf = l: toString (lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" "${l.instance}/${l.logical}")));

  # The idempotent DNS writer (N9). For each link: static servers joined
  # with the lease files; set them in resolved when the link has carrier,
  # revert the link otherwise.
  dnsApply = pkgs.writeShellScript "netif-dns-apply" ''
    export PATH=${path}
    # lease values are untrusted: no globbing of what a server sent
    set -f
    declared=" ${lib.concatStringsSep " " dnsLinks} "
    # The static servers come from the ACTIVE bundle, never from /etc
    # (DP-N6): after a rollback the links are the last good network's,
    # and so are their servers.
    static=/run/netif/active/dns
    rolled=""
    set +f
    for f in "$static"/*.dns; do
      [ -e "$f" ] || continue
      f=''${f##*/}
      rolled="$rolled ''${f%.dns}"
    done
    set -f
    # Does a declared link have carrier and DNS? Then a hot-plugged
    # link's DNS is no default route for names (N50, I11).
    declared_dns=no
    for l in ${lib.escapeShellArgs dnsLinks}; do
      if [ "$(cat "/sys/class/net/$l/carrier" 2>/dev/null)" = 1 ] \
        && [ -n "$(cat "$static/$l.dns" "${runtimeDir}/$l.dhcp4.dns" "${runtimeDir}/$l.dhcp6.dns" 2>/dev/null)" ]; then
        declared_dns=yes
      fi
    done
    # every present hot-plugged link is judged again on every run
    hotplugged=""
    ${lib.optionalString (hotplugPrefixes != []) ''
      set +f
      for p in /sys/class/net/*; do
        case "''${p##*/}" in
          ${lib.concatMapStringsSep "|" (prefix: "${prefix}*") hotplugPrefixes}) hotplugged="$hotplugged ''${p##*/}" ;;
        esac
      done
      set -f
    ''}
    # shellcheck disable=SC2086
    for l in ''${*:-${lib.escapeShellArgs dnsLinks} $rolled} $hotplugged; do
      [ -e "/sys/class/net/$l" ] || continue
      dns="$(cat "$static/$l.dns" "${runtimeDir}/$l.dhcp4.dns" "${runtimeDir}/$l.dhcp6.dns" 2>/dev/null | tr '\n' ' ')"
      dom="$(cat "${runtimeDir}/$l.dhcp4.domain" "${runtimeDir}/$l.dhcp6.domain" 2>/dev/null | tr '\n' ' ')"
      if [ "$(cat "/sys/class/net/$l/carrier" 2>/dev/null)" = 1 ] && [ -n "''${dns// }" ]; then
        # shellcheck disable=SC2086
        resolvectl dns "$l" $dns || true
        # explicit, never resolved's guess
        case "$declared" in
          *" $l "*) resolvectl default-route "$l" yes || true ;;
          *)
            if [ "$declared_dns" = yes ]; then
              resolvectl default-route "$l" no || true
            else
              resolvectl default-route "$l" yes || true
            fi ;;
        esac
        if [ -n "''${dom// }" ]; then
          # shellcheck disable=SC2086
          resolvectl domain "$l" $dom || true
        fi
      else
        resolvectl revert "$l" 2>/dev/null || true
      fi
    done
    exit 0
  '';

  linkPattern = lib.concatMapStringsSep "|" (l: "*\" ${l}:\"*|*\" ${l}@\"*") dnsLinks;
  # A carrier change of a declared link also moves the DNS default of the
  # hot-plugged links: with hot-plug prefixes every link event re-runs
  # the writer (N50).
  watchPattern =
    if hotplugPrefixes != []
    then "*"
    else linkPattern;
  dnsWatch = pkgs.writeShellScript "netif-dns-watch" ''
    export PATH=${path}
    ${dnsApply}
    ip -o monitor link | while read -r line; do
      case "$line" in
        ${watchPattern}) ${dnsApply} ;;
      esac
    done
    # `ip monitor` ended: fail, so systemd restarts the watcher.
    exit 1
  '';

  # dhcpcd's `script` (N16). Setting it replaces dhcpcd-run-hooks, so no
  # stock hook runs. It hands the lease's DNS to the writer above.
  dhcpcdScript = pkgs.writeShellScript "netif-dhcpcd-exit" ''
    export PATH=${path}
    # lease values are untrusted: no globbing of what a server sent
    set -f
    d=${runtimeDir}
    # What a lease may route (DP-N7, DP-N8). `table`: the link's own
    # routing table (a second WAN). `subnet`: the link keeps the lease's
    # on-link subnet route (`dhcp.subnetRoute`). A hot-plugged link has
    # neither.
    table=""
    subnet=no
    # shellcheck disable=SC2154
    case "$interface" in
      ${lib.concatStrings (
      lib.mapAttrsToList (interface: l: ''
        ${interface}) table="${toString l.policyTable}"; subnet=${
          if l.subnetRoute
          then "yes"
          else "no"
        } ;;
      '')
      dhcpLinks
    )}*) ;;
    esac
    # shellcheck disable=SC2154,SC2086
    case "$reason" in
      BOUND|RENEW|REBIND|REBOOT)
        # The mask is the server's word: a /8 would pull every address
        # in it onto this link. Keep the address, keep host routes to the
        # server and the routers that are on this link, drop the subnet
        # route (DP-N7). Asked before the subnet route goes: a server
        # behind a relay is not on the link and gets no host route.
        if [ "$subnet" = no ] && [ -n "$new_ip_address" ] && [ -n "$new_subnet_cidr" ] && [ "$new_subnet_cidr" != 32 ]; then
          for host in $new_dhcp_server_identifier $new_routers; do
            case "$(ip -4 route get "$host" oif "$interface" 2>/dev/null)" in
              *" via "*) ;;
              *" dev $interface "*) ip -4 route replace "$host/32" dev "$interface" proto dhcp scope link src "$new_ip_address" || true ;;
            esac
          done
          ip -4 route del "$new_network_number/$new_subnet_cidr" dev "$interface" 2>/dev/null || true
        fi
        # A link with its own table and no main default (`nogateway`):
        # the lease's router is that table's default (DP-N8, N21).
        if [ -n "$table" ]; then
          for router in $new_routers; do
            ip -4 route replace default via "$router" dev "$interface" table "$table" proto dhcp onlink && break
          done
        fi ;;
      EXPIRE|NAK|RELEASE|STOP|NOCARRIER|STOPPED)
        if [ -n "$table" ]; then
          ip -4 route flush table "$table" dev "$interface" proto dhcp 2>/dev/null || true
        fi ;;
    esac
    # shellcheck disable=SC2154,SC2086
    case "$reason" in
      BOUND|RENEW|REBIND|REBOOT|INFORM)
        printf '%s\n' $new_domain_name_servers > "$d/$interface.dhcp4.dns"
        printf '%s\n' $new_domain_name $new_domain_search > "$d/$interface.dhcp4.domain" ;;
      EXPIRE|NAK|RELEASE|STOP|NOCARRIER|STOPPED)
        rm -f "$d/$interface.dhcp4.dns" "$d/$interface.dhcp4.domain" ;;&
      BOUND6|RENEW6|REBIND6|REBOOT6|INFORM6)
        printf '%s\n' $new_dhcp6_name_servers > "$d/$interface.dhcp6.dns"
        printf '%s\n' $new_dhcp6_domain_search > "$d/$interface.dhcp6.domain" ;;
      EXPIRE6|RELEASE6|STOP6|NOCARRIER|STOPPED)
        rm -f "$d/$interface.dhcp6.dns" "$d/$interface.dhcp6.domain" ;;
    esac
    # The delegated prefixes as a runtime file (N16): the prefixes of the
    # last reply that the ISP still prefers, one per line, sorted. A
    # prefix with a preferred lifetime of 0 is on its way out (an ISP
    # that renumbers sends the old prefix that way beside the new one)
    # and is not listed. Written only when the content changes, by a
    # rename, so a path unit fires once per change. Three states: no
    # file is "no delegation in this boot yet"; an empty file is "the
    # delegation of this boot is lost" (a reply left no such prefix, or
    # the lease expired); lines are the delegation. Never removed. A stop
    # or a restart of dhcpcd leaves it: that is not a prefix change.
    # shellcheck disable=SC2154
    case "$reason" in
      BOUND6|RENEW6|REBIND6|REBOOT6|EXPIRE6)
        tmp="${pdDir}/.$interface.tmp"
        if [ "$reason" = EXPIRE6 ]; then
          : > "$tmp"
        else
          for name in $(env | sed -n 's/^\(new_dhcp6_ia_pd[0-9]*_prefix[0-9]*\)=.*/\1/p'); do
            eval "prefix=\$$name; length=\$''${name}_length; preferred=\$''${name}_pltime; valid=\$''${name}_vltime"
            if [ -n "$prefix" ] && [ -n "$length" ] && [ "$preferred" != 0 ] && [ "$valid" != 0 ]; then
              echo "$prefix/$length"
            fi
          done | LC_ALL=C sort -u > "$tmp"
        fi
        if [ ! -s "$tmp" ] && [ ! -e "${pdDir}/$interface" ]; then
          # no delegation in this boot yet (or a link without one): absent
          rm -f "$tmp"
        elif [ -e "${pdDir}/$interface" ] && [ "$(cat "$tmp")" = "$(cat "${pdDir}/$interface")" ]; then
          rm -f "$tmp"
        else
          mv "$tmp" "${pdDir}/$interface"
        fi ;;
    esac
    # shellcheck disable=SC2154
    ${dnsApply} "$interface"
  '';

  dhcpcdConf = interface: l: let
    iaid = iaidOf l;
    pd = l.prefixDelegation;
  in
    pkgs.writeText "netif-dhcpcd-${interface}.conf" (
      lib.concatLines (
        [
          "# netif/${l.instance} link '${l.logical}' (specs/netif.md N16)"
          "duid"
          "hostname"
          "require dhcp_server_identifier"
          # A lease sets a closed list (N50). `nooption` drops an option
          # the server sends unasked too; the MTU is the link's own.
          "nooption interface_mtu"
          # IfState owns router advertisements; dhcpcd never reads one.
          "noipv6rs"
          "noipv4ll"
          "metric ${toString cfg.routeMetric}"
          "backoff_cutoff ${toString cfg.dhcpBackoffCutoff}"
          "script ${dhcpcdScript}"
        ]
        ++ (
          if l.dhcpDns
          then [
            "option domain_name_servers, domain_name, domain_search"
            "option dhcp6_name_servers, dhcp6_domain_search"
          ]
          else [
            "nooption domain_name_servers, domain_name, domain_search"
            "nooption dhcp6_name_servers, dhcp6_domain_search"
          ]
        )
        ++ (
          if l.classlessRoutes
          then ["option classless_static_routes"]
          else ["nooption static_routes, classless_static_routes, ms_classless_static_routes"]
        )
        # Keep the lease, drop the router (N21).
        ++ lib.optional (!l.default4) "nogateway"
        ++ lib.optional (!l.dhcp6) "ipv4only"
        ++ lib.optional (!l.dhcp4) "ipv6only"
        ++ [
          "interface ${interface}"
          "iaid ${iaid}"
        ]
        ++ lib.optional l.dhcp6 "ia_na ${iaid}"
        ++ lib.optional pd.enable (
          "ia_pd ${iaid}/::/${toString pd.hint}"
          + lib.concatMapStrings (a: " ${a.interface}/${toString a.subnet}/${toString a.length}") pd.assign
        )
      )
    );

  # dhcpcd sets addresses, routes and per-link sysctls and opens raw and
  # packet sockets. Nothing else.
  dhcpcdSandbox = {
    CapabilityBoundingSet = [
      "CAP_NET_ADMIN"
      "CAP_NET_RAW"
      "CAP_NET_BIND_SERVICE"
      "CAP_CHOWN"
    ];
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ReadWritePaths = [
      "/run/dhcpcd"
      "/var/lib/dhcpcd"
      runtimeDir
      pdDir
    ];
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
      "AF_NETLINK"
      "AF_PACKET"
    ];
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = ["@system-service"];
  };
  dhcpcdDirs = [
    "d ${runtimeDir} 0755 root root -"
    "d /run/netif 0755 root root -"
    "d ${pdDir} 0755 root root -"
    "d /run/dhcpcd 0755 root root -"
    "d /var/lib/dhcpcd 0755 root root -"
  ];

  # Hot-plugged wired links (N12): a dock or a USB adapter that is not
  # there when IfState runs. One config for all of them.
  inherit (cfg) hotplug;
  hotplugMetric = cfg.routeMetric + 100;
  hotplugConf = pkgs.writeText "netif-dhcpcd-hotplug.conf" (
    lib.concatLines [
      "# netif hot-plugged wired links (specs/netif.md N12, N50)"
      "duid"
      # no hostname sent to a stranger's server; its DNS (judged by the
      # writer), never its routes or MTU
      "option domain_name_servers, domain_name, domain_search"
      "nooption static_routes, classless_static_routes, ms_classless_static_routes"
      "nooption interface_mtu"
      "require dhcp_server_identifier"
      # the kernel reads router advertisements on these links
      "noipv6rs"
      "noipv4ll"
      "ipv4only"
      "metric ${toString hotplugMetric}"
      "backoff_cutoff ${toString cfg.dhcpBackoffCutoff}"
      "script ${dhcpcdScript}"
    ]
  );
  hotplugPrefixes = map (lib.removePrefix "^") hotplug.interfaces;
  hotplugBadPatterns =
    builtins.filter (
      regex: !(lib.hasPrefix "^" regex && builtins.match "[A-Za-z0-9_.-]+" (lib.removePrefix "^" regex) != null)
    )
    hotplug.interfaces;
  hotplugUp = pkgs.writeShellScript "netif-hotplug-up" ''
    export PATH=${path}
    # an advertised IPv6 default sits where the DHCPv4 one does (N18)
    echo ${toString hotplugMetric} > "/proc/sys/net/ipv6/conf/$1/ra_defrtr_metric"
    # A hot-plug link takes router advertisements (N48): `default` has
    # them off, so turn on what a dock needs before the link is up. The
    # route-information, MTU and hop-limit keys stay as `default` set them.
    # A machine that forwards IPv6 only accepts advertisements with 2.
    if [ "$(cat /proc/sys/net/ipv6/conf/all/forwarding)" = 1 ]; then
      echo 2 > "/proc/sys/net/ipv6/conf/$1/accept_ra"
    else
      echo 1 > "/proc/sys/net/ipv6/conf/$1/accept_ra"
    fi
    for key in autoconf accept_ra_pinfo accept_ra_defrtr; do
      echo 1 > "/proc/sys/net/ipv6/conf/$1/$key"
    done
    ip link set dev "$1" up
  '';
  hotplugCleanup = pkgs.writeShellScript "netif-hotplug-cleanup" ''
    export PATH=${path}
    ip -4 addr flush dev "$1" dynamic 2>/dev/null || true
    rm -f "${runtimeDir}/$1".dhcp4.* "${runtimeDir}/$1".dhcp6.*
    resolvectl revert "$1" 2>/dev/null || true
  '';

  # Guest ports (N23, N37). IfState's cleanup knows interface names
  # only, never a port's bridge. So before every apply netif lists the
  # ports of each guest-ports bridge, drops the members it declares
  # itself, and writes one regex naming the rest. IfState reads it
  # through an `!include` in `parameters.ignore.ifname`. After the apply
  # every listed port must still be on its bridge.
  guestPortsFile = "/run/netif/guest-ports.yaml";
  guestPortsList = "/run/netif/guest-ports.list";
  guestPortsBefore = pkgs.writeShellScript "netif-guest-ports" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnused
      ]
    }
    mkdir -p /run/netif
    : > ${guestPortsList}.new
    names=""
    ${lib.concatStrings (
      lib.mapAttrsToList (bridge: members: ''
        for p in /sys/class/net/${lib.escapeShellArg bridge}/brif/*; do
          [ -e "$p" ] || continue
          n=$(basename "$p")
          case " ${lib.concatStringsSep " " members} " in *" $n "*) continue ;; esac
          echo "$n ${bridge}" >> ${guestPortsList}.new
          # any kernel name: escape the regex, then the YAML string (N-A12)
          names="$names|$(printf '%s' "$n" | sed -e 's/[][\\.^$*+?(){}|]/\\&/g' -e 's/[\\"]/\\&/g')"
        done
      '')
      cfg.guestBridges
    )}
    if [ -n "$names" ]; then
      printf '"^(%s)$"\n' "''${names#|}" > ${guestPortsFile}.new
    else
      # no guest port: a regex that matches no name
      printf '"^$"\n' > ${guestPortsFile}.new
    fi
    mv ${guestPortsFile}.new ${guestPortsFile}
    mv ${guestPortsList}.new ${guestPortsList}
  '';
  guestPortsAfter = pkgs.writeShellScript "netif-guest-ports-check" ''
    export PATH=${lib.makeBinPath [pkgs.coreutils]}
    lost=""
    while read -r port bridge; do
      [ -n "$port" ] || continue
      if [ "$(basename "$(readlink "/sys/class/net/$port/master" 2>/dev/null)" 2>/dev/null)" != "$bridge" ]; then
        lost="$lost $port($bridge)"
      fi
    done < ${guestPortsList}
    if [ -n "$lost" ]; then
      echo "netif: guest ports that were on a guest-ports bridge before the apply are gone or detached:$lost. If no guest stopped during the apply, IfState removed them: check 'bridge.guestPorts' and the ownership registry (specs/netif.md N37)" >&2
      exit 1
    fi
  '';

  # "Online" for DHCP links (N32): wait for an address of each family the
  # link asks for, then give up with a warning so a pulled cable never
  # blocks a boot.
  onlineChecks = lib.concatLists (
    lib.mapAttrsToList (
      interface: l:
        lib.optional l.dhcp4 "has -4 ${lib.escapeShellArg interface} || return 1"
        ++ lib.optional l.dhcp6 "has -6 ${lib.escapeShellArg interface} || return 1"
    )
    onlineLinks
  );
  onlineWait = pkgs.writeShellScript "netif-online-wait" ''
    export PATH=${path}
    has() { [ -n "$(ip -o "$1" addr show dev "$2" scope global 2>/dev/null)" ]; }
    ready() {
      ${lib.concatStringsSep "\n  " onlineChecks}
      return 0
    }
    deadline=$(( $(date +%s) + ${toString cfg.onlineTimeout} ))
    until ready; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "netif: no DHCP address on a link the machine waits for after ${toString cfg.onlineTimeout}s; continuing (links: ${lib.concatStringsSep " " (lib.attrNames onlineLinks)})" >&2
        exit 0
      fi
      sleep 0.5
    done
  '';
in {
  options.clanServices.networking.links = mkOption {
    readOnly = true;
    description = ''
      Every netif link of this machine by instance and logical name,
      with its resolved interface name, its zone label and its kind
      (specs/netif.md N10). Read-only: modules reference a link here
      and never the inventory.
    '';
    type = types.attrsOf (
      types.attrsOf (
        types.submodule {
          options = {
            interface = mkOption {type = types.str;};
            zone = mkOption {type = types.nullOr types.str;};
            kind = mkOption {type = types.str;};
          };
        }
      )
    );
  };

  options.clanServices.netif = {
    transaction = mkOption {
      internal = true;
      readOnly = true;
      type = types.bool;
      default = ifstateMode && (links != {} || hotplug.interfaces != []);
      defaultText = lib.literalMD "true in an IfState mode with netif links or hot-plug prefixes";
      description = "Whether netif-apply runs as ifstate.service on this machine (specs/netif.md N51).";
    };
    runtime = mkOption {
      internal = true;
      readOnly = true;
      type = types.attrs;
      default = runtimeFacts;
      defaultText = lib.literalMD "this generation's runtime facts";
      description = "What netif-apply gets besides the bundle: the mode, the timeout, the override, the hooks (specs/netif.md N51). Not network state, so never part of the bundle.";
    };
    applyCommand = mkOption {
      internal = true;
      readOnly = true;
      type = types.str;
      default = "${apply} --runtime ${runtime}";
      defaultText = lib.literalMD "netif-apply with this generation's runtime file";
      description = "netif-apply with this generation's runtime file (specs/netif.md N51).";
    };
    bundle = mkOption {
      internal = true;
      readOnly = true;
      type = types.package;
      default = bundle;
      defaultText = lib.literalMD "the bundle of this generation";
      description = "Everything netif applies for this generation, as one store path: the IfState YAML, the dhcpcd files and the guard's manifest (specs/netif.md N51).";
    };
    links = mkOption {
      default = {};
      description = "Every netif link of this machine, keyed by interface name, with its resolved facts (addresses, zone, DHCP modes, the delegation's assignments). Set by netif's perMachine module. Other services on the machine read it and never set it: the `router` service takes each zone's addresses and subnet id from here (specs/netif.md N10, specs/gateway.md §16.3).";
      type = types.attrsOf (
        types.submodule {
          options = {
            instance = mkOption {type = types.str;};
            logical = mkOption {type = types.str;};
            dhcp4 = mkOption {type = types.bool;};
            dhcp6 = mkOption {type = types.bool;};
            nameservers = mkOption {type = types.listOf types.str;};
            guardRole = mkOption {type = types.enum ["required" "watched" "exempt"];};
            default4 = mkOption {type = types.bool;};
            kind = mkOption {type = types.str;};
            zone = mkOption {type = types.nullOr types.str;};
            gateway4 = mkOption {type = types.nullOr types.str;};
            gateway6 = mkOption {type = types.nullOr types.str;};
            default6 = mkOption {type = types.bool;};
            ra = mkOption {type = types.bool;};
            classlessRoutes = mkOption {type = types.bool;};
            subnetRoute = mkOption {type = types.bool;};
            dhcpDns = mkOption {type = types.bool;};
            static4 = mkOption {type = types.listOf types.str;};
            static6 = mkOption {type = types.listOf types.str;};
            defaultSource4 = mkOption {type = types.nullOr (types.enum ["static" "dhcp"]);};
            defaultSource6 = mkOption {type = types.nullOr (types.enum ["static" "ra"]);};
            onLink = mkOption {type = types.bool;};
            policyTable = mkOption {type = types.nullOr types.int;};
            mtu = mkOption {type = types.nullOr types.int;};
            addresses = mkOption {type = types.listOf types.str;};
            matchMac = mkOption {type = types.nullOr types.str;};
            routes = mkOption {type = types.listOf types.attrs;};
            prefixDelegation = {
              enable = mkOption {type = types.bool;};
              hint = mkOption {type = types.int;};
              assign = mkOption {
                type = types.listOf (
                  types.submodule {
                    options = {
                      interface = mkOption {type = types.str;};
                      subnet = mkOption {type = types.int;};
                      length = mkOption {type = types.int;};
                    };
                  }
                );
              };
            };
          };
        }
      );
    };
    zones = mkOption {
      readOnly = true;
      description = ''
        The seam for router and gateway modules (specs/netif.md N10):
        zone name to the interface names of the netif links that carry
        it, sorted. A module writes
        'config.clanServices.netif.zones.wan' and never an interface
        name.
      '';
      type = types.attrsOf (types.listOf types.str);
    };
    otherModeInterfaces = mkOption {
      internal = true;
      default = [];
      description = "Physical NICs that netif declares for other modes of this machine only. Set by netif's perMachine module.";
      type = types.listOf types.str;
    };
    guestBridges = mkOption {
      internal = true;
      default = {};
      description = "Guest-ports bridges of this machine: interface name to the member interfaces netif declares. Set by netif's perMachine module.";
      type = types.attrsOf (types.listOf types.str);
    };
    routeMetric = mkOption {
      type = types.ints.positive;
      default = 100;
      description = "Metric of every default route netif installs or lets dhcpcd install (specs/netif.md N18).";
    };
    dhcpBackoffCutoff = mkOption {
      type = types.ints.between 1 64;
      default = 16;
      description = "Longest wait in seconds between two DHCPv4 tries (dhcpcd 'backoff_cutoff', specs/netif.md N34).";
    };
    hotplug.interfaces = mkOption {
      type = types.listOf types.str;
      default = [];
      example = [
        "^enx"
        "^enp0s20f0u"
      ];
      description = ''
        Name prefixes ('^prefix') of wired links that come and go, such
        as a USB-C dock. In an IfState mode IfState leaves them alone and
        netif runs a DHCP client on each while it is plugged in. Their
        default routes sit behind netif's own links and ahead of Wi-Fi
        (metric 'routeMetric' + 100). A NetworkManager mode needs
        nothing: NetworkManager does this itself (specs/netif.md N12).
      '';
    };
    onlineTimeout = mkOption {
      type = types.ints.positive;
      default = 30;
      description = ''
        Seconds 'network-online.target' waits for a DHCP address on the
        links that are required for online. After that the machine counts
        as online and logs a warning (specs/netif.md N32).
      '';
    };
  };

  config = lib.mkMerge [
    {
      clanServices = {
        netif.zones = lib.mapAttrs (_: lib.sort builtins.lessThan) (
          lib.groupBy' (acc: entry: acc ++ [entry.interface]) [] (entry: entry.zone) (
            lib.mapAttrsToList (interface: l: {
              inherit interface;
              inherit (l) zone;
            }) (lib.filterAttrs (_: l: l.zone != null) links)
          )
        );
        networking.links = lib.mapAttrs (_: lib.listToAttrs) (
          lib.groupBy' (acc: entry: acc ++ [entry.value]) [] (entry: entry.instance) (
            lib.mapAttrsToList (interface: l: {
              inherit (l) instance;
              value = lib.nameValuePair l.logical {
                inherit interface;
                inherit (l) zone kind;
              };
            })
            links
          )
        );
      };
    }
    # What follows runs beside IfState; a NetworkManager mode has its own
    # renderer (networkmanager.nix).
    (lib.mkIf (links != {} && config.clanServices.networking.mode.manager == "ifstate") {
      assertions = [
        {
          assertion = !(config.services.cloud-init.enable && config.services.cloud-init.network.enable);
          message = "netif: 'services.cloud-init.network.enable' would make cloud-init a second writer of the links netif owns; turn it off and match the NICs with 'match.path' or 'match.mac' (specs/netif.md N26)";
        }
        {
          assertion = dhcpLinks == {} || lib.versionAtLeast pkgs.dhcpcd_latest.version "10.5.0";
          message = "netif: DHCP links need dhcpcd 10.5.0 or newer as pkgs.dhcpcd_latest (got ${pkgs.dhcpcd_latest.version}); apply inputs.org-pkgs.overlays.ifstate (specs/netif.md N30)";
        }
      ];

      environment = {
        etc =
          lib.mapAttrs' (
            interface: l:
              lib.nameValuePair "netif/dns/${interface}.dns" {
                text = lib.concatLines l.nameservers;
              }
          )
          (lib.filterAttrs (_: l: l.nameservers != []) links)
          // lib.mapAttrs' (
            interface: l: lib.nameValuePair "netif/dhcpcd/${interface}.conf" {source = dhcpcdConf interface l;}
          )
          dhcpLinks;
        systemPackages = lib.optional (dhcpLinks != {}) pkgs.dhcpcd_latest;
      };
      boot.kernel.sysctl."net.ipv6.conf.default.ra_defrtr_metric" = cfg.routeMetric;

      # N54: a strict reverse-path filter. A packet whose answer would
      # leave by another link is dropped: a neighbour on one link cannot
      # speak with a source of another link and have the answer sent
      # there (H14). NixOS's own default is "loose", which only asks
      # for some route to the source. Weaker than `mkDefault`: a service
      # that needs another filter (kube: loose under Cilium; the router:
      # its own table) sets it and wins. Fabric links are exempt by
      # routed-fabric's own rule.
      networking.firewall.checkReversePath = lib.mkOverride 1400 "strict";

      # One included string in the ignore list: valid for the build-time
      # schema check, a regex at run time (N23).
      networking.ifstate.settings.parameters.ignore.ifname = lib.optional (cfg.guestBridges != {}) "!include ${guestPortsFile}";

      # No link is trusted (N19, DP-N10), so netif opens what its own
      # DHCPv6 client needs: replies arrive on UDP 546. DHCPv4 needs no
      # port, dhcpcd reads it from a packet socket.
      networking.firewall.interfaces = lib.mapAttrs (_: _: {allowedUDPPorts = [546];}) (
        lib.filterAttrs (_: l: l.dhcp6) links
      );

      # A declared DHCP link that appears later (a NIC missing at boot):
      # udev asks the reconcile, which names the unit (N51). `move` is
      # the rename IfState does for a 'match.mac' link: udev reports the
      # new name as KERNEL.
      services.udev.extraRules = lib.concatMapStrings (interface: ''
        SUBSYSTEM=="net", ACTION=="add|move", KERNEL=="${interface}", RUN+="${systemctl} --no-block start netif-dhcp-reconcile.service"
        SUBSYSTEM=="net", ACTION=="add", NAME=="${interface}", RUN+="${systemctl} --no-block start netif-dhcp-reconcile.service"
      '') (lib.attrNames dhcpLinks);

      systemd = {
        tmpfiles.rules = dhcpcdDirs;

        services =
          {
            netif-dns = {
              description = "netif: per-link DNS in systemd-resolved";
              wantedBy = ["multi-user.target"];
              after = [
                "systemd-resolved.service"
                "ifstate.service"
              ];
              partOf = ["systemd-resolved.service"];
              serviceConfig = {
                ExecStart = dnsWatch;
                Restart = "always";
                RestartSec = 1;
              };
            };

            netif-online = lib.mkIf (onlineLinks != {}) {
              description = "netif: wait for DHCP addresses on the links required for online";
              wantedBy = ["network-online.target"];
              before = ["network-online.target"];
              after = ["ifstate.service"];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = onlineWait;
              };
            };
          }
          // {
            # One template for every DHCP link. It never changes between
            # generations, so a deploy never stops a client whose file
            # did not change (S1). Bound to the link. Started by
            # netif-apply, which also waits for the lease: no After= or
            # Wants= on ifstate.service, so a restart of a client never
            # starts an apply (N51).
            "netif-dhcpcd@" = {
              description = "netif: dhcpcd on %I";
              bindsTo = ["sys-subsystem-net-devices-%i.device"];
              after = [
                "sys-subsystem-net-devices-%i.device"
                "systemd-tmpfiles-setup.service"
              ];
              unitConfig = {
                ConditionPathExists = "/run/netif/active/dhcpcd/%I.conf";
                StartLimitIntervalSec = 0;
              };
              # a changed template (a dhcpcd bump) restarts the clients
              stopIfChanged = false;
              serviceConfig =
                {
                  ExecStart = "${lib.getExe pkgs.dhcpcd_latest} -B -f /run/netif/active/dhcpcd/%I.conf %I";
                  ExecStopPost = "${dhcpcdCleanup} %I";
                  Restart = "on-failure";
                  RestartSec = 2;
                }
                // dhcpcdSandbox;
            };
          };
      };
    })
    # The transaction (N51): netif-apply is ifstate.service. It applies,
    # starts DHCP, checks, and rolls back, in program order.
    (lib.mkIf cfg.transaction {
      clanServices.networking.transaction = true;
      systemd.services = {
        ifstate.serviceConfig = {
          ExecStart = lib.mkForce "${cfg.applyCommand} ${lib.optionalString (!cfg.guard.enable) "--no-guard "}${bundle}";
          # udevadm settle (up to 180 s) + two applies + two waits
          TimeoutStartSec = lib.mkForce (300 + 2 * cfg.guard.timeout);
        };
        netif-dhcp-reconcile = {
          description = "netif: start DHCP clients for links that appeared";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${apply} --reconcile-dhcp";
            TimeoutStartSec = 600;
          };
        };
      };
    })
    # Hot-plugged wired links (N12), IfState modes only.
    (lib.mkIf (hotplug.interfaces != [] && config.clanServices.networking.mode.manager == "ifstate") {
      assertions = [
        {
          assertion = hotplugBadPatterns == [];
          message = "netif: 'clanServices.netif.hotplug.interfaces' takes plain name prefixes such as '^enx' (udev matches them as 'enx*'); got ${lib.concatStringsSep ", " hotplugBadPatterns} (specs/netif.md N12)";
        }
        {
          assertion = lib.versionAtLeast pkgs.dhcpcd_latest.version "10.5.0";
          message = "netif: hot-plugged links need dhcpcd 10.5.0 or newer as pkgs.dhcpcd_latest (got ${pkgs.dhcpcd_latest.version}); apply inputs.org-pkgs.overlays.ifstate (specs/netif.md N30)";
        }
      ];

      # IfState never touches them: the links, their addresses and routes
      # are this owner's (N6). A declared link with such a name is an
      # eval error from the registry.
      clanServices.networking.owners.wired-hotplug.interfaces = hotplug.interfaces;

      # udev asks the reconcile when such a link appears; the reconcile
      # names the unit (systemd-escape), never udev (N51).
      services.udev.extraRules =
        lib.concatMapStrings (prefix: ''
          SUBSYSTEM=="net", ACTION=="add|move", KERNEL=="${prefix}*", RUN+="${systemctl} --no-block start netif-dhcp-reconcile.service"
          SUBSYSTEM=="net", ACTION=="add", NAME=="${prefix}*", RUN+="${systemctl} --no-block start netif-dhcp-reconcile.service"
        '')
        hotplugPrefixes;

      systemd = {
        tmpfiles.rules = lib.mkIf (links == {}) dhcpcdDirs;
        services."netif-hotplug@" = {
          description = "netif: dhcpcd on the hot-plugged link %I";
          # Bound to the link: unplugging stops the client.
          bindsTo = ["sys-subsystem-net-devices-%i.device"];
          after = [
            "sys-subsystem-net-devices-%i.device"
            "ifstate.service"
            "systemd-tmpfiles-setup.service"
            "systemd-resolved.service"
          ];
          stopIfChanged = false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig =
            {
              ExecStartPre = "${hotplugUp} %I";
              ExecStart = "${lib.getExe pkgs.dhcpcd_latest} -B -f /run/netif/active/dhcpcd-hotplug.conf %I";
              ExecStopPost = "${hotplugCleanup} %I";
              Restart = "on-failure";
              RestartSec = 2;
            }
            // dhcpcdSandbox;
        };
      };
    })
  ];
}
