# CrowdSec on a machine (specs/ingress.md §9; D187, D195): one engine and
# one firewall bouncer for every instance here, or the shared Local API
# for other machines, or both. A machine may also have the bouncer only
# (D253): it drops what another machine's Local API holds.
#
# No rule is fetched at run time: the rules and their data are
# `crowdsec-rules` of org-pkgs. nixpkgs' module downloads them at every
# start, so it is not used. `community` fetches addresses, never rules.
#
#   ingress-crowdsec   reads the access logs, raises alerts; on the
#                      machine `api` it also holds the Local API
#   ingress-bans       the nftables table with the sets and the rules
#   ingress-bouncer    fills the sets from the Local API's decisions
#   ingress-crowdsec-community  a timer: joins the Central API when it was
#                      away as the engine started
{
  # this machine, and the one with the Local API
  machine,
  api,
  # where this machine dials the Local API; null: no address is known
  apiAddress,
  # the machines whose engines use the Local API here ([] elsewhere), and
  # the addresses they come from
  clients,
  clientAddresses,
  # on a tailnet no address is known: the tag of the machine with the Local
  # API, and the tag of the machines that dial the one here (D294)
  apiTag ? null,
  userTag ? null,
  # those of them that run an engine: the others get no login, so they
  # can ban nobody
  engines,
  # the instances with an access log here
  logs,
  # [{ apiUnit; kubeconfig; tokenName; tokenPath; proxies = [{ namespace;
  # selector; format; }]; }]: proxies in clusters, read through the API
  clusterLogs ? [],
  # this machine drops who is banned
  bouncer,
  # addresses and networks that are never banned
  never,
  # { <hostname> = [addresses and networks]; }: what they ask of that site
  # never counts towards a ban
  neverFor ? {},
  # [{ hostname; path; status; }]: how a failed login of a site looks in the
  # access log, where the hub's rules see only a page that was served
  failedLogins ? [],
  # the engine reads this machine's sshd too, and a ban closes its port
  ssh ? false,
  # { tcp; udp; }: this machine's ports a ban leaves open
  exemptPorts ? {
    tcp = [];
    udp = [];
  },
  # alerts name the country and the network of an address
  location ? false,
  # the Local API here also bans who is on CrowdSec's community blocklist
  community ? false,
  # and reports whom its rules caught there
  share ? false,
  rulesFor,
  # [{machine, instance}]: the Traefiks whose plugin reads the Local API
  # here, and this machine's own; and the name of a plugin's key
  plugins,
  pluginGenerator,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (config.clan.core.vars) generators;
  isV6 = lib.hasInfix ":";
  set = list: "{ ${lib.concatMapStringsSep ", " toString list} }";
  user = "ingress-crowdsec";
  port = 17990;
  metricsPort = 17991;
  here = api == machine;
  engine = logs != [] || clusterLogs != [];
  # neither: the bouncer alone
  runs = engine || here;
  remote = builtins.filter (name: name != machine) clients;
  state = "/var/lib/${user}";
  central = here && community;
  # The login the engine reads. Empty: it runs without the Central API.
  centralLogin = "/run/${user}/central.yaml";
  yaml = name: value: pkgs.writeText name (builtins.toJSON value);
  rules = let
    base = rulesFor pkgs.stdenv.hostPlatform.system;
  in
    if ssh
    then base.overrideAttrs (old: {roots = old.roots ++ ["collections:crowdsecurity/sshd"];})
    else base;
  secrets = name: "ingress-crowdsec-${name}";
  # The machines whose credentials this one holds: its own, and with the
  # Local API every client's. Its own is `ingress-cscli`'s login too, on
  # a machine that has the Local API and no engine.
  known = lib.optionals runs (lib.unique ([machine] ++ engines));

  # What reads decisions at this Local API: a firewall bouncer per
  # machine, a plugin per instance.
  bouncers =
    map (name: {
      inherit name;
      credential = "${name}-bouncer-key";
    })
    clients
    ++ map (p: {
      name = "${p.machine}-traefik-${p.instance}";
      credential = "${p.machine}-${p.instance}-plugin-key";
    }) (lib.optionals here (builtins.filter (p: lib.elem p.machine clients) plugins));

  whitelistOf = reason: list: {
    inherit reason;
    ip = builtins.filter (a: !(lib.hasInfix "/" a)) list;
    cidr = builtins.filter (lib.hasInfix "/") list;
  };
  whitelist = yaml "00-never.yaml" {
    name = "clan/never";
    description = "Addresses that are never banned";
    filter = "true";
    whitelist = whitelistOf "never banned here" never;
  };
  # Before `clientNet`, which makes an IPv6 address its /64.
  siteWhitelists = lib.mapAttrsToList (hostname: list:
    yaml "01-never-${hostname}.yaml" {
      name = "clan/never-${hostname}";
      description = "Addresses that are never banned for what they ask of ${hostname}";
      filter = "Lower(evt.Meta.target_fqdn) == '${lib.toLower hostname}'";
      whitelist = whitelistOf "never banned for ${hostname}" list;
    }) (lib.filterAttrs (_: list: list != []) neverFor);
  # At the log level VERBOSE sshd reports each key a client offers before
  # the right one: a login that succeeds would count as failures. Who
  # never gets in is still counted, by the line of the closed connection.
  offeredKeys = yaml "02-offered-keys.yaml" {
    name = "clan/offered-keys";
    description = "A key sshd does not take is no failed login";
    filter = "evt.Meta.service == 'ssh'";
    whitelist = {
      reason = "one of the keys a client offers";
      expression = ["evt.Parsed.sshd_auth_type == 'publickey'"];
    };
  };
  # The hub's `geoip-enrich`, without its download.
  geoip = yaml "geoip-enrich.yaml" {
    name = "clan/geoip-enrich";
    description = "The country and the network of an address";
    filter = "evt.Meta.source_ip not in ['', nil]";
    statics = [
      {
        method = "GeoIpCity";
        expression = "evt.Meta.source_ip";
      }
      {
        meta = "IsoCode";
        expression = "evt.Enriched.IsoCode";
      }
      {
        method = "GeoIpASN";
        expression = "evt.Meta.source_ip";
      }
      {
        meta = "ASNNumber";
        expression = "evt.Enriched.ASNNumber";
      }
      {
        meta = "ASNOrg";
        expression = "evt.Enriched.ASNOrg";
      }
    ];
  };
  # An IPv6 client has a whole /64: it is counted, and banned, as that.
  # The decision names the network's first address, because the firewall
  # bouncer cuts the length off a range; `ingress-bans` matches by /64.
  clientNet = yaml "zz-client-net.yaml" {
    name = "clan/client-net";
    description = "An IPv6 client is its /64";
    filter = "evt.Meta.source_ip not in ['', nil] && IsIPV6(evt.Meta.source_ip)";
    statics = [
      {
        meta = "source_ip";
        expression = "Split(IpToRange(evt.Meta.source_ip, '64'), '/')[0]";
      }
    ];
  };

  # A path is compared decoded: the site decodes it too. One bucket per
  # client, whichever spelling of the path it takes.
  loginRules =
    map (login:
      yaml "failed-login-${login.hostname}${builtins.replaceStrings ["/"] ["-"] login.path}.yaml" {
        type = "leaky";
        name = "clan/failed-login-${login.hostname}";
        description = "Failed logins at ${login.hostname}";
        filter = lib.concatStringsSep " && " [
          "evt.Meta.log_type == 'http_access-log'"
          "evt.Meta.http_verb == 'POST'"
          "evt.Meta.http_status == '${toString login.status}'"
          "Lower(evt.Meta.target_fqdn) == '${lib.toLower login.hostname}'"
          "PathUnescape(evt.Parsed.request) contains '${login.path}'"
        ];
        groupby = "evt.Meta.source_ip";
        # eleven in a row, and then more than two a minute
        capacity = 10;
        leakspeed = "30s";
        blackhole = "1m";
        labels = {
          service = "http";
          behavior = "http:bruteforce";
          label = "Failed logins";
          confidence = 3;
          spoofable = 0;
          remediation = true;
        };
      })
    failedLogins;

  # The scenarios as the hub's own items: with their entries of the hub's
  # index the engine finds each file's hash and version, and puts them
  # into a report. A report without them does not count as one of an
  # unmodified rule (D263). Parsers need none of it and stay local files.
  hub =
    pkgs.runCommand "ingress-crowdsec-hub" {
      nativeBuildInputs = [pkgs.jq];
      strictDeps = true;
    } ''
      mkdir -p $out/items/scenarios
      names="$PWD/names"
      cd ${rules.src}/scenarios
      for file in */*.y*ml; do
        name="''${file%.*}"
        used="${rules}/config/scenarios/''${name/\//-}.yaml"
        [ -e "$used" ] || continue
        cmp "$file" "$used" >&2
        mkdir -p "$out/items/scenarios/''${file%/*}"
        cp "$file" "$out/items/scenarios/$file"
        echo "$name"
      done > "$names"
      jq --rawfile names "$names" \
        '($names | split("\n") | map(select(. != ""))) as $n | {scenarios: (.scenarios | with_entries(select(.key | IN($n[]))))}' \
        ${rules.src}/.index.json > $out/index.json
      # every scenario is there, in a version the index knows
      test "$(jq '.scenarios | length' $out/index.json)" = "$(ls ${rules}/config/scenarios | wc -l)"
      while read -r name; do
        hash="$(sha256sum $out/items/scenarios/$name.y*ml | cut -d' ' -f1)"
        jq -e --arg n "$name" --arg h "$hash" 'any(.scenarios[$n].versions[]; .digest == $h)' $out/index.json > /dev/null \
          || { echo "$name is not a published version"; exit 1; }
      done < "$names"
    '';

  configDir = pkgs.runCommand "ingress-crowdsec-config" {} ''
    mkdir -p $out/{notifications,plugins,parsers/s02-enrich}
    cp -r --no-preserve=mode ${rules}/config/. $out/
    rm -r $out/scenarios
    mkdir $out/scenarios
    for file in ${hub}/items/scenarios/*/*; do
      author="$(basename "$(dirname "$file")")"
      ln -s "$file" "$out/scenarios/$author-$(basename "$file")"
    done
    ${lib.concatMapStringsSep "\n    " (file: "cp ${file} $out/scenarios/clan-${file.name}") loginRules}
    cp ${whitelist} $out/parsers/s02-enrich/00-never.yaml
    ${lib.concatMapStringsSep "\n    " (file: "cp ${file} $out/parsers/s02-enrich/${file.name}") (siteWhitelists ++ lib.optional ssh offeredKeys ++ lib.optional location geoip)}
    cp ${clientNet} $out/parsers/s02-enrich/zz-client-net.yaml
    cp ${yaml "envoy-logs.yaml" (import ./envoy-logs.nix)} $out/parsers/s01-parse/envoy-logs.yaml
  '';

  settings = yaml "ingress-crowdsec.yaml" {
    common = {
      log_media = "stdout";
      log_level = "info";
    };
    config_paths = {
      config_dir = configDir;
      data_dir = "${state}/data";
      hub_dir = "${hub}/items";
      index_path = "${hub}/index.json";
      simulation_path = yaml "simulation.yaml" {simulation = false;};
      notification_dir = "${configDir}/notifications";
      plugin_dir = "${configDir}/plugins";
      pattern_dir = "${pkgs.crowdsec}/share/crowdsec/config/patterns";
    };
    crowdsec_service = lib.optionalAttrs engine {
      acquisition_path = pkgs.writeText "acquisitions.yaml" (lib.concatStringsSep "\n---\n" (map (instance:
          builtins.toJSON {
            source = "file";
            # A pattern: the engine then watches the directory, and takes
            # the log when it appears.
            filenames = ["/var/log/ingress/${instance}/access.lo[g]"];
            force_inotify = true;
            labels.type = "traefik";
          })
        logs
        # Tail only: what a pod wrote while the API was away is not read.
        ++ lib.concatMap (c:
          map (p:
            builtins.toJSON {
              source = "kubernetes";
              inherit (p) namespace selector;
              kube_config = c.kubeconfig;
              labels.type = p.format;
            })
          c.proxies)
        clusterLogs
        # The machine's own sshd, by its unit: another sshd here (a remote
        # builder's) logs under the same name. Started by its socket it is
        # a unit per connection, all in one slice.
        ++ lib.optional ssh (builtins.toJSON {
          source = "journalctl";
          journalctl_filter = [
            (
              if config.services.openssh.startWhenNeeded
              then "_SYSTEMD_SLICE=system-sshd.slice"
              else "_SYSTEMD_UNIT=sshd.service"
            )
          ];
          labels.type = "syslog";
        })));
    };
    db_config = {
      type = "sqlite";
      db_path = "${state}/crowdsec.db";
      use_wal = true;
      flush = {
        max_items = 5000;
        max_age = "7d";
      };
    };
    api = {
      client.credentials_path = "/run/${user}/credentials.yaml";
      server =
        {enable = here;}
        // lib.optionalAttrs central {
          online_client = {
            credentials_path = centralLogin;
            sharing = share;
            pull = {
              community = true;
              blocklists = false;
            };
          };
        }
        // lib.optionalAttrs here {
          listen_uri =
            if remote == []
            then "127.0.0.1:${toString port}"
            else "[::]:${toString port}";
          log_level = "warning";
          disable_usage_metrics_export = true;
          # What `sharing` covers: alerts of the hub's own rules, never a
          # ban by hand, another rule's, or what a request said.
          console_path = yaml "console.yaml" {
            share_manual_decisions = false;
            share_custom = false;
            share_tainted = false;
            share_context = false;
          };
          profiles_path = yaml "profiles.yaml" {
            name = "ban";
            filters = ["Alert.Remediation == true && Alert.GetScope() == 'Ip'"];
            decisions = [
              {
                type = "ban";
                duration = "4h";
              }
            ];
            on_success = "break";
          };
        };
    };
    prometheus = {
      enabled = true;
      level = "aggregated";
      listen_addr = "127.0.0.1";
      listen_port = metricsPort;
    };
  };

  host =
    if here
    then "127.0.0.1"
    # from the unit's environment
    else if apiTag != null
    then "\${INGRESS_LAPI}"
    else if apiAddress == null
    then "unknown.invalid"
    else if isV6 apiAddress
    then "[${apiAddress}]"
    else apiAddress;
  url = "http://${host}:${toString port}/";

  cscli = pkgs.writeShellScriptBin "ingress-cscli" ''
    exec ${pkgs.util-linux}/bin/runuser -u ${user} -- ${pkgs.crowdsec}/bin/cscli -c ${settings} "$@"
  '';

  open = {
    tcp = lib.unique (lib.optionals (config.services.openssh.enable && !ssh) config.services.openssh.ports ++ exemptPorts.tcp);
    # Tailscale's packets prove who sent them. Without this a ban of the
    # address a tailnet machine sits behind would cut its direct paths.
    udp = lib.unique (lib.optional (config.services.tailscale.enable && config.services.tailscale.port != 0) config.services.tailscale.port ++ exemptPorts.udp);
  };
  bans = pkgs.writeText "ingress-bans.nft" ''
    table inet ingress-bans {
      # sets, so networks may overlap
      set never4 { type ipv4_addr; flags interval; auto-merge; }
      set never6 { type ipv6_addr; flags interval; auto-merge; }
      set banned4 { type ipv4_addr; flags timeout; }
      set banned6 { type ipv6_addr; flags timeout; }
      chain bans { type filter hook prerouting priority mangle - 10; policy accept; }
    }
    flush chain inet ingress-bans bans
    flush set inet ingress-bans never4
    flush set inet ingress-bans never6
    ${lib.concatMapStringsSep "\n" ({
      name,
      list,
    }: "add element inet ingress-bans ${name} ${set list}") (builtins.filter (x: x.list != []) [
      {
        name = "never4";
        list = builtins.filter (a: !(isV6 a)) never;
      }
      {
        name = "never6";
        list = builtins.filter isV6 never;
      }
    ])}
    table inet ingress-bans {
      chain bans {
        iifname "lo" accept
        ip saddr @never4 accept
        ip6 saddr @never6 accept
        ${lib.concatStringsSep "\n        " (lib.mapAttrsToList (protocol: ports: "fib daddr type local ${protocol} dport ${set ports} accept") (lib.filterAttrs (_: ports: ports != []) open))}
        ip saddr @banned4 counter drop
        ip6 saddr @banned6 counter drop
        ip6 saddr & ffff:ffff:ffff:ffff:: @banned6 counter drop
      }
    }
  '';
  bouncerSettings = yaml "ingress-bouncer.yaml" {
    mode = "nftables";
    update_frequency = "5s";
    log_mode = "stdout";
    log_level = "info";
    api_url = url;
    # from the unit's environment
    api_key = "\${BOUNCER_KEY}";
    # the Local API may be away when this machine starts
    retry_initial_connect = true;
    blacklists_ipv4 = "banned4";
    blacklists_ipv6 = "banned6";
    supported_decisions_types = ["ban"];
    nftables = lib.genAttrs ["ipv4" "ipv6"] (_: {
      enabled = true;
      set-only = true;
      table = "ingress-bans";
      chain = "bans";
    });
  };

  apiEnv = "/run/ingress-crowdsec-api/env";
  findApi = pkgs.writeShellScript "ingress-crowdsec-api" ''
    set -eu
    host=$(${lib.getExe pkgs.jq} -r '[.peers[].ipv4 | select(. != null)] | sort | first // empty' "$1")
    if [ -z "$host" ] || [ "$(cat ${apiEnv} 2>/dev/null || true)" = "INGRESS_LAPI=$host" ]; then exit 0; fi
    ${pkgs.coreutils}/bin/mkdir -p ${dirOf apiEnv}
    echo "INGRESS_LAPI=$host" > ${apiEnv}.new
    ${pkgs.coreutils}/bin/mv ${apiEnv}.new ${apiEnv}
    ${config.systemd.package}/bin/systemctl --no-block restart ${lib.concatStringsSep " " (lib.optional runs "ingress-crowdsec.service" ++ lib.optional bouncer "ingress-bouncer.service")}
  '';
  # The policy lets the owner's own machines reach everything (a user with no
  # tag), and they have no business here: only the machines of the tag pass.
  # The set is empty until the tailnet's first answer.
  tailnet4 = "100.64.0.0/10";
  usersTable = "ingress-crowdsec-users";
  findUsers = pkgs.writeShellScript usersTable ''
    set -eu
    answer=/run/tailnet-peers/${usersTable}.json
    if [ ! -s "$answer" ]; then exit 0; fi
    users=$(${lib.getExe pkgs.jq} -r '[.peers[].ipv4 | strings | select(test("^100[.][0-9.]+$"))] | unique | join(", ")' "$answer")
    {
      echo "flush set inet ${usersTable} users4"
      if [ -n "$users" ]; then echo "add element inet ${usersTable} users4 { $users }"; fi
    } | ${lib.getExe pkgs.nftables} -f -
  '';
  onApi = lib.optionalAttrs (apiTag != null) {EnvironmentFile = apiEnv;};
  afterApi = lib.optional (apiTag != null) "tailnet-peers.service";

  hardening = {
    LockPersonality = true;
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    ProtectSystem = "strict";
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
  };
in {
  imports = [../../lib/tailnet-peers];

  clanServices.tailnetPeers.queries = {
    ingress-crowdsec-api = lib.mkIf (apiTag != null) {
      tags = [apiTag];
      run = findApi;
      # the bans already here stay; nobody waits for new ones
      required = false;
    };
    ${usersTable} = lib.mkIf (userTag != null) {
      tags = [userTag];
      run = findUsers;
      required = false;
    };
  };

  assertions = [
    {
      assertion = here || apiAddress != null || apiTag != null;
      message = "ingress: machine '${machine}': no address of '${api}', which runs CrowdSec's Local API, is known: put both machines in one tailnet";
    }
    {
      assertion = remote == [] || clientAddresses != [] || userTag != null;
      message = "ingress: machine '${machine}': no address of ${lib.concatMapStringsSep ", " (n: "'${n}'") remote}, whose engines use the Local API here, is known: put the machines in one tailnet";
    }
    {
      assertion = !bouncer || !config.networking.nftables.flushRuleset;
      message = "ingress: machine '${machine}': `networking.nftables.flushRuleset` would drop CrowdSec's bans at every firewall reload: turn it off (`networking.nftables.ruleset` turns it on)";
    }
    {
      assertion = !ssh || config.services.openssh.enable;
      message = "ingress: machine '${machine}': `crowdsec.ssh.enable` reads sshd's journal: it needs `services.openssh.enable`";
    }
  ];

  # Both machines define the var, so both get it.
  clan.core.vars.generators =
    lib.listToAttrs (map (name:
        lib.nameValuePair (secrets name) {
          share = true;
          files = lib.genAttrs ["engine-password" "bouncer-key"] (_: {
            restartUnits = lib.optional runs "ingress-crowdsec.service" ++ lib.optional (bouncer && name == machine) "ingress-bouncer.service";
          });
          runtimeInputs = [pkgs.openssl];
          script = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/engine-password"
            openssl rand -hex 32 | tr -d '\n' > "$out/bouncer-key"
          '';
        })
      (lib.unique ([machine] ++ known ++ clients)))
    // lib.listToAttrs (map (p:
        lib.nameValuePair (pluginGenerator p.machine p.instance) {
          share = true;
          files.key.restartUnits = lib.optional here "ingress-crowdsec.service" ++ lib.optional (p.machine == machine) "ingress-${p.instance}.service";
          runtimeInputs = [pkgs.openssl];
          script = ''openssl rand -hex 32 | tr -d '\n' > "$out/key"'';
        })
      plugins);

  # it logs in as the engine does
  environment.systemPackages = lib.optional runs cscli;

  users = {
    groups = {
      ${user} = {};
      ingress = {};
    };
    users.${user} = {
      isSystemUser = true;
      group = user;
    };
  };

  networking = {
    nftables = {
      enable = lib.mkDefault true;
      tables = lib.mkIf (userTag != null) {
        ${usersTable} = {
          family = "inet";
          content = ''
            set users4 { type ipv4_addr; flags dynamic; }
            chain input {
              type filter hook input priority filter - 10; policy accept;
              iifname "tailscale0" tcp dport ${toString port} ip saddr != @users4 counter drop
              iifname "tailscale0" tcp dport ${toString port} meta nfproto ipv6 counter drop
            }
          '';
        };
      };
    };
    firewall.extraInputRules = lib.mkIf (remote != []) (lib.concatStringsSep "\n" (lib.concatMap (family: let
        list = builtins.filter (a: isV6 a == (family == "ip6")) clientAddresses;
      in
        lib.optional (list != []) "${family} saddr ${set list} tcp dport ${toString port} accept") ["ip" "ip6"]
      # the table below says which machines of the tailnet
      ++ lib.optional (userTag != null) "iifname \"tailscale0\" ip saddr ${tailnet4} tcp dport ${toString port} accept"));
  };

  systemd.timers.ingress-crowdsec-community = lib.mkIf central {
    description = "Join CrowdSec's Central API if it was away before";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnActiveSec = "10min";
      OnUnitActiveSec = "1h";
      RandomizedDelaySec = "5min";
    };
  };

  systemd.services = {
    # a load makes the table anew, with an empty set
    nftables.serviceConfig = lib.mkIf (userTag != null) {
      ExecStartPost = lib.mkAfter ["-${findUsers}"];
      ExecReload = lib.mkAfter ["${findUsers}"];
    };
    ingress-crowdsec = lib.mkIf runs {
      description = "CrowdSec for the ingress instances of this machine";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"] ++ map (c: c.apiUnit) clusterLogs;
      after = ["network-online.target"] ++ map (instance: "ingress-${instance}.service") logs ++ map (c: c.apiUnit) clusterLogs ++ afterApi;
      path = [pkgs.crowdsec pkgs.jq] ++ lib.optional ssh config.systemd.package;
      preStart =
        ''
          umask 077
          mkdir -p ${state}/data
          # the engine writes into this directory too
          find ${state}/data -maxdepth 1 -type l -delete
          ln -sfn ${rules}/data/* ${state}/data/
        ''
        # the names the engine opens
        + lib.optionalString location ''
          ln -sfn ${pkgs.dbip-city-lite}/share/dbip/dbip-city-lite.mmdb ${state}/data/GeoLite2-City.mmdb
          ln -sfn ${pkgs.dbip-asn-lite}/share/dbip/dbip-asn-lite.mmdb ${state}/data/GeoLite2-ASN.mmdb
        ''
        + ''
          printf '{"url":"%s","login":"%s","password":"%s"}\n' "${url}" '${machine}' "$(cat "$CREDENTIALS_DIRECTORY/${machine}-engine-password")" > /run/${user}/credentials.yaml
        ''
        # The engine does not start when its login at the Central API fails
        # (NewAPIC, 1.8.2), and then nobody new is banned. So the login is
        # tried first, and without it the engine starts without the list.
        # The registration is anonymous: a random name and password.
        + lib.optionalString central ''
          saved=${state}/central.yaml
          : > ${centralLogin}
          if [ ! -s "$saved" ] && timeout 20 cscli -c ${settings} capi register --file "$saved.new"; then
            mv "$saved.new" "$saved"
          fi
          if [ -s "$saved" ]; then
            cat "$saved" > ${centralLogin}
            if ! timeout 20 cscli -c ${settings} capi status > /dev/null; then
              : > ${centralLogin}
            fi
          fi
          if [ ! -s ${centralLogin} ]; then
            echo "CrowdSec's Central API does not answer: starting without new entries of the community blocklist"
          fi
        ''
        + lib.optionalString here ''
          # Who may use this Local API is what the inventory says: a
          # machine that left it loses its login.
          cscli() { command cscli -c ${settings} "$@"; }
          for name in $(cscli machines list -o json | jq -r '.[].machineId'); do
            case " ${lib.concatStringsSep " " known} " in
              *" $name "*) ;;
              *) cscli machines delete "$name" ;;
            esac
          done
          for name in ${lib.escapeShellArgs known}; do
            cscli machines add "$name" --force --password "$(cat "$CREDENTIALS_DIRECTORY/$name-engine-password")" --file /dev/null
          done
          # A bouncer keeps its place in the stream of decisions, so it is
          # made again only when its key is another one.
          keys=${state}/bouncer-keys
          sum="$(for name in ${lib.escapeShellArgs (map (b: b.credential) bouncers)}; do echo "$name"; sha256sum < "$CREDENTIALS_DIRECTORY/$name"; done)"
          if [ "$(cat "$keys" 2>/dev/null || true)" != "$sum" ]; then
            for name in $(cscli bouncers list -o json | jq -r '.[].name'); do
              cscli bouncers delete "$name" --ignore-missing
            done
            ${lib.concatMapStringsSep "\n    " (b: ''cscli bouncers add ${lib.escapeShellArg b.name} --key "$(cat "$CREDENTIALS_DIRECTORY/"${lib.escapeShellArg b.credential})" > /dev/null'') bouncers}
            echo "$sum" > "$keys"
          fi
        '';
      serviceConfig =
        hardening
        // {
          Type = "notify";
          EnvironmentFile = lib.mkIf (apiTag != null) apiEnv;
          User = user;
          Group = user;
          # the access logs
          SupplementaryGroups = ["ingress"] ++ lib.optional ssh "systemd-journal";
          UMask = "0077";
          ExecStart = "${pkgs.crowdsec}/bin/crowdsec -c ${settings}${lib.optionalString (!engine) " -no-cs"}${lib.optionalString (!here) " -no-api"}";
          Restart = "always";
          RestartSec = 5;
          StateDirectory = user;
          StateDirectoryMode = "0700";
          RuntimeDirectory = user;
          RuntimeDirectoryMode = "0700";
          CapabilityBoundingSet = "";
          PrivateDevices = true;
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
          LoadCredential =
            map (name: "${name}-engine-password:${generators.${secrets name}.files.engine-password.path}") known
            ++ map (name: "${name}-bouncer-key:${generators.${secrets name}.files.bouncer-key.path}") clients
            ++ map (c: "${c.tokenName}:${c.tokenPath}") clusterLogs
            ++ lib.optionals here (map (p: "${p.machine}-${p.instance}-plugin-key:${generators.${pluginGenerator p.machine p.instance}.files.key.path}") (builtins.filter (p: lib.elem p.machine clients) plugins));
        };
    };

    # The engine keeps its bans over a restart (IC15).
    ingress-crowdsec-community = lib.mkIf central {
      description = "Join CrowdSec's Central API if it was away before";
      after = ["ingress-crowdsec.service"];
      path = [pkgs.curl];
      script = ''
        if [ ! -s ${centralLogin} ] && curl -s --max-time 20 -o /dev/null https://api.crowdsec.net/; then
          systemctl try-restart ingress-crowdsec.service
        fi
      '';
      serviceConfig.Type = "oneshot";
    };

    # Not one of `networking.nftables.tables`: a reload of the firewall
    # makes those anew, and the bans would be gone until the bouncer had
    # fetched them again. A change of the rules here keeps the sets.
    ingress-bans = lib.mkIf bouncer {
      description = "The firewall table of CrowdSec's bans";
      wantedBy = ["multi-user.target"];
      after = ["nftables.service"];
      before = ["ingress-bouncer.service"];
      reloadIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.nftables}/bin/nft -f ${bans}";
        ExecReload = "${pkgs.nftables}/bin/nft -f ${bans}";
        ExecStop = "${pkgs.nftables}/bin/nft delete table inet ingress-bans";
      };
    };

    ingress-bouncer = lib.mkIf bouncer {
      description = "CrowdSec's bans in the firewall";
      wantedBy = ["multi-user.target"];
      requires = ["ingress-bans.service"];
      after = ["ingress-bans.service" "ingress-crowdsec.service"] ++ afterApi;
      script = ''
        BOUNCER_KEY="$(cat "$CREDENTIALS_DIRECTORY/bouncer-key")"
        export BOUNCER_KEY
        exec ${lib.getExe pkgs.crowdsec-firewall-bouncer} -c ${bouncerSettings}
      '';
      serviceConfig =
        hardening
        // onApi
        // {
          DynamicUser = true;
          Restart = "always";
          RestartSec = 5;
          AmbientCapabilities = ["CAP_NET_ADMIN"];
          CapabilityBoundingSet = ["CAP_NET_ADMIN"];
          PrivateDevices = true;
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK"];
          LoadCredential = ["bouncer-key:${generators.${secrets machine}.files.bouncer-key.path}"];
        };
    };
  };
}
