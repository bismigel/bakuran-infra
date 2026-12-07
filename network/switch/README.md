# The Netgear GS108Tv3 running OpenWrt (192.168.10.3)

OpenWrt is not managed by this flake and its configuration is not versioned there — a reflash or a factory reset
silently returns it to defaults. That is why the two things that matter are files here:

| file | what it is |
|---|---|
| `node-exporter.sh` | installs the Prometheus node-exporter with the `-netdev` collector (the estate's only per-port view) |
| `network.uci` | a `uci export network` of the switch's bridge/VLAN configuration |
| `restore-network.sh` | imports `network.uci` and reloads the network |

## VLAN layout (2026-12-06)

VLAN 1 is untagged on **every** port — that is management (`192.168.10.0/24`), and it is why the switch's own `.3`
and the AP's `.2` answer from any port.

| VLAN | tagged on | members | who |
|---|---|---|---|
| 1 | – (untagged everywhere) | all ports | router, nodes, AP management, admin |
| 20 | `lan1`, `lan2`, `lan8` | Wi-Fi clients | `192.168.20.0/24`, the clients VLAN |
| 30 | `lan1`, `lan2` | IoT | declared but unused: devices exist in OPNsense, nothing is plugged in. `opentofu/opnsense/vlan.tf` |

**An access point needs its port tagged.** The EAP650 keeps its management on VLAN 1 untagged and tags client traffic
into VLAN 20, so it must sit on a port that carries `:t` for 20. On 2026-12-06 the AP was moved from `lan2` to `lan8`
without that tag: the SSID still broadcast and clients still associated, but no client ever got a DHCP lease, because
its VLAN-20 frames died at an untagged port. Symptom to remember: **associates, never gets an address, AP's own IP
still answers** = missing tag, not a dead AP.

## Port map (owner's wiring, 2026-12-06)

| port | device | notes |
|---|---|---|
| `lan1` | OPNsense `em0` | uplink, VLAN 1 untagged + 20/30 tagged |
| `lan2` | free | was the AP; keeps its 20/30 tags for whenever it is used again |
| `lan3` | calamansi-intel `.81` | etcd member, ArgoCD, Forgejo, monitoring |
| `lan4` | patola-thinkcentre `.80` | etcd member, media stack, Longhorn |
| `lan5` | sitaw-amd `.82` | etcd member, Longhorn, Prometheus |
| `lan6` | admin dongle (`.152`, DHCP) | becomes malunggay's port when `.85` is cabled |
| `lan7` | malunggay `.85` | unplugged as of 2026-12-06 evening |
| `lan8` | EAP650 AP `.2` | VLAN 1 untagged + VLAN 20 tagged (since 2026-12-06) |

The per-port counters the switch exposes only count traffic that terminates on its own CPU, so this map cannot be
re-derived from `rx_bytes` — a forwarded flow between two hosts is invisible there. It is cable knowledge plus
`carrier`.
