#!/usr/bin/env python3
"""Asks for Keycloak's "Forgot password?" mail over plain HTTP, the way a browser does, without a browser (hack/e2e/smtp-tls.sh).

    smtp-tls.py forgot REALM USER      opens the sign-in page, follows its "Forgot password?" link, submits the user name, prints what the page says

Environment: PUBLIC (https URL of Keycloak), TLS_PORT (where the TLS proxy in front of it is forwarded on 127.0.0.1), CLIENT, REDIRECT.
The server's certificate is a test certificate and is not verified here; nothing but the page's own words is printed (never a link, cookie or token).
"""
import base64, hashlib, html, http.client, http.cookiejar, os, re, ssl, socket, sys, urllib.parse, urllib.request

E = os.environ
PUBLIC, CLIENT, REDIRECT = E["PUBLIC"].rstrip("/"), E["CLIENT"], E["REDIRECT"]
HOST = urllib.parse.urlsplit(PUBLIC).hostname
PORT = int(E["TLS_PORT"])


class Conn(http.client.HTTPSConnection):
    """Dials the local port of the proxy, but speaks to it under the public name (SNI and Host)."""
    def connect(self):
        sock = socket.create_connection(("127.0.0.1", PORT), timeout=30)
        ctx = ssl.create_default_context()
        ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
        self.sock = ctx.wrap_socket(sock, server_hostname=HOST)


class Handler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(Conn, req)


def opener():
    return urllib.request.build_opener(Handler(), urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))


def text(page):
    t = re.sub(r"<(script|style)[^>]*>.*?</\1>", " ", page, flags=re.S | re.I)
    return re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", " ", t))).strip()


def forgot(realm, user):
    v = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
    q = {"client_id": CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT, "state": "s", "nonce": "n",
         "code_challenge": base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).rstrip(b"=").decode(), "code_challenge_method": "S256"}
    op = opener()
    page = op.open("%s/realms/%s/protocol/openid-connect/auth?%s" % (PUBLIC, realm, urllib.parse.urlencode(q)), timeout=60).read().decode()
    link = re.search(r'href="([^"]*reset-credentials[^"]*)"', page)
    if not link:
        print("FAIL  the sign-in page has no Forgot password? link: " + text(page)[:200])
        return 1
    page = op.open(urllib.parse.urljoin(PUBLIC + "/", html.unescape(link.group(1))), timeout=60).read().decode()
    form = re.search(r'<form[^>]*action="([^"]+)"', page)
    if not form:
        print("FAIL  the Forgot password? page has no form: " + text(page)[:200])
        return 1
    data = urllib.parse.urlencode({"username": user}).encode()
    page = op.open(urllib.request.Request(urllib.parse.urljoin(PUBLIC + "/", html.unescape(form.group(1))), data=data), timeout=120).read().decode()
    print("the page after the request says: " + text(page)[:300])
    return 0


if __name__ == "__main__" and len(sys.argv) == 4 and sys.argv[1] == "forgot":
    sys.exit(forgot(sys.argv[2], sys.argv[3]))
sys.exit("usage: smtp-tls.py forgot REALM USER")
