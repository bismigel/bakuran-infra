# The tunnel's routing table: every hostname the estate answers on, and which ingress controller serves it.
#
# The two targets are variables because they are the one part of this file that is not a name: the connectors run as host
# units on .81 and .82 (`cloudflared-tunnel-<id>.service`) and reach the ingress controllers by **ClusterIP**. The
# `127.0.0.1:3208x` NodePorts this file named until 2026-11-16 no longer listen anywhere - measured:
#
#   ss -ltn | grep -cE ':32080|:32081'                     -> 0      (on .82)
#   curl -H 'Host: status.bismigel.dev' http://10.43.46.55/  -> 200
#
# Only public sites, public media (Jellyfin) and the public games remain on Cloudflare. Internal homelab/admin services
# (ArgoCD, Longhorn, the *arr stack, Forgejo, Vault, Immich, Grafana, Prometheus, etc.) move to NetBird + Authelia
# `*.lab.bismigel.dev` and must not be routed here.
#
# A hostname route that points at a dead port still resolves and still gets an Access challenge, so this drifts silently
# until someone opens the page. Story: the edge has one owner (bakuran-infra#11's finding, terraform side).
resource "cloudflare_zero_trust_tunnel_cloudflared_config" "main" {
  account_id = var.account_id
  tunnel_id  = "8dcc83bd-eb95-4c0d-8f71-b92a27d37649"
  config = {
    ingress = [
      { hostname = "ciceley.cc", service = var.public_target },
      { hostname = "www.ciceley.cc", service = var.public_target },
      { hostname = "bismigel.dev", service = var.public_target },
      { hostname = "www.bismigel.dev", service = var.public_target },
      { hostname = "miguelarbis.dev", service = var.public_target },
      { hostname = "www.miguelarbis.dev", service = var.public_target },
      { hostname = "status.bismigel.dev", service = var.public_target },
      { hostname = "jellyfin.bismigel.dev", service = var.public_target },
      { hostname = "tools.ciceley.cc", service = var.public_target },
      # Jiffley Shortlist, the product domain for the same app as the ciceley alias was: PUBLIC for the same
      # reason - the Access application gates `/admin`, not the hostname - and pointed at the public ingress
      # service exactly like the other public hosts, with no path rewrite (the app serves /healthz itself).
      { hostname = "shortlist.jiffley.com", service = var.public_target },
      # EasyShortlist is PUBLIC: only its /admin path is gated (the Access application below), not the ingress.
      # Same target as the other public hosts; routing it to admin_target would put the whole site behind Access.
      { hostname = "easyshortlist.ciceley.cc", service = var.public_target },
      { hostname = "realms.jiffley.com", service = var.public_target },
      { service = "http_status:404" },
    ]
  }
}
