#!/usr/bin/env python3
"""The client of hack/e2e/internal-address.sh. It runs in a pod of the test cluster and plays the person's browser (plain HTTP forms) and the portal (authn's API).

    setup                       accounts for the rows (the administrator's client credentials come on stdin)
    documents                   the discovery document asked at the in-cluster address and through the public host
    issuer                      the issuer in the tokens of the in-cluster token endpoint
    signin CONFIG WANT          one sign-in through authn; WANT is ok, or the cause authn must answer with
    stepup                      a sign-in, then a step-up in the same browser
    signout WANT USER           a sign-in, a sign-out at Keycloak through authn (WANT: ended or unconfirmed), and whether Keycloak's session is still there
    unresolved                  the public host has no address in this cluster
    serving                     prints the fingerprint of the certificate Keycloak serves in the cluster
    loop STOPFILE LOG           sign-ins one after the other until STOPFILE exists; one line each: start, end, ok or what failed
    away LOG SINCE              what the loop saw: how long no sign-in worked

The browser reaches the public host at the TLS proxy inside the cluster, whatever the cluster's DNS says: the person has the public address, authn may not.
Prints PASS, FAIL and INFO lines: never a code, a token or a password.
"""
import base64
import hashlib
import hmac
import html
import http.cookiejar
import json
import os
import re
import socket
import ssl
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HOST = "keycloak.example.com"
PUBLIC = "https://" + HOST
INSIDE_HOST = "keycloak-service.keycloak-system.svc"
INSIDE = "https://%s:8443" % INSIDE_HOST
PROXY = ("public-proxy.keycloak-system.svc.cluster.local", 443)
AUTHN = "http://authn.krateo-system.svc.cluster.local:8082"
REALM = "krateo"
OIDC = "/realms/%s/protocol/openid-connect" % REALM
DOCUMENT = "/realms/%s/.well-known/openid-configuration" % REALM
CONFIGS = {"keycloak": ("krateo-portal", "https://portal.example.com/auth?kind=oidc"), "example-cli": ("example-cli", "http://127.0.0.1:8250/callback")}
STATE = "/tmp/state.json"
FAILS = 0

connect = socket.create_connection
socket.create_connection = lambda address, *a, **k: connect(PROXY if address[0] == HOST else address, *a, **k)
TLS = ssl.create_default_context(cafile="/public/ca.crt")
TLS.load_verify_locations("/private/ca.crt")
TLS.verify_flags &= ~ssl.VERIFY_X509_STRICT


def verdict(ok, text):
    global FAILS
    FAILS += not ok
    print("%s  %s" % ("PASS" if ok else "FAIL", text), flush=True)
    return ok


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def opener(*handlers):
    return urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=TLS), NoRedirect, *handlers)


def call(op, method, url, data=None, headers=None, timeout=30):
    """(status, headers, text); an HTTP status is never an exception."""
    if isinstance(data, dict):
        data = urllib.parse.urlencode(data).encode()
    try:
        r = op.open(urllib.request.Request(url, data=data, method=method, headers=headers or {}), timeout=timeout)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def parsed(text):
    try:
        return json.loads(text)
    except ValueError:
        return {}


def state():
    with open(STATE) as f:
        return json.load(f)


def b64(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def totp(seed):
    """A code of the next time step that was not used yet: Keycloak takes each only once."""
    last = "/tmp/totp"
    used = int(open(last).read()) if os.path.exists(last) else 0
    while int(time.time()) // 30 <= used:
        time.sleep(1)
    step = int(time.time()) // 30
    with open(last, "w") as f:
        f.write(str(step))
    h = hmac.new(seed.encode(), struct.pack(">Q", step), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000)


class Browser:
    def __init__(self, config="keycloak", timeout=30):
        self.client, self.redirect = CONFIGS[config]
        self.timeout = timeout
        self.op = opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def ask(self, user, **more):
        """Opens the sign-in page at the public address and answers its forms. Returns (code or "", the forms shown, the error Keycloak sent back)."""
        self.verifier = b64(os.urandom(32))
        q = {"client_id": self.client, "response_type": "code", "scope": "openid", "redirect_uri": self.redirect, "state": "st",
             "code_challenge": b64(hashlib.sha256(self.verifier.encode()).digest()), "code_challenge_method": "S256", **more}
        s, h, b = call(self.op, "GET", "%s%s/auth?%s" % (PUBLIC, OIDC, urllib.parse.urlencode(q)), timeout=self.timeout)
        forms = []
        for _ in range(8):
            if s in (302, 303):
                to = h.get("Location", "")
                if to.startswith(self.redirect.split("?")[0]):
                    back = urllib.parse.parse_qs(urllib.parse.urlsplit(to).query)
                    return back.get("code", [""])[0], forms, back.get("error", [""])[0]
                s, h, b = call(self.op, "GET", urllib.parse.urljoin(PUBLIC, to), timeout=self.timeout)
                continue
            form = re.search(r'<form[^>]*action="([^"]+)"', b)
            kind = next((k for k in ("otp", "password") if 'name="%s"' % k in b), None)
            if s != 200 or not form or not kind:
                raise RuntimeError("the sign-in page answered %d after the forms %s" % (s, forms))
            forms.append(kind)
            fields = {"otp": totp(state()["seed"])} if kind == "otp" else {"username": user, "password": state()["password"], "credentialId": ""}
            s, h, b = call(self.op, "POST", urllib.parse.urljoin(PUBLIC, html.unescape(form.group(1))), fields, timeout=self.timeout)
        raise RuntimeError("too many forms: %s" % forms)


def authn(method, path, config, code, verifier, bearer="", timeout=60):
    """authn's answer: (status, its cause when it refuses, the body)."""
    h = {"X-Auth-Code": code, "X-Code-Verifier": verifier}
    if bearer:
        h["Authorization"] = "Bearer " + bearer
    s, _, b = call(opener(), method, "%s%s?name=%s" % (AUTHN, path, config), b"" if method == "POST" else None, h, timeout)
    j = parsed(b)
    cause = "" if s == 200 else ((j.get("details") or {}).get("causes") or [{}])[0].get("reason") or j.get("reason") or "no cause"
    return s, cause, j


def claims(token):
    p = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))


def setup():
    admin = json.load(sys.stdin)
    op = opener()
    s, _, b = call(op, "POST", INSIDE + "/realms/master/protocol/openid-connect/token", {"grant_type": "client_credentials", "client_id": admin["id"], "client_secret": admin["secret"]})
    if not verdict(s == 200, "an administrator's token (HTTP %d)" % s):
        return
    auth = {"Authorization": "Bearer " + parsed(b)["access_token"], "Content-Type": "application/json"}
    st = {"password": b64(os.urandom(18)), "seed": base64.b32encode(os.urandom(15)).decode()[:20]}
    with open(STATE, "w") as f:
        json.dump(st, f)
    made = []
    for user in ("signin", "stepup", "loop", "out1", "out2", "out3"):
        cred = [{"type": "password", "value": st["password"], "temporary": False}]
        if user == "stepup":
            cred.append({"type": "otp", "userLabel": "app", "secretData": json.dumps({"value": st["seed"]}),
                         "credentialData": json.dumps({"subType": "totp", "digits": 6, "period": 30, "algorithm": "HmacSHA1", "counter": 0})})
        made.append(call(op, "POST", "%s/admin/realms/%s/users" % (INSIDE, REALM), json.dumps({
            "username": user, "enabled": True, "email": user + "@example.com", "emailVerified": True, "firstName": "Test", "lastName": user, "groups": ["/admins"], "credentials": cred}).encode(), auth)[0])
    verdict(made == [201] * 6, "six accounts in the group admins (HTTP %s)" % made)


def document(base):
    s, _, b = call(opener(), "GET", base + DOCUMENT)
    return parsed(b) if s == 200 else {}


def documents():
    d = document(INSIDE)
    got = {k: d.get(k, "") for k in ("issuer", "token_endpoint", "userinfo_endpoint", "jwks_uri", "authorization_endpoint", "end_session_endpoint")}
    for k, v in got.items():
        print("INFO  asked in the cluster: %s %s" % (k, v))
    verdict(got["issuer"] == PUBLIC + "/realms/" + REALM, "asked in the cluster, the issuer is the public one")
    verdict(all(got[k].startswith(INSIDE + "/") for k in ("token_endpoint", "userinfo_endpoint", "jwks_uri")), "asked in the cluster, the token, userinfo and key addresses are in-cluster ones")
    verdict(all(got[k].startswith(PUBLIC + "/") for k in ("authorization_endpoint", "end_session_endpoint")), "asked in the cluster, the sign-in page and the sign-out address are public")
    p = document(PUBLIC)
    other = sorted(k for k, v in p.items() if isinstance(v, str) and "://" in v and not v.startswith(PUBLIC + "/"))
    verdict(p.get("issuer") == got["issuer"] and p.get("token_endpoint", "").startswith(PUBLIC + "/") and not other, "asked through the public host, every address is public (others: %s)" % other)


def issuer():
    b = Browser()
    code, _, err = b.ask("signin")
    s, _, t = call(opener(), "POST", INSIDE + OIDC + "/token", {"grant_type": "authorization_code", "code": code, "redirect_uri": b.redirect, "client_id": b.client, "code_verifier": b.verifier})
    t = parsed(t)
    iss = sorted({claims(t[k])["iss"] for k in ("id_token", "access_token") if k in t})
    verdict(s == 200 and iss == [PUBLIC + "/realms/" + REALM], "tokens from the in-cluster token address carry the public issuer (HTTP %d %s %s)" % (s, iss, err))


def signin(config, want):
    b = Browser(config)
    code, forms, err = b.ask("signin")
    s, cause, j = authn("GET", "/oidc/login", config, code, b.verifier)
    got = "ok" if s == 200 and j.get("accessToken") else cause
    verdict(bool(code) and got == want, "sign-in through %s: %s (HTTP %d, want %s; forms %s %s)" % (config, got, s, want, forms, err))


def strategy():
    s, _, b = call(opener(), "GET", AUTHN + "/strategies")
    return next((x for x in (parsed(b) or []) if x.get("kind") == "oidc" and x.get("name") == "keycloak"), {}).get("extensions") or {}


def stepup():
    x = strategy()
    verdict(x.get("stepUpPath") == "/oidc/stepup" and str(x.get("stepUpAuthCodeURL")).startswith(PUBLIC + "/"), "authn offers the step-up, at the public sign-in page")
    verdict(str(x.get("endSessionURL")).startswith(PUBLIC + "/"), "authn gives the portal the public sign-out address")
    b = Browser()
    code, forms, _ = b.ask("stepup")
    s, cause, _ = authn("GET", "/oidc/login", "keycloak", code, b.verifier)
    verdict(s == 200 and forms == ["password"], "sign-in before the step-up (HTTP %d %s, forms %s)" % (s, cause, forms))
    code, forms, _ = b.ask("stepup", acr_values="gold", max_age="300")
    s, cause, j = authn("POST", "/oidc/stepup", "keycloak", code, b.verifier)
    verdict(s == 200 and forms == ["otp"] and "krateo:loa:2" in (j.get("groups") or []), "the step-up asks for the code only and is granted (HTTP %d %s, forms %s)" % (s, cause, forms))


def signout(want, user):
    b = Browser()
    code, _, _ = b.ask(user)
    s, cause, j = authn("GET", "/oidc/login", "keycloak", code, b.verifier)
    if not verdict(s == 200, "sign-in before the sign-out (HTTP %d %s)" % (s, cause)):
        return
    bearer = j["accessToken"]
    s = call(opener(), "POST", AUTHN + "/logout", b"", {"Authorization": "Bearer " + bearer})[0]
    verdict(s in (200, 204), "authn ends its own session (HTTP %d)" % s)
    code, forms, err = b.ask(user, prompt="none")
    t = time.time()
    s, cause, j = authn("POST", "/oidc/logout", "keycloak", code, b.verifier, bearer)
    took = time.time() - t
    verdict(s == 200 and j.get("provider") == want, "the sign-out at Keycloak: %s after %.1f s (HTTP %d, want %s %s)" % (j.get("provider") or cause, took, s, want, err))
    code, _, err = b.ask(user, prompt="none")
    print("INFO  Keycloak's session of that browser afterwards: %s" % ("still there" if code else "gone (%s)" % err))
    verdict(bool(code) == (want != "ended"), "and Keycloak's session is %s" % ("gone" if want == "ended" else "still there, so the portal sends people to Keycloak's own sign-out page"))


def unresolved():
    try:
        got = sorted({x[4][0] for x in socket.getaddrinfo(HOST, 443)})
    except socket.gaierror:
        got = []
    verdict(not got, "the public host has no address in the cluster, so authn cannot reach it (found: %s)" % got)


def serving():
    with TLS.wrap_socket(connect((INSIDE_HOST, 8443), timeout=10), server_hostname=INSIDE_HOST) as s:
        print(hashlib.sha256(s.getpeercert(binary_form=True)).hexdigest())


def loop(stop, log):
    while not os.path.exists(stop):
        start = time.time()
        try:
            b = Browser(timeout=5)
            code, _, err = b.ask("loop")
            s, cause, _ = authn("GET", "/oidc/login", "keycloak", code, b.verifier, timeout=15)
            what = "ok" if s == 200 else cause
        except Exception as e:
            what = "page:" + re.sub(r"\s+", "_", str(e))[:80]
        with open(log, "a") as f:
            f.write("%.1f %.1f %s\n" % (start, time.time(), what))
        time.sleep(1)


def away(log, since):
    rows = [(float(a), float(b), w) for a, b, w in (line.split(" ", 2) for line in open(log).read().splitlines())]
    before = [r for r in rows if r[1] < float(since)]
    bad = [r for r in rows if r[2] != "ok"]
    verdict(len(before) >= 5 and all(r[2] == "ok" for r in before), "before the renewal every sign-in worked (%d)" % len(before))
    if not bad:
        print("INFO  %d sign-ins, none failed" % len(rows))
    else:
        after = [r for r in rows if r[0] > bad[-1][0]]
        good = [r for r in rows if r[2] == "ok" and r[1] <= bad[0][0]]
        print("INFO  sign-in was away for %.0f s: last one that worked %.0f s, first that failed %.0f s, first that worked again %s after the renewal began; %d of %d failed" % (
            (after[0][1] if after else rows[-1][1]) - bad[0][0], good[-1][1] - float(since) if good else -1, bad[0][0] - float(since),
            "%.0f s" % (after[0][1] - float(since)) if after else "NEVER", len(bad), len(rows)))
        for w in sorted({r[2] for r in bad}):
            print("INFO  %d times: %s" % (sum(r[2] == w for r in bad), w))
    verdict(len(rows) >= 5 and all(r[2] == "ok" for r in rows[-5:]), "the last five sign-ins worked")


if __name__ == "__main__":
    try:
        {f.__name__: f for f in (setup, documents, issuer, signin, stepup, signout, unresolved, serving, loop, away)}[sys.argv[1]](*sys.argv[2:])
    except Exception as e:
        verdict(False, "%s: %s: %s" % (" ".join(sys.argv[1:]), type(e).__name__, str(e)[:300]))
    sys.exit(1 if FAILS else 0)
