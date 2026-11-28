# Remaining Zero Trust applications. Policies are inline, app-scoped policies;
# the provider imports the application and its policy references together.

resource "cloudflare_zero_trust_access_application" "books" {
  account_id                 = var.account_id
  name                       = "Books"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["lazylibrarian.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.household.id, precedence = 1 }]
}

resource "cloudflare_zero_trust_access_application" "media" {
  account_id       = var.account_id
  name             = "Homelab Media"
  type             = "self_hosted"
  session_duration = "730h"
  self_hosted_domains = [
    "sonarr.bismigel.dev", "radarr.bismigel.dev", "prowlarr.bismigel.dev",
    "bazarr.bismigel.dev", "qbittorrent.bismigel.dev", "sabnzbd.bismigel.dev",
    "homepage.bismigel.dev", "prometheus.bismigel.dev",
  ]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.household.id, precedence = 1 }]
}

resource "cloudflare_zero_trust_access_application" "longhorn" {
  account_id                 = var.account_id
  name                       = "Longhorn"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["longhorn.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.operator.id, precedence = 1 }]
}

resource "cloudflare_zero_trust_access_application" "agent" {
  account_id                 = var.account_id
  name                       = "Homelab Agent"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["agent.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.operator.id, precedence = 1 }]
}

# Reusable allow policy for the runbook (same allowlist as the other admin apps).
resource "cloudflare_zero_trust_access_policy" "runbook" {
  account_id = var.account_id
  name       = "Runbook"
  decision   = "allow"
  include = concat(
    [{ email = { email = "bismigel@pm.me" } }],
    [for e in var.household_emails : { email = { email = e } }],
  )
}

resource "cloudflare_zero_trust_access_application" "runbook" {
  account_id                 = var.account_id
  name                       = "Runbook"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["runbook.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.runbook.id, precedence = 1 }]
}

resource "cloudflare_zero_trust_access_application" "grafana" {
  account_id                 = var.account_id
  name                       = "Grafana"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["grafana.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.household.id, precedence = 1 }]
}
resource "cloudflare_zero_trust_access_policy" "forgejo" {
  account_id = var.account_id
  name       = "Forgejo"
  decision   = "allow"
  include = concat(
    [{ email = { email = "bismigel@pm.me" } }],
    [for e in var.household_emails : { email = { email = e } }],
  )
}

resource "cloudflare_zero_trust_access_application" "forgejo" {
  account_id                 = var.account_id
  name                       = "Forgejo"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["git.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.forgejo.id, precedence = 1 }]
}


# Live since before this directory existed, and absent from it: the tools page (path-scoped, two destinations, so a
# plain domain would gate the wrong thing) and the pane itself. Both were found by diffing the account's Access apps
# against this file - the same audit that found vault/tools missing from the tunnel.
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

# Story 7.5: Argo Workflows' own UI is the human pane for every runbook action. Behind Access like every other admin
# surface, with the same 24h session - the pane can submit a procedure, so it is not less sensitive than ArgoCD.
resource "cloudflare_zero_trust_access_application" "argo" {
  account_id                 = var.account_id
  name                       = "Argo Workflows"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["argo.bismigel.dev"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.household.id, precedence = 1 }]
}

# The container registry (story 15.11). Forgejo serves OCI under the SAME hostname as the git UI, and the app above puts
# that whole hostname behind Access. A registry client (buildah, docker, skopeo) discovers `https://git.bismigel.dev/v2/token`
# from the `WWW-Authenticate` header of `/v2/` and follows it - it cannot answer an SSO redirect, so today no client can
# authenticate from anywhere that is not holding a browser session. Measured 2026-11-18 from a pod in the cluster:
#
#   http://forgejo.forgejo.svc:3000/v2/  -> 401, realm = https://git.bismigel.dev/v2/token
#   https://git.bismigel.dev/v2/token    -> 302 -> bakuran.cloudflareaccess.com/.../access/login/git.bismigel.dev
#
# So: a PATH-scoped application for `/v2` with a `bypass` policy. Path scoping is the whole safety argument -
# `tools.ciceley.cc/lab` above proves the provider and the API accept it, and Cloudflare matches the most specific path
# first, so the git UI stays behind the allow policy untouched.
#
# This is not an open door: Forgejo's registry authenticates every request with its own token (`/v2/` answers 401 with no
# credentials), and a token is scoped per repository and per action (`read:package` / `write:package`). What the bypass
# removes is only the *SSO* layer, which a machine client can never satisfy.
# ACCEPTED RISK, and Cloudflare flags it as Critical — deliberately, with the evidence below, because a "Critical" that is
# never resolved either gets re-raised forever or gets ignored along with the ones that matter. Archived in Security Center on
# 2026-11-28 ("Overprovisioned Access Policies", subject `git.bismigel.dev/v2`).
#
# The bypass has to exist because a registry client discovers the auth realm BEFORE it can authenticate: buildah, docker and
# skopeo read `WWW-Authenticate` from an unauthenticated `GET /v2/`, and with SSO in front of that path they get a 302 to an
# HTML login page and fail. So the path is unauthenticated on purpose; the question is what it exposes, and that was measured
# on 2026-11-28 rather than assumed:
#
#   GET /v2/                              -> 401, WWW-Authenticate: Bearer realm="https://git.bismigel.dev/v2/token"
#   GET /v2/token?service=…&scope=…       -> 401 {"errors":[{"code":"UNAUTHORIZED"}]}
#   GET /v2/bismigel/checks/tags/list     -> 401
#   GET /                                  -> 302 -> bakuran.cloudflareaccess.com   (the UI stays gated)
#
resource "cloudflare_zero_trust_access_policy" "forgejo_registry" {
  account_id = var.account_id
  name       = "Forgejo registry (machine clients, no SSO)"
  decision   = "bypass"
  include    = [{ everyone = {} }]
}

resource "cloudflare_zero_trust_access_application" "forgejo_registry" {
  account_id                 = var.account_id
  name                       = "Forgejo container registry"
  type                       = "self_hosted"
  session_duration           = "24h"
  self_hosted_domains        = ["git.bismigel.dev/v2"]
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.forgejo_registry.id, precedence = 1 }]
}

# ---- Policies, declared instead of referenced by UUID (2026-11-18) ----
#
# These seven apps pointed at bare UUIDs (`policies = [{ id = "58ec6a0b-…" }]`), which are APP-SCOPED policies: they do not
# appear in the account's policy list and their rules — which emails, and therefore who gets in — existed only in
# Cloudflare's UI. A hand edit there would never have appeared in a plan. Each block below was written from the live
# definition (`GET /accounts/{id}/access/apps`, 2026-11-18), so the import is a capture, not a guess:
#
#   Argo Workflows, Tools, Books, Homelab Media, Grafana  -> household (two addresses)
#   ArgoCD, Longhorn, Homelab Agent                       -> operator only (one address)
#
# The operator-only three are left as they are: narrower than the household list is not a finding.

# 2026-11-29: the operator is prepended here too, the same shape as Forgejo/Runbook below.
# As imported, Household carried only var.household_emails, so the five apps attached to it
# (Grafana, Homelab Media, Books, Tools, Argo Workflows) sent Access OTP codes to the household
# gmail but never to the operator's pm.me -- Access does not send a code to an address no policy
# includes, so the failure was silent. Owner directive: every app reachable through bismigel@pm.me.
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


# Jiffley Shortlist (the same app, its own domain), added 2026-11-28. Identical shape and identical reason to
# `easyshortlist_admin` above: the site is public, `/admin` is not, and Cloudflare matches the most specific path. The
# path is the literal `/admin` - not `/admin*` - because that is the string the current application proves: Cloudflare's
# path matcher covers the subpaths, and the app gates its whole `/admin` route group itself (JWT + AAL2 +
# OPERATOR_EMAILS), so nothing escapes either way.
#
# A second application means a second AUD. It goes into Bitwarden as `easyshortlist-cf-access-aud` and must be
# reconciled with the app's ExternalSecret **with or before** the Ingress/kratos commit, or `/admin` refuses a valid
# Access session and the app looks broken rather than gated. The old application stays until the old host's 301 lands.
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

# Artifact Server as a Cloudflare Access *SaaS* OIDC application (added 2026-11-25). This is the opposite of the
# `self_hosted` apps above: it declares no domain, because it is not a gate. It makes Cloudflare the OpenID Connect
# identity provider that Artifact Server redirects browsers to, which is the only shape that coexists with the `/mcp`
# Bearer-authenticated path on the same hostname - a `self_hosted` application would 302 those clients to SSO.
#
# So the hostname stays reachable (tunnel.tf routes it, no Access wall in front), and the app authenticates itself:
# browsers through this OIDC flow, machines through API keys. Only the redirect URI is fixed - it is the callback this
# deployment serves at `https://artifact.bismigel.dev/auth/callback`.
#
# Fields deliberately omitted for a `saas` application (they belong to `self_hosted` and the provider rejects them here):
# `self_hosted_domains`, `auto_redirect_to_identity`, `http_only_cookie_attribute`.
#
# The operator policy is app-scoped and shared: the same single address that is allowed on ArgoCD, Longhorn and the agent
# controls who may log in and mint artifacts, so it is the same policy resource rather than a second copy of the list.
resource "cloudflare_zero_trust_access_application" "artifact_server" {
  account_id       = var.account_id
  name             = "Artifact Server"
  type             = "saas"
  session_duration = "168h"
  policies         = [{ id = cloudflare_zero_trust_access_policy.operator.id, precedence = 1 }]

  saas_app = {
    auth_type     = "oidc"
    grant_types   = ["authorization_code"]
    redirect_uris = ["https://artifact.bismigel.dev/auth/callback"]
    scopes        = ["openid", "email", "profile"]
  }
}

# HolyArrs gets its OWN application rather than joining the "Homelab Media" one, and that is
# deliberate: that app still declares the deprecated `self_hosted_domains`, so touching it makes the
# provider migrate it to `destinations` in the same apply. Measured 2026-12-09: the plan for that
# migration dropped all eight of its destinations and re-added only the new one - i.e. sonarr, radarr,
# prowlarr, bazarr, qbittorrent, sabnzbd, homepage and prometheus would have lost their SSO gate to
# add one media app. The migration belongs in its own PR, one app at a time, with a check before and
# after. This resource uses the modern `domain` attribute and touches nothing else.
resource "cloudflare_zero_trust_access_application" "holyarrs" {
  account_id                 = var.account_id
  name                       = "HolyArrs"
  type                       = "self_hosted"
  domain                     = "holyarrs.bismigel.dev"
  session_duration           = "730h"
  auto_redirect_to_identity  = false
  enable_binding_cookie      = false
  options_preflight_bypass   = false
  http_only_cookie_attribute = true
  policies                   = [{ id = cloudflare_zero_trust_access_policy.household.id, precedence = 1 }]
}
