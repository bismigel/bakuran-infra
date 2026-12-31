# Unbound's DNS blocklist — the one setting that has been hand-applied since 2026-11-01.
#
# It is listed in README.md under "what `plan` cannot see", and that was accurate: the OISD feed
# was switched on in the GUI, so a rebuild-from-code would have produced a router that resolves
# ads, and nothing would have reported the difference.
#
# Imported, not created: the object already exists (uuid in the PR), and the declaration is
# written to match it exactly, so the first plan must be empty.
#
# What this resource does NOT cover, and why it is written down rather than wished away:
#
#   * `cache_ttl` (72000 on the live object) — not exposed by the provider, in this resource or in
#     `unbound_general`. It stays hand-applied; NETWORK.md §4 is where its value is recorded.
#   * the daily refresh (`/etc/cron.d/dnsbl`, 03:15) — `cron_job.command` is a configd action, so a
#     shell cron line cannot be declared here either. Same limitation as the router heartbeat.
#
# `nxdomain = true` means a blocked name returns NXDOMAIN rather than 0.0.0.0: a connection that
# fails to resolve is diagnosable, a connection to a black-hole address is not.
resource "opnsense_unbound_dnsbl" "oisd" {
  enabled  = true
  type     = ["oisd0"]
  nxdomain = true
  # The live object stores each empty list as a set holding one empty string. Declaring `[]`
  # makes every plan want to "remove" that empty entry — a diff on a value nobody set, which is
  # how a no-change plan becomes a decision. Say what the appliance says.
  lists       = [""]
  blocklists  = [""]
  whitelists  = [""]
  wildcards   = [""]
  address     = ""
  safe_search = false
}

# A LAN-only name for Jellyfin, so a client on the clients VLAN does not have to remember an IP.
#
# Why this and not a split-horizon entry for `jellyfin.bismigel.dev`: DNS cannot carry a port, and
# the public name terminates on the ingress controller, which is a NodePort service — loopback-only
# on every node, so there is no LAN listener on 443 to point at. Overriding the public name would
# aim clients at a closed port. Jellyfin's LAN path is the hostPort on the media node, so the name
# resolves to that address and the client supplies `:8096` itself.
#
# This adds nothing to the firewall: VLAN 20 -> 192.168.10.81:8096 was already permitted
# (firewall-clients.tf, 2026-11-04). A name is not a hole; it is a name.
#
# **Changed 2026-11-05 from `192.168.10.81` to the load-balancer VIP `192.168.10.84`** (story 8.3). The name used
# to resolve to a node, and Jellyfin's LAN path was that node's `hostPort` — which exists only while the pod runs
# *there*. So the one address the TV knows was pinned to one machine, and moving the pod (a drain, a reimage, a
# node loss) broke the TV while the cluster was perfectly healthy. That is the whole of what "not HA" meant for
# this app: the storage was already shared (config on Longhorn, library over NFS to `.82`).
#
# The VIP now carries TCP — see homelab-context ADR-style note in `docs/2026-11-05-immich-ha.md`'s sibling for
# 8.6, `manifest/network-policies/jellyfin-lan-nodes.yaml` in bakuran-gitops for the policy reason — so the name
# can point at something that follows the pod instead of at the pod.
resource "opnsense_unbound_host_override" "jellyfin_lan" {
  hostname    = "jellyfin"
  domain      = "lan"
  rr          = "A"
  server      = "192.168.10.84"
  description = "Jellyfin via the kube-vip LoadBalancer address, for LAN clients (http://jellyfin.lan:8096)"
}

# Dedicated AI gateway on malunggay-ai (.85) — kept in sync with modules/dns-secondary.nix on .80
# so VLAN 10, VLAN 20, and Bakuran cluster clients resolve the same name on either resolver.
resource "opnsense_unbound_host_override" "llm_lan" {
  hostname    = "llm"
  domain      = "lan"
  rr          = "A"
  server      = "192.168.10.85"
  description = "LiteLLM HTTPS gateway on malunggay-ai (https://llm.lan/v1)"
}

# Jiffley Realms, the game server on malunggay-ai (.85). LAN only: no public record, no certificate - the owner plays
# from the LAN (or over the NetBird mesh) and the name exists so a HANDOFF can say `realms.lan:8099` instead of an IP.
# Revert = delete this block and apply; it touches nothing else.
# MUST also exist in modules/dns-secondary.nix on .80 (the failover resolver on patola), or a client that gets that
# resolver during a router restart resolves nothing - the same rule the llm.lan override above carries.
# Open WebUI voice-capable chat app on malunggay-ai (.85) - same host as llm.lan; its own hostname because
# Open WebUI cannot run under a subpath. MUST also exist in modules/dns-secondary.nix on .80.
resource "opnsense_unbound_host_override" "chat_lan" {
  hostname    = "chat"
  domain      = "lan"
  rr          = "A"
  server      = "192.168.10.85"
  description = "Open WebUI voice chat on malunggay-ai (https://chat.lan)"
}

resource "opnsense_unbound_host_override" "realms_lan" {
  hostname    = "realms"
  domain      = "lan"
  rr          = "A"
  server      = "192.168.10.85"
  description = "Jiffley Realms game server on malunggay-ai (http://realms.lan:8099, LAN/NetBird only)"
}

resource "opnsense_unbound_host_override" "malunggay_ai_internal" {
  hostname    = "malunggay-ai"
  domain      = "internal"
  rr          = "A"
  server      = "192.168.10.85"
  description = "malunggay-ai dedicated AI host (Lenovo P520c + RTX A4500)"
}

# External AMD GPU host (gaming PC, Arch Linux, wired eno1 static 192.168.10.86/24) — kept in sync
# with modules/dns-secondary.nix on .80. Sits outside the .80-.84 cluster trusted range and outside
# the .150-.240 Kea pool, next to .85 (malunggay-ai). Uses a host-side static IP + Unbound override
# rather than opnsense_kea_dhcpv4_reservation because the OPNsense provider cannot create or read
# Kea reservations (#104). Apply atomically with the Arch eno1 move and LiteLLM api_base repoint.
resource "opnsense_unbound_host_override" "gaming_lan" {
  hostname    = "gaming"
  domain      = "lan"
  rr          = "A"
  server      = "192.168.10.86"
  description = "External AMD GPU host (RX 7900 XTX Radiance lane, http://gaming.lan:8000/v1)"
}

# Internal lab names (NetBird-only services, `*.lab.bismigel.dev`). IP reservations:
#   .89            Bakuran private ingress VIP (kube-vip LoadBalancer address)
#   .85            malunggay-ai (llm, chat, vramsched-malunggay)
#   .86            gaming PC
#   .91-.94        reserved for future AI PC nodes
# The wildcard points at the ingress VIP; explicit host overrides below win over it.
# Kept in sync with modules/dns-secondary.nix on .80.
# OPNsense Unbound rejects hostname="*" overrides when explicit overrides share the same domain
# (tested 2026-12-26: Unbound stopped on reload until the wildcard override was removed).
# Declare the 22 Bakuran internal hosts explicitly -> kube-vip ingress-nginx-admin VIP (.89).
locals {
  lab_bakuran_hosts = toset([
    "auth",
    "argocd",
    "grafana",
    "longhorn",
    "argo",
    "runbook",
    "homepage",
    "ha",
    "git",
    "artifact",
    "langfuse",
    "vault",
    "jellyfin",
    "immich",
    "audiobookshelf",
    "kavita",
    "sonarr",
    "radarr",
    "prowlarr",
    "bazarr",
    "qbittorrent",
    "sabnzbd",
    "lazylibrarian",
  ])
}

resource "opnsense_unbound_host_override" "lab_bakuran" {
  for_each    = local.lab_bakuran_hosts
  hostname    = each.key
  domain      = "lab.bismigel.dev"
  rr          = "A"
  server      = "192.168.10.89"
  description = "${each.key}.lab.bismigel.dev -> Bakuran private ingress VIP"
}

resource "opnsense_unbound_host_override" "llm_lab" {
  hostname    = "llm"
  domain      = "lab.bismigel.dev"
  rr          = "A"
  server      = "192.168.10.85"
  description = "LiteLLM HTTPS gateway on malunggay-ai (https://llm.lab.bismigel.dev)"
}

resource "opnsense_unbound_host_override" "chat_lab" {
  hostname    = "chat"
  domain      = "lab.bismigel.dev"
  rr          = "A"
  server      = "192.168.10.85"
  description = "Open WebUI chat on malunggay-ai (https://chat.lab.bismigel.dev)"
}

resource "opnsense_unbound_host_override" "vramsched_malunggay_lab" {
  hostname    = "vramsched-malunggay"
  domain      = "lab.bismigel.dev"
  rr          = "A"
  server      = "192.168.10.85"
  description = "VRAM scheduler on malunggay-ai (https://vramsched-malunggay.lab.bismigel.dev)"
}

resource "opnsense_unbound_host_override" "gaming_lab" {
  hostname    = "gaming"
  domain      = "lab.bismigel.dev"
  rr          = "A"
  server      = "192.168.10.86"
  description = "External AMD GPU gaming host (https://gaming.lab.bismigel.dev)"
}


# Unbound's general/advanced settings, adopted 2026-11-25. Values are what the router ran on that date,
# imported with `-generate-config-out` and a no-change plan - not chosen afresh. `dnssec` moved here from
# the Ansible baseline. Hosts, aliases, ACLs, DNSBL and forwards are NOT owned by this resource.
# Destroy leaves the appliance's settings as they are.
resource "opnsense_unbound_general" "resolver" {
  acl_default_action                    = "allow"
  active_interface                      = []
  aggressive_nsec                       = true
  cache_flush                           = false
  dns64                                 = false
  dns64_prefix                          = ""
  dnssec                                = true
  dnssec_stripped                       = false
  enable_prefetch                       = false
  enable_prefetch_key                   = false
  enable_wpad                           = false
  enabled                               = true
  extended_statistics                   = false
  forwarding_enabled                    = false
  hide_identity                         = false
  hide_version                          = false
  insecure_domains                      = [""]
  keep_probing_hosts                    = false
  local_zone_type                       = "transparent"
  log_local_actions                     = false
  log_queries                           = false
  log_replies                           = false
  log_servfail                          = false
  msg_cache_size                        = ""
  no_aaaa_records                       = false
  no_register_link_local6               = false
  no_register_records                   = false
  outgoing_interface                    = []
  port                                  = "53"
  private_addresses                     = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "2001:db8::/32", "203.0.113.0/24", "233.252.0.0/24", "::1/128", "fc00::/8", "fd00::/8", "fe80::/10"]
  private_domains                       = [""]
  qname_min_strict                      = false
  register_dhcp                         = true
  register_dhcp_domain                  = ""
  register_dhcp_static                  = true
  rrset_cache_size                      = ""
  serve_expired_client_response_timeout = ""
  serve_expired_enabled                 = false
  serve_expired_record_reply_ttl        = ""
  serve_expired_reset_ttl               = false
  serve_expired_ttl                     = ""
  stats                                 = true
  tag_query_reply                       = false
  txt_support                           = false
  validation_level                      = 0
  verbosity_level                       = 1
}
