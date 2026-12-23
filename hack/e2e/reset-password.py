#!/usr/bin/env python3
"""Real-browser scenarios of hack/e2e/reset-password.sh: Keycloak's "Forgot password?" flow (built-in flow "reset credentials"),
with resetCredentials off (Keycloak's default) and on. One real headless Chromium (Playwright) behind a TLS proxy, real mails read from a sink.

    reset-password.py fixture REALM                   users: alice (password + code app), bob (password, no code app), carol and erin (nothing), dave (password + code app)
    reset-password.py flow REALM                      the steps of the built-in flow "reset credentials" as JSON (requirement, priority, config values)
    reset-password.py forgot REALM USER MODE [empty]  "Forgot password?" mail -> new password; MODE default|set; "empty" opens the link in an empty browser
    reset-password.py stepup REALM USER MODE          a sign-in with acr_values=gold after a reset: MODE default|set (which code app is asked for)
    reset-password.py signin REALM USER LABEL         a plain sign-in with the current password in an empty browser
    reset-password.py newperson REALM USER            the set-password mail (execute-actions-email UPDATE_PASSWORD, VERIFY_EMAIL) for a person with no credential

Prints one JSON line per observation and PASS / FAIL lines; the exit status is the number of FAIL lines. Never prints a password, a code, a link or a token.
Environment: PUBLIC (https URL of Keycloak), TLS_PORT, LOCAL (admin API base), MAIL (mail sink API), CLIENT, REDIRECT, STATE (a private directory),
BOOT_ID_FILE, BOOT_SECRET_FILE, SHOTS.
"""
import base64, hashlib, hmac, html, http.server, json, os, re, secrets, struct, sys, threading, time
import urllib.error, urllib.parse, urllib.request
from playwright.sync_api import sync_playwright

E = os.environ
PUBLIC, LOCAL, MAIL, CLIENT, REDIRECT, STATE = (E[k].rstrip("/") for k in ("PUBLIC", "LOCAL", "MAIL", "CLIENT", "REDIRECT", "STATE"))
SHOTS = E.get("SHOTS", "")
RULES = "MAP %s 127.0.0.1:%s" % (urllib.parse.urlsplit(PUBLIC).hostname, E["TLS_PORT"])
FAILS = 0
CB = {"last": None}
_tok = [0.0, ""]


def say(**kw):
    print(json.dumps(kw, sort_keys=True), flush=True)


def check(ok, msg):
    global FAILS
    print(("PASS  " if ok else "FAIL  ") + msg, flush=True)
    if not ok:
        FAILS += 1


# ---- admin API -----------------------------------------------------------------------------------------------------------------
def token():
    if time.time() - _tok[0] > 40:
        d = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": open(E["BOOT_ID_FILE"]).read().strip(),
                                    "client_secret": open(E["BOOT_SECRET_FILE"]).read().strip()}).encode()
        _tok[1] = json.load(urllib.request.urlopen(LOCAL + "/realms/master/protocol/openid-connect/token", d))["access_token"]
        _tok[0] = time.time()
    return _tok[1]


def api(method, path, body=None, ok=(200, 201, 204)):
    req = urllib.request.Request(LOCAL + "/admin/realms" + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        r = urllib.request.urlopen(req)
        code, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, raw = e.code, e.read()
    if code not in ok:
        raise RuntimeError("%s %s -> %s %s" % (method, path, code, raw[:200]))
    return json.loads(raw) if raw else None


def state_file(realm):
    return "%s/users-%s.json" % (STATE, realm)


def load_users(realm):
    return json.load(open(state_file(realm)))


def save_users(realm, u):
    fd = os.open(state_file(realm), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(u, f)


def totp_raw(raw, t=None):
    c = int((t or time.time()) // 30)
    h = hmac.new(raw.encode(), struct.pack(">Q", c), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 10 ** 6)


def totp_b32(b32, t=None):
    s = base64.b32decode(b32.replace(" ", "").upper() + "=" * (-len(b32.replace(" ", "")) % 8))
    c = int((t or time.time()) // 30)
    h = hmac.new(s, struct.pack(">Q", c), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 10 ** 6)


def fresh(code_fn):
    """a code Keycloak has not yet seen from this run (it refuses a code twice in the same 30 s step); the codes already used are kept in a
    file of the state directory, because every command is its own process"""
    path = "%s/used-codes.json" % STATE
    used = set(json.load(open(path))) if os.path.exists(path) else set()
    c = code_fn()
    while c in used:
        time.sleep(3)
        c = code_fn()
    used.add(c)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(sorted(used), f)
    return c


def uid(realm, user):
    return api("GET", "/%s/users?username=%s&exact=true" % (realm, user))[0]["id"]


def otp_ids(realm, user):
    return sorted(c["id"] for c in api("GET", "/%s/users/%s/credentials" % (realm, uid(realm, user))) if c["type"] == "otp")


def sessions(realm, user):
    return len(api("GET", "/%s/users/%s/sessions" % (realm, uid(realm, user))))


def logout_all(realm, user):
    api("POST", "/%s/users/%s/logout" % (realm, uid(realm, user)))


def fixture(realm):
    users = {}
    for name, otp in (("alice", True), ("bob", False), ("carol", None), ("dave", True), ("erin", None), ("frank", None), ("gina", None)):
        pw = secrets.token_hex(12)
        raw = secrets.token_hex(10)  # 20 characters: the secret's bytes, as Keycloak stores them
        body = {"username": name, "email": "%s@example.com" % name, "firstName": name.title(), "lastName": "Test", "enabled": True, "emailVerified": True, "credentials": []}
        if otp is not None:
            body["credentials"].append({"type": "password", "value": pw, "temporary": False})
        if otp:
            body["credentials"].append({"type": "otp", "userLabel": "phone", "secretData": json.dumps({"value": raw}),
                                        "credentialData": json.dumps({"subType": "totp", "digits": 6, "period": 30, "algorithm": "HmacSHA1", "counter": 0})})
        api("POST", "/%s/users" % realm, body)
        users[name] = {"pw": pw if otp is not None else None, "raw": raw if otp else None}
    save_users(realm, users)
    say(fixture=realm, users=sorted(users), otp=[n for n, u in users.items() if u["raw"]])
    check(len(users) == 7 and [n for n, u in users.items() if u["raw"]] == ["alice", "dave"], "fixture users made in realm %s: alice and dave with a code app, bob with a password only, carol, erin, frank and gina with no credential" % realm)


def flow(realm):
    out = []
    for e in api("GET", "/%s/authentication/flows/%s/executions" % (realm, urllib.parse.quote("reset credentials"))):
        cfg = None
        if e.get("authenticationConfig"):
            cfg = api("GET", "/%s/authentication/config/%s" % (realm, e["authenticationConfig"]))
        out.append({"level": e["level"], "index": e["index"], "name": e.get("displayName"), "provider": e.get("providerId") or "(sub-flow)",
                    "requirement": e["requirement"], "priority": e.get("priority"), "config": (cfg or {}).get("config")})
    print(json.dumps(out, sort_keys=True))


# ---- the browser ---------------------------------------------------------------------------------------------------------------
class Callback(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        CB["last"] = self.path
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"callback")

    def log_message(self, *a):
        pass


def listener():
    u = urllib.parse.urlsplit(REDIRECT)
    srv = http.server.ThreadingHTTPServer((u.hostname, u.port), Callback)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


LASTV = [None]


def auth_url(realm, extra=None):
    v = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
    LASTV[0] = v
    q = {"client_id": CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT, "state": "s", "nonce": "n",
         "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).rstrip(b"=").decode(), "code_challenge_method": "S256"}
    q.update(extra or {})
    return "%s/realms/%s/protocol/openid-connect/auth?%s" % (PUBLIC, realm, urllib.parse.urlencode(q))


def got_code():
    return bool(CB["last"] and "code=" in CB["last"])


class Browser:
    def __init__(self, p, tag):
        self.tag = tag
        self.b = p.chromium.launch(args=["--host-resolver-rules=" + RULES])
        self.ctx = self.b.new_context(viewport={"width": 1100, "height": 800}, ignore_https_errors=True)
        self.page = self.ctx.new_page()
        self.n = 0

    def settle(self):
        try:
            self.page.wait_for_load_state("load", timeout=10000)
        except Exception:
            pass
        time.sleep(0.6)

    def goto(self, url):
        CB["last"] = None
        try:
            self.page.goto(url, wait_until="load", timeout=20000)
        except Exception:
            pass
        self.settle()

    def shot(self, label):
        self.n += 1
        if SHOTS:
            try:
                self.page.screenshot(path="%s/%s-%02d-%s.png" % (SHOTS, self.tag, self.n, label), full_page=True)
            except Exception:
                pass

    def kind(self):
        pg = self.page
        if got_code():
            return "CALLBACK"
        has = lambda s: pg.locator(s).count() > 0
        try:
            if has("input[name=otp]"):
                return "otp"
            if has("#kc-totp-secret-key") or has("#mode-manual") or has("input#totp"):
                return "totp-setup"
            if has("input[name=password-new]"):
                return "update-password"
            if has("#username") and has("#password"):
                return "login"
            if has("#password"):
                return "password"
            if has("#username") and has("#kc-login"):
                return "username"
            body = re.sub(r"\s+", " ", pg.inner_text("body")).strip()
        except Exception:
            return "navigating"
        return "page:" + body[:90]

    def proceed(self):
        pg = self.page
        nxt = pg.get_by_role("link", name=re.compile(r"proceed|continue|click here|back to", re.I))
        if not nxt.count():
            nxt = pg.get_by_role("button", name=re.compile(r"proceed|continue|click here|back to", re.I))
        if not nxt.count():
            return False
        nxt.first.click()
        self.settle()
        return True

    def close(self):
        self.b.close()


def walk(br, user, pw, raw=None, steps=12, stop=("CALLBACK",), b32=None):
    """drive the pages from where the browser is; returns (page kinds seen, the secret of a code app registered on a set-up page or None, whether a code was asked)"""
    seen, registered, otp_asked = [], None, False
    for _ in range(steps):
        k = br.kind()
        if k == "navigating":
            br.settle()
            continue
        seen.append(k)
        br.shot(k.split(":")[0])
        if k in stop:
            break
        pg = br.page
        try:
            if k == "login":
                pg.fill("#username", user)
                pg.fill("#password", pw)
                pg.click("#kc-login")
            elif k == "password":
                pg.fill("#password", pw)
                pg.click("#kc-login")
            elif k == "username":
                pg.fill("#username", user)
                pg.click("#kc-login")
            elif k == "otp":
                otp_asked = True
                pg.fill("input[name=otp]", fresh((lambda: totp_raw(raw)) if raw else (lambda: totp_b32(b32))))
                pg.click("#kc-login")
            elif k == "totp-setup":
                if pg.locator("#mode-manual").count():
                    pg.click("#mode-manual")
                sec = pg.inner_text("#kc-totp-secret-key").strip()
                registered = sec
                if pg.locator("input[name=userLabel], #userLabel").count():
                    pg.locator("input[name=userLabel], #userLabel").first.fill("phone-" + secrets.token_hex(3))
                if pg.locator("input[name=totp], #totp").count():
                    pg.locator("input[name=totp], #totp").first.fill(fresh(lambda: totp_b32(sec)))
                br.shot("totp-filled")
                pg.click("#saveTOTPBtn")
                br.settle()
                if br.kind() == "totp-setup":
                    errs = " ".join(t.strip() for t in pg.locator("[class*=alert], [class*=error], [id^=input-error], [role=alert], .kc-feedback-text").all_inner_texts() if t.strip())
                    seen.append("totp-setup-error:" + errs[:120])
                    br.shot("totp-error")
            elif k == "update-password":
                break  # the caller sets the password
            elif k.startswith("page:"):
                if not br.proceed():
                    break
        except Exception as e:
            seen.append("ERR:" + str(e)[:80])
            break
        br.settle()
    return seen, registered, otp_asked


def mails_for(email):
    j = json.loads(urllib.request.urlopen(MAIL + "/api/v1/messages", timeout=30).read() or b"{}")
    return [m for m in (j.get("messages") or []) if any(t.get("Address") == email for t in m.get("To") or [])]


def mail_link(email, before, pattern):
    for _ in range(45):
        if len(mails_for(email)) > before:
            break
        time.sleep(2)
    time.sleep(3)
    got = mails_for(email)
    if len(got) <= before:
        return None, len(got)
    msg = json.loads(urllib.request.urlopen(MAIL + "/api/v1/message/" + got[0]["ID"], timeout=30).read())
    found = [u for u in re.findall(r"https?://[^\s<>\"]+", html.unescape((msg.get("Text") or "") + " " + (msg.get("HTML") or ""))) if re.search(pattern, u)]
    return (found[0] if found else None), len(got)


def set_new_password(br, users, user, short_first=False):
    """the new-password form: a new random password, submitted; the stored password becomes it. short_first: a password below the realm's policy
    (minLength 12) is tried first and must be refused on the same page"""
    pw = secrets.token_hex(12)
    pg = br.page
    if short_first:
        pg.fill("input[name=password-new]", "Short1!")
        if pg.locator("input[name=password-confirm]").count():
            pg.fill("input[name=password-confirm]", "Short1!")
        pg.keyboard.press("Enter")
        br.settle()
        errs = " ".join(t.strip() for t in pg.locator("[class*=alert], [class*=error], [id^=input-error], [role=alert]").all_inner_texts() if t.strip())
        check(br.kind() == "update-password", "%s: a password of 7 characters is refused on the mail's page (policy minLength 12): the page stays, %s" % (user, errs[:90] or "no message read"))
        pg = br.page
    pg.fill("input[name=password-new]", pw)
    if pg.locator("input[name=password-confirm]").count():
        pg.fill("input[name=password-confirm]", pw)
    btn = pg.get_by_role("button", name=re.compile(r"set password|submit|save|continue|update", re.I))
    if btn.count():
        btn.first.click()
    else:
        pg.keyboard.press("Enter")
    users[user]["pw"] = pw
    br.settle()


def after_link(br, users, user, raw, short_first=False):
    """from the page the emailed link opened: every page until a code was issued, a sign-in page asks for the password, or nothing more happens;
    the new-password form is filled once with a new password, a set-up page for a code app is completed (as the person would)"""
    seen, registered, otp_asked, pw_set, prev = [], None, False, False, None
    for _ in range(10):
        k = br.kind()
        if k == "navigating":
            br.settle()
            continue
        if k == "update-password" and not pw_set:
            seen.append(k)
            br.shot("update-password")
            set_new_password(br, users, user, short_first)
            pw_set = True
            continue
        if k == "update-password":
            break
        s, reg, oa = walk(br, user, users[user]["pw"], raw, steps=1, stop=("CALLBACK", "login", "username", "password"))
        seen += s
        registered = registered or reg
        otp_asked = otp_asked or oa
        if s and (s[-1] in ("CALLBACK", "login", "username", "password") or (s[-1].startswith("page:") and s[-1] == prev)):
            break
        prev = s[-1] if s else None
    return seen, registered, otp_asked


def forgot(realm, user, mode, empty):
    listener()
    users = load_users(realm)
    u = users[user]
    email = "%s@example.com" % user
    had_app = u["raw"] is not None
    otp_before = otp_ids(realm, user)
    logout_all(realm, user)
    before_mails = len(mails_for(email))
    with sync_playwright() as p:
        a = Browser(p, "%s-%s-mail" % (realm, user))
        a.goto(auth_url(realm))
        try:
            a.page.wait_for_selector("#username", timeout=30000)
        except Exception:
            a.goto(auth_url(realm))
        a.shot("signin")
        forgot_link = a.page.get_by_text(re.compile(r"forgot", re.I))
        check(forgot_link.count() > 0, "%s: the sign-in page offers Forgot password?" % user)
        forgot_link.first.click()
        a.settle()
        a.page.fill("#username", user)
        a.page.keyboard.press("Enter")
        a.settle()
        link, n = mail_link(email, before_mails, r"action-token|reset-credentials")
        check(link is not None and n == before_mails + 1, "%s: Forgot password? delivered exactly one mail with a link (mails %d -> %d)" % (user, before_mails, n))
        if not link:
            return
        # the person's mail client: the same browser (the sign-in tab still open) or an empty one
        br = Browser(p, "%s-%s-link" % (realm, user)) if empty else a
        br.goto(link)
        seen, registered, otp_asked = after_link(br, users, user, u["raw"], short_first=u["pw"] is None)
        save_users(realm, users)
        check("update-password" in seen, "%s: the emailed link led to the new-password form (pages %s)" % (user, seen))
        if "update-password" not in seen:
            return
        after = seen
        otp_after = otp_ids(realm, user)
        n_sessions = sessions(realm, user)
        say(scenario="forgot", realm=realm, user=user, mode=mode, empty_browser=empty, pages=after, registered_new_app=registered is not None,
            otp_asked=otp_asked, callback=got_code(), otp_before=otp_before, otp_after=otp_after, sessions_after=n_sessions)
        if mode in ("default", "otpback"):
            if had_app:
                check("totp-setup" in after and registered is not None, "%s: after the mailed link and a new password, a set-up page for a NEW code app appears and is completed on that page" % user)
                check(set(otp_before) <= set(otp_after) and len(otp_after) == len(otp_before) + 1, "%s: Keycloak's own flow adds a new code app next to the existing one (otp ids %s -> %s)" % (user, otp_before, otp_after))
            if mode == "default":
                check(got_code() or n_sessions > 0, "%s: the default flow signs the person in by the link (code issued %s, sessions %d)" % (user, got_code(), n_sessions))
        else:
            check("totp-setup" not in after and registered is None, "%s: no set-up page for a code app anywhere after the mailed link (pages %s)" % (user, after))
            check(otp_after == otp_before, "%s: the code apps are untouched (otp ids %s -> %s)" % (user, otp_before, otp_after))
            check(not got_code(), "%s: the link did not sign the person in: no authorization code was issued" % user)
            check(n_sessions == 0, "%s: no session exists for the person after the link and the new password (sessions %d)" % (user, n_sessions))
        if br is not a:
            br.close()
        a.close()


def stepup(realm, user, mode):
    """a new browser: sign in with the new password and ask acr_values=gold: the OLD code app is asked for and works; no set-up page"""
    listener()
    u = load_users(realm)[user]
    logout_all(realm, user)
    with sync_playwright() as p:
        br = Browser(p, "%s-%s-stepup" % (realm, user))
        br.goto(auth_url(realm, {"acr_values": "gold"}))
        seen, registered, otp_asked = walk(br, user, u["pw"], u["raw"])
        say(scenario="stepup", realm=realm, user=user, mode=mode, pages=seen, otp_asked=otp_asked, registered_new_app=registered is not None, sessions=sessions(realm, user))
        check(seen[-1] == "CALLBACK", "%s: the step-up sign-in with the NEW password reached the client (pages %s)" % (user, seen))
        check(otp_asked and "otp" in seen, "%s: the step-up asked for a code and the person's EXISTING code app answered it" % user)
        check("totp-setup" not in seen and registered is None, "%s: no set-up page appeared anywhere in the sign-in and step-up" % user)
        br.close()


def signin(realm, user, label):
    """a plain sign-in (no acr) with the person's current password, in an empty browser; with a code app the portal's level 1 asks for none"""
    listener()
    u = load_users(realm)[user]
    logout_all(realm, user)
    with sync_playwright() as p:
        br = Browser(p, "%s-%s-signin" % (realm, user))
        br.goto(auth_url(realm))
        seen, registered, otp_asked = walk(br, user, u["pw"], u["raw"])
        say(scenario="signin", realm=realm, user=user, label=label, pages=seen, otp_asked=otp_asked)
        check(seen[-1] == "CALLBACK" and registered is None, "%s: %s: signing in with the new password reaches the client (pages %s)" % (user, label, seen))
        br.close()


def firstapp(realm, user):
    """a person with a password and no code app: the first step-up (acr_values=gold) leads to the set-up page and the app works; the next step-up asks for its code"""
    listener()
    users = load_users(realm)
    logout_all(realm, user)
    with sync_playwright() as p:
        br = Browser(p, "%s-%s-firstapp" % (realm, user))
        br.goto(auth_url(realm, {"acr_values": "gold"}))
        seen, registered, _ = walk(br, user, users[user]["pw"], None)
        say(scenario="firstapp", realm=realm, user=user, pages=seen, registered=registered is not None)
        check(seen[-1] == "CALLBACK" and "totp-setup" in seen and registered is not None, "%s: the first step-up shows the set-up page, the new code app is registered and the sign-in completes (pages %s)" % (user, seen))
        br.close()
        if registered:
            users[user]["b32"] = registered
            users[user]["otp_ids"] = otp_ids(realm, user)
            save_users(realm, users)
        logout_all(realm, user)
        b2 = Browser(p, "%s-%s-nextstepup" % (realm, user))
        b2.goto(auth_url(realm, {"acr_values": "gold"}))
        seen, reg2, asked = walk(b2, user, users[user]["pw"], None, b32=users[user].get("b32"))
        check(seen[-1] == "CALLBACK" and asked and "totp-setup" not in seen, "%s: the next step-up asks for the code of that app and it works, no set-up page (pages %s)" % (user, seen))
        b2.close()


def accountapp(realm, user):
    """a person with a password, no group and no code app: opens the account page, signs in there, sets the first code app up on it and signs out; no
    application of the platform is involved. The next step-up then asks for the code of that app"""
    listener()
    users = load_users(realm)
    logout_all(realm, user)
    groups = api("GET", "/%s/users/%s/groups" % (realm, uid(realm, user)))
    check(groups == [] and otp_ids(realm, user) == [], "%s: control: in no group (%d) and without a code app" % (user, len(groups)))
    with sync_playwright() as p:
        br = Browser(p, "%s-%s-accountapp" % (realm, user))
        br.goto("%s/realms/%s/account/account-security/signing-in" % (PUBLIC, realm))
        pg = br.page
        registered, seen = None, []
        try:
            pg.wait_for_selector("#username", timeout=30000)
            seen.append(br.kind())
            pg.fill("#username", user)
            pg.fill("#password", users[user]["pw"])
            pg.click("#kc-login")
            set_up = pg.get_by_role("link", name=re.compile(r"set up authenticator", re.I)).or_(pg.get_by_role("button", name=re.compile(r"set up authenticator", re.I)))
            set_up.first.wait_for(timeout=45000)
            seen.append("account-page")
            br.shot("account-page")
            set_up.first.click()
            for _ in range(8):
                pg.wait_for_timeout(1500)
                k = br.kind()
                if k not in ("password", "login", "totp-setup"):
                    continue
                s, registered, _ = walk(br, user, users[user]["pw"], steps=1)
                seen += s
                if registered:
                    break
            pg.get_by_text(re.compile(r"phone-[0-9a-f]{6}")).first.wait_for(timeout=45000)
            seen.append("account-page:app-listed")
            br.shot("app-listed")
        except Exception as e:
            seen.append("ERR:" + re.sub(r"\s+", " ", str(e))[:160] + " at " + br.kind())
            br.shot("error")
        ids = otp_ids(realm, user)
        say(scenario="accountapp", realm=realm, user=user, pages=seen, apps=len(ids))
        check(registered is not None and len(ids) == 1 and seen[-1] == "account-page:app-listed", "%s: without a group the person signs in to the account page and sets up the first code app there; it is listed (pages %s)" % (user, seen))
        n = sessions(realm, user)
        try:
            who = api("GET", "/%s/users/%s" % (realm, uid(realm, user)))
            # by the name on it: the page has a second, hidden menu button for small screens
            pg.get_by_role("button", name=re.compile(re.escape("%s %s" % (who["firstName"], who["lastName"])))).first.click()
            pg.get_by_role("menuitem", name=re.compile(r"sign out", re.I)).first.click()
            br.settle()
            time.sleep(3)
        except Exception as e:
            seen.append("ERR:" + re.sub(r"\s+", " ", str(e))[:160])
            br.shot("signout-error")
        check(n >= 1 and sessions(realm, user) == 0, "%s: Sign out on the account page ends the session (%d before, %d after; %s)" % (user, n, sessions(realm, user), seen[-1]))
        br.close()
        if registered:
            users[user]["b32"], users[user]["otp_ids"] = registered, ids
            save_users(realm, users)
    still(realm, user)


def declared(realm, user, email, last_name=None):
    """a person declared in the chart's users[] (name and address, no groups, never a password): wait for the KOG to create it, check it has no
    credential, and register it for the next commands; with last_name, wait until the declared last name is the one in Keycloak"""
    users = load_users(realm)
    for _ in range(60):
        got = api("GET", "/%s/users?username=%s&exact=true" % (realm, user))
        if got and (last_name is None or got[0].get("lastName") == last_name):
            break
        time.sleep(5)
    got = api("GET", "/%s/users?username=%s&exact=true" % (realm, user))
    if last_name is not None:
        check(bool(got) and got[0].get("lastName") == last_name, "%s: the declared change reached Keycloak (lastName %s)" % (user, last_name))
        return
    check(bool(got) and (got[0].get("email") or "") == email and got[0].get("enabled") is True, "%s: the KOG created the declared person with the declared address (%s)" % (user, email or "none declared"))
    if not got:
        return
    creds_ = api("GET", "/%s/users/%s/credentials" % (realm, got[0]["id"]))
    say(scenario="declared", realm=realm, user=user, email_verified=got[0].get("emailVerified"), credentials=[c["type"] for c in creds_])
    check(creds_ == [], "%s: the declared person has no credential at all" % user)
    users[user] = {"pw": None, "raw": None}
    save_users(realm, users)


def still(realm, user):
    """after an upgrade: the password and the code app are untouched (one app, the same id as before; the step-up asks for its code, no set-up page)"""
    listener()
    users = load_users(realm)
    ids = otp_ids(realm, user)
    check(len(ids) == 1 and ids == users[user].get("otp_ids"), "%s: the code app is the same one as before the upgrade (ids %s)" % (user, ids))
    logout_all(realm, user)
    with sync_playwright() as p:
        b2 = Browser(p, "%s-%s-after-upgrade" % (realm, user))
        b2.goto(auth_url(realm, {"acr_values": "gold"}))
        seen, _, asked = walk(b2, user, users[user]["pw"], None, b32=users[user].get("b32"))
        check(seen[-1] == "CALLBACK" and asked and "totp-setup" not in seen, "%s: after the upgrade the old password and the code app still work (pages %s)" % (user, seen))
        b2.close()


def mail_count():
    j = json.loads(urllib.request.urlopen(MAIL + "/api/v1/messages", timeout=30).read() or b"{}")
    return len(j.get("messages") or [])


def forgot_page(p, tag, user):
    """the sign-in page's Forgot password? with the user name sent; returns the browser and the text the person sees afterwards"""
    a = Browser(p, tag)
    a.goto(auth_url(user[0]))
    try:
        a.page.wait_for_selector("#username", timeout=30000)
    except Exception:
        a.goto(auth_url(user[0]))
    a.page.get_by_text(re.compile(r"forgot", re.I)).first.click()
    a.settle()
    a.page.fill("#username", user[1])
    a.page.keyboard.press("Enter")
    a.settle()
    return a


def unverified(realm, user):
    """a person declared without emailVerified: the mail goes out, its link first asks to confirm the address (a second mail), and only then the new-password form"""
    listener()
    users = load_users(realm)
    email = "%s@example.com" % user
    before = len(mails_for(email))
    with sync_playwright() as p:
        a = forgot_page(p, "%s-%s-unverified" % (realm, user), (realm, user))
        link, n = mail_link(email, before, r"action-token|reset-credentials")
        check(link is not None and n == before + 1, "%s: Forgot password? sends one mail although the address is not marked verified (mails %d -> %d)" % (user, before, n))
        if not link:
            return
        a.goto(link)
        body = re.sub(r"\s+", " ", a.page.inner_text("body")).strip()
        say(scenario="unverified", realm=realm, user=user, first_page=body[:120])
        check(re.search(r"verify|confirm", body, re.I) is not None and a.page.locator("input[name=password-new]").count() == 0,
              "%s: the link first asks to confirm the address, not for a password (page: %s)" % (user, body[:80]))
        link2, n2 = mail_link(email, n, r"action-token")
        check(link2 is not None and n2 == n + 1, "%s: and a second mail (the confirmation) arrives (mails %d -> %d)" % (user, n, n2))
        if not link2:
            return
        a.goto(link2)
        seen, _, _ = after_link(a, users, user, None, short_first=False)
        save_users(realm, users)
        check("update-password" in seen, "%s: following the second mail leads to the new-password form (pages %s)" % (user, seen))
        got = api("GET", "/%s/users?username=%s&exact=true" % (realm, user))
        check(got and got[0].get("emailVerified") is True, "%s: the address is verified afterwards" % user)
        a.close()


def noemail(realm, user):
    """a person declared without an address: what the person sees after Forgot password?, and that no mail is sent"""
    listener()
    before = mail_count()
    with sync_playwright() as p:
        a = forgot_page(p, "%s-%s-noemail" % (realm, user), (realm, user))
        body = re.sub(r"\s+", " ", a.page.inner_text("body")).strip()
        a.shot("noemail")
        time.sleep(8)
        after = mail_count()
        say(scenario="noemail", realm=realm, user=user, page=body[:200], mails_before=before, mails_after=after)
        check(after == before, "%s: a person declared without an address gets no mail (mails %d -> %d)" % (user, before, after))
        a.close()


def b64json(part):
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


def claims(tok):
    out = {}
    for k in ("access_token", "id_token"):
        if tok.get(k):
            out[k] = b64json(tok[k].split(".")[1])
    return out


def summary(tok):
    c = claims(tok)
    pick = lambda k: (c.get("access_token", {}).get(k) if k in c.get("access_token", {}) else c.get("id_token", {}).get(k))
    return {"groups": pick("groups"), "acr": pick("acr"), "amr": pick("amr")}


def token_call(form):
    try:
        r = urllib.request.urlopen(urllib.request.Request(LOCAL + "/realms/%s/protocol/openid-connect/token" % TOKREALM[0], data=urllib.parse.urlencode(form).encode()), timeout=30)
        return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, {}


TOKREALM = [None]


def exchange(secret):
    q = urllib.parse.parse_qs(urllib.parse.urlsplit(CB["last"] or "").query)
    if "code" not in q:
        return None
    c, t = token_call({"grant_type": "authorization_code", "code": q["code"][0], "redirect_uri": REDIRECT, "client_id": CLIENT, "code_verifier": LASTV[0], **({"client_secret": secret} if secret else {})})
    return t if c == 200 else None


def plain_signin(p, realm, user, pw, tag, secret):
    br = Browser(p, tag)
    br.goto(auth_url(realm))
    seen, _, asked = walk(br, user, pw, None)
    return br, seen, exchange(secret)


def groupcase(realm, user, group):
    """what the token holds before and after the person is added to a group (through the admin API, which is what a membership does in the end; the way
    through the values is covered by identity-lifecycle's own suite): groups empty before; after a change of groups every session of the person is
    ended, and the next sign-in carries exactly the group; the old refresh token is refused"""
    listener()
    TOKREALM[0] = realm
    users = load_users(realm)
    pw = users[user]["pw"]
    cid = api("GET", "/%s/clients?clientId=%s" % (realm, CLIENT))[0]["id"]
    secret = (api("GET", "/%s/clients/%s/client-secret" % (realm, cid)) or {}).get("value")  # none for a public client
    api("POST", "/%s/groups" % realm, {"name": group})
    gid = [g["id"] for g in api("GET", "/%s/groups?search=%s&exact=true" % (realm, group)) if g["name"] == group][0]
    u_ = uid(realm, user)
    names = lambda g: sorted(x.strip("/") for x in (g or []))
    otp0 = otp_ids(realm, user)
    with sync_playwright() as p:
        logout_all(realm, user)
        br, seen, t1 = plain_signin(p, realm, user, pw, "%s-%s-grp1" % (realm, user), secret)
        check(t1 is not None and seen[-1] == "CALLBACK", "%s: a sign-in with the password alone works and a token is issued (pages %s)" % (user, seen))
        s1 = summary(t1 or {})
        check(names(s1["groups"]) == [], "%s: before the group is added the token's groups are empty (%s)" % (user, s1["groups"]))
        br.close()
        # end every session, open a new one, end it, add the group
        logout_all(realm, user)
        br, seen, t4 = plain_signin(p, realm, user, pw, "%s-%s-grp2" % (realm, user), secret)
        check(t4 is not None and names(summary(t4)["groups"]) == [], "%s: a new session without the group holds no group" % user)
        br.close()
        logout_all(realm, user)
        api("PUT", "/%s/users/%s/groups/%s" % (realm, u_, gid))
        c, _ = token_call({"grant_type": "refresh_token", "refresh_token": t4["refresh_token"], "client_id": CLIENT, **({"client_secret": secret} if secret else {})})
        check(c != 200, "%s: after ending every session the old refresh token is refused (HTTP %s)" % (user, c))
        br, seen, t5 = plain_signin(p, realm, user, pw, "%s-%s-grp3" % (realm, user), secret)
        s5 = summary(t5 or {})
        check(t5 is not None and names(s5["groups"]) == [group], "%s: at the next sign-in the token holds exactly the added group (%s)" % (user, s5["groups"]))
        br.close()
    check(otp_ids(realm, user) == otp0 and len(otp0) == 1, "%s: the code app is untouched by the group (ids %s)" % (user, otp_ids(realm, user)))


def removeapp(realm, user):
    """the person removes their own code app (the application-initiated action delete_credential, which is what the account page uses): the
    user event REMOVE_CREDENTIAL records the type, the person and the address"""
    users = load_users(realm)
    u = users[user]
    uid_ = uid(realm, user)
    before = otp_ids(realm, user)
    seen, confirmed = [], False
    with sync_playwright() as p:
        br = Browser(p, "%s-%s-removeapp" % (realm, user))
        br.goto(auth_url(realm, {"kc_action": "delete_credential:" + before[0]}))
        for _ in range(10):
            k = br.kind()
            if k == "navigating":
                br.settle()
                continue
            pg = br.page
            confirm = pg.locator("#kc-accept, input[name=accept], button[name=accept]")
            seen.append(k if not confirm.count() else "delete-confirm")
            br.shot(seen[-1].split(":")[0])
            if k == "CALLBACK":
                break
            if k == "login":
                pg.fill("#username", user)
                pg.fill("#password", u["pw"])
                pg.click("#kc-login")
            elif k == "otp":
                pg.fill("input[name=otp]", fresh(lambda: totp_raw(u["raw"])))
                pg.click("#kc-login")
            elif confirm.count():
                confirm.first.click()
                confirmed = True
            else:
                break
            br.settle()
        br.close()
    time.sleep(3)
    ev = api("GET", "/%s/events?type=REMOVE_CREDENTIAL&user=%s&max=10" % (realm, uid_))
    say(scenario="removeapp", realm=realm, user=user, pages=seen, otp_before=before, otp_after=otp_ids(realm, user),
        user_events=[{"type": e["type"], "userId": e.get("userId"), "ipAddress": e.get("ipAddress"), "details": sorted((e.get("details") or {}).keys())} for e in ev])
    check(confirmed and otp_ids(realm, user) == [], "%s: the person removed the code app and confirmed it (pages %s)" % (user, seen))
    check(any(e["type"] == "REMOVE_CREDENTIAL" and e.get("userId") == uid_ and e.get("ipAddress") for e in ev),
          "%s: the user event REMOVE_CREDENTIAL records the type, the person (userId) and the address" % user)


def newperson(realm, user):
    listener()
    users = load_users(realm)
    email = "%s@example.com" % user
    before = len(mails_for(email))
    logout_all(realm, user)
    api("PUT", "/%s/users/%s/execute-actions-email?%s" % (realm, uid(realm, user), urllib.parse.urlencode({"client_id": CLIENT, "redirect_uri": REDIRECT, "lifespan": 600})),
        ["UPDATE_PASSWORD", "VERIFY_EMAIL"])
    link, n = mail_link(email, before, r"action-token")
    check(link is not None and n == before + 1, "%s: the set-password mail (UPDATE_PASSWORD, VERIFY_EMAIL) arrived: one mail with a link" % user)
    if not link:
        return
    with sync_playwright() as p:
        br = Browser(p, "%s-%s-newperson" % (realm, user))
        br.goto(link)
        pages = []
        for _ in range(8):
            k = br.kind()
            pages.append(k)
            if k == "update-password":
                set_new_password(br, users, user, short_first=True)
                save_users(realm, users)
                continue
            if k in ("CALLBACK", "login") or not br.proceed():
                break
        check("update-password" in pages, "%s: the set-password link led to the new-password form (pages %s)" % (user, pages))
        check(api("GET", "/%s/users/%s" % (realm, uid(realm, user)))["emailVerified"] is True, "%s: the address is verified (VERIFY_EMAIL ran)" % user)
        check(any(c["type"] == "password" for c in api("GET", "/%s/users/%s/credentials" % (realm, uid(realm, user)))), "%s: the person now has a password" % user)
        n_sessions = sessions(realm, user)
        say(scenario="newperson", realm=realm, user=user, pages=pages, reached_client=got_code(), sessions_after=n_sessions, leaves_a_session=n_sessions > 0)
        br.close()
        logout_all(realm, user)
        b2 = Browser(p, "%s-%s-signin" % (realm, user))
        b2.goto(auth_url(realm))
        seen, _, _ = walk(b2, user, users[user]["pw"], None)
        check(seen[-1] == "CALLBACK", "%s: signing in with the new password works (pages %s)" % (user, seen))
        b2.close()


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "fixture":
        fixture(sys.argv[2])
    elif cmd == "flow":
        flow(sys.argv[2])
    elif cmd == "forgot":
        forgot(sys.argv[2], sys.argv[3], sys.argv[4], len(sys.argv) > 5 and sys.argv[5] == "empty")
    elif cmd == "stepup":
        stepup(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "signin":
        signin(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "firstapp":
        firstapp(sys.argv[2], sys.argv[3])
    elif cmd == "accountapp":
        accountapp(sys.argv[2], sys.argv[3])
    elif cmd == "declared":
        declared(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] if len(sys.argv) > 5 else None)
    elif cmd == "still":
        still(sys.argv[2], sys.argv[3])
    elif cmd == "unverified":
        unverified(sys.argv[2], sys.argv[3])
    elif cmd == "noemail":
        noemail(sys.argv[2], sys.argv[3])
    elif cmd == "groupcase":
        groupcase(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "removeapp":
        removeapp(sys.argv[2], sys.argv[3])
    elif cmd == "newperson":
        newperson(sys.argv[2], sys.argv[3])
    else:
        sys.exit("unknown command")
    sys.exit(min(FAILS, 100))
