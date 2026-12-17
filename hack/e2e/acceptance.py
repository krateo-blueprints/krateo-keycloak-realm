"""Acceptance of the portal's step-up ladder, driven with plain HTTP from the CI runner. Prints verdicts and claims only.

Never prints a token, a password, an OTP seed or any other Secret value: the test users' passwords, the OTP seed and the
admin token are read from Secrets through kubectl into memory, sent to Keycloak / authn, and nothing derived from them
except the decoded id_token claims named below (acr, auth_time, sub, groups) is written to stdout.

Checks (each prints `CHECK <id> PASS|FAIL`; the exit code is non-zero if any FAIL). j (helm template, no cluster) is
checked by stepup-ladder.sh.
  a  the portal client's authenticationFlowBindingOverrides.browser is the ladder flow's id, read back from Keycloak
  b  CONTROL: a plain portal sign-in (no acr_values) returns acr=silver and never asks for the OTP, for a user who HAS one
  c  a step-up (acr_values=gold, max_age=300) within 5 minutes of sign-in asks ONLY for the OTP and returns acr=gold
  d  a step-up past max_age (max_age=1 after a short wait) asks for the password THEN the OTP and returns acr=gold
  e  authn's /oidc/stepup accepts the gold code and issues the step-up credential with group krateo:loa:2, and
     /strategies advertises step-up for the portal entry
  f  the login page shows "Forgot Password?" and a reset-credentials flow sends the mail (read from the mail sink)
  g  a user with requiredActions [UPDATE_PASSWORD] is prompted to update the password after the password step
  h  a user without OTP who steps up to gold is prompted to configure TOTP
  i  a kc_idp_hint login redirects to the identity provider, and the redirector sits ALTERNATIVE between cookie and forms
  l  (l5-l7: with an active SSO session, only client_id + post_logout_redirect_uri: confirmation page, submit, redirect, session gone)
     RP-initiated logout against the realm rendered with the chart's defaults (parentClient.postLogoutRedirectUris unset):
     post_logout_redirect_uri <origin>/login and the callback are accepted; <origin>/not-allowed and another host's /login are not
  m  the email-actions client (emailActionsClient, default): identity-lifecycle's execute-actions-email names it with
     redirect_uri <origin>/login. Measured against Keycloak 26.6.3 and recorded verbatim:
     m1-m3 execute-actions-email: <origin>/login with the actions client is accepted (204), <origin>/not-allowed is refused (400),
           and <origin>/login with the PORTAL client is refused (400: the portal client was not widened)
     m4    what Keycloak stored for the client (flags, attributes, scopes, mappers, web origins, redirect URIs) and the portal's redirect URIs
     m5-m8 the client cannot get a code or token: authorization request (response_type=code), password grant, client credentials, device grant
     m9    the emailed link, followed with a cookie jar: VERIFY_EMAIL and UPDATE_PASSWORD completed, and where the user lands
  n  groupsFullPath (set true in the realm values): the stored group mapper has full.path "true", and the id_token of a member of
     the top-level group tenants carries "/tenants", not "tenants"
  t  the realm themes, on the Krateo Keycloak image. The theme draws its login pages in the browser, and the checks above read
     Keycloak's server-rendered forms, so the ladder realm sets emailTheme=krateo only; loginTheme is asserted on a second realm:
     t1 Keycloak stored loginTheme=krateo and emailTheme=krateo for the themed realm, and emailTheme=krateo (no loginTheme) for the ladder realm
     t2 the themed realm's login page serves the theme: its script bundle is under /login/krateo/ and answers 200
        (the theme's markers are drawn by its React bundle, so the served HTML itself holds only the bundle's URL)
     t3 the execute-actions email (m1, ladder realm) is the Krateo HTML (data-krateo-email frame and button) with a plain text part
     t4 NEGATIVE CONTROL: a realm rendered without loginTheme/emailTheme stores none and serves stock keycloak.v2 markup
"""

import base64
import hashlib
import hmac
import html
import http.cookiejar
import json
import os
import re
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

E = os.environ
KC = E["KC_URL"].rstrip("/")
AUTHN = E["AUTHN_URL"].rstrip("/")
MAIL = E["MAIL_URL"].rstrip("/")
REALM = E["REALM"]
THEMED_REALM = E["THEMED_REALM"]
CONTROL_REALM = E["CONTROL_REALM"]
CLIENT_ID = E["CLIENT_ID"]
REDIRECT = E["REDIRECT_URI"]
FLOW_ALIAS = E["FLOW_ALIAS"]
OIDC_CONFIG = E["OIDC_CONFIG"]
NS = E["NS"]
PUBLIC = ""  # the base Keycloak puts in its URLs (its configured hostname), read from the discovery document

failures = []


def verdict(n, ok, text):
    print("CHECK %s %s  %s" % (n, "PASS" if ok else "FAIL", text), flush=True)
    if not ok:
        failures.append(str(n))


def secret(name, key):
    """A Secret value, held in memory only."""
    out = subprocess.run(["kubectl", "-n", NS, "get", "secret", name, "-o", "go-template={{index .data \"%s\"}}" % key],
                         capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError("secret %s/%s not readable" % (name, key))
    return base64.b64decode(out.stdout).decode()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def call(opener, method, url, data=None, headers=None):
    """(status, headers, body); never raises on an HTTP status."""
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        r = opener.open(req, timeout=60)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def admin_get(path, realm=None):
    s, _, b = call(urllib.request.build_opener(), "GET", KC + "/admin/realms/" + (realm or REALM) + path,
                   headers={"Authorization": "Bearer " + secret("keycloak-admin-token", "token")})
    return s, (json.loads(b) if s == 200 else None)


def discover_public_base():
    s, _, b = call(urllib.request.build_opener(), "GET", "%s/realms/%s/.well-known/openid-configuration" % (KC, REALM))
    if s != 200:
        raise RuntimeError("discovery document: HTTP %d" % s)
    iss = json.loads(b)["issuer"].rstrip("/")
    suffix = "/realms/" + REALM
    return iss[:-len(suffix)] if iss.endswith(suffix) else iss


def to_kc(url):
    """A URL Keycloak built from its public hostname, reached through this runner's port-forward instead."""
    url = html.unescape(url)
    if url.startswith("/"):
        return KC + url
    return KC + url[len(PUBLIC):] if PUBLIC and url.startswith(PUBLIC) else url


def claims(jwt):
    p = jwt.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))


def show(c):
    print("    id_token claims: " + json.dumps({k: c.get(k) for k in ("acr", "groups", "auth_time", "sub")}, sort_keys=True), flush=True)


# ------------------------------------------------------------------------------------------------ browser sessions
last_step = [0]


def totp():
    """A 6-digit TOTP (RFC 6238, HMAC-SHA1, 30 s) over the raw seed; never reuses a time step (Keycloak refuses a replay)."""
    while int(time.time()) // 30 <= last_step[0]:
        time.sleep(1)
    step = int(time.time()) // 30
    last_step[0] = step
    h = hmac.new(secret("ladder-test", "otp-seed").encode(), struct.pack(">Q", step), hashlib.sha1).digest()
    o = h[-1] & 0x0F
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


class Session:
    """One browser: a cookie jar (Keycloak marks its cookies Secure for its https hostname; this runner speaks http)."""

    def __init__(self):
        jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)
        self.verifier = None

    def authorize(self, acr=None, max_age=None, idp_hint=None):
        self.verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
        challenge = base64.urlsafe_b64encode(hashlib.sha256(self.verifier.encode()).digest()).decode().rstrip("=")
        q = {"client_id": CLIENT_ID, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT,
             "state": "st", "nonce": "no", "code_challenge": challenge, "code_challenge_method": "S256"}
        if acr:
            q["acr_values"] = acr
        if max_age is not None:
            q["max_age"] = str(max_age)
        if idp_hint:
            q["kc_idp_hint"] = idp_hint
        return call(self.op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, REALM, urllib.parse.urlencode(q)))

    def post(self, body, fields):
        m = re.search(r'<form[^>]*action="([^"]+)"', body)
        if not m:
            raise RuntimeError("no form to submit")
        return call(self.op, "POST", to_kc(m.group(1)), urllib.parse.urlencode(fields).encode(),
                    {"Content-Type": "application/x-www-form-urlencoded"})


def classify(body):
    if 'name="otp"' in body:
        return "otp"
    if 'name="totp"' in body:
        return "configure-totp"
    if 'name="password-new"' in body:
        return "update-password"
    if 'name="password"' in body:
        return "password"
    return "unknown"


def drive(sess, resp, user, stop_on=()):
    """Answer the forms Keycloak shows until it redirects. Returns dict(prompts=[...], code=, location=, stopped=)."""
    prompts = []
    for _ in range(8):
        s, h, b = resp
        if s in (302, 303):
            loc = h.get("Location", "")
            # Keycloak sends a user with a pending required action to its own /login-actions/required-action URL
            if "/login-actions/" in loc and (loc.startswith("/") or (PUBLIC and loc.startswith(PUBLIC))):
                resp = call(sess.op, "GET", to_kc(loc))
                continue
            code = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query).get("code", [None])[0]
            return {"prompts": prompts, "code": code, "location": loc}
        if s != 200:
            raise RuntimeError("HTTP %d after prompts %s" % (s, prompts))
        kind = classify(b)
        if kind == "unknown":
            title = re.search(r"<title>(.*?)</title>", b, re.S)
            err = re.search(r'class="[^"]*alert[^"]*"[^>]*>(.*?)</', b, re.S)
            raise RuntimeError("unexpected page after prompts %s: title=%r alert=%r" % (
                prompts, title.group(1).strip() if title else None, re.sub(r"\s+", " ", err.group(1)).strip()[:160] if err else None))
        prompts.append(kind)
        if kind in stop_on:
            return {"prompts": prompts, "stopped": kind}
        if kind == "password":
            resp = sess.post(b, {"username": user, "password": secret("ladder-test", user + "-password"), "credentialId": ""})
        elif kind == "otp":
            resp = sess.post(b, {"otp": totp(), "login": "Sign In"})
        else:
            raise RuntimeError("prompted for %s, which this test does not answer (prompts %s)" % (kind, prompts))
    raise RuntimeError("too many forms: %s" % prompts)


def exchange(sess, code):
    s, _, b = call(urllib.request.build_opener(), "POST", "%s/realms/%s/protocol/openid-connect/token" % (KC, REALM),
                   urllib.parse.urlencode({"grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT,
                                           "client_id": CLIENT_ID, "code_verifier": sess.verifier}).encode(),
                   {"Content-Type": "application/x-www-form-urlencoded"})
    j = json.loads(b) if b.startswith("{") else {}
    if "id_token" not in j:
        raise RuntimeError("token exchange failed: HTTP %d %s" % (s, j.get("error_description") or j.get("error")))
    return claims(j["id_token"])


def signin(sess, user, acr=None, max_age=None):
    r = drive(sess, sess.authorize(acr, max_age), user)
    if not r.get("code"):
        raise RuntimeError("no authorization code (prompts %s, location %s)" % (r["prompts"], r.get("location")))
    return r, exchange(sess, r["code"])


# ------------------------------------------------------------------------------------------------ checks
def check_a():
    s, cl = admin_get("/clients?clientId=" + urllib.parse.quote(CLIENT_ID))
    if s != 200 or not cl:
        verdict("a", False, "client %s not readable (HTTP %s)" % (CLIENT_ID, s))
        return
    ov = cl[0].get("authenticationFlowBindingOverrides") or {}
    flows = admin_get("/authentication/flows")[1] or []
    by_id = {f["id"]: f["alias"] for f in flows}
    want = [f["id"] for f in flows if f["alias"] == FLOW_ALIAS]
    print("    client %s: authenticationFlowBindingOverrides keys=%s, browser -> flow %r (ladder flow id(s): %d)"
          % (CLIENT_ID, sorted(ov), by_id.get(ov.get("browser")), len(want)))
    s, rl = admin_get("")
    print("    realm %s: acr.loa.map = %s" % (REALM, ((rl or {}).get("attributes") or {}).get("acr.loa.map")))
    s, ex = admin_get("/authentication/flows/%s/executions" % urllib.parse.quote(FLOW_ALIAS))
    for e in ex or []:
        cfg = ""
        if e.get("authenticationConfig"):
            c = admin_get("/authentication/config/" + e["authenticationConfig"])[1] or {}
            cfg = "  config=" + json.dumps(c.get("config"), sort_keys=True)
        print("    %s%s %s [%s]%s" % ("  " * e.get("level", 0), e.get("displayName"), e.get("providerId") or "(subflow)", e.get("requirement"), cfg))
    verdict("a", len(want) == 1 and ov.get("browser") == want[0],
            "browser override of %s is the id of flow %r" % (CLIENT_ID, FLOW_ALIAS))
    return ex or []


def check_b():
    try:
        r, c = signin(Session(), "ladder-otp")
        show(c)
        verdict("b", c.get("acr") == "silver" and r["prompts"] == ["password"],
                "plain sign-in of a user WITH an authenticator: acr=%s prompts=%s (want silver, ['password'])" % (c.get("acr"), r["prompts"]))
    except Exception as e:
        verdict("b", False, "plain sign-in: %s" % e)


def check_c():
    try:
        sess = Session()
        r1, c1 = signin(sess, "ladder-otp")
        r2, c2 = signin(sess, "ladder-otp", "gold", 300)
        show(c1)
        show(c2)
        verdict("c", c2.get("acr") == "gold" and r1["prompts"] == ["password"] and r2["prompts"] == ["otp"],
                "step-up within max_age=300: prompts=%s acr=%s (want ['otp'], gold)" % (r2["prompts"], c2.get("acr")))
    except Exception as e:
        verdict("c", False, "step-up within max_age: %s" % e)


def check_d():
    try:
        sess = Session()
        signin(sess, "ladder-otp")
        time.sleep(3)
        r2, c2 = signin(sess, "ladder-otp", "gold", 1)
        show(c2)
        verdict("d", c2.get("acr") == "gold" and r2["prompts"] == ["password", "otp"],
                "step-up past max_age=1: prompts=%s acr=%s (want ['password', 'otp'], gold)" % (r2["prompts"], c2.get("acr")))
    except Exception as e:
        verdict("d", False, "step-up past max_age: %s" % e)


def check_k():
    """INFO: what Keycloak does with auth_time (and amr) on an OTP-only step-up. Asserts only k3: prompts ['otp'], acr gold."""
    try:
        sess = Session()
        _, c0 = signin(sess, "ladder-otp")
        t0 = c0.get("auth_time")
        t_signin = int(time.time())
        time.sleep(20)
        r3, c3 = signin(sess, "ladder-otp", "gold")
        t3 = int(time.time())
        r5, c5 = signin(sess, "ladder-otp", "gold", 3600)
        t5 = int(time.time())
        print("    INFO k1 plain sign-in: auth_time T0=%s (signed in at %s) amr=%s acr=%s" % (t0, t_signin, c0.get("amr"), c0.get("acr")))
        print("    INFO k3 gold, no max_age: prompts=%s acr=%s auth_time T1=%s amr=%s; T1-T0=%s; step-up completed at %s (T1-that=%s)"
              % (r3["prompts"], c3.get("acr"), c3.get("auth_time"), c3.get("amr"), c3.get("auth_time", 0) - t0, t3, c3.get("auth_time", 0) - t3))
        print("    INFO k4 auth_time %s by the OTP step" % ("KEPT from the password sign-in (T1 == T0)" if c3.get("auth_time") == t0 else "REFRESHED (T1 != T0)"))
        print("    INFO k5 gold, max_age=3600: prompts=%s acr=%s auth_time=%s amr=%s; minus T0=%s; completed at %s" % (
            r5["prompts"], c5.get("acr"), c5.get("auth_time"), c5.get("amr"), c5.get("auth_time", 0) - t0, t5))
        print("    INFO realm emits amr in the id_token today: %s" % any("amr" in c for c in (c0, c3, c5)))
        verdict("k", r3["prompts"] == ["otp"] and c3.get("acr") == "gold",
                "step-up without max_age 20 s after sign-in: prompts=%s acr=%s (want ['otp'], gold)" % (r3["prompts"], c3.get("acr")))
    except Exception as e:
        verdict("k", False, "auth_time measurement: %s" % e)


def check_e():
    try:
        s, _, b = call(urllib.request.build_opener(), "GET", AUTHN + "/strategies")
        entry = [x for x in json.loads(b) if x.get("kind") == "oidc" and x.get("name") == OIDC_CONFIG] if s == 200 else []
        ext = (entry[0].get("extensions") or {}) if entry else {}
        print("    /strategies entry %s: stepUpPath=%s stepUpAcrValues=%s stepUpMaxAge=%s" % (
            OIDC_CONFIG, ext.get("stepUpPath"), ext.get("stepUpAcrValues"), ext.get("stepUpMaxAge")))
        verdict("e1", bool(entry) and ext.get("stepUpPath") == "/oidc/stepup" and ext.get("stepUpAcrValues") == "gold" and ext.get("stepUpMaxAge") == "300",
                "/strategies advertises step-up (acr gold, max age 300 s) for the portal entry")
    except Exception as e:
        verdict("e1", False, "/strategies: %s" % e)
    try:
        sess = Session()
        r = drive(sess, sess.authorize("gold", 300), "ladder-otp")
        if not r.get("code"):
            raise RuntimeError("no code (prompts %s)" % r["prompts"])
        s, _, b = call(urllib.request.build_opener(), "POST", "%s/oidc/stepup?name=%s" % (AUTHN, OIDC_CONFIG), b"",
                       {"X-Auth-Code": r["code"], "X-Code-Verifier": sess.verifier})
        j = json.loads(b) if b.startswith("{") else {}
        if s != 200:
            raise RuntimeError("authn /oidc/stepup HTTP %d cause=%s message=%s" % (s, j.get("cause") or j.get("reason"), j.get("message")))
        groups = j.get("groups") or []
        print("    sign-in prompts %s; authn step-up groups: %s" % (r["prompts"], json.dumps(groups)), flush=True)
        verdict("e2", "krateo:loa:2" in groups, "authn /oidc/stepup accepted the gold code: groups include krateo:loa:2")
    except Exception as e:
        verdict("e2", False, "authn step-up: %s" % e)


def check_f():
    try:
        sess = Session()
        s, _, b = sess.authorize()
        link = re.search(r'<a[^>]*href="([^"]*reset-credentials[^"]*)"[^>]*>\s*([^<]*?)\s*</a>', b, re.S)
        print("    login page link: %r" % (re.sub(r"\s+", " ", link.group(2)) if link else None))
        verdict("f1", s == 200 and bool(link) and "Forgot Password?" in link.group(2), "the portal's login page shows the Forgot Password? link")
        if not link:
            verdict("f2", False, "no reset link to follow")
            return
        s, _, b = call(sess.op, "GET", to_kc(link.group(1)))
        s, _, b = sess.post(b, {"username": "ladder-reset"}) if s == 200 else (s, None, "")
        sent = None
        for _ in range(30):
            ms = json.loads(call(urllib.request.build_opener(), "GET", MAIL + "/api/v1/messages")[2] or "{}").get("messages") or []
            sent = [m for m in ms if any(t.get("Address") == "ladder-reset@example.test" for t in m.get("To") or [])]
            if sent:
                break
            time.sleep(2)
        print("    reset POST HTTP %s; mails for the user: %d (subject %r)" % (s, len(sent or []), (sent or [{}])[0].get("Subject")))
        verdict("f2", bool(sent), "a reset-credentials flow started for the portal client sent its mail (mail sink)")
    except Exception as e:
        verdict("f1", False, "reset: %s" % e)
        verdict("f2", False, "reset: %s" % e)


def check_g():
    try:
        s, us = admin_get("/users?exact=true&username=ladder-pwupdate")
        print("    ladder-pwupdate requiredActions in Keycloak: %s" % ((us or [{}])[0].get("requiredActions") if us else "unreadable HTTP %s" % s))
        s, ra = admin_get("/authentication/required-actions")
        print("    realm required actions (alias enabled/default): %s" % ", ".join(
            "%s %s/%s" % (a.get("alias"), a.get("enabled"), a.get("defaultAction")) for a in (ra or [])))
        sess = Session()
        r = drive(sess, sess.authorize(), "ladder-pwupdate", stop_on=("update-password",))
        verdict("g", r["prompts"] == ["password", "update-password"], "UPDATE_PASSWORD user: prompts=%s (want password, then update-password)" % r["prompts"])
    except Exception as e:
        verdict("g", False, "UPDATE_PASSWORD sign-in: %s" % e)


def check_h():
    try:
        sess = Session()
        r = drive(sess, sess.authorize("gold", 300), "ladder-nootp", stop_on=("configure-totp",))
        verdict("h", r["prompts"] == ["password", "configure-totp"], "user without OTP stepping up to gold: prompts=%s (want password, then configure-totp)" % r["prompts"])
        sess2 = Session()
        r2, c2 = signin(sess2, "ladder-nootp")
        verdict("h-control", r2["prompts"] == ["password"] and c2.get("acr") == "silver",
                "the same user's plain sign-in is not asked to enroll: prompts=%s acr=%s" % (r2["prompts"], c2.get("acr")))
    except Exception as e:
        verdict("h", False, "step-up without OTP: %s" % e)


def check_i(executions):
    try:
        sess = Session()
        s, h, _ = sess.authorize(idp_hint="ladder-idp")
        loc = h.get("Location", "") if s in (302, 303) else ""
        print("    kc_idp_hint=ladder-idp: HTTP %s, redirect to %s" % (s, urllib.parse.urlsplit(loc).netloc + urllib.parse.urlsplit(loc).path))
        # Keycloak answers with its own broker endpoint, which redirects on to the provider.
        hop1 = "/broker/ladder-idp/login" in loc
        s2, h2, _ = call(sess.op, "GET", to_kc(loc)) if hop1 else (0, {}, "")
        loc2 = h2.get("Location", "") if s2 in (302, 303) else ""
        print("    broker endpoint: HTTP %s, redirect to %s" % (s2, urllib.parse.urlsplit(loc2).netloc + urllib.parse.urlsplit(loc2).path))
        ok_redirect = hop1 and loc2.startswith("https://github.com/login/oauth/authorize") and "client_id=ladder-dummy-client" in loc2
        top = [e for e in executions if e.get("level") == 0]
        order = [(e.get("providerId") or "subflow", e.get("requirement")) for e in top]
        print("    top-level executions: %s" % order)
        ok_order = order[:3] == [("auth-cookie", "ALTERNATIVE"), ("identity-provider-redirector", "ALTERNATIVE"), ("subflow", "ALTERNATIVE")]
        verdict("i", ok_redirect and ok_order, "kc_idp_hint redirects to the identity provider; redirector ALTERNATIVE between cookie and forms")
    except Exception as e:
        verdict("i", False, "kc_idp_hint: %s" % e)


def check_l():
    """Keycloak's end_session_endpoint with client_id and post_logout_redirect_uri and no id_token_hint: a valid URI is
    answered with a 302 straight to that URI (measured on Keycloak 26.6.3: no session and no id_token_hint, so there is nothing to confirm),
    an unlisted one with HTTP 400 and Keycloak's own "Invalid redirect uri" error page.
    The status and the distinguishing page text are printed so the answers are on record."""
    try:
        s, _, b = call(urllib.request.build_opener(), "GET", "%s/realms/%s/.well-known/openid-configuration" % (KC, REALM))
        end_session = json.loads(b)["end_session_endpoint"]
        u = urllib.parse.urlsplit(REDIRECT)
        origin = "%s://%s" % (u.scheme, u.netloc)
        opener = urllib.request.build_opener(NoRedirect)
        cases = (("l1", origin + "/login", True, "<origin>/login (derived from the callback's origin)"),
                 ("l2", REDIRECT, True, "the callback URI (positive control: redirectUris still accepted)"),
                 ("l3", origin + "/not-allowed", False, "<origin>/not-allowed (negative control)"),
                 ("l4", "https://other.example.com/login", False, "another host's /login (negative control)"))
        for n, uri, accepted, what in cases:
            url = "%s?%s" % (to_kc(end_session), urllib.parse.urlencode({"client_id": CLIENT_ID, "post_logout_redirect_uri": uri}))
            s, h, body = call(opener, "GET", url)
            text = re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", body))).strip()
            invalid = "invalid redirect uri" in text.lower()
            redirected = s in (302, 303) and h.get("Location") == uri and not invalid
            at = text.lower().find("invalid redirect uri")
            print("    %s %s: HTTP %s, Location %r, error text %r" % (n, uri, s, h.get("Location"), text[max(at, 0):at + 40] if invalid else ""), flush=True)
            if accepted:
                verdict(n, redirected, "post_logout_redirect_uri %s is accepted (HTTP 302 to that URI, no 'Invalid redirect uri')" % what)
            else:
                verdict(n, invalid and s == 400, "post_logout_redirect_uri %s is rejected (HTTP 400, 'Invalid redirect uri')" % what)
        check_l_session(end_session)
    except Exception as e:
        verdict("l", False, "RP-initiated logout: %s" % e)


def check_l_session(end_session):
    """The portal sends only client_id and post_logout_redirect_uri (no id_token_hint: the browser never holds the ID token).
    With an active SSO session Keycloak asks for confirmation; the form is then submitted as a browser would (same cookie
    jar, the form's action and every input it carries). Without a session (l1) it redirects straight away."""
    try:
        sess = Session()
        signin(sess, "ladder-nootp")
        u = urllib.parse.urlsplit(REDIRECT)
        uri = "%s://%s/login" % (u.scheme, u.netloc)
        url = "%s?%s" % (to_kc(end_session), urllib.parse.urlencode({"client_id": CLIENT_ID, "post_logout_redirect_uri": uri}))
        s, h, body = call(sess.op, "GET", url)
        text = re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", body))).strip()
        form = re.search(r"<form[^>]*action=\"([^\"]+)\"[^>]*>(.*?)</form>", body, re.S)
        action = html.unescape(form.group(1)) if form else None
        fields = {}
        for tag in re.findall(r"<(?:input|button)\b[^>]*>", form.group(2) if form else ""):
            nm = re.search(r'name="([^"]*)"', tag)
            if nm:
                fields[nm.group(1)] = html.unescape((re.search(r'value="([^"]*)"', tag) or [None, ""])[1])
        question = re.search(r"Do you want to log out\??", text, re.I)
        print("    l5 with an SSO session: HTTP %s, Location %r, question %r, form action %r, form fields %s" % (
            s, h.get("Location"), question.group(0) if question else None,
            urllib.parse.urlsplit(action).path if action else None, sorted(fields)), flush=True)
        verdict("l5", s == 200 and bool(question) and bool(form),
                "with an SSO session and no id_token_hint, the logout request is answered with the 'Do you want to log out?' confirmation form (HTTP 200)")
        if not (s == 200 and form):
            verdict("l6", False, "no confirmation form to submit")
            return
        s2, h2, b2 = call(sess.op, "POST", to_kc(action), urllib.parse.urlencode(fields).encode(),
                          {"Content-Type": "application/x-www-form-urlencoded"})
        print("    l6 confirmation submitted: HTTP %s, Location %r" % (s2, h2.get("Location")), flush=True)
        verdict("l6", s2 in (302, 303) and h2.get("Location") == uri,
                "submitting the confirmation redirects (302) to the post_logout_redirect_uri %s" % uri)
        # The session is gone: the next authorization request asks for the password again.
        s3, _, b3 = sess.authorize()
        verdict("l7", s3 == 200 and classify(b3) == "password", "after the confirmed logout the SSO session is gone (sign-in asks for the password)")
    except Exception as e:
        verdict("l5", False, "RP-initiated logout with a session: %s" % e)


def admin_call(method, path, body=None, query=None):
    """(status, body text) of an admin REST call with the admin token; never raises on an HTTP status."""
    url = KC + "/admin/realms/" + REALM + path + ("?" + urllib.parse.urlencode(query) if query else "")
    headers = {"Authorization": "Bearer " + secret("keycloak-admin-token", "token")}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    s, _, b = call(urllib.request.build_opener(), method, url, data, headers)
    return s, b


def page_text(body):
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", re.sub(r"(?s)<(script|style).*?</\1>", " ", body)))).strip()


def form_of(body):
    """(action, fields) of the page's first form: every named input and button with its value."""
    form = re.search(r"<form[^>]*action=\"([^\"]+)\"[^>]*>(.*?)</form>", body, re.S)
    if not form:
        return None, {}
    fields = {}
    for tag in re.findall(r"<(?:input|button)\b[^>]*>", form.group(2)):
        nm = re.search(r'name="([^"]*)"', tag)
        if nm:
            fields[nm.group(1)] = html.unescape((re.search(r'value="([^"]*)"', tag) or [None, ""])[1])
    return html.unescape(form.group(1)), fields


def via_kc(url):
    """Any absolute URL (whatever host Keycloak wrote into it) reached through this runner's port-forward."""
    u = urllib.parse.urlsplit(html.unescape(url))
    return KC + u.path + ("?" + u.query if u.query else "")


def login_page(realm):
    """(status, html, resource URLs) of the realm's login page for its portal client."""
    q = {"client_id": CLIENT_ID, "response_type": "code", "scope": "openid", "state": "st", "redirect_uri": REDIRECT,
         "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(b"theme-probe").digest()).decode().rstrip("="), "code_challenge_method": "S256"}
    sess = Session()
    s, h, b = call(sess.op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, realm, urllib.parse.urlencode(q)))
    for _ in range(5):  # redirects carry Keycloak's public hostname: follow them through the port-forward
        if s not in (302, 303):
            break
        loc = h.get("Location", "")
        print("    t login redirect (%s): HTTP %s Location %r" % (realm, s, loc), flush=True)
        if not (loc.startswith("/") or loc.startswith(PUBLIC + "/")):
            break  # left Keycloak (e.g. the client's redirect_uri with an error): the caller's assertions will fail on it
        s, h, b = call(sess.op, "GET", via_kc(loc))
    return s, b, sorted(set(html.unescape(x) for x in re.findall(r'(?:src|href)="([^"]*/resources/[^"]*)"', b)))


def check_t():
    """The realm themes (see the module docstring, t). Never prints a secret."""
    try:
        s, realm = admin_get("", THEMED_REALM)
        stored = {k: (realm or {}).get(k) for k in ("loginTheme", "emailTheme")}
        s0, ladder = admin_get("")
        lstored = {k: (ladder or {}).get(k) for k in ("loginTheme", "emailTheme")}
        print("    t1 stored by Keycloak: realm %s %s; realm %s %s" % (THEMED_REALM, json.dumps(stored, sort_keys=True), REALM, json.dumps(lstored, sort_keys=True)), flush=True)
        verdict("t1", s == 200 and s0 == 200 and stored == {"loginTheme": "krateo", "emailTheme": "krateo"}
                and lstored == {"loginTheme": None, "emailTheme": "krateo"},
                "Keycloak stored loginTheme=krateo and emailTheme=krateo for the themed realm, and emailTheme=krateo with no loginTheme for the ladder realm")

        s, b, res = login_page(THEMED_REALM)
        print("    t2 login page: HTTP %s, %d resource URLs, e.g. %s" % (s, len(res), [urllib.parse.urlsplit(r).path for r in res[:3]]), flush=True)
        themed = [r for r in res if "/login/krateo/" in r]
        stock = [r for r in res if "/login/keycloak.v2/" in r]
        scripts = [r for r in themed if urllib.parse.urlsplit(r).path.endswith(".js")]
        fetched = [(r, call(urllib.request.build_opener(), "GET", via_kc(r))[0]) for r in scripts]
        print("    t2 theme resources: %d, of which scripts %d (served: %s); stock keycloak.v2 resources %d" % (
            len(themed), len(scripts), fetched, len(stock)), flush=True)
        verdict("t2", s == 200 and bool(themed) and bool(scripts) and all(c == 200 for _, c in fetched) and not stock,
                "the themed realm's login page serves the Krateo theme (its script bundle under /login/krateo/ answers 200) and no keycloak.v2 resources")

        sc, bc, resc = login_page(CONTROL_REALM)
        tc = [r for r in resc if "/login/krateo/" in r]
        sk = [r for r in resc if "/login/keycloak.v2/" in r]
        print("    t4 control realm %s login page: HTTP %s, %d resource URLs (keycloak.v2 %d, krateo %d), username field %s, data-krateo in HTML %s" % (
            CONTROL_REALM, sc, len(resc), len(sk), len(tc), 'name="username"' in bc, "data-krateo" in bc), flush=True)
        s2, _, b2 = call(urllib.request.build_opener(), "GET", KC + "/admin/realms/" + CONTROL_REALM,
                         headers={"Authorization": "Bearer " + secret("keycloak-admin-token", "token")})
        cstored = {k: json.loads(b2).get(k) for k in ("loginTheme", "emailTheme")} if s2 == 200 else None
        print("    t4 control realm stored: %s" % json.dumps(cstored, sort_keys=True), flush=True)
        verdict("t4", sc == 200 and bool(sk) and not tc and 'name="username"' in bc and "data-krateo" not in bc and cstored is not None
                and not cstored["loginTheme"] and not cstored["emailTheme"],
                "a realm without loginTheme/emailTheme stores none and serves the stock keycloak.v2 login page, not the Krateo theme")
    except Exception as e:
        verdict("t", False, "realm themes: %s" % e)


def check_n():
    """groupsFullPath (realm values set it true): the stored mapper says full.path "true", and the id_token of a plain sign-in of a member
    of the top-level group `tenants` (added here through the admin API) carries "/tenants", not "tenants". Prints no token."""
    try:
        s, cl = admin_get("/clients?clientId=" + urllib.parse.quote(CLIENT_ID))
        mp = [m for m in ((cl or [{}])[0].get("protocolMappers") or []) if m.get("protocolMapper") == "oidc-group-membership-mapper"]
        stored = [(m.get("config") or {}).get("full.path") for m in mp]
        verdict("n1", s == 200 and stored == ["true"], "stored group mapper of %s: full.path %s (want ['true'])" % (CLIENT_ID, stored))
        _, us = admin_get("/users?exact=true&username=ladder-otp")
        _, gs = admin_get("/groups?exact=true&search=tenants")
        gs = [g for g in gs or [] if g.get("name") == "tenants"]
        if not us or len(gs) != 1:
            verdict("n2", False, "ladder-otp (%s) or group tenants (%s) not found" % (len(us or []), len(gs)))
            return
        s, b = admin_call("PUT", "/users/%s/groups/%s" % (us[0]["id"], gs[0]["id"]))
        r, c = signin(Session(), "ladder-otp")
        show(c)
        g = c.get("groups") or []
        verdict("n2", s in (200, 204) and "/tenants" in g and "tenants" not in g,
                "member of tenants (PUT HTTP %s): id_token groups %s must hold /tenants and not tenants" % (s, json.dumps(g)))
    except Exception as e:
        verdict("n", False, "groupsFullPath sign-in: %s" % e)


def check_m():
    """The email-actions client (see the module docstring, m). Prints each answer verbatim; never prints the new password."""
    try:
        actions_id = "krateo-email-actions"
        u = urllib.parse.urlsplit(REDIRECT)
        origin = "%s://%s" % (u.scheme, u.netloc)
        login = origin + "/login"
        s, us = admin_get("/users?exact=true&username=ladder-actions")
        if s != 200 or not us:
            verdict("m1", False, "user ladder-actions not readable (HTTP %s)" % s)
            return
        uid = us[0]["id"]
        print("    ladder-actions before: emailVerified=%s requiredActions=%s" % (us[0].get("emailVerified"), us[0].get("requiredActions")), flush=True)

        def mails():
            ms = json.loads(call(urllib.request.build_opener(), "GET", MAIL + "/api/v1/messages")[2] or "{}").get("messages") or []
            return [m for m in ms if any(t.get("Address") == "ladder-actions@example.test" for t in m.get("To") or [])]

        def send(client_id, redirect_uri):
            return admin_call("PUT", "/users/%s/execute-actions-email" % uid, ["VERIFY_EMAIL", "UPDATE_PASSWORD"],
                              {"client_id": client_id, "redirect_uri": redirect_uri})

        # The refusals first: they must send no mail, so the single mail that arrives afterwards is the accepted one.
        s2, b2 = send(actions_id, origin + "/not-allowed")
        print("    m2 client_id=%s redirect_uri=%s: HTTP %s body %r" % (actions_id, origin + "/not-allowed", s2, b2.strip()[:160]), flush=True)
        verdict("m2", s2 == 400, "execute-actions-email with the actions client and <origin>/not-allowed is refused (HTTP 400)")
        s3, b3 = send(CLIENT_ID, login)
        print("    m3 client_id=%s redirect_uri=%s: HTTP %s body %r" % (CLIENT_ID, login, s3, b3.strip()[:160]), flush=True)
        verdict("m3", s3 == 400, "execute-actions-email with the PORTAL client and <origin>/login is refused (HTTP 400): the portal client was not widened")
        time.sleep(3)
        verdict("m3-mail", len(mails()) == 0, "the two refusals sent no mail (mails for the user: %d)" % len(mails()))
        s1, b1 = send(actions_id, login)
        print("    m1 client_id=%s redirect_uri=%s: HTTP %s body %r" % (actions_id, login, s1, b1.strip()[:160]), flush=True)
        verdict("m1", s1 == 204, "execute-actions-email with the actions client and <origin>/login is accepted (HTTP 204)")

        # m4: what Keycloak stored.
        s, cl = admin_get("/clients?clientId=" + urllib.parse.quote(actions_id))
        c = (cl or [{}])[0]
        a = c.get("attributes") or {}
        shown = {k: c.get(k) for k in ("enabled", "publicClient", "bearerOnly", "standardFlowEnabled", "implicitFlowEnabled",
                                       "directAccessGrantsEnabled", "serviceAccountsEnabled", "frontchannelLogout", "fullScopeAllowed",
                                       "redirectUris", "webOrigins", "defaultClientScopes", "optionalClientScopes")}
        shown["protocolMappers"] = [m.get("name") for m in c.get("protocolMappers") or []]
        for k in ("oauth2.device.authorization.grant.enabled", "oidc.ciba.grant.enabled", "standard.token.exchange.enabled",
                  "post.logout.redirect.uris"):
            shown["attr " + k] = a.get(k)
        print("    m4 stored client: " + json.dumps(shown, sort_keys=True), flush=True)
        want = {"enabled": True, "publicClient": True, "bearerOnly": False, "standardFlowEnabled": False, "implicitFlowEnabled": False,
                "directAccessGrantsEnabled": False, "serviceAccountsEnabled": False, "webOrigins": [], "redirectUris": [login],
                "protocolMappers": [], "defaultClientScopes": [], "optionalClientScopes": [],
                "attr oauth2.device.authorization.grant.enabled": "false", "attr oidc.ciba.grant.enabled": "false",
                "attr standard.token.exchange.enabled": "false", "attr post.logout.redirect.uris": None}
        bad = {k: shown.get(k) for k, v in want.items() if shown.get(k) != v}
        verdict("m4", s == 200 and bool(cl) and not bad, "Keycloak stored the client as rendered (differences: %s)" % (json.dumps(bad, sort_keys=True) or "none"))
        s, pc = admin_get("/clients?clientId=" + urllib.parse.quote(CLIENT_ID))
        pred = (pc or [{}])[0].get("redirectUris")
        print("    m4 portal client redirectUris: %s" % json.dumps(pred), flush=True)
        verdict("m4-portal", pred == [REDIRECT], "the portal client's redirect URIs are exactly the callback %s" % REDIRECT)

        # m5-m8: no code and no token for this client.
        sess = Session()
        q = {"client_id": actions_id, "response_type": "code", "scope": "openid", "redirect_uri": login, "state": "st"}
        s, h, b = call(sess.op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, REALM, urllib.parse.urlencode(q)))
        loc = h.get("Location", "")
        print("    m5 authorization request (response_type=code): HTTP %s, Location %r, page text %r" % (s, loc, page_text(b)[:200]), flush=True)
        got_code = "code=" in urllib.parse.urlsplit(loc).query
        asked = classify(b) in ("password", "otp") or 'name="username"' in b
        refused = "unauthorized_client" in loc or "unauthorized_client" in b or "not allowed" in page_text(b).lower() or s >= 400
        verdict("m5", not got_code and not asked and refused, "an authorization request with response_type=code is refused: no code, no login form")
        tok = "%s/realms/%s/protocol/openid-connect/token" % (KC, REALM)
        hdr = {"Content-Type": "application/x-www-form-urlencoded"}
        for n, form, what in (
                ("m6", {"grant_type": "password", "client_id": actions_id, "username": "ladder-actions", "password": "x", "scope": "openid"}, "password grant"),
                ("m7", {"grant_type": "client_credentials", "client_id": actions_id}, "client credentials grant"),
                ("m8", {"grant_type": "urn:ietf:params:oauth:grant-type:device_code", "client_id": actions_id, "device_code": "x"}, "device code grant")):
            s, _, b = call(urllib.request.build_opener(), "POST", tok, urllib.parse.urlencode(form).encode(), hdr)
            j = json.loads(b) if b.startswith("{") else {}
            print("    %s %s: HTTP %s, error %r, error_description %r" % (n, what, s, j.get("error"), j.get("error_description")), flush=True)
            verdict(n, s >= 400 and "access_token" not in j, "%s for the actions client returns no token (HTTP %s, %s)" % (what, s, j.get("error")))
        s, _, b = call(urllib.request.build_opener(), "POST", "%s/realms/%s/protocol/openid-connect/auth/device" % (KC, REALM),
                       urllib.parse.urlencode({"client_id": actions_id, "scope": "openid"}).encode(), hdr)
        j = json.loads(b) if b.startswith("{") else {}
        print("    m8 device authorization request: HTTP %s, error %r, error_description %r" % (s, j.get("error"), j.get("error_description")), flush=True)
        verdict("m8-device", s >= 400 and "device_code" not in j, "the device authorization endpoint issues the actions client no device code (HTTP %s, %s)" % (s, j.get("error")))

        # m9: the emailed link.
        sent = []
        for _ in range(30):
            sent = mails()
            if sent:
                break
            time.sleep(2)
        verdict("m9-mail", len(sent) == 1, "exactly one mail reached the user (the accepted request); mails: %d" % len(sent))
        if not sent:
            return
        msg = json.loads(call(urllib.request.build_opener(), "GET", MAIL + "/api/v1/message/" + sent[0]["ID"])[2])
        print("    m9 mail subject %r" % msg.get("Subject"), flush=True)
        mhtml, mtext = msg.get("HTML") or "", msg.get("Text") or ""
        print("    t3 mail: html %d bytes (frame %s, band %s, button %s), text %d bytes" % (
            len(mhtml), 'data-krateo-email="frame"' in mhtml, 'data-krateo-email="band"' in mhtml, 'data-krateo-email="button"' in mhtml, len(mtext)), flush=True)
        verdict("t3", 'data-krateo-email="frame"' in mhtml and 'data-krateo-email="button"' in mhtml and len(mtext.strip()) > 0
                and "data-krateo-email" not in mtext and "<html" not in mtext.lower(),
                "the execute-actions email is the Krateo HTML (frame and button markers) with a plain text part")
        links = [html.unescape(x) for x in re.findall(r'href="([^"]*action-token[^"]*)"', msg.get("HTML") or "")] \
            or re.findall(r"https?://\S*action-token\S*", msg.get("Text") or "")
        if not links:
            verdict("m9", False, "no action-token link in the mail")
            return
        newpw = base64.b32encode(os.urandom(15)).decode().lower() + "A1"
        sess = Session()
        s, h, b = call(sess.op, "GET", to_kc(links[0]))
        steps = []
        landing = None
        for _ in range(8):
            loc = h.get("Location", "") if s in (302, 303) else ""
            text = page_text(b)
            action, fields = form_of(b)
            print("    m9 step %d: HTTP %s, Location %r, form action %r, form fields %s, page text %r" % (
                len(steps) + 1, s, loc, urllib.parse.urlsplit(action).path if action else None, sorted(fields), text[:240]), flush=True)
            steps.append((s, loc))
            if s in (302, 303):
                if loc.startswith("/") or (PUBLIC and loc.startswith(PUBLIC)):
                    s, h, b = call(sess.op, "GET", to_kc(loc))
                    continue
                landing = ("redirect", loc)
                break
            if "password-new" in fields:
                fields.update({"password-new": newpw, "password-confirm": newpw})
                s, h, b = call(sess.op, "POST", to_kc(action), urllib.parse.urlencode(fields).encode(), hdr)
                continue
            anchors = re.findall(r'<a[^>]*href="([^"]*)"[^>]*>\s*(.*?)\s*</a>', b, re.S)
            back = [(html.unescape(hr), page_text(t)) for hr, t in anchors if html.unescape(hr).startswith(login)]
            if back:
                landing = ("link", back[0][0], back[0][1])
                print("    m9 info page links: %s" % json.dumps([(html.unescape(hr), page_text(t)) for hr, t in anchors]), flush=True)
                break
            proceed = [html.unescape(hr) for hr, t in anchors if re.search(r"proceed", page_text(t), re.I) and html.unescape(hr) != login]
            if proceed and not action:
                print("    m9 'proceed' link: text %r, href path %r" % (next(page_text(t) for hr, t in anchors if html.unescape(hr) == proceed[0]),
                                                                   urllib.parse.urlsplit(proceed[0]).path), flush=True)
                s, h, b = call(sess.op, "GET", to_kc(proceed[0]))
                continue
            if action and not fields.get("password-new"):
                s, h, b = call(sess.op, "POST", to_kc(action), urllib.parse.urlencode(fields).encode(), hdr)
                continue
            print("    m9 stopped: no further form, no link to %s" % login, flush=True)
            break
        print("    m9 landing: %s" % json.dumps(landing), flush=True)
        dest = landing[1] if landing else None
        verdict("m9", bool(landing) and dest == login and "code=" not in (dest or ""),
                "after VERIFY_EMAIL and UPDATE_PASSWORD the user is sent to %s (%s) and no authorization code is issued" % (login, landing[0] if landing else "nowhere"))
        s, us = admin_get("/users?exact=true&username=ladder-actions")
        print("    ladder-actions after: emailVerified=%s requiredActions=%s" % ((us or [{}])[0].get("emailVerified"), (us or [{}])[0].get("requiredActions")), flush=True)
        verdict("m9-state", bool(us) and us[0].get("emailVerified") is True and not us[0].get("requiredActions"),
                "the user's email is verified and no required action remains")
    except Exception as e:
        verdict("m", False, "email-actions client: %s" % e)


def main():
    global PUBLIC
    PUBLIC = discover_public_base()
    print("    issuer base (from discovery): %s; this runner reaches Keycloak at %s" % (PUBLIC, KC))
    ex = check_a()
    check_b()
    check_c()
    check_d()
    check_k()
    check_e()
    check_f()
    check_g()
    check_h()
    check_i(ex or [])
    check_l()
    check_m()
    check_t()
    check_n()
    print("RESULT %s" % ("FAIL (%s)" % ",".join(failures) if failures else "PASS"), flush=True)
    sys.exit(1 if failures else 0)


main()
