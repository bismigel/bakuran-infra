# Cloudflare's own scan of jiffley.com (Security Center, 2026-11-28) reported three things that the
# other three zones already have and this one did not, measured at the edge on 2026-11-30:
#
#   always_use_https = off        bismigel.dev / ciceley.cc / miguelarbis.dev: on
#   min_tls_version  = 1.0        the others: 1.2
#   security_header  = disabled   the others: HSTS 180d, include_subdomains, no preload
#
# The zone is looked up rather than pinned in a variable, because the id is an identifier, not a
# setting, and a hardcoded id in a public repository is a value that has to be maintained by hand -
# which is how the tunnel ingress ended up with a hostname no file knew about.
# `data.cloudflare_zone.jiffley` is declared once, in records_jiffley.tf. Two blocks with one
# address is an init error ("Duplicate data cloudflare_zone configuration") - which is what a rebase
# looks like when both sides grew the same declaration independently.

resource "cloudflare_zone_setting" "jiffley_always_use_https" {
  zone_id    = data.cloudflare_zone.jiffley.id
  setting_id = "always_use_https"
  value      = "on"
}

resource "cloudflare_zone_setting" "jiffley_min_tls_version" {
  zone_id    = data.cloudflare_zone.jiffley.id
  setting_id = "min_tls_version"
  value      = "1.2"
}

# HSTS is a commitment, not a toggle: once a browser has seen it, it refuses plain HTTP to this host
# for max_age, and `include_subdomains` extends that to shortlist.jiffley.com. 15552000 (180 days) is
# what the other three zones already run, and `preload` stays false - preload is a one-way door via
# the browser lists, and this zone is a product domain, not a personal one.
resource "cloudflare_zone_setting" "jiffley_security_header" {
  zone_id    = data.cloudflare_zone.jiffley.id
  setting_id = "security_header"
  value = {
    strict_transport_security = {
      enabled            = true
      max_age            = 15552000
      include_subdomains = true
      preload            = false
      nosniff            = false
    }
  }
}
