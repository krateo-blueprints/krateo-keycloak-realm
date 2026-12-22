"""Acceptance of users[].deactivated, driven with plain HTTP from the CI runner. Prints verdicts and claims only.

Never prints a token, a password or any other Secret value: the test users' passwords and the admin token are read from Secrets through
kubectl into memory; the two refresh tokens are kept in the file named by $RT_FILE (mode 600, outside the artifact directory) between the
steps and never printed.

Steps (argv[1]); each prints `CHECK <id> PASS|FAIL` and exits non-zero if any FAIL:
  signin       both users sign in through the portal client (authorization code + PKCE) and hold a refresh token; both are enabled in
               Keycloak, the leaver is in groups admins and devs and the control user in admins (the chart's GroupMemberships)
  deactivated  after `users[leaver].deactivated: true` was applied
       (the KOG treats a KeycloakUser's `enabled` as create-only, so the chart leaves the CR's spec alone and the UserLifecycle alone disables)
       k1  the leaver's KeycloakUser is untouched by the flip: spec.enabled still true, the same metadata.generation as before the flip, Ready=True;
           the control user's is the same
       k2  Keycloak: the leaver is disabled, the control user is enabled
       k3  the UserLifecycle (Deactivated, derived provider) exists, reaches phase Deprovisioned, and has the events
           IdentityProviderUserDisabled and BackChannelLogoutFired
       k4  the leaver's refresh token is refused; the control user's still works (control)
       k5  the leaver's GroupMembership objects are gone and its Keycloak memberships are removed; the control user's are intact
       k6  the leaver stays disabled in Keycloak across two KOG resyncs (a poll for $RESYNC_WINDOW seconds, never enabled), and at the end
           its KeycloakUser is still Ready=True with the same generation and spec.enabled true (the KOG never reverted or flagged it)
  dropped      after the leaver's entry was removed from users[]
       r1  the KeycloakUser CR of the leaver remains (keep policy) and the Keycloak user is still disabled
       r2  the UserLifecycle CR is gone, and nothing was re-enabled (the leaver stays disabled, polled again)
       r3  the control user is untouched (enabled, in admins, refresh token works)
"""
import base64, hashlib, html, http.cookiejar, json, os, re, subprocess, sys, time
import urllib.error, urllib.parse, urllib.request

E = os.environ
KC = E["KC_URL"].rstrip("/")
NS, REALM = E["NS"], E["REALM"]
CLIENT, REDIRECT = E["PORTAL_CLIENT"], E["PORTAL_REDIRECT"]
LEAVER, CONTROL = E["LEAVER"], E["CONTROL"]
RT_FILE = E["RT_FILE"]
WINDOW = int(E.get("RESYNC_WINDOW", "420"))
PUBLIC = ""
failures = []


def verdict(n, ok, text):
    print("CHECK %s %s  %s" % (n, "PASS" if ok else "FAIL", text), flush=True)
    if not ok:
        failures.append(str(n))


def kubectl(*args):
    o = subprocess.run(["kubectl", "-n", NS, *args], capture_output=True, text=True)
    return o.returncode, o.stdout, o.stderr


def kjson(*args):
    rc, out, err = kubectl(*args, "-o", "json")
    if rc:
        raise RuntimeError(err.strip()[:200])
    return json.loads(out)


def secret(name, key):
    rc, out, _ = kubectl("get", "secret", name, "-o", "go-template={{index .data \"%s\"}}" % key)
    if rc:
        raise RuntimeError("secret %s/%s not readable" % (name, key))
    return base64.b64decode(out).decode()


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


def kc_user(username):
    s, l = admin_get("/users?exact=true&username=" + urllib.parse.quote(username))
    if s != 200 or len(l or []) != 1:
        raise RuntimeError("Keycloak user %s not readable (HTTP %s, %s found)" % (username, s, len(l or [])))
    return l[0]


def kc_groups(user):
    s, l = admin_get("/users/%s/groups" % user["id"])
    if s != 200:
        raise RuntimeError("groups of %s: HTTP %s" % (user["username"], s))
    return sorted(g["path"] for g in l)


def discover_public_base():
    s, _, b = call(urllib.request.build_opener(), "GET", "%s/realms/%s/.well-known/openid-configuration" % (KC, REALM))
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


TOKEN_URL = lambda: "%s/realms/%s/protocol/openid-connect/token" % (KC, REALM)
FORM = {"Content-Type": "application/x-www-form-urlencoded"}


def signin(username):
    """Authorization code + PKCE through the portal client; returns the token response (held in memory only)."""
    jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)
    verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    q = {"client_id": CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT, "state": "st", "nonce": "no",
         "code_challenge": challenge, "code_challenge_method": "S256"}
    resp = call(op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, REALM, urllib.parse.urlencode(q)))
    for _ in range(6):
        s, h, b = resp
        if s in (302, 303):
            code = urllib.parse.parse_qs(urllib.parse.urlparse(h.get("Location", "")).query).get("code", [None])[0]
            if not code:
                raise RuntimeError("no code in the redirect")
            break
        m = re.search(r'<form[^>]*action="([^"]+)"', b)
        if s != 200 or not m or 'name="password"' not in b:
            raise RuntimeError("unexpected page (HTTP %s) for %s" % (s, username))
        resp = call(op, "POST", to_kc(m.group(1)), urllib.parse.urlencode(
            {"username": username, "password": secret("dl-test", username + "-password"), "credentialId": ""}).encode(), FORM)
    else:
        raise RuntimeError("too many forms")
    s, _, b = call(urllib.request.build_opener(), "POST", TOKEN_URL(), urllib.parse.urlencode(
        {"grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT, "client_id": CLIENT, "code_verifier": verifier}).encode(), FORM)
    j = json.loads(b) if b.startswith("{") else {}
    if "refresh_token" not in j:
        raise RuntimeError("token exchange failed: HTTP %s %s" % (s, j.get("error_description") or j.get("error")))
    return j


def refresh(token):
    s, _, b = call(urllib.request.build_opener(), "POST", TOKEN_URL(), urllib.parse.urlencode(
        {"grant_type": "refresh_token", "client_id": CLIENT, "refresh_token": token}).encode(), FORM)
    j = json.loads(b) if b.startswith("{") else {}
    return s, j


def load_rt():
    return json.load(open(RT_FILE))


def ku_name(username):
    for d in kjson("get", "keycloakuser.keycloak.ogen.krateo.io")["items"]:
        if d["spec"]["username"] == username:
            return d
    return None


def ku_state(username):
    d = ku_name(username)
    if d is None:
        return None
    ready = [c.get("status") for c in (d.get("status") or {}).get("conditions") or [] if c.get("type") == "Ready"]
    return {"name": d["metadata"]["name"], "generation": d["metadata"].get("generation"), "enabled": d["spec"].get("enabled"), "ready": ready[0] if ready else None}


def ku_wait_ready(username, seconds=240):
    end = time.time() + seconds
    while time.time() < end:
        s = ku_state(username)
        if s and s["ready"] == "True":
            return s
        time.sleep(5)
    return ku_state(username)


def poll_disabled(username, seconds, every=20):
    """True if the user was disabled on every read for `seconds`; prints a line per minute."""
    end, n, ok = time.time() + seconds, 0, True
    while time.time() < end:
        u = kc_user(username)
        ok = ok and u["enabled"] is False
        n += 1
        if not ok:
            break
        if n % 3 == 0:
            print("    %s still disabled after %d s" % (username, int(seconds - (end - time.time()))), flush=True)
        time.sleep(every)
    return ok


def step_signin():
    rts = {}
    for u in (LEAVER, CONTROL):
        j = signin(u)
        c = claims(j["id_token"])
        print("    %s signed in: preferred_username=%s groups=%s" % (u, c.get("preferred_username"), sorted(c.get("groups") or [])), flush=True)
        rts[u] = j["refresh_token"]
    gens = {u: ku_wait_ready(u) for u in (LEAVER, CONTROL)}
    print("    KeycloakUsers before the flip: %s" % json.dumps(gens, sort_keys=True), flush=True)
    with open(RT_FILE + ".ku", "w") as f:
        json.dump(gens, f)
    fd = os.open(RT_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(rts, f)
    end = time.time() + 240
    while time.time() < end and not (kc_groups(kc_user(LEAVER)) == ["/admins", "/devs"] and kc_groups(kc_user(CONTROL)) == ["/admins"]):
        time.sleep(5)
    lv, ct = kc_user(LEAVER), kc_user(CONTROL)
    gl, gc = kc_groups(lv), kc_groups(ct)
    print("    Keycloak: %s enabled=%s groups=%s; %s enabled=%s groups=%s" % (LEAVER, lv["enabled"], gl, CONTROL, ct["enabled"], gc))
    verdict("s1", lv["enabled"] and ct["enabled"] and gl == ["/admins", "/devs"] and gc == ["/admins"],
            "both users signed in; the leaver is in /admins and /devs, the control user in /admins (the chart's GroupMemberships)")


def step_deactivated():
    before = json.load(open(RT_FILE + ".ku"))
    now = {u: ku_state(u) for u in (LEAVER, CONTROL)}
    print("    KeycloakUsers after the flip: %s" % json.dumps(now, sort_keys=True), flush=True)
    verdict("k1", all(before[u] and now[u] and now[u]["generation"] == before[u]["generation"] and now[u]["enabled"] is True and now[u]["ready"] == "True"
                      for u in (LEAVER, CONTROL)),
            "both KeycloakUsers keep spec.enabled true, the same generation and Ready=True after the flip (the chart did not touch the leaver's spec)")
    end = time.time() + 300
    while time.time() < end and kc_user(LEAVER)["enabled"]:
        time.sleep(5)
    lv, ct = kc_user(LEAVER), kc_user(CONTROL)
    verdict("k2", lv["enabled"] is False and ct["enabled"] is True, "Keycloak: %s enabled=%s (want false), %s enabled=%s (want true)" % (LEAVER, lv["enabled"], CONTROL, ct["enabled"]))
    try:
        uls = [d for d in kjson("get", "userlifecycles.identity.krateo.io")["items"] if d["spec"]["username"] == LEAVER]
        ul = uls[0]
        name = ul["metadata"]["name"]
        phase = None
        end = time.time() + 300
        while time.time() < end:
            ul = kjson("get", "userlifecycles.identity.krateo.io", name)
            phase = (ul.get("status") or {}).get("phase")
            if phase == "Deprovisioned":
                break
            time.sleep(5)
        reasons = set()
        end = time.time() + 120
        while time.time() < end and not {"IdentityProviderUserDisabled", "BackChannelLogoutFired"} <= reasons:
            reasons = {e.get("reason") for e in kjson("get", "events", "-A")["items"]
                       if e.get("involvedObject", {}).get("kind") == "UserLifecycle" and e["involvedObject"].get("name") == name}
            time.sleep(5)
        print("    UserLifecycle %s: spec.state=%s phase=%s sessionsLoggedOutAt=%s events=%s" % (
            name, ul["spec"]["state"], phase, (ul.get("status") or {}).get("sessionsLoggedOutAt") is not None, sorted(r for r in reasons if r)))
        verdict("k3", len(uls) == 1 and ul["spec"]["state"] == "Deactivated" and phase == "Deprovisioned"
                and {"IdentityProviderUserDisabled", "BackChannelLogoutFired"} <= reasons,
                "the UserLifecycle is Deactivated, reached Deprovisioned, and has the events IdentityProviderUserDisabled and BackChannelLogoutFired")
    except Exception as e:
        verdict("k3", False, "UserLifecycle: %s" % e)
    rts = load_rt()
    sl, jl = refresh(rts[LEAVER])
    sc, jc = refresh(rts[CONTROL])
    print("    refresh token: %s HTTP %s error=%s; %s HTTP %s" % (LEAVER, sl, jl.get("error"), CONTROL, sc))
    verdict("k4", sl in (400, 401) and "access_token" not in jl and sc == 200 and "access_token" in jc,
            "the leaver's refresh token is refused, the control user's still works")
    end = time.time() + 300
    gms = None
    while time.time() < end:
        gms = kjson("get", "groupmemberships.identity.krateo.io")["items"]
        if not [g for g in gms if g["spec"]["username"] == LEAVER] and kc_groups(kc_user(LEAVER)) == []:
            break
        time.sleep(5)
    gl, gc = kc_groups(kc_user(LEAVER)), kc_groups(kc_user(CONTROL))
    left = sorted(g["spec"]["group"] for g in gms if g["spec"]["username"] == LEAVER)
    kept = sorted(g["spec"]["group"] for g in gms if g["spec"]["username"] == CONTROL)
    print("    GroupMemberships: %s %s, %s %s; Keycloak groups: %s %s, %s %s" % (LEAVER, left, CONTROL, kept, LEAVER, gl, CONTROL, gc))
    verdict("k5", left == [] and gl == [] and kept == ["admins"] and gc == ["/admins"],
            "the leaver's GroupMemberships are gone and its Keycloak memberships removed; the control user's are intact")
    stayed = poll_disabled(LEAVER, WINDOW)
    before = json.load(open(RT_FILE + ".ku"))
    end_ = {u: ku_state(u) for u in (LEAVER, CONTROL)}
    print("    KeycloakUsers after the window: %s" % json.dumps(end_, sort_keys=True), flush=True)
    verdict("k6", stayed and kc_user(CONTROL)["enabled"]
            and all(end_[u] and end_[u]["generation"] == before[u]["generation"] and end_[u]["enabled"] is True and end_[u]["ready"] == "True" for u in (LEAVER, CONTROL)),
            "the leaver stayed disabled across %d s (two KOG resyncs) while its KeycloakUser stayed Ready=True with the same generation; the control user stayed enabled" % WINDOW)


def step_dropped():
    kl = ku_name(LEAVER)
    lv = kc_user(LEAVER)
    verdict("r1", kl is not None and lv["enabled"] is False,
            "the KeycloakUser CR of the leaver remains (%s) and the Keycloak user is still disabled" % (kl["metadata"]["name"] if kl else "gone"))
    end = time.time() + 180
    uls = None
    while time.time() < end:
        uls = [d for d in kjson("get", "userlifecycles.identity.krateo.io")["items"] if d["spec"]["username"] == LEAVER]
        if not uls:
            break
        time.sleep(5)
    verdict("r2", not uls and poll_disabled(LEAVER, 120), "the UserLifecycle is removed and nothing re-enabled the leaver (polled 120 s)")
    ct = kc_user(CONTROL)
    s, j = refresh(load_rt()[CONTROL])
    verdict("r3", ct["enabled"] and kc_groups(ct) == ["/admins"] and s == 200, "the control user is untouched (enabled, in /admins, refresh token works)")


# ---- the chain: a new administrator, declared in users[], from the first password to a group through the values -------------------
CHAIN = E.get("CHAIN_USER", "dl-new")
HARD = E.get("CHAIN") == "hardened"   # a hardened realm: the realm flow with levels, password rules, brute force, step-up
ACCOUNT = "account-console"
def account_redirect():
    return "%s/realms/%s/account/" % (PUBLIC, REALM)
CHAIN_STATE = E.get("CHAIN_STATE", RT_FILE + ".chain")


def chain_load():
    return json.load(open(CHAIN_STATE))


def chain_save(d):
    fd = os.open(CHAIN_STATE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(d, f)


def admin_call(method, path, body=None):
    h = {"Authorization": "Bearer " + secret("keycloak-admin-token", "token")}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    s, _, b = call(urllib.request.build_opener(), method, KC + "/admin/realms/" + REALM + path, data, h)
    return s, (json.loads(b) if b.startswith(("{", "[")) else None)


def totp_b32(raw, t=None):
    """the code of a secret as Keycloak holds it: the set-up form's hidden totpSecret is the raw secret string, whose bytes are the HMAC key"""
    import hmac, struct
    k = raw.encode()
    h = hmac.new(k, struct.pack(">Q", int((t or time.time()) // 30)), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 10 ** 6)


def next_code(st):
    """a code for the current 30 s step that this test has not sent yet (Keycloak refuses a code twice in a step)"""
    while True:
        w = int(time.time() // 30)
        if w != st.get("last_window"):
            st["last_window"] = w
            chain_save(st)
            return totp_b32(st["secret"])
        time.sleep(3)


def form_of(body):
    m = re.search(r'<form[^>]*action="([^"]+)"[^>]*>(.*?)</form>', body, re.S)
    if not m:
        return None, {}
    fields = {}
    for tag in re.findall(r"<input([^>]*)>", m.group(2)):
        n = re.search(r'name="([^"]*)"', tag)
        if n:
            v = re.search(r'value="([^"]*)"', tag)
            fields[n.group(1)] = html.unescape(v.group(1)) if v else ""
    return to_kc(m.group(1)), fields


def chain_signin(st, extra=None, scope="openid", label="phone", set_up=False, client=None, redirect=None):
    """a sign-in through the portal client with the password, and the code of the app when one is asked; a set-up page registers a new app"""
    client, redirect = client or CLIENT, redirect or REDIRECT
    jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)
    verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
    q = {"client_id": client, "response_type": "code", "scope": scope, "redirect_uri": redirect, "state": "st", "nonce": "no",
         "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("="), "code_challenge_method": "S256"}
    q.update(extra or {})
    resp = call(op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (KC, REALM, urllib.parse.urlencode(q)))
    pages = []
    code = None
    for _ in range(10):
        s, h, b = resp
        if s in (302, 303):
            loc = h.get("Location", "")
            code = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query).get("code", [None])[0]
            if code or loc.startswith(redirect.split("?")[0]):
                break
            pages.append("redirect")
            resp = call(op, "GET", to_kc(loc))  # Keycloak's own redirect, for example to a required action
            continue
        action, fields = form_of(b)
        if s != 200 or not action:
            raise RuntimeError("unexpected page (HTTP %s) after %s" % (s, pages))
        if "password" in fields and "username" in fields:
            pages.append("login")
            fields.update({"username": CHAIN, "password": st["pw"]})
        elif "otp" in fields:
            pages.append("otp")
            fields["otp"] = next_code(st)
        elif "totpSecret" in fields:
            pages.append("totp-setup")
            st["secret"] = fields["totpSecret"]
            fields.update({"totp": next_code(st), "userLabel": label})
            chain_save(st)
        else:
            raise RuntimeError("a page this test does not know (fields %s) after %s" % (sorted(fields), pages))
        resp = call(op, "POST", action, urllib.parse.urlencode(fields).encode(), FORM)
    if not code:
        raise RuntimeError("no code after %s" % pages)
    s, _, b = call(urllib.request.build_opener(), "POST", TOKEN_URL(), urllib.parse.urlencode(
        {"grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "client_id": client, "code_verifier": verifier}).encode(), FORM)
    j = json.loads(b) if b.startswith("{") else {}
    if "refresh_token" not in j:
        raise RuntimeError("token exchange failed: HTTP %s %s" % (s, j.get("error_description") or j.get("error")))
    return j, pages


def ucreds(u):
    return admin_call("GET", "/users/%s/credentials" % u["id"])[1] or []


def usessions(u):
    return admin_call("GET", "/users/%s/sessions" % u["id"])[1] or []


def chain1():
    ku = ku_wait_ready(CHAIN, 300)
    end = time.time() + 120
    while time.time() < end:
        try:
            u = kc_user(CHAIN)
            break
        except RuntimeError:
            time.sleep(5)
    u = kc_user(CHAIN)
    verdict("c1", u["enabled"] and u.get("emailVerified") is True and ucreds(u) == [] and ku and ku["ready"] == "True",
            "the declared person exists (enabled, address verified as declared), has no credential, and the declared object is Ready")
    st = {"pw": base64.b32encode(os.urandom(15)).decode().rstrip("=") + "a1!"}
    chain_save(st)
    s, _ = admin_call("PUT", "/users/%s/reset-password" % u["id"], {"type": "password", "value": st["pw"], "temporary": False})
    print("    the first password was set through the admin API (the mail path is proven in the reset-password suite)", flush=True)
    verdict("c1b", s == 204, "the first password is set (HTTP %s)" % s)
    cl = admin_call("GET", "/clients?clientId=" + CLIENT)[1][0]
    sc = [x for x in admin_call("GET", "/client-scopes")[1] if x["name"] == "offline_access"][0]
    admin_call("PUT", "/clients/%s/optional-client-scopes/%s" % (cl["id"], sc["id"]))
    if HARD:
        # the realm flow with levels: the portal's plain sign-in is level 1 (password only); the first code app comes with the first critical action
        # (acr_values=gold), which offers the set-up to a person who has none
        j, pages = chain_signin(st, extra={"acr_values": "gold"})
        otp = [c for c in ucreds(u) if c["type"] == "otp"]
        verdict("c1c", "login" in pages and "totp-setup" in pages and len(otp) == 1,
                "the first critical action (acr_values=gold) offers the set-up and registers the first code app (pages %s, %d app, acr %s)" % (pages, len(otp), claims(j["id_token"]).get("acr")))
        st["otp_id"] = otp[0]["id"] if otp else None
        j_on, p_on = chain_signin(st)
        j_off, p_off = chain_signin(st, scope="openid offline_access")
        st["rt_online"], st["rt_offline"] = j_on["refresh_token"], j_off["refresh_token"]
        offs = admin_call("GET", "/users/%s/offline-sessions/%s" % (u["id"], cl["id"]))[1] or []
        verdict("c1d", "otp" not in p_on and "otp" not in p_off and len(usessions(u)) >= 1 and len(offs) >= 1,
                "the portal's plain sign-in asks for no code (pages %s and %s), an online session (%d) and an offline one (%d) exist" % (p_on, p_off, len(usessions(u)), len(offs)))
        j_ac, p_ac = chain_signin(st, client=ACCOUNT, redirect=account_redirect())
        verdict("c1e", "otp" in p_ac, "the account console asks for the code (pages %s)" % p_ac)
    else:
        j, pages = chain_signin(st, extra={"kc_action": "CONFIGURE_TOTP"})
        otp = [c for c in ucreds(u) if c["type"] == "otp"]
        verdict("c1c", "login" in pages and "totp-setup" in pages and len(otp) == 1, "the first sign-in registers the first code app (pages %s, %d app)" % (pages, len(otp)))
        st["otp_id"] = otp[0]["id"] if otp else None
        j_on, p_on = chain_signin(st)
        j_off, p_off = chain_signin(st, scope="openid offline_access")
        st["rt_online"], st["rt_offline"] = j_on["refresh_token"], j_off["refresh_token"]
        offs = admin_call("GET", "/users/%s/offline-sessions/%s" % (u["id"], cl["id"]))[1] or []
        verdict("c1d", "otp" in p_on and len(usessions(u)) >= 1 and len(offs) >= 1,
                "with the app the sign-in asks for its code (pages %s), an online session (%d) and an offline one (%d) exist" % (p_on, len(usessions(u)), len(offs)))
    st["ku"] = ku
    st["person"] = {k: u.get(k) for k in ("username", "email", "firstName", "lastName", "emailVerified")}
    chain_save(st)


def chain2():
    st = chain_load()
    u = kc_user(CHAIN)
    uls = [d for d in kjson("get", "userlifecycles.identity.krateo.io")["items"] if d["spec"]["username"] == CHAIN]
    verdict("c2a", len(uls) == 1 and uls[0]["spec"]["state"] == "Deactivated", "a UserLifecycle made by hand for the person exists, state Deactivated")
    name = uls[0]["metadata"]["name"]
    ul = None
    end = time.time() + 300
    while time.time() < end:
        ul = kjson("get", "userlifecycles.identity.krateo.io", name)
        stt = ul.get("status") or {}
        if stt.get("sessionsRevocation") == "Revoked" and stt.get("phase") == "Deprovisioned" and stt.get("remainingClientGrants", 0) == 0:
            break
        time.sleep(5)
    stt = (ul or {}).get("status") or {}
    print("    UserLifecycle %s: phase=%s sessionsRevocation=%s remainingClientGrants=%s" % (name, stt.get("phase"), stt.get("sessionsRevocation"), stt.get("remainingClientGrants")), flush=True)
    verdict("c2b", stt.get("sessionsRevocation") == "Revoked" and stt.get("remainingClientGrants", 0) == 0 and kc_user(CHAIN)["enabled"] is False,
            "sessionsRevocation is Revoked, no client grant remains, and the account is disabled")
    verdict("c2c", poll_disabled(CHAIN, WINDOW), "the account STAYS disabled across two polls of the KOG (polled %d s; enabled is create-only)" % WINDOW)


def chain3():
    st = chain_load()
    end = time.time() + 300
    u = kc_user(CHAIN)
    while time.time() < end and not u["enabled"]:
        time.sleep(5)
        u = kc_user(CHAIN)
    uls = [d for d in kjson("get", "userlifecycles.identity.krateo.io")["items"] if d["spec"]["username"] == CHAIN]
    conds = {c.get("type"): c.get("status") for c in ((uls[0].get("status") or {}).get("conditions") or [])} if uls else {}
    print("    UserLifecycle conditions: %s" % json.dumps(conds, sort_keys=True), flush=True)
    verdict("c3a", u["enabled"] is True and conds.get("AccountEnabled") == "True", "state Active: the account is enabled and the condition AccountEnabled is True")
    now = {k: u.get(k) for k in ("username", "email", "firstName", "lastName", "emailVerified")}
    ku = ku_state(CHAIN)
    verdict("c3b", now == st["person"] and ku["ready"] == "True" and ku["generation"] == st["ku"]["generation"] and ku["name"] == st["ku"]["name"],
            "name, address and emailVerified are as declared, and the declared object is Ready and unchanged (generation %s)" % ku["generation"])
    otp = [c["id"] for c in ucreds(u) if c["type"] == "otp"]
    verdict("c3c", otp == [st["otp_id"]], "the SAME code app (id kept)")
    if HARD:
        j, pages = chain_signin(st, client=ACCOUNT, redirect=account_redirect())
    else:
        j, pages = chain_signin(st)
    verdict("c3d", "login" in pages and "otp" in pages and j.get("refresh_token"), "the same password works and a code from the same app is accepted (%spages %s)" % ("through the account console, " if HARD else "", pages))
    s1, _ = refresh(st["rt_online"])
    s2, _ = refresh(st["rt_offline"])
    verdict("c4", s1 != 200 and s2 != 200, "the old online and offline refresh tokens are refused (HTTP %s and %s)" % (s1, s2))


def chain5a():
    u = kc_user(CHAIN)
    admin_call("POST", "/users/%s/logout" % u["id"])
    time.sleep(3)
    verdict("c5a", usessions(u) == [] and kc_groups(u) == [], "before the group: every session of the person ended, and no group")


def chain5b():
    st = chain_load()
    u = kc_user(CHAIN)
    end = time.time() + 240
    while time.time() < end and kc_groups(u) != ["/admins"]:
        time.sleep(5)
    while True:
        ms = [d for d in kjson("get", "groupmemberships.identity.krateo.io")["items"] if d["spec"]["username"] == CHAIN]
        ready = [(d["metadata"]["name"], [c.get("status") for c in (d.get("status") or {}).get("conditions") or [] if c.get("type") == "Ready"]) for d in ms]
        if (len(ms) == 1 and ready[0][1] == ["True"]) or time.time() > end + 120:
            break
        time.sleep(5)
    verdict("c5b", len(ms) == 1 and ready[0][1] == ["True"] and kc_groups(u) == ["/admins"], "the GroupMembership is Ready and the person is in /admins (%s)" % ready)
    j, pages = chain_signin(st)
    g = sorted(x.strip("/") for x in (claims(j["id_token"]).get("groups") or []))
    verdict("c5c", g == ["admins"] and len(usessions(u)) == 1, "the next sign-in's token holds exactly the added group (%s) and the only session is the new one (%d)" % (g, len(usessions(u))))
    otp = [c["id"] for c in ucreds(u) if c["type"] == "otp"]
    verdict("c5d", otp == [st["otp_id"]], "password and code app untouched by the group")
    if HARD:
        j2, p2 = chain_signin(st, extra={"acr_values": "gold"})
        verdict("c5e", "otp" in p2 and claims(j2["id_token"]).get("acr") == "gold",
                "a critical action (acr_values=gold) asks for the code and gives acr gold (pages %s, acr %s)" % (p2, claims(j2["id_token"]).get("acr")))


def hardset():
    """The settings of the hardened realm, read back: a difference is a FAIL (and the run stops)."""
    # the flow bindings are written by the KOG a little after the chart: wait for them (up to 6 minutes) before reading
    end = time.time() + 360
    while time.time() < end:
        r = admin_call("GET", "")[1]
        flows = {f["id"]: f["alias"] for f in admin_call("GET", "/authentication/flows")[1]}
        c0 = admin_call("GET", "/clients?clientId=" + CLIENT)[1]
        c1 = admin_call("GET", "/clients?clientId=hard-cli")[1]
        if (r.get("browserFlow") == "krateo-realm-levels" and c0 and c1
                and flows.get((c0[0].get("authenticationFlowBindingOverrides") or {}).get("browser")) == "krateo-portal-stepup-levels"
                and flows.get((c1[0].get("authenticationFlowBindingOverrides") or {}).get("browser")) == "krateo-portal-stepup-levels"):
            break
        time.sleep(10)
    r = admin_call("GET", "")[1]
    exp_pol = {"length(12)", "notUsername", "notEmail", "passwordHistory(5)", "forceExpiredPasswordChange(90)"}
    pol = set((r.get("passwordPolicy") or "").split(" and "))
    verdict("L1", pol == exp_pol, "password policy: %s" % sorted(pol))
    bf = {k: r.get(k) for k in ("bruteForceProtected", "failureFactor", "waitIncrementSeconds", "maxFailureWaitSeconds", "permanentLockout")}
    verdict("L2", bf == {"bruteForceProtected": True, "failureFactor": 5, "waitIncrementSeconds": 300, "maxFailureWaitSeconds": 900, "permanentLockout": False}, "brute force (preset standard, failureFactor overridden): %s" % json.dumps(bf, sort_keys=True))
    se = {k: r.get(k) for k in ("accessTokenLifespan", "ssoSessionIdleTimeout", "ssoSessionMaxLifespan")}
    verdict("L3", se == {"accessTokenLifespan": 300, "ssoSessionIdleTimeout": 1800, "ssoSessionMaxLifespan": 3600}, "sessions: %s" % json.dumps(se, sort_keys=True))
    loa = json.loads((r.get("attributes") or {}).get("acr.loa.map") or "{}")
    verdict("L4", loa == {"silver": 1, "gold": 2}, "acr.loa.map: %s" % json.dumps(loa, sort_keys=True))
    flows = {f["id"]: f["alias"] for f in admin_call("GET", "/authentication/flows")[1]}
    cl = admin_call("GET", "/clients?clientId=" + CLIENT)[1][0]
    portal = flows.get(((cl.get("authenticationFlowBindingOverrides") or {}).get("browser")))
    verdict("L5", r.get("browserFlow") == "krateo-realm-levels" and portal == "krateo-portal-stepup-levels", "realm flow %s, portal flow %s" % (r.get("browserFlow"), portal))
    ex = admin_call("GET", "/authentication/flows/reset%20credentials/executions")[1] or []
    otp = [e for e in ex if e.get("displayName") == "Reset - Conditional OTP"]
    mail = [e for e in ex if e.get("providerId") == "reset-credential-email"]
    cfg = admin_call("GET", "/authentication/config/%s" % mail[0]["authenticationConfig"])[1] if mail and mail[0].get("authenticationConfig") else {}
    verdict("L6", otp and otp[0]["requirement"] == "DISABLED" and (cfg or {}).get("config", {}).get("force-login") == "true",
            "forgot password: the code step is %s, force-login is %s" % (otp[0]["requirement"] if otp else "?", ((cfg or {}).get("config") or {}).get("force-login")))
    got = {}
    for o in kjson("get", "oidcconfigs.oidc.authn.krateo.io")["items"]:
        su = (o.get("spec") or {}).get("stepUp") or {}
        got[o["metadata"]["name"]] = {k: su.get(k) for k in ("acrValues", "maxAge", "ttl")}
    verdict("L7", got.get("keycloak") == {"acrValues": ["gold"], "maxAge": "5m", "ttl": "15m"} and (got.get("hard-cli") or {}).get("maxAge") == "4m" and (got.get("hard-cli") or {}).get("acrValues") == ["gold"],
            "step-up of the OIDCConfigs: %s" % json.dumps(got, sort_keys=True))
    pc = admin_call("GET", "/clients?clientId=hard-cli")[1]
    pf = flows.get(((pc[0].get("authenticationFlowBindingOverrides") or {}).get("browser"))) if pc else None
    verdict("L8", pf == "krateo-portal-stepup-levels", "the public client hard-cli is bound to the portal's flow: %s" % pf)


def main():
    global PUBLIC
    PUBLIC = discover_public_base()
    {"signin": step_signin, "deactivated": step_deactivated, "dropped": step_dropped, "chain1": chain1, "chain2": chain2, "chain3": chain3,
     "chain5a": chain5a, "chain5b": chain5b, "hardset": hardset}[sys.argv[1]]()
    print("RESULT %s (%s)" % ("FAIL (%s)" % ",".join(failures) if failures else "PASS", sys.argv[1]), flush=True)
    sys.exit(1 if failures else 0)


main()
