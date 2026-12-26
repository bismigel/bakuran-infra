# Remaining Zero Trust applications. Only the public-site admin paths (and the tools lab pane) keep Access; internal
# homelab/admin apps move to NetBird + Authelia `*.lab.bismigel.dev`.

# Live since before this directory existed, and absent from it: the tools page (path-scoped, two destinations, so a
# plain domain would gate the wrong thing). Both were found by diffing the account's Access apps against this file.
resource "cloudflare_zero_trust_access_application" "tools" {
  account_id                 = var.account_id
  name                       = "Tools (private)"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["tools.ciceley.cc/lab", "tools.ciceley.cc/api/lab"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.household.id, precedence = 1 }]
}

# ---- Policies, declared instead of referenced by UUID (2026-11-18) ----

resource "cloudflare_zero_trust_access_policy" "household" {
  account_id = var.account_id
  name       = "Household"
  decision   = "allow"
  include = concat(
    [{ email = { email = var.operator_email } }],
    [for e in var.household_emails : { email = { email = e } }],
  )
}

resource "cloudflare_zero_trust_access_policy" "operator" {
  account_id = var.account_id
  name       = "Operator"
  decision   = "allow"
  include    = [{ email = { email = var.operator_email } }]
}

# Jiffley Shortlist (the same app, its own domain), added 2026-11-28. The site is public, `/admin` is not, and
# Cloudflare matches the most specific path. The path is the literal `/admin` - not `/admin*` - because that is the
# string the current application proves: Cloudflare's path matcher covers the subpaths, and the app gates its whole
# `/admin` route group itself (JWT + AAL2 + OPERATOR_EMAILS), so nothing escapes either way.
resource "cloudflare_zero_trust_access_application" "jiffley_shortlist_admin" {
  account_id                 = var.account_id
  name                       = "Jiffley Shortlist admin"
  type                       = "self_hosted"
  session_duration           = "8h"
  self_hosted_domains        = ["shortlist.jiffley.com/admin"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.operator.id, precedence = 1 }]
}
