# Static checks on the spec files and on what the specs depend on
# (specs/gateway.md §12.2, §12.5).
{
  inputs,
  lib,
  ...
}: {
  perSystem = {pkgs, ...}: {
    # The upstream-facts page says which versions its facts hold for; the
    # table must equal the pins (DP-T6). A bump of a pinned component
    # fails here until someone reads that component's facts again and
    # writes the new version down.
    checks.version-gate = let
      # the package set the services run: nixpkgs with the org overlays
      orgPkgs = pkgs.appendOverlays [inputs.org-pkgs.overlays.default];
      minor = lib.replaceStrings ["."] ["_"] inputs.org-pkgs.lib.versions.defaultMinor;
      pins = {
        "Linux" = orgPkgs.linuxPackages.kernel.version;
        "IfState" = orgPkgs.ifstate.version;
        "dhcpcd" = orgPkgs.dhcpcd_latest.version;
        "FRR" = orgPkgs.frr.version;
        "nftables" = orgPkgs.nftables.version;
        "Cilium" = inputs.org-pkgs.lib.cilium.default;
        # the minor the services run by default (R10)
        "k3s" = orgPkgs."k3s_${minor}".version;
        "rke2" = orgPkgs."rke2_${minor}".version;
        "CoreDNS" = orgPkgs.coredns.version;
        "CoreRAD" = orgPkgs.corerad.version;
        "kea" = orgPkgs.kea.version;
        "HAProxy" = orgPkgs.haproxy.version;
        "iwd" = orgPkgs.iwd.version;
        "NetworkManager" = orgPkgs.networkmanager.version;
        "Headscale" = orgPkgs.headscale.version;
        "Tailscale" = orgPkgs.tailscale.version;
        "attic" = orgPkgs.attic-server.version;
      };
    in
      pkgs.runCommand "version-gate" {
        page = ../documentation/docs/reference/upstream-facts.md;
        pins = lib.concatStrings (lib.mapAttrsToList (name: version: "${name} ${version}\n") pins);
        passAsFile = ["pins"];
      } ''
        # the rows of the table under "## Versions these facts hold for"
        awk '/^## Versions these facts hold for/ { on = 1; next } /^## / { on = 0 }
             on && /^\| / && !/^\| (Component|---)/ { gsub(/^\| *| *\|$/, ""); split($0, cell, / *\| */); print cell[1], cell[2] }' "$page" | sort > written
        sort "$pinsPath" > pinned
        if ! diff -u written pinned; then
          echo "upstream-facts.md: the versions table (-) differs from the pins (+)." >&2
          echo "Read the component's facts again, then write the pinned version in the table." >&2
          exit 1
        fi
        cat pinned
        touch $out
      '';

    # Section numbers of a spec ascend: `## N.` by one or more, `### N.M`
    # inside its own section. A section that sits out of order is found
    # by neither readers nor agents.
    checks.spec-headings =
      pkgs.runCommand "spec-headings" {
        specs = lib.fileset.toSource {
          root = ../.;
          fileset = lib.fileset.union ../SPEC.md (lib.fileset.fileFilter (file: file.hasExt "md") ../specs);
        };
      } ''
        for file in "$specs"/SPEC.md "$specs"/specs/*.md; do
          awk -v file="$(basename "$file")" '
            /^```/ { code = !code }
            code { next }
            /^## [0-9]+\. / {
              split($2, n, ".")
              if (n[1] + 0 <= section + 0 && seen) { printf "%s: section %s follows section %s\n", file, n[1], section; bad = 1 }
              section = n[1]; minor = 0; seen = 1; next
            }
            /^### [0-9]+\.[0-9]+ / {
              split($2, n, ".")
              if (n[1] != section) { printf "%s: heading %s sits in section %s\n", file, $2, section; bad = 1 }
              if (n[2] + 0 <= minor + 0) { printf "%s: heading %s follows %s.%s\n", file, $2, section, minor; bad = 1 }
              minor = n[2]
            }
            END { exit bad }
          ' "$file"
        done
        touch $out
      '';
  };
}
