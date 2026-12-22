#!/usr/bin/env python3
"""Read-only check before stepUpLadder.realmFlowSecurityKeys is switched on: how many clients of a realm are still bound to the OLD step-up flow?

Asks Keycloak (GET /admin/realms/{realm}/authentication/flows and /clients, paged) which clients have authenticationFlowBindingOverrides.browser
equal to the id of the flow with the given alias. Prints the number and the client ids only (no secrets, no tokens). Expected: 0.
The bearer token comes from the environment (KEYCLOAK_TOKEN); the script writes nothing.

  KEYCLOAK_TOKEN=... python3 hack/check-old-flow-clients.py --url https://keycloak.example.com --realm krateo --alias krateo-portal-stepup
"""
import argparse, json, os, sys, urllib.parse, urllib.request


def get(url, token):
    r = urllib.request.Request(url, headers={"Authorization": "Bearer " + token, "Accept": "application/json"})
    with urllib.request.urlopen(r, timeout=30) as x:
        return json.load(x)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--realm", required=True)
    ap.add_argument("--alias", required=True, help="alias of the OLD step-up flow (stepUpLadder.flowAlias)")
    a = ap.parse_args()
    token = os.environ.get("KEYCLOAK_TOKEN")
    if not token:
        sys.exit("set KEYCLOAK_TOKEN")
    base = f"{a.url.rstrip('/')}/admin/realms/{urllib.parse.quote(a.realm)}"
    flows = [f for f in get(f"{base}/authentication/flows", token) if f["alias"] == a.alias]
    if not flows:
        print("0 clients: the flow does not exist (nothing can be bound to it)")
        return
    fid = flows[0]["id"]
    found, first = [], 0
    while True:
        page = get(f"{base}/clients?first={first}&max=100", token)
        found += [c["clientId"] for c in page if (c.get("authenticationFlowBindingOverrides") or {}).get("browser") == fid]
        if len(page) < 100:
            break
        first += 100
    print(f"{len(found)} clients are bound to the old flow {a.alias}")
    for c in sorted(found):
        print(c)
    sys.exit(1 if found else 0)


main()
