resource "cloudflare_dns_record" "r_734d871adc" {
  zone_id = var.zone_id
  name    = "bismigel.dev"
  type    = "CNAME"
  content = "8dcc83bd-eb95-4c0d-8f71-b92a27d37649.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = null
}

resource "cloudflare_dns_record" "r_83125968ae" {
  zone_id = var.zone_id
  name    = "jellyfin.bismigel.dev"
  type    = "CNAME"
  content = "8dcc83bd-eb95-4c0d-8f71-b92a27d37649.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "tunnel"
}

resource "cloudflare_dns_record" "r_5f7cc0628c" {
  zone_id = var.zone_id
  name    = "www.bismigel.dev"
  type    = "CNAME"
  content = "8dcc83bd-eb95-4c0d-8f71-b92a27d37649.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = null
}
