#!/usr/bin/env python3
"""Scenarios of hack/e2e/existing-accounts.sh: a person who signs in through an identity provider for the first time, and a name or an address that
belongs to an existing account here. Two realms of one Keycloak: "upstream" (the provider; a test fixture) and "down" (the realm under test, made by THIS
chart). The browser's exchange is played with an HTTP client and one cookie jar per browser (every page is parsed, every form is submitted as the page
asks), mails are read from a sink. No JavaScript is run: the pages that a script would submit by itself are submitted here.

    existing-accounts.py upstream-setup     the upstream realm: groups, the OIDC clients, the SAML client (secrets are written to files in STATE)
    existing-accounts.py await ARM          wait until Keycloak holds the providers of arm ARM (K, F, R, KF = K's flow with F's trustEmail ...) as declared
    existing-accounts.py rows ARM [a b ...] the rows of arm ARM (default: all)
    existing-accounts.py g-switched         people linked before a switch still get in; what Keycloak holds
    existing-accounts.py g-back             the same after the way back
    existing-accounts.py g-window           sign-ins while the provider's flow is being switched (printed as facts)
    existing-accounts.py gone               after the release is uninstalled: no provider and no first sign-in flow of the chart is left

Arms (both providers OIDC and SAML, plus an OIDC one that sends names and addresses with capital letters):
    K  Keycloak's own "first broker login", trustEmail true          F  the same with trustEmail false
    R  existingAccounts: refuse, trustEmail false, provider syncMode IMPORT, group mappers FORCE, accountLinking.selfService false
    P  R plus a user name mapper that gives each person the name "<alias>-<name at the provider>" (IMPORT)
Rows of K and F print FACT lines (they decide a recommendation); rows of R print PASS or FAIL, the exit status is the number of FAIL lines.
Prints no password, code, link or token. Names and addresses are made up (example.com).
"""
import base64, hashlib, hmac, html as htmllib, html.parser, json, os, re, secrets, struct, sys, time
import urllib.error, urllib.parse, urllib.request

E = os.environ
# Two ways to run it. (1) hack/e2e/existing-accounts.sh: a kind cluster where Keycloak is reached through a port-forward (LOCAL) and its public address (PUBLIC)
# differs from it; the upstream realm is served at UPSTREAM_URL. (2) hack/e2e/existing-accounts-cases.sh against a platform that exists: KC_URL, UP_URL (https),
# CA_FILE, no LOCAL: addresses are used as they are. See that script's header for what it assumes.
KC_URL = E.get("KC_URL", "").rstrip("/")
LOCAL = (E.get("LOCAL") or KC_URL).rstrip("/")
PUBLIC = (E.get("PUBLIC") or KC_URL).rstrip("/")
UPSTREAM_URL = (E.get("UPSTREAM_URL") or E.get("UP_URL", "")).rstrip("/")
MAPPED = bool(E.get("LOCAL"))                       # addresses of PUBLIC and UPSTREAM_URL are rewritten to LOCAL only where a port-forward is in front
MAIL = E.get("MAIL", "").rstrip("/")                # a mail sink; without it the rows that read mails say so and skip them
STATE = E.get("STATE") or os.path.join(os.environ.get("TMPDIR", "/tmp"), "existing-accounts-state")
os.makedirs(STATE, mode=0o700, exist_ok=True)
CALLBACK = E.get("CALLBACK", "http://127.0.0.1:65500/callback")
REALM, UP, CLIENT = E.get("REALM", "down"), E.get("UP_REALM", "upstream"), E.get("CLIENT", "downstream-app")
ADMIN_URL = (E.get("ADMIN_URL") or LOCAL).rstrip("/")            # where the admin API of REALM is reached
UP_ADMIN_URL = (E.get("UP_ADMIN_URL") or ADMIN_URL).rstrip("/")  # and that of the outside provider's realm
ADMIN_REALM = E.get("ADMIN_REALM", "master")                     # the realm of the admin client (client credentials, read from BOOT_ID_FILE and BOOT_SECRET_FILE)
GROUP_A, UP_GROUP_A = E.get("GROUP_A", "alpha"), E.get("UP_GROUP_A", "team-a")  # the group the outside group UP_GROUP_A maps to here
import ssl
CTX = ssl.create_default_context(cafile=E["CA_FILE"]) if E.get("CA_FILE") else None


def urlopen(req, data=None, timeout=30):
    return urllib.request.build_opener(urllib.request.HTTPSHandler(context=CTX)).open(req, data, timeout)
FLOW = "first-sign-in-new-account"
REQUIRED_PAIR = [("idp-create-user-if-unique", "REQUIRED")]
PROVIDERS = [tuple(x.split(":")) for x in E["PROVIDERS"].split(",")] if E.get("PROVIDERS") else [("up-oidc", "oidc"), ("up-saml", "saml"), ("up-caps", "caps")]
ARMS = {"K0": dict(trust=True, sync="FORCE", refuse=False), "K": dict(trust=True, sync="FORCE", refuse=False), "F": dict(trust=False, sync="FORCE", refuse=False), "R": dict(trust=False, sync="IMPORT", refuse=True),
        "P": dict(trust=False, sync="IMPORT", refuse=True, prefix=True)}
ACCOUNT = PUBLIC + "/realms/%s/account" % REALM
LADDER = E.get("LADDER", "1") == "1"
KCV = tuple(int(x) for x in re.findall(r"\d+", E.get("KCVER", "99.0.0"))[:3])   # the server version, e.g. 26.8.3
OLD = KCV < (26, 8)   # Keycloak before 26.8 does not compare a user name with an address (rows d)
FAILS = 0
PW = {}          # upstream and downstream passwords by username: kept in memory only
VERIFIER = secrets.token_hex(32)
CHALLENGE = base64.urlsafe_b64encode(hashlib.sha256(VERIFIER.encode()).digest()).rstrip(b"=").decode()
MAIL_SEEN_BY_CONTROL = {"ok": False}


CHECKS = {}          # (row, provider alias) -> how many PASS, FAIL and FACT lines the row printed for that provider
CURRENT = [None]     # the (row, alias) being run


def count_check():
    if CURRENT[0] is not None:
        CHECKS[CURRENT[0]] = CHECKS.get(CURRENT[0], 0) + 1


def say(line):
    print(line, flush=True)


def passfail(arm, label, ok):
    """R rows decide; K and F rows only print what they saw"""
    global FAILS
    count_check()
    if arm in ("R", "P"):
        say(("PASS  " if ok else "FAIL  ") + label)
        if not ok:
            FAILS += 1
    else:
        say("FACT  %s: %s" % (label, "yes" if ok else "no"))


def fact(label, value=""):
    count_check()
    say("FACT  %s%s" % (label, (": " + str(value)) if value != "" else ""))


# ---- admin API -------------------------------------------------------------------------------------------------------------------
_tok = {}


def token(base=None):
    base = base or ADMIN_URL
    t = _tok.setdefault(base, [0.0, ""])
    if time.time() - t[0] > 40:
        d = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": open(E["BOOT_ID_FILE"]).read().strip(),
                                    "client_secret": open(E["BOOT_SECRET_FILE"]).read().strip()}).encode()
        t[1] = json.load(urlopen(base + "/realms/%s/protocol/openid-connect/token" % ADMIN_REALM, d, timeout=30))["access_token"]
        t[0] = time.time()
    return t[1]


def api(method, path, body=None, ok=(200, 201, 204), realm=None):
    realm = REALM if realm is None else realm
    base = UP_ADMIN_URL if realm == UP and UP_ADMIN_URL != ADMIN_URL else ADMIN_URL
    url = base + "/admin/realms" + ("/" + realm if realm != "" else "") + path
    req = urllib.request.Request(url, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + token(base), "Content-Type": "application/json"})
    try:
        r = urlopen(req, timeout=60)
        code, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, raw = e.code, e.read()
    if code not in ok:
        raise RuntimeError("%s %s -> %s %s" % (method, path.split("?")[0], code, raw[:160]))
    return json.loads(raw) if raw else None


def uid(realm, username):
    r = api("GET", "/users?username=%s&exact=true" % urllib.parse.quote(username), realm=realm)
    return r[0]["id"] if r else None


def users_by_email(realm, email):
    return [u["username"] for u in api("GET", "/users?email=%s&exact=true" % urllib.parse.quote(email), realm=realm)]


def user_count(realm):
    return api("GET", "/users/count", realm=realm)


def snapshot(realm, username):
    """what the admin API holds about one account: name, first and last name, address, whether it is confirmed, federated identities (provider aliases),
    groups, required actions, credential types"""
    i = uid(realm, username)
    if not i:
        return None
    u = api("GET", "/users/" + i, realm=realm)
    return {"username": u.get("username"), "email": u.get("email"), "firstName": u.get("firstName"), "lastName": u.get("lastName"),
            "emailVerified": u.get("emailVerified"), "enabled": u.get("enabled"),
            "links": sorted(f["identityProvider"] for f in api("GET", "/users/%s/federated-identity" % i, realm=realm)),
            "groups": sorted(g["path"] for g in api("GET", "/users/%s/groups" % i, realm=realm)),
            "requiredActions": sorted(u.get("requiredActions") or []),
            "credentials": sorted(c["type"] for c in api("GET", "/users/%s/credentials" % i, realm=realm))}


def show(label, snap):
    say("STATE %s %s" % (label, json.dumps(snap, sort_keys=True) if snap is not None else "no account"))


def sessions(realm, username):
    return len(api("GET", "/users/%s/sessions" % uid(realm, username), realm=realm))


# ---- mail sink -------------------------------------------------------------------------------------------------------------------
def mails_for(addr):
    if not MAIL:
        return []
    j = json.loads(urlopen(MAIL + "/api/v1/messages?limit=500", timeout=30).read() or b"{}")
    return [m for m in (j.get("messages") or []) if any((t.get("Address") or "").lower() == addr.lower() for t in m.get("To") or [])]


def mail_link(addr, before, wait=90):
    """the link of the first mail to addr after the first `before` ones: (link or None, number of mails, subject)"""
    for _ in range(wait):
        got = mails_for(addr)
        if len(got) > before:
            break
        time.sleep(1)
    got = mails_for(addr)
    if len(got) <= before:
        return None, len(got), ""
    got.sort(key=lambda m: m.get("Created", ""))
    m = got[before]
    msg = json.loads(urlopen(MAIL + "/api/v1/message/" + m["ID"], timeout=30).read())
    text = (msg.get("Text") or "") + " " + (msg.get("HTML") or "")
    links = re.findall(r"https?://[^\s\"'<>]+action-token[^\s\"'<>]*", text)
    return (htmllib.unescape(links[0]) if links else None), len(got), msg.get("Subject", "")


# ---- a browser: one cookie jar -----------------------------------------------------------------------------------------------------
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(NoRedirect, urllib.request.HTTPSHandler(context=CTX))


def to_local(u):
    for base in ((PUBLIC, UPSTREAM_URL) if MAPPED else ()):
        if u.startswith(base):
            return LOCAL + u[len(base):]
    return u


class Browser:
    def __init__(self):
        self.jar = {}

    def cookie_header(self, path):
        return "; ".join("%s=%s" % (n, v) for (n, p), v in self.jar.items() if path.startswith(p))

    def request(self, method, url, body=None):
        url = to_local(url)
        path = urllib.parse.urlsplit(url).path
        h = {"Cookie": self.cookie_header(path)}
        data = None
        if body is not None:
            data = urllib.parse.urlencode(body).encode()
            h["Content-Type"] = "application/x-www-form-urlencoded"
        try:
            r = OPENER.open(urllib.request.Request(url, method=method, data=data, headers=h), timeout=60)
        except urllib.error.HTTPError as e:
            r = e
        for sc in r.headers.get_all("Set-Cookie") or []:
            first, *attrs = [x.strip() for x in sc.split(";")]
            n, _, v = first.partition("=")
            ap = {a.split("=")[0].lower(): (a.partition("=")[2]) for a in attrs}
            p = ap.get("path", "/")
            if v == "" or ap.get("max-age") == "0" or "1970" in ap.get("expires", ""):
                self.jar.pop((n, p), None)
            else:
                self.jar[(n, p)] = v
        return r.status if hasattr(r, "status") else r.code, r.headers, r.read().decode("utf-8", "replace"), url


class Page(html.parser.HTMLParser):
    def __init__(self, text, url):
        super().__init__(convert_charrefs=True)
        self.url, self.raw = url, text
        self.forms, self.links, self.chunks, self.title = [], [], [], ""
        self._skip, self._cur, self._a, self._title_depth = 0, None, None, 0
        self.feed(text)
        self.text = re.sub(r"\s+", " ", " ".join(self.chunks)).strip()

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag in ("script", "style"):
            self._skip += 1
        if tag == "form":
            self._cur = {"action": urllib.parse.urljoin(self.url, a.get("action", "")), "method": (a.get("method") or "get").lower(), "inputs": [], "buttons": []}
            self.forms.append(self._cur)
        elif tag == "input" and self._cur is not None and a.get("name"):
            t = (a.get("type") or "text").lower()
            if t in ("submit", "button"):
                self._cur["buttons"].append((a["name"], a.get("value") or ""))
            else:
                self._cur["inputs"].append((a["name"], a.get("value") or "", t, "checked" in a))
        elif tag == "button" and self._cur is not None and a.get("name"):
            self._cur["buttons"].append((a["name"], a.get("value") or ""))
        elif tag == "a" and a.get("href"):
            self._a = [urllib.parse.urljoin(self.url, a["href"]), ""]
        if a.get("id") == "kc-page-title" or tag == "h1":
            self._title_depth = 1

    def handle_endtag(self, tag):
        if tag in ("script", "style") and self._skip:
            self._skip -= 1
        if tag == "form":
            self._cur = None
        if tag == "a" and self._a:
            self.links.append(tuple(self._a))
            self._a = None
        if tag in ("h1", "h2") and self._title_depth:
            self._title_depth = 0

    def handle_data(self, data):
        if self._skip or not data.strip():
            return
        self.chunks.append(data.strip())
        if self._title_depth and len(self.title) < 120:
            self.title += (" " if self.title else "") + data.strip()
        if self._a:
            self._a[1] += data.strip() + " "

    def names(self):
        return {n for f in self.forms for n, _, _, _ in f["inputs"]}

    def button(self, name, value=None):
        for f in self.forms:
            for n, v in f["buttons"]:
                if n == name and (value is None or v == value):
                    return f
        return None

    def kind(self):
        n, low = self.names(), self.text.lower()
        for f in self.forms:
            names = {x[0] for x in f["inputs"]}
            if {"username", "password"} <= names:
                return "login-upstream" if "/realms/%s/" % UP in f["action"] else "login-down"
        if n & {"SAMLResponse", "SAMLRequest"}:
            return "autosubmit"
        if "totpSecret" in n or "kc-totp-secret-key" in self.raw:
            return "totp-setup"
        if "otp" in n:
            return "otp-form"
        if self.button("submitAction"):
            return "confirm-link"
        if {"firstName", "lastName"} & n and ("email" in n or "firstName" in n):
            return "update-profile"
        if 'id="kc-error-message"' in self.raw or "we are sorry" in low or "something went wrong" in low:
            return "error"
        if "has been sent" in low and ("link" in low or "existing account" in low) and "verify your email" not in low:
            return "link-email-sent"
        if "verify your email" in low or "email verification" in low:
            return "verify-email"
        return "page"

    def brief(self):
        t = self.text
        if self.title and t.startswith(self.title):
            t = t[len(self.title):].strip()
        return ("%s | %s" % (self.title, t))[:600]  # long enough for a whole page: a text cut in the middle depends on the length of the names in it


def fields_of(form, extra=None, button=None):
    body = {}
    for n, v, t, chk in form["inputs"]:
        if t in ("checkbox", "radio") and not chk:
            continue
        body[n] = v
    if button:
        body[button[0]] = button[1]
    body.update(extra or {})
    return body


PAGES, _pn = E.get("PAGES", ""), [0]


class Result:
    def __init__(self, kind, page=None, url="", code=None, trace=None):
        self.kind, self.page, self.url, self.code, self.trace = kind, page, url, code, trace or []
        if page is not None and PAGES:  # the page a person is left on, kept for the run's artifacts (made-up people, a throw-away Keycloak)
            _pn[0] += 1
            os.makedirs(PAGES, exist_ok=True)
            open(os.path.join(PAGES, "%04d-%s.html" % (_pn[0], kind)), "w").write(page.raw)

    def brief(self):
        return "%s [%s]" % (self.kind, self.page.brief() if self.page else "")


def drive(br, url, creds=None, method="GET", body=None, hops=40):
    """follow redirects and fill the provider's own login form (once) and its automatic forms, until a page that a person has to act on, or the callback"""
    logins, trace = 0, []
    for _ in range(hops):
        code, hdr, text, url = br.request(method, url, body)
        if 300 <= code < 400:
            loc = urllib.parse.urljoin(url, hdr.get("Location", ""))
            if loc.startswith(ACCOUNT):
                m = re.search(r"[?&]code=([^&]*)", loc)
                return Result("account-return", url=loc, code=m.group(1) if m else None, trace=trace)
            if loc.startswith(CALLBACK):
                m = re.search(r"[?&]code=([^&]*)", loc)
                return Result("callback" if m else "callback-error", url=url, code=m.group(1) if m else None, trace=trace)
            url, method, body = loc, "GET", None
            continue
        page = Page(text, url)
        if code != 200:
            return Result("error" if page.kind() == "error" else "http-%d" % code, page, url, code=code, trace=trace)
        k = page.kind()
        trace.append(k)
        if k == "error":
            return Result(k, page, url, code=code, trace=trace)
        if k == "login-upstream":
            logins += 1
            if creds is None or logins >= 2:
                return Result("login-refused" if logins >= 2 else k, page, url, trace=trace)
            f = [f for f in page.forms if {"username", "password"} <= {x[0] for x in f["inputs"]}][0]
            url, method, body = f["action"], "POST", fields_of(f, {"username": creds[0], "password": creds[1]})
        elif k == "autosubmit":
            f = page.forms[0]
            url, method, body = f["action"], "POST", fields_of(f)
        else:
            return Result(k, page, url, trace=trace)
    return Result("stuck", url=url, trace=trace)


def start(alias, acr=None, account=False, kc_action=None):
    """the sign-in request of the application (CLIENT) or, with account, of the account page; alias None: the realm's own login"""
    q = {"client_id": "account-console" if account else CLIENT, "response_type": "code", "scope": "openid", "redirect_uri": (ACCOUNT + "/") if account else CALLBACK,
         "code_challenge": CHALLENGE, "code_challenge_method": "S256"}
    if alias:
        q["kc_idp_hint"] = alias
    if kc_action:
        q["kc_action"] = kc_action
    if acr:
        q["acr_values"] = acr
    return "%s/realms/%s/protocol/openid-connect/auth?%s" % (LOCAL, REALM, urllib.parse.urlencode(q))


def submit(br, res, button=None, extra=None, form=0):
    f = res.page.forms[form]
    return drive(br, f["action"], None, "POST", fields_of(f, extra, button))


def follow_mail(br, link, creds=None, hops=6):
    """the person's mail client opens the link in browser br; pages that only ask to go on are gone on (a link or a form without fields)"""
    res = drive(br, link, creds)
    for _ in range(hops):
        if res.kind in ("callback", "error", "login-down", "login-refused") or not res.page:
            break
        go = [l for l in res.page.links if re.search(r"click here|proceed|continue|back to", l[1], re.I)]
        if res.kind == "page" and go:
            res = drive(br, go[0][0], creds)
        elif res.kind == "page" and res.page.forms and not [x for x in res.page.forms[0]["inputs"] if x[2] not in ("hidden",)]:
            res = submit(br, res)
        else:
            break
    return res


# ---- people ------------------------------------------------------------------------------------------------------------------
PWFILE = os.path.join(STATE, "pw.json")      # kept in a private directory, never printed; the same file lets a later command sign the same people in again
LINKFILE = os.path.join(STATE, "linked.json")


def load_state():
    if os.path.exists(PWFILE):
        PW.update(json.load(open(PWFILE)))


def save_pw():
    json.dump(PW, open(PWFILE, "w"))
    os.chmod(PWFILE, 0o600)


def remember_linked(alias, up_name, down_name=None):
    """a person who is linked here: the provider, the name they sign in with at the provider, the account's name here"""
    cur = [t for t in (json.load(open(LINKFILE)) if os.path.exists(LINKFILE) else []) if not (t[0] == alias and t[2] == (down_name or up_name))]
    cur.append([alias, up_name, down_name or up_name])
    json.dump(cur, open(LINKFILE, "w"))


def up_group(name):
    return api("GET", "/group-by-path/" + name, realm=UP)["id"]


def up_user(username, email, first="First", last="Last", groups=(), attrs=None):
    body = {"username": username, "email": email, "firstName": first, "lastName": last, "enabled": True, "emailVerified": True}
    # the provider that writes names with capitals reads them from these attributes (the others ignore them)
    a = dict(caps_username=username, caps_email=email, caps_first=first, caps_last=last)
    a.update(attrs or {})
    body["attributes"] = {k: [v] for k, v in a.items() if v}
    api("POST", "/users", body, realm=UP)
    i = uid(UP, username)
    PW[username] = secrets.token_hex(12)
    save_pw()
    api("PUT", "/users/%s/reset-password" % i, {"type": "password", "temporary": False, "value": PW[username]}, realm=UP)
    for g in groups:
        api("PUT", "/users/%s/groups/%s" % (i, up_group(g)), realm=UP)
    return i


def down_user(username, email, first="Existing", last="Account", otp_secret=None):
    body = {"username": username, "email": email, "firstName": first, "lastName": last, "enabled": True, "emailVerified": True}
    if otp_secret:
        body["credentials"] = [{"type": "otp", "userLabel": "device", "secretData": json.dumps({"value": otp_secret}),
                                "credentialData": json.dumps({"subType": "totp", "digits": 6, "period": 30, "algorithm": "HmacSHA1", "counter": 0})}]
    api("POST", "/users", body)
    return uid(REALM, username)


def totp(raw, t=None):
    c = int((t or time.time()) // 30)
    h = hmac.new(raw.encode(), struct.pack(">Q", c), hashlib.sha1).digest()
    o = h[-1] & 15
    return "%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7FFFFFFF) % 10 ** 6)


def first_signin(alias, up_name, acr=None):
    """one sign-in through the provider in a new browser (a person who has never been here, or one who comes back): (browser, result)"""
    br = Browser()
    return br, drive(br, start(alias, acr), (up_name, PW[up_name]))


def through_mail(br, res, addr, up_name, before=0):
    """a verify-email page: the person's mail is read and its link opened in the same browser. `before` is how many mails the address had before the sign-in
    (0 for an address that only this person has). Returns (result after the link, mails that arrived)"""
    link, n, _ = mail_link(addr, before)
    if not link:
        return Result("no-mail"), n - before
    return follow_mail(br, link, (up_name, PW[up_name])), n - before


ERROR_TYPES = []


def events_held(wait=180):
    """the event types the suite needs (EVENT_TYPES, comma separated; the refusal type when unset) and those of them Keycloak does not hold, polled for up to WAIT seconds"""
    want = [t for t in E.get("EVENT_TYPES", "IDENTITY_PROVIDER_FIRST_LOGIN_ERROR").split(",") if t]
    missing = want
    for _ in range(max(1, wait // 5)):
        cfg = api("GET", "/events/config")
        held = set(cfg.get("enabledEventTypes") or [])
        missing = [t for t in want if t not in held] if cfg.get("eventsEnabled") else want
        if not missing:
            break
        time.sleep(5)
    return want, missing


def events_on():
    """the types the suite reads are declared in the release's values (realm.events.types) and Keycloak holds them; nothing is written here, the realm controller owns the setting"""
    global FAILS
    req = urllib.request.Request(ADMIN_URL + "/admin/serverinfo", headers={"Authorization": "Bearer " + token(ADMIN_URL)})
    info = json.load(urlopen(req, timeout=30))
    types = (info.get("enums") or {}).get("eventType") or []
    ERROR_TYPES[:] = [t for t in types if t.endswith("_ERROR")]
    want, missing = events_held()
    if missing:
        say("FAIL  the event types the suite needs are not all held by Keycloak (needed %d, missing %s)" % (len(want), missing))
        FAILS += 1


def events_stay():
    """after more passes of the realm controller the types are still held (the controller does not put another list back)"""
    want, missing = events_held(wait=0)
    passfail("R", "the event types declared in the release's values are held (%d declared, missing %s)" % (len(want), missing), not missing)


def saved_events(query="", page=1000):
    """every saved event, page by page: one answer holds at most a page, and a run with many sign-ins saves more than that. An event that moves
    to the next page while the pages are read (a new one was saved) is counted once, by its id"""
    out, first = {}, 0
    while True:
        got = api("GET", "/events?first=%d&max=%d%s" % (first, page, query))
        for i, e in enumerate(got):
            out[e.get("id") or (first + i)] = e
        if len(got) < page:
            return list(out.values())
        first += page


def error_events():
    return saved_events("".join("&type=" + t for t in ERROR_TYPES))   # the types are known once the settings of the realm were read


def refusal_events():
    """how many saved events say that a first sign-in met an existing account (the error federated_identity_account_exists), and how many events there are"""
    return len([e for e in error_events() if e.get("error") == "federated_identity_account_exists"]), len(saved_events())


def event_kinds():
    ev = error_events()
    out = {}
    for e in ev:
        k = (e.get("type"), e.get("error"))
        out[k] = out.get(k, 0) + 1
    return out


def down_group(path):
    return api("GET", "/group-by-path/" + path.strip("/"))["id"]


class Ctx:
    def __init__(self, arm, alias, kind):
        self.arm, self.alias, self.kind = arm, alias, kind
        self.tag = "%s-%s%s" % (arm.lower(), {"oidc": "o", "saml": "s", "caps": "c"}[kind], E.get("NAME_SUFFIX", ""))   # NAME_SUFFIX: a second pass in the same realm makes other people
        self.label = "[%s/%s]" % (arm, kind)
        self.dec = arm in ("R", "P")                  # the arms whose rows decide (PASS or FAIL)
        self.prefix = bool(ARMS[arm].get("prefix"))   # the person's name here is "<alias>-<name at the provider>"

    def dn(self, up_name):
        """the name of the person's account here, from the name at the provider"""
        return (self.alias + "-" + up_name).lower() if self.prefix else up_name

    def n(self, s):
        return "%s-%s" % (self.tag, s)

    def mail(self, name):
        return "%s@example.com" % name

    def settle(self, br, res, addr, up_name):
        """a person who is asked to confirm the address does so by the mailed link; returns the result of getting in"""
        if res.kind == "verify-email":
            res, _ = through_mail(br, res, addr, up_name)
        return res


# ---- rows ----------------------------------------------------------------------------------------------------------------------
def row_a(c):
    """a new outside person gets a new account in the mapped group; with trustEmail false the address is confirmed by mail, once"""
    name = c.n("a-new")
    em = c.mail(name)
    up_user(name, em, "Newcomer", "Person", groups=[UP_GROUP_A])
    n_before, mails_before = user_count(REALM), len(mails_for(em))
    show("%s a before: %s" % (c.label, name), snapshot(REALM, c.dn(name)))
    br, res = first_signin(c.alias, name)
    fact("%s a: the first sign-in of a new person ends at" % c.label, res.brief())
    show("%s a after the first page: %s" % (c.label, name), snapshot(REALM, c.dn(name)))
    mails1 = len(mails_for(em)) - mails_before
    res2, snap2 = res, snapshot(REALM, c.dn(name))
    if res.kind == "verify-email":
        res2, _ = through_mail(br, res, em, name)
        snap2 = snapshot(REALM, c.dn(name))
        fact("%s a: after the mailed link" % c.label, res2.brief())
        show("%s a after the mailed link: %s" % (c.label, name), snap2)
    if ARMS[c.arm]["trust"] is False:
        passfail(c.arm, "%s a: a new person is asked to confirm the address by mail, and one mail is sent (mails: %d)" % (c.label, mails1), res.kind == "verify-email" and mails1 == 1)
    else:
        passfail(c.arm, "%s a: a new person gets in at once (trustEmail true)" % c.label, res.kind == "callback")
    passfail(c.arm, "%s a: the person gets in (callback)" % c.label, res2.kind == "callback")
    passfail(c.arm, "%s a: a new account with this name and address, linked to this provider only" % c.label,
             bool(snap2) and snap2["links"] == [c.alias] and snap2["username"] == c.dn(name) and snap2["email"] == em)
    passfail(c.arm, "%s a: the new account is in the mapped group" % c.label, bool(snap2) and snap2["groups"] == ["/" + GROUP_A])
    passfail(c.arm, "%s a: the address is confirmed afterwards" % c.label, bool(snap2) and snap2["emailVerified"] is True)
    if snap2 and snap2["links"]:
        remember_linked(c.alias, name, c.dn(name))
    # controls: the queries the other rows rely on see what exists
    n_after = user_count(REALM)
    passfail(c.arm, "%s a control: the count of accounts rose by one (%d to %d)" % (c.label, n_before, n_after), n_after == n_before + 1)
    passfail(c.arm, "%s a control: the query by address sees the new account" % c.label, users_by_email(REALM, em) == [c.dn(name)])
    passfail(c.arm, "%s a control: the query for links sees the link and the query for mails sees a mail or none was needed" % c.label,
             bool(snap2) and snap2["links"] == [c.alias] and (mails1 >= 1 or ARMS[c.arm]["trust"]))


def clash_first_page(c, tag, ex_user, ex_email, out_user, out_email, up_attrs=None, otp=None):
    """an existing account here, an outside person whose name or address belongs to it, the outside person's first sign-in.
    Returns (browser, result, existing snapshot before, accounts before, mails to the existing address before)"""
    down_user(ex_user, ex_email, otp_secret=otp)
    up_user(out_user, out_email, "Outside", "Person", groups=[UP_GROUP_A], attrs=up_attrs)
    before = snapshot(REALM, ex_user)
    n0, m0 = user_count(REALM), len(mails_for(ex_email))
    show("%s %s before: existing account %s" % (c.label, tag, ex_user), before)
    br, res = first_signin(c.alias, out_user)
    return br, res, before, n0, m0


def clash(c, tag, label, ex_user, ex_email, out_user, out_email, up_attrs=None, otp=None, absent=None, proof=None, crossed=False):
    """R: refused with nothing created, linked or mailed. K and F: Keycloak's own first sign-in flow, for comparison (proof: None, 'same', 'other')"""
    e0, _ = refusal_events()
    br, res, before, n0, m0 = clash_first_page(c, tag, ex_user, ex_email, out_user, out_email, up_attrs, otp)
    time.sleep(2)
    for _ in range(10):   # the event is written a moment after the page
        e1, e_all = refusal_events()
        if e1 > e0:
            break
        time.sleep(1)
    after = snapshot(REALM, ex_user)
    n1, m1 = user_count(REALM), len(mails_for(ex_email))
    if c.dec and crossed and OLD and res.kind != "error":
        # a name against an address (or the reverse): Keycloak before 26.8 does not compare them, so the person gets a new account of their own
        show("%s %s after: existing account %s" % (c.label, tag, ex_user), after)
        fact("%s %s: this Keycloak (%s) does not compare a name with an address; the first sign-in ends at %s and a new account is made (accounts %d to %d)" % (
            c.label, tag, ".".join(map(str, KCV)), res.kind, n0, n1))
        passfail("R", "%s %s: even so nothing is linked to the existing account and it is unchanged" % (c.label, tag), after["links"] == [] and after == before)
        return None
    if c.dec:
        say("STATE %s %s the page: %s" % (c.label, tag, res.brief()))
        show("%s %s after: existing account %s" % (c.label, tag, ex_user), after)
        say("FACT  %s %s: the page's sentence (HTTP %s): %s" % (c.label, tag, res.code, res.page.text[:600] if res.page else ""))
        passfail("R", "%s %s: %s (an error page, HTTP status 409)" % (c.label, tag, label), res.kind == "error" and res.code == 409)
        passfail("R", "%s %s: the event error federated_identity_account_exists is recorded (%d to %d)" % (c.label, tag, e0, e1), e1 > e0)
        passfail("R", "%s %s: control: the realm's event list holds events at all (%d)" % (c.label, tag, e_all), e_all > 0)
        if e1 == e0:
            fact("%s %s: no refusal event; the error events of the realm by (type, error)" % (c.label, tag), event_kinds())
        passfail("R" if c.dec else c.arm, "%s %s: no mail is sent (%d to %d)" % (c.label, tag, m0, m1), m1 == m0)
        passfail("R" if c.dec else c.arm, "%s %s: nothing is the existing account lists the provider" % (c.label, tag), after["links"] == [])
        passfail("R" if c.dec else c.arm, "%s %s: the existing account is unchanged" % (c.label, tag), after == before)
        passfail("R" if c.dec else c.arm, "%s %s: no new account (%d to %d) and none under the outside name" % (c.label, tag, n0, n1), n1 == n0 and all(snapshot(REALM, a) is None for a in ([c.dn(out_user)] if absent is None else absent)))
        passfail("R" if c.dec else c.arm, "%s %s: the person did not get in (no callback)" % (c.label, tag), res.kind != "callback")
        return None
    fact("%s %s (%s): the first page is" % (c.label, tag, label), res.brief())
    if res.kind != "confirm-link":
        show("%s %s after: existing account %s" % (c.label, tag, ex_user), after)
        fact("%s %s: accounts %d to %d, mails to the existing address %d to %d, links of the existing account" % (c.label, tag, n0, n1, m0, m1), after["links"] if after else None)
        return None
    res2 = submit(br, res, ("submitAction", "linkAccount"))
    fact("%s %s: after the second choice on that page, the page is" % (c.label, tag), res2.brief())
    time.sleep(2)
    mid = snapshot(REALM, ex_user)
    fact("%s %s: before the mail is used, links of the existing account %s, accounts %d to %d, mails to the existing address %d to %d" % (
        c.label, tag, mid["links"], n0, user_count(REALM), m0, len(mails_for(ex_email))))
    if proof is None:
        return br, res2, m0
    link, n, subject = mail_link(ex_email, m0)
    fact("%s %s: the mail to the existing address (subject)" % (c.label, tag), subject or "none arrived")
    if not link:
        return None
    if proof == "same":
        res3 = follow_mail(br, link, (out_user, PW[out_user]))
        fact("%s %s: the link opened in the same browser leads to" % (c.label, tag), res3.brief())
    else:
        other = Browser()
        res_o = follow_mail(other, link, None)
        fact("%s %s: the link opened in another browser leads to" % (c.label, tag), res_o.brief())
        res3 = drive(br, res2.url, (out_user, PW[out_user]))
        fact("%s %s: afterwards the first browser, asked again, shows" % (c.label, tag), res3.brief())
    ex_after = snapshot(REALM, ex_user)
    show("%s %s after the mail's link: existing account %s" % (c.label, tag, ex_user), ex_after)
    show("%s %s after the mail's link: the outside name %s" % (c.label, tag, out_user), snapshot(REALM, out_user))
    fact("%s %s: after the mail's link the person is" % (c.label, tag), "signed in (callback)" if res3.kind == "callback" else res3.brief())
    fact("%s %s: the existing account lists the provider" % (c.label, tag), "yes" if ex_after and ex_after["links"] else "no")
    fact("%s %s: accounts with this address" % (c.label, tag), users_by_email(REALM, ex_email))
    if ex_after and ex_after["links"]:
        remember_linked(c.alias, out_user, ex_user)
    return br, res3, m0


def row_b(c):
    """the same address as an existing account (also written with capital letters, by the provider that sends them)"""
    if c.kind == "caps":
        out, ex_email = c.n("b-out"), c.mail(c.n("b-same"))
        clash(c, "b-capitals", "an existing address is refused, although the provider writes it with capital letters", c.n("b-ex"), ex_email, out,
              ex_email.upper().replace("@EXAMPLE.COM", "@Example.com"),
              up_attrs={"caps_username": c.n("b-out-name"), "caps_email": ex_email.upper().replace("@EXAMPLE.COM", "@Example.com"), "caps_first": "Out", "caps_last": "Side"},
              absent=[out, c.n("b-out-name")])
        return
    for i, how in ((1, "same"), (2, "other")):
        if c.dec and i == 2:
            break
        out, ex_email = c.n("b%d-out" % i), c.mail(c.n("b%d-same" % i))
        clash(c, "b%d" % i, "an existing address is refused", c.n("b%d-ex" % i), ex_email, out, ex_email, proof=how if not c.dec else None)


def row_c(c):
    """the same name as an existing account (and written with capital letters)"""
    if c.kind == "caps":
        name = c.n("c-name")
        clash(c, "c-capitals", "an existing name is refused, although the provider writes it with capital letters", name, c.mail(c.n("c-ex")), c.n("c-out"), c.mail(c.n("c-out-mail")),
              up_attrs={"caps_username": name.upper(), "caps_email": c.mail(c.n("c-out-mail")), "caps_first": "Out", "caps_last": "Side"}, absent=[c.n("c-out")])
        return
    name = c.n("c-name")
    if c.prefix:
        row_c_prefixed(c, name)
        return
    clash(c, "c", "an existing name is refused", name, c.mail(c.n("c-ex")), name, c.mail(c.n("c-out")), proof="same" if not c.dec else None, absent=[])
    if c.dec:
        passfail("R" if c.dec else c.arm, "%s c control: the existing account with this name is still the only one with it" % c.label, snapshot(REALM, name) is not None and users_by_email(REALM, c.mail(c.n("c-ex"))) == [name])


def row_c_prefixed(c, name):
    """with the user name mapper: an outside name equal to a local name does not meet it"""
    ex_user, em_ex, em_out = name, c.mail(c.n("c-ex")), c.mail(c.n("c-out"))
    down_user(ex_user, em_ex)
    up_user(name, em_out, "Outside", "Person", groups=[UP_GROUP_A])
    before, n0 = snapshot(REALM, ex_user), user_count(REALM)
    br, res = first_signin(c.alias, name)
    res = c.settle(br, res, em_out, name)
    new = snapshot(REALM, c.dn(name))
    show("%s c a new account named with the alias" % c.label, new)
    passfail("R", "%s c: an outside name that equals a local name gets in (callback)" % c.label, res.kind == "callback")
    passfail("R", "%s c: the new account is named <alias>-<name> and linked" % c.label, bool(new) and new["links"] == [c.alias] and new["username"] == c.dn(name))
    passfail("R", "%s c: the local account of that name is unchanged and unlinked" % c.label, snapshot(REALM, ex_user) == before and before["links"] == [])
    passfail("R", "%s c: one account was added (%d to %d)" % (c.label, n0, user_count(REALM)), user_count(REALM) == n0 + 1)
    remember_linked(c.alias, name, c.dn(name))


def row_d_prefixed(c):
    """arm P: the person's name here is "<alias>-<name at the provider>". d1p: the outside name is an existing address, the prefixed name is not, so the person gets an
    account of their own and the existing one is untouched. d2p: the prefixed name equals the address of an existing account: refused. d3p: the outside address equals
    the name of an existing account that looks like an address: refused."""
    addr = "%s-dname@example.com" % c.tag
    out_mail = c.mail(c.n("d1p-other"))
    ex_user = c.n("d1p-ex")
    br, res, before, n0, m0 = clash_first_page(c, "d1p", ex_user, addr, addr, out_mail)
    fact("%s d1p: the first sign-in of the person whose name at the provider is an existing address ends at" % c.label, res.brief())
    mails1 = len(mails_for(out_mail))
    res2 = c.settle(br, res, out_mail, addr)
    time.sleep(1)
    after, own = snapshot(REALM, ex_user), snapshot(REALM, c.dn(addr))
    show("%s d1p after: existing account %s" % (c.label, ex_user), after)
    show("%s d1p after: the person's own account %s" % (c.label, c.dn(addr)), own)
    passfail(c.arm, "%s d1p: the person is asked to confirm their own address by mail, and one mail is sent (mails: %d)" % (c.label, mails1), res.kind == "verify-email" and mails1 == 1)
    passfail(c.arm, "%s d1p: the person gets in (callback)" % c.label, res2.kind == "callback")
    passfail(c.arm, "%s d1p: an account of their own, named as the prefix says (%s), with their own address" % (c.label, c.dn(addr)), bool(own) and own["email"] == out_mail.lower() and user_count(REALM) == n0 + 1)
    passfail(c.arm, "%s d1p: the existing account is unchanged, lists no provider, and no mail went to its address (%d to %d)" % (c.label, m0, len(mails_for(addr))), bool(after) and after == before and after["links"] == [] and len(mails_for(addr)) == m0)
    other_alias_addr = ("%s-%s%s" % (c.alias, c.tag, "-dname2@example.com")).lower()
    x = "%s-dname2@example.com" % c.tag
    clash(c, "d2p", "a prefixed name that is an existing address is refused", c.n("d2p-ex"), other_alias_addr, x, c.mail(c.n("d2p-out-mail")), absent=[c.dn(x)], crossed=True)
    name = "%s-dmail3@example.com" % c.tag
    clash(c, "d3p", "an address that is an existing name is refused", name, c.mail(c.n("d3p-ex-mail")), c.n("d3p-out"), name, absent=[c.dn(c.n("d3p-out"))], crossed=True)


def row_d(c):
    """an outside name equal to an existing address, and an outside address equal to an existing name"""
    if c.kind == "caps":
        return
    if c.prefix:
        row_d_prefixed(c)
        return
    addr = "%s-dname@example.com" % c.tag
    clash(c, "d1", "a name that is an existing address is refused", c.n("d1-ex"), addr, addr, c.mail(c.n("d1-out-mail")), absent=[addr.lower()], crossed=True)
    name = "%s-dmail@example.com" % c.tag
    clash(c, "d2", "an address that is an existing name is refused", name, c.mail(c.n("d2-ex-mail")), c.n("d2-out"), name, absent=[c.n("d2-out")], crossed=True)


def row_e(c):
    """K and F: after a link by mail, a request for level 2: is a code asked, for which account; is the set-up offered where the account has none"""
    if c.dec or c.kind == "caps" or not LADDER:
        return
    for tag, otp in (("e1", secrets.token_hex(10)), ("e2", None)):
        out, ex_user, ex_email = c.n(tag + "-out"), c.n(tag + "-ex"), c.mail(c.n(tag + "-same"))
        r = clash(c, tag, "an existing address, then level 2 (the existing account has %s)" % ("a code app" if otp else "no factor"), ex_user, ex_email, out, ex_email, otp=otp, proof="same")
        if not (snapshot(REALM, ex_user) or {}).get("links"):
            fact("%s %s: not linked, nothing further" % (c.label, tag))
            continue
        b2, r2 = first_signin(c.alias, out, acr="gold")
        fact("%s %s: a later sign-in of the linked person that asks for level 2 shows" % (c.label, tag), r2.brief())
        if r2.kind == "otp-form" and otp:
            wrong = submit(b2, r2, extra={"otp": "000000"})
            fact("%s %s: a wrong code" % (c.label, tag), wrong.brief())
            b3, r3 = first_signin(c.alias, out, acr="gold")
            ok = submit(b3, r3, extra={"otp": totp(otp)}) if r3.kind == "otp-form" else r3
            fact("%s %s: the code of the EXISTING account's device is" % (c.label, tag), "accepted (callback)" if ok.kind == "callback" else "not accepted: " + ok.brief())
        elif r2.kind == "totp-setup":
            fact("%s %s: the person is offered the set-up of a code app on the existing account" % (c.label, tag), "yes")


def row_f(c):
    """after the first sign-in the provider changes the person's name, first name, last name and address"""
    if c.kind == "caps":
        return
    name = c.n("f-chg")
    em = c.mail(name)
    up_user(name, em, "Before", "Name", groups=[UP_GROUP_A])
    br, res = first_signin(c.alias, name)
    c.settle(br, res, em, name)
    s0 = snapshot(REALM, c.dn(name))
    show("%s f after the first sign-in: %s" % (c.label, name), s0)
    remember_linked(c.alias, name, c.dn(name))
    new_name, new_mail = (name + "-new" if c.kind == "oidc" else name), c.mail(name + "-new")
    api("PUT", "/users/" + uid(UP, name), {"username": new_name, "email": new_mail, "firstName": "Changed", "lastName": "Surname", "emailVerified": True}, realm=UP)
    PW[new_name] = PW[name]
    save_pw()
    remember_linked(c.alias, new_name, c.dn(name))
    br2, res2 = first_signin(c.alias, new_name)
    fact("%s f: the next sign-in, after the provider changed name, first name, last name and address, ends at" % c.label, res2.brief())
    if res2.kind == "verify-email":
        res2, _ = through_mail(br2, res2, new_mail, new_name)
        fact("%s f: after the mailed link" % c.label, res2.brief())
    s1 = snapshot(REALM, c.dn(name))
    show("%s f after the change: %s" % (c.label, name), s1)
    changed = sorted(k for k in ("username", "email", "firstName", "lastName") if s1 and s0[k] != s1[k])
    fact("%s f: what changed here" % c.label, changed or "nothing")
    fact("%s f: an account under the new name %s, accounts with the new address %s" % (c.label, "exists" if (new_name != name and snapshot(REALM, c.dn(new_name))) else "does not exist", users_by_email(REALM, new_mail)))
    if c.dec:
        passfail("R" if c.dec else c.arm, "%s f: with IMPORT nothing the person was given at the first sign-in changes (name, first and last name, address)" % c.label, bool(s1) and not changed)
        passfail("R" if c.dec else c.arm, "%s f: the person still gets in (callback)" % c.label, res2.kind == "callback")
        passfail("R" if c.dec else c.arm, "%s f: no second account for the changed name or address" % c.label, users_by_email(REALM, new_mail) == [] and (new_name == name or snapshot(REALM, c.dn(new_name)) is None))
    # the provider now sends the address of ANOTHER account here
    other, other_mail = c.n("f-other"), c.mail(c.n("f-other-mail"))
    down_user(other, other_mail)
    n2 = c.n("f-clash")
    up_user(n2, c.mail(n2), "Before", "Name", groups=[UP_GROUP_A])
    b3, r3 = first_signin(c.alias, n2)
    c.settle(b3, r3, c.mail(n2), n2)
    t0, o0 = snapshot(REALM, c.dn(n2)), snapshot(REALM, other)
    api("PUT", "/users/" + uid(UP, n2), {"username": n2, "email": other_mail, "firstName": "Before", "lastName": "Name", "emailVerified": True}, realm=UP)
    for u in (c.dn(n2), other):
        if sessions(REALM, u):
            api("POST", "/users/%s/logout" % uid(REALM, u))
    b4, r4 = first_signin(c.alias, n2)
    fact("%s f: the provider now sends the address of another account here; the sign-in ends at" % c.label, r4.brief())
    t1, o1 = snapshot(REALM, c.dn(n2)), snapshot(REALM, other)
    s_self, s_other = sessions(REALM, c.dn(n2)), sessions(REALM, other)
    show("%s f after: the person %s" % (c.label, n2), t1)
    show("%s f after: the other account %s" % (c.label, other), o1)
    fact("%s f: sessions after that sign-in: the person %d, the other account %d" % (c.label, s_self, s_other))
    if c.dec:
        passfail("R" if c.dec else c.arm, "%s f: the person gets in as themself and the other account has no session" % c.label, r4.kind == "callback" and s_self >= 1 and s_other == 0)
        passfail("R" if c.dec else c.arm, "%s f: the other account is unchanged" % c.label, o1 == o0)
        passfail("R" if c.dec else c.arm, "%s f: the person keeps the earlier address" % c.label, bool(t1) and t1["email"] == t0["email"])
    # groups follow the provider: a changed group arrives, a removed group goes away
    g = c.n("f-group")
    up_user(g, c.mail(g), "Group", "Person", groups=[UP_GROUP_A])
    bg, rg = first_signin(c.alias, g)
    c.settle(bg, rg, c.mail(g), g)
    gs = [(snapshot(REALM, c.dn(g)) or {}).get("groups")]
    i = uid(UP, g)
    api("DELETE", "/users/%s/groups/%s" % (i, up_group(UP_GROUP_A)), realm=UP)
    api("PUT", "/users/%s/groups/%s" % (i, up_group("team-b")), realm=UP)
    first_signin(c.alias, g)
    gs.append((snapshot(REALM, c.dn(g)) or {}).get("groups"))
    api("DELETE", "/users/%s/groups/%s" % (i, up_group("team-b")), realm=UP)
    first_signin(c.alias, g)
    gs.append((snapshot(REALM, c.dn(g)) or {}).get("groups"))
    fact("%s f: groups here after the first sign-in, after a move to another group at the provider, after removal from every group" % c.label, gs)
    passfail(c.arm, "%s f: a changed group arrives and a removed group goes away (%s)" % (c.label, gs), gs == [["/" + GROUP_A], ["/beta"], []])
    remember_linked(c.alias, g, c.dn(g))


def up_rename(old, new):
    """a person whose name changes at the provider (the user name there changes; address and the rest stay). The password stays, so the person signs in under the new name"""
    api("PUT", "/users/" + uid(UP, old), {"username": new}, realm=UP)
    PW[new] = PW[old]
    save_pw()


def row_k(c):
    """a person whose name changes at the provider after the first sign-in"""
    if c.kind == "caps":
        return
    old, new, em = c.n("k-old"), c.n("k-new"), c.mail(c.n("k"))
    up_user(old, em, "Rename", "Person", groups=[UP_GROUP_A])
    br, res = first_signin(c.alias, old)
    c.settle(br, res, em, old)
    s0, i0 = snapshot(REALM, c.dn(old)), uid(REALM, c.dn(old))
    up_rename(old, new)
    n0 = user_count(REALM)
    br, res = first_signin(c.alias, new)
    res = c.settle(br, res, em, new)
    s1, n1 = snapshot(REALM, c.dn(old)), user_count(REALM)
    fact("%s k: after the name changed at the provider the sign-in ends at" % c.label, res.brief()[:160])
    if c.kind == "oidc":
        remember_linked(c.alias, new, c.dn(old))
        passfail("R" if c.dec else c.arm, "%s k: the same account, with the same name, signs in (accounts %d to %d)" % (c.label, n0, n1),
                 res.kind == "callback" and uid(REALM, c.dn(old)) == i0 and s1["username"] == s0["username"] and n1 == n0)
    elif c.dec:
        # the NameID is the user name: the changed NameID is a new person here, with the address of an account that exists
        passfail("R", "%s k: a person known by a changed NameID with the same address is refused (409), nothing is linked, no account is added" % c.label,
                 res.kind == "error" and res.code == 409 and n1 == n0 and snapshot(REALM, c.dn(old)) == s0)
    else:
        fact("%s k: accounts %d to %d; the account of the old name lists" % (c.label, n0, n1), s1["links"])


def down_user_pw(username, email):
    i = down_user(username, email)
    PW[username] = secrets.token_hex(12)
    save_pw()
    api("PUT", "/users/%s/reset-password" % i, {"type": "password", "temporary": False, "value": PW[username]})
    return i


def login_local(br, username, wrong=False):
    """the person signs in at the account page with the realm's own login form"""
    res = drive(br, start(None, account=True))
    if res.kind == "login-down":
        res = submit(br, res, extra={"username": username, "password": "wrong-" + PW[username] if wrong else PW[username]})
    return res


def account_token(res):
    """the account page's own code exchange (a public client with PKCE): a bearer token for the account REST address of the signed-in person"""
    d = urllib.parse.urlencode({"grant_type": "authorization_code", "client_id": "account-console", "code": res.code, "code_verifier": VERIFIER, "redirect_uri": ACCOUNT + "/"}).encode()
    return json.load(urlopen(LOCAL + "/realms/%s/protocol/openid-connect/token" % REALM, d, timeout=30))["access_token"]


def http_status(method, url, headers=None, body=None):
    try:
        r = urlopen(urllib.request.Request(url, method=method, headers=headers or {}, data=body), timeout=30)
        return r.status, r.read(2000).decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read(300).decode("utf-8", "replace")


def row_h(c):
    """the way out for a person who really has an account here: an administrator deletes the old account, then the first sign-in creates a new one"""
    if not c.dec or c.kind == "caps":
        return
    ex, em, out = c.n("h-ex"), c.mail(c.n("h-same")), c.n("h-out")
    clash(c, "h", "an existing address is refused", ex, em, out, em)
    old = snapshot(REALM, ex)
    old_id = uid(REALM, ex)
    api("PUT", "/users/%s/groups/%s" % (old_id, down_group("beta")))
    old = snapshot(REALM, ex)
    show("%s h the old account, with a group of its own (before its deletion)" % c.label, old)
    api("DELETE", "/users/" + old_id)
    br, res = first_signin(c.alias, out)
    res = c.settle(br, res, em, out)
    new = snapshot(REALM, c.dn(out))
    show("%s h the new account after the first sign-in" % c.label, new)
    passfail("R", "%s h: after the old account is deleted the same person gets in (callback)" % c.label, res.kind == "callback")
    passfail("R", "%s h: a new account, linked to the provider, with the groups of the mapping and none of the old ones (%s)" % (c.label, new and new["groups"]),
             bool(new) and new["links"] == [c.alias] and new["groups"] == ["/" + GROUP_A] and uid(REALM, c.dn(out)) != old_id)
    passfail("R", "%s h: control: the old account's own group was there before (%s)" % (c.label, old["groups"]), old["groups"] == ["/beta"])
    remember_linked(c.alias, out, c.dn(out))


def row_i(c):
    """a person who is already signed in with a local account adds the provider on the account page (the required action idp_link)"""
    if c.arm not in ("K", "R") or c.kind != "oidc" or OLD:   # accountLinking.selfService: false is documented for Keycloak 26.8 or later
        return
    lp, upn = c.n("i-local"), c.n("i-up")
    down_user_pw(lp, c.mail(lp))
    up_user(upn, c.mail(upn), "Linking", "Person")
    ra = {a["alias"]: a["enabled"] for a in api("GET", "/authentication/required-actions")}
    fact("%s i: the required action idp_link is enabled in the realm" % c.label, ra.get("idp_link"))
    br = Browser()
    r0 = login_local(br, lp)
    fact("%s i: the local person signs in at the account page, ends at" % c.label, r0.kind)
    r1 = drive(br, start(None, account=True, kc_action="idp_link:" + c.alias))
    fact("%s i: kc_action=idp_link:%s shows" % (c.label, c.alias), r1.brief())
    asked = "login-down" in r1.trace + [r1.kind]
    r2 = r1
    if r1.page and r1.page.forms and r1.kind not in ("login-down", "error"):
        f = r1.page.forms[0]
        btn = f["buttons"][0] if f["buttons"] else None
        r2 = drive(br, f["action"], (upn, PW[upn]), "POST", fields_of(f, None, btn))
        fact("%s i: after the person confirms on that page and signs in at the provider, the page is" % c.label, r2.brief())
    snap = snapshot(REALM, lp)
    fact("%s i: the password was asked again" % c.label, "yes" if asked or "login-down" in r2.trace else "no")
    fact("%s i: links of the local account afterwards" % c.label, snap["links"])
    tok = account_token(r0) if r0.code else None
    if tok:
        st, msg = http_status("GET", "%s/realms/%s/account/linked-accounts/%s?redirectUri=%s" % (LOCAL, REALM, c.alias, urllib.parse.quote(ACCOUNT + "/")), {"Authorization": "Bearer " + tok, "Accept": "application/json"})
        fact("%s i: the account REST address that builds a link (the older address) answers" % c.label, "%s %s" % (st, msg[:100]))
    st2, _ = http_status("GET", "%s/realms/%s/broker/%s/link?client_id=account-console&redirect_uri=%s" % (LOCAL, REALM, c.alias, urllib.parse.quote(ACCOUNT + "/")))
    fact("%s i: the /broker/%s/link address answers" % (c.label, c.alias), st2)
    if c.arm == "K":
        passfail("K", "%s i: a signed-in local person can link the provider themselves (control for the refusal)" % c.label, snap["links"] == [c.alias])
        if snap["links"]:
            remember_linked(c.alias, upn, lp)
    else:
        passfail("R", "%s i: with accountLinking.selfService false the provider is not linked (links %s)" % (c.label, snap["links"]), snap["links"] == [])
        passfail("R", "%s i: the required action idp_link is disabled in the realm" % c.label, ra.get("idp_link") is False)
        passfail("R", "%s i: the older addresses answer with an error too (%s, %s)" % (c.label, st if tok else "-", st2), (not tok or st != 200) and st2 != 200 and st2 != 302)
        passfail("R", "%s i: control: the person did sign in at the account page" % c.label, r0.kind == "account-return")
        other = c.n("i-ctl")
        oid = down_user(other, c.mail(other))
        api("POST", "/users/%s/federated-identity/%s" % (oid, c.alias), {"userId": "ctl-" + other, "userName": other})
        passfail("R", "%s i: control: the query for links sees a link made by the administrator" % c.label, snapshot(REALM, other)["links"] == [c.alias])


def row_j(c):
    """a refused person tries again five times, then the owner of the existing account signs in: the refusals do not lock the account"""
    if c.arm != "R" or c.kind != "oidc":
        return
    realm = api("GET", "")
    held = {k: realm.get(k) for k in ("bruteForceProtected", "failureFactor", "waitIncrementSeconds", "maxFailureWaitSeconds")}
    passfail("R", "%s j: Keycloak holds the realm's declared brute-force values (%s)" % (c.label, held), held == {"bruteForceProtected": True, "failureFactor": 3, "waitIncrementSeconds": 60, "maxFailureWaitSeconds": 120})
    owner, em, out, ctl = c.n("j-owner"), c.mail(c.n("j-same")), c.n("j-out"), c.n("j-ctl")
    oid = down_user_pw(owner, em)
    down_user_pw(ctl, c.mail(ctl))
    cid = uid(REALM, ctl)
    up_user(out, em, "Outside", "Person")
    kinds, codes = [], []
    e0, _ = refusal_events()
    for _ in range(5):
        _, r = first_signin(c.alias, out)
        kinds.append(r.kind)
        codes.append(r.code)
    for _ in range(10):
        e1, _ = refusal_events()
        if e1 >= e0 + 5:
            break
        time.sleep(1)
    passfail("R", "%s j: five refusals in a row, each an error page with status 409 (%s)" % (c.label, codes), kinds == ["error"] * 5 and codes == [409] * 5)
    passfail("R", "%s j: at least five refusal events (%d to %d)" % (c.label, e0, e1), e1 >= e0 + 5)
    det = api("GET", "/attack-detection/brute-force/users/" + oid)
    passfail("R", "%s j: the existing account has no failed attempt and is not locked (%s)" % (c.label, {k: det.get(k) for k in ("numFailures", "disabled")}), det.get("numFailures") == 0 and not det.get("disabled"))
    r = login_local(Browser(), owner)
    passfail("R", "%s j: the owner signs in with the password" % c.label, r.kind == "account-return")
    # control: the failure counter sees failed passwords at all
    # (more than a second apart: Keycloak locks after two failures within quickLoginCheckMilliSeconds, whatever failureFactor says)
    for _ in range(3):
        time.sleep(1.5)
        login_local(Browser(), ctl, wrong=True)
    dc = api("GET", "/attack-detection/brute-force/users/" + cid)
    passfail("R", "%s j: control: three wrong passwords of another account lock it (%s)" % (c.label, {k: dc.get(k) for k in ("numFailures", "disabled")}), dc.get("numFailures") == 3 and dc.get("disabled") is True)


def row_p(c):
    """arm P: the name here carries the provider's alias"""
    if c.arm != "P" or c.kind == "caps":
        return
    a, b = c.n("a.bc"), c.n("abc")
    ba = []
    for nm in (a, b):
        em = c.mail(nm.replace(".", "-dot-"))
        up_user(nm, em, "Prefix", "Person", groups=[UP_GROUP_A])
        br, res = first_signin(c.alias, nm)
        res = c.settle(br, res, em, nm)
        ba.append((res.kind, (snapshot(REALM, c.dn(nm)) or {}).get("username")))
        if res.kind == "callback":
            remember_linked(c.alias, nm, c.dn(nm))
    fact("%s p: two outside people of the same provider, named %s and %s, get the names here" % (c.label, a, b), ba)
    passfail("R", "%s p: both get in and their account names differ and carry the alias (%s)" % (c.label, ba), all(k == "callback" for k, _ in ba) and ba[0][1] != ba[1][1] and all(u and u.startswith(c.alias + "-") for _, u in ba))
    # a local account that already has the prefixed name: refused by existingAccounts refuse
    loc, out = c.n("p-loc"), c.n("p-loc")
    clash(c, "p-prefixed-local", "a local account that already has the prefixed name is refused", c.alias + "-" + loc, c.mail(c.n("p-loc-ex")), out, c.mail(c.n("p-loc-out")), absent=[])
    # the person cannot change the name on the account page
    if c.kind == "oidc":
        nm = c.n("p-edit")
        up_user(nm, c.mail(nm), "Edit", "Person", groups=[UP_GROUP_A])
        br = Browser()
        res = drive(br, start(c.alias, account=True), (nm, PW[nm]))
        res = c.settle(br, res, c.mail(nm), nm)
        if res.kind == "account-return" and res.code:
            tok = account_token(res)
            st, msg = http_status("POST", "%s/realms/%s/account" % (LOCAL, REALM), {"Authorization": "Bearer " + tok, "Content-Type": "application/json"},
                                  json.dumps({"username": "renamed-" + nm, "email": c.mail(nm), "firstName": "Edit", "lastName": "Person"}).encode())
            fact("%s p: the person asks on the account page to change the name, the answer" % c.label, "%s %s" % (st, msg[:100]))
            passfail("R", "%s p: the name did not change on the account page" % c.label, snapshot(REALM, "renamed-" + nm.lower()) is None and snapshot(REALM, c.dn(nm)) is not None)
        else:
            passfail("R", "%s p: the person signs in at the account page (to try the name change)" % c.label, False)


def crossed_providers(first, second, name, direction):
    """one made-up person at the outside provider signs in here for the first time through provider `first` and gets an account; then the same person signs in
    through provider `second` with the same address: refused (HTTP 409, the event error federated_identity_account_exists), the first account unchanged and linked
    to the first provider only, no second account, no mail, no session for the second attempt. Control: the person signs in again through the first provider."""
    tag, em = "x-" + direction, first.mail(name)
    up_user(name, em, "Cross", "Person", groups=[UP_GROUP_A])
    br, res = first_signin(first.alias, name)
    res = first.settle(br, res, em, name)
    ex = first.dn(name)
    snap = snapshot(REALM, ex)
    show("%s %s after the first sign-in through %s: %s" % (first.label, tag, first.alias, ex), snap)
    passfail("R", "%s %s: the person gets in through %s (callback) and has one account linked to it only" % (first.label, tag, first.alias),
             res.kind == "callback" and bool(snap) and snap["links"] == [first.alias] and snap["email"] == em)
    if not snap or snap["links"] != [first.alias]:
        return
    remember_linked(first.alias, name, ex)
    e0, _ = refusal_events()
    n0, m0, s0 = user_count(REALM), len(mails_for(em)), sessions(REALM, ex)
    br2, res2 = first_signin(second.alias, name)
    for _ in range(10):   # the event is written a moment after the page
        e1, e_all = refusal_events()
        if e1 > e0:
            break
        time.sleep(1)
    after = snapshot(REALM, ex)
    n1, m1, s1 = user_count(REALM), len(mails_for(em)), sessions(REALM, ex)
    show("%s %s after the attempt through %s: %s" % (first.label, tag, second.alias, ex), after)
    say("FACT  %s %s: the page's sentence (HTTP %s): %s" % (first.label, tag, res2.code, res2.page.text[:600] if res2.page else ""))
    passfail("R", "%s %s: through %s with the same address: an error page, HTTP status 409" % (first.label, tag, second.alias), res2.kind == "error" and res2.code == 409)
    passfail("R", "%s %s: the event error federated_identity_account_exists is recorded (%d to %d)" % (first.label, tag, e0, e1), e1 > e0)
    passfail("R", "%s %s: the first account is unchanged" % (first.label, tag), after == snap)
    passfail("R", "%s %s: it still lists exactly one provider, %s" % (first.label, tag, first.alias), bool(after) and after["links"] == [first.alias])
    passfail("R", "%s %s: no second account (%d to %d; the address belongs to %s only)" % (first.label, tag, n0, n1, ex),
             n1 == n0 and users_by_email(REALM, em) == [ex] and (second.dn(name) == ex or snapshot(REALM, second.dn(name)) is None))
    passfail("R", "%s %s: no mail is sent (%d to %d)" % (first.label, tag, m0, m1), m1 == m0)
    passfail("R", "%s %s: no session for the second attempt (%d to %d) and no callback" % (first.label, tag, s0, s1), s1 == s0 and res2.kind != "callback")
    br3, res3 = first_signin(first.alias, name)
    passfail("R", "%s %s: control: the same person signs in again through %s and gets in (callback)" % (first.label, tag, first.alias), res3.kind == "callback")


def row_x(c):
    """the same person through both providers (OIDC and SAML) with the same address, in both directions; arms R and P"""
    if not c.dec or c.kind != "oidc":
        return
    saml = [a for a, k in PROVIDERS if k == "saml"]
    passfail(c.arm, "%s x: a SAML provider is set up next to the OIDC one" % c.label, bool(saml))
    if not saml:
        return
    s = Ctx(c.arm, saml[0], "saml")
    crossed_providers(c, s, c.n("x-fwd"), "oidc-then-saml")
    crossed_providers(s, c, s.n("x-rev"), "saml-then-oidc")


ROWS = {"a": row_a, "b": row_b, "c": row_c, "d": row_d, "e": row_e, "f": row_f, "h": row_h, "k": row_k, "i": row_i, "j": row_j, "p": row_p, "x": row_x}


def guarded(name, fn, c):
    global FAILS
    CURRENT[0] = (name, c.alias)
    CHECKS.setdefault(CURRENT[0], 0)
    try:
        fn(c)
    except Exception as e:  # a row that cannot run is a failure of the run, not a silent skip
        say("FAIL  %s row %s crashed: %s: %s" % (c.label, name, type(e).__name__, str(e)[:200]))
        FAILS += 1
        CHECKS[CURRENT[0]] += 1
    CURRENT[0] = None


# ---- the switch (g) ------------------------------------------------------------------------------------------------------------
def linked_people():
    return json.load(open(LINKFILE)) if os.path.exists(LINKFILE) else []


def people_still_get_in(arm, label, strict=True):
    """everybody who was linked before still gets in, as the same account with the same links and groups; strict: with the same values too (name, first and
    last name, address); no account is added"""
    people = linked_people()
    n0 = user_count(REALM)
    bad, moved, checked = [], [], 0
    for alias, up_name, down_name in people:
        if up_name not in PW:
            continue
        i0, s0 = uid(REALM, down_name), snapshot(REALM, down_name)
        m0 = len(mails_for(s0["email"])) if s0 else 0
        br, res = first_signin(alias, up_name)
        if res.kind == "verify-email":  # an address that is not confirmed yet: the person confirms it, which is not what is checked here
            res, _ = through_mail(br, res, s0["email"], up_name, m0)
        i1, s1 = uid(REALM, down_name), snapshot(REALM, down_name)
        checked += 1
        keys = ("username", "email", "firstName", "lastName", "links", "groups", "enabled")
        diff = [k for k in keys if (s0 or {}).get(k) != (s1 or {}).get(k)]
        if res.kind != "callback" or i0 != i1 or not s0 or alias not in s0["links"] or "links" in diff or "groups" in diff:
            bad.append((alias, down_name, res.kind, diff))
        elif diff:
            moved.append((down_name, diff))
    if moved:
        fact("%s: people whose values moved with the provider's (%d)" % (label, len(moved)), moved[:6])
    passfail("R", "%s: %d people who were linked before still get in as the same account, with the same links and groups (not: %s)" % (label, checked, bad or "none"), checked > 0 and not bad)
    if strict:
        passfail("R", "%s: and with the same name, first and last name and address (changed: %s)" % (label, moved or "none"), not moved)
    passfail("R", "%s: no account was added by those sign-ins (%d to %d)" % (label, n0, user_count(REALM)), user_count(REALM) == n0)


def providers_hold(expect_flow, label):
    cur = idps()
    got = {a: p.get("firstBrokerLoginFlowAlias") for a, p in cur.items()}
    fact("%s: the first sign-in flow each provider names in Keycloak" % label, got)
    if expect_flow:
        passfail("R", "%s: every provider names the chart's flow" % label, got and all(v == FLOW for v in got.values()))
        passfail("R", "%s: the flow holds exactly idp-create-user-if-unique, REQUIRED (%s)" % (label, flow_state()),
                 flow_state() == REQUIRED_PAIR)
    else:
        passfail("R", "%s: no provider names the chart's flow" % label, got and all(v != FLOW for v in got.values()))


def wait_flow_gone(label, secs=360):
    for _ in range(secs // 5):
        if flow_state() is None:
            passfail("R", "%s: the chart's first sign-in flow is gone from Keycloak" % label, True)
            return
        time.sleep(5)
    passfail("R", "%s: the chart's first sign-in flow is gone from Keycloak" % label, False)


def g_switched():
    events_on()
    base, now = ra_base(), ra_now()
    diff = sorted(k for k in set(base) | set(now) if base.get(k) != now.get(k))
    passfail("R", "g after the switch: of all %d required actions only idp_link changed (%s), and it is disabled" % (len(now), diff), diff == ["idp_link"] and now.get("idp_link") is False)
    providers_hold(True, "g after the switch to existingAccounts")
    people_still_get_in("R", "g after the switch to existingAccounts")
    c = Ctx("R", "up-oidc", "oidc")
    # a clash is refused now, by the people who were able to link before
    clash(c, "g-clash", "an existing address is refused after the switch", c.n("g-ex"), c.mail(c.n("g-same")), c.n("g-out"), c.mail(c.n("g-same")))


def g_back():
    base, now = ra_base(), ra_now()
    passfail("R", "g after the way back: every required action is as before the switch, idp_link is enabled again (%s)" % sorted(k for k in set(base) | set(now) if base.get(k) != now.get(k)), base == now)
    providers_hold(False, "g after the way back")
    wait_flow_gone("g after the way back")
    people_still_get_in("R", "g after the way back", strict=False)
    c = Ctx("K", "up-oidc", "oidc")
    br, res, before, n0, m0 = clash_first_page(c, "g-back", c.n("gb-ex"), c.mail(c.n("gb-same")), c.n("gb-out"), c.mail(c.n("gb-same")))
    passfail("R", "g after the way back: Keycloak's own flow answers a clash again (page: %s)" % res.kind, res.kind == "confirm-link")


def g_window(secs):
    """first sign-ins, one new person and one clash a round, while the provider is switched (a background job of the script); printed as facts, with a verdict at the end"""
    ex, ex_mail = "gw-existing", "gw-same@example.com"
    down_user(ex, ex_mail)
    t_end, rounds, kinds_new, kinds_clash, last_clash = time.time() + secs, 0, {}, {}, []
    while time.time() < t_end:
        rounds += 1
        nm = "gw-new-%d" % rounds
        up_user(nm, "%s@example.com" % nm, "Window", "Person", groups=[UP_GROUP_A])
        cl = "gw-out-%d" % rounds
        up_user(cl, ex_mail, "Window", "Clash")
        flow = idps().get("up-oidc", {}).get("firstBrokerLoginFlowAlias")
        st0 = flow_state()
        _, r1 = first_signin("up-oidc", nm)
        _, r2 = first_signin("up-oidc", cl)
        settled = flow == FLOW and st0 == REQUIRED_PAIR and flow_state() == REQUIRED_PAIR
        kinds_new[r1.kind] = kinds_new.get(r1.kind, 0) + 1
        kinds_clash[r2.kind] = kinds_clash.get(r2.kind, 0) + 1
        last_clash.append((settled, r2.kind, r2.code))
        say("FACT  g window round %d: provider names %r; a new person ends at %s; a clash ends at %s; steps in the flow %s" % (rounds, flow, r1.kind, r2.kind, flow_state()))
    ex_after = snapshot(REALM, ex)
    passfail("R", "g window: nothing was ever linked to the existing account during the switch (%d rounds; new persons %s, clashes %s)" % (rounds, kinds_new, kinds_clash), ex_after["links"] == [])
    done = [(k, c_) for st, k, c_ in last_clash if st]
    part = [(k, c_) for st, k, c_ in last_clash if not st and k == "error"]
    fact("g window: rounds while the flow was still being built that ended at an error page (nobody got in, nothing was created or linked)", len(part))
    passfail("R", "g window: once the provider named the chart's flow with its step REQUIRED, every clash ended at the error page with status 409 (%d rounds)" % len(done),
             bool(done) and all(k == "error" and c_ == 409 for k, c_ in done))


# ---- a paused provider (enabled: false) ------------------------------------------------------------------------------------------
PAUSEFILE = os.path.join(STATE, "paused.json")
PAUSED = "paused-person"


def pause_before():
    """a new person signs in through the provider and gets an account"""
    up_user(PAUSED, "%s@example.com" % PAUSED, "Paused", "Person", groups=[UP_GROUP_A])
    br, res = first_signin("up-oidc", PAUSED)
    if res.kind == "verify-email":
        res, _ = through_mail(br, res, "%s@example.com" % PAUSED, PAUSED)
    snap = snapshot(REALM, PAUSED)
    passfail("R", "pause before: a new person signs in through up-oidc and has an account linked to it (%s)" % res.kind,
             res.kind == "callback" and bool(snap) and snap["links"] == ["up-oidc"])
    json.dump(uid(REALM, PAUSED), open(PAUSEFILE, "w"))
    remember_linked("up-oidc", PAUSED)


def pause_off():
    """enabled false: the sign-in through the provider is refused, the account and its link stay"""
    i, n0, s0 = json.load(open(PAUSEFILE)), user_count(REALM), sessions(REALM, PAUSED)
    passfail("R", "pause off: Keycloak holds up-oidc disabled", idps()["up-oidc"].get("enabled") is False)
    _, res = first_signin("up-oidc", PAUSED)
    fact("pause off: the sign-in through the disabled provider ends at", res.brief())
    passfail("R", "pause off: the person does not get in (%s), and no session is added" % res.kind, res.kind != "callback" and sessions(REALM, PAUSED) == s0)
    # the reason, not only the outcome: a provider that is merely unreachable ends somewhere else
    page = res.brief()
    passfail("R", "pause off: it ends at this realm's own sign-in page, which offers the other providers and not up-oidc",
             res.kind == "login-down" and "up-saml" in page and "up-oidc" not in page)
    snap = snapshot(REALM, PAUSED)
    passfail("R", "pause off: the same account with its link to up-oidc stays", uid(REALM, PAUSED) == i and bool(snap) and snap["links"] == ["up-oidc"])
    passfail("R", "pause off: no account was added (%d to %d)" % (n0, user_count(REALM)), user_count(REALM) == n0)


def pause_on():
    """enabled again: the person is in again, as the same account"""
    i, n0 = json.load(open(PAUSEFILE)), user_count(REALM)
    passfail("R", "pause on: Keycloak holds up-oidc enabled", idps()["up-oidc"].get("enabled") is True)
    _, res = first_signin("up-oidc", PAUSED)
    snap = snapshot(REALM, PAUSED)
    passfail("R", "pause on: the person gets in again (%s), as the same account id, still linked" % res.kind,
             res.kind == "callback" and uid(REALM, PAUSED) == i and bool(snap) and snap["links"] == ["up-oidc"])
    passfail("R", "pause on: no account was added (%d to %d)" % (n0, user_count(REALM)), user_count(REALM) == n0)


# ---- a confirmation mail sent before the switch ----------------------------------------------------------------------------------
MAILFILE = os.path.join(STATE, "mail-before.json")
LIFE = 60     # the realm's lifespan of the mails a person asks for, in seconds, while the mail is sent


def set_lifespan(sec):
    """the realm's lifespan of the mails a person asks for (actionTokenGeneratedByUserLifespan); the chart does not render it, so it is set through the admin API"""
    api("PUT", "", dict(api("GET", ""), actionTokenGeneratedByUserLifespan=sec))
    return api("GET", "").get("actionTokenGeneratedByUserLifespan")


def mail_before():
    """under Keycloak's own flow a clash sends a confirmation mail to the existing address, and nobody opens it"""
    held = set_lifespan(LIFE)
    key, alias = "saml", "up-saml"
    em, ex, out = "mb-%s-same@example.com" % key, "mb-%s-ex" % key, "mb-%s-out" % key
    got = clash(Ctx("F", alias, key), "mb-" + key, "a confirmation mail is sent and not opened", ex, em, out, em)
    sent_at = time.time()
    mails = mails_for(em)
    m0 = got[2] if got else 0
    held_now = api("GET", "").get("actionTokenGeneratedByUserLifespan")
    passfail("R", "mail before the switch: a confirmation mail was sent to the existing address (message %s)" % (mails[m0].get("ID") if len(mails) > m0 else "none"), len(mails) > m0)
    passfail("R", "mail before the switch: the realm's lifespan of the mails was %s s when the mail was sent (set to %s s)" % (held_now, held), held == LIFE and held_now == LIFE)
    json.dump(dict(alias=alias, ex=ex, email=em, out=out, m0=m0, sent=sent_at, life=LIFE), open(MAILFILE, "w"))


def mail_refused():
    """the provider was disabled before the switch and is enabled again after the mail and its one-time proof have expired: the first sign-in is refused and nothing is linked"""
    st = json.load(open(MAILFILE))
    wait = st["sent"] + 2 * st["life"] + 10 - time.time()
    fact("mail before the switch: seconds still to wait until the mail and its one-time proof have expired (twice the lifespan of %d s)" % st["life"], max(0, int(wait)))
    if wait > 0:
        time.sleep(wait)
    lab = "mail before the switch, provider enabled after it expired"
    n0 = user_count(REALM)
    before = snapshot(REALM, st["ex"])
    link, _n, _subj = mail_link(st["email"], st["m0"], wait=20)
    if link:
        fact("%s: the mail opened in a second browser leads to" % lab, follow_mail(Browser(), link, None).brief())
    else:
        fact("%s: the mail was not found" % lab)
    _br, res = first_signin(st["alias"], st["out"])
    after = snapshot(REALM, st["ex"])
    fact("%s: the outside person signing in again ends at" % lab, "%s (HTTP %s) %s" % (res.kind, res.code, res.page.text[:120] if res.page else ""))
    passfail("R", "%s: the first sign-in is refused (an error page, HTTP status 409)" % lab, res.kind == "error" and res.code == 409)
    passfail("R", "%s: nothing is linked and the existing account is unchanged" % lab, after is not None and after["links"] == [] and after == before)
    passfail("R", "%s: no new account (%d to %d) and none under the outside name" % (lab, n0, user_count(REALM)), user_count(REALM) == n0 and snapshot(REALM, st["out"]) is None)
    set_lifespan(300)


def left_out(arm):
    """What the first sign-in does when the provider leaves out a detail. The provider up-caps sends the user name, the address and the names from attributes of
    the outside user, so each case can leave one out. After the first sign-in the person signs in once more: which fields does the page ask for, can the user
    name be edited there, and is an address that belongs to an existing account refused when it is typed there."""
    ex_user, ex_mail = "lo-%s-existing" % arm.lower(), "lo-%s-existing@example.com" % arm.lower()
    down_user(ex_user, ex_mail)
    cases = [("all details present (control)", dict(first="Ex", last="Person"), True),
             ("the last name is left out", dict(first="Ex"), True),
             ("the first name is left out", dict(last="Person"), True),
             ("the address is left out", dict(first="Ex", last="Person", noaddr=True), True),
             ("the user name is left out", dict(first="Ex", last="Person", noname=True), True),
             ("the user name is left out, a second person", dict(first="Ex", last="Person", noname=True), True),
             ("the user name is longer than allowed (300 characters)", dict(first="Ex", last="Person", long=True), True)]
    global FAILS
    for n, (label, d, _) in enumerate(cases):
        if arm == "P" and "user name is left out" not in label:
            continue
        nm = "lo-%s-%d" % (arm.lower(), n)
        mail = None if d.get("noaddr") else "%s@example.com" % nm
        uname = None if d.get("noname") else ("x" * 300 if d.get("long") else nm)
        up_user(nm, mail or "unused-%s@example.com" % nm, "A", "B", groups=[UP_GROUP_A],
                attrs=dict(caps_username=uname, caps_email=mail, caps_first=d.get("first"), caps_last=d.get("last")))   # None: left out
        n0 = user_count(REALM)
        t0 = time.time()
        br, res = first_signin("up-caps", nm)
        dt = time.time() - t0
        made = api("GET", "/users?email=%s&exact=true" % urllib.parse.quote(mail)) if mail else []
        if not made and uname and len(uname) < 200:
            made = api("GET", "/users?username=%s&exact=true" % urllib.parse.quote(uname))
        acc = made[0] if made else None
        fact("%s first sign-in, %s: ends at %s after %.1f s; fields on that page %s; accounts %d to %d; new account %s" % (
            arm, label, res.brief()[:150], dt, sorted(res.page.names()) if res.page else None, n0, user_count(REALM),
            ("named %r, required actions %s" % (acc["username"][:40], acc.get("requiredActions"))) if acc else "none found by its address"))
        if dt > 20 or res.kind == "stuck":
            say("FAIL  %s first sign-in, %s: it did not end quickly (%.1f s, %s)" % (arm, label, dt, res.kind))
            FAILS += 1
        if res.kind == "verify-email" and mail:
            res, _ = through_mail(br, res, mail, nm)
            fact("%s first sign-in, %s: after the confirmation of the address" % (arm, label), res.brief()[:150])
        if acc:
            b2, r2 = first_signin("up-caps", nm)
            names = sorted(r2.page.names()) if r2.page else None
            fact("%s next sign-in, %s: ends at %s; fields %s" % (arm, label, r2.brief()[:150], names))
            if r2.page and r2.page.forms and names and ({"firstName", "lastName", "email", "username"} & set(names)):
                fact("%s next sign-in, %s: user name field on the page" % (arm, label), "yes" if "username" in names else "no")
                f = r2.page.forms[0]
                extra = {k: "Typed" for k in ("firstName", "lastName") if k in names}
                if "email" in names:
                    extra["email"] = ex_mail          # an address that belongs to another account here
                before = snapshot(REALM, ex_user)
                r3 = drive(b2, f["action"], None, "POST", fields_of(f, extra, f["buttons"][0] if f["buttons"] else None))
                fact("%s next sign-in, %s: an address of another account typed on that page: %s" % (arm, label, r3.brief()[:150]))
                passfail("R", "%s next sign-in, %s: the address of another account is not taken (accounts with it: %s)" % (arm, label, users_by_email(REALM, ex_mail)),
                         users_by_email(REALM, ex_mail) == [ex_user] and snapshot(REALM, ex_user) == before)


# ---- setup and waits ------------------------------------------------------------------------------------------------------------
def upstream_setup():
    api("POST", "", {"realm": UP, "enabled": True, "editUsernameAllowed": True, "duplicateEmailsAllowed": True, "loginWithEmailAllowed": False,
                     "attributes": {"frontendUrl": UPSTREAM_URL}}, realm="")
    prof = api("GET", "/users/profile", realm=UP)
    prof["unmanagedAttributePolicy"] = "ENABLED"
    api("PUT", "/users/profile", prof, realm=UP)
    for g in ("team-a", "team-b"):
        api("POST", "/groups", {"name": g}, realm=UP)
    cb_oidc = "%s/realms/%s/broker/up-oidc/endpoint" % (PUBLIC, REALM)
    grp = {"name": "groups", "protocol": "openid-connect", "protocolMapper": "oidc-group-membership-mapper",
           "config": {"claim.name": "groups", "full.path": "false", "id.token.claim": "true", "access.token.claim": "true", "userinfo.claim": "true"}}
    for cid, redirect, fname in (("downstream-broker", cb_oidc, "up-secret-oidc"), ("caps-broker", "%s/realms/%s/broker/up-caps/endpoint" % (PUBLIC, REALM), "up-secret-caps")):
        sec = secrets.token_hex(16)
        open(os.path.join(STATE, fname), "w").write(sec)
        os.chmod(os.path.join(STATE, fname), 0o600)
        body = {"clientId": cid, "protocol": "openid-connect", "publicClient": False, "standardFlowEnabled": True, "directAccessGrantsEnabled": False, "secret": sec,
                "redirectUris": [redirect], "protocolMappers": [grp]}
        if cid == "caps-broker":
            body["defaultClientScopes"] = ["basic"]
            for claim, attr in (("preferred_username", "caps_username"), ("email", "caps_email"), ("given_name", "caps_first"), ("family_name", "caps_last")):
                body["protocolMappers"].append({"name": claim, "protocol": "openid-connect", "protocolMapper": "oidc-usermodel-attribute-mapper",
                                                "config": {"user.attribute": attr, "claim.name": claim, "jsonType.label": "String", "id.token.claim": "true",
                                                           "access.token.claim": "true", "userinfo.claim": "true"}})
            body["protocolMappers"].append({"name": "email_verified", "protocol": "openid-connect", "protocolMapper": "oidc-hardcoded-claim-mapper",
                                            "config": {"claim.name": "email_verified", "claim.value": "true", "jsonType.label": "boolean", "id.token.claim": "true",
                                                       "access.token.claim": "true", "userinfo.claim": "true"}})
        api("POST", "/clients", body, realm=UP)
    acs = "%s/realms/%s/broker/up-saml/endpoint" % (PUBLIC, REALM)
    pm = lambda n, a: {"name": n, "protocol": "saml", "protocolMapper": "saml-user-property-mapper", "config": {"user.attribute": a, "attribute.name": n, "friendly.name": n, "attribute.nameformat": "Basic"}}
    api("POST", "/clients", {"clientId": "%s/realms/%s" % (PUBLIC, REALM), "protocol": "saml", "enabled": True, "redirectUris": [acs],
         "attributes": {"saml.server.signature": "true", "saml.assertion.signature": "false", "saml.force.post.binding": "true", "saml.authnstatement": "true",
                        "saml.signature.algorithm": "RSA_SHA256", "saml.client.signature": "false", "saml_name_id_format": "username",
                        "saml_assertion_consumer_url_post": acs, "saml_single_logout_service_url_post": acs + "/logout_response"},
         "protocolMappers": [pm("email", "email"), pm("firstName", "firstName"), pm("lastName", "lastName"),
                             {"name": "groups", "protocol": "saml", "protocolMapper": "saml-group-membership-mapper",
                              "config": {"attribute.name": "groups", "friendly.name": "groups", "full.path": "false", "single": "false", "attribute.nameformat": "Basic"}}]}, realm=UP)
    say("PASS  upstream realm, groups, two OIDC clients and one SAML client created")


def idps():
    return {p["alias"]: p for p in api("GET", "/identity-provider/instances")}


def flow_state():
    fl = [f for f in api("GET", "/authentication/flows") if f["alias"] == FLOW]
    if not fl:
        return None
    return sorted((e.get("providerId"), e.get("requirement")) for e in api("GET", "/authentication/flows/%s/executions" % urllib.parse.quote(FLOW)))


def realm_ready():
    try:
        return (len(api("GET", "/clients?clientId=%s" % CLIENT)) == 1 and api("GET", "/group-by-path/alpha").get("id") and api("GET", "/group-by-path/beta").get("id")
                and api("GET", "")["smtpServer"].get("host"))
    except (RuntimeError, KeyError, AttributeError):
        return False


def ra_now():
    return {a["alias"]: a["enabled"] for a in api("GET", "/authentication/required-actions")}


def ra_base():
    return json.load(open(os.path.join(STATE, "ra-F.json")))


def await_arm(arm):
    a = ARMS[arm]
    want_flow = FLOW if a["refuse"] else None
    for _ in range(180):
        try:
            cur = idps()
            ok = len(cur) >= 3 and realm_ready()
            for alias, _k in PROVIDERS:
                p = cur.get(alias)
                if not p:
                    ok = False
                    continue
                if bool(p.get("enabled")) == (alias in E.get("OFF", "").split()):
                    ok = False
                if str(p.get("trustEmail")).lower() != str(a["trust"]).lower() or p.get("config", {}).get("syncMode") != a["sync"]:
                    ok = False
                if a["refuse"] and p.get("firstBrokerLoginFlowAlias") != FLOW:
                    ok = False
                if not a["refuse"] and p.get("firstBrokerLoginFlowAlias") in (FLOW,):
                    ok = False
            fs = flow_state()
            if a["refuse"] and fs != REQUIRED_PAIR:
                ok = False
            if not a["refuse"] and want_flow is None and fs is not None and arm != "R":
                pass
            if ok:
                if arm == "F":
                    json.dump(ra_now(), open(os.path.join(STATE, "ra-F.json"), "w"))
                say("PASS  Keycloak holds arm %s: trustEmail %s, syncMode %s, first sign-in flow %s" % (arm, a["trust"], a["sync"], "the chart's, REQUIRED create" if a["refuse"] else "Keycloak's own"))
                return
        except RuntimeError:
            pass
        time.sleep(5)
    global FAILS
    say("FAIL  Keycloak did not reach arm %s: providers %s, flow %s" % (arm, {k: (v.get("trustEmail"), v.get("firstBrokerLoginFlowAlias"), v.get("config", {}).get("syncMode")) for k, v in idps().items()}, flow_state()))
    FAILS += 1


def gone():
    for _ in range(72):
        if not idps() and flow_state() is None:
            break
        time.sleep(5)
    passfail("R", "uninstall: no provider is left in Keycloak (%s)" % sorted(idps()), not idps())
    passfail("R", "uninstall: the chart's first sign-in flow is gone from Keycloak", flow_state() is None)
    passfail("R", "uninstall: the realm itself is still there (the realm's deletion policy keeps it)", api("GET", "")["realm"] == REALM)


# Where a row applies, in words (the reason printed for a provider on which it checked nothing).
ROW_SCOPE = {
    "a": "every provider", "b": "every provider", "c": "every provider",
    "d": "not the provider that writes capitals",
    "e": "arm K or F, with LADDER on, not the provider that writes capitals",
    "f": "every provider but the one that writes capitals", "k": "every provider but the one that writes capitals",
    "h": "arm R or P, every provider but the one that writes capitals",
    "i": "arm K or R, the OIDC provider only, Keycloak 26.8 or later",
    "j": "arm R, the OIDC provider only",
    "p": "arm P, every provider but the one that writes capitals",
    "x": "arm R or P, the OIDC provider only (it uses the SAML one too, which must be listed)",
}
EXIT_NOTHING_RAN = 90   # rows were named on the command line and one of them checked nothing for any provider (and no row failed)
EXIT_FAILS_CAP = 89


def row_report(checks, asked, providers, arm):
    """the lines that say, per asked row and provider, what happened; and the rows that checked nothing anywhere. checks: {(row, alias): n}"""
    lines, silent = [], []
    for r in asked:
        ran_any = False
        for alias, kind in providers:
            n = checks.get((r, alias), 0)
            if n:
                ran_any = True
                lines.append("RAN %d checks: row %s for %s (arm %s, %s)" % (n, r, alias, arm, kind))
            else:
                lines.append("SKIPPED row %s for %s (arm %s, %s): it checked nothing here; the row applies to: %s" % (r, alias, arm, kind, ROW_SCOPE.get(r, "see the row")))
        if not ran_any:
            silent.append(r)
    return lines, silent


def exit_status(fails, silent, strict):
    """the exit status: the number of FAIL lines (at most 89 when strict); 90 when named rows checked nothing at all and no row failed"""
    if not strict:
        return fails
    if fails:
        return min(fails, EXIT_FAILS_CAP)
    return EXIT_NOTHING_RAN if silent else 0


def main():
    load_state()
    cmd = sys.argv[1]
    if cmd == "upstream-setup":
        upstream_setup()
    elif cmd == "await":
        await_arm(sys.argv[2])
    elif cmd == "rows":
        arm = sys.argv[2]
        want = sys.argv[3:] or list(ROWS)
        strict = E.get("STRICT_ROWS") == "1"                    # set by existing-accounts-cases.sh only: say what every asked row did, per provider
        named = strict and E.get("ROWS_NAMED") == "1" and bool(sys.argv[3:])   # the rows were named by the person who ran it, not the default list
        events_on()
        say("== arm %s: trustEmail %s, provider syncMode %s, %s ==" % (arm, ARMS[arm]["trust"], ARMS[arm]["sync"], "existingAccounts: refuse" if ARMS[arm]["refuse"] else "Keycloak's own first broker login"))
        for alias, kind in PROVIDERS:
            for r in want:
                if arm == "P" and kind == "caps":
                    continue
                guarded(r, ROWS[r], Ctx(arm, alias, kind))
        if strict:
            lines, silent = row_report(CHECKS, want, [(a, k) for a, k in PROVIDERS if not (arm == "P" and k == "caps")], arm)
            for ln in lines:
                say(ln)
            for r in silent:
                say("NOTHING RAN: row %s checked nothing for any provider in arm %s (applies to: %s)" % (r, arm, ROW_SCOPE.get(r, "see the row")))
            say("SUMMARY fails=%d" % FAILS)
            return exit_status(FAILS, silent if named else [], True)
    elif cmd == "idp-flow":
        fact("realm's own first broker login flow", api("GET", "").get("firstBrokerLoginFlow"))
        fact("the first sign-in flow each provider names (Keycloak's own when none)", {k: v.get("firstBrokerLoginFlowAlias") for k, v in sorted(idps().items())})
    elif cmd == "mail-before":
        guarded("mail", lambda c: mail_before(), Ctx("F", "up-saml", "saml"))
    elif cmd == "mail-refused":
        guarded("mail", lambda c: mail_refused(), Ctx("R", "up-saml", "saml"))
    elif cmd in ("pause-before", "pause-off", "pause-on"):
        step = {"pause-before": pause_before, "pause-off": pause_off, "pause-on": pause_on}[cmd]
        guarded("pause", lambda c: step(), Ctx("R", "up-oidc", "oidc"))
    elif cmd == "events-held":
        events_stay()
    elif cmd == "g-switched":
        guarded("g", lambda c: g_switched(), Ctx("R", "up-oidc", "oidc"))
    elif cmd == "g-back":
        guarded("g", lambda c: g_back(), Ctx("R", "up-oidc", "oidc"))
    elif cmd == "g-window":
        guarded("g", lambda c: g_window(int(sys.argv[2])), Ctx("R", "up-oidc", "oidc"))
    elif cmd == "left-out":
        guarded("left-out", lambda c: left_out(sys.argv[2]), Ctx(sys.argv[2], "up-caps", "caps"))
    elif cmd == "gone":
        guarded("gone", lambda c: gone(), Ctx("R", "up-oidc", "oidc"))
    else:
        say("unknown command " + cmd)
        return 2
    say("SUMMARY fails=%d" % FAILS)
    return FAILS


if __name__ == "__main__":
    sys.exit(main())
