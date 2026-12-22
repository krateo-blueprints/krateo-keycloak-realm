#!/usr/bin/env python3
"""Real-browser clicks through the person's own account pages (hack/e2e/account-clicks.sh).

    account-clicks.py prep            the declared persons exist; their passwords are set through the admin API
    account-clicks.py click1          A: Account > Signing in > "Set up Authenticator application", the pages in order, the app is listed
    account-clicks.py click2          A (a fresh person): 6 minutes between signing in and clicking "Set up": is the password asked again?
    account-clicks.py click3 TAG      B (has a code app): password only, then "Set up" and "Delete": the code page first, cancelled, the app stays
    account-clicks.py state | dump FLOW   as realm-flow.py

Every page the person sees is printed word for word (title and visible text) with the path of its address, and a screenshot is kept in $SHOTS
(the secret of the set-up page is hidden before the screenshot and removed from the text). No password, code, token or secret is printed.
Same environment as realm-flow.py.
"""
import importlib.util, json, os, re, sys, time, urllib.parse
from playwright.sync_api import sync_playwright

# the helpers of realm-flow.py (its file ends with a call of its own main(), which is left out here)
import types
_src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "realm-flow.py")).read().rstrip()
assert _src.endswith("\nmain()")
rf = types.ModuleType("rf"); rf.__file__ = "realm-flow.py"
exec(compile(_src[:-len("main()")], "realm-flow.py", "exec"), rf.__dict__)
say, E = rf.say, os.environ
SHOTS = E.get("SHOTS", rf.WORK)
ACCT = "%s/realms/%s/account/account-security/signing-in" % (rf.PUBLIC, rf.REALM)
A, A2, B = "pa-one", "pa-two", "pb-one"
N = [0]
FAILS = [0]


def verdict(ok, label, detail=""):
    rf.verdict(ok, label, detail)
    FAILS[0] += 0 if ok else 1


def state_save(s):
    json.dump(s, open(rf.STATE, "w"))


def page(br, label, secret=None):
    """Print the page word for word (title, visible text) and keep a screenshot. A set-up page's secret is hidden first."""
    pg = br.page; N[0] += 1
    try:
        pg.add_style_tag(content="#kc-totp-secret-key, #kc-totp-secret-qr-code, #kc-totp-secret-qr-code *, img[alt*=QR], img[src^='data:'], canvas {visibility:hidden !important}")
        if secret:
            pg.evaluate("""(sec) => { const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT); let n; const hit = [];
                while ((n = w.nextNode())) { if (n.nodeValue.replace(/\\s+/g, '').includes(sec)) hit.push(n); }
                hit.forEach(x => { x.nodeValue = '[secret]'; }); }""", secret)
    except Exception:
        pass
    try: title = pg.title()
    except Exception: title = "?"
    try: text = pg.inner_text("body")
    except Exception: text = ""
    sk = None
    try:
        if pg.locator("#kc-totp-secret-key").count(): sk = pg.inner_text("#kc-totp-secret-key")
    except Exception:
        pass
    for s in (secret, sk):
        if s:
            text = text.replace(s, "[secret]").replace(s.replace(" ", ""), "[secret]")
    lines = [re.sub(r"[ \t]+", " ", l).strip() for l in text.splitlines()]
    lines = [l for l in lines if l]
    say("PAGE %02d %s | path=%s | title=%s" % (N[0], label, urllib.parse.urlsplit(pg.url).path, title))
    for l in lines[:60]:
        say("    | " + l)
    path = os.path.join(SHOTS, "%02d-%s.png" % (N[0], re.sub(r"[^a-z0-9]+", "-", label.lower()).strip("-")))
    try: pg.screenshot(path=path)
    except Exception: pass


def click(pg, rx, roles=("button", "link")):
    for r in roles:
        loc = pg.get_by_role(r, name=re.compile(rx, re.I))
        if loc.count():
            name = loc.first.inner_text().strip()[:60]
            loc.first.click(); return "%s %r" % (r, name)
    return None


def password(user):
    return rf.st()["pw"][user]


def sign_in(br, user, label="account sign-in"):
    """Open the account console's Signing in page and fill the password page if it comes. Returns the kinds seen."""
    pg = br.page; seen = []
    br.goto(ACCT)
    for _ in range(6):
        k = rf.kind(pg); seen.append(k)
        if k in ("login", "username", "password"):
            page(br, label + " " + k)
            if k != "password": pg.fill("#username", user)
            pg.fill("#password", password(user)); pg.click("#kc-login"); br.settle(); continue
        if "/account" in urllib.parse.urlsplit(pg.url).path and k == "other":
            try: pg.wait_for_selector("text=/Signing in|Two-factor|Authenticator|Password/i", timeout=15000)
            except Exception: pass
            break
        time.sleep(1.5); br.settle()
    return seen


def follow(br, user, secret=None, stop=("otp", "totp-setup"), label=""):
    """After a click that leaves the account console: the pages the person meets, until one of STOP kinds (or back at the account console)."""
    pg = br.page; seen = []
    for _ in range(8):
        try: pg.wait_for_url(lambda u: "/account" not in urllib.parse.urlsplit(u).path or "/login-actions" in u or "openid-connect/auth" in u, timeout=8000)
        except Exception: pass
        br.settle(); k = rf.kind(pg)
        if k in stop:
            seen.append(k); page(br, label + " " + k); return seen
        if k in ("login", "username", "password"):
            seen.append("PASSWORD-ASKED"); page(br, label + " password asked")
            if k != "password": pg.fill("#username", user)
            pg.fill("#password", password(user)); pg.click("#kc-login"); continue
        if "/account" in urllib.parse.urlsplit(pg.url).path:
            seen.append("ACCOUNT"); return seen
        seen.append(k); page(br, label + " " + k)
        return seen
    return seen


def setup_app(br, user, label):
    """The set-up page: the page as first shown, the manual mode, the code, the name, save. The secret is read from the form's hidden field (never printed);
    it is kept in the state file for later codes."""
    pg = br.page
    raw = pg.input_value("input[name=totpSecret]")
    sec = __import__("base64").b32encode(raw.encode()).decode().rstrip("=")
    page(br, label + " set-up first view", secret=sec)
    m = pg.get_by_text(re.compile("Can.t scan", re.I))
    if m.count():
        try: m.first.click(); br.settle()
        except Exception: pass
    page(br, label + " set-up manual view", secret=sec)
    pg.fill("#totp", rf.fresh_totp(sec))
    if pg.locator("#userLabel").count(): pg.fill("#userLabel", "phone-%s" % os.urandom(3).hex())
    page(br, label + " set-up filled", secret=sec)
    pg.click("#saveTOTPBtn"); br.settle()
    s = rf.st(); s.setdefault("sec", {})[user] = sec; state_save(s)
    return sec


def otp_ids(user):
    return [i for t, i in rf.creds(user) if t == "otp"]


def cmd_prep():
    rf.listen()
    state_save({"raw": "", "seed": "", "pw": {}, "sec": {}})
    for u in (A, A2, B):
        ok = False
        for _ in range(120):
            try:
                if rf.api("GET", "/users?username=%s&exact=true" % u): ok = True; break
            except Exception:
                pass
            time.sleep(5)
        verdict(ok, "the declared person %s exists in Keycloak" % u)
        if not ok: continue
        d = rf.api("GET", "/users?username=%s&exact=true" % u)[0]
        pw = __import__("base64").b32encode(os.urandom(10)).decode().lower()
        rf.api("PUT", "/users/%s/reset-password" % d["id"], {"type": "password", "value": pw, "temporary": False})
        s = rf.st(); s["pw"][u] = pw; state_save(s)
        verdict(d.get("emailVerified") is True and d.get("email") == u + "@example.test" and not [1 for t, _ in rf.creds(u)],
                "%s: declared name and address, emailVerified, no code app, password set through the admin API" % u)


def cmd_click1():
    rf.listen()
    with sync_playwright() as p:
        br = rf.Browser(p)
        seen = sign_in(br, A); page(br, "A account page after sign-in")
        say("INFO  A signed in, pages: %s" % seen)
        r = click(br.page, r"Set up.*Authenticator|Set up")
        verdict(r is not None, "A: the account page offers a Set up button for the authenticator application", str(r))
        if r is None: br.close(); return
        seen = follow(br, A, label="A after Set up")
        say("INFO  A: pages after clicking Set up, in order: %s" % seen)
        verdict(seen[-1:] == ["totp-setup"], "A: the first page after Set up (with no code app yet) is the set-up page", str(seen))
        if seen[-1:] == ["totp-setup"]:
            setup_app(br, A, "A")
            tr = follow(br, A, label="A after save")
            say("INFO  A: after save: %s" % tr)
            if "ACCOUNT" in tr or "/account" in br.page.url:
                try: br.page.wait_for_selector("text=/phone-/", timeout=15000)
                except Exception: pass
                page(br, "A account page with the new app listed")
            verdict(len(otp_ids(A)) == 1, "A: the app is in Keycloak's list (one code app)", str(len(otp_ids(A))))
            verdict("phone-" in br.page.inner_text("body"), "A: the app is in the account page's list")
        br.close()


def cmd_click2():
    rf.listen()
    with sync_playwright() as p:
        br = rf.Browser(p)
        seen = sign_in(br, A2); page(br, "A2 account page after sign-in")
        t0 = time.time(); time.sleep(360)
        say("INFO  A2: waited %d s between signing in and clicking" % (time.time() - t0))
        r = click(br.page, r"Set up.*Authenticator|Set up")
        verdict(r is not None, "A2: the Set up button is there after 6 minutes", str(r))
        if r:
            seen = follow(br, A2, label="A2 after Set up")
            say("INFO  A2: pages after clicking Set up, in order: %s" % seen)
            say("INFO  A2: is the password asked once more after 6 minutes? %s" % ("YES" if "PASSWORD-ASKED" in seen else "NO"))
        br.close()


def cmd_click3(tag):
    rf.listen()
    # B gets the code app the way a person does it, through the account console (once), in its own browser; then every row uses a fresh browser
    if not otp_ids(B):
        with sync_playwright() as p:
            br = rf.Browser(p); sign_in(br, B, "B first sign-in")
            click(br.page, r"Set up.*Authenticator|Set up"); seen = follow(br, B, label="B first Set up")
            if seen[-1:] == ["totp-setup"]: setup_app(br, B, "B")
            br.close()
        verdict(len(otp_ids(B)) == 1, "B has one code app (set up through the account console)")
    with sync_playwright() as p:
        br = rf.Browser(p); pg = br.page
        tr, tok = rf.go(br, rf.PORTAL, {}, B, nocode=True)
        say("INFO  [%s] B portal sign-in with the password only, pages: %s" % (tag, tr))
        verdict("CODE-ASKED" not in tr and tr[-1:] == ["CALLBACK"], "[%s] B: the portal sign-in with the password only asks for no code" % tag, str(tr))
        br.goto(ACCT)
        try: pg.wait_for_selector("text=/Signing in|Authenticator/i", timeout=20000)
        except Exception: pass
        page(br, "[%s] B account page" % tag)
        before = otp_ids(B)
        # Set up (another app): the code page first
        r = click(pg, r"Set up")
        verdict(r is not None, "[%s] B: the account page has a Set up button" % tag, str(r))
        if r:
            seen = follow(br, B, label="[%s] B after Set up" % tag)
            say("INFO  [%s] B: pages after Set up: %s" % (tag, seen))
            verdict(seen[:1] == ["otp"], "[%s] B: Set up asks for the CODE page first" % tag, str(seen))
            cancel(br, tag, "Set up")
            verdict(otp_ids(B) == before, "[%s] B: after cancelling Set up the code apps are unchanged" % tag)
        br.goto(ACCT)
        try: pg.wait_for_selector("text=/Signing in|Authenticator/i", timeout=20000)
        except Exception: pass
        page(br, "[%s] B account page before Delete" % tag)
        r = click(pg, r"^\s*Delete\s*$")
        verdict(r is not None, "[%s] B: the account page has a Delete button" % tag, str(r))
        if r:
            time.sleep(1.5); br.settle()
            dlg = pg.get_by_role("dialog")
            if dlg.count():
                page(br, "[%s] B Delete asks" % tag)
                c = dlg.get_by_role("button", name=re.compile(r"^(Delete|Remove|Confirm|Yes)", re.I))
                if c.count(): c.first.click()
            seen = follow(br, B, label="[%s] B after Delete" % tag)
            say("INFO  [%s] B: pages after Delete: %s" % (tag, seen))
            verdict(seen[:1] == ["otp"], "[%s] B: Delete asks for the CODE page first" % tag, str(seen))
            cancel(br, tag, "Delete")
            verdict(otp_ids(B) == before, "[%s] B: after cancelling Delete the app is still in Keycloak's list" % tag)
        br.goto(ACCT)
        try: pg.wait_for_selector("text=/phone-/", timeout=20000)
        except Exception: pass
        page(br, "[%s] B account page, the app still listed" % tag)
        verdict("phone-" in pg.inner_text("body"), "[%s] B: the app is still listed on the account page" % tag)
        br.close()


def cancel(br, tag, what):
    """Leave the code page without a code: its Cancel button if it has one, else the browser's way back. Nothing is changed either way."""
    pg = br.page
    r = click(pg, r"cancel|back", roles=("button", "link"))
    if r is None and pg.locator("#kc-cancel, a#backToApplication, #reset-login").count():
        pg.locator("#kc-cancel, a#backToApplication, #reset-login").first.click(); r = "css cancel"
    say("INFO  [%s] cancel of %s on the code page: %s" % (tag, what, r or "no cancel control found; navigated away"))
    br.settle(); time.sleep(1.5)


def main():
    c = sys.argv[1]
    if c == "prep": cmd_prep()
    elif c == "click1": cmd_click1()
    elif c == "click2": cmd_click2()
    elif c == "click3": cmd_click3(sys.argv[2])
    elif c == "state": rf.cmd_state()
    elif c == "dump": rf.cmd_dump(sys.argv[2])
    else: sys.exit("unknown command")
    sys.exit(FAILS[0])


def guarded():
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:
        import traceback
        say("FAIL  the script stopped: %s: %s" % (type(e).__name__, str(e).splitlines()[0][:200]))
        say("".join(traceback.format_exc().splitlines(True)[-6:]))
        sys.exit(1)


guarded()
