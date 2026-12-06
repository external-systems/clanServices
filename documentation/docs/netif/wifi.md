# Wi-Fi

iwd owns Wi-Fi in every mode. IfState never configures a Wi-Fi link: a
netif link named `wl…` fails the build.

To turn Wi-Fi on for a machine, set
`networking.wireless.iwd.enable = true`. netif writes iwd's settings for
each mode.

| Mode | Who joins networks | How you join a new one |
|---|---|---|
| NetworkManager mode (gaming, desktop) | NetworkManager, with iwd as its Wi-Fi backend | Steam's network settings, or the KDE applet |
| IfState mode (developer, kubernetes) | iwd alone, which also runs DHCP and sends DNS to systemd-resolved | `iwctl`, or an iwd front end such as iwgtk |

## Networks follow you between modes

Known networks live in `/var/lib/iwd`, which every mode shares:

- NetworkManager writes a copy of each Wi-Fi profile there.
- In an IfState mode, iwd joins those networks on its own.
- A network you join with `iwctl` in developer mode shows up in
  NetworkManager, and so in Steam's network list, after you reboot into
  the default mode.

So a café you joined from Steam's UI works after you reboot into developer
mode, and the other way round.

## Networks you have never seen

Join them on the spot: from Steam's UI or KDE in a NetworkManager mode, or
with `iwctl` in an IfState mode:

```bash
iwctl station wlan0 scan
iwctl station wlan0 get-networks
iwctl station wlan0 connect "Cafe Wi-Fi"
```

## Wired and Wi-Fi together

When a cable and Wi-Fi are both up, the cable wins, in IPv4 and IPv6:

| Default route of | Metric |
|---|---|
| a netif link | 100 |
| a dock or another wired link netif does not declare | 200 |
| Wi-Fi under iwd (IfState mode) | 300 and up |
| Wi-Fi under NetworkManager | 600 |

Wi-Fi stays connected as a fallback, so unplugging needs no
reconfiguration.

The test `netif-modes` proves this page on simulated radios, in both kinds
of mode: joining, roaming between two access points, wired over Wi-Fi,
fallback, and shared known networks.

## A dock

A dock's Ethernet that is plugged in while the machine runs is not a
declared link. In an IfState mode, list its name prefix:

```nix
clanServices.netif.hotplug.interfaces = [ "^enx" ];
```

netif then runs a DHCP client on it while it is plugged in, takes its
router advertisements, and puts its default route at metric 200. IfState
leaves the link alone. Its DNS servers are used for all names only while
no declared link has DNS. A NetworkManager mode needs nothing:
NetworkManager does this itself. Test: `netif-hotplug`.

## Limits

- netif does not run access points. A machine is always a Wi-Fi client.
- A Wi-Fi link never carries a static address, a fabric endpoint or the
  deploy target. Roaming machines deploy through a name: LAN DNS or
  Tailscale MagicDNS.
- The lockout guard judges netif's links only. A machine whose only way
  out is Wi-Fi has nothing for the guard to test.
- Steam itself cannot run in a VM test. Steam talks to NetworkManager, and
  SteamOS uses NetworkManager with iwd too. One check on the real Deck
  confirms Steam's Wi-Fi settings with the iwd backend. It is still open.
