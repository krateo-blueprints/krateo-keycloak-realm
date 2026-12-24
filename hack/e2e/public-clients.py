"""Acceptance of publicClients[], driven with plain HTTP from the CI runner. Prints verdicts and claims only.

Never prints a token, a password, an OTP seed or any other Secret value: the test user's password, the OTP seed and the admin token are
read from Secrets through kubectl into memory, sent to Keycloak, and nothing derived from them except the decoded id_token claims named
below (acr, groups, preferred_username, sub) is written to stdout.

Checks (each prints `CHECK <id> PASS|FAIL`; the exit code is non-zero if any FAIL). Names: portal = parentClient, cli = the publicClients
entry with stepUp and an OIDCConfig, listed = the entry whose OIDCConfig is listed.
  a1  Keycloak stores cli as a public client, standard flow only (no implicit, direct access grants, service account, bearer-only),
      PKCE S256, no device / CIBA / token exchange, no web origins, and EXACTLY the entry's redirect URIs
  a2  cli has the same default and optional client scopes, protocol mappers (name, type, config), PKCE method and flow flags as the portal
      client (an explicit, named set; exclusions with reasons are in the test); run before the sign-ins AND after them (a2-post), with any
      other differing attribute named in an INFO line
  a3  the flow binding: cli's browser override is the step-up flow's id, as the portal's is
  b1  a plain sign-in of cli returns an ID token with the same groups, preferred_username and sub as the portal's, and an acr
  b2  the sign-in asked only for the password (no OTP below level 2) and returned acr silver
  c1  acr_values=gold in a session already signed in asks ONLY for the OTP and returns acr gold; in a fresh session password then OTP
  c2  max_age=0 forces re-authentication: the password is asked again
  d1  CONTROL: a password grant (direct access) on cli is refused
  d2  CONTROL: a redirect_uri that is not in the list is refused (no redirect, no code)
  d3  CONTROL: an authorization request without code_challenge, and one with code_challenge_method=plain, produce no code
  d4  CONTROL: client_credentials and the device grant are refused
  f1  authn's identity is [oidc, iss, sub]: signing the same user in through cli and through the portal client gives the SAME iss and sub
  f2  aud of cli's ID token is cli's clientId (and the portal's is the portal's), and the step-up (gold) ID token carries auth_time
  f3  max_age below 300 is honoured, as a pair: with max_age=240 a session whose auth_time is older than 240 s is made to re-authenticate
      (the password is asked), and a session signed in just now is not (a code at once)
  a4  after the sign-ins, across two KOG resyncs (a $RESYNC_WINDOW s wait, default 420) both KeycloakClient CRs keep metadata.generation and Ready=True and
      their stored protocol-mapper config (the groups mapper's multivalued true, added by Keycloak at first token issuance) is unchanged; each client's
      mapper config is printed before and after
  e1  the OIDCConfig of cli exists with the expected spec (portal's issuer and discoveryURL, clientID, no clientSecret, the portal's
      allowedGroups, the redirectURI, the stepUp, listed false, no graphics)
  e2  authn's /strategies lists the portal's entry and the listed entry and does NOT list cli's (the listed entry is the control that
      proves the listing is read)

clients[].stepUp (a confidential client can ask for a minimum sign-in level). Names: A and B = clients with stepUp gold, PLAIN = a client
without it (the control of every case: the same request, answered as that client is configured).
  g0  A stores minimum.acr.value gold, device and CIBA sign-ins off, is confidential, has no direct grant, implicit flow or service account, and is
      bound to the ladder's flow; PLAIN has none of these
  g1  the address opened directly with acr_values=gold asks the password and the code
  g2  the level lowered in the address (acr_values=silver) still asks the code
  g3  the level removed from the address still asks the code
  g4  prompt=none in a browser that is signed in at the portal gives no code
  g5  signed in at the portal already: opening A asks only the code, no password
  g6  a second marked client right after the first asks the code again
  g9  a password grant and a device sign-in on A are refused
Run again after the chart is upgraded (argv "off"), for the way back: B with stepUp {acr: ""} (stage empty) and then B with stepUp left out (stage out):
  g10 B's minimum.acr.value is empty, and a sign-in at B on the password alone ends with a code
"""
import base64, hashlib, hmac, html, http.cookiejar, json, os, re, struct, subprocess, sys, time
import urllib.error, urllib.parse, urllib.request

E = os.environ
KC = E["KC_URL"].rstrip("/")
AUTHN = E["AUTHN_URL"].rstrip("/")
NS, REALM, FLOW_ALIAS, USER = E["NS"], E["REALM"], E["FLOW_ALIAS"], E["TEST_USER"]
PORTAL, PORTAL_REDIRECT, PORTAL_OIDC = E["PORTAL_CLIENT"], E["PORTAL_REDIRECT"], E["PORTAL_OIDC"]
CLI, CLI_REDIRECT, CLI_OIDC = E["CLI_CLIENT"], E["CLI_REDIRECT"], E["CLI_OIDC"]
LISTED_OIDC = E["LISTED_OIDC"]
CON_A, CON_B, CON_PLAIN = E.get("CON_A", ""), E.get("CON_B", ""), E.get("CON_PLAIN", "")
CON_REDIRECT = {c: "https://%s.example.com/cb" % c for c in (CON_A, CON_B, CON_PLAIN) if c}
EXPECT_KC = E.get("EXPECT_KC", "")
PUBLIC = ""
failures = []


def verdict(n, ok, text):
    print("CHECK %s %s  %s" % (n, "PASS" if ok else "FAIL", text), flush=True)
    if not ok:
        failures.append(str(n))


def secret(name, key, ns=None):
    out = subprocess.run(["kubectl", "-n", ns or NS, "get", "secret", name, "-o", "go-template={{index .data \"%s\"}}" % key], capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError("secret %s/%s not readable" % (name, key))
    return base64.b64decode(out.stdout).decode()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def call(opener, method, url, data=None, headers=None):
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        r = opener.open(req, timeout=60)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def admin_get(path):
    s, _, b = call(urllib.request.build_opener(), "GET", KC + "/admin/realms/" + REALM + path,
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
    url = html.unescape(url)
    if url.startswith("/"):
        return KC + url
    return KC + url[len(PUBLIC):] if PUBLIC and url.startswith(PUBLIC) else url


def claims(jwt):
    p = jwt.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))


def show(who, c):
    print("    %s id_token claims: %s" % (who, json.dumps({k: c.get(k) for k in ("acr", "groups", "preferred_username", "sub")}, sort_keys=True)), flush=True)


last_step = [0]


def totp():
    """A 6-digit TOTP (RFC 6238, HMAC-SHA1, 30 s) over the raw seed; never reuses a time step (Keycloak refuses a replay)."""
    while int(time.time()) // 30 <= last_step[0]:
        time.sleep(1)
    step = int(time.time()) // 30
    last_step[0] = step
    h = hmac.new(secret("pc-test", "otp-seed").encode(), struct.pack(">Q", step), hashlib.sha1).digest()
    o = h[-1] & 0x0F
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


def pkce():
    verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
    return verifier, base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")


class Session:
    """One browser: a cookie jar (Keycloak marks its cookies Secure for its https hostname; this runner speaks http)."""

    def __init__(self, client, redirect):
        jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)
        self.client, self.redirect, self.verifier = client, redirect, None
        self.secret = None

    def authorize(self, acr=None, max_age=None, redirect=None, challenge=True, method="S256", prompt=None, hint=None):
        self.verifier, ch = pkce()
        q = {"client_id": self.client, "response_type": "code", "scope": "openid", "redirect_uri": redirect or self.redirect, "state": "st", "nonce": "no"}
        if challenge:
            q.update({"code_challenge": ch if method == "S256" else self.verifier, "code_challenge_method": method})
        if acr:
            q["acr_values"] = acr
        if max_age is not None:
            q["max_age"] = str(max_age)
        if prompt:
            q["prompt"] = prompt
        if hint:
            q["kc_idp_hint"] = hint
        return call(self.op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, REALM, urllib.parse.urlencode(q)))

    def post(self, body, fields):
        m = re.search(r'<form[^>]*action="([^"]+)"', body)
        if not m:
            raise RuntimeError("no form to submit")
        return call(self.op, "POST", to_kc(m.group(1)), urllib.parse.urlencode(fields).encode(), {"Content-Type": "application/x-www-form-urlencoded"})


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


def drive(sess, resp, user=None, stop=()):
    """Answer the forms Keycloak shows until it redirects. Returns dict(prompts, code, location); a page named in `stop` ends it (key `stopped`)."""
    prompts = []
    user = user or USER
    for _ in range(8):
        s, h, b = resp
        if s in (302, 303):
            loc = h.get("Location", "")
            if "/login-actions/" in loc and (loc.startswith("/") or (PUBLIC and loc.startswith(PUBLIC))):
                resp = call(sess.op, "GET", to_kc(loc))
                continue
            q = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)
            return {"prompts": prompts, "code": q.get("code", [None])[0], "error": q.get("error", [None])[0], "location": loc}
        if s != 200:
            raise RuntimeError("HTTP %d after prompts %s" % (s, prompts))
        kind = classify(b)
        if kind == "unknown":
            title = re.search(r"<title>(.*?)</title>", b, re.S)
            raise RuntimeError("unexpected page after prompts %s: title=%r" % (prompts, title.group(1).strip() if title else None))
        prompts.append(kind)
        if kind in stop:
            return {"prompts": prompts, "code": None, "error": None, "location": "", "stopped": kind}
        if kind == "password":
            resp = sess.post(b, {"username": user, "password": secret("pc-test", "password"), "credentialId": ""})
        elif kind == "otp":
            resp = sess.post(b, {"otp": totp(), "login": "Sign In"})
        else:
            raise RuntimeError("prompted for %s, which this test does not answer (prompts %s)" % (kind, prompts))
    raise RuntimeError("too many forms: %s" % prompts)


def exchange(sess, code):
    s, _, b = call(urllib.request.build_opener(), "POST", "%s/realms/%s/protocol/openid-connect/token" % (KC, REALM),
                   urllib.parse.urlencode(dict({"grant_type": "authorization_code", "code": code, "redirect_uri": sess.redirect,
                                                "client_id": sess.client, "code_verifier": sess.verifier},
                                               **({"client_secret": sess.secret} if sess.secret else {}))).encode(),
                   {"Content-Type": "application/x-www-form-urlencoded"})
    j = json.loads(b) if b.startswith("{") else {}
    if "id_token" not in j:
        raise RuntimeError("token exchange failed: HTTP %d %s" % (s, j.get("error_description") or j.get("error")))
    return claims(j["id_token"])


def signin(sess, acr=None, max_age=None):
    r = drive(sess, sess.authorize(acr, max_age))
    if not r.get("code"):
        raise RuntimeError("no authorization code (prompts %s, location %s)" % (r["prompts"], r.get("location")))
    return r, exchange(sess, r["code"])


def client_rep(cid):
    s, cl = admin_get("/clients?clientId=" + urllib.parse.quote(cid))
    if s != 200 or len(cl or []) != 1:
        raise RuntimeError("client %s not readable (HTTP %s)" % (cid, s))
    return cl[0]


def scopes(rep, kind):
    s, l = admin_get("/clients/%s/%s-client-scopes" % (rep["id"], kind))
    if s != 200:
        raise RuntimeError("%s scopes of %s: HTTP %s" % (kind, rep["clientId"], s))
    return sorted(x["name"] for x in l)


def mappers(rep):
    return sorted(({"name": m["name"], "protocol": m["protocol"], "protocolMapper": m["protocolMapper"], "consentRequired": m.get("consentRequired"),
                    "config": m.get("config")} for m in rep.get("protocolMappers") or []), key=lambda m: m["name"])


# What a2 compares, by name. Each exclusion has its reason.
FLAG_KEYS = ("protocol", "publicClient", "standardFlowEnabled", "implicitFlowEnabled", "directAccessGrantsEnabled", "serviceAccountsEnabled",
              "bearerOnly", "consentRequired", "fullScopeAllowed", "frontchannelLogout", "enabled")
ATTR_KEYS = ("pkce.code.challenge.method",)  # the one attribute the chart renders for BOTH clients
EXCLUDED = {
    "post.logout.redirect.uris": "rendered for the portal client only (its /login page), intentionally absent from a native client",
    "clientId/name/redirectUris/webOrigins/rootUrl": "the per-client identity of each client",
    "id/secret/registeredNodes/nodeReRegistrationTimeout/notBefore": "runtime or generated by Keycloak",
}


def a2(tag, vid, assert_=True):
    """The portal client and cli carry the same scopes, mappers (with config), PKCE method and flow flags; any other stored attribute that
    differs is named (INFO) so a sign-in that changes a declared attribute is visible."""
    cli, portal = client_rep(CLI), client_rep(PORTAL)
    diffs = []
    for k in FLAG_KEYS:
        if cli.get(k) != portal.get(k):
            diffs.append("flag %s: cli=%r portal=%r" % (k, cli.get(k), portal.get(k)))
    ca, pa = cli.get("attributes") or {}, portal.get("attributes") or {}
    for k in ATTR_KEYS:
        if ca.get(k) != pa.get(k):
            diffs.append("attribute %s: cli=%r portal=%r" % (k, ca.get(k), pa.get(k)))
    for kind in ("default", "optional"):
        if scopes(cli, kind) != scopes(portal, kind):
            diffs.append("%s scopes: cli=%s portal=%s" % (kind, scopes(cli, kind), scopes(portal, kind)))
    if "acr" not in scopes(cli, "default"):
        diffs.append("acr is not a default scope of cli")
    if mappers(cli) != mappers(portal) or not mappers(cli):
        diffs.append("protocol mappers: cli=%s portal=%s" % (json.dumps(mappers(cli), sort_keys=True), json.dumps(mappers(portal), sort_keys=True)))
    other = sorted(k for k in (set(ca) | set(pa)) if k not in ATTR_KEYS and k != "post.logout.redirect.uris" and ca.get(k) != pa.get(k))
    print("    [%s] other attributes that differ (not in the compared set, excluded: %s): %s" % (
        tag, "; ".join("%s (%s)" % kv for kv in EXCLUDED.items()),
        {k: {"cli": ca.get(k), "portal": pa.get(k)} for k in other} or "none"))
    if not assert_:
        # Keycloak adds multivalued=true to a group-membership mapper's stored config on the client's FIRST token issuance (measured: the signed-in
        # client has it, the not-yet-signed-in one does not, and they are equal once both have signed in). Reported, not asserted.
        print("    INFO %s [%s] %s" % (vid, tag, "no difference" if not diffs else "; ".join(diffs)), flush=True)
        return
    verdict(vid, not diffs, "[%s] cli has the same scopes (acr among them), protocol mappers with config, PKCE method and flow flags as the portal client%s"
            % (tag, "" if not diffs else ": " + "; ".join(diffs)))


WINDOW = int(os.environ.get("RESYNC_WINDOW", "420"))


def check_a():
    cli, portal = client_rep(CLI), client_rep(PORTAL)
    attrs = cli.get("attributes") or {}
    flags = {k: cli.get(k) for k in ("publicClient", "standardFlowEnabled", "implicitFlowEnabled", "directAccessGrantsEnabled", "serviceAccountsEnabled", "bearerOnly")}
    print("    cli flags=%s pkce=%s device=%s ciba=%s token-exchange=%s webOrigins=%s redirectUris=%s" % (
        json.dumps(flags, sort_keys=True), attrs.get("pkce.code.challenge.method"), attrs.get("oauth2.device.authorization.grant.enabled"),
        attrs.get("oidc.ciba.grant.enabled"), attrs.get("standard.token.exchange.enabled"), cli.get("webOrigins"), cli.get("redirectUris")))
    ok = (flags == {"publicClient": True, "standardFlowEnabled": True, "implicitFlowEnabled": False, "directAccessGrantsEnabled": False,
                    "serviceAccountsEnabled": False, "bearerOnly": False}
          and attrs.get("pkce.code.challenge.method") == "S256"
          and all(attrs.get(k) in (None, "false") for k in ("oauth2.device.authorization.grant.enabled", "oidc.ciba.grant.enabled", "standard.token.exchange.enabled"))
          and not cli.get("webOrigins") and sorted(cli.get("redirectUris") or []) == [CLI_REDIRECT])
    verdict("a1", ok, "cli is public, standard flow only, PKCE S256, no device/CIBA/token exchange, no web origins, exactly its redirect URI")
    a2("before any sign-in", "a2")
    flows = admin_get("/authentication/flows")[1] or []
    want = [f["id"] for f in flows if f["alias"] == FLOW_ALIAS]
    ov, ovp = cli.get("authenticationFlowBindingOverrides") or {}, portal.get("authenticationFlowBindingOverrides") or {}
    verdict("a3", len(want) == 1 and ov.get("browser") == want[0] == ovp.get("browser"),
            "the browser override of cli (%s) and of the portal client is the id of flow %r" % ("set" if ov.get("browser") else "unset", FLOW_ALIAS))


def check_b():
    try:
        rp, cp = signin(Session(PORTAL, PORTAL_REDIRECT))
        rc, cc = signin(Session(CLI, CLI_REDIRECT))
        show("portal", cp)
        show("cli   ", cc)
        verdict("b1", bool(cc.get("groups")) and sorted(cc.get("groups")) == sorted(cp.get("groups") or []) and cc.get("preferred_username") == cp.get("preferred_username") == USER
                and cc.get("sub") == cp.get("sub") and cc.get("acr") is not None,
                "cli's ID token carries the portal's groups, preferred_username and sub, and an acr")
        verdict("b2", rc["prompts"] == ["password"] and cc.get("acr") == "silver",
                "plain cli sign-in: prompts=%s acr=%s (want ['password'], silver)" % (rc["prompts"], cc.get("acr")))
    except Exception as e:
        verdict("b1", False, "sign-in: %s" % e)


def check_c():
    try:
        s = Session(CLI, CLI_REDIRECT)
        signin(s)
        r2, c2 = signin(s, "gold", 300)
        f = Session(CLI, CLI_REDIRECT)
        r3, c3 = signin(f, "gold")
        print("    gold in a signed-in session: prompts=%s acr=%s; gold in a fresh session: prompts=%s acr=%s" % (r2["prompts"], c2.get("acr"), r3["prompts"], c3.get("acr")))
        verdict("c1", r2["prompts"] == ["otp"] and c2.get("acr") == "gold" and r3["prompts"] == ["password", "otp"] and c3.get("acr") == "gold",
                "acr_values=gold asks the OTP (only it in a signed-in session) and returns acr gold")
    except Exception as e:
        verdict("c1", False, "step-up: %s" % e)
    try:
        s = Session(CLI, CLI_REDIRECT)
        signin(s)
        time.sleep(3)
        r = drive(s, s.authorize(None, 0))
        print("    max_age=0 in a signed-in session: prompts=%s" % r["prompts"])
        verdict("c2", bool(r["prompts"]) and r["prompts"][0] == "password", "max_age=0 forces re-authentication (the password is asked again)")
    except Exception as e:
        verdict("c2", False, "max_age=0: %s" % e)


def refused_form(s, b):
    """Keycloak refused the request: a 400, or a redirect carrying error= and no code."""
    return s == 400 or (s in (302, 303) and "error=" in b and "code=" not in b)


def check_d():
    tok = KC + "/realms/%s/protocol/openid-connect/token" % REALM
    form = {"Content-Type": "application/x-www-form-urlencoded"}
    try:
        s, _, b = call(urllib.request.build_opener(), "POST", tok, urllib.parse.urlencode(
            {"grant_type": "password", "client_id": CLI, "username": USER, "password": secret("pc-test", "password")}).encode(), form)
        j = json.loads(b) if b.startswith("{") else {}
        print("    password grant on cli: HTTP %s error=%s" % (s, j.get("error")))
        verdict("d1", s in (400, 401) and "access_token" not in j and bool(j.get("error")), "a password grant on cli is refused")
    except Exception as e:
        verdict("d1", False, "password grant: %s" % e)
    try:
        s = Session(CLI, CLI_REDIRECT)
        st, h, b = s.authorize(redirect="http://127.0.0.1:8250/not-listed")
        print("    redirect_uri not in the list: HTTP %s Location=%s" % (st, "set" if h.get("Location") else "none"))
        verdict("d2", st == 400 and not h.get("Location"), "a redirect_uri that is not in the list is refused with no redirect")
        st2, h2, _ = s.authorize(redirect="http://127.0.0.1:8999/callback")
        print("    INFO another loopback port, same path: HTTP %s (a 200 login page = Keycloak matched the 127.0.0.1 port loosely)" % st2)
    except Exception as e:
        verdict("d2", False, "redirect_uri control: %s" % e)
    try:
        res = []
        for label, kw in (("no code_challenge", {"challenge": False}), ("code_challenge_method=plain", {"method": "plain"})):
            s = Session(CLI, CLI_REDIRECT)
            st, h, b = s.authorize(**kw)
            res.append((label, st, refused_form(st, h.get("Location", "") if st in (302, 303) else "")))
            print("    %s: HTTP %s %s" % (label, st, "refused" if res[-1][2] else "NOT refused"))
        verdict("d3", all(r[2] for r in res), "an authorization request without code_challenge, and with method plain, is refused")
    except Exception as e:
        verdict("d3", False, "PKCE control: %s" % e)
    try:
        codes = []
        s, _, b = call(urllib.request.build_opener(), "POST", tok, urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": CLI}).encode(), form)
        codes.append(s)
        s2, _, b2 = call(urllib.request.build_opener(), "POST", KC + "/realms/%s/protocol/openid-connect/auth/device" % REALM,
                         urllib.parse.urlencode({"client_id": CLI}).encode(), form)
        codes.append(s2)
        print("    client_credentials HTTP %s, device authorization HTTP %s" % (s, s2))
        verdict("d4", all(c in (400, 401) for c in codes) and "access_token" not in b and "device_code" not in b2, "client_credentials and the device grant are refused")
    except Exception as e:
        verdict("d4", False, "grants control: %s" % e)


def kubectl_json(*args):
    o = subprocess.run(["kubectl", "-n", NS, "get", *args, "-o", "json"], capture_output=True, text=True)
    if o.returncode:
        raise RuntimeError(o.stderr.strip()[:200])
    return json.loads(o.stdout)


def check_e():
    try:
        p = kubectl_json("oidcconfig", PORTAL_OIDC)["spec"]
        c = kubectl_json("oidcconfig", CLI_OIDC)["spec"]
        print("    cli OIDCConfig spec: %s" % json.dumps(c, sort_keys=True))
        verdict("e1", c.get("issuer") == p.get("issuer") and c.get("discoveryURL") == p.get("discoveryURL") and c.get("clientID") == CLI
                and c.get("redirectURI") == CLI_REDIRECT and "clientSecret" not in c and c.get("allowedGroups") == p.get("allowedGroups")
                and c.get("stepUp") == {"acrValues": ["gold"], "maxAge": "5m", "ttl": "15m"} and c.get("listed") is False and "graphics" not in c,
                "cli's OIDCConfig has the portal's issuer/discoveryURL/allowedGroups, its own clientID/redirectURI/stepUp, no secret, listed false")
    except Exception as e:
        verdict("e1", False, "OIDCConfig: %s" % e)
    try:
        s, _, b = call(urllib.request.build_opener(), "GET", AUTHN + "/strategies")
        names = sorted(x.get("name") for x in json.loads(b) if x.get("kind") == "oidc") if s == 200 else []
        print("    /strategies oidc entries: %s" % names)
        verdict("e2", PORTAL_OIDC in names and LISTED_OIDC in names and CLI_OIDC not in names,
                "/strategies lists %s and %s, and not %s (listed false)" % (PORTAL_OIDC, LISTED_OIDC, CLI_OIDC))
    except Exception as e:
        verdict("e2", False, "/strategies: %s" % e)


def kc_cr_state():
    """Per KeycloakClient CR (portal, cli): metadata.generation, Ready/Available, and the stored mapper config read from Keycloak."""
    out = {}
    items = kubectl_json("keycloakclient.keycloak.ogen.krateo.io")["items"]
    for cid in (PORTAL, CLI):
        cr = [d for d in items if (d.get("spec") or {}).get("clientId") == cid]
        if len(cr) != 1:
            raise RuntimeError("expected one KeycloakClient CR for %s, found %d" % (cid, len(cr)))
        cr = cr[0]
        conds = {c.get("type"): c.get("status") for c in (cr.get("status") or {}).get("conditions") or []}
        out[cid] = {"cr": cr["metadata"]["name"], "generation": cr["metadata"].get("generation"), "ready": conds.get("Ready"),
                    "mappers": {m["name"]: m.get("config") for m in mappers(client_rep(cid))}}
    return out


def check_a3():
    """Keycloak adds multivalued=true to the groups mapper on first token issuance; the KOG must not fight it (no push-back loop): across two
    resyncs both clients keep their generation, stay Ready, and keep the stored mapper config (multivalued true included)."""
    try:
        before = kc_cr_state()
        for cid in (PORTAL, CLI):
            print("    mapper config BEFORE %s (%s, generation %s, Ready=%s): %s" % (cid, before[cid]["cr"], before[cid]["generation"], before[cid]["ready"],
                                                                                json.dumps(before[cid]["mappers"], sort_keys=True)), flush=True)
        time.sleep(WINDOW)
        after = kc_cr_state()
        for cid in (PORTAL, CLI):
            print("    mapper config AFTER  %s (%s, generation %s, Ready=%s): %s" % (cid, after[cid]["cr"], after[cid]["generation"], after[cid]["ready"],
                                                                                json.dumps(after[cid]["mappers"], sort_keys=True)), flush=True)
        mv = all(str((cfg or {}).get("multivalued")).lower() == "true" for cid in (PORTAL, CLI) for n, cfg in after[cid]["mappers"].items()
                 if "group" in n.lower())
        grp = any("group" in n.lower() for n in after[CLI]["mappers"])
        same = all(before[c]["generation"] == after[c]["generation"] and before[c]["mappers"] == after[c]["mappers"]
                   and before[c]["ready"] == after[c]["ready"] == "True" for c in (PORTAL, CLI))
        verdict("a4", same and mv and grp, "across %d s (two KOG resyncs) both KeycloakClient CRs keep their generation and Ready=True, and the stored mapper config "
                "(groups mapper multivalued true) is unchanged: the KOG does not fight Keycloak's first-issuance write" % WINDOW)
    except Exception as e:
        verdict("a4", False, "stability check: %s" % e)


OLD = []  # (session, signed-in at): the session f3 ages while the other checks run


def aud_of(c):
    a = c.get("aud")
    return a if isinstance(a, list) else [a]


def check_f():
    try:
        rp, cp = signin(Session(PORTAL, PORTAL_REDIRECT))
        rc, cc = signin(Session(CLI, CLI_REDIRECT))
        print("    iss portal=%s cli=%s; sub portal=%s cli=%s" % (cp.get("iss"), cc.get("iss"), cp.get("sub"), cc.get("sub")))
        verdict("f1", bool(cc.get("iss")) and cc.get("iss") == cp.get("iss") and bool(cc.get("sub")) and cc.get("sub") == cp.get("sub"),
                "the same user signed in through cli and through the portal client has the same iss and sub")
        s = Session(CLI, CLI_REDIRECT)
        signin(s)
        r2, c2 = signin(s, "gold", 300)
        print("    aud cli=%s portal=%s; step-up token auth_time=%s acr=%s" % (cc.get("aud"), cp.get("aud"), c2.get("auth_time"), c2.get("acr")))
        verdict("f2", aud_of(cc) == [CLI] and aud_of(cp) == [PORTAL] and isinstance(c2.get("auth_time"), int) and c2.get("acr") == "gold",
                "aud is the client's own clientId, and the step-up (gold) ID token carries auth_time")
    except Exception as e:
        verdict("f2", False, "claims: %s" % e)


def check_f3():
    try:
        sess, t0 = OLD[0]
        wait = 245 - (time.time() - t0)
        if wait > 0:
            print("    waiting %d s so the session's auth_time is older than 240 s" % wait, flush=True)
            time.sleep(wait)
        r = drive(sess, sess.authorize(None, 240))
        fresh = Session(CLI, CLI_REDIRECT)
        signin(fresh)
        rf = drive(fresh, fresh.authorize(None, 240))
        print("    max_age=240 on a 245 s old session: prompts=%s; on a fresh one: prompts=%s code=%s" % (r["prompts"], rf["prompts"], bool(rf.get("code"))))
        verdict("f3", bool(r["prompts"]) and r["prompts"][0] == "password" and rf["prompts"] == [] and bool(rf.get("code")),
                "max_age=240 re-authenticates a session older than 240 s and leaves a fresh one alone")
    except Exception as e:
        verdict("f3", False, "max_age=240: %s" % e)


# ---- clients[].stepUp: the cases g0 .. g9 -----------------------------------------------------------------------------------------------
def case(n, ok, text):
    verdict(n, ok, text)


def console(cid, share=None):
    sess = Session(cid, CON_REDIRECT[cid])
    sess.secret = secret("%s-client-secret" % cid, "client-secret")
    if share is not None:
        sess.op = share.op
    return sess


def attempt(sess, acr=None, prompt=None, hint=None, user=None, stop=("configure-totp",)):
    """one request at the sign-in address of a client: (what was asked, the acr of the token or None)"""
    r = drive(sess, sess.authorize(acr, None, prompt=prompt, hint=hint), user=user, stop=stop)
    c = exchange(sess, r["code"]) if r.get("code") else None
    return r, (c or {}).get("acr")


def sees(r, acr):
    return "prompts=%s code=%s acr=%s%s" % (r["prompts"], "yes" if r.get("code") else "no", acr, " error=%s" % r["error"] if r.get("error") else "")


def got_in_with_the_code(r, acr):
    return bool(r.get("code")) and "otp" in r["prompts"] and acr == "gold"


def got_in_without_it(r):
    return bool(r.get("code")) and "otp" not in r["prompts"]


def check_g0():
    try:
        a, p = client_rep(CON_A), client_rep(CON_PLAIN)
        aa, pa = a.get("attributes") or {}, p.get("attributes") or {}
        flows = admin_get("/authentication/flows")[1] or []
        want = [f["id"] for f in flows if f["alias"] == FLOW_ALIAS]
        ov = lambda c: (c.get("authenticationFlowBindingOverrides") or {}).get("browser")
        print("    A: publicClient=%s direct=%s implicit=%s serviceAccount=%s minimum=%s device=%s ciba=%s browser override %s; PLAIN: minimum=%s override %s" % (
            a.get("publicClient"), a.get("directAccessGrantsEnabled"), a.get("implicitFlowEnabled"), a.get("serviceAccountsEnabled"),
            aa.get("minimum.acr.value"), aa.get("oauth2.device.authorization.grant.enabled"), aa.get("oidc.ciba.grant.enabled"),
            "set" if ov(a) else "unset", pa.get("minimum.acr.value"), "set" if ov(p) else "unset"))
        verdict("g0", a.get("publicClient") is False and not a.get("directAccessGrantsEnabled") and not a.get("implicitFlowEnabled") and not a.get("serviceAccountsEnabled")
                and aa.get("minimum.acr.value") == "gold" and aa.get("oauth2.device.authorization.grant.enabled") == "false" and aa.get("oidc.ciba.grant.enabled") == "false"
                and len(want) == 1 and ov(a) == want[0] and not pa.get("minimum.acr.value") and not ov(p),
                "A has minimum.acr.value gold, device and CIBA sign-ins off, no direct grant, implicit flow or service account, and the ladder's flow; PLAIN has no minimum and no binding")
    except Exception as e:
        verdict("g0", False, "client read: %s" % e)


def check_g_address():
    for n, label, acr in (("g1", "the address opened directly (acr_values=gold)", "gold"), ("g2", "the level lowered in the address (acr_values=silver)", "silver"),
                          ("g3", "the level removed from the address", None)):
        try:
            r, a = attempt(console(CON_A), acr)
            rp, ap = attempt(console(CON_PLAIN), acr)
            print("    %s: marked: %s; control, no stepUp: %s" % (n, sees(r, a), sees(rp, ap)))
            case(n, got_in_with_the_code(r, a) and r["prompts"][0] == "password", "%s: asks the password and the code (acr gold)" % label)
            # this person has a code app, so Keycloak's own browser flow asks for it here too: what tells the two clients apart is the level
            case(n + "-control", bool(rp.get("code")) and ap != "gold", "%s: control, the same request at the client without stepUp ends with a code below gold" % label)
        except Exception as e:
            verdict(n, False, "%s: %s" % (label, e))


def check_g_signed_in():
    try:
        portal = Session(PORTAL, PORTAL_REDIRECT)
        signin(portal)
        r, a = attempt(console(CON_A, share=portal), None, prompt="none")
        rp, ap = attempt(console(CON_PLAIN, share=portal), None, prompt="none")
        print("    g4: prompt=none in a browser signed in at the portal: marked: %s; no stepUp: %s" % (sees(r, a), sees(rp, ap)))
        case("g4", not r.get("code") and bool(r.get("error")), "prompt=none gives no code for a person who has not confirmed a code")
        case("g4-control", bool(rp.get("code")), "prompt=none, control: the same request at the client without stepUp gives a code")
    except Exception as e:
        verdict("g4", False, "prompt=none: %s" % e)
    try:
        portal = Session(PORTAL, PORTAL_REDIRECT)
        signin(portal)
        r, a = attempt(console(CON_A, share=portal))
        rp, ap = attempt(console(CON_PLAIN, share=portal))
        print("    g5: signed in at the portal: marked: %s; no stepUp: %s" % (sees(r, a), sees(rp, ap)))
        case("g5", r["prompts"] == ["otp"] and a == "gold", "signed in at the portal already: opening A asks only the code (no password) and gives acr gold")
        case("g5-control", got_in_without_it(rp) and rp["prompts"] == [], "signed in at the portal already, control: the client without stepUp asks nothing")
    except Exception as e:
        verdict("g5", False, "signed in at the portal: %s" % e)


def check_g_second():
    try:
        first = console(CON_A)
        r1, a1 = attempt(first)
        r2, a2 = attempt(console(CON_B, share=first))
        p1 = console(CON_PLAIN)
        attempt(p1)
        r3, a3 = attempt(console(CON_PLAIN, share=p1))
        print("    g6: first marked client: %s; second marked client right after: %s; no setting, second visit: %s" % (sees(r1, a1), sees(r2, a2), sees(r3, a3)))
        case("g6", got_in_with_the_code(r1, a1) and r2["prompts"] == ["otp"] and a2 == "gold", "a second marked client right after the first asks the code again (and only it)")
        case("g6-control", r3["prompts"] == [] and bool(r3.get("code")), "control: a second visit of the client without stepUp asks nothing")
    except Exception as e:
        verdict("g6", False, "second console: %s" % e)


def check_g_around():
    try:
        sec = secret("%s-client-secret" % CON_A, "client-secret")
        tok = KC + "/realms/%s/protocol/openid-connect/token" % REALM
        form = {"Content-Type": "application/x-www-form-urlencoded"}
        s1, _, b1 = call(urllib.request.build_opener(), "POST", tok, urllib.parse.urlencode(
            {"grant_type": "password", "client_id": CON_A, "client_secret": sec, "username": USER, "password": secret("pc-test", "password")}).encode(), form)
        s2, _, b2 = call(urllib.request.build_opener(), "POST", KC + "/realms/%s/protocol/openid-connect/auth/device" % REALM,
                         urllib.parse.urlencode({"client_id": CON_A, "client_secret": sec}).encode(), form)
        print("    g9: password grant on A: HTTP %s; device authorization on A: HTTP %s" % (s1, s2))
        case("g9", s1 in (400, 401) and "access_token" not in b1 and s2 in (400, 401) and "device_code" not in b2, "a password grant and a device sign-in on A are refused")
    except Exception as e:
        verdict("g9", False, "ways around the sign-in page: %s" % e)


def check_off(stage):
    """After an upgrade that sets stepUp {acr: ""} (stage empty), and after one that leaves it out (stage out): B no longer asks for a level."""
    n = "g10-%s" % stage
    try:
        last = None
        for _ in range(60):
            attrs = client_rep(CON_B).get("attributes") or {}
            last = attrs.get("minimum.acr.value", "<absent>")
            if "minimum.acr.value" not in attrs:
                break
            time.sleep(10)
        r, a = attempt(console(CON_B))
        print("    %s: minimum.acr.value=%s; sign-in at B: %s" % (n, last, sees(r, a)))
        verdict(n, last == "<absent>" and got_in_without_it(r), "B has no minimum.acr.value attribute at all, and a sign-in on the password alone ends with a code")
    except Exception as e:
        verdict(n, False, "way back: %s" % e)


def check_g():
    if not CON_A:
        return
    check_g0()
    check_g_address()
    check_g_signed_in()
    check_g_second()
    check_g_around()


def main():
    global PUBLIC
    PUBLIC = discover_public_base()
    if len(sys.argv) > 2 and sys.argv[1] == "off":
        check_off(sys.argv[2])
        print("RESULT %s" % ("FAIL (%s)" % ",".join(failures) if failures else "PASS"), flush=True)
        sys.exit(1 if failures else 0)
    token = secret("keycloak-admin-token", "token")
    s, _, b = call(urllib.request.build_opener(), "GET", KC + "/admin/serverinfo", headers={"Authorization": "Bearer " + token})
    ver = json.loads(b)["systemInfo"]["version"] if s == 200 else "?"
    print("    Keycloak server version: %s (expected %s*); issuer base %s; this runner reaches Keycloak at %s" % (ver, EXPECT_KC, PUBLIC, KC))
    verdict("v", not EXPECT_KC or ver.startswith(EXPECT_KC), "Keycloak is the expected version")
    check_a()
    s0 = Session(CLI, CLI_REDIRECT)
    signin(s0)
    OLD.append((s0, time.time()))
    a2("after ONE cli sign-in, the portal client not yet signed in", "a2-mid", assert_=False)
    check_b()
    check_c()
    check_d()
    check_e()
    check_f()
    check_f3()
    a2("after the sign-ins", "a2-post")
    check_g()
    check_a3()
    print("RESULT %s" % ("FAIL (%s)" % ",".join(failures) if failures else "PASS"), flush=True)
    sys.exit(1 if failures else 0)


main()
