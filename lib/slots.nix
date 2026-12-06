# Collision-free slots derived from names.
#
# Each key takes its hashed slot, or the next free one (linear probing,
# wrapping at `size`). Keys are placed in the order of their hashed
# slot, then key, so the result depends only on the set of keys: every
# machine computes the same slots.
#
# Stability: a key keeps its slot while no other key of its probed run
# changes. Adding a key moves the keys of the run it lands in that come
# after it (each one slot on); removing a key lets the keys behind it
# in its run slide back. With a pool much larger than the number of
# keys, runs are short and most changes move nothing. A `pinned` key
# never moves.
{lib}: let
  hashOf = builtins.hashString "sha256";
in rec {
  # A stable number below `modulus` from a text. It reads 7 hex digits
  # (28 bits): a modulus above 2^28 only ever yields values below 2^28.
  hashInt = text: modulus: lib.mod (lib.fromHexString (builtins.substring 0 7 (hashOf text))) modulus;

  # allocate {
  #   keys;                 list of distinct strings
  #   size;                 slots are 0 .. size - 1
  #   hashKey ? key: key;   the text hashed for a key's home slot
  #   groupsOf ? _: [""];   two keys conflict only when they share a group
  #   reserved ? [];        slots no key may take
  #   pinned ? {};          { <key> = slot; }: these keys take exactly that
  #                         slot, before any other key is placed (the
  #                         caller checks that pins differ)
  # } -> { <key> = slot; }
  allocate = {
    keys,
    size,
    hashKey ? key: key,
    groupsOf ? _: [""],
    reserved ? [],
    pinned ? {},
  }: let
    home = key: hashInt (hashKey key) size;
    pins = lib.filterAttrs (key: _: lib.elem key keys) pinned;
    ordered = lib.sort (a: b: a.home < b.home || (a.home == b.home && a.key < b.key)) (map (key: {
        inherit key;
        home = home key;
      })
      (builtins.filter (key: !(pins ? ${key})) keys));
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
    take = state: key: slot: let
      groups = groupsOf key;
    in {
      assigned = state.assigned // {${key} = slot;};
      used =
        state.used
        // lib.genAttrs groups (group: (state.used.${group} or {}) // {${toString slot} = true;});
    };
    place = state: item: take state item.key (probe state.used (groupsOf item.key) item.home 0);
    pinnedState =
      lib.foldl' (
        state: key:
          if pins.${key} < 0 || pins.${key} >= size
          then throw "slots: the pinned slot ${toString pins.${key}} of '${key}' is outside 0 .. ${toString (size - 1)}"
          else take state key pins.${key}
      ) {
        assigned = {};
        used = {};
      } (builtins.attrNames pins);
  in
    (builtins.foldl' place pinnedState ordered).assigned;
}
