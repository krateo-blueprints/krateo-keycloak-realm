#!/usr/bin/env python3
"""Real-browser rows: a person who gives the code in the same sign-in is asked for it once (hack/e2e/one-code.sh, leg one-code of second-factor.sh).

    one-code.py rows       members (in a group the second factor is asked of) and people outside it, at a client bound to the levels flow with a minimum level (Z) and at one
                           without a minimum that asks for level 2 in the address (X): what is asked, and the level and references in both tokens

Clients Z (binding to the portal's levels flow plus a minimum level) and X (binding), and P (no binding) are KeycloakClient objects made by one-code.sh. Helpers come from realm-flow.py (same
environment). Output: PASS/FAIL lines. With OC_MEASURE=1 every row is also printed as a ROW line (what was asked, acr and amr of both tokens).
"""
import importlib.util, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("rf", os.path.join(HERE, "realm-flow.py"))
R = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(R)
from playwright.sync_api import sync_playwright

E = os.environ
Z, X, P = E.get("OC_Z", "oc-z"), E.get("OC_X", "oc-x"), E.get("OC_P", "oc-p")
LEVEL2 = E.get("OC_LEVEL2", "gold")
MEASURE = E.get("OC_MEASURE") == "1"
MISSING = "<missing>"


def claims(tok):
    if not tok:
        return None
    out = {}
    for name in ("id_token", "access_token"):
        c = R.jwt(tok[name])
        amr = c.get("amr", MISSING)
        out[name] = (c.get("acr", MISSING), sorted(amr) if isinstance(amr, list) else amr)
    return out


def row(label, tr, tok):
    c = claims(tok)
    if MEASURE:
        if c is None:
            R.say("ROW | %s | asked %s | no token" % (label, list(tr)))
        else:
            R.say("ROW | %s | asked %s | id acr=%s amr=%s | access acr=%s amr=%s" % (label, list(tr), c["id_token"][0], c["id_token"][1], c["access_token"][0], c["access_token"][1]))
    return c


def with_otp(c, acr):
    """The level is reached and the code is a reference of both tokens; the session of the earlier request may add its own reference to the list."""
    return c is not None and all(c[t][0] == acr and "otp" in c[t][1] and "pwd" in c[t][1] for t in ("id_token", "access_token"))


def V(ok, label, detail=""):
    """PASS or FAIL; what was asked and the claims are printed only for a FAIL."""
    R.verdict(ok, label, "" if ok else detail)


def both(c, acr, amr):
    return c is not None and all(c[t][0] == acr and c[t][1] == amr for t in ("id_token", "access_token"))


def asked(tr):
    return [t for t in tr if t in ("CODE", "KEY", "SET-UP-APP")]


class Who:
    def __init__(self, p):
        self.p = p
        self.gid = R.api("GET", "/group-by-path/admins")["id"]

    def person(self, app, member):
        u = R.fresh(app)
        if member:
            R.api("PUT", "/users/%s/groups/%s" % (R.uid(u), self.gid))
        return u


def cmd_rows():
    R.listen()
    with sync_playwright() as p:
        w = Who(p)

        def one(label, client, extra, app, member, before=None, again=None):
            br = R.Browser(p)
            u = w.person(app, member)
            if before:
                R.go(br, before[0], before[1], u)
            tr, tok = R.go(br, client, extra, u)
            c = row(label, tr, tok)
            res = [(tr, tok, c)]
            secret = getattr(br, "new_secret", None)
            if again is not None:
                tr2, tok2 = R.go(br, client, again, u)
                res.append((tr2, tok2, row(label + " (second request, same browser)", tr2, tok2)))
            br.close()
            return u, secret, res

        # 1. a member, with a code app, signs in fresh
        for name, client, extra in (("1a Z", Z, {}), ("1b X with level 2 in the address", X, {"acr_values": LEVEL2})):
            _, _, [(tr, tok, c)] = one("%s: member with a code app, fresh browser" % name, client, extra, True, True)
            V(asked(tr) == ["CODE"] and both(c, LEVEL2, ["otp", "pwd"]), "%s, a member with a code app: the code is asked once, level %s, references otp and pwd in both tokens" % (name, LEVEL2), "asked %s, %s" % (list(tr), c))
        # 2. a member without a code app: the set-up once; the next sign-in asks the code once
        br = R.Browser(p)
        u = w.person(False, True)
        tr, tok = R.go(br, Z, {}, u)
        c = row("2a Z: member without a code app, first sign-in", tr, tok)
        V(asked(tr) == ["SET-UP-APP"] and tok is not None, "Z, a member without a code app: the set-up is offered once", "asked %s" % list(tr))
        secret = getattr(br, "new_secret", None)
        br.close()
        br = R.Browser(p)
        tr, tok = R.go(br, Z, {}, u, secret=secret)
        c = row("2b Z: the same member, next sign-in (new browser)", tr, tok)
        V(asked(tr) == ["CODE"] and both(c, LEVEL2, ["otp", "pwd"]), "Z, the same member on the next sign-in: the code is asked once, level %s" % LEVEL2, "asked %s, %s" % (list(tr), c))
        br.close()
        # 3. the code is still asked where the sign-in did not give it: a second request in the same browser, and after a session at a client that is not bound
        _, _, [(tr, tok, c), (tr2, tok2, c2)] = one("3a Z: member", Z, {}, True, True, again={})
        V(asked(tr2) == ["CODE"] and with_otp(c2, LEVEL2), "Z, a member, a second request in the same browser: the code is asked once", "asked %s, %s" % (list(tr2), c2))
        _, _, [(tr, tok, c)] = one("3b Z: member after a session at P", Z, {}, True, True, before=(P, {}))
        V(asked(tr) == ["CODE"] and with_otp(c, LEVEL2), "Z, a member after a session at a client that is not bound: the code is asked once", "asked %s, %s" % (list(tr), c))
        # 4. people outside the group, as before
        for name, client, extra in (("4a Z", Z, {}), ("4b X with level 2 in the address", X, {"acr_values": LEVEL2})):
            _, _, [(tr, tok, c)] = one("%s: non-member with a code app" % name, client, extra, True, False)
            V(asked(tr) == ["CODE"] and both(c, LEVEL2, ["otp", "pwd"]), "%s, a person outside the group: the code is asked once, level %s" % (name, LEVEL2), "asked %s, %s" % (list(tr), c))
        _, _, [(tr, tok, c)] = one("4c Z: non-member without a code app", Z, {}, False, False)
        V(asked(tr) == ["SET-UP-APP"] and tok is not None, "Z, a person outside the group without a code app: the set-up is offered once", "asked %s" % list(tr))
        # 5. a member who gives the key in that step instead of the code
        br = R.Browser(p)
        u = w.person(True, True)
        br.ctx.clear_cookies()
        R.go(br, R.PORTAL, {}, u, nocode=True)
        tr, _ = R.go(br, R.PORTAL, {"kc_action": "webauthn-register"}, u)
        keys = R.n_of(u, "webauthn")
        row("5a member: a key is registered", tr, None)
        V(keys == 1, "a member registers a key", "asked %s, keys %d" % (list(tr), keys))
        br.ctx.clear_cookies()
        tr, tok = R.go(br, Z, {}, u, prefer="key")
        c = row("5b Z: member signs in with the key instead of the code", tr, tok)
        V(asked(tr) == ["KEY"] and c is not None and both(c, LEVEL2, c["id_token"][1]) and "CALLBACK" in tr, "Z, a member who gives the key: it is asked once, level %s" % LEVEL2, "asked %s, %s" % (list(tr), c))
        br.close()


def main():
    c = sys.argv[1]
    if c == "rows":
        cmd_rows()
    else:
        sys.exit("unknown command")
    sys.exit(R.FAILS)


main()
