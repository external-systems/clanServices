# Export interface `site_gateway`: what a gateway of a site tells the
# gateways and the machines of the sites it is linked to (specs/site.md
# §5, §8). One export per gateway machine; the site's own facts are the
# same on every gateway of one site. No secret: the link's keys are clan
# vars. Every leaf has a default: the clan CLI deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
  ranges = description:
    mkOption {
      type = types.listOf types.str;
      default = [];
      inherit description;
    };
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    kind = mkOption {
      type = types.nullOr (types.enum ["hcloud" "lan"]);
      default = null;
      description = "The kind of the gateway's site. `hcloud`: the holder is one of the site's gateways, chosen at run time, and it dials. `lan`: the site has one gateway.";
    };
    group = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The mesh group of the site's cluster (`mesh.group`): the sites of one group are linked.";
    };
    address = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The gateway's IPv4 address on the site's node link: the next hop of a `lan` site's routes to other sites.";
    };
    endpoint = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The address another site's gateway dials (an IP literal, no port); null: this gateway only dials.";
    };
    ports = mkOption {
      type = types.attrsOf types.port;
      default = {};
      description = "The UDP port this site's gateways listen on for each linked site, by that site's instance name.";
    };
    linkMtu = mkOption {
      type = types.ints.unsigned;
      default = 0;
      description = "The largest MTU a link of this gateway can have: its underlay's MTU less the WireGuard budget of 80. A link takes the smaller of its two ends'.";
    };
    routes = ranges "The site's IPv4 ranges a machine of another site needs a route for: the network's range (`hcloud`) or the LAN's subnet and the cluster's IPv4 pod range (`lan`).";
    nodes = ranges "The IPv4 addresses of the site's machines (/32): what a link admits as a node of this site.";
    pods = ranges "The IPv4 pod range of the site's cluster.";
    services = ranges "The IPv4 Service range of the site's cluster. It never crosses a link; a linked site's ranges must not overlap it.";
  };
}
