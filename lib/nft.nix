# Small nftables text helpers shared by the services' guard tables.
{lib}: {
  # An anonymous set of quoted names: `{ "a", "b" }` (interface names,
  # for `iifname` and `oifname`).
  nameSet = names: "{ ${lib.concatMapStringsSep ", " (name: ''"${name}"'') names} }";
}
