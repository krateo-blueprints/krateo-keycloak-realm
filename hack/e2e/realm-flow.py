#!/usr/bin/env python3
"""Real-browser rows of the realm-flow end-to-end (hack/e2e/realm-flow.sh): sign-ins, factor changes, REST removals, session survival.

    realm-flow.py setup                 the test accounts and clients (fixtures through the admin API; the chart renders no credential)
    realm-flow.py rows PHASE            PHASE: before | on | keys | off  -> PASS/FAIL lines (before is informational: it prints what the old flow does)
    realm-flow.py keyrows               a security key instead of the code: a critical action, the choice, a key alone, a second key, a lost key
    realm-flow.py loop STOPFILE LOG     sign in through the portal and through a realm-flow client until STOPFILE exists, one line per sign-in
    realm-flow.py session save|check    a session opened before a switch: does a refresh still work after it?
    realm-flow.py state                 realm browser flow alias and the portal's flow alias, from Keycloak
    realm-flow.py rg a|e|f1|f2|h ...    authn's secondFactor.requiredGroups against this chart's levels (hack/e2e/required-groups.sh); needs AUTHN_URL, OIDC_NAME
    realm-flow.py sqlfix setup|key|bind|unbind   the people and the client hack/second-factor-count.sql is proven against

Environment: PUBLIC (https public URL), LOCAL (http admin/base URL), TLS_PORT, REALM, PORTAL, APPCLIENT, CALLBACK, BOOT_ID_FILE, BOOT_SECRET_FILE, WORK, OLD_ALIAS.
Prints verdicts and page kinds only: never a code, a password, a token or a secret. The accounts' passwords and the code app's seed are generated per run.
"""
import base64, hashlib, hmac, http.server, json, os, re, struct, sys, threading, time, urllib.error, urllib.parse, urllib.request
from playwright.sync_api import sync_playwright

E = os.environ
PUBLIC, LOCAL, REALM, PORTAL, APPC, CALLBACK = (E[k].rstrip("/") for k in ("PUBLIC", "LOCAL", "REALM", "PORTAL", "APPCLIENT", "CALLBACK"))
WORK = E["WORK"]
OLD = E.get("OLD_ALIAS", "krateo-portal-stepup")
HOST = urllib.parse.urlsplit(PUBLIC).hostname
RULES = "MAP %s 127.0.0.1:%s" % (HOST, E["TLS_PORT"])
CBPORT = urllib.parse.urlsplit(CALLBACK).port
STATE = os.path.join(WORK, "rf-state.json")
CB = {"last": None}
FAILS = 0


def say(*a):
    print(*a, flush=True)


def verdict(ok, label, detail=""):
    global FAILS
    say(("PASS  " if ok else "FAIL  ") + label + (" | " + detail if detail else ""))
    FAILS += 0 if ok else 1


# ---------- admin API (bootstrap service account, token per call) ----------
def admin_token():
    d = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": open(E["BOOT_ID_FILE"]).read().strip(), "client_secret": open(E["BOOT_SECRET_FILE"]).read().strip()}).encode()
    return json.load(urllib.request.urlopen(LOCAL + "/realms/master/protocol/openid-connect/token", d))["access_token"]


def api(m, p, body=None, ok=(200, 201, 204)):
    r = urllib.request.Request(LOCAL + "/admin/realms/" + REALM + p, method=m, data=None if body is None else json.dumps(body).encode(), headers={"Authorization": "Bearer " + admin_token(), "Content-Type": "application/json"})
    try:
        x = urllib.request.urlopen(r); c, b = x.status, x.read()
    except urllib.error.HTTPError as e:
        c, b = e.code, e.read()
    if c not in ok:
        raise RuntimeError("%s %s -> %s %s" % (m, p, c, b[:200]))
    return json.loads(b) if b else None


def totp(secret_b32, t=None):
    s = base64.b32decode(secret_b32 + "=" * (-len(secret_b32) % 8))
    h = hmac.new(s, struct.pack(">Q", int((t or time.time()) // 30)), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


_used = {}


def fresh_totp(secret_b32):
    c = totp(secret_b32)
    while _used.get(secret_b32) == c:
        time.sleep(3); c = totp(secret_b32)
    _used[secret_b32] = c
    return c


def st():
    return json.load(open(STATE))


# ---------- the browser ----------
class Cb(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        CB["last"] = self.path; self.send_response(200); self.end_headers(); self.wfile.write(b"cb")

    def log_message(self, *a):
        pass


def listen():
    try:
        s = http.server.ThreadingHTTPServer(("127.0.0.1", CBPORT), Cb); threading.Thread(target=s.serve_forever, daemon=True).start()
    except OSError:
        pass


def pkce():
    v = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
    return v, base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).rstrip(b"=").decode()


def authurl(client, extra=None):
    v, c = pkce()
    q = {"client_id": client, "response_type": "code", "scope": "openid", "redirect_uri": CALLBACK, "code_challenge": c, "code_challenge_method": "S256", "state": "s", "nonce": "n"}
    q.update(extra or {})
    return "%s/realms/%s/protocol/openid-connect/auth?%s" % (PUBLIC, REALM, urllib.parse.urlencode(q)), v


def exchange(code, verifier, client):
    d = urllib.parse.urlencode({"grant_type": "authorization_code", "client_id": client, "code": code, "redirect_uri": CALLBACK, "code_verifier": verifier}).encode()
    return json.load(urllib.request.urlopen(LOCAL + "/realms/%s/protocol/openid-connect/token" % REALM, d))


def jwt(t):
    p = t.split(".")[1]; p += "=" * (-len(p) % 4); return json.loads(base64.urlsafe_b64decode(p))


def kind(pg):
    if pg.url.startswith(CALLBACK.split("?")[0]): return "CALLBACK"
    has = lambda s: pg.locator(s).count() > 0
    if has("input[name=otp]"): return "otp"
    if has("#kc-totp-secret-key") or has("input#totp"): return "totp-setup"
    if has("#registerWebAuthn"): return "webauthn-register"
    if has("#authenticateWebAuthnButton"): return "webauthn-auth"
    if has("#kc-select-credential-form"): return "choose"
    if has("#username") and has("#password"): return "login"
    if has("#password"): return "password"
    if has("#username"): return "username"
    return "other"


class Browser:
    def __init__(self, p):
        self.b = p.chromium.launch(args=["--host-resolver-rules=" + RULES])
        self.ctx = self.b.new_context(ignore_https_errors=True, viewport={"width": 1100, "height": 800}); self.page = self.ctx.new_page()
        self.cdp = self.ctx.new_cdp_session(self.page); self.cdp.send("WebAuthn.enable")
        self.keyring = None; self.plug("internal"); self.swap = False
        self.named = 0; self.page.on("dialog", self.name_key)     # the page asks the person for a name of the new key

    def name_key(self, dialog):
        self.named += 1; dialog.accept("key-%d" % self.named)
        self.new_secret = None

    def plug(self, transport):
        """One simulated security key at a time: the one before is gone with everything it held, as a lost key is."""
        if self.keyring: self.cdp.send("WebAuthn.removeVirtualAuthenticator", {"authenticatorId": self.keyring})
        self.keyring = self.cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {"protocol": "ctap2", "transport": transport, "hasResidentKey": True, "hasUserVerification": True, "isUserVerified": True, "automaticPresenceSimulation": True}})["authenticatorId"]

    def settle(self):
        try: self.page.wait_for_load_state("load", timeout=8000)
        except Exception: pass
        time.sleep(0.4)

    def goto(self, url):
        CB["last"] = None
        try: self.page.goto(url, wait_until="load", timeout=20000)
        except Exception: pass
        self.settle()

    def close(self): self.b.close()


def walk(br, user, secret, nocode=False, prefer=None, max_steps=9):
    """Fill the pages as a person would; return the list of what was asked. nocode: stop at the first code or key question (the person has the password only)."""
    pg = br.page; tr = []
    pw = st()["pw"][user]
    for _ in range(max_steps):
        k = kind(pg)
        if k == "CALLBACK" or (CB["last"] and ("code=" in CB["last"] or "error=" in CB["last"])):
            tr.append("CALLBACK"); break
        try:
            txt = pg.inner_text("body")
            if k in ("login", "username"):
                pg.fill("#username", user)
                if k == "login": pg.fill("#password", pw)
                pg.click("#kc-login"); tr.append("password")
            elif k == "password": pg.fill("#password", pw); pg.click("#kc-login"); tr.append("password")
            elif k == "otp":
                if prefer == "key" and pg.locator("#try-another-way").count(): tr.append("try-another-way"); pg.click("#try-another-way"); br.settle(); continue
                if nocode: tr.append("CODE-ASKED"); break
                tr.append("CODE")
                devices = pg.locator("div[id^=kc-otp-credential]")
                if secret != st()["seed"]:
                    t = devices.filter(has_text="app-")
                    if t.count(): t.first.click()
                elif devices.count() > 1:                       # two apps: the first one is the one without the name "app-..." of an added one
                    t = devices.filter(has_not_text="app-")
                    if t.count(): t.first.click()
                pg.fill("input[name=otp]", fresh_totp(secret)); pg.click("#kc-login")
            elif k == "totp-setup":
                tr.append("SET-UP-APP")
                if pg.locator("#mode-manual").count(): pg.click("#mode-manual")
                sec = pg.inner_text("#kc-totp-secret-key").strip().replace(" ", ""); br.new_secret = sec; pg.fill("#totp", fresh_totp(sec))
                if pg.locator("#userLabel").count(): pg.fill("#userLabel", "app-%d" % (int(time.time()) % 1000))
                pg.click("#saveTOTPBtn")
            elif k == "webauthn-register":
                if br.swap: br.plug("usb"); br.swap = False       # another key is put in only now: the existing one was needed until here
                tr.append("REGISTER-KEY"); pg.click("#registerWebAuthn")
            elif k == "webauthn-auth":
                if prefer == "code" and pg.locator("#try-another-way").count(): tr.append("try-another-way"); pg.click("#try-another-way"); br.settle(); continue
                if nocode: tr.append("KEY-ASKED"); break          # a person with the password only holds no key
                tr.append("KEY"); pg.click("#authenticateWebAuthnButton")
            elif k == "choose":
                opts = pg.locator("li:has(#kc-select-credential-form) [role=button], #kc-select-credential-form button"); is_key = re.compile("key", re.I)
                want = opts.filter(has_text=is_key) if prefer == "key" else opts.filter(has_not_text=is_key)
                tr.append("CHOICE-OF-%d" % opts.count())
                try: want.first.click(timeout=5000)
                except Exception as e:
                    say("INFO  the option could not be clicked (%d match): %s" % (want.count(), re.sub(r"\s+", " ", str(e))[-400:])); tr.append("NO-SUCH-OPTION"); break
            elif "Click here to proceed" in txt: pg.locator("a", has_text="Click here").first.click(); tr.append("proceed")
            elif "delete" in txt.lower() and pg.locator("#kc-login, button[type=submit]").count(): tr.append("CONFIRM-DELETE"); pg.locator("#kc-login, button[type=submit]").first.click()
            else:
                tr.append("PAGE:" + re.sub(r"\s+", " ", txt)[:90]); tr.append("url=" + urllib.parse.urlsplit(pg.url).path)
                try: pg.screenshot(path=os.path.join(E.get("SHOTS", WORK), "page-%s-%d.png" % (user, int(time.time()))))
                except Exception: pass
                break
        except Exception as e:
            tr.append("ERR:" + str(e)[:60]); break
        br.settle()
    return tr


def go(br, client, extra, user, secret=None, **kw):
    u, v = authurl(client, extra); br.goto(u); tr = walk(br, user, secret or st()["seed"], **kw); tok = None
    if CB["last"] and "code=" in CB["last"]:
        q = urllib.parse.parse_qs(urllib.parse.urlsplit(CB["last"]).query); tok = exchange(q["code"][0], v, client)
    return tr, tok


def uid(u): return api("GET", "/users?username=%s&exact=true" % u)[0]["id"]
def creds(u): return [(c["type"], c["id"]) for c in api("GET", "/users/%s/credentials" % uid(u)) if c["type"] != "password"]
def n_of(u, t): return len([1 for x, _ in creds(u) if x == t])


def acct(m, path, tok):
    r = urllib.request.Request(LOCAL + "/realms/%s/account%s" % (REALM, path), method=m, headers={"Authorization": "Bearer " + tok, "Accept": "application/json"})
    try: x = urllib.request.urlopen(r); return x.status, x.read()
    except urllib.error.HTTPError as e: return e.code, e.read()[:160]


def mkuser(n, with_app):
    pw = base64.b32encode(os.urandom(10)).decode().lower()
    b = {"username": n, "enabled": True, "email": n + "@example.test", "firstName": "T", "lastName": n, "emailVerified": True, "credentials": [{"type": "password", "value": pw, "temporary": False}]}
    if with_app:
        b["credentials"].append({"type": "otp", "userLabel": "t", "secretData": json.dumps({"value": st()["raw"]}), "credentialData": json.dumps({"subType": "totp", "digits": 6, "period": 30, "algorithm": "HmacSHA1", "counter": 0})})
    api("POST", "/users", b)
    s = st(); s["pw"][n] = pw; json.dump(s, open(STATE, "w"))
    return n


COUNT = [0]


def fresh(with_app=True):
    COUNT[0] += 1
    return mkuser("u%d-%d-%s" % (COUNT[0], int(time.time()) % 100000, "app" if with_app else "none"), with_app)


# ---------- commands ----------
def cmd_setup():
    raw = base64.b32encode(os.urandom(10)).decode().rstrip("=")   # the seed shown to the person is base32 of the raw secret
    json.dump({"raw": base64.b32decode(raw + "=" * (-len(raw) % 8)).decode("latin1") if False else raw, "seed": raw, "pw": {}}, open(STATE, "w"))
    # the stored secret is the raw string whose base32 is the seed: store the raw bytes as text
    raw_bytes = os.urandom(10)
    seed = base64.b32encode(raw_bytes).decode().rstrip("=")
    json.dump({"raw": raw_bytes.hex(), "seed": seed, "pw": {}}, open(STATE, "w"))
    s = st()
    # Keycloak keeps the secret as the text whose base32 form it shows: use ASCII text so that both agree
    text = base64.b32encode(os.urandom(10)).decode().lower()[:20]
    s["raw"] = text; s["seed"] = base64.b32encode(text.encode()).decode().rstrip("=")
    json.dump(s, open(STATE, "w"))
    ac = api("GET", "/clients?clientId=account-console")[0]; ac["redirectUris"] = list(set(ac["redirectUris"] + [CALLBACK])); ac["attributes"]["pkce.code.challenge.method"] = "S256"; api("PUT", "/clients/" + ac["id"], ac)
    say("setup: accounts are made per row; account-console accepts the local callback")


def cmd_dump(alias):
    for e in api("GET", "/authentication/flows/%s/executions" % urllib.parse.quote(alias)):
        say("%s%s %s %s %s" % ("  " * e["level"], e.get("displayName") or e.get("providerId"), e.get("providerId", ""), e["requirement"], "configured" if e.get("authenticationConfig") else ""))


def cmd_state():
    try:
        r = api("GET", "")
    except RuntimeError as e:
        if "404" in str(e):
            say("pending: the realm does not exist yet"); sys.exit(3)      # can heal: the caller retries
        say("cannot read the realm: %s" % str(e)[:200]); sys.exit(4)         # cannot heal: the caller stops
    except Exception as e:
        say("cannot read the realm: %s" % str(e)[:200]); sys.exit(4)
    flows = {f["id"]: f["alias"] for f in api("GET", "/authentication/flows")}
    c = api("GET", "/clients?clientId=" + PORTAL)[0]
    ov = (c.get("authenticationFlowBindingOverrides") or {}).get("browser")
    say("realm_browser_flow=%s" % r.get("browserFlow")); say("portal_flow=%s" % flows.get(ov, ov))


def rows(phase):
    # With the setting off the answers are only a control (they must differ somewhere, or the rows could not fail); they are not printed.
    ctrl = []; out = ctrl.append if phase in ("before", "off") else say
    listen()
    with sync_playwright() as p:
        def S(with_app=True):
            br = Browser(p); u = fresh(with_app)
            tr, tok = go(br, PORTAL, {}, u, nocode=True)
            return br, u, tr, tok
        gaps = {"before": "info"}.get(phase)
        # (a)/(b): add a second app, delete the app, through the three clients, password-only session
        for client in ("account-console", APPC, PORTAL):
            for action, label in (("CONFIGURE_TOTP", "add a second app"), ("delete_credential:", "delete the app")):
                br, u, tr1, _ = S(True)
                extra = {"kc_action": action + (creds(u)[0][1] if action.endswith(":") else "")}
                tr, tok = go(br, client, extra, u, nocode=True)
                after = n_of(u, "otp")
                ok = tr[:1] == ["CODE-ASKED"] and after == 1
                if phase == "before": out("INFO  %s through %s (old flow): asked %s, apps now %d" % (label, client, tr, after))
                elif phase == "off": out("INFO  %s through %s (flows off): asked %s, apps now %d" % (label, client, tr, after))
                else: verdict(ok, "(a/b) %s through %s: the existing code is asked first" % (label, client), "asked %s, apps %d" % (tr, after))
                br.close()
        # (f) REST removal with the token of each client
        for client in ("account-console", PORTAL):
            br, u, tr1, tok = S(True)
            if client != PORTAL:
                tr, tok = go(br, client, {}, u, nocode=True)
            if not tok:
                if phase in ("on", "keys"): verdict(True, "(f) REST removal with the %s token: no token without the code" % client, "asked %s" % tr)
                else: out("INFO  (f) %s: %s" % (client, tr))
                br.close(); continue
            c, b = acct("DELETE", "/credentials/" + creds(u)[0][1], tok["access_token"])
            if phase in ("on", "keys"): verdict(c == 403 and n_of(u, "otp") == 1, "(f) REST removal with the %s token is refused" % client, "status %s" % c)
            else: out("INFO  (f) REST removal with the %s token: %s, apps now %d" % (client, c, n_of(u, "otp")))
            br.close()
        # (h) a session without the second factor changes no factor and reaches no higher level
        br, u, tr1, _ = S(True)
        got = None
        for client, extra in ((PORTAL, {"kc_action": "webauthn-register"}), ("account-console", {"kc_action": "delete_credential:" + creds(u)[0][1]}), (PORTAL, {"acr_values": "gold"})):
            tr, tok = go(br, client, extra, u, nocode=True)
            if tok: got = jwt(tok["id_token"])
        gold = bool(got and got.get("acr") == "gold"); fac = bool(got and set(got.get("amr") or []) & {"otp", "pop"})
        if phase in ("on", "keys"): verdict(not gold and not fac and n_of(u, "otp") == 1, "(h) a session without the second factor changes no factor and reaches no higher level", "apps %d keys %d" % (n_of(u, "otp"), n_of(u, "webauthn")))
        else: out("INFO  (h) chain (flows %s): gold %s, factor in amr %s, apps now %d, keys %d" % (phase, gold, fac, n_of(u, "otp"), n_of(u, "webauthn")))
        br.close()
        # plain sign-ins
        for client in (APPC, PORTAL):
            for app in (True, False):
                u = fresh(app); br = Browser(p)
                tr, tok = go(br, client, {}, u)
                want_code = app and client == APPC
                okk = bool(tok) and (("CODE" in tr) == want_code)
                if phase != "before" and phase != "off": verdict(okk, "plain sign-in through %s, %s: %s" % (client, "with an app" if app else "no app", "password and code" if want_code else "password only"), str(tr))
                else: out("INFO  plain sign-in %s %s: %s" % (client, "app" if app else "none", tr))
                br.close()
        # gold through the realm client: the code twice, acr gold
        u = fresh(True); br = Browser(p); tr, tok = go(br, APPC, {"acr_values": "gold"}, u)
        out("INFO  acr_values=gold through %s: %s acr=%s" % (APPC, tr, jwt(tok["id_token"]).get("acr") if tok else None)); br.close()
        # first set-up: a person with no app
        u = fresh(False); br = Browser(p); go(br, PORTAL, {}, u, nocode=True); tr, _ = go(br, "account-console", {"kc_action": "CONFIGURE_TOTP"}, u, nocode=True)
        if phase in ("on", "keys"): verdict(tr[:1] == ["SET-UP-APP"] and n_of(u, "otp") == 1, "first set-up for a person with no app is unchanged", str(tr))
        else: out("INFO  first set-up: %s" % tr)
        br.close()
        # passwordless key and recovery codes: not offered
        for act in ("webauthn-register-passwordless", "CONFIGURE_RECOVERY_AUTHN_CODES"):
            br, u, _, _ = S(True); tr, _ = go(br, "account-console", {"kc_action": act}, u, nocode=True)
            if phase in ("on", "keys"): verdict("REGISTER-KEY" not in tr and not any(t == "webauthn-passwordless" for t, _ in creds(u)), "kc_action=%s is not offered" % act, str(tr)[:120])
            else: out("INFO  kc_action=%s (flows %s): %s" % (act, phase, str(tr)[:100]))
            br.close()
        # nothing registered: the step-up still offers the set-up, as today
        u = fresh(False); br = Browser(p); go(br, PORTAL, {}, u, nocode=True)
        tr, _ = go(br, PORTAL, {"acr_values": "gold"}, u, nocode=True)
        if phase in ("on", "keys"): verdict(tr[:2] == ["SET-UP-APP", "CALLBACK"] or "SET-UP-APP" in tr, "nothing registered: step-up through the portal still offers the set-up", str(tr)[:100])
        else: out("INFO  nothing registered, step-up (flows %s): %s" % (phase, str(tr)[:100]))
        br.close()
        # keys
        for client in ("account-console", APPC, PORTAL):
            # keys off: the code is entered when it is asked, so the row shows what comes AFTER it
            br, u, _, _ = S(True); tr, _ = go(br, client, {"kc_action": "webauthn-register"}, u, nocode=(phase != "on"))
            shot(br, "key-registration-%s-%s" % (phase, client))
            if phase == "on": verdict("REGISTER-KEY" not in tr and tr[-1:] == ["CALLBACK"] and n_of(u, "webauthn") == 0, "keys off: kc_action=webauthn-register through %s leads back without a key page, also after the code" % client, str(tr)[:100])
            elif phase == "keys": verdict(tr[:1] == ["CODE-ASKED"] and n_of(u, "webauthn") == 0, "keys on: registering a key through %s asks the existing factor first" % client, str(tr)[:100])
            else: out("INFO  key registration through %s (flows %s): %s" % (client, phase, str(tr)[:100]))
            br.close()
        if phase == "keys":
            # a person who ALREADY has a key from before: deleting the app still asks for the code; a key alone is not accepted as a password-only session
            u = fresh(True); br = Browser(p); tr, _ = go(br, APPC, {"kc_action": "webauthn-register"}, u)       # with the code
            keyed = n_of(u, "webauthn") == 1
            br.ctx.clear_cookies(); go(br, PORTAL, {}, u, nocode=True)
            tr, _ = go(br, "account-console", {"kc_action": "delete_credential:" + [i for t, i in creds(u) if t == "otp"][0]}, u, nocode=True, prefer="key")
            verdict(keyed and n_of(u, "otp") == 1 and "CONFIRM-DELETE" not in tr, "(i) with a key registered, a session without the second factor cannot delete the app", str(tr)[:120]); br.close()
    if phase in ("before", "off"):
        verdict(any(x in m for m in ctrl for x in ("apps now 2", "apps now 0", "gold True")), "control: with realmFlow off the rows answer differently, so they can fail", "%d answers read" % len(ctrl))
    return FAILS


def shot(br, name):
    try: br.page.screenshot(path=os.path.join(E.get("SHOTS", WORK), name + ".png"))
    except Exception: pass


def dump_amr(client):
    """After a red amr row: the client's mappers and the reference configs of the live flows, so that the row explains itself."""
    try:
        c = api("GET", "/clients?clientId=" + client)[0]
        say("DUMP client %s mappers: %s" % (client, [(m["name"], m["protocolMapper"]) for m in c.get("protocolMappers") or []]))
        for f in api("GET", "/authentication/flows"):
            if not f["alias"].endswith("-levels") and "-pbl-" not in f["alias"]: continue
            for e in api("GET", "/authentication/flows/%s/executions" % urllib.parse.quote(f["alias"])):
                if e.get("authenticationConfig"):
                    cfg = api("GET", "/authentication/config/" + e["authenticationConfig"])
                    say("DUMP %s | %s | %s | %s" % (f["alias"], e.get("providerId") or e.get("displayName"), cfg["alias"], cfg["config"].get("default.reference.value")))
    except Exception as x:
        say("DUMP failed: %s" % str(x)[:120])


def cmd_sf(phase):
    """secondFactor rows: phase off | amr | oidc | on (the state of the three switches); fresh people in every row, members of the group `admins` where named."""
    listen()
    gid = api("GET", "/group-by-path/admins")["id"]
    if not api("GET", "/clients?clientId=sf-direct"):
        api("POST", "/clients", {"clientId": "sf-direct", "enabled": True, "publicClient": True, "standardFlowEnabled": False, "directAccessGrantsEnabled": True})
    def person(app, member):
        u = fresh(app)
        if member: api("PUT", "/users/%s/groups/%s" % (uid(u), gid))
        return u
    def amr_of(tok): return (jwt(tok["id_token"]).get("amr") if tok else None) or []
    def direct(u):
        d = urllib.parse.urlencode({"grant_type": "password", "client_id": "sf-direct", "username": u, "password": st()["pw"][u], "scope": "openid"}).encode()
        try: return urllib.request.urlopen(LOCAL + "/realms/%s/protocol/openid-connect/token" % REALM, d).status
        except urllib.error.HTTPError as e: return e.code
    amr_on = phase in ("amr", "oidc", "on")
    with sync_playwright() as p:
        for client in (APPC, PORTAL):
            for member in (False, True):
                who = "member" if member else "other person"
                # with a code app
                u = person(True, member); br = Browser(p); tr, tok = go(br, client, {}, u); br.close()
                a = amr_of(tok); ncode = list(tr).count("CODE"); need_code = ncode > 0
                ok = bool(tok) and (("pwd" in a and ("otp" in a) == need_code) if amr_on else not a)
                want_code = (client == APPC) or (phase == "on" and member)
                verdict(ok and need_code == want_code and ncode <= 1, "%s with a code app through %s (%s): amr %s, code %s" % (who, client, phase, a, ("asked %d time(s)" % ncode) if need_code else "not asked"), str(tr))
                if not ok: dump_amr(client)
                if tok:
                    gc = jwt(tok["id_token"]).get("groups") or []
                    verdict(gc == (["admins"] if member else []), "%s through %s (%s): the groups claim is %s, the same in every state" % (who, client, phase, gc))
                # without a factor
                u = person(False, member); br = Browser(p); tr, tok = go(br, client, {}, u); br.close()
                a = amr_of(tok); setup = "SET-UP-APP" in tr
                want_setup = phase == "on" and member
                verdict(bool(tok) and setup == want_setup and (("pwd" in a) if amr_on else not a), "%s with no factor through %s (%s): %s, amr %s" % (who, client, phase, "set-up offered" if setup else "password only", a), str(tr))
                if bool(tok) and amr_on and "pwd" not in a: dump_amr(client)
        # a critical action (acr_values=gold) in a session that began with the password only: its token proves the code once the switch is on, and only then
        def gold(u, **kw):
            br = Browser(p); t0, _ = go(br, PORTAL, {}, u); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u, **kw); br.close()
            return t0, tr, tok, (jwt(tok["id_token"]).get("acr") if tok else None), sorted(amr_of(tok))
        t0, tr, tok, acr, a = gold(person(True, False))
        verdict(acr == "gold" and "CODE" not in t0 and list(tr).count("CODE") == 1 and a == (["otp", "pwd"] if amr_on else []), "a critical action with the code (%s): acr %s, amr %s" % (phase, acr, a), "sign-in %s, action %s" % (t0, tr))
        t0, tr, tok, acr, a = gold(person(True, False), nocode=True)
        verdict(tok is None and "CODE-ASKED" in tr, "a critical action without the code (%s): no token" % phase, str(tr))
        t0, tr, tok, acr, a = gold(person(False, False))
        verdict(acr == "gold" and "SET-UP-APP" in tr and "SET-UP-APP" not in t0 and a == (["pwd"] if amr_on else []), "a critical action of a person with no factor (%s): the set-up is offered, acr %s, amr %s (no proof in that round)" % (phase, acr, a), "sign-in %s, action %s" % (t0, tr))
        # removal stays protected in every state: with a password-only session the REST removal of a code app is refused (403), through the account console and the portal
        for client in ("account-console", PORTAL):
            u = person(True, phase == "on"); br = Browser(p); go(br, PORTAL, {}, u, nocode=True)
            tr, tok = go(br, client, {}, u, nocode=True)
            if not tok:
                verdict(True, "removal through %s (%s): no token without the code" % (client, phase), str(tr)[:80])
            else:
                c, _b = acct("DELETE", "/credentials/" + creds(u)[0][1], tok["access_token"])
                verdict(c == 403 and n_of(u, "otp") == 1, "removal through %s (%s): REST refused" % (client, phase), "status %s" % c)
            br.close()
        # the direct grant flow: members are refused with the second factor on, everybody else as before
        u = person(False, True); c1 = direct(u); u = person(False, False); c2 = direct(u)
        verdict((c1 != 200) == (phase == "on") and c2 == 200, "direct grant (%s): member %s, other person %s" % (phase, c1, c2))
    # what each switch put into Keycloak is gone when it is backed out: the reference values on the steps (switch 1), the direct grant and post broker login flows (switch 3)
    flows = [f["alias"] for f in api("GET", "/authentication/flows")]
    refs = 0
    for a in flows:
        if not a.endswith("-levels"): continue
        for e in api("GET", "/authentication/flows/%s/executions" % urllib.parse.quote(a)):
            if e.get("authenticationConfig") and api("GET", "/authentication/config/" + e["authenticationConfig"])["config"].get("default.reference.value"): refs += 1
    # pinned both ways: the provider does not delete a config the spec drops (an omitted field says nothing), so after backing out switch 1 exactly the 11 reference
    # values of the base steps remain (none of the block's 8), and no token has amr because the clients lose the mapper.
    # Counted from the rendered objects: 11 base steps (realm's flow 6, portal's flow 5: password, code of level 1 in the realm's flow, and at level 2 the code and
    # the key of the have part and the key and the code of the set-up part's pick); the block adds the same four at level 1 in both flows: 8 more, 19 in all.
    after = len(sys.argv) > 3
    want = {"off": 11 if after else 0, "amr": 11, "oidc": 11, "on": 19}[phase]
    verdict(refs == want, "reference values on the steps (%s%s): %d, expected %d" % (phase, ", after backing out" if after else "", refs, want))
    own = [a for a in flows if a.endswith("-direct") or "-pbl-" in a]
    verdict(bool(own) == (phase == "on"), "direct grant and post broker login flows (%s): %s" % (phase, own))
    return FAILS


def cmd_keycheck(client):
    """Registering a key through CLIENT: refused (nothing offered) while webauthn-register is disabled, asks the existing factor first once it is enabled."""
    listen()
    en = [a for a in api("GET", "/authentication/required-actions") if a["alias"] == "webauthn-register"][0]["enabled"]
    with sync_playwright() as p:
        u = fresh(True); br = Browser(p); go(br, PORTAL, {}, u, nocode=True)
        tr, _ = go(br, client, {"kc_action": "webauthn-register"}, u, nocode=True)
        if en: verdict(tr[:1] == ["CODE-ASKED"] and n_of(u, "webauthn") == 0, "keys on: registering a key through %s asks the existing factor first" % client, str(tr)[:100])
        else: verdict("REGISTER-KEY" not in tr and n_of(u, "webauthn") == 0, "keys off: registering a key through %s is refused" % client, str(tr)[:100])
        br.close()
    return FAILS


def cmd_keyrows():
    """A security key instead of the code, for one person from the first key to the last one lost. The key is the browser's simulated one."""
    listen()
    with sync_playwright() as p:
        u = fresh(True); br = Browser(p); ids = lambda t: [i for x, i in creds(u) if x == t]

        def again():                                             # a new session with the password only
            br.ctx.clear_cookies(); return go(br, PORTAL, {}, u, nocode=True)

        def level(tok):
            c = jwt(tok["id_token"]) if tok else {}
            return c.get("acr"), c.get("amr") or []

        again(); tr, _ = go(br, PORTAL, {"kc_action": "webauthn-register"}, u); first = ids("webauthn")
        verdict(tr[:2] == ["CODE", "REGISTER-KEY"] and len(first) == 1, "(k1) a key is registered, after the code", "asked %s, keys %d" % (tr, len(first)))

        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u, prefer="key"); acr, amr = level(tok)
        verdict(acr == "gold" and "KEY" in tr and "CODE" not in tr, "(k2) a critical action with the KEY reaches the level, without the code", "asked %s, acr %s, amr %s" % (tr, acr, amr))
        say("INFO  (k2) amr in the token: %s (filled only where the realm maps it)" % amr)
        shot(br, "key-used")
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u, prefer="code"); acr, amr = level(tok)
        verdict(acr == "gold" and "CODE" in tr and "KEY" not in tr, "(k3) the same person may still use the code", "asked %s, acr %s, amr %s" % (tr, acr, amr))
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u, nocode=True)
        verdict(tok is None and bool(set(tr) & {"CODE-ASKED", "KEY-ASKED"}), "(k4) with the password only the level is not reached", "asked %s" % tr)

        again(); tr, _ = go(br, "account-console", {"kc_action": "delete_credential:" + ids("otp")[0]}, u, prefer="key")
        verdict("KEY" in tr and "CONFIRM-DELETE" in tr and not ids("otp") and len(ids("webauthn")) == 1, "(k5) the app is removed after the key", "asked %s, apps %d" % (tr, len(ids("otp"))))
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u); acr, amr = level(tok)
        verdict(acr == "gold" and "KEY" in tr and "SET-UP-APP" not in tr, "(k6) a person with ONLY a key: the critical action works, no app is demanded", "asked %s, acr %s" % (tr, acr))
        for action, label in (("CONFIGURE_TOTP", "add an app"), ("webauthn-register", "add a key"), ("delete_credential:" + first[0], "delete the key")):
            again(); tr, _ = go(br, "account-console", {"kc_action": action}, u, nocode=True)
            verdict("KEY-ASKED" in tr and not ids("otp") and len(ids("webauthn")) == 1, "(k7) only a key, password-only session: %s asks for the key first" % label, "asked %s" % tr)

        br.swap = True; again(); tr, _ = go(br, PORTAL, {"kc_action": "webauthn-register"}, u); second = [i for i in ids("webauthn") if i not in first]
        verdict(tr[:2] == ["KEY", "REGISTER-KEY"] and len(ids("webauthn")) == 2 and len(second) == 1, "(k8) a second key is registered, after the first", "asked %s, keys %d" % (tr, len(ids("webauthn"))))
        # from here on the first key is lost: only the second one is in the browser
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u); acr, _ = level(tok)
        verdict(acr == "gold" and "KEY" in tr, "(k9) the first key is lost: the second one is enough", "asked %s, acr %s" % (tr, acr))
        api("DELETE", "/users/%s/credentials/%s" % (uid(u), first[0]))
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u); acr, _ = level(tok)
        verdict(acr == "gold" and ids("webauthn") == second, "(k10) an administrator removes the lost key: the other one is untouched and works", "asked %s, acr %s" % (tr, acr))

        br.plug("internal")                                      # the last key is lost too, an empty one is in the browser
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u)
        verdict(tok is None and "SET-UP-APP" not in tr, "(k11) the last key is lost: the level is not reached and nothing new is offered", "asked %s" % tr)
        api("DELETE", "/users/%s/credentials/%s" % (uid(u), second[0]))
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u); acr, _ = level(tok)
        verdict(acr == "gold" and "SET-UP-APP" in tr and len(ids("otp")) == 1, "(k12) after an administrator removed it, the person sets up an app again", "asked %s, acr %s" % (tr, acr))
        again(); tr, _ = go(br, PORTAL, {"kc_action": "webauthn-register"}, u, secret=br.new_secret)
        verdict(tr[:2] == ["CODE", "REGISTER-KEY"] and len(ids("webauthn")) == 1, "(k13) and registers a new key, after the code", "asked %s, keys %d" % (tr, len(ids("webauthn"))))
        again(); tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u, prefer="key"); acr, _ = level(tok)
        verdict(acr == "gold" and "KEY" in tr, "(k14) the new key works", "asked %s, acr %s" % (tr, acr))
        br.close()
    return FAILS


def cmd_loop(stop, log, members=""):
    """Sign-ins until STOP exists. Each line: time client who(app|none|member) OK|FAIL trace. With MEMBERS the loop also signs in a member of the group
    `admins` (who = member) through the portal, which is where a second factor is or is not asked of a member."""
    listen(); n = 0
    gid = api("GET", "/group-by-path/admins")["id"] if members else None
    plan = [(PORTAL, "app"), (APPC, "app"), (PORTAL, "none"), (APPC, "none")] + ([(PORTAL, "member")] if members else [])
    with sync_playwright() as p, open(log, "a") as lf:
        while not os.path.exists(stop):
            for client, who in plan:
                if os.path.exists(stop): break
                n += 1; u = None
                try:
                    u = fresh(who != "none")
                    if who == "member": api("PUT", "/users/%s/groups/%s" % (uid(u), gid))
                    br = Browser(p); t0 = time.time(); tr, tok = go(br, client, {}, u); br.close()
                    lf.write("%s %s %s %s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t0)), client, who, "OK" if tok else "FAIL", ",".join(tr)[:80])); lf.flush()
                except Exception as e:
                    lf.write("%s %s %s ERROR %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), client, who, str(e)[:80])); lf.flush()


def cmd_session(what):
    listen(); f = os.path.join(WORK, "rf-session.json")
    with sync_playwright() as p:
        if what == "save":
            # two people in two browsers: in one browser the step-up would raise the silver session too
            u = fresh(True); br = Browser(p); tr, tok = go(br, PORTAL, {}, u, nocode=False); br.close()
            u = fresh(True); br = Browser(p); gtr, gtok = go(br, PORTAL, {"acr_values": "gold"}, u)
            if not tok or not gtok: say("session save failed: %s | %s" % (tr, gtr)); sys.exit(1)
            s = {"user": u, "silver": tok["refresh_token"], "gold": gtok["refresh_token"], "acr": [jwt(tok["id_token"]).get("acr"), jwt(gtok["id_token"]).get("acr")]}
            json.dump(s, open(f, "w")); say("session saved: a silver and a gold session of two people, acr %s" % s["acr"]); br.close()
        else:
            s = json.load(open(f))
            for k in ("silver", "gold"):
                d = urllib.parse.urlencode({"grant_type": "refresh_token", "client_id": PORTAL, "refresh_token": s[k]}).encode()
                try:
                    t = json.load(urllib.request.urlopen(LOCAL + "/realms/%s/protocol/openid-connect/token" % REALM, d)); acr = jwt(t["id_token"]).get("acr")
                    verdict(acr == k, "a %s session open before the switch still refreshes, with the same level" % k, "acr %s" % acr)
                except urllib.error.HTTPError as e: verdict(False, "a %s session open before the switch still refreshes" % k, str(e.read()[:100]))


# ---------- required groups: authn's secondFactor.requiredGroups against this chart's levels (hack/e2e/required-groups.sh) ----------
AUTHN = E.get("AUTHN_URL", "").rstrip("/")
OIDCN = E.get("OIDC_NAME", "keycloak")


def strategy():
    """The extensions of the OIDCConfig's entry in GET /strategies: the addresses authn offers."""
    for s in json.load(urllib.request.urlopen(AUTHN + "/strategies", timeout=30)):
        if s.get("kind") == "oidc" and s.get("name") == OIDCN:
            return s.get("extensions") or {}
    return {}


def authn_login(code, verifier):
    """Calls authn as the portal does: GET /oidc/login with the code and the verifier. Returns (status, cause); never the body."""
    r = urllib.request.Request("%s/oidc/login?name=%s" % (AUTHN, urllib.parse.quote(OIDCN)), headers={"X-Auth-Code": code, "X-Code-Verifier": verifier})
    try:
        x = urllib.request.urlopen(r, timeout=90); c, b = x.status, x.read()
    except urllib.error.HTTPError as e:
        c, b = e.code, e.read()
    try:
        j = json.loads(b)
    except Exception:
        j = {}
    cause = (((j.get("details") or {}).get("causes") or [{}])[0].get("reason") or j.get("reason") or "") if c != 200 else ""
    return c, cause


def via(br, user, key, secret=None, peek=None, **kw):
    """A sign-in in the browser BR at the address authn offers under KEY (authCodeURL or secondFactorAuthCodeURL), then authn's answer. Returns (what was asked, status, cause)."""
    url = strategy().get(key)
    if not url:
        return ["NO-ADDRESS:" + key], None, ""
    v, c = pkce()
    url += ("&" if "?" in url else "?") + urllib.parse.urlencode({"code_challenge": c, "code_challenge_method": "S256"})
    br.goto(url)
    if peek: peek(br)
    tr = walk(br, user, secret or st()["seed"], **kw)
    if CB["last"] and "code=" in CB["last"]:
        code = urllib.parse.parse_qs(urllib.parse.urlsplit(CB["last"]).query)["code"][0]
        s, cause = authn_login(code, v)
        return tr, s, cause
    return tr, None, ""


def person_in(app, *paths):
    u = fresh(app)
    for p in paths:
        api("PUT", "/users/%s/groups/%s" % (uid(u), api("GET", "/group-by-path/" + p.strip("/"))["id"]))
    return u


def refused_for_code(tr, s, cause):
    return s == 403 and cause == "SecondFactorRequired" and "password" in tr and "CODE" not in tr and "SET-UP-APP" not in tr and "KEY" not in tr


def like_a(p, label, *paths, app=True):
    """Row a: password only -> 403 SecondFactorRequired -> the address of secondFactorAuthCodeURL asks ONLY for the code -> 200; the same browser again: no page, 200."""
    u = person_in(app, *paths); br = Browser(p)
    t1, s1, c1 = via(br, u, "authCodeURL")
    verdict(refused_for_code(t1, s1, c1), "%s: password only -> authn 403 SecondFactorRequired" % label, "asked %s, authn %s %s" % (t1, s1, c1))
    if app:
        t2, s2, c2 = via(br, u, "secondFactorAuthCodeURL")
        verdict(t2[:1] == ["CODE"] and "password" not in t2 and "SET-UP-APP" not in t2 and s2 == 200, "%s: secondFactorAuthCodeURL asks ONLY for the code -> authn 200" % label, "asked %s, authn %s %s" % (t2, s2, c2))
        t3, s3, c3 = via(br, u, "authCodeURL")
        verdict(t3 == ["CALLBACK"] and s3 == 200, "%s: a second sign-in in the same browser session: no page at all, authn 200" % label, "asked %s, authn %s %s" % (t3, s3, c3))
    else:
        t2, s2, c2 = via(br, u, "secondFactorAuthCodeURL")
        secret = getattr(br, "new_secret", None)
        verdict("SET-UP-APP" in t2 and "password" not in t2 and s2 == 403 and c2 == "SecondFactorRequired", "%s: the same address offers the set-up of an app; authn 403 once more (no proof in that round)" % label, "asked %s, authn %s %s" % (t2, s2, c2))
        t3, s3, c3 = via(br, u, "secondFactorAuthCodeURL", secret=secret)
        verdict(secret is not None and t3[:1] == ["CODE"] and "SET-UP-APP" not in t3 and s3 == 200, "%s: once more with the next code -> authn 200" % label, "asked %s, authn %s %s" % (t3, s3, c3))
    br.close()
    return u


def like_c(p, label, *paths, app=True):
    """Row c: a person outside the list: the password only, authn 200, never sent for a code."""
    u = person_in(app, *paths); br = Browser(p)
    t, s, c = via(br, u, "authCodeURL")
    verdict(s == 200 and "CODE" not in t and "SET-UP-APP" not in t and "KEY" not in t, "%s: password only -> authn 200, never sent for a code" % label, "asked %s, authn %s %s" % (t, s, c))
    br.close()


def cmd_rg(what, *args):
    listen()
    with sync_playwright() as p:
        if what == "a":                      # list ["/admins"]: rows a, b, c, d and the facts of g
            like_a(p, "(a) member with a code app", "admins")
            like_a(p, "(b) member without a code app", "admins", app=False)
            like_c(p, "(c) person outside the list, with an app", "devs")
            like_c(p, "(c) person outside the list, no app", "devs", app=False)
            like_a(p, "(d) member of a group below a listed one (/admins/ops)", "admins/ops")
            like_a(p, "(d) member of a group below a listed one, no app", "admins/ops", app=False)
            say("INFO  (g) secondFactor.enabled is false: the pages a member meets at clients that do not go through authn")
            for app in (True, False):
                for client in ("account-console", APPC, PORTAL):
                    u = person_in(app, "admins"); br = Browser(p); tr, tok = go(br, client, {}, u); br.close()
                    say("INFO  (g) member %s at %s: asked %s, token %s" % ("with an app" if app else "without an app", client, tr, "yes" if tok else "no"))
        elif what == "e":                    # list ["/admins", "/approvers"]
            like_a(p, "(e) member of /admins", "admins")
            like_a(p, "(e) member of /approvers", "approvers")
            like_a(p, "(e) member of both /admins and /approvers", "admins", "approvers")
            like_c(p, "(e) person in neither", "devs")
        elif what == "f1":                   # the list emptied: members get 200 with the password only
            for label, paths, app in (("member of /admins with an app", ("admins",), True), ("member of /admins without an app", ("admins",), False), ("member of /approvers", ("approvers",), True), ("member of /admins/ops", ("admins/ops",), True)):
                like_c(p, "(f) the list is empty: " + label, *paths, app=app)
        elif what == "f2":                   # list on, secondFactor.oidcConfig off: the wrong order
            say("INFO  (f) wrong order: strategies offer secondFactorAuthCodeURL: %s" % ("yes" if strategy().get("secondFactorAuthCodeURL") else "no"))
            for label, paths in (("member of /admins", ("admins",)), ("member of /approvers", ("approvers",))):
                u = person_in(True, *paths); br = Browser(p); t, s, c = via(br, u, "authCodeURL"); br.close()
                verdict(s == 403 and c == "SignInMethodNotAllowed", "(f) wrong order: %s is refused with 403 SignInMethodNotAllowed" % label, "asked %s, authn %s %s" % (t, s, c))
                say("INFO  (f) wrong order: %s: authn answers %s, cause %s" % (label, s, c))
            like_c(p, "(f) wrong order: person in neither", "devs")
        elif what == "h":                    # h1 (keys on), then wait for the realm to be rolled to keys off, then h2
            done, go_file, hkfile = args
            hk = person_in(True, "admins"); open(hkfile, "w").write(hk)
            br = Browser(p); u = hk
            br.ctx.clear_cookies(); go(br, PORTAL, {}, u, nocode=True)
            tr, _ = go(br, PORTAL, {"kc_action": "webauthn-register"}, u)
            ks = n_of(u, "webauthn")
            hk2 = person_in(True, "admins"); open(hkfile + "2", "w").write(hk2)       # a person whose only factor is a key: the key is registered, then the app is removed
            br.ctx.clear_cookies(); go(br, PORTAL, {}, hk2, nocode=True); tr2, _ = go(br, PORTAL, {"kc_action": "webauthn-register"}, hk2)
            say("INFO  (h) a person whose only factor is a key: key registration asked %s, keys %d" % (tr2, n_of(hk2, "webauthn")))
            for cid in [i for t, i in creds(hk2) if t == "otp"]: api("DELETE", "/users/%s/credentials/%s" % (uid(hk2), cid))
            br.ctx.clear_cookies()
            verdict(tr[:2] == ["CODE", "REGISTER-KEY"] and ks == 1, "(h) keys on: a member registers a key, after the code", "asked %s, keys %d" % (tr, ks))
            br.ctx.clear_cookies()
            t1, s1, c1 = via(br, u, "authCodeURL")
            verdict(refused_for_code(t1, s1, c1), "(h) keys on: password only -> authn 403 SecondFactorRequired", "asked %s, authn %s %s" % (t1, s1, c1))
            t2, s2, c2 = via(br, u, "secondFactorAuthCodeURL", prefer="key")
            verdict("KEY" in t2 and "CODE" not in t2 and "password" not in t2 and s2 == 200, "(h) keys on: the key alone -> authn 200", "asked %s, authn %s %s" % (t2, s2, c2))
            br.ctx.clear_cookies(); go(br, PORTAL, {}, u, nocode=True)
            tr, tok = go(br, PORTAL, {"acr_values": "gold"}, u, prefer="key")
            amr = (jwt(tok["id_token"]).get("amr") if tok else None) or []
            verdict("KEY" in tr and "pop" in amr, "(h) keys on: the key's token carries amr pop (the block maps pop to security_key, checked on the OIDCConfig)", "asked %s, amr %s" % (tr, amr))
            open(done, "w").write("x")
            for _ in range(360):
                if os.path.exists(go_file): break
                time.sleep(5)
            else:
                verdict(False, "(h) the realm was not rolled to keys off in time"); return FAILS
            br.ctx.clear_cookies()
            kc = n_of(u, "webauthn")
            say("INFO  (h) keys off again: the person still holds %d key credential(s) in Keycloak" % kc)
            t3, s3, c3 = via(br, u, "authCodeURL")
            say("INFO  (h) keys off again: password only: asked %s, authn %s %s" % (t3, s3, c3))
            t4, s4, c4 = via(br, u, "secondFactorAuthCodeURL", prefer="key")
            say("INFO  (h) keys off again: the registered key at the code address: asked %s, authn %s %s (KEY in asked = Keycloak still accepts the key)" % (t4, s4, c4))
            br.ctx.clear_cookies(); via(br, u, "authCodeURL")
            t5, s5, c5 = via(br, u, "secondFactorAuthCodeURL", prefer="code")
            verdict("CODE" in t5 and "KEY" not in t5 and s5 == 200, "(h) keys off again: the code of the same person still works -> authn 200", "asked %s, authn %s %s" % (t5, s5, c5))
            br.close()
    return FAILS


def devices_page(br):
    """What the code page shows when the person holds more than one app: the names, and for each whether its option is marked (checked, or a selected class). Names only, never a code."""
    pg = br.page
    try:
        rows = pg.locator("div[id^=kc-otp-credential]").evaluate_all("els => els.map(e => ({text: e.innerText.trim().slice(0, 40), checked: !!(e.querySelector('input') && e.querySelector('input').checked), cls: e.className.slice(0, 60), aria: e.getAttribute('aria-checked') || e.getAttribute('aria-selected') || ''}))")
        marked = [r["text"] for r in rows if r["checked"] or r["aria"] == "true" or "selected" in r["cls"] or "checked" in r["cls"]]
        say("INFO  (i) the code page offers %d device(s): %s; marked: %s" % (len(rows), [r["text"] for r in rows], marked or "none"))
        say("INFO  (i) the code page, per device: %s" % [(r["text"], r["checked"], r["cls"], r["aria"]) for r in rows])
    except Exception as e:
        say("INFO  (i) the code page could not be read: %s" % str(e)[:80])


def cmd_rg2(what):
    listen()
    with sync_playwright() as p:
        if what == "i":                      # two code apps, one lost
            u = person_in(True, "admins"); br = Browser(p)
            go(br, PORTAL, {}, u, nocode=True)
            tr, _ = go(br, "account-console", {"kc_action": "CONFIGURE_TOTP"}, u)
            secret2 = getattr(br, "new_secret", None); br.close()
            verdict(tr[:2] == ["CODE", "SET-UP-APP"] and n_of(u, "otp") == 2 and secret2, "(i) a second code app is added on the account page, the existing code first", "asked %s, apps %d" % (tr, n_of(u, "otp")))
            b2 = Browser(p); t1, s1, c1 = via(b2, u, "authCodeURL")
            t2, s2, c2 = via(b2, u, "secondFactorAuthCodeURL", peek=devices_page)
            verdict(refused_for_code(t1, s1, c1) and "CODE" in t2 and s2 == 200, "(i) with two apps: the code of the FIRST app -> authn 200", "password only: authn %s %s; then asked %s, authn %s" % (s1, c1, t2, s2)); b2.close()
            b3 = Browser(p); via(b3, u, "authCodeURL")
            t3, s3, c3 = via(b3, u, "secondFactorAuthCodeURL", secret=secret2, peek=devices_page)
            verdict("CODE" in t3 and s3 == 200, "(i) in a new browser the code of the SECOND app -> authn 200", "asked %s, authn %s %s" % (t3, s3, c3))
            first = [c["id"] for c in api("GET", "/users/%s/credentials" % uid(u)) if c["type"] == "otp" and c.get("userLabel") == "t"]
            b3.ctx.clear_cookies(); go(b3, PORTAL, {}, u, nocode=True)
            tr, _ = go(b3, "account-console", {"kc_action": "delete_credential:" + first[0]}, u, secret=secret2)
            verdict(len(first) == 1 and "CODE" in tr and "CONFIRM-DELETE" in tr and n_of(u, "otp") == 1, "(i) the first app is deleted on the account page after the code of the second", "asked %s, apps %d" % (tr, n_of(u, "otp"))); b3.close()
            b4 = Browser(p); via(b4, u, "authCodeURL")
            t4, s4, c4 = via(b4, u, "secondFactorAuthCodeURL", secret=secret2)
            verdict("CODE" in t4 and s4 == 200, "(i) the first app is gone: the second app's code -> authn 200", "asked %s, authn %s %s" % (t4, s4, c4)); b4.close()
        elif what == "k":                    # secondFactor.enabled on, the list on
            u = person_in(True, "admins"); br = Browser(p); t, s_, c = via(br, u, "authCodeURL")
            verdict(s_ == 200 and t.count("CODE") == 1 and t[:2] == ["password", "CODE"], "(k) member with an app at the portal client: exactly ONE code question, authn 200 (the list is on, so 200 means the proof was there)", "asked %s, authn %s %s" % (t, s_, c)); br.close()
            u = person_in(False, "admins"); br = Browser(p); t, s_, c = via(br, u, "authCodeURL")
            say("INFO  (k) member without an app at the portal client: asked %s, authn %s %s" % (t, s_, c))
            sec = getattr(br, "new_secret", None)
            if "SET-UP-APP" in t and sec:
                t2, s2, c2 = via(br, u, "secondFactorAuthCodeURL", secret=sec)
                verdict(s2 == 200 and "CODE" in t2, "(k) member without an app: the code of the new app -> authn 200", "asked %s, authn %s %s" % (t2, s2, c2))
            else:
                verdict(False, "(k) member without an app: the set-up of an app was not offered", "asked %s" % t)
            br.close()
            for client in ("account-console", APPC):
                u = person_in(True, "admins"); br = Browser(p); tr, tok = go(br, client, {}, u); br.close()
                verdict(tr.count("CODE") == 1 and bool(tok), "(k) member with an app at %s (no authn): asked for the code" % client, str(tr))
                u = person_in(False, "admins"); br = Browser(p); tr, tok = go(br, client, {}, u); br.close()
                verdict("SET-UP-APP" in tr and bool(tok), "(k) member without an app at %s (no authn): the set-up of an app is offered" % client, str(tr))
                u = person_in(False, "devs"); br = Browser(p); tr, tok = go(br, client, {}, u); br.close()
                verdict("CODE" not in tr and "SET-UP-APP" not in tr and bool(tok), "(k) control: a person who is not a member at %s: not asked" % client, str(tr))
        elif what == "l":                    # secondFactor.enabled off again, the list still on: the rows of a and b
            like_a(p, "(l) member with a code app", "admins")
            like_a(p, "(l) member without a code app", "admins", app=False)
            like_c(p, "(l) person outside the list", "devs")
    return FAILS


def cmd_sqlfix(what):
    """People for hack/second-factor-count.sql: a group sqlcheck with a subgroup sub, and the old-flow client."""
    def put_group(u, gid): api("PUT", "/users/%s/groups/%s" % (uid(u), gid))   # u: a username
    if what == "setup":
        api("POST", "/groups", {"name": "sqlcheck"}); g = api("GET", "/group-by-path/sqlcheck")["id"]
        api("POST", "/groups/%s/children" % g, {"name": "sub"}); sub = api("GET", "/group-by-path/sqlcheck/sub")["id"]
        put_group(fresh(True), g)                                  # m1: a code app
        put_group(fresh(False), g)                                 # m2: nothing
        m3 = fresh(True); put_group(m3, g)                         # m3: a code app, disabled
        r = api("GET", "/users/%s" % uid(m3)); r["enabled"] = False; api("PUT", "/users/%s" % uid(m3), r)
        put_group(fresh(True), sub)                                # m4: a code app, in the subgroup only
        m5 = fresh(False); put_group(m5, g); put_group(m5, sub)    # m5: no factor, in the group and in the subgroup: counted once
        api("POST", "/clients", {"clientId": "sql-sa", "enabled": True, "publicClient": False, "serviceAccountsEnabled": True, "standardFlowEnabled": False})
        cid = api("GET", "/clients?clientId=sql-sa")[0]["id"]
        api("PUT", "/users/%s/groups/%s" % (api("GET", "/clients/%s/service-account-user" % cid)["id"], g))      # a service account in the group
        say("sqlfix: group sqlcheck (subgroup sub): 4 people counted (m1 app, m2 none, m4 app in the subgroup, m5 none in both), a disabled person and a service account left out")
    elif what == "key":
        for f in ("rg-hk", "rg-hk2"):
            put_group(open(os.path.join(WORK, f)).read().strip(), api("GET", "/group-by-path/sqlcheck")["id"])
        say("sqlfix: the member with a code app and a key joined sqlcheck")
    elif what == "names":
        for n in ("customer-oidc-x", "customer.x", "customer-oidcx", "Customer-SAML-y", "customer-oidc_-z"):
            api("POST", "/users", {"username": n, "enabled": True})
        say("sqlfix: five accounts named after a provider's alias, some of them not matching")
    elif what == "bind":
        # a flow of its own stands for "the old steps": this realm was installed with realmFlow, so the old portal flow was never made
        api("POST", "/authentication/flows", {"alias": "sql-old-flow", "description": "stands for the old sign-in steps", "providerId": "basic-flow", "topLevel": True, "builtIn": False})
        old = [f for f in api("GET", "/authentication/flows") if f["alias"] == "sql-old-flow"][0]["id"]
        api("POST", "/clients", {"clientId": "sql-old", "enabled": True, "publicClient": True, "standardFlowEnabled": True})
        c = api("GET", "/clients?clientId=sql-old")[0]; c["authenticationFlowBindingOverrides"] = {"browser": old}; api("PUT", "/clients/" + c["id"], c)
        back = (api("GET", "/clients/" + c["id"]).get("authenticationFlowBindingOverrides") or {}).get("browser")
        say("sqlfix: client sql-old bound to the flow sql-old-flow; Keycloak reads the binding back as %s" % ( "the same flow" if back == old else "something else: %s" % back))
    elif what == "unbind":
        c = api("GET", "/clients?clientId=sql-old")[0]; c["authenticationFlowBindingOverrides"] = {"browser": ""}; api("PUT", "/clients/" + c["id"], c)     # an empty value removes the binding; an empty map changes nothing
        back = (api("GET", "/clients/" + c["id"]).get("authenticationFlowBindingOverrides") or {}).get("browser")
        say("sqlfix: client sql-old unbound; Keycloak reads %s" % ("no binding" if not back else "a binding still"))


def main():
    c = sys.argv[1]
    if c == "setup": cmd_setup()
    elif c == "state": cmd_state()
    elif c == "dump": cmd_dump(sys.argv[2])
    elif c == "rows": sys.exit(rows(sys.argv[2]))
    elif c == "sf": sys.exit(cmd_sf(sys.argv[2]))
    elif c == "keycheck": sys.exit(cmd_keycheck(sys.argv[2]))
    elif c == "keyrows": sys.exit(cmd_keyrows())
    elif c == "rg": sys.exit(cmd_rg(*sys.argv[2:]))
    elif c == "rg2": sys.exit(cmd_rg2(sys.argv[2]))
    elif c == "sqlfix": cmd_sqlfix(sys.argv[2])
    elif c == "loop": cmd_loop(*sys.argv[2:5])
    elif c == "session": cmd_session(sys.argv[2]); sys.exit(FAILS)
    else: sys.exit("unknown command")


if __name__ == "__main__":
    main()
