#!/usr/bin/env python3
"""Offline test (no Keycloak) of the loading and the counting logic of hack/e2e/existing-accounts.py: the module loads, every row of ROWS is a function,
a row that checks nothing counts zero, a row that prints counts its lines, the report names RAN and SKIPPED per row and provider, and the exit status rules hold.
Usage: python3 hack/e2e/test-existing-accounts-report.py"""
import importlib.util, io, os, sys, tempfile, contextlib

os.environ["STATE"] = tempfile.mkdtemp(prefix="ea-test-")
os.environ["PROVIDERS"] = "up-oidc:oidc,up-saml:saml"
spec = importlib.util.spec_from_file_location("ea", os.path.join(os.path.dirname(os.path.abspath(__file__)), "existing-accounts.py"))
ea = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ea)

bad = []


def check(ok, msg):
    print(("ok    " if ok else "FAIL  ") + msg)
    if not ok:
        bad.append(msg)


check(all(callable(f) for f in ea.ROWS.values()) and "x" in ea.ROWS, "the module loads and every row in ROWS is a function (%s)" % " ".join(sorted(ea.ROWS)))
check(all(r in ea.ROW_SCOPE for r in ea.ROWS), "every row has a sentence saying where it applies")


class Ctx:
    def __init__(self, alias):
        self.alias, self.label = alias, "[t]"


def run(name, fn, alias):
    with contextlib.redirect_stdout(io.StringIO()):
        ea.guarded(name, fn, Ctx(alias))


run("i", lambda c: None, "up-saml")
run("i", lambda c: ea.passfail("R", "one", True) or ea.fact("two") or ea.passfail("R", "three", False), "up-oidc")
fails0 = ea.FAILS
check(ea.CHECKS == {("i", "up-saml"): 0, ("i", "up-oidc"): 3}, "a row that returns at once counts 0 checks, one that prints three lines counts 3 (%s)" % ea.CHECKS)
check(fails0 == 1, "the failing line was counted as a failure (%d)" % fails0)
run("q", lambda c: 1 / 0, "up-oidc")
check(ea.CHECKS[("q", "up-oidc")] == 1 and ea.FAILS == 2, "a row that crashes counts as one check and one failure")

P = [("up-oidc", "oidc"), ("up-saml", "saml")]
lines, silent = ea.row_report({("i", "up-oidc"): 3}, ["i", "j"], P, "R")
check(lines[0].startswith("RAN 3 checks: row i for up-oidc"), "the report says RAN with the number")
check(lines[1].startswith("SKIPPED row i for up-saml") and "OIDC provider only" in lines[1], "the report says SKIPPED for the provider that checked nothing, with where the row applies")
check(silent == ["j"], "a row that ran for no provider is named (%s)" % silent)
check(ea.exit_status(0, ["j"], True) == 90, "named rows that ran nowhere and no failure: status 90")
check(ea.exit_status(3, ["j"], True) == 3, "with failures the status stays the number of failures")
check(ea.exit_status(500, [], True) == 89, "the number of failures is capped at 89")
check(ea.exit_status(0, [], True) == 0, "all rows ran, no failure: 0")
check(ea.exit_status(5, ["j"], False) == 5 and ea.exit_status(0, ["j"], False) == 0, "without the switch the status is the number of failures, as before")
sys.exit(1 if bad else 0)
