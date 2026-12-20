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


def main():
    global PUBLIC
    PUBLIC = discover_public_base()
    {"signin": step_signin, "deactivated": step_deactivated, "dropped": step_dropped}[sys.argv[1]]()
    print("RESULT %s (%s)" % ("FAIL (%s)" % ",".join(failures) if failures else "PASS", sys.argv[1]), flush=True)
    sys.exit(1 if failures else 0)


main()
