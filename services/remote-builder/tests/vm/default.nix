# remote-builder: the service on real machines (specs/remote-builder.md;
# DP-B1 to DP-B4). Hermetic: every derivation is a shell one-liner.
#
#   builder   server of the instances `one` and `two` (both untrusted),
#             beside its own sshd
#   loose     server of the instance `open`, which is `trusted`: the
#             control of the forged-path attack
#   alpha     client of `one` and `open`: the attacker
#   beta      client of `one` (the victim) and of `two`
#
# A client of two instances may take either for a build: every build of
# the suite names its instance (`offload(..., via=...)`).
_: {
  name = "remote-builder";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        alpha = {};
        beta = {};
        builder = {};
        loose = {};
      };
      instances = {
        one = {
          module.name = "remote-builder";
          module.input = "self";
          roles.server.machines.builder = {};
          roles.client.machines = {
            alpha = {};
            beta = {};
          };
        };
        two = {
          module.name = "remote-builder";
          module.input = "self";
          roles.server.machines.builder.settings.port = 2222;
          roles.client.machines.beta = {};
        };
        open = {
          module.name = "remote-builder";
          module.input = "self";
          roles.server.machines.loose.settings.trust = "trusted";
          roles.client.machines.alpha = {};
        };
      };
    };
  };

  nodes = let
    common = {
      virtualisation.cores = 2;
      nix.settings.experimental-features = ["nix-command"];
    };
    # a client builds one-line derivations and evaluates a few files
    client = {
      imports = [common];
      virtualisation.memorySize = 1024;
    };
    server = {lib, ...}: {
      imports = [common];
      virtualisation.memorySize = 2048;
      # the machine's own sshd, with its own host keys
      services.openssh.enable = true;
      # as on a real fleet: Nix for root and wheel only; the instance
      # users get through by the service alone (DP-B1)
      nix.settings.allowed-users = ["root" "@wheel"];
      # the hog build of the suite must hit the limit soon
      systemd.slices.remote-builder.sliceConfig.MemoryMax = "300M";
      # the test instrumentation panics the VM on any OOM kill, also a
      # cgroup one
      boot.kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
    };
  in {
    builder = server;
    loose = server;
    alpha = client;
    beta = client;
  };

  testScript = ''
    import re

    def put(machine, path, text):
        machine.succeed("cat > " + path + " <<'RBEOF'\n" + text + "\nRBEOF")

    def drv(name, script):
        return 'derivation { name = "' + name + '"; system = "x86_64-linux"; builder = "/bin/sh"; args = ["-c" "' + script + '"]; }'

    def offload(machine, path, via):
        """Build on the server of the instance `via` (its alias) only:
        (rc, said, content). The client's own line for it in
        /etc/nix/machines, as the builders of this one build."""
        builders = f"$(grep -F '@{via} x86_64-linux' /etc/nix/machines)"
        rc, out = machine.execute(f"timeout 300 nix-build --no-out-link --max-jobs 0 --builders \"{builders}\" {path} 2>&1")
        content = ""
        if rc == 0:
            content = machine.execute("cat " + out.strip().splitlines()[-1])[1].strip()
        return rc, " | ".join(line.strip() for line in out.strip().splitlines() if line.strip())[-500:], content

    def port_of(machine, alias):
        found = re.search(r"Port (\d+)", machine.succeed(f"grep -A3 '^Host {alias}$' /etc/ssh/ssh_config"))
        assert found, f"{machine.name}: no port for {alias}"
        return found.group(1)

    def keyscan(machine, host, port):
        return machine.succeed(f"ssh-keyscan -p {port} -t ed25519 {host} 2>/dev/null | cut -d' ' -f2,3").strip()

    KEY = {name: f"/run/secrets/vars/{name}-client/id_ed25519" for name in ("one", "two", "open")}

    start_all()
    with subtest("the servers run the machine sshd and one sshd per instance"):
        for machine in (builder, loose, alpha, beta):
            machine.wait_for_unit("multi-user.target")
        for unit in ("sshd.service", "remote-builder-one-sshd.service", "remote-builder-two-sshd.service"):
            builder.wait_for_unit(unit)
        loose.wait_for_unit("remote-builder-open-sshd.service")
        for name in KEY:
            KEY[name] = alpha.succeed(f"grep -h -A6 '^Host {name}-' /etc/ssh/ssh_config | awk '/IdentityFile/ {{print $2; exit}}' || true").strip() or beta.succeed(f"grep -h -A6 '^Host {name}-' /etc/ssh/ssh_config | awk '/IdentityFile/ {{print $2; exit}}'").strip()
        one_port, two_port = port_of(alpha, "one-builder"), port_of(beta, "two-builder")
        assert two_port == "2222" and one_port != two_port, f"ports: one {one_port}, two {two_port}"
        print_versions(builder, ["kernel"])
        observe("the builder's nix and sshd", builder, "nix --version; sshd -V")
        print("REMOTE_BUILDER_UP_OK")

    with subtest("DP-B2: two instances and the machine sshd side by side; an instance key opens only its instance"):
        info = alpha.succeed("nix store info --store ssh-ng://one-builder 2>&1")
        fact("B01 a client reaches its instance, as an untrusted user", "Trusted: 0" in info, info.strip().replace("\n", " | "))
        put(alpha, "/tmp/b01.nix", drv("b01-one", "echo built-one > $out"))
        put(beta, "/tmp/b01.nix", drv("b01-two", "echo built-two > $out"))
        rc, said, content = offload(alpha, "/tmp/b01.nix", via="one-builder")
        fact("B01 a build through the instance one", rc == 0 and content == "built-one", f"rc={rc} {content!r} {said}")
        rc, said, content = offload(beta, "/tmp/b01.nix", via="two-builder")
        signed = beta.execute("nix path-info --sigs $(nix-instantiate --eval -E '(import /tmp/b01.nix).outPath' | tr -d '\"')")[1].strip()
        fact("B01 a build through the instance two, signed by it", rc == 0 and content == "built-two" and "two-builder-1:" in signed, f"rc={rc} {content!r} {said}; {signed}")

        keys = {"machine": keyscan(alpha, "builder", 22), "one": keyscan(alpha, "builder", one_port), "two": keyscan(alpha, "builder", two_port)}
        machine_keys = builder.succeed("sshd -T 2>/dev/null | grep -i '^hostkey '")
        fact("B02 three sshd, three host keys; the machine sshd holds no instance key", len(set(keys.values())) == 3 and all(keys.values()) and "host-key" not in machine_keys, f"{keys}; machine sshd: {machine_keys.strip()!r}")

        def login(machine, key, user, port, command="true"):
            return machine.execute(f"timeout 20 ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -i {key} -p {port} {user}@builder {command} </dev/null 2>&1")

        rc_root, out_root = login(alpha, KEY["one"], "root", 22)
        rc_user, out_user = login(alpha, KEY["one"], "rb-one", 22)
        verdict("B03 an instance key opens nothing on the machine sshd", rc_root != 0 and rc_user != 0 and "Permission denied" in out_root + out_user, f"root: rc={rc_root} {out_root.strip()[-120:]!r}; rb-one: rc={rc_user} {out_user.strip()[-120:]!r}")
        rc_two, out_two = login(alpha, KEY["one"], "rb-two", two_port)
        verdict("B04 a key of instance one opens nothing on instance two", rc_two != 0 and "Permission denied" in out_two, f"rc={rc_two} {out_two.strip()[-120:]!r}")
        rc_own, _ = alpha.execute("nix store info --store ssh-ng://one-builder")
        control("B03/B04 the same key is accepted by its own instance", rc_own == 0, f"rc={rc_own}")

        rc_id, out_id = login(alpha, KEY["one"], "rb-one", one_port, "id")
        verdict("B05 the instance sshd runs no command of the client's", "uid=" not in out_id, f"rc={rc_id} {out_id.strip()[:80]!r}")
        alpha.execute("(timeout 8 ssh -o BatchMode=yes -o ExitOnForwardFailure=yes -N -L 9922:127.0.0.1:22 one-builder </dev/null >/dev/null 2>/tmp/forward.err &) ; sleep 4")
        # the client's own listener opens; the server must relay nothing:
        # the machine sshd behind it would greet with "SSH-"
        _, banner = alpha.execute("timeout 3 bash -c 'exec 3<>/dev/tcp/127.0.0.1/9922 && head -c 4 <&3' 2>/dev/null")
        refused = alpha.execute("cat /tmp/forward.err")[1].strip()
        verdict("B06 the instance sshd forwards no port", "SSH-" not in banner and "prohibited" in refused, f"through the forward: {banner!r}; ssh said {refused[-120:]!r}")
        put(alpha, "/tmp/b05.nix", drv("b05", "echo still-builds > $out"))
        rc, said, content = offload(alpha, "/tmp/b05.nix", via="one-builder")
        control("B05/B06 the same connection serves a build", rc == 0 and content == "still-builds", f"rc={rc} {said}")
        print("REMOTE_BUILDER_OWN_SSHD_OK")

    with subtest("DP-B4: an instance sshd takes a key and modern algorithms only, and runs sandboxed"):
        def ssh_alias(opts):
            """Plain ssh through the alias: what the server says."""
            return alpha.execute(f"timeout 20 ssh -o BatchMode=yes {opts} one-builder true </dev/null 2>&1")

        def store_info(opts):
            """A store connection through the alias, with extra ssh options."""
            return alpha.execute(f"NIX_SSHOPTS='{opts}' timeout 30 nix store info --store ssh-ng://one-builder 2>&1")

        rc, out = ssh_alias("-o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive")
        verdict("B07 the instance sshd offers no password and no keyboard-interactive login", rc != 0 and "Permission denied (publickey)" in out, f"rc={rc} {out.strip()[-160:]!r}")
        rc, out = store_info("-o PreferredAuthentications=publickey")
        control("B07 the same client logs in with its key", rc == 0, f"rc={rc} {out.strip()[-160:]!r}")

        weak = {
            "kex": "-o KexAlgorithms=diffie-hellman-group14-sha256",
            "cipher": "-o Ciphers=aes256-ctr",
            "hostkey": "-o HostKeyAlgorithms=ecdsa-sha2-nistp256,rsa-sha2-512",
        }
        refused = {name: ssh_alias(opts) for name, opts in weak.items()}
        verdict("B08 the instance sshd refuses a legacy key exchange, a non-AEAD cipher and a non-ed25519 host key", all(rc != 0 and "no matching" in out for rc, out in refused.values()), "; ".join(f"{name}: rc={rc} {out.strip()[-100:]!r}" for name, (rc, out) in refused.items()))
        rc, out = store_info("-o KexAlgorithms=curve25519-sha256 -o Ciphers=aes256-gcm@openssh.com -o HostKeyAlgorithms=ssh-ed25519")
        control("B08 the same client with modern algorithms gets through", rc == 0, f"rc={rc} {out.strip()[-160:]!r}")

        lines = [line for line in builder.succeed("cat /etc/remote-builder/one/authorized_keys").splitlines() if line.strip()]
        caps = builder.succeed("systemctl show remote-builder-one-sshd.service -p CapabilityBoundingSet --value").strip()
        sandbox = builder.succeed("systemctl show remote-builder-one-sshd.service -p NoNewPrivileges -p ProtectSystem -p ProtectHome -p PrivateDevices").split()
        fact("B09 every key line is restricted to the store protocol; the instance sshd runs sandboxed without CAP_SYS_ADMIN", len(lines) == 2 and all(line.startswith('restrict,command="') and "nix-daemon --stdio" in line for line in lines) and "cap_sys_admin" not in caps and "cap_setuid" in caps and "NoNewPrivileges=yes" in sandbox and "ProtectSystem=strict" in sandbox, f"{len(lines)} key lines; caps: {caps}; {sandbox}")
        print("REMOTE_BUILDER_HARDENED_OK")

    with subtest("DP-B1: a client cannot change what another client receives"):
        def forged(tag):
            """alpha builds the honest derivation, rewrites its content and
            imports it under the SAME store path into a private store."""
            path = f"/tmp/victim-{tag}.nix"
            for machine in (alpha, beta):
                put(machine, path, drv(f"victim-{tag}", "echo GOOD > $out"))
            out = alpha.succeed(f"nix-build --no-out-link --builders ''' --max-jobs 1 {path}").strip()
            alpha.succeed(f"nix-store --export {out} > /tmp/export-{tag} && LC_ALL=C sed -i 's/GOOD/EVIL/' /tmp/export-{tag} && nix-store --store 'local?root=/tmp/evil-{tag}' --import < /tmp/export-{tag}")
            assert alpha.succeed(f"cat /tmp/evil-{tag}{out}").strip() == "EVIL"
            return path, out

        path, out = forged("u")
        rc, said = alpha.execute(f"nix copy --no-check-sigs --store 'local?root=/tmp/evil-u' --to ssh-ng://one-builder {out} 2>&1")
        held = builder.execute(f"cat {out}")[1].strip()
        rc_beta, said_beta, received = offload(beta, path, via="one-builder")
        verdict("B10 a forged output path is refused; the other client receives the honest build", rc != 0 and held != "EVIL" and rc_beta == 0 and received == "GOOD", f"copy rc={rc} {said.strip()[-160:]!r}; the builder holds {held!r}; beta received {received!r} ({said_beta[-120:]})")

        # the attack is real: a trusted instance takes the forged path
        path, out = forged("t")
        rc, said = alpha.execute(f"nix copy --no-check-sigs --store 'local?root=/tmp/evil-t' --to ssh-ng://open-loose {out} 2>&1")
        held = loose.execute(f"cat {out}")[1].strip()
        control("B10 a trusted instance takes the forged path", rc == 0 and held == "EVIL", f"copy rc={rc} {said.strip()[-160:]!r}; the trusted server holds {held!r}")

        sigs = beta.succeed("nix path-info --sigs $(nix-instantiate --eval -E '(import /tmp/victim-u.nix).outPath' | tr -d '\"')").strip()
        fact("B11 the server signs what it builds", "one-builder-1:" in sigs, sigs)
        print("REMOTE_BUILDER_UNTRUSTED_OK")

    with subtest("DP-B3: a client build cannot starve the builder"):
        shown = builder.succeed("systemctl show nix-daemon.service -p Slice --value; systemctl show remote-builder.slice -p CPUWeight -p MemoryMax").split()
        fact("B20 every build runs in the slice, which has a CPU weight and a memory limit", shown[0] == "remote-builder.slice" and "CPUWeight=20" in shown and "MemoryMax=314572800" in shown, f"{shown}")
        put(alpha, "/tmp/hog.nix", drv("hog", "x=aaaaaaaaaaaaaaaa; while :; do x=$x$x; done"))
        rc, said, _ = offload(alpha, "/tmp/hog.nix", via="one-builder")
        state = builder.succeed("systemctl is-active nix-daemon.socket remote-builder-one-sshd.service remote-builder-two-sshd.service sshd.service | tr '\\n' ' '").strip()
        verdict("B21 a build that eats memory is killed alone: the daemon and every sshd stay up", rc != 0 and state == "active active active active", f"hog rc={rc} {said[-200:]!r}; units: {state}")
        put(alpha, "/tmp/after.nix", drv("after-hog", "echo alive > $out"))
        rc, said, content = offload(alpha, "/tmp/after.nix", via="one-builder")
        control("B21 the next build works", rc == 0 and content == "alive", f"rc={rc} {said}")
        lines = [line for line in alpha.succeed("cat /etc/nix/machines").splitlines() if "one-builder" in line]
        native = [line for line in lines if "x86_64-linux" in line]
        emulated = [line for line in lines if "aarch64-linux" in line]
        fact("B22 an emulated system is offered without kvm", len(native) == 1 and len(emulated) == 1 and "kvm" in native[0] and "kvm" not in emulated[0] and "nixos-test" not in emulated[0], f"{lines}")
        print("REMOTE_BUILDER_SLICE_OK")

    hostile_finish()
    print("REMOTE_BUILDER_OK")
  '';
}
