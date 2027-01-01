# People on the clan's tailnet (specs/headscale.md §13, D301): who reaches
# what, by Headscale's policy, by the machines' own gates and by Kubernetes.
#
#   alpha     k3s server; its API admits the groups super-admin and developer
#   mon       the monitoring server, Grafana at https://grafana.tail.test;
#             another page on port 443 of every address, as a web front has
#   boss      a device of ann, super-admin
#   dev       a device of dan, developer
#   stranger  a device of sam, whose group reaches Grafana's port and has no
#             role there, and nothing else
{lib, ...}: let
  base = import ../../../../lib/kube-cluster/tests/vm/tailnet-base.nix {
    inherit lib;
    distro = "k3s";
    servers = ["alpha"];
    workers = [];
    guests = ["boss" "dev" "mon" "stranger"];
  };
  own = {
    ipv4 = "192.168.90.1";
    ipv6 = "fd00:90::1";
  };
  grafana = "grafana.tail.test";
  pageCerts = pkgs:
    pkgs.runCommand "grafana-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=${grafana}' \
        -addext "subjectAltName=DNS:${grafana}"
    '';
  pod = name: spec: {
    apiVersion = "v1";
    kind = "Pod";
    metadata = {inherit name;};
    spec =
      {
        terminationGracePeriodSeconds = 1;
        containers = [
          ({
              name = "main";
              image = "busybox:1.36.1";
              command = ["sleep" "infinity"];
            }
            // spec.container or {})
        ];
      }
      // removeAttrs spec ["container"];
  };
  objects = {
    plain = pod "plain" {};
    privileged = pod "privileged" {container.securityContext.privileged = true;};
    host-path = pod "host-path" {
      volumes = [
        {
          name = "host";
          hostPath.path = "/";
        }
      ];
    };
    host-network = pod "host-network" {hostNetwork = true;};
    # what stays open in a namespace a developer may change
    mounts-secret = pod "mounts-secret" {
      container.volumeMounts = [
        {
          name = "secret";
          mountPath = "/secret";
        }
      ];
      volumes = [
        {
          name = "secret";
          secret.secretName = "app";
        }
      ];
    };
  };
in {
  clan = lib.recursiveUpdate base.clan {
    inventory.instances = {
      tailnet.roles = {
        server.machines.head.settings = {
          people = {
            super-admin = {
              users = ["ann"];
              reach = ["*"];
            };
            developer = {
              users = ["dan"];
              reach = ["machines:22" "tag:monitoring-server:443"];
            };
            guest = {
              users = ["sam"];
              reach = ["tag:monitoring-server:443"];
            };
          };
          names = {
            grafana = ["mon"];
            kube = ["alpha"];
            either = ["alpha" "mon"];
          };
          extraRecords = [
            {
              name = "fixed.tail.test";
              type = "A";
              value = "192.0.2.77";
            }
          ];
        };
        client.machines = {
          boss.settings.user = "ann";
          dev.settings.user = "dan";
          # a tag of its own: with it a machine reaches the other machines
          alpha.settings.tags = ["tag:probe"];
          stranger.settings.user = "sam";
        };
      };
      k3s.roles.server.settings = {
        network.people = ["super-admin" "developer"];
        developers = ["dan"];
      };
      monitoring = {
        module.name = "monitoring";
        module.input = "self";
        roles.server.machines.mon.settings = {
          tailnetAddress = own;
          grafana.https = {
            hostname = grafana;
            roles = {
              super-admin = "Admin";
              developer = "Viewer";
            };
            certFile = "/etc/grafana-test/cert.pem";
            keyFile = "/etc/grafana-test/key.pem";
          };
        };
      };
    };
  };
  nodes = let
    ssh.services.openssh.enable = true;
    person = name: {pkgs, ...}: {
      imports = [base.nodes.${name} ssh];
      security.pki.certificateFiles = ["${pageCerts pkgs}/cert.pem"];
      environment.systemPackages = [pkgs.curl pkgs.kubectl];
      environment.etc = lib.mapAttrs' (file: object: lib.nameValuePair "objects/${file}.json" {text = builtins.toJSON object;}) objects;
    };
  in
    base.nodes
    // {
      alpha = {
        config,
        pkgs,
        ...
      }: {
        imports = [base.nodes.alpha ssh];
        environment.systemPackages = [pkgs.openssl pkgs.curl];
        # the generator itself, with the user the cluster was built for
        environment.etc."developer/generate".text =
          lib.replaceStrings ["$(openssl rand -hex 8)"] ["$suffix"]
          config.clan.core.vars.generators.kube-developer-dan-k3s.script;
      };
      boss = person "boss";
      dev = person "dev";
      stranger = person "stranger";
      mon = {pkgs, ...}: {
        imports = [base.nodes.mon ssh];
        virtualisation.memorySize = 2048;
        environment.systemPackages = [pkgs.curl];
        # as a developer's login would be
        users.users.visitor.isNormalUser = true;
        environment.etc = {
          "grafana-test/cert.pem".source = "${pageCerts pkgs}/cert.pem";
          "grafana-test/key.pem" = {
            source = "${pageCerts pkgs}/key.pem";
          };
        };
        networking.firewall.allowedTCPPorts = [443];
        systemd.services.front = {
          wantedBy = ["multi-user.target"];
          script = ''
            mkdir -p /run/front && echo the-public-front > /run/front/index.html
            exec ${lib.getExe pkgs.python3} -m http.server --bind :: --directory /run/front 443
          '';
        };
      };
    };

  testScript =
    base.script
    + ''
      import time

      at = {}
      with subtest("machines join with their tags, devices with their person's key"):
          for machine in [alpha, mon]:
              at[machine.name] = join(machine, key_of(machine.name))
          for machine, user in [(boss, "ann"), (dev, "dan"), (stranger, "sam")]:
              at[machine.name] = join(machine, head.succeed(f"headscale auth keys create {user} --expiry 1h").strip())
          owners = {node["name"]: node["owner"] for node in json.loads(head.succeed("headscale nodes list -o json"))}
          assert [owners[name]["tags"] for name in ("boss", "dev", "stranger")] == [None] * 3 or not any(owners[name]["tags"] for name in ("boss", "dev", "stranger")), owners
          ready(alpha, ["alpha"])
          for unit in ("grafana", "nginx", "monitoring-announce", "front"):
              mon.wait_for_unit(f"{unit}.service", timeout=180)

      def resolves(machine, name, family="v4"):
          return machine.execute(f"getent ahosts{family} {name}.tail.test | awk '{{print $1}}' | sort -u")[1].split()

      with subtest("a name has the addresses of a machine of its list"):
          for name, machine in [("grafana", "mon"), ("kube", "alpha"), ("either", "alpha")]:
              dev.wait_until_succeeds(f"getent ahostsv4 {name}.tail.test | grep -wF {at[machine][0]}", timeout=90)
              dev.wait_until_succeeds(f"getent ahostsv6 {name}.tail.test | grep -wF {at[machine][1]}", timeout=30)
          assert resolves(dev, "fixed") == ["192.0.2.77"], "the fixed record is gone"

      with subtest("SSH: developers to the machines, nobody to a person's device but a super-admin"):
          for name in ("alpha", "mon"):
              for address in at[name]:
                  assert opens(boss, address, 22), f"boss does not reach {name}"
                  assert opens(dev, address, 22), f"dev does not reach {name}"
                  assert not opens(stranger, address, 22), f"stranger reaches {name}"
          for address in at["dev"] + at["stranger"]:
              assert opens(boss, address, 22), "a super-admin reaches everything"
          for machine in [dev, stranger, alpha, mon]:
              for name in {"boss", "dev", "stranger"} - {machine.name}:
                  for address in at[name]:
                      assert not opens(machine, address, 22), f"{machine.name} reaches the device {name}"

      with subtest("the API port: the policy and the server's own table agree"):
          boss.wait_until_succeeds(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{at['alpha'][0]}/6443'", timeout=60)
          for address in at["alpha"]:
              assert opens(boss, address, 6443) and opens(dev, address, 6443), f"a person does not reach the API at {address}"
              assert not opens(stranger, address, 6443), "stranger reaches the API"
              for port in (2379, 10250, 9442, 9443):
                  assert not opens(dev, address, port), f"dev reaches {port}"
          for family, index in (("4", 0), ("6", 1)):
              people = alpha.succeed(f"nft list set {TABLE} people{family}")
              assert at["boss"][index] in people and at["dev"][index] in people, people
              assert at["stranger"][index] not in people and at["mon"][index] not in people, people
          # the table refuses by itself, and a reload fills it again
          alpha.succeed(f"nft flush set {TABLE} people4")
          assert not opens(dev, at["alpha"][0], 6443), "the table lets a device in that it does not know"
          alpha.succeed("systemctl reload nftables.service")
          dev.wait_until_succeeds(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{at['alpha'][0]}/6443'", timeout=30)

      with subtest("the developer's kubeconfig, from the generator"):
          tls = "/var/lib/rancher/k3s/server/tls"
          user = alpha.wait_until_succeeds(f"{KUBECTL} get clusterrolebinding clan-developer -o jsonpath='{{.subjects[*].name}}'", timeout=180).strip()
          assert user.startswith("clan-developer-dan-"), user
          alpha.succeed(f"mkdir -p /tmp/in/kube-pki-k3s /tmp/out && cp {tls}/client-ca.crt {tls}/client-ca.key {tls}/server-ca.crt /tmp/in/kube-pki-k3s/ && suffix={user.removeprefix('clan-developer-dan-')} in=/tmp/in out=/tmp/out bash /etc/developer/generate")
          assert alpha.succeed("cat /tmp/out/user") == user
          config = alpha.succeed("cat /tmp/out/kubeconfig.yaml")
          assert "current-context: dan@k3s" in config
          name = next(line for line in config.splitlines() if "server:" in line).split("//")[1].split(":")[0]
          dev.succeed(f"cat > /root/dan.yaml <<'EOF'\n{config}\nEOF")
          # the name on the tailnet, and the one the API's certificate has
          dev.succeed(f"KUBECONFIG=/root/dan.yaml kubectl config set-cluster k3s --server=https://kube.tail.test:6443 --tls-server-name={name}")

      DAN = "KUBECONFIG=/root/dan.yaml kubectl --request-timeout=15s"

      def may(what):
          # kubectl reads `nodes/proxy` as the node called proxy
          verb, resource, *more = what.split()
          resource, _, sub = resource.partition("/")
          flag = f"--subresource={sub}" if sub else ""
          code, out = dev.execute(f"{DAN} auth can-i {verb} {resource} {flag} {' '.join(more)} 2>/dev/null")
          assert out.strip() in ("yes", "no"), (what, out)
          return out.strip() == "yes"

      with subtest("what Kubernetes lets a developer do"):
          dev.wait_until_succeeds(f"{DAN} get nodes", timeout=120)
          for what in ["get nodes", "list namespaces", "list pods -A", "get pods/log -n apps", "create deployments.apps -n apps", "delete pods -n apps", "create pods/exec -n apps", "patch services -n apps"]:
              assert may(what), f"may not {what}"
          for what in [
              "get secrets -n apps", "list secrets -A", "create secrets -n apps", "watch secrets -A",
              "create clusterrolebindings.rbac.authorization.k8s.io", "create rolebindings.rbac.authorization.k8s.io -n apps", "create roles.rbac.authorization.k8s.io -n apps", "escalate clusterroles.rbac.authorization.k8s.io", "get clusterroles.rbac.authorization.k8s.io",
              "update nodes", "delete nodes", "get nodes/proxy", "create namespaces", "update namespaces", "delete namespaces",
              "create serviceaccounts/token -n apps", "impersonate users", "impersonate groups", "impersonate serviceaccounts -n apps",
              "create persistentvolumes", "create validatingadmissionpolicies.admissionregistration.k8s.io", "create customresourcedefinitions.apiextensions.k8s.io", "create certificatesigningrequests.certificates.k8s.io", "create '*'", "'*' '*'",
          ]:
              assert not may(what), f"may {what}"

      with subtest("a developer changes a namespace with the label, and never where a pod may be privileged"):
          alpha.succeed(f"{KUBECTL} create namespace apps && {KUBECTL} label namespace apps clan.lol/developers=allow")
          alpha.succeed(f"{KUBECTL} create namespace loose && {KUBECTL} label namespace loose clan.lol/developers=allow pod-security.kubernetes.io/enforce=privileged")
          alpha.succeed(f"{KUBECTL} label namespace kube-system clan.lol/developers=allow")
          alpha.succeed(f"{KUBECTL} -n apps create secret generic app --from-literal=word=of-the-app")
          alpha.wait_until_succeeds(f"{KUBECTL} -n apps get serviceaccount default && {KUBECTL} -n loose get serviceaccount default", timeout=60)

          def refused(namespace, object_, why):
              code, out = dev.execute(f"{DAN} -n {namespace} create -f /etc/objects/{object_}.json 2>&1")
              assert code != 0 and why in out, (namespace, object_, out)

          dev.succeed(f"{DAN} -n apps create -f /etc/objects/plain.json")
          refused("default", "plain", "clan.lol/developers=allow")
          refused("kube-system", "plain", "clan.lol/developers=allow")
          refused("loose", "plain", "root on its node")
          for object_ in ("privileged", "host-path", "host-network"):
              refused("apps", object_, "PodSecurity")
          # the same objects are fine for the admin: the policy is the developer's only
          alpha.succeed(f"{KUBECTL} -n loose run sample --image=busybox:1.36.1 --image-pull-policy=IfNotPresent -- sleep infinity")
          for namespace, what in [("apps", "plain"), ("loose", "sample")]:
              alpha.succeed(f"{KUBECTL} -n {namespace} wait --for=condition=Ready pod/{what} --timeout=120s")
          assert dev.succeed(f"{DAN} -n apps exec plain -- echo inside").strip() == "inside"
          code, out = dev.execute(f"{DAN} -n loose exec sample -- echo inside 2>&1")
          assert code != 0 and "root on its node" in out, out
          code, out = dev.execute(f"{DAN} -n loose delete pod sample 2>&1")
          assert code != 0 and "root on its node" in out, out

      with subtest("what stays open: a pod in such a namespace mounts its Secrets"):
          dev.succeed(f"{DAN} -n apps create -f /etc/objects/mounts-secret.json")
          dev.succeed(f"{DAN} -n apps wait --for=condition=Ready pod/mounts-secret --timeout=120s")
          print("FINDING " + dev.succeed(f"{DAN} -n apps exec mounts-secret -- cat /secret/word"))

      def page(machine, path, *more):
          """The answer of Grafana to a person's device: (code, body)."""
          out = machine.execute(f"curl -s -m 8 {' '.join(more)} -w '\\n%{{http_code}}' https://${grafana}{path}")[1]
          body, _, code = out.rpartition("\n")
          return code, body

      def role(machine, *more):
          code, body = page(machine, "/api/user/orgs", *more)
          return json.loads(body)[0]["role"] if code == "200" else code

      with subtest("Grafana by its name signs a person in by their device"):
          for family in ("-4", "-6"):
              boss.wait_until_succeeds(f"curl -sf {family} -m 8 https://${grafana}/api/user", timeout=90)
          print("FINDING " + page(boss, "/api/user")[1] + mon.execute("journalctl -b -u tailscale-nginx-auth --no-pager | tail -5")[1])
          assert json.loads(page(boss, "/api/user")[1])["login"] == "ann"
          assert json.loads(page(dev, "/api/user", "-6")[1])["login"] == "dan"
          assert role(boss) == "Admin" and role(dev) == "Viewer", (role(boss), role(dev))
          folder = "-X POST -H 'Content-Type: application/json' -d '{\"title\": \"by-a-person\"}'"
          answers = {
              what: (page(boss, path, *more)[0], page(dev, path, *more)[0])
              for what, path, more in [("people", "/api/org/users", []), ("new folder", "/api/folders", [folder]), ("data sources", "/api/datasources", []), ("contact points", "/api/v1/provisioning/contact-points", [])]
          }
          print(f"FINDING Grafana by role, (Admin, Viewer): {answers}")
          assert answers["people"] == ("200", "403") and answers["new folder"] == ("200", "403"), answers

      with subtest("who has no role gets 403, and so does a machine"):
          assert opens(stranger, at["mon"][0], 443), "control: sam's group reaches the port"
          assert page(stranger, "/")[0] == "403", page(stranger, "/")
          assert opens(alpha, at["mon"][0], 443), "control: alpha's own tag reaches the port"
          code = alpha.succeed(f"curl -sk -m 8 -o /dev/null -w '%{{http_code}}' --resolve ${grafana}:443:{at['mon'][0]} https://${grafana}/").strip()
          assert code == "403", code

      FORGED = [f"-H '{name}: {value}'" for name, value in [("X-Webauth-User", "ann"), ("X-Webauth-Role", "Admin"), ("X-Webauth-Login", "ann"), ("X_Webauth_User", "ann"), ("X_Webauth_Role", "Admin"), ("Tailscale-User", "ann"), ("Remote-Addr", "{boss}"), ("X-Forwarded-For", "{boss}"), ("X-Real-Ip", "{boss}"), ("Expected-Tailnet", "")]]
      FORGED = [header.replace("{boss}", at["boss"][0]) for header in FORGED]

      with subtest("a forged header changes nothing"):
          assert role(dev, *FORGED) == "Viewer" and json.loads(page(dev, "/api/user", *FORGED)[1])["login"] == "dan"
          assert page(stranger, "/", *FORGED)[0] == "403"
          assert page(dev, "/auth", *FORGED)[0] == "404", "the helper's own path answers"

      with subtest("the helper takes this tailnet and refuses another"):
          def helper(tailnet):
              """What nginx asks it, for ann's device."""
              return mon.succeed(f"curl -s -m 8 -o /dev/null -w '%{{http_code}}' --unix-socket /run/tailscale-nginx-auth/tailscale-nginx-auth.sock -H 'Remote-Addr: {at['boss'][0]}' -H 'Remote-Port: 40000' -H 'Expected-Tailnet: {tailnet}' http://localhost/").strip()

          expected = "${lib.removePrefix "grafana." grafana}."
          assert f'Expected-Tailnet "{expected}"' in mon.succeed("cat $(systemctl show -p ExecStart --value nginx | grep -o '/nix/store/[^ ]*nginx.conf' | head -1) /etc/nginx/nginx.conf 2>/dev/null || true"), "nginx names another tailnet"
          answers = {tailnet: helper(tailnet) for tailnet in (expected, "other.test.", expected.rstrip("."))}
          print(f"FINDING the helper by tailnet: {answers}")
          assert answers[expected] == "204" and answers["other.test."] == "403", answers

      with subtest("a user of the monitoring server does not get in by a header"):
          socket = "--unix-socket /run/grafana/grafana.sock http://localhost/api/user"
          header = "-H 'X-Webauth-User: ann' -H 'X-Webauth-Role: Admin'"
          assert json.loads(mon.succeed(f"curl -s -m 8 {header} {socket}"))["login"] == "ann", "control: Grafana believes who may open its socket"
          assert mon.execute(f"runuser -u visitor -- curl -s -m 8 {header} {socket}")[0] == 7, "a local user opens Grafana's socket"
          assert mon.execute("runuser -u visitor -- curl -s -m 8 --unix-socket /run/tailscale-nginx-auth/tailscale-nginx-auth.sock http://localhost/")[0] == 7
          for address in ("${own.ipv4}", "[${own.ipv6}]"):
              code = mon.succeed(f"runuser -u visitor -- curl -sk -m 8 {' '.join(FORGED)} -o /dev/null -w '%{{http_code}}' https://{address}:3443/api/user").strip()
              assert code in ("401", "403"), code
          listeners = mon.succeed("ss -tlnpH | grep grafana || true")
          assert not listeners.strip(), listeners

      with subtest("Grafana is on the tailnet only, and its old port is closed"):
          for machine in [boss, dev]:
              for address in at["mon"] + ["${own.ipv4}"]:
                  assert not opens(machine, address, 3000), "port 3000 answers"
          # the other links have the other page
          for address in ("192.168.1.5", "[2001:db8:1::5]"):
              assert "the-public-front" in stranger.succeed(f"curl -s -m 5 http://{address}:443/"), "control: the public page"
              assert stranger.execute(f"curl -sk -m 5 https://{address}:443/")[0] != 0, "Grafana on the public address"
              assert stranger.execute(f"curl -sk -m 5 https://{address}:3443/")[0] != 0, "Grafana's port on the public address"
              # by the right name too: SNI and Host
              for port in (443, 3443):
                  assert stranger.execute(f"curl -sk -m 5 --resolve ${grafana}:{port}:{address} https://${grafana}:{port}/")[0] != 0, f"Grafana by name on {address} port {port}"
              assert stranger.execute(f"curl -s -m 5 -H 'Host: ${grafana}' http://{address}:80/")[0] in (7, 28), "something answers port 80"
              assert "the-public-front" in stranger.succeed(f"curl -s -m 5 -H 'Host: ${grafana}' http://{address}:443/"), "another page by the Host header"
          # nginx listens on the declared addresses and on nothing wider
          listens = {line.split()[3].rsplit(":", 1)[0] for line in mon.succeed("ss -tlnpH | grep '\"nginx\"'").splitlines()}
          print(f"FINDING nginx listens on {listens}")
          assert listens - {"127.0.0.1", "[::1]"} == {"${own.ipv4}", "[${own.ipv6}]"}, listens
          # and a neighbour that sends to the declared address over the uplink
          stranger.succeed("ip route add ${own.ipv4}/32 via 192.168.1.5")
          for port in (3000, 3443):
              assert not opens(stranger, "${own.ipv4}", port), f"{port} answers the uplink"

      with subtest("without the helper nobody is let in, and root has the admin's login"):
          mon.succeed("systemctl stop tailscale-nginx-auth.socket tailscale-nginx-auth.service")
          assert page(boss, "/api/user")[0] == "500", page(boss, "/api/user")
          password = "$(cat $(find -L /run/secrets /run/secrets.d /etc/secrets -path '*monitoring-grafana/admin-password' 2>/dev/null | head -1))"
          assert json.loads(mon.succeed(f"curl -s -m 8 -u \"admin:{password}\" {socket}"))["login"] == "admin"
          mon.succeed("systemctl start tailscale-nginx-auth.socket")
          boss.wait_until_succeeds("curl -sf -m 8 https://${grafana}/api/user", timeout=30)

      with subtest("a person's device that is gone leaves the table"):
          number = next(node["id"] for node in json.loads(head.succeed("headscale nodes list -o json")) if node["name"] == "dev")
          head.succeed(f"headscale nodes delete {number} --force")
          alpha.wait_until_succeeds(f"! nft list set {TABLE} people4 | grep -wF {at['dev'][0]}", timeout=90)
          assert opens(boss, at["alpha"][0], 6443), "the other device is out too"

      with subtest("a name moves when its machine is gone, and stays after"):
          started = time.monotonic()
          alpha.shutdown()
          boss.wait_until_succeeds(f"getent ahostsv4 either.tail.test | grep -wF {at['mon'][0]}", timeout=180)
          print(f"FINDING the name moved after {time.monotonic() - started:.0f} s")
          assert resolves(boss, "kube") == [at["alpha"][0]], "a name without a connected machine keeps its last"
          head.succeed("systemctl restart headscale.service")
          time.sleep(25)
          assert resolves(boss, "either") == [at["mon"][0]], "the name did not stay"

      print("TAILNET_PEOPLE_OK")
    '';
}
