# Stable, collision-free slots derived from names.
#
# Each key takes its hashed slot, or the next free one (linear probing,
# wrapping at `size`). Keys are placed in the order of their hashed
# slot, then key, so the result depends only on the set of keys:
# adding a key moves nothing unless the new key takes a slot another
# key reached first (then that one key moves on).
{lib}: let
  hashOf = builtins.hashString "sha256";
in rec {
  # A stable number below `modulus` from a text.
  hashInt = text: modulus: lib.mod (lib.fromHexString (builtins.substring 0 7 (hashOf text))) modulus;

  # allocate {
  #   keys;                 list of distinct strings
  #   size;                 slots are 0 .. size - 1
  #   hashKey ? key: key;   the text hashed for a key's home slot
  #   groupsOf ? _: [""];   two keys conflict only when they share a group
  #   reserved ? [];        slots no key may take
  # } -> { <key> = slot; }
  allocate = {
    keys,
    size,
    hashKey ? key: key,
    groupsOf ? _: [""],
    reserved ? [],
  }: let
    home = key: hashInt (hashKey key) size;
    ordered = lib.sort (a: b: a.home < b.home || (a.home == b.home && a.key < b.key)) (map (key: {
        inherit key;
        home = home key;
      })
      keys);
    reservedSet = lib.genAttrs (map toString reserved) (_: true);
    free = used: groups: slot:
      !(reservedSet ? ${toString slot}) && lib.all (group: !((used.${group} or {}) ? ${toString slot})) groups;
    probe = used: groups: start: step:
      if step >= size
      then throw "slots: no free slot left among ${toString size}"
      else let
        slot = lib.mod (start + step) size;
      in
        if free used groups slot
        then slot
        else probe used groups start (step + 1);
    place = state: item: let
      groups = groupsOf item.key;
      slot = probe state.used groups item.home 0;
    in {
      assigned = state.assigned // {${item.key} = slot;};
      used =
        state.used
        // lib.genAttrs groups (group: (state.used.${group} or {}) // {${toString slot} = true;});
    };
  in
    (builtins.foldl' place {
        assigned = {};
        used = {};
      }
      ordered).assigned;
}
