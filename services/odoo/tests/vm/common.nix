# What both suites of the odoo service share: the certificate of the
# sites, their known passwords, and the client's tools.
{lib}: rec {
  passwords = {
    erp = "0123456789abcdef01234567";
    shop = "89abcdef0123456701234567";
  };
  hosts = lib.mapAttrs (name: _: "${name}.site.test") passwords;
  certs = pkgs:
    pkgs.runCommand "odoo-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=site.test' \
        -addext "subjectAltName=${lib.concatMapStringsSep "," (host: "DNS:${host}") (lib.attrValues hosts)}"
    '';
  # the entry machine's certificates, from clan vars
  entryVars = {pkgs, ...}: {
    clan.core.vars.generators =
      lib.mapAttrs' (_: host:
        lib.nameValuePair "ingress-front-certificate-${host}" {
          prompts = lib.mkForce {};
          script = lib.mkForce ''
            cp ${certs pkgs}/cert.pem "$out/certificate"
            cp ${certs pkgs}/key.pem "$out/key"
          '';
        })
      hosts;
  };
  # the generated passwords, known to the test; the hash is the service's
  odooVars = {pkgs, ...}: {
    clan.core.vars.generators =
      lib.mapAttrs' (name: password:
        lib.nameValuePair "odoo-${name}" {
          runtimeInputs = lib.mkForce [pkgs.coreutils pkgs.python3 (pkgs.writeShellScriptBin "openssl" "echo ${password}")];
        })
      passwords;
  };
  client = {pkgs, ...}: {
    security.pki.certificateFiles = ["${certs pkgs}/cert.pem"];
    environment = {
      systemPackages = [pkgs.curl pkgs.python3];
      etc."site.py".source = ./site.py;
    };
  };
  # `browser` is the machine the client runs on; the suite imports json
  script = browser: ''
    import time

    ERP, SHOP = "${hosts.erp}", "${hosts.shop}"
    ERP_PASSWORD, SHOP_PASSWORD = "${passwords.erp}", "${passwords.shop}"


    def act(source, host, *words, headers=None):
        """One step of site.py, from one address of the client."""
        more = f"HEADERS='{json.dumps(headers)}' " if headers else ""
        return json.loads(${browser}.succeed(f"{more}python3 /etc/site.py {source} {host} {' '.join(words)}", timeout=300))


    def serves(host, limit=900):
        """Until the site answers; the seconds it took."""
        started = time.monotonic()
        ${browser}.wait_until_succeeds(f"curl -sf --max-time 5 https://{host}/web/health", timeout=limit)
        return round(time.monotonic() - started)
  '';
}
