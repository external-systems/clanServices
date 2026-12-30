# shellcheck shell=bash
# deploy boot|switch <machine>...: the org's way a clan machine changes,
# one machine at a time, in the order given. The mode is always named:
# no default, so no reboot and no live switch happens by accident.
# First, for all of them: `clan vars check`. A machine with a missing or
# stale var stops the deploy before anything is built or changed; the
# check needs no key.
# Per machine:
#   1. is it online: `clan network ping`, else SSH to its own deploy
#      address; a machine that answers neither stops the deploy before
#      anything is built or changed
#   2. build its system here (attic as cache); a failure stops before
#      this machine changes. Machines are built one by one, not all
#      first: the machines before it already run the new system
#   3. boot: clan vars upload, nixos-rebuild boot (built here), reboot,
#      wait for a new boot; a machine that already booted this system
#      is not rebooted again. switch: clan machines update
#      --build-host localhost (vars upload and switch, no reboot)
#   4. check it runs the system just built, or stop before the next
# Never `clan machines install` (it formats the disk). The machine's
# address and SSH options come from its clan deploy address, where the
# clan CLI reads it (the inventory's deploy.targetHost, else the
# machine's clan.core.networking.targetHost; user@host?Option=value&...),
# so the key it names is the one ssh offers.
# The devenv script puts nix, jq, nixos-rebuild, ssh and `clan` on PATH.
set -euo pipefail

usage() {
  echo "usage: deploy boot|switch <machine>... (one at a time, in the order given)" >&2
  echo "  boot    install the new system and reboot into it" >&2
  echo "  switch  activate the new system now, no reboot" >&2
  exit 2
}
mode=${1:-}
case "$mode" in
boot | switch) shift ;;
--switch)
  echo "deploy: --switch is gone: name the mode first, deploy switch <machine>..." >&2
  usage
  ;;
*) usage ;;
esac
if [ $# -eq 0 ]; then usage; fi
cd "$DEVENV_ROOT"

# jq: the peers of machine $m on every exported clan network, highest
# priority first, one "user@host<TAB>port" per line. Export keys are
# service:instance:role:machine; a network is an instance-scope export
# with `networking`, its peers the machine-scope exports of the same
# service and instance with `peer`. Hosts that are var references are
# skipped: only the clan CLI can read those.
# shellcheck disable=SC2016
peers_of='
  to_entries as $all
  | [ $all[] | select(.value.networking != null) | (.key | split(":")) as $k
      | select($k[1] != "") | {service: $k[0], instance: $k[1], priority: (.value.networking.priority // 1000)} ]
  | sort_by(-.priority) | .[] as $net
  | $all[] | (.key | split(":")) as $k
  | select(.value.peer != null and $k[0] == $net.service and $k[1] == $net.instance and $k[3] == $m)
  | .value.peer as $peer | $peer.hosts[] | select(.plain != null and .plain != "")
  | "\($peer.user // "root")@\(.plain)\t\($peer.port // 22)"
'

# Whether machine $1 answers on a clan network. `clan network ping` exits
# 0 for a machine that is not reachable too, so its words decide. The CLI
# itself, not the `clan` script: a ping needs no key from 1Password.
network_ping() {
  local said
  said="$("$DEVENV_STATE/clan-cli/bin/clan" network ping "$1" 2>&1 || true)"
  echo "$said"
  grep -qF "$1 (" <<<"$said" && grep -qF "): reachable" <<<"$said"
}

echo "== $*: clan vars check"
if ! "$DEVENV_STATE/clan-cli/bin/clan" vars check "$@"; then
  echo "deploy: vars are missing or stale (above); nothing was built or changed. On a branch: clan vars generate <machine>" >&2
  exit 1
fi

for m in "$@"; do
  echo "== $m: is it online"
  pinged=false
  if network_ping "$m"; then pinged=true; fi

  # The address, in the clan CLI's own order (clan-core
  # clan_lib/network): the inventory's deploy.targetHost, then the clan
  # networks a service exports (highest priority first, the first peer
  # that answers on SSH: the tailnet before `internet`), then the
  # machine's clan.core.networking.targetHost.
  port=22
  network=false
  address="$(nix eval --raw ".#clan.inventory.machines.$m.deploy.targetHost" 2>/dev/null || true)"
  if [ -z "$address" ] && $pinged; then
    peers="$(nix eval --json ".#clan.exports" 2>/dev/null | jq -r --arg m "$m" "$peers_of" || true)"
    while IFS=$'\t' read -r peer peer_port; do
      [ -n "$peer" ] || continue
      # accept-new: a machine's name on a network is new the first time
      # (the clan CLI trusts on first use too); a changed key still fails.
      if ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o Port="$peer_port" "$peer" true 2>/dev/null; then
        address="$peer"
        port="$peer_port"
        network=true
        echo "== $m: reached over a clan network"
        break
      fi
    done <<<"$peers"
  fi
  if [ -z "$address" ]; then
    address="$(nix eval --raw ".#nixosConfigurations.$m.config.clan.core.networking.targetHost" 2>/dev/null || true)"
  fi
  if [ -z "$address" ]; then
    echo "deploy: $m has no deploy address (inventory deploy.targetHost, a clan network peer that answers, or clan.core.networking.targetHost)" >&2
    exit 1
  fi
  target="${address%%\?*}"
  # ssh takes an IPv6 literal bare, the clan address format in brackets
  # (root@[2001:db8::1]); nixos-rebuild gets the address as written.
  ssh_target="${target//[\[\]]/}"
  sshopts=(-o ConnectTimeout=10)
  if [ "$port" != 22 ]; then
    sshopts+=(-o "Port=$port")
  fi
  if $network; then
    sshopts+=(-o StrictHostKeyChecking=accept-new)
  fi
  if [ "$target" != "$address" ]; then
    IFS='&' read -ra pairs <<<"${address#*\?}"
    for pair in "${pairs[@]}"; do
      sshopts+=(-o "$pair")
    done
  fi
  export NIX_SSHOPTS="${sshopts[*]}"
  # The remote command is meant to be built here: fixed words only.
  # shellcheck disable=SC2029
  remote() { ssh "${sshopts[@]}" "$ssh_target" "$@"; }

  # A network peer answered on SSH above; any other address is tried now.
  if ! $network && ! remote true; then
    echo "deploy: $m is offline: no answer on a clan network or on SSH at its deploy address; nothing was built or changed on it" >&2
    exit 1
  fi

  echo "== $m: build"
  built="$(nix build --no-link --print-out-paths ".#nixosConfigurations.$m.config.system.build.toplevel")"

  if [ "$mode" = switch ]; then
    echo "== $m: clan machines update (switch)"
    clan machines update "$m" --build-host localhost
    running="$(remote readlink /run/current-system)"
  else
    # A reboot of the machine this runs on would end the deploy halfway.
    if [ "$(remote cat /etc/machine-id)" = "$(cat /etc/machine-id 2>/dev/null)" ]; then
      echo "deploy: $m is this machine; use deploy switch, then reboot it yourself" >&2
      exit 1
    fi
    echo "== $m: clan vars upload"
    clan vars upload "$m"
    # Run again after a failure further down the list: the machines
    # already done stay up (a changed var changes the system too).
    if [ "$(remote readlink /run/booted-system)" = "$built" ] && [ "$(remote readlink /run/current-system)" = "$built" ]; then
      echo "== $m: already booted into $built: no reboot"
      continue
    fi
    echo "== $m: nixos-rebuild boot"
    nixos-rebuild boot --flake ".#$m" --target-host "$target"
    echo "== $m: reboot"
    boot="$(remote cat /proc/sys/kernel/random/boot_id)"
    remote systemctl reboot || true
    # Wait until it booted again (a new boot id), at most 10 minutes.
    running=""
    for _ in $(seq 60); do
      sleep 10
      now="$(remote cat /proc/sys/kernel/random/boot_id 2>/dev/null)" || continue
      if [ "$now" != "$boot" ]; then
        running="$(remote readlink /run/current-system)"
        break
      fi
    done
  fi

  if [ "$running" != "$built" ]; then
    echo "deploy: $m runs ${running:-nothing reachable}, expected $built; stopping before the next machine" >&2
    exit 1
  fi
  echo "== $m: runs $built"
done
