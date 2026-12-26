# Custom WAF rules for jiffley.com. The Free plan allows a small number of these.
#
# This is a noise/attack-surface filter: block the common scanner probes
# (.env, .git, wp-login/wp-admin, xmlrpc.php, phpmyadmin, phpunit, .aws) before
# they reach the tunnel and origin, plus Realms' `/status.json` endpoint, which
# should never be served publicly. Legitimate public traffic on the zone is
# unaffected.
#
# Note: if jiffley.com already has a `default` ruleset for this phase created
# out of band, import it instead of creating a second one:
#   tofu import cloudflare_ruleset.jiffley_custom_waf <zone_id>/<ruleset_id>
resource "cloudflare_ruleset" "jiffley_custom_waf" {
  zone_id = data.cloudflare_zone.jiffley.zone_id
  name    = "default"
  kind    = "zone"
  phase   = "http_request_firewall_custom"

  rules = [
    {
      action      = "block"
      description = "Block Realms status.json and common scanner paths"
      enabled     = true
      expression  = "((http.host eq \"realms.jiffley.com\") and (http.request.uri.path eq \"/status.json\")) or (http.request.uri.path contains \"/.env\") or (http.request.uri.path contains \"/.git/\") or (http.request.uri.path contains \"/wp-login\") or (http.request.uri.path contains \"/wp-admin\") or (http.request.uri.path contains \"/xmlrpc.php\") or (http.request.uri.path contains \"/phpmyadmin\") or (http.request.uri.path contains \"/vendor/phpunit\") or (http.request.uri.path contains \"/.aws/\")"
    },
  ]
}

# Throttle Realms' authentication endpoints. `/ws` is deliberately not matched, so the game's websocket traffic is
# untouched. The Free plan allows one rate-limit rule, a 10-second window only, 5 requests per window and a fixed
# 10-second mitigation timeout. If jiffley.com already has a `default` ruleset for http_ratelimit created out of band,
# import it rather than creating a second one:
#   tofu import cloudflare_ruleset.jiffley_ratelimit <zone_id>/<ruleset_id>
resource "cloudflare_ruleset" "jiffley_ratelimit" {
  zone_id = data.cloudflare_zone.jiffley.zone_id
  name    = "default"
  kind    = "zone"
  phase   = "http_ratelimit"

  rules = [
    {
      action      = "block"
      description = "Throttle Realms register and login endpoints"
      enabled     = true
      expression  = "(http.host eq \"realms.jiffley.com\") and (http.request.uri.path eq \"/api/register\" or http.request.uri.path eq \"/api/login\")"
      ratelimit = {
        characteristics     = ["ip.src", "cf.colo.id"]
        period              = 10
        requests_per_period = 5
        mitigation_timeout  = 10
      }
    },
  ]
}
