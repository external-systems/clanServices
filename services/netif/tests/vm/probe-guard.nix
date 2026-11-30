# netif-probe-guard: THROWAWAY probe suite of the repo-wide review, part 2
# (NETIF-1, -2, -4, -5, -9, -11). It prints FINDING lines and asserts
# nothing but its own setup.
#
#   gw    192.168.1.1 on VLAN 1: the deploy side; sshd
#   gw2   192.168.2.1 on VLAN 2: the second link's gateway
#   host  eth1 `uplink` 192.168.1.2 (owns the default, the deploy link),
#         eth2 `second` 192.168.2.2 (a gateway, no default),
#         eth3 `spare` (no addressing; unbound later for NETIF-2)
{
  inputs,
  lib,
  ...
}: let
  ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
  fixture = addresses:
    import ../../../../tests/ifstate-vm.nix {
      inherit ifstateOverlay addresses;
      withBase = true;
    };
  # A generation's network: what IfState applies and what netif declares.
  net = {
    a1 ? "192.168.1.2/24",
    g1 ? "192.168.1.1",
    a2 ? "192.168.2.2/24",
    g2 ? "192.168.2.1",
    extra ? [],
    down1 ? false,
    down2 ? false,
  }: {
    clanServices.netif.links = {
      eth1 = {
        static4 = lib.mkForce ([a1] ++ extra);
        gateway4 = lib.mkForce g1;
      };
      eth2 = {
        static4 = lib.mkForce [a2];
        gateway4 = lib.mkForce g2;
      };
    };
    networking.ifstate.settings = {
      interfaces = {
        eth1 =
          {addresses = lib.mkForce ([a1] ++ extra);}
          // lib.optionalAttrs down1 {link.state = lib.mkForce "down";};
        eth2 =
          {addresses = lib.mkForce [a2];}
          // lib.optionalAttrs down2 {link.state = lib.mkForce "down";};
      };
      routing.routes = lib.mkForce [
        {
          to = "0.0.0.0/0";
          via = g1;
          dev = "eth1";
          preference = 100;
        }
        {
          to = "10.20.0.0/24";
          via = g2;
          dev = "eth2";
        }
      ];
    };
  };
  target = {
    clanServices.netif.guard.targets = [
      {
        address = "192.168.1.1";
        port = 22;
      }
    ];
  };
  ghost = {
    networking.ifstate.settings.interfaces.ghost = {
      identify.perm_address = "02:de:ad:be:ef:00";
      link = {
        kind = "physical";
        state = "up";
      };
    };
  };
in {
  name = "netif-probe-guard";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines = lib.genAttrs ["gw" "gw2" "host"] (_: {});
      instances.lan = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines.host.settings.links = {
          uplink = {
            interface = "eth1";
            static.ipv4 = ["192.168.1.2/24"];
            gateway.ipv4 = "192.168.1.1";
            nameservers = ["192.168.1.53"];
          };
          second = {
            interface = "eth2";
            static.ipv4 = ["192.168.2.2/24"];
            gateway.ipv4 = "192.168.2.1";
            defaultRoute.ipv4 = false;
            routes = [
              {
                destination = "10.20.0.0/24";
                gateway = "192.168.2.1";
              }
            ];
          };
          spare.interface = "eth3";
        };
      };
    };
  };

  nodes = {
    gw = {
      imports = [(fixture ["192.168.1.1/24"])];
      virtualisation = {
        cores = 1;
        memorySize = 768;
        vlans = [1];
      };
      networking.firewall.enable = false;
      services.openssh.enable = true;
    };
    gw2 = {
      imports = [(fixture ["192.168.2.1/24"])];
      virtualisation = {
        cores = 1;
        memorySize = 768;
        vlans = [2];
      };
      networking.firewall.enable = false;
    };
    host = {pkgs, ...}: {
      virtualisation = {
        cores = 2;
        memorySize = 1024;
        vlans = [1 2 3];
      };
      environment.systemPackages = [
        pkgs.iputils
        pkgs.jq
      ];
      clanServices.netif.guard.timeout = 6;
      specialisation = {
        brokendeploy.configuration = net {
          a1 = "192.168.5.2/24";
          g1 = "192.168.5.1";
        };
        brokendeployt.configuration = lib.mkMerge [
          (net {
            a1 = "192.168.15.2/24";
            g1 = "192.168.15.1";
          })
          target
        ];
        deploydown.configuration = net {down1 = true;};
        brokensecond.configuration = net {
          a2 = "192.168.6.2/24";
          g2 = "192.168.6.1";
        };
        seconddown.configuration = net {down2 = true;};
        more3.configuration = net {extra = ["192.168.1.3/24"];};
        more4.configuration = net {extra = ["192.168.1.4/24"];};
        badboth.configuration = net {
          a1 = "192.168.7.2/24";
          g1 = "192.168.7.1";
          a2 = "192.168.8.2/24";
          g2 = "192.168.8.1";
        };
        dnsbad.configuration = lib.mkMerge [
          (net {
            a1 = "192.168.9.2/24";
            g1 = "192.168.9.1";
            a2 = "192.168.10.2/24";
            g2 = "192.168.10.1";
          })
          {clanServices.netif.links.eth1.nameservers = lib.mkForce ["192.168.9.53"];}
        ];
        ghostmore.configuration = lib.mkMerge [(net {extra = ["192.168.1.44/24"];}) ghost];
      };
    };
  };

  testScript = ''
    import json
    import time

    ${import ../../../../tests/suite-lib.nix}

    GOOD = "/var/lib/netif/guard/default/good"
    BAD = "/var/lib/netif/guard/default/bad"
    PROBE = "/var/lib/netif/probe.json"


    def finding(key, text):
        print(f"FINDING {key} {text}")


    def status():
        code, out = host.execute("cat /run/netif/guard/status.json")
        return json.loads(out) if code == 0 and out.strip() else {"outcome": "none"}


    def outcome():
        return status()["outcome"]


    def link_of(name):
        return host.execute(f"readlink {name}")[1].strip() or "none"


    def system(name):
        return "/run/booted-system" + (f"/specialisation/{name}" if name else "")


    def bundle(name):
        return host.succeed(f"grep -o '/nix/store/[a-z0-9]*-netif-bundle' {system(name)}/etc/systemd/system/ifstate.service | head -n1").strip()


    def switch(name):
        code, output = host.execute(f"systemctl reset-failed ifstate.service; {system(name)}/bin/switch-to-configuration test 2>&1")
        return code, output


    def rule(conf):
        host.succeed(f"mkdir -p /var/lib/netif && echo '{json.dumps(conf)}' > {PROBE}")


    def no_rule():
        host.succeed(f"rm -f {PROBE}")


    def has(dev, address):
        return host.execute(f"ip -4 -o addr show dev {dev} | grep -F ' {address}/' >/dev/null")[0] == 0


    def up(dev):
        return host.execute(f"ip -o link show dev {dev} | grep -F 'state UP' >/dev/null")[0] == 0


    def net_state():
        one = "old" if has("eth1", "192.168.1.2") and up("eth1") else "CHANGED"
        two = "old" if has("eth2", "192.168.2.2") and up("eth2") else "CHANGED"
        return f"eth1={one} eth2={two}"


    def deploy_reachable():
        """The deploy address answers the deploy side (gw pings it)."""
        return gw.execute("ping -c1 -W2 192.168.1.2 >/dev/null")[0] == 0


    def outage(machine, on):
        machine.succeed(f"ip link set eth1 {'down' if on else 'up'}")
        if not on:
            machine.succeed("systemctl restart ifstate.service")


    def reset():
        """All gateways up, main behaviour, the booted network committed."""
        outage(gw, False)
        outage(gw2, False)
        no_rule()
        host.succeed(f"rm -f {BAD} /var/lib/netif/guard/default/pending")
        host.execute("ip neigh flush dev eth1; ip neigh flush dev eth2")
        code = -1
        for _ in range(4):
            code, _output = switch(None)
            if code == 0 and outcome() == "committed":
                return True
            time.sleep(3)
        finding("RESET-FAIL", f"rc={code} outcome={outcome()} {net_state()}")
        return False


    start_all()
    for machine in [gw, gw2, host]:
        machine.wait_for_unit("multi-user.target", timeout=240)

    first = link_of(GOOD)
    with subtest("boot"):
        print_versions(host, ["kernel", "ifstate"])
        assert outcome() == "committed", status()
        print(host.succeed("cat /run/netif/active/manifest.json"))
        print(host.succeed("systemctl cat ifstate.service | grep -E 'Exec|Timeout|Kill|Type|Remain'"))
        finding("BOOT", f"outcome={outcome()} good={first} {net_state()} deploy-address-answers={deploy_reachable()}")

    with subtest("netif1 gap: the deploy link breaks, the other gateway answers"):
        for name in ["brokendeploy", "deploydown"]:
            reset()
            before = deploy_reachable()
            code, output = switch(name)
            second = host.execute("arping -c1 -w2 -I eth2 192.168.2.1 >/dev/null")[0] == 0
            finding("NETIF-1", f"main rules, switch {name}: rc={code} outcome={outcome()} good-is-new={link_of(GOOD) == bundle(name)} {net_state()} deploy-address-answered-before={before} answers-after={deploy_reachable()} second-gateway-answers={second}")
            print(host.succeed("journalctl -u ifstate.service -b --no-pager | grep 'netif-apply' | tail -n 3"))
        reset()
        code, output = switch("brokendeployt")
        finding("NETIF-1", f"CONTROL a declared TCP target on the deploy side, same break: rc={code} outcome={outcome()} {net_state()} deploy-address-answers={deploy_reachable()}")

    # rows: (id, what, outage on gw, outage on gw2, switch, wanted)
    # wanted: "pass" = rc 0; "back" = rc != 0 and the old network on both links
    ROWS = [
        ("R1a", "no change, deploy gateway down", True, False, None, "pass"),
        ("R1b", "no change, second gateway down", False, True, None, "pass"),
        ("R2a", "deploy link renumbered wrong", False, False, "brokendeploy", "back"),
        ("R2b", "deploy link set down", False, False, "deploydown", "back"),
        ("R3a", "second link renumbered wrong, worked before", False, False, "brokensecond", "back"),
        ("R3b", "second link set down, worked before", False, False, "seconddown", "back"),
        ("R4a", "second link set down, its gateway was down already", False, True, "seconddown", "pass"),
        ("R4b", "a good change while the second gateway is down", False, True, "more3", "pass"),
        ("R4c", "second link renumbered wrong, its gateway was down already", False, True, "brokensecond", "info"),
        ("R6a", "deploy link renumbered wrong during a deploy-gateway outage", True, False, "brokendeploy", "back"),
        ("R6b", "deploy link set down during a deploy-gateway outage", True, False, "deploydown", "back"),
        ("R6c", "a good change during a deploy-gateway outage", True, False, "more4", "info"),
    ]
    RULES = [
        ("main", None),
        ("strict", {"rule": "strict"}),
        ("beforeafter", {"rule": "beforeafter"}),
        ("hybrid", {"rule": "hybrid", "deploy": ["eth1"], "optional": ["eth3"]}),
        ("hybrid+nochange", {"rule": "hybrid", "deploy": ["eth1"], "optional": ["eth3"], "nochange_ok": True}),
    ]
    TABLE = {}

    with subtest("netif1 decision table"):
        for rule_name, conf in RULES:
            for row, what, out1, out2, name, wanted in ROWS:
                if not reset():
                    TABLE[(rule_name, row)] = "RESET-FAIL"
                    continue
                if conf:
                    rule(conf)
                    # the active bundle must be proven under this rule set too
                    switch(None)
                if out1:
                    outage(gw, True)
                if out2:
                    outage(gw2, True)
                host.execute("ip neigh flush dev eth1; ip neigh flush dev eth2")
                time.sleep(1)
                code, output = switch(name)
                state = net_state()
                if wanted == "pass":
                    right = code == 0
                elif wanted == "back":
                    right = code != 0 and state == "eth1=old eth2=old"
                else:
                    right = None
                mark = "INFO" if right is None else ("RIGHT" if right else "WRONG")
                TABLE[(rule_name, row)] = f"{mark} rc={code} {outcome()}"
                finding("NETIF-1-TABLE", f"rule={rule_name} row={row} ({what}) want={wanted}: {mark} rc={code} outcome={outcome()} {state} good-is-first={link_of(GOOD) == first}")
        # first boot: no active bundle, no last good
        for rule_name, conf in RULES:
            for row, out2, name in [("R5a", False, None), ("R5b", True, None), ("R5c", False, "brokendeploy")]:
                reset()
                if conf:
                    rule(conf)
                if out2:
                    outage(gw2, True)
                host.succeed(f"rm -f {GOOD} /run/netif/active /run/netif/guard/status.json")
                code, output = switch(name)
                finding("NETIF-1-TABLE", f"rule={rule_name} row={row} (first boot: no last good, no before; second-gw-down={out2}; switch={name}): rc={code} outcome={outcome()} {net_state()} good-recorded={link_of(GOOD) != 'none'}")
                TABLE[(rule_name, row)] = f"INFO rc={code} {outcome()}"
                host.succeed(f"mkdir -p /var/lib/netif/guard/default && ln -sfn {first} {GOOD}")
        reset()
        print("FINDING NETIF-1-SUMMARY rows: " + " ".join(r[0] for r in ROWS) + " R5a R5b R5c")
        for rule_name, _conf in RULES:
            cells = [f"{r[0]}={TABLE.get((rule_name, r[0]), '?')}" for r in ROWS] + [f"{r}={TABLE.get((rule_name, r), '?')}" for r in ["R5a", "R5b", "R5c"]]
            print(f"FINDING NETIF-1-SUMMARY {rule_name}: " + " | ".join(cells))

    with subtest("netif11 netif9: a no-change deploy during an outage; nothing re-proves after undecided"):
        reset()
        outage(gw, True)
        outage(gw2, True)
        host.execute("ip neigh flush dev eth1; ip neigh flush dev eth2")
        code, output = switch(None)
        finding("NETIF-11", f"no-change deploy, both gateways down (main rules): rc={code} outcome={outcome()} {net_state()}")
        print("FINDING NETIF-11 switch-to-configuration output:\n" + output[-1200:])
        finding("NETIF-11", f"ifstate.service after it: {host.execute('systemctl is-failed ifstate.service')[1].strip()} system state: {host.execute('systemctl is-system-running')[1].strip()}")
        reset()
        outage(gw, True)
        outage(gw2, True)
        host.execute("ip neigh flush dev eth1; ip neigh flush dev eth2")
        code, output = switch("more3")
        finding("NETIF-11", f"a good change during the outage: rc={code} outcome={outcome()} new-address-applied={has('eth1', '192.168.1.3')}")
        outage(gw, False)
        outage(gw2, False)
        host.wait_until_succeeds("arping -c1 -w2 -I eth1 192.168.1.1", timeout=60)
        time.sleep(30)
        timers = " ".join(host.execute("systemctl list-timers --all --no-pager | grep -E 'netif|ifstate'")[1].split()) or "none"
        finding("NETIF-11", f"30 s after the outage ended, nothing done: outcome={outcome()} new-address-applied={has('eth1', '192.168.1.3')} ifstate.service={host.execute('systemctl is-failed ifstate.service')[1].strip()} netif/ifstate timers={timers} running-generation-wants={bundle('more3')} active={link_of('/run/netif/active')}")
        code = host.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
        finding("NETIF-11", f"CONTROL one manual restart: rc={code} outcome={outcome()} new-address-applied={has('eth1', '192.168.1.3')}")

    with subtest("netif4: a rollback keeps the new static DNS"):
        for fix in [False, True]:
            reset()
            host.succeed("rm -f /var/lib/netif/probe-dnsfix" if not fix else "touch /var/lib/netif/probe-dnsfix")
            switch(None)
            time.sleep(2)
            before = host.execute("resolvectl dns eth1")[1].strip()
            code, output = switch("dnsbad")
            time.sleep(3)
            after = host.execute("resolvectl dns eth1")[1].strip()
            etc = host.execute("cat /etc/netif/dns/eth1.dns")[1].strip()
            act = host.execute("cat /run/netif/active/dns/eth1.dns")[1].strip()
            finding("NETIF-4", f"fix(dns in the bundle)={fix}: switch dnsbad rc={code} outcome={outcome()} {net_state()} | resolved before: [{before}] | after the rollback: [{after}] | /etc/netif/dns/eth1.dns={etc} | active bundle dns={act}")
        host.succeed("rm -f /var/lib/netif/probe-dnsfix")

    with subtest("netif5: the transaction is interrupted"):
        for label, conf, sig in [("main", None, "stop"), ("fix5", {"fix5": True}, "stop"), ("fix5", {"fix5": True}, "kill")]:
            reset()
            if conf:
                rule(conf)
                switch(None)
            stale = outcome()
            host.execute("systemctl reset-failed ifstate.service; systemctl stop probe-switch.service; systemctl reset-failed probe-switch.service")
            host.succeed(f"systemd-run --unit probe-switch {system('badboth')}/bin/switch-to-configuration test")
            seen = seconds_until(host, "ip -4 -o addr show dev eth1 | grep -F ' 192.168.7.2/' >/dev/null", limit=60, interval=0.2)
            time.sleep(1)
            began = time.time()
            if sig == "stop":
                host.execute("systemctl stop ifstate.service")
            else:
                host.execute("systemctl kill --signal=SIGKILL ifstate.service")
            took = round(time.time() - began, 1)
            time.sleep(3)
            finding("NETIF-5", f"{label}, {sig}: the signal returned after {took} s; the switch unit: {host.execute('systemctl show -p Result,ExecMainStatus probe-switch.service')[1].split()}")
            host.execute("systemctl stop probe-switch.service")
            pend = host.execute("cat /var/lib/netif/guard/default/pending")[1].strip() or "none"
            finding("NETIF-5", f"{label}, {sig} of ifstate.service {seen} s into the transaction of a bad bundle (status before: {stale}): outcome={outcome()} status.bundle-is-bad-bundle={status().get('bundle') == bundle('badboth')} active-is-bad-bundle={link_of('/run/netif/active') == bundle('badboth')} {net_state()} bad-address-live={has('eth1', '192.168.7.2')} deploy-address-answers={deploy_reachable()} pending-mark={pend} bad-marked={host.execute(f'test -e {BAD}')[0] == 0} unit={host.execute('systemctl is-failed ifstate.service')[1].strip()}")
            print(host.succeed("journalctl -u ifstate.service -b --no-pager | grep -v ifstatecli | tail -n 6"))
            if sig == "kill":
                code = host.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
                finding("NETIF-5", f"{label}, the next start after the kill: rc={code} outcome={outcome()} {net_state()} deploy-address-answers={deploy_reachable()} pending-mark={host.execute('cat /var/lib/netif/guard/default/pending')[1].strip() or 'none'}")
                print(host.succeed("journalctl -u ifstate.service -b --no-pager | grep 'PROBE' | tail -n 3"))

    with subtest("netif2 netif9: a rollback that is only unclean"):
        reset()
        device = host.succeed("basename $(readlink /sys/class/net/eth3/device)").strip()
        host.succeed(f"echo {device} > /sys/bus/virtio/drivers/virtio_net/unbind")
        finding("NETIF-2", f"eth3 ({device}) unbound: present={host.execute('test -e /sys/class/net/eth3')[0] == 0}")
        code, output = switch("more3")
        finding("NETIF-9", f"a good change (one more address) with a declared NIC missing: rc={code} outcome={outcome()} address-applied={has('eth1', '192.168.1.3')} good-is-first={link_of(GOOD) == first} good-is-new={link_of(GOOD) == bundle('more3')} deploy-address-answers={deploy_reachable()}")
        for label, conf in [("main", None), ("fix2", {"fix2": True})]:
            host.succeed(f"rm -f {BAD}")
            if conf:
                rule(conf)
            code, output = switch("badboth")
            gws = host.execute("arping -c1 -w2 -I eth1 192.168.1.1 >/dev/null && arping -c1 -w2 -I eth2 192.168.2.1 >/dev/null")[0] == 0
            finding("NETIF-2", f"{label}: bad change, rollback with the NIC missing: rc={code} outcome={outcome()} {net_state()} gateways-answer={gws} deploy-address-answers={deploy_reachable()} bad-marked={host.execute(f'test -e {BAD}')[0] == 0} failedWithLastGood={status().get('failedWithLastGood')} more3-address-kept={has('eth1', '192.168.1.3')}")
            code = host.execute("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")[0]
            finding("NETIF-2", f"{label}: the next start of the same bad generation: rc={code} outcome={outcome()} {net_state()}")
        no_rule()

    print("NETIF_PROBE_GUARD_OK")
  '';
}
