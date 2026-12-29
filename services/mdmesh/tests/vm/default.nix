# mdmesh: MDMesh behind an `ingress` instance on ANOTHER machine
# (specs/mdmesh.md; D212). Offline: the release's images come from the
# store, by the digests of the service's defaults.
#
#   gate    `ingress`, role `entry`: https://mdm.site.test, certificate
#           from a clan var
#   server  the containers. Its name is also the alias of the API's
#           container: the alias must win inside the network
#   client  a browser at home and an enrolled device; `outside` is its
#           second address, a client from anywhere else
{lib, ...}: let
  number = {
    client = 1;
    gate = 2;
    server = 3;
  };
  address = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  host = "mdm.site.test";
  outside = "192.168.1.77";
  certs = pkgs:
    pkgs.runCommand "mdmesh-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=${host}' \
        -addext "subjectAltName=DNS:${host}"
    '';
  # what the service's `openssl rand -hex` answers here
  fixed = "0123456789abcdef01234567";
  # pullImage arguments (nix-prefetch-docker, amd64)
  pulled = {
    postgres = {
      imageName = "docker.io/library/postgres";
      imageDigest = "sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328";
      hash = "sha256-h0FHspb5ysKYP31BBL/EInOjhQRIcXST1cKz6zos0Gk=";
      finalImageTag = "18.7-trixie";
    };
    server = {
      imageName = "ghcr.io/mdmesh-app/mdmesh-server";
      imageDigest = "sha256:e70960411dcb7f375da3215dbeef7d5ebf5cbc4e2153c94c35e014d6c3aa1d43";
      hash = "sha256-dcyn/BXMnkwSr/HILCSj6xJv93UmQo+6UCu6HwfH66k=";
      finalImageTag = "0.6.5";
    };
    supervisor = {
      imageName = "ghcr.io/mdmesh-app/mdmesh-supervisor";
      imageDigest = "sha256:aeaccd448c04336223b20241dba8fa52a14aeb37699048bd1174196f2436223c";
      hash = "sha256-+9xhyqlpj/qPfQh2tsFWai2YfauNe0qecJnvL3uHj2A=";
      finalImageTag = "0.6.5";
    };
    web = {
      imageName = "ghcr.io/mdmesh-app/mdmesh-web";
      imageDigest = "sha256:db7b71dcaab0d6dcc99fae604af6f6ce4d32094f849ffaebc497c573f267a7f2";
      hash = "sha256-tLzdxLR8V+Cm0oIpYOQ7HXOD6mAhud3VK4s0b2ODK3Q=";
      finalImageTag = "0.6.5";
    };
  };
in {
  name = "mdmesh";

  clan = {
    directory = ./.;
    test.useContainers = false;
    # here and not in `nodes`: the framework makes the vars from the clan
    machines = {
      gate = {pkgs, ...}: {
        clan.core.vars.generators."ingress-front-certificate-${host}" = {
          prompts = lib.mkForce {};
          script = lib.mkForce ''
            cp ${certs pkgs}/cert.pem "$out/certificate"
            cp ${certs pkgs}/key.pem "$out/key"
          '';
        };
      };
      # the generated password, known to the test
      server = {pkgs, ...}: {
        clan.core.vars.generators.mdmesh-demo.runtimeInputs = lib.mkForce [
          pkgs.coreutils
          (pkgs.writeShellScriptBin "openssl" "echo ${fixed}")
        ];
      };
    };
    inventory = {
      machines = {
        client = {};
        gate = {};
        server = {};
      };
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs ["gate" "server"] (name: {
            settings.links.lan = {
              interface = "eth1";
              static.ipv4 = ["${address.${name}}/24"];
              static.ipv6 = ["2001:db8:1::${toString number.${name}}/64"];
              ra = false;
            };
          });
        };
        home = {
          module.name = "site";
          module.input = "self";
          roles.host = {
            settings = {
              kind = "lan";
              links.node = "lan";
            };
            machines = lib.genAttrs ["gate" "server"] (_: {});
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              tags = ["public"];
              addresses.ipv4 = [address.gate];
              certificates.default = "var";
              limits.timeouts.read = 1800;
              middlewares.home.ipAllowList.sourceRange = ["${address.client}/32"];
            };
          };
        };
        demo = {
          module.name = "mdmesh";
          module.input = "self";
          roles.server.machines.server.settings = {
            hostname = host;
            ingress.tag = "public";
            console.middlewares = ["home"];
            apks.directory = "/etc/mdmesh/apks";
          };
        };
      };
    };
  };

  nodes = {
    gate = {pkgs, ...}: {environment.systemPackages = [pkgs.curl];};

    server = {pkgs, ...}: {
      environment = {
        systemPackages = [pkgs.curl];
        etc = {
          "mdmesh/apks/test.apk".text = "not really an apk\n";
          "mdmesh/private".text = "outside the directory\n";
        };
      };
      virtualisation = {
        memorySize = 4096;
        cores = 2;
        diskSize = 8192;
        # no registry here: each image from the store, by its tag (a
        # loaded archive has no registry digest)
        oci-containers.containers =
          lib.mapAttrs' (name: image:
            lib.nameValuePair "mdmesh-${name}" {
              image = lib.mkForce "${image.imageName}:${image.finalImageTag}";
              imageFile = pkgs.dockerTools.pullImage (image // {finalImageName = image.imageName;});
            })
          pulled;
      };
    };

    client = {pkgs, ...}: {
      security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
      networking = {
        hosts.${address.gate} = [host];
        # after its own address, which stays the one it sends from
        interfaces.eth1.ipv4.addresses = lib.mkAfter [
          {
            address = outside;
            prefixLength = 24;
          }
        ];
      };
      environment.systemPackages = [pkgs.curl pkgs.websocat];
    };
  };

  testScript = ''
    import hashlib
    import json

    SITE = "https://${host}"
    CLIENT = "${address.client}"
    SERVER = "${address.server}"
    OUTSIDE = "${outside}"
    PASSWORD = "${fixed}"


    def md5(text):
        return hashlib.md5(text.encode()).hexdigest().upper()


    def sql(query):
        return server.succeed(f'podman exec mdmesh-postgres psql -U mdmesh -d mdmesh -qAt -c "{query}"').strip()


    def post(path, body, args="-b /tmp/jar -c /tmp/jar"):
        return client.succeed(f"curl -s --max-time 30 {args} -H 'Content-Type: application/json' --data '{json.dumps(body)}' {SITE}{path}")


    def fetch(source, path, args=""):
        """The status one address gets; the path goes out as written."""
        return client.succeed(f"curl -s --max-time 30 --path-as-is --interface {source} {args} -o /tmp/body -w '%{{http_code}}' '{SITE}{path}'").strip()


    def login(user, password, args="-b /tmp/jar -c /tmp/jar"):
        return post("/rest/public/auth/login", {"login": user, "password": md5(password)}, args)


    start_all()
    gate.wait_for_unit("ingress-front.service")

    with subtest("the containers start and the database is seeded"):
        server.wait_for_unit("mdmesh-seed.service", timeout=420)
        running = [server.succeed(f"podman inspect -f '{{{{.State.Running}}}}' mdmesh-{name}").strip() for name in ["postgres", "server", "supervisor", "web"]]
        fact("MD01 four containers run and the database is seeded once", running == ["true"] * 4 and sql("SELECT count(*) FROM settings") == "1", str(running))
        kept = server.execute("find -L /run/secrets -name admin-password")[1].strip()
        fact("MD02 the machine holds the admin's hash, not the password", kept == "", kept or "none")

    with subtest("the site through the entry machine"):
        client.wait_until_succeeds(f"curl -sf --max-time 5 {SITE}/healthz | grep -x ok >/dev/null", timeout=120)
        page = client.succeed(f"curl -sf {SITE}/")
        headers = client.succeed(f"curl -s -o /dev/null -D - {SITE}/").lower()
        fact("MD03 the console answers, and its edge believes the entry machine that this is HTTPS", "<html" in page.lower() and "strict-transport-security" in headers, headers.splitlines()[0])

    with subtest("only the entry machine reaches the containers' ports"):
        closed = {port: client.execute(f"curl -s --max-time 3 http://{SERVER}:{port}/")[0] for port in [8090, 8091]}
        verdict("MD04 another machine reaches neither the edge nor the files", 0 not in closed.values(), str(closed))
        opened = {port: gate.execute(f"curl -s --max-time 5 http://{SERVER}:{port}/")[0] for port in [8090, 8091]}
        control("MD04 the entry machine reaches both", set(opened.values()) == {0}, str(opened))

    with subtest("the first login"):
        wrong = login("admin", "wrong", "")
        right = login("admin", PASSWORD)
        verdict("MD05 a wrong password is refused", '"status":"OK"' not in wrong, wrong[:120])
        control("MD05 the password of the clan var is taken", '"status":"OK"' in right, right[:120])

    with subtest("the client's address"):
        login("someone", "x", "-H 'X-Forwarded-For: 203.0.113.9' -H 'X-Real-IP: 203.0.113.9'")
        seen = server.wait_until_succeeds("podman exec mdmesh-postgres psql -U mdmesh -d mdmesh -qAt -c \"SELECT ipaddress FROM plugin_audit_log WHERE login = 'someone' ORDER BY id DESC LIMIT 1\" | grep .", timeout=20).strip()
        fact("MD06 the server records the client's own address, not a forged one", seen == CLIENT, seen)

    with subtest("files beside the app"):
        apk = client.succeed(f"curl -sf -D /tmp/h {SITE}/apks/test.apk")
        kind = client.succeed("cat /tmp/h").lower()
        fact("MD07 a file of the directory, with its type", apk == "not really an apk\n" and "application/vnd.android.package-archive" in kind and "no-cache" in kind, "test.apk")
        codes = {path: client.succeed(f"curl -s --path-as-is -o /dev/null -w '%{{http_code}}' {SITE}/apks/{path}").strip() for path in ["", "missing.apk", "../private", "..%2fprivate"]}
        verdict("MD08 no listing, and nothing outside the directory", "200" not in [codes[""], codes["missing.apk"], codes["..%2fprivate"]] and "outside" not in client.succeed(f"curl -s --path-as-is {SITE}/apks/../private {SITE}/apks/..%2fprivate"), str(codes))
        control("MD08 the file beside it", "200" in client.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {SITE}/apks/test.apk"), "200")

    with subtest("a device's wake socket and a slow upload, at the same time"):
        # a first login must change the password before anything else
        sql("UPDATE users SET passwordreset = false WHERE login = 'admin'")
        login("admin", PASSWORD)
        token = json.loads(post("/rest/private/agent/v1/token", {}))["data"]["token"]
        device = json.loads(post("/rest/public/agent/v1/enroll", {"enrollToken": token}, ""))["data"]
        name, secret = device["deviceId"], device["deviceSecret"]
        client.succeed(f"(sleep 100 | timeout 100 websocat -n -H='Authorization: Bearer {secret}' wss://${host}/agent/ws/{name} > /tmp/wake 2> /tmp/wake.err; echo $? > /tmp/wake.rc) >/dev/null 2>&1 &")
        # 8 MB at 110 kB/s: over Traefik's default limit of 60 s
        client.succeed("head -c 8000000 /dev/urandom > /tmp/big.bin")
        took = client.succeed(f"curl -s --max-time 200 --limit-rate 110k -b /tmp/jar -F file=@/tmp/big.bin -o /tmp/upload -w '%{{http_code}} %{{time_total}}' {SITE}/rest/private/web-ui-files/raw").split()
        answer = client.succeed("cat /tmp/upload")
        fact("MD09 an upload slower than Traefik's default limit arrives", took[0] == "200" and '"status":"OK"' in answer and float(took[1]) > 61, f"{took} {answer[:160]}")
        # the socket has been quiet for all of it
        early = client.succeed("cat /tmp/wake").strip()
        client.fail("test -e /tmp/wake.rc")
        post(f"/rest/private/agent/v1/devices/{name}/commands", {"type": "apps.scan"})
        client.wait_until_succeeds("grep commands /tmp/wake", timeout=15)
        fact("MD10 a wake socket quiet for over a minute still delivers", early == "", client.succeed("cat /tmp/wake").strip())

    with subtest("the console for one address, the devices from anywhere"):
        console = ["/", "/login", "/rest/public/auth/login", "/rest/public/jwt/login", "/rest/private/configurations/search", "/update/status", "/update/apply", "/recovery", "/healthz"]
        shut = {path: fetch(OUTSIDE, path, "-b /tmp/jar") for path in console}
        verdict("MD14 from elsewhere the console, its sign-in and the admin API are closed, with a valid session too", set(shut.values()) == {"403"}, str(shut))
        home = {path: fetch(CLIENT, path, "-b /tmp/jar") for path in ["/", "/login", "/rest/private/configurations/search", "/healthz"]}
        control("MD14 the listed address gets them with the same session", set(home.values()) == {"200"}, str(home))

        # ways through an open path into a closed one
        search = "rest/private/configurations/search"
        tricks = [f"{prefix}{step}{search}" for prefix, step in [
            ("/files/", "../"), ("/files/", "%2e%2e/"), ("/files/", "..%2f"), ("/files/", "..;/"), ("/files/x/", "..//../"),
            ("/rest/public/agent/", "../../../"), ("/rest/public/agent/", "%2e%2e/%2e%2e/%2e%2e/"), ("/rest/public/agent/", "..;/..;/..;/"),
            ("/agent/ws/", "../../"), ("/agent/ws/", "%2e%2e/%2e%2e/"), ("/update/agent.apk/", "../../"),
        ]] + ["/rest/public/agent/../../private/configurations/search", "/update/agent.apk/../apply", "/update/agent.apk/%2e%2e/status"]
        leaked = {}
        for path in tricks:
            answer = fetch(OUTSIDE, path, "-b /tmp/jar")
            body = client.succeed("head -c 300 /tmp/body | tr -d '\\0'")
            if answer == "200":
                leaked[path] = body
        verdict("MD15 no spelling of a path leads from the devices' side to the console's", leaked == {}, str(leaked) or "none")
        forged = {name: fetch(OUTSIDE, f"/{search}", f"-b /tmp/jar -H '{name}: {CLIENT}'") for name in ["X-Forwarded-For", "X-Real-Ip", "Forwarded"]}
        verdict("MD15 a claimed address opens nothing", set(forged.values()) == {"403"}, str(forged))
        control("MD15 the same request from the listed address is answered", fetch(CLIENT, f"/{search}", "-b /tmp/jar") == "200", "200")

        # a phone on another network, its whole life
        far = f"--interface {OUTSIDE}"
        token = json.loads(post("/rest/private/agent/v1/token", {}))["data"]["token"]
        phone = json.loads(post("/rest/public/agent/v1/enroll", {"enrollToken": token}, far))["data"]
        bearer = f"-H 'Authorization: Bearer {phone['deviceSecret']}'"
        checkin = post("/rest/public/agent/v1/checkin", {"deviceId": phone["deviceId"]}, f"{far} {bearer}")
        fact("MD16 a phone elsewhere enrolls and checks in", '"status":"OK"' in checkin, checkin[:160])
        client.succeed("head -c 100000 /dev/urandom > /tmp/app.bin")
        parsed = json.loads(client.succeed(f"curl -s --max-time 30 -b /tmp/jar -F file=@/tmp/app.bin {SITE}/rest/private/web-ui-files"))["data"]
        hosted = json.loads(post("/rest/private/web-ui-files/update", {"tmpPath": parsed["serverPath"], "fileName": "app.bin", "filePath": "app.bin", "external": False}))["data"]
        got = fetch(OUTSIDE, hosted["url"].removeprefix(SITE))
        same = client.execute("cmp /tmp/body /tmp/app.bin")[0] == 0
        fact("MD17 it downloads a hosted file, whole", got == "200" and same, f"{got}, same bytes: {same}")
        rest = {path: fetch(OUTSIDE, path) for path in ["/apks/test.apk", "/update/agent.apk", "/files/agent.apk"]}
        # no internet here: the supervisor has no agent to serve, and says so itself
        fact("MD18 the agent's APK and the files beside the app are not closed to it", rest["/apks/test.apk"] == "200" and "403" not in rest.values(), str(rest))
        upgrade = "-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='"
        woken = client.execute(f"curl -s --http1.1 --max-time 5 {far} {bearer} {upgrade} -o /dev/null -w '%{{http_code}}' {SITE}/agent/ws/{phone['deviceId']}")[1].strip()
        fact("MD19 its wake socket opens", woken == "101", woken)

    with subtest("netif leaves the containers' bridge alone"):
        # the same configuration without the claim
        server.succeed("grep -v mdmesh0 /etc/ifstate/ifstate.yaml > /tmp/unclaimed.yaml")
        bare = server.execute("netif-preview /tmp/unclaimed.yaml")[1]
        control("MD13 without the claim an apply would remove the bridge", "mdmesh0" in bare, bare.strip()[-200:])
        index = server.succeed("cat /sys/class/net/mdmesh0/ifindex")
        code, preview = server.execute("netif-preview")
        server.succeed("systemctl restart ifstate.service && systemctl start netif-drift.service")
        same = server.execute("cat /sys/class/net/mdmesh0/ifindex")[1] == index
        served = client.execute(f"curl -sf --max-time 10 {SITE}/healthz")[1].strip()
        verdict("MD13 an apply keeps the bridge, and the site answers", code == 0 and same and served == "ok", f"{preview.strip()[-200:]}; same link: {same}; {served}")

    with subtest("a restart keeps the data, a reset does not"):
        server.succeed("systemctl restart podman-mdmesh-server.service")
        server.wait_until_succeeds("journalctl -u mdmesh-seed.service | grep 'database already seeded' >/dev/null", timeout=240)
        # upstream's seed has an example device: count the enrolled one
        mine = f"SELECT count(*) FROM devices WHERE number = '{name}'"
        kept = sql(mine)
        fact("MD11 a restart keeps the enrolled device and does not seed again", kept == "1", f"{name}: {kept}")
        server.fail("mdmesh-reset")
        server.succeed("mdmesh-reset --yes >&2", timeout=420)
        client.wait_until_succeeds(f"curl -sf --max-time 5 {SITE}/healthz | grep -x ok >/dev/null", timeout=120)
        again = login("admin", PASSWORD, "")
        fact("MD12 a reset starts over with the same first password", sql(mine) == "0" and '"status":"OK"' in again, again[:120])

    hostile_finish()
    print("MDMESH_OK")
  '';
}
