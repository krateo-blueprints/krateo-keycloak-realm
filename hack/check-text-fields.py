#!/usr/bin/env python3
"""CI gate: text fields are checked and quoted.

  inside   a text with line breaks and quotes in one field at a time (the schema is skipped, so the templates are what is tested) renders the same
           objects as the ordinary text, apart from that text and the object names made from it.
  whole    a text that YAML would lose or change stops the render, naming its key: it never leaves a list or a map out. Every printable text
           arrives exactly as given, with the schema on.
  schema   names, Secret keys, client ids and URLs refuse a control character and accept what is valid today (upper case, wildcards, "+", a client id that is a URL).
  source   a template line that writes a value quotes it or writes it with toJson (numbers, booleans and the chart's own constants apart); toYaml is for the chart's own constants.
Usage: hack/check-text-fields.py [CHART_DIR]   (from the repo root; needs helm >= 3.16 and pyyaml)
"""
import copy, json, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import yaml

CHART = Path(sys.argv[1] if len(sys.argv) > 1 else "helm/krateo-keycloak-realm")
errors = []
AWKWARD = "\"\n---\nz: 'z'\u2028- #"  # a quote, line ends (U+2028 is one in YAML), a document separator, a key, a list item, a comment
G = "keycloak.ogen.krateo.io/v1alpha1/"
APIS = ["oidc.authn.krateo.io/v1alpha1/OIDCConfig", "external-secrets.io/v1/ExternalSecret", "generators.external-secrets.io/v1alpha1/Password", "identity.krateo.io/v1alpha1/GroupMembership", "identity.krateo.io/v1alpha1/UserLifecycle"] + [G + k + "Configuration" for k in (
            "KeycloakUserGroupMembership", "KeycloakClientDefaultClientScope", "KeycloakClientFlowBinding", "KeycloakRealmFlowBinding", "KeycloakRequiredAction",
            "KeycloakAuthenticationFlow", "KeycloakAuthenticationExecution", "KeycloakIdentityProvider", "KeycloakIdentityProviderMapper", "KeycloakSubGroup")]

VALUES = {
    "configuration": {"name": "conf", "tokenSecret": {"name": "tok", "key": "tkey"}},
    "realm": {"name": "krateo", "displayName": "disp", "loginTheme": "login", "emailTheme": "mail", "accountTheme": "acct",
              "attributes": {"acr.loa.map": "{\"1\":1,\"2\":2}", "attrkey": "attrvalue"}, "events": {"listeners": ["listener"]},
              "smtp": {"enabled": True, "host": "smtphost", "from": "from@example.com", "fromDisplayName": "fromname", "replyTo": "reply@example.com",
                       "authType": "token", "token": {"url": "https://token.example.com", "clientId": "smtpclient", "scope": "smtpscope"},
                       "credentialsSecret": {"name": "smtpsecret", "userKey": "userkey", "clientSecretKey": "cskey",
                                             "externalSecret": {"enabled": True, "secretStoreRef": {"name": "store"}, "username": {"key": "ukey", "property": "uprop"},
                                                                "clientSecret": {"key": "ckey", "property": "cprop"}}}}},
    "groups": [{"name": "admins", "attributes": {"gkey": ["gvalue"]}, "children": [{"name": "child", "attributes": {"ckey2": ["cvalue"]}}]}, {"name": "closed"}],
    "groupsClosedToIdentityProviders": ["closed"],
    "users": [{"username": "ada", "firstName": "Ada", "lastName": "Lovelace", "email": "ada@example.com", "groups": ["admins"], "lifecycle": "Active",
               "generatedPassword": {"enabled": True, "secretName": "pwsecret"}},
              {"username": "gone", "deactivated": True}],
    "userProfile": {"attributes": [{"name": "dept", "displayName": "Department", "permissions": {"view": ["admin"], "edit": ["admin"]},
                                    "annotations": {"note": "annotation"}, "validations": {"options": {"options": ["option"]}}}]},
    "parentClient": {"clientId": "portal", "name": "Portalname", "rootUrl": "https://root.example.com", "baseUrl": "/base", "groupsClaim": "claimname",
                     "redirectUris": ["https://portal.example.com/auth"], "webOrigins": ["https://origin.example.com"], "postLogoutRedirectUris": "https://out.example.com"},
    "clients": [{"clientId": "relying", "name": "Relyingname", "redirectUris": ["https://rp.example.com/cb"], "webOrigins": ["https://rporigin.example.com"],
                 "postLogoutRedirectUris": "https://rpout.example.com", "groupsClaim": "rpclaim", "backchannelLogout": {"url": "https://back.example.com"},
                 "secret": {"name": "rpsecret", "key": "rpkey"}, "stepUp": {"acr": "2"}}],
    "publicClients": [{"clientId": "cli", "name": "Cliname", "redirectUris": ["https://cli.example.com/cb"], "webOrigins": ["https://cliorigin.example.com"], "stepUp": True,
                       "oidcConfig": {"enabled": True, "name": "cliconfig", "redirectURI": "https://cli.example.com/cb", "allowedGroups": ["admins"], "listed": True, "additionalScopes": "cliscope",
                                      "graphics": {"displayName": "Clibutton", "icon": "cliicon", "backgroundColor": "clicolor", "textColor": "clitext", "displayNameKey": "clibuttonkey"}}}],
    "identityLifecycle": {"enabled": True, "clientId": "lifecycle", "secret": {"name": "ilsecret", "key": "ilkey"}, "baseURL": "http://kc.example.com", "roleClientId": "roleclient",
                          "roles": ["manage-users"], "extraDefaultClientScopes": ["extrascope"]},
    "groupsClient": {"enabled": True, "clientId": "groupsvc", "secret": {"name": "gcsecret", "key": "gckey"}},
    "eventsReaderClient": {"enabled": True, "clientId": "eventsvc", "secret": {"name": "ecsecret", "key": "eckey"}},
    "peopleClient": {"enabled": True, "clientId": "peoplesvc", "secret": {"name": "pcsecret", "key": "pckey"}, "extraDefaultClientScopes": ["peoplescope"],
                     "roleClientId": "realm-management", "roles": ["view-users"]},
    "ideClient": {"enabled": True, "clientId": "ideclient", "name": "Idename", "redirectUris": ["http://localhost:*"]},
    "hermesClient": {"enabled": True, "clientId": "hermesclient", "name": "Hermesname"},
    "emailActionsClient": {"clientId": "emailclient", "name": "Emailname", "redirectUris": ["https://mail.example.com/login"]},
    "agentRegistration": {"enabled": True, "trustedClientHosts": ["trusted.example.com"]},
    "mcp": {"audience": "https://mcp.example.com"},
    "stepUpLadder": {"enabled": True, "realmFlow": True, "flowAlias": "ladderalias", "realmFlowAlias": "realmalias"},
    "oidcConfig": {"name": "oidcname", "keycloakUrl": "https://auth.example.com", "discoveryUrl": "https://disco.example.com", "tlsCA": {"name": "authority", "key": "authoritykey"}, "allowedGroups": ["admins"], "additionalScopes": "morescope",
                   "stepUp": {"acrValues": ["2"], "maxAge": "5m"},
                   "graphics": {"displayName": "Button", "icon": "iconname", "backgroundColor": "bgcolor", "textColor": "fgcolor", "displayNameKey": "buttonkey"}},
    "identityProviders": [
        {"alias": "up", "providerId": "oidc", "displayName": "Upname", "firstBrokerLoginFlowAlias": "firstflow", "clientSecretRef": {"name": "upsecret", "key": "upkey"},
         "oidc": {"clientId": "upclient", "issuer": "https://issuer.example.com", "authorizationUrl": "https://a.example.com", "tokenUrl": "https://t.example.com", "defaultScope": "upscope"},
         "config": {"cfgkey": "cfgvalue"},
         "mappers": [{"name": "mapper", "type": "oidc-advanced-group-idp-mapper", "group": "admins", "claims": [{"key": "claimkey", "value": "claimvalue"}], "config": {"mkey": "mvalue"}}]}],
}
# fields that several values must agree on, or that a check of the chart reads: their text is replaced everywhere it appears
SHARED = {"groups[0].name", "groups[1].name", "groupsClosedToIdentityProviders[0]", "configuration.name"}


def leaves(o, path=""):
    if isinstance(o, dict):
        for k, v in o.items():
            yield from leaves(v, f"{path}.{k}" if path else k)
    elif isinstance(o, list):
        for i, v in enumerate(o):
            yield from leaves(v, f"{path}[{i}]")
    elif isinstance(o, str):
        yield path, o


def put(values, path, text):
    out = copy.deepcopy(values)
    parts = re.findall(r"[^.\[\]]+|\[\d+\]", path)
    node = out
    for p in parts[:-1]:
        node = node[int(p[1:-1]) if p[0] == "[" else p]
    p = parts[-1]
    node[int(p[1:-1]) if p[0] == "[" else p] = text
    return out


def swap(o, a, b):
    if isinstance(o, dict):
        return {k: swap(v, a, b) for k, v in o.items()}
    if isinstance(o, list):
        return [swap(v, a, b) for v in o]
    return b if o == a else o


work = Path(tempfile.mkdtemp(prefix="text-fields-"))
chart = work / "chart"
shutil.copytree(CHART, chart)
cy = chart / "Chart.yaml"
cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))


def render(values, schema=False):
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".yaml", dir=work, delete=False) as f:
        f.write(re.sub("[\x7f-\x9f\u2028\u2029\ufffe]", lambda m: "\\u%04x" % ord(m[0]), json.dumps(values, ensure_ascii=False)))
    args = ["helm", "template", "r", str(chart), "-n", "example", "-f", f.name] + [x for a in APIS for x in ("--api-versions", a)]
    p = subprocess.run(args + ([] if schema else ["--skip-schema-validation"]), capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr.strip()


def objects(text):
    return [d for d in yaml.load_all(text, getattr(yaml, "CSafeLoader", yaml.SafeLoader)) if d]


def shape(docs, names):
    """The objects with the text put back to the plain one, without object names (they are made from the text: folded, cut or hashed)."""
    forms = [AWKWARD] + [f(AWKWARD) for f in (lambda t: json.dumps(t)[1:-1], lambda t: re.sub(r"[_ ]", "-", t.lower()))]

    def walk(o):
        if isinstance(o, dict):
            return {walk(k): walk(v) for k, v in o.items()}
        if isinstance(o, list):
            return [walk(v) for v in o]
        if isinstance(o, str):
            given = o
            for f in forms:
                o = o.replace(f, "")
            if given in names or o in names:
                return "(a name)"
        return o
    return sorted(json.dumps(walk(d), sort_keys=True) for d in docs)


def names_of(docs):
    return {d["metadata"]["name"] for d in docs}


try:
    rc, out, err = render(VALUES, schema=True)
    if rc:
        sys.exit(f"::error::the ordinary render failed: {err[:600]}")
    base = objects(out)
    all_leaves = list(leaves(VALUES))
    # not a text of its own: the realm name (ids are hashed from it), an enumeration, a pattern the chart computes with, or a value a check of the chart must be able to read
    FIXED = re.compile(r"(^realm\.name$|\.permissions\.|\.type$|authType$|providerId$|acr\.loa\.map|stepUp\.|roles\[|peopleClient\.roleClientId|deletionPolicy|publicClients\[0\]\.(redirectUris|oidcConfig\.redirectURI)|emailVerified|identityProviders\[0\]\.alias|allowedGroups|mappers\[0\]\.group|users\[\d\]\.(groups|username)|parentClient\.redirectUris)")
    fields = [(p, v) for p, v in all_leaves if not FIXED.search(p)]

    # inside: all fields in one render; only when that is not clean, one render for each field, to name it
    def inside(items):
        path = items[0][0] if len(items) == 1 else "all fields"
        vals = VALUES
        for p, plain in items:
            vals = swap(vals, plain, plain + AWKWARD) if p in SHARED else put(vals, p, plain + AWKWARD)
        rc, out, err = render(vals)
        if rc:
            return f"inside: {path}: the render failed: {err[:260]}"
        try:
            docs = objects(out)
        except yaml.YAMLError as e:
            return f"inside: {path}: the render is not valid YAML: {str(e)[:200]}"
        names = names_of(base) | names_of(docs)
        a, b = shape(base, names), shape(docs, names)
        if a != b:
            diff = [x for x in b if x not in a][:1]
            return f"inside: {path}: the objects differ by more than the text: {diff[0][:300] if diff else 'objects are missing'}"

    together = inside(fields)
    if together:
        with ThreadPoolExecutor(4) as ex:
            errors += [e for e in ex.map(lambda i: inside([i]), fields) if e] or [together]

    # whole
    def stops(item):
        path, plain, c = item
        rc, _, err = render(put(VALUES, path, plain + c))
        top = path.split("[")[0]
        if rc == 0 or "cannot be written as YAML: check its text for control characters" not in err or top not in err:
            return f"whole: {path} with {c!r}: expected the render to stop naming {top}, got rc={rc} {err[:200]}"

    PLACES = ["realm.displayName", "realm.events.listeners[0]", "groups[0].attributes.gkey[0]", "groups[0].name", "users[0].groups[0]", "parentClient.redirectUris[0]", "clients[0].redirectUris[0]",
              "identityLifecycle.roles[0]", "oidcConfig.allowedGroups[0]", "oidcConfig.stepUp.acrValues[0]", "identityProviders[0].config.cfgkey", "userProfile.attributes[0].permissions.edit[0]", "users[0].lifecycle", "agentRegistration.trustedClientHosts[0]",
              "groupsClosedToIdentityProviders[0]", "peopleClient.roles[0]", "peopleClient.roleClientId", "peopleClient.extraDefaultClientScopes[0]"]
    known = dict(all_leaves)
    jobs = [(p, known[p], "\x7f") for p in PLACES] + [("realm.displayName", "disp", c) for c in ("\x80", "\u0085", "\ufffe")]
    with ThreadPoolExecutor(4) as ex:
        errors += [e for e in ex.map(stops, jobs) if e]
    rc, _, err = render(put(VALUES, "realm.attributes", {"acr.loa.map": VALUES["realm"]["attributes"]["acr.loa.map"], "a\x7f": "b"}))
    if rc == 0 or "realm.attributes.a key cannot be written as YAML" not in err:
        errors.append(f"whole: a key with a control character: rc={rc} {err[:200]}")
    printable = "Città d'Italia, \"è così\": 100% — {{ .x }} #1\nseconda riga\t€ 😀 \u2028 fine"
    want = {"realm.displayName": ("KeycloakRealm", "displayName"), "groups[0].attributes.gkey[0]": ("KeycloakGroup", "attributes"), "clients[0].name": ("KeycloakClient", "name")}
    vals = VALUES
    for p in want:
        vals = put(vals, p, printable)
    rc, out, err = render(vals, schema=True)
    got = json.dumps([d["spec"].get(f) for d in (objects(out) if rc == 0 else []) for k, f in want.values() if d["kind"] == k])
    if rc or got.count(json.dumps(printable)) != len(want):
        errors.append(f"whole: a printable text did not arrive exactly in {sorted(want)}: rc={rc} {err[:300]}")

    # schema
    CHECKED = [p for p, _ in fields if re.search(r"(clientId|roleClientId|[uU]rl|URL|redirectUris\[0\]|redirectURI|webOrigins\[0\]|postLogoutRedirectUris|configuration\.name|(tokenSecret|tlsCA)\.(name|key)|"
                                                 r"[sS]ecret\.(name|key)|(user|clientSecret)Key|secretStoreRef\.name|lifecycle|trustedClientHosts\[0\])$", p) and "externalSecret.clientSecret" not in p]
    vals = {**VALUES, "resourceGroup": "keycloak.example.org\x01"}
    for p in CHECKED + ["parentClient.redirectUris[0]", "peopleClient.roleClientId"]:
        vals = put(vals, p, known[p] + "\x01")
    rc, _, err = render(vals, schema=True)
    for p in CHECKED + ["parentClient.redirectUris[0]", "peopleClient.roleClientId", "resourceGroup"]:
        pointer = "/" + re.sub(r"\[(\d+)\]", r"/\1", p).replace(".", "/")
        if rc == 0 or f"'{pointer}'" not in err:
            errors.append(f"schema: {p}: a control character is not refused")
    vals = VALUES
    for p, v in {"clients[0].clientId": "https://RP.example.com/saml metadata", "clients[0].redirectUris[0]": "https://*.example.com/*", "clients[0].webOrigins[0]": "+",
                 "clients[0].postLogoutRedirectUris": "+", "parentClient.rootUrl": "${authBaseUrl}", "configuration.name": "a.b-c.d", "configuration.tokenSecret.key": "Tok_en.key",
                 "clients[0].secret.name": "", "clients[0].secret.key": ""}.items():
        vals = put(vals, p, v)
    rc, _, err = render(vals, schema=True)
    if rc:
        errors.append(f"schema: values that are valid are refused: {err[:400]}")

    # source
    PLAIN_KEYS = set("""enabled editUsernameAllowed internationalizationEnabled registrationAllowed resetPasswordAllowed verifyEmail loginWithEmailAllowed
        actionTokenGeneratedByAdminLifespan rememberMe ssoSessionIdleTimeoutRememberMe ssoSessionMaxLifespanRememberMe offlineSessionMaxLifespanEnabled offlineSessionMaxLifespan eventsEnabled
        eventsExpiration adminEventsEnabled adminEventsDetailsEnabled emailVerified listed priority executions configured length digits symbols noUpper lower upper body maxLength expireDays
        rotateSeconds generation problem""".split())
    CONSTANT = re.compile(r"""(\$?\.|\$root\.|\$?\.root\.)?(Release\.(Namespace|Name|Service)|Chart\.\w+.*)$|\$st\.(req|provider)$|\$m\.(name|mapper)$|\$p\.provider$|\$crt$|ternary "[A-Z]\w+" "[A-Z]\w+" """)
    for f in sorted((CHART / "templates").iterdir()):
        text = re.sub(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", lambda m: "\n" * m[0].count("\n"), f.read_text(), flags=re.S)
        for n, line in enumerate(text.split("\n"), 1):
            m = re.match(r"\s*(?:- )?([\w./-]+|\{\{ .*? \}\}): (.*\{\{ .*)$", line)
            if m and not line.lstrip().startswith(("{{", "#")) and m[1] not in PLAIN_KEYS:
                for e in re.findall(r"\{\{ (.*?) \}\}", m[2]):
                    if not (e.endswith("quote") or e.startswith("toJson ") or CONSTANT.match(e) or m[2].startswith("{{ if ") or (m[1] == "kind" and e == ".")) and "| quote }}" not in m[2]:
                        errors.append(f"source: {f.name}:{n}: {m[1]} is written without quote: {e[:80]}")
        for e in re.findall(r"\{\{-? ([^}]*?\btoYaml\b[^}]*?) -?\}\}", text):
            if e not in ("toYaml $default.groups | nindent 4", "toYaml $out") and "$yaml" not in e and "fromYaml" not in e and "kr.lvWaitFor" not in e:
                errors.append(f"source: {f.name}: a value is written with toYaml: use toJson on one line: {e[:80]}")
finally:
    shutil.rmtree(work, ignore_errors=True)

for e in errors:
    print("::error::" + e)
if errors:
    sys.exit(1)
print(f"text fields: {len(fields)} fields keep their text inside {len(base)} objects; {len(jobs) + 1} texts YAML cannot carry stop the render; {len(CHECKED) + 3} fixed shapes are checked by the schema")
