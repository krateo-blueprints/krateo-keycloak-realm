#!/usr/bin/env python3
"""A real headless browser (Chromium, Playwright) for the sign-in and first-password steps of the fresh full-path e2e.

    browser-signin.py signin USER PASSWORD_FILE [IDP_HINT]   sign in to the portal client; the authorization code goes to CODE_FILE (mode 0600)
    browser-signin.py reset USER EMAIL NEWPASSWORD_FILE      "Forgot password?" on the sign-in page, the emailed link in a fresh browser, a new password

Keycloak's public host is served by a real TLS proxy in the cluster (port-forwarded to TLS_PORT on this machine; the test certificate is accepted) and
the upstream realm's in-cluster host by the Keycloak port-forward: Chromium maps both names with --host-resolver-rules, so every request and every
redirect is the browser's own. The portal's callback is a real local listener (REDIRECT); its query is the code.
Environment: PUBLIC, UPSTREAM, REALM, CLIENT, REDIRECT, MAIL, VERIFIER, TLS_PORT, UPSTREAM_PORT, CODE_FILE, THEMES_FILE, SHOTS.
Prints KEY=value lines only: never a code, a link, a token, or a password. The themes line records, per realm, the login theme the pages loaded.
"""
import base64
import hashlib
import html
import json
import os
import re
import stat
import sys
import threading
import time
import urllib.parse
import http.server
import urllib.request

from playwright.sync_api import sync_playwright

E = os.environ
PUBLIC, UPSTREAM, REALM, CLIENT, REDIRECT, MAIL = (E[k].rstrip("/") for k in ("PUBLIC", "UPSTREAM", "REALM", "CLIENT", "REDIRECT", "MAIL"))
CODE_FILE, THEMES_FILE, SHOTS = E["CODE_FILE"], E["THEMES_FILE"], E["SHOTS"]
RULES = "MAP %s 127.0.0.1:%s, MAP %s 127.0.0.1:%s" % (urllib.parse.urlsplit(PUBLIC).hostname, E["TLS_PORT"], urllib.parse.urlsplit(UPSTREAM).hostname, E["UPSTREAM_PORT"])
LOGIN_FIELDS = "input[name=username], input#username"
PW_FIELDS = "input[type=password]"

verifier = E["VERIFIER"]
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
state = {"callback": None, "themes": {}, "realm": None}


def out(k, v):
    print("%s=%s" % (k, v), flush=True)


def auth_url(hint=None):
    q = {"client_id": CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT, "code_challenge": challenge, "code_challenge_method": "S256"}
    if hint:
        q["kc_idp_hint"] = hint
    return "%s/realms/%s/protocol/openid-connect/auth?%s" % (PUBLIC, REALM, urllib.parse.urlencode(q))


class Callback(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        state["callback"] = self.path
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"callback")

    def log_message(self, *a):
        pass


def listener():
    u = urllib.parse.urlsplit(REDIRECT)
    srv = http.server.ThreadingHTTPServer((u.hostname, u.port), Callback)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def new_context(browser):
    c = browser.new_context(viewport={"width": 1280, "height": 900}, ignore_https_errors=True)

    def on_response(r):
        m = re.search(r"/realms/([^/?]+)/", r.url)
        if r.request.resource_type == "document" and m:
            state["realm"] = m.group(1)
        t = re.search(r"/resources/[^/]+/login/([^/]+)/", r.url)
        if t and state["realm"]:
            state["themes"].setdefault(state["realm"], set()).add(t.group(1))
    c.on("response", on_response)
    return c


def launch(p):
    return p.chromium.launch(args=["--host-resolver-rules=" + RULES])


def alert_text(page):
    texts = [t.strip() for t in page.locator("[class*=error], [class*=danger], [role=alert], #input-error, .kc-feedback-text, .pf-m-danger").all_inner_texts() if t.strip()]
    return " ".join(texts)[:160]


def shot(page, name):
    try:
        page.screenshot(path="%s/%s.png" % (SHOTS, name))
    except Exception:
        pass


def settle(page):
    try:
        page.wait_for_load_state("networkidle", timeout=15000)
    except Exception:
        pass
    time.sleep(1)


def fill_login(page, user, password):
    page.locator(LOGIN_FIELDS).first.fill(user)
    page.locator(PW_FIELDS).first.fill(password)
    page.keyboard.press("Enter")


def signin(user, pwfile, hint):
    if not os.path.exists(pwfile):
        out("result", "stuck")
        out("error", "no password file for this user")
        return
    password = open(pwfile).read().strip()
    seen_login = {}
    result, err = "stuck", ""
    with sync_playwright() as p:
        b = launch(p)
        c = new_context(b)
        page = c.new_page()
        page.goto(auth_url(hint), wait_until="domcontentloaded")
        for i in range(12):
            settle(page)
            if state["callback"]:
                result = "callback"
                break
            try:
                page.wait_for_load_state("domcontentloaded", timeout=10000)
                page.locator(LOGIN_FIELDS).count()
            except Exception:  # a navigation was under way when the page was read: look again
                continue
            host = page.url.split("/realms/")[0]
            realm = (re.search(r"/realms/([^/?]+)/", page.url) or [None, "?"])[1]
            if page.locator(LOGIN_FIELDS).count() and page.locator(PW_FIELDS).count():
                key = host + realm
                seen_login[key] = seen_login.get(key, 0) + 1
                shot(page, "signin-%s-%d" % (user, i))
                if seen_login[key] >= 2:
                    result, err = "loginerror", alert_text(page)
                    break
                out("page", "login form of realm %s" % realm)
                fill_login(page, user, password)
                continue
            # anything else (a profile form, a required action, an error page): named by its fields, then stop
            names = sorted({n for n in page.eval_on_selector_all("input[name]", "els => els.map(e => e.name)") if n not in ("session_code", "execution", "client_id", "tab_id", "client_data")})
            kind = "profile" if {"firstName", "lastName"} <= set(names) else "other"
            out("page", "%s page of realm %s, fields %s" % (kind, realm, names))
            shot(page, "signin-%s-stuck" % user)
            result, err = "stuck-" + kind, alert_text(page)
            break
        else:
            err = "too many steps"
        if state["callback"]:
            q = urllib.parse.parse_qs(urllib.parse.urlsplit(state["callback"]).query)
            fd = os.open(CODE_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, stat.S_IRUSR | stat.S_IWUSR)
            with os.fdopen(fd, "w") as f:
                f.write((q.get("code") or [""])[0])
            out("code", "received" if q.get("code") else "absent")
        b.close()
    out("result", result)
    out("error", err)
    with open(THEMES_FILE, "a") as f:
        for r, ts in sorted(state["themes"].items()):
            f.write("%s=%s\n" % (r, ",".join(sorted(ts))))


def mails(email):
    j = json.loads(urllib.request.urlopen(MAIL + "/api/v1/messages", timeout=30).read() or b"{}")
    return [m for m in (j.get("messages") or []) if any(t.get("Address") == email for t in m.get("To") or [])]


def reset(user, email, pwfile):
    with sync_playwright() as p:
        b = launch(p)
        c = new_context(b)
        page = c.new_page()
        page.goto(auth_url(), wait_until="domcontentloaded")
        settle(page)
        shot(page, "reset-1-signin")
        forgot = page.get_by_text(re.compile(r"forgot", re.I))
        out("forgot_link_on_signin_page", "yes" if forgot.count() else "no")
        if not forgot.count():
            b.close()
            return
        forgot.first.click()
        settle(page)
        page.locator(LOGIN_FIELDS).first.fill(user)
        page.keyboard.press("Enter")
        settle(page)
        shot(page, "reset-2-requested")
        sent = []
        for _ in range(45):
            sent = mails(email)
            if sent:
                break
            time.sleep(2)
        time.sleep(10)
        sent = mails(email)
        out("mails", len(sent))
        link = None
        if sent:
            msg = json.loads(urllib.request.urlopen(MAIL + "/api/v1/message/" + sent[0]["ID"], timeout=30).read())
            found = re.findall(r"https?://[^\s<>\"]+", html.unescape((msg.get("Text") or "") + " " + (msg.get("HTML") or "")))
            found = [u for u in found if re.search(r"action-token|reset-credentials", u)]
            link = found[0] if found else None
        out("link_found", "yes" if link else "no")
        if not link:
            b.close()
            return
        out("link_host", urllib.parse.urlsplit(link).netloc)
        # the user's mail client: a fresh browser, no session
        c2 = new_context(b)
        page2 = c2.new_page()
        page2.goto(link, wait_until="domcontentloaded")
        newpw = base64.b32encode(os.urandom(15)).decode().lower() + "A1"
        done = False
        for i in range(8):
            settle(page2)
            shot(page2, "reset-3-%d" % i)
            if state["callback"]:
                break
            if page2.locator("input[name=password-new]").count():
                fd = os.open(pwfile, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, stat.S_IRUSR | stat.S_IWUSR)
                with os.fdopen(fd, "w") as f:
                    f.write(newpw)
                page2.locator("input[name=password-new]").first.fill(newpw)
                if page2.locator("input[name=password-confirm]").count():
                    page2.locator("input[name=password-confirm]").first.fill(newpw)
                btn = page2.get_by_role("button", name=re.compile(r"set password|submit|save|continue|update", re.I))
                if btn.count():
                    btn.first.click()
                else:
                    page2.keyboard.press("Enter")
                done = True
                settle(page2)
                break
            nxt = page2.get_by_role("link", name=re.compile(r"proceed|continue|click here", re.I))
            if not nxt.count():
                nxt = page2.get_by_role("button", name=re.compile(r"proceed|continue|click here", re.I))
            if not nxt.count():
                break
            nxt.first.click()
        out("password_form", "yes" if done else "no")
        # where the user is right after setting the password: the page, never a value
        settle(page2)
        shot(page2, "reset-4-after")
        if state["callback"]:
            out("after_password", "signed in: redirected to the client callback")
        else:
            text = re.sub(r"\s+", " ", page2.inner_text("body")).strip()[:120]
            forms = page2.locator("form").count()
            out("after_password", "page %s, %d form(s), text: %s" % (urllib.parse.urlsplit(page2.url).path, forms, text))
        b.close()
    with open(THEMES_FILE, "a") as f:
        for r, ts in sorted(state["themes"].items()):
            f.write("%s=%s\n" % (r, ",".join(sorted(ts))))


if __name__ == "__main__":
    listener()
    if sys.argv[1] == "signin":
        signin(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else None)
    elif sys.argv[1] == "reset":
        reset(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        sys.exit("usage: signin USER PWFILE [HINT] | reset USER EMAIL NEWPWFILE")
