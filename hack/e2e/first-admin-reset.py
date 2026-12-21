#!/usr/bin/env python3
"""The first administrator's way in: "Forgot password?" on the realm's sign-in page, the emailed link, a new password. No Admin API call.

Environment: LOCAL (Keycloak through a port-forward), PUBLIC (Keycloak's public URL, rewritten to LOCAL), REALM, CLIENT, REDIRECT, MAIL (mail sink
HTTP API), RESET_USER, RESET_EMAIL, PWFILE (receives the new password, mode 0600). Prints only KEY=value lines; never the link, its token or a password:
  link_on_login_page=yes|no   the sign-in page offers a reset-credentials link
  mails=N                     mails for RESET_EMAIL in the sink (waits for the first, then for a possible second)
  link_found=yes|no           the mail holds a link; link_host=HOST is its host only
  password_form=yes|no        following the link reached a form for a new password, which was submitted
"""
import base64
import hashlib
import html
import http.cookiejar
import json
import os
import re
import stat
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

E = os.environ
LOCAL, PUBLIC, REALM, CLIENT, REDIRECT, MAIL = (E[k].rstrip("/") for k in ("LOCAL", "PUBLIC", "REALM", "CLIENT", "REDIRECT", "MAIL"))
USER, EMAIL, PWFILE = E["RESET_USER"], E["RESET_EMAIL"], E["PWFILE"]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def opener():
    jar = http.cookiejar.CookieJar(http.cookiejar.DefaultCookiePolicy(secure_protocols=("http", "https")))
    return urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)


def call(op, method, url, data=None):
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/x-www-form-urlencoded"} if data else {})
    try:
        r = op.open(req, timeout=60)
        return r.status, r.headers, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


def to_local(u):
    u = html.unescape(u)
    return LOCAL + u if u.startswith("/") else (LOCAL + u[len(PUBLIC):] if u.startswith(PUBLIC) else u)


def form_of(body):
    m = re.search(r'<form[^>]*action="([^"]+)"', body)
    if not m:
        return None, {}
    fields = {}
    for tag in re.findall(r"<input[^>]*>", body):
        n = re.search(r'name="([^"]*)"', tag)
        if n:
            v = re.search(r'value="([^"]*)"', tag)
            fields[n.group(1)] = html.unescape(v.group(1)) if v else ""
    return html.unescape(m.group(1)), fields


def mails():
    j = json.loads(call(urllib.request.build_opener(), "GET", MAIL + "/api/v1/messages")[2] or "{}")
    return [m for m in (j.get("messages") or []) if any(t.get("Address") == EMAIL for t in m.get("To") or [])]


# 1. the sign-in page of the realm's portal client offers "Forgot password?"
verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
q = {"client_id": CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": REDIRECT, "state": "st", "code_challenge": challenge, "code_challenge_method": "S256"}
op = opener()
s, _, b = call(op, "GET", "%s/realms/%s/protocol/openid-connect/auth?%s" % (LOCAL, REALM, urllib.parse.urlencode(q)))
link = re.search(r'<a[^>]*href="([^"]*reset-credentials[^"]*)"', b)
print("link_on_login_page=%s" % ("yes" if s == 200 and link else "no"))
if not link:
    sys.exit(0)

# 2. ask for the reset for the user
s, _, b = call(op, "GET", to_local(link.group(1)))
action, fields = form_of(b)
if s != 200 or "username" not in fields:
    print("reset_form=no")
    sys.exit(0)
fields["username"] = USER
s, _, b = call(op, "POST", to_local(action), urllib.parse.urlencode(fields).encode())
print("reset_post_http=%d" % s)

# 3. the mail: wait for the first, then give a possible second one time to arrive
sent = []
for _ in range(45):
    sent = mails()
    if sent:
        break
    time.sleep(2)
time.sleep(10)
sent = mails()
print("mails=%d" % len(sent))
if not sent:
    sys.exit(0)
msg = json.loads(call(urllib.request.build_opener(), "GET", MAIL + "/api/v1/message/" + sent[0]["ID"])[2])
found = [html.unescape(x) for x in re.findall(r'href="([^"]*(?:action-token|reset-credentials)[^"]*)"', msg.get("HTML") or "")] \
    or re.findall(r"https?://\S*(?:action-token|reset-credentials)\S*", msg.get("Text") or "")
print("link_found=%s" % ("yes" if found else "no"))
if not found:
    sys.exit(0)
print("link_host=%s" % urllib.parse.urlsplit(found[0]).netloc)

# 4. follow the link in a fresh browser (the user's mail client), set the new password
newpw = base64.b32encode(os.urandom(15)).decode().lower() + "A1"
op2 = opener()
s, h, b = call(op2, "GET", to_local(found[0]))
done = False
landing = "none"
action, fields = None, {}
for _ in range(10):
    if s in (302, 303):
        if h.get("Location", "").startswith(REDIRECT):  # signed in by the reset: the portal's callback, nothing to follow
            landing = "redirect to the client callback (signed in)"
            break
        s, h, b = call(op2, "GET", to_local(h.get("Location", "")))
        continue
    action, fields = form_of(b)
    if "password-new" in fields:
        fields.update({"password-new": newpw, "password-confirm": newpw})
        fd = os.open(PWFILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, stat.S_IRUSR | stat.S_IWUSR)
        with os.fdopen(fd, "w") as f:
            f.write(newpw)
        s, h, b = call(op2, "POST", to_local(action), urllib.parse.urlencode(fields).encode())
        done = True
        continue
    if action:  # a confirmation page ("click to continue"): submit it as is
        s, h, b = call(op2, "POST", to_local(action), urllib.parse.urlencode(fields).encode())
        continue
    anchors = [html.unescape(x) for x in re.findall(r'<a[^>]*href="([^"]*)"', b) if "action-token" in x or "required-action" in x or "login-actions" in x]
    if anchors:
        s, h, b = call(op2, "GET", to_local(anchors[0]))
        continue
    break
if landing == "none":  # the last page the user sees: its path and the names of its form fields (never values)
    landing = "page %s, form fields %s" % (urllib.parse.urlsplit(action or "").path or "-", sorted(fields))
print("after_password=%s (HTTP %s)" % (landing, s))
print("password_form=%s" % ("yes" if done else "no"))
