#!/usr/bin/env python3
"""Which sign-in steps would keycloak-config-kog 0.31.0 correct? Compares the declared settings with those Keycloak holds.

  kubectl get keycloakauthenticationexecutions.keycloak.ogen.krateo.io -A -o json > declared.json
  psql ... -f step-settings.sql > held.jsonl
  python3 -I step-settings-compare.py declared.json held.jsonl

Prints names of steps and settings, never a value. It changes nothing.
Exit 0: nothing would be corrected. 1: something would be, or a step could not be compared. 2: the input is unusable.
The rule is 0.31.0's: only DECLARED settings count, and an empty value equals a missing one. A setting that Keycloak describes as secret is
skipped by 0.31.0 but not here, so this list can be longer than what is really corrected, never shorter.
"""
import hashlib, json, sys

def sha(v):
    return hashlib.sha256(v.encode()).hexdigest() if v else ""

def main(declared, held):
    try:
        items = json.load(open(declared))["items"]
        rows = [json.loads(l) for l in open(held) if l.strip()]
    except (OSError, ValueError, KeyError) as e:
        print("UNUSABLE INPUT:", e); return 2
    if not items or not any(r["key"] for r in rows):
        print(f"UNUSABLE INPUT: {len(items)} declared steps, {len(rows)} rows from Keycloak; an empty side proves nothing"); return 2
    live = {}
    for r in rows:
        s = live.setdefault((r["realm"], r["flow"], r["provider"]), {"attached": False, "keys": {}})
        s["attached"] = s["attached"] or r["attached"]
        if r["key"]:
            s["keys"].setdefault(r["key"], set()).add(r["sha"])
    n = dict(compared=0, equal=0, different=0, notfound=0, noconfig=0, ambiguous=0)
    for i in sorted(items, key=lambda i: (i["metadata"]["namespace"], i["metadata"]["name"])):
        spec, name = i["spec"], i["metadata"]["namespace"] + "/" + i["metadata"]["name"]
        if spec.get("subFlow") or spec.get("config") is None:
            n["noconfig"] += 1; continue
        where = f'{name} (realm {spec.get("realm")}, flow "{spec.get("flowAlias")}", step {spec.get("provider")})'
        s = live.get((spec.get("realm"), spec.get("flowAlias"), spec.get("provider")))
        if s is None:
            n["notfound"] += 1; print("NOT IN KEYCLOAK ", where); continue
        if any(len(v) > 1 for v in s["keys"].values()):
            n["ambiguous"] += 1; print("SAME STEP TWICE ", where, "- compare by hand"); continue
        n["compared"] += 1
        got = {k: next(iter(v)) for k, v in s["keys"].items()}
        diff = sorted(k for k, v in spec["config"].items() if sha(v) != got.get(k, ""))
        if not diff and s["attached"]:
            n["equal"] += 1; continue
        n["different"] += 1
        print("WOULD BE CORRECTED", where)
        print("    settings that differ:", ", ".join(diff) or "none, but no settings are attached in Keycloak")
        extra = sorted(k for k, v in got.items() if v and k not in spec["config"])
        if extra:
            print("    ONLY IN KEYCLOAK, and the correction may drop them:", ", ".join(extra))
    print("SUMMARY declared={} with-settings-compared={compared} equal={equal} different={different} not-in-keycloak={notfound} same-step-twice={ambiguous} without-settings={noconfig}".format(len(items), **n))
    if not n["compared"]:
        print("Nothing was compared: this is not a clean result."); return 2
    return 1 if n["different"] or n["notfound"] or n["ambiguous"] else 0

if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    sys.exit(main(*sys.argv[1:]))
