#!/usr/bin/env python3
"""A real headless browser (Chromium, Playwright) that reads the sign-in page of a realm in a given language, or signs in.

    languages-page.py page ACCEPT UI     open the sign-in page of the portal client with the browser's language ACCEPT ("" = the browser's own) and the
                                         request parameter ui_locales UI ("" = none); prints LANG (the html lang attribute), THEME (the login theme the
                                         page loaded) and TEXT (the visible text of the page, one line)
    languages-page.py signin ACCEPT USER PASSWORD_FILE   the same page, then the form is filled in and submitted; prints RESULT=callback when the
                                         browser is sent back to the client's redirect URI with a code, RESULT=stuck otherwise (never the code itself)

The public host name of Keycloak is served by a TLS proxy in the cluster that is port-forwarded to TLS_PORT on this machine; Chromium maps the name to it
(--host-resolver-rules) and accepts the test certificate, so the pages, their scripts and the redirects are the browser's own. The client's redirect URI
is answered by the browser itself (nothing listens there).
Environment: PUBLIC, TLS_PORT, REALM, CLIENT, REDIRECT, VERIFIER; CHROME_PATH (optional) an installed Chrome to use instead of Playwright's browser. Prints KEY=value lines only: never a code, a token or a password.
"""
import base64
import hashlib
import os
import re
import sys
import urllib.parse

from playwright.sync_api import sync_playwright

E = os.environ
PUBLIC, REALM, CLIENT, REDIRECT = (E[k].rstrip("/") for k in ("PUBLIC", "REALM", "CLIENT", "REDIRECT"))
RULES = "MAP %s 127.0.0.1:%s" % (urllib.parse.urlsplit(PUBLIC).hostname, E["TLS_PORT"])
FIELDS = "input[name=username], input#username"
challenge = base64.urlsafe_b64encode(hashlib.sha256(E["VERIFIER"].encode()).digest()).decode().rstrip("=")


def out(k, v):
    print("%s=%s" % (k, v), flush=True)


def auth_url(ui):
    q = {"client_id": CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT, "code_challenge": challenge, "code_challenge_method": "S256"}
    if ui:
        q["ui_locales"] = ui
    return "%s/realms/%s/protocol/openid-connect/auth?%s" % (PUBLIC, REALM, urllib.parse.urlencode(q))


def open_page(p, accept):
    browser = p.chromium.launch(args=["--host-resolver-rules=" + RULES], executable_path=E.get("CHROME_PATH") or None)
    kw = {"ignore_https_errors": True}
    if accept:
        kw["locale"] = accept
    ctx = browser.new_context(**kw)
    themes = set()
    ctx.on("request", lambda r: themes.update(re.findall(r"/resources/[^/]+/login/([^/]+)/", r.url)))
    ctx.route(REDIRECT + "**", lambda route: route.fulfill(status=200, content_type="text/plain", body="callback"))
    return browser, ctx, themes


def text_of(pg):
    pg.wait_for_selector(FIELDS, timeout=60000)
    pg.wait_for_timeout(500)
    return re.sub(r"\s+", " ", pg.inner_text("body")).strip()


def main():
    mode = sys.argv[1]
    with sync_playwright() as p:
        if mode == "page":
            accept, ui = sys.argv[2], sys.argv[3]
            browser, ctx, themes = open_page(p, accept)
            pg = ctx.new_page()
            pg.goto(auth_url(ui), wait_until="load", timeout=90000)
            text = text_of(pg)
            out("LANG", pg.evaluate("document.documentElement.lang"))
            out("THEME", ",".join(sorted(themes)) or "none")
            out("TEXT", text)
            browser.close()
        elif mode == "signin":
            accept, user, pwfile = sys.argv[2], sys.argv[3], sys.argv[4]
            password = open(pwfile).read().strip()
            browser, ctx, themes = open_page(p, accept)
            pg = ctx.new_page()
            pg.goto(auth_url(""), wait_until="load", timeout=90000)
            text_of(pg)
            pg.fill(FIELDS.split(",")[0].strip(), user)
            pg.fill("input[type=password]", password)
            # The verdict is the request the browser makes to the redirect URI with a code (a redirect's target is not routed, so the browser really goes there).
            hits = []
            ctx.on("request", lambda r: hits.append(r.url) if r.url.startswith(REDIRECT) else None)
            pg.keyboard.press("Enter")
            result = "stuck"
            for _ in range(120):
                if any("code=" in u for u in hits):
                    result = "callback"
                    break
                pg.wait_for_timeout(500)
            if result != "callback":
                u = urllib.parse.urlsplit(pg.url)
                out("URL", "%s://%s%s" % (u.scheme, u.netloc, u.path))
                out("TITLE", pg.title())
                try:
                    out("ERROR", re.sub(r"\s+", " ", pg.inner_text("body")).strip()[:300])
                except Exception as e:
                    out("ERROR", "no page text: %s" % type(e).__name__)
            out("RESULT", result)
            browser.close()
        else:
            sys.exit("unknown mode " + mode)


main()
