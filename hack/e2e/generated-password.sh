#!/usr/bin/env bash
# Kind end-to-end of users[].generatedPassword: a password generated INSIDE the cluster for an account that a program signs in with.
#
#   KOG_VERSION=0.27.0 KC_CHART_VERSION=0.13.0 OASGEN_VERSION=1.17.0 hack/e2e/generated-password.sh
#
# THIS chart (the working tree) is upgraded, without --reuse-values, over a release installed from the published chart 0.22.0 (its values),
# next to Keycloak 26.8.3, the published keycloak-config-kog, External Secrets Operator, authn, snowplow and oasgen-provider. Checked, with real
# sign-ins (a headless Chromium through the TLS front of Keycloak, and password grants for the many repeated ones):
#   G  the Secret (keys username and password, a label), the generated password's character classes, a browser sign-in that meets no other page
#   R  rotation: generation raised, the SAME Secret holds a new password, Keycloak is given it, the old one is refused, the time between
#   A  rotation by itself: rotateEvery, ESO regenerates, the KOG pushes the changed Secret
#   N  an upgrade that does not touch generation does not touch the password
#   U  another field of the account changed without a new generation (recorded)
#   E  expiry: the credential's age is moved back past realm.passwordPolicy.expireDays (database), the sign-in stops at a new-password page;
#      raising generation makes the account sign in again
#   X  an account that already exists in Keycloak with a password of its own (recorded, then generation raised)
#   D  refusals     O  the option switched off, and on again     P  no password anywhere, with a positive control
# B records, with fixture users, what the KOG does with a changed credential (the facts the rotation design rests on).
# Every credential is generated inside this script, kept in files of mode 0600 and never printed.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.12.0} KOGV=${KOG_VERSION:-0.27.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-gen-password
OUT=$(mkdir -p "${OUT:-./out}" && cd "${OUT:-./out}" && pwd)
WK=$(mktemp -d); KCFG=$(mktemp)
export HELM_CONFIG_HOME=$WK/helm/config HELM_CACHE_HOME=$WK/helm/cache HELM_DATA_HOME=$WK/helm/data
kc() { kubectl --kubeconfig "$KCFG" "$@"; }
hm() { helm --kubeconfig "$KCFG" "$@"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
step() { echo; echo "== $(date -u +%H:%M:%SZ) $* =="; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
KC_PUBLIC_URL=https://keycloak.example.com
KC_URL=http://keycloak-service.keycloak-system.svc.cluster.local:8080
LOCAL=http://127.0.0.1:18080
AUTHN_LOCAL=http://127.0.0.1:18082
NS=krateo-system
REALM=gp
REL=gp
CALLBACK=http://127.0.0.1:65500/callback
CLIENT=gp-portal
PF_PIDS=()
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${PF_PIDS[@]}"; do kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get keycloakrealm,keycloakuser,externalsecrets.external-secrets.io,passwords.generators.external-secrets.io -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(realm|user)-controller$'); do
      kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
    kc -n $NS logs deploy/authn --tail=300 > "$OUT/authn.log" 2>&1
    kc -n $NS logs deploy/oasgen-provider --tail=300 > "$OUT/oasgen.log" 2>&1
    kc -n $NS logs deploy/snowplow --tail=300 > "$OUT/snowplow.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
  fi
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  df -h / | tail -1
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

step "kind cluster (oasgen $OASGENV, authn $AUTHNV, snowplow $SNOWV)"
echo "start $(now) load: $(uptime); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

step "pull charts"
mkdir -p $WK/pull && cd $WK/pull
: > $OUT/versions.txt
pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts
pull $P/oasgen-provider-crds $OASGENV; pull $P/oasgen-provider $OASGENV
pull $P/authn-crds $AUTHNV; pull $P/authn $AUTHNV
pull $P/snowplow-crds $SNOWV; pull $P/snowplow $SNOWV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/external-secrets/charts/external-secrets $ESOV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
# This chart (the working tree), packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$CHART" $WK/realm-src
sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/realm-src/Chart.yaml && rm -f $WK/realm-src/Chart.yaml.bak
hm package $WK/realm-src -d $WK/pull > /dev/null && echo "krateo-keycloak-realm 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
CHARTTGZ=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz

step "namespaces, ESO"
kc create ns krateo-system >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets $ESOV" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak $KCCHARTV (operator + keycloak charts)"
# credentials are generated and piped straight into Secrets: never echoed, never held by this shell
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f $HERE/fixtures/postgres.yaml >/dev/null
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-$KCCHARTV.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator $KCCHARTV: $KCIMG" | tee -a $OUT/versions.txt
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
# hostname-backchannel-dynamic: the discovery document read through the in-cluster Service names in-cluster token and userinfo endpoints while the
# issuer and the browser-facing endpoints stay on the public hostname (authn reads it through oidcConfig.discoveryUrl).
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set-json 'keycloak.additionalOptions=[{"name":"hostname-backchannel-dynamic","value":"true"}]' \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt

step "authn $AUTHNV, snowplow $SNOWV, oasgen-provider $OASGENV"
openssl genrsa 2048 2>/dev/null | kc -n $NS create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
hm install authn-crds ./authn-crds-$AUTHNV.tgz -n $NS --wait > $WK/a1.log 2>&1 && pass "authn-crds" || { fail "authn-crds"; tail $WK/a1.log; exit 1; }
hm install authn ./authn-$AUTHNV.tgz -n $NS > $WK/a2.log 2>&1 && pass "authn chart" || { fail "authn chart"; tail $WK/a2.log; exit 1; }
kc -n $NS patch deploy authn --type json -p '[{"op":"add","path":"/spec/template/spec/containers/0/livenessProbe/initialDelaySeconds","value":90}]' >/dev/null 2>&1 || echo "(authn liveness patch n/a)"
kc -n $NS rollout status deploy/authn --timeout=600s >/dev/null && pass "authn Ready" || { fail "authn not Ready"; kc -n $NS get pods; kc -n $NS logs deploy/authn --tail=40; exit 1; }
hm install snowplow-crds ./snowplow-crds-$SNOWV.tgz -n $NS --wait > $WK/s1.log 2>&1 && pass "snowplow-crds" || { fail "snowplow-crds"; tail $WK/s1.log; exit 1; }
hm install snowplow ./snowplow-$SNOWV.tgz -n $NS --set service.type=ClusterIP \
  --set resources.limits.cpu=2 --set resources.limits.memory=2Gi --set resources.requests.cpu=1 --set resources.requests.memory=512Mi > $WK/s2.log 2>&1 \
  && pass "snowplow chart" || { fail "snowplow chart"; tail $WK/s2.log; exit 1; }
kc -n $NS rollout status deploy/snowplow --timeout=900s >/dev/null && pass "snowplow Ready" || { fail "snowplow not Ready"; kc -n $NS get pods; kc -n $NS logs deploy/snowplow --tail=40; exit 1; }
cat > $WK/oasgen-values.yaml <<YAML
rdc:
  env:
    URL_SNOWPLOW: http://snowplow.krateo-system.svc.cluster.local:8081
    URL_AUTHN: http://authn.krateo-system.svc.cluster.local:8082
  volumes:
    - name: authn-token
      projected:
        sources:
          - serviceAccountToken:
              audience: authn
              expirationSeconds: 3600
              path: token
  volumeMounts:
    - name: authn-token
      mountPath: /var/run/secrets/krateo.io/serviceaccount
      readOnly: true
YAML
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS -f $WK/oasgen-values.yaml --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

step "keycloak-config-kog $KOGV"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
waitfor 60 kc get crd keycloaksubgroups.keycloak.ogen.krateo.io && pass "KeycloakSubGroup CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods

step "port-forward to Keycloak and authn"
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
pf -n keycloak-system svc/keycloak-service 18080:8080 & PF_PIDS+=($!)
pf -n $NS svc/authn 18082:8082 & PF_PIDS+=($!)
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward Keycloak"; exit 1; }
waitfor 24 curl -fsS "$AUTHN_LOCAL/strategies" && pass "port-forward serves authn" || { fail "port-forward authn"; exit 1; }
# The public host is served by a real TLS proxy in the cluster in front of Keycloak (what an ingress is), port-forwarded to TLS_PORT here; the browser
# reaches it by name (--host-resolver-rules in browser-signin.py) and accepts the test certificate, so redirects to the public host are the browser's own.
KC_HOST=${KC_PUBLIC_URL#https://}; TLS_PORT=18443
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$KC_HOST" -addext "subjectAltName=DNS:$KC_HOST" -keyout $WK/tls.key -out $WK/tls.crt 2>/dev/null
kc -n keycloak-system create secret tls public-proxy-tls --cert=$WK/tls.crt --key=$WK/tls.key >/dev/null
kc -n keycloak-system apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: public-proxy-conf}
data:
  nginx.conf: |
    events {}
    http {
      server {
        listen 443 ssl;
        server_name $KC_HOST;
        ssl_certificate /tls/tls.crt;
        ssl_certificate_key /tls/tls.key;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_buffer_size 16k;
        proxy_buffers 8 16k;
        location / { proxy_pass http://keycloak-service.keycloak-system.svc.cluster.local:8080; }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: public-proxy}
spec:
  replicas: 1
  selector: {matchLabels: {app: public-proxy}}
  template:
    metadata: {labels: {app: public-proxy}}
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          args: [nginx, -c, /conf/nginx.conf, -g, "daemon off;"]
          ports: [{containerPort: 443}]
          volumeMounts: [{name: conf, mountPath: /conf}, {name: tls, mountPath: /tls}]
      volumes:
        - {name: conf, configMap: {name: public-proxy-conf}}
        - {name: tls, secret: {secretName: public-proxy-tls}}
---
apiVersion: v1
kind: Service
metadata: {name: public-proxy}
spec:
  selector: {app: public-proxy}
  ports: [{name: https, port: 443}]
YAML
kc -n keycloak-system rollout status deploy/public-proxy --timeout=300s >/dev/null && pass "TLS proxy for $KC_HOST in front of Keycloak" || { fail "TLS proxy"; kc -n keycloak-system logs deploy/public-proxy | tail -5; exit 1; }
pf -n keycloak-system svc/public-proxy $TLS_PORT:443 & PF_PIDS+=($!)
waitfor 24 curl -fsSk --connect-to "$KC_HOST:443:127.0.0.1:$TLS_PORT" "$KC_PUBLIC_URL/realms/master/.well-known/openid-configuration" && pass "the public host answers through the TLS proxy" || { fail "TLS proxy not answering"; exit 1; }
# The admin token is minted per call from the blueprint's bootstrap service account (60 s lifespan); never printed.
admin_token() {
  local id sec
  id=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }
api() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM$p" "$@"; }
rapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"; }
until_cmd() { local t=$1 s=$2; shift 2; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done; return 1; }
gen() { openssl rand -hex 16 | tr -d '\n'; }
KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt

# ---------------------------------------------------------------------------------------------------------------------------------
# From here on: the scenario. Passwords live only in files under $WK (mode 0600) and in Secrets; none is ever printed. Every sign-in is
# reported as a status (HTTP code or browser result) and a reason that Keycloak's error text gives, never a value.
umask 077
CALLBACK=http://127.0.0.1:65500/callback
CLIENT=gp-portal
PROBE=gp-probe
USER1=gp-monitor
POLICY_EXPIRE=90
export TZ=UTC

step "a real browser (headless Chromium through Playwright): installed, started"
python3 -m venv "$WK/venv" && "$WK/venv/bin/pip" install -q playwright > "$WK/pip.log" 2>&1 || { tail "$WK/pip.log"; fail "pip install playwright"; exit 1; }
SUDO=""; [ "$(id -u)" != 0 ] && SUDO=sudo
$SUDO "$WK/venv/bin/playwright" install-deps chromium > "$WK/pw-deps.log" 2>&1 || { tail -5 "$WK/pw-deps.log"; fail "playwright install-deps"; exit 1; }
"$WK/venv/bin/playwright" install chromium chromium-headless-shell > "$WK/pw-install.log" 2>&1 || { tail -5 "$WK/pw-install.log"; fail "playwright install chromium"; exit 1; }
"$WK/venv/bin/python" -I - > "$WK/pw-probe.log" 2>&1 <<'PY' && pass "headless Chromium installed and it starts" || { fail "the headless browser cannot start: $(tail -3 "$WK/pw-probe.log" | tr '\n' ' ')"; exit 1; }
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    b = p.chromium.launch(); pg = b.new_page(); pg.goto("data:text/html,<title>ok</title>"); assert pg.title() == "ok"; b.close()
PY
mkdir -p "$OUT/shots"; : > $WK/themes.txt
VERIFIER=$(openssl rand -hex 32)
bsi() { # bsi MODE ARGS...: the browser script; the password is read from a file, nothing secret is printed
  VERIFIER=$VERIFIER TLS_PORT=$TLS_PORT UPSTREAM_PORT=18080 PUBLIC=$KC_PUBLIC_URL UPSTREAM=http://upstream.invalid:1 REALM=$REALM CLIENT=$CLIENT REDIRECT=$CALLBACK MAIL=http://mail.invalid:1 \
    CODE_FILE=$WK/code THEMES_FILE=$WK/themes.txt SHOTS=$OUT/shots "$WK/venv/bin/python" -I -u "$HERE/browser-signin.py" "$@"
}
# browser USER PWFILE -> BROWSER=callback|loginerror|stuck-profile|stuck-other|stuck ; BROWSER_PAGES holds what the browser met besides the login form
browser() {
  local user=$1 pwf=$2
  rm -f $WK/code; BROWSER=stuck; BROWSER_PAGES=
  bsi signin $user $pwf > $WK/bsi.out 2>&1
  BROWSER=$(sed -n 's/^result=//p' $WK/bsi.out); [ -z "$BROWSER" ] && BROWSER=stuck
  BROWSER_PAGES=$(sed -n 's/^page=//p' $WK/bsi.out | grep -v '^login form' | tr '\n' ';' | cut -c1-300)
  [ "$BROWSER" = callback ] && [ ! -s $WK/code ] && BROWSER=stuck
  rm -f $WK/code
}
# password grant with the password from a file (curl reads it so it is not on a command line)
dg() {
  DG_CODE=$(curl -sS -o $WK/dg.json -w '%{http_code}' -X POST "$LOCAL/realms/$REALM/protocol/openid-connect/token" -d grant_type=password -d client_id=$PROBE \
    --data-urlencode "username=$1" --data-urlencode "password@$2" 2>/dev/null) || DG_CODE=000
  DG_WHY=$(jq -r '.error_description // .error // ""' $WK/dg.json 2>/dev/null)
  rm -f $WK/dg.json
}
secret_pw() { # secret_pw SECRET FILE: the Secret's password key into a 0600 file
  kc -n $NS get secret "$1" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d > "$2" 2>/dev/null; [ -s "$2" ]
}
dg_ok() { dg "$1" "$2"; [ "$DG_CODE" = 200 ]; }
ku() { kc -n $NS get keycloakuser.keycloak.ogen.krateo.io "$@"; }
ku_ready() { ku "$1" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type=="Ready")][0] | (.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:200])'; }
kcuid() { api GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
kcreds() { api GET "/users/$(kcuid $1)/credentials" | jq -c '[.[] | {type, userLabel, created: (.createdDate/1000|floor)}]'; }
RELV=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz
vset() { # vset IN OUT USERNAME KEY JSON: users[USERNAME].generatedPassword.KEY = JSON (JSON null removes the key; KEY "-" removes generatedPassword)
  python3 -I - "$@" <<'PY'
import sys, json, yaml
fin, fout, user, key, val = sys.argv[1:6]
v = yaml.safe_load(open(fin))
for u in v["users"]:
    if u["username"] == user:
        if key == "-":
            u.pop("generatedPassword", None)
        elif json.loads(val) is None:
            u["generatedPassword"].pop(key, None)
        else:
            u["generatedPassword"][key] = json.loads(val)
yaml.safe_dump(v, open(fout, "w"), default_flow_style=False)
PY
}

# ============================== the installation: chart 0.22.0's values, then this chart with the option on ==============================
step "chart 0.22.0 installed with its values (no generated password): the existing installation"
mkdir -p $WK/rel && hm pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm --version 0.22.0 -d $WK/rel > $WK/pull022.log 2>&1 && pass "pulled krateo-keycloak-realm 0.22.0" || { fail "pull 0.22.0"; cat $WK/pull022.log; exit 1; }
cat > $WK/v022.yaml <<YAML
realm:
  name: $REALM
  passwordPolicy:
    minLength: 12
    upperCase: 1
    lowerCase: 1
    digits: 1
    specialChars: 1
    notUsername: true
    notEmail: true
    history: 5
    expireDays: $POLICY_EXPIRE
configuration:
  name: keycloak-admin
userProfile:
  enabled: false
emailActionsClient:
  enabled: false
oidcConfig:
  enabled: false
parentClient:
  enabled: true
  clientId: $CLIENT
  name: Generated password portal
  redirectUris:
    - $CALLBACK
users:
  - username: gp-person
    firstName: Gen
    lastName: Person
    email: gp-person@example.com
    emailVerified: true
    groups: []
YAML
hm install $REL $WK/rel/krateo-keycloak-realm-0.22.0.tgz -n $NS -f $WK/v022.yaml > $WK/r0.log 2>&1 && pass "release $REL installed from chart 0.22.0" || { fail "0.22.0 install"; tail -20 $WK/r0.log; exit 1; }
until_cmd 120 5 kc -n $NS wait --for=condition=Ready keycloakrealm.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL --timeout=5s && pass "realm Ready" || { fail "realm not Ready"; exit 1; }
until_cmd 120 5 kc -n $NS wait --for=condition=Ready keycloakuser.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL --timeout=5s && pass "gp-person (no generated password) Ready" || { fail "user not Ready"; exit 1; }
# the probe client: a public client with the password grant, so a sign-in can be answered with a status and a reason (a fixture, through the admin API)
c=$(jq -n --arg c $PROBE '{clientId:$c,protocol:"openid-connect",publicClient:true,directAccessGrantsEnabled:true,standardFlowEnabled:false}' | api POST /clients --data-binary @- -o /dev/null -w '%{http_code}')
[ "$c" = 201 ] && pass "probe client $PROBE created (password grant)" || { fail "probe client: HTTP $c"; exit 1; }
KCLIENTS=$(api GET "/clients?clientId=$PROBE" | jq -r '.[0].id'); echo "probe client id ${KCLIENTS:0:8}..."

step "this chart (working tree) upgraded over it, WITHOUT --reuse-values, with the same values plus users[gp-monitor].generatedPassword"
cp $WK/v022.yaml $WK/v1.yaml
cat >> $WK/v1.yaml <<YAML
  # a program's account: names and an e-mail address are what the realm's user profile requires of every user, or the first sign-in stops at a profile page
  - username: $USER1
    firstName: Generated
    lastName: Monitor
    email: $USER1@example.com
    emailVerified: true
    groups: []
    generatedPassword:
      enabled: true
  # a second account that rotates by itself (rotateEvery) and one with no names and no e-mail address (what the first sign-in then meets)
  - username: gp-auto
    firstName: Generated
    lastName: Auto
    email: gp-auto@example.com
    emailVerified: true
    groups: []
    generatedPassword:
      enabled: true
      rotateEvery: 4m
  - username: gp-bare
    groups: []
    generatedPassword:
      enabled: true
YAML
hm get values $REL -n $NS -o yaml > $WK/rel-values-before.yaml
hm upgrade $REL $RELV -n $NS -f $WK/v1.yaml > $WK/r1.log 2>&1 && pass "helm upgrade (no --reuse-values) to this chart with the option on" || { fail "helm upgrade"; tail -20 $WK/r1.log; exit 1; }
SEC1=$(kc -n $NS get keycloakuser.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL -o json | jq -r --arg u $USER1 '.items[]|select(.spec.username==$u)|.spec.credentials[0].valueSecretRef.name')
OBJ1=$(ku -l app.kubernetes.io/instance=$REL -o json | jq -r --arg u $USER1 '.items[]|select(.spec.username==$u)|.metadata.name')
echo "KeycloakUser object $OBJ1, Secret $SEC1"
until_cmd 60 5 secret_pw $SEC1 $WK/pw1 && pass "the Secret $SEC1 exists with a password (ESO)" || { fail "Secret $SEC1 missing"; kc -n $NS get externalsecret,passwords.generators.external-secrets.io; kc -n $NS describe externalsecret $OBJ1-pw | tail -15; exit 1; }
until_cmd 60 5 kc -n $NS wait --for=condition=Ready keycloakuser.keycloak.ogen.krateo.io/$OBJ1 --timeout=5s && pass "KeycloakUser $OBJ1 Ready" || { fail "KeycloakUser $OBJ1: $(ku_ready $OBJ1)"; exit 1; }
SEC_KEYS=$(kc -n $NS get secret $SEC1 -o json | jq -c '.data|keys')
[ "$SEC_KEYS" = '["password","username"]' ] && [ "$(kc -n $NS get secret $SEC1 -o jsonpath='{.data.username}' | base64 -d)" = $USER1 ] && pass "G1: the Secret has exactly the keys username (the account) and password" || fail "G1: Secret keys $SEC_KEYS"
kc -n $NS get secret $SEC1 -o json | jq -e '.metadata.labels["krateo.io/generated-password"]=="true"' >/dev/null && pass "G1: the Secret carries the label krateo.io/generated-password=true" || fail "G1: label missing"
# the gp-person user and the realm were not touched by the upgrade
ku -l app.kubernetes.io/instance=$REL -o json | jq -r '.items[]|.spec.username+" "+((.status.conditions[]?|select(.type=="Ready")|.status))' | sort | tr '\n' ';'; echo

step "password policy: every character class is in the generated password (counted here, the value is not printed)"
pwcheck() { # pwcheck FILE -> prints "len=N lower=N upper=N digit=N symbol=N"
  python3 -I - "$1" <<'PY'
import sys
p = open(sys.argv[1]).read().strip()
print("len=%d lower=%d upper=%d digit=%d symbol=%d" % (len(p), sum(c.islower() for c in p), sum(c.isupper() for c in p), sum(c.isdigit() for c in p), sum(not c.isalnum() for c in p)))
PY
}
echo "generation 1: $(pwcheck $WK/pw1)"
pwcheck $WK/pw1 | python3 -I -c "import sys,re; d=dict(x.split('=') for x in sys.stdin.read().split()); sys.exit(0 if int(d['len'])>=12 and all(int(d[k])>=1 for k in ('lower','upper','digit','symbol')) else 1)" && pass "G2: the password meets length >= 12 and has a lower-case letter, an upper-case letter, a digit and a symbol" || fail "G2: a class is missing"
[ "$(cat $WK/pw1)" != "$USER1" ] && pass "G2: the password differs from the username (notUsername)" || fail "G2: password equals username"

step "G3: one real browser sign-in with the generated password (the page asks for nothing else)"
browser $USER1 $WK/pw1
[ "$BROWSER" = callback ] && [ -z "$BROWSER_PAGES" ] && pass "G3: the browser signed $USER1 in with the generated password and reached the client callback; no page besides the login form (pages met: ${BROWSER_PAGES:-none})" || fail "G3: browser result $BROWSER ($BROWSER_PAGES)"
dg_ok $USER1 $WK/pw1 && pass "G3: the password grant with it answers 200" || fail "G3: password grant $DG_CODE $DG_WHY"
echo "Keycloak credentials of $USER1: $(kcreds $USER1)"
printf '%s' "$(cat $WK/pw1)x" > $WK/pw-wrong; dg $USER1 $WK/pw-wrong; [ "$DG_CODE" = 401 ] || [ "$DG_CODE" = 400 ] && pass "control: a wrong password is refused ($DG_CODE: $DG_WHY)" || fail "control: a wrong password was not refused ($DG_CODE)"

step "the two other accounts: one that rotates by itself, one with no names and no e-mail address"
until_cmd 60 5 secret_pw gp-gp-auto-password $WK/pwA1 && until_cmd 60 5 dg_ok gp-auto $WK/pwA1 && pass "A0: gp-auto (rotateEvery 4m) has its generated password and signs in" || { fail "A0: gp-auto: $DG_CODE $DG_WHY"; kc -n $NS describe externalsecret gp-gp-auto-pw | tail -12; }
T_AUTO=$(date +%s)
until_cmd 60 5 secret_pw gp-gp-bare-password $WK/pwB1 && pass "A1: gp-bare has a generated Secret" || fail "A1: gp-bare Secret"
until_cmd 24 5 dg_ok gp-bare $WK/pwB1; echo "gp-bare password grant: $DG_CODE $DG_WHY"
browser gp-bare $WK/pwB1
echo "FACT A: an account declared with NO names and NO e-mail address, signed in by browser with its generated password: result $BROWSER, pages met: ${BROWSER_PAGES:-none}"

KOGPOLL=${KOG_WAIT:-40}   # x 5 s
step "B: what the KOG does with a changed credential (fixture users made by hand: the facts the rotation design rests on)"
mkfix() { # mkfix USER SECRET PWFILE [LABEL]: a Secret with the password and a KeycloakUser (orphan policy), then wait until the user signs in
  local u=$1 s=$2 f=$3 lab=${4:-first}
  kc -n $NS create secret generic $s --from-file=password=$f >/dev/null 2>&1
  cat <<YAML | kc -n $NS apply -f - >/dev/null
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: fx-$u
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: gp-e2e-fixture
  annotations:
    krateo.io/deletion-policy: orphan
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  username: $u
  enabled: true
  emailVerified: true
  firstName: Fix
  lastName: Ture
  email: $u@example.com
  credentials:
    - type: password
      temporary: false
      applyOn: always
      userLabel: "$lab"
      valueSecretRef:
        name: $s
        key: password
YAML
  until_cmd 60 5 dg_ok $u $f
}
newpw() { printf 'Aa1!%s' "$(openssl rand -hex 10)" > "$1"; }
for u in x-secret x-name x-label x-same; do newpw $WK/$u.p1; mkfix $u s-$u-1 $WK/$u.p1 && pass "B0: fixture $u created with its first password, signs in" || { fail "B0: fixture $u"; ku fx-$u -o yaml | tail -20; }; done
# B1: the Secret's CONTENT changes, the KeycloakUser does not
newpw $WK/x-secret.p2; kc -n $NS create secret generic s-x-secret-1 --from-file=password=$WK/x-secret.p2 --dry-run=client -o yaml | kc -n $NS apply -f - >/dev/null
T1=$(date +%s); PICKED=
for i in $(seq 1 70); do dg x-secret $WK/x-secret.p2; [ "$DG_CODE" = 200 ] && { PICKED=$(( $(date +%s) - T1 )); break; }; sleep 5; done
[ -n "$PICKED" ] && echo "FACT B1: a Secret whose content changed, with the KeycloakUser's spec UNCHANGED, is pushed to Keycloak by the KOG ($PICKED s after the Secret changed; the controller logs 'A referenced Secret changed; queueing an update')" || echo "FACT B1: a changed Secret content is NOT pushed within 350 s"
dg x-secret $WK/x-secret.p1; echo "FACT B1: the old password then gives $DG_CODE"
# B2: valueSecretRef.name changes (a new Secret)
newpw $WK/x-name.p2; kc -n $NS create secret generic s-x-name-2 --from-file=password=$WK/x-name.p2 >/dev/null
kc -n $NS patch keycloakuser.keycloak.ogen.krateo.io fx-x-name --type json -p '[{"op":"replace","path":"/spec/credentials/0/valueSecretRef/name","value":"s-x-name-2"}]' >/dev/null
if until_cmd $KOGPOLL 5 dg_ok x-name $WK/x-name.p2; then echo "FACT B2: a changed valueSecretRef.name IS sent to Keycloak (new password signs in)"; else echo "FACT B2: a changed valueSecretRef.name is NOT sent (new password gives $DG_CODE); user: $(ku_ready fx-x-name)"; fi
# B3: userLabel changes, the Secret's content changes in place
newpw $WK/x-label.p2; kc -n $NS create secret generic s-x-label-1 --from-file=password=$WK/x-label.p2 --dry-run=client -o yaml | kc -n $NS apply -f - >/dev/null
kc -n $NS patch keycloakuser.keycloak.ogen.krateo.io fx-x-label --type json -p '[{"op":"replace","path":"/spec/credentials/0/userLabel","value":"second"}]' >/dev/null
if until_cmd $KOGPOLL 5 dg_ok x-label $WK/x-label.p2; then echo "FACT B3: a changed userLabel IS sent with the (changed) Secret content: the new password signs in"; else echo "FACT B3: a changed userLabel is NOT sent (new password gives $DG_CODE); user: $(ku_ready fx-x-label)"; fi
echo "FACT B3: Keycloak credentials of x-label: $(kcreds x-label)"
# B4: an unrelated field changes while the Secret holds the SAME password Keycloak already has (history 5)
kc -n $NS patch keycloakuser.keycloak.ogen.krateo.io fx-x-same --type merge -p '{"spec":{"lastName":"Changed"}}' >/dev/null
sleep 60
echo "FACT B4: an unrelated field changed, same Secret: KeycloakUser is '$(ku_ready fx-x-same)'; Keycloak lastName: $(api GET /users/$(kcuid x-same) | jq -r .lastName); old password still signs in: $(dg x-same $WK/x-same.p1; echo $DG_CODE)"
kc -n $NS delete keycloakuser.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=gp-e2e-fixture --wait=true --timeout=120s >/dev/null 2>&1; kc -n $NS delete secret s-x-secret-1 s-x-name-1 s-x-name-2 s-x-label-1 s-x-same-1 >/dev/null 2>&1

# ============================== R: rotation by generation ==============================
step "R: raise generation to 2 (one helm upgrade, same values otherwise)"
vset $WK/v1.yaml $WK/v2.yaml $USER1 generation 2
# a session of the account, opened with generation 1's password (the probe client), to see what a rotation does to it
curl -sS -X POST "$LOCAL/realms/$REALM/protocol/openid-connect/token" -d grant_type=password -d client_id=$PROBE --data-urlencode "username=$USER1" --data-urlencode "password@$WK/pw1" > $WK/sess.json
jq -r .access_token $WK/sess.json > $WK/sess.at; jq -r .refresh_token $WK/sess.json > $WK/sess.rt; rm -f $WK/sess.json
[ -s $WK/sess.rt ] && [ "$(cat $WK/sess.rt)" != null ] && echo "a session (access token and refresh token) of $USER1 opened before the rotation" || fail "R: no session before the rotation"
SECRV1=$(kc -n $NS get secret $SEC1 -o jsonpath='{.metadata.resourceVersion}')
hm upgrade $REL $RELV -n $NS -f $WK/v2.yaml > $WK/r2.log 2>&1 && pass "helm upgrade: generation 2" || { fail "helm upgrade gen 2"; tail -20 $WK/r2.log; exit 1; }
T0=$(date +%s); TS=; TK=; OLDOK=
for i in $(seq 1 150); do
  if [ -z "$TS" ]; then
    secret_pw $SEC1 $WK/pw2 && ! cmp -s $WK/pw1 $WK/pw2 && { TS=$(( $(date +%s) - T0 )); dg $USER1 $WK/pw1; OLDOK="the old password at that moment: $DG_CODE"; }
  fi
  if [ -n "$TS" ]; then dg $USER1 $WK/pw2; [ "$DG_CODE" = 200 ] && { TK=$(( $(date +%s) - T0 )); break; }; fi
  sleep 2
done
[ -n "$TS" ] && pass "R1: the Secret $SEC1 (same name) holds a new password $TS s after the upgrade" || { fail "R1: the Secret did not change"; kc -n $NS describe externalsecret $OBJ1-pw | tail -20; exit 1; }
[ -n "$TK" ] && pass "R2: Keycloak accepted the new password $TK s after the upgrade (the Secret changed at $TS s; $OLDOK)" || { fail "R2: Keycloak never accepted the new password: $DG_CODE $DG_WHY; user: $(ku_ready $OBJ1)"; exit 1; }
echo "WINDOW: the Secret changed $TS s and Keycloak accepted its password $TK s after the upgrade: a consumer that read the Secret in between held a password that was not valid yet, for $((TK-TS)) s"
UI=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(cat $WK/sess.at)" "$LOCAL/realms/$REALM/protocol/openid-connect/userinfo")
RF=$(curl -s -o $WK/sess2.json -w '%{http_code}' -X POST "$LOCAL/realms/$REALM/protocol/openid-connect/token" -d grant_type=refresh_token -d client_id=$PROBE --data-urlencode "refresh_token@$WK/sess.rt"); rm -f $WK/sess2.json
echo "FACT SESSION: after the rotation, the access token opened before it gives userinfo HTTP $UI (its lifespan is short: 200 only within it) and the refresh token of the session opened before it gives HTTP $RF (200 = the session survives a password change by the KOG)"
dg $USER1 $WK/pw1; [ "$DG_CODE" != 200 ] && pass "R3: the old password is refused ($DG_CODE: $DG_WHY)" || fail "R3: the old password still signs in"
browser $USER1 $WK/pw2; [ "$BROWSER" = callback ] && [ -z "$BROWSER_PAGES" ] && pass "R4: real browser sign-in with the new password; no other page" || fail "R4: browser $BROWSER ($BROWSER_PAGES)"
echo "generation 2: $(pwcheck $WK/pw2)"
pwcheck $WK/pw2 | python3 -I -c "import sys; d=dict(x.split('=') for x in sys.stdin.read().split()); sys.exit(0 if int(d['len'])>=12 and all(int(d[k])>=1 for k in ('lower','upper','digit','symbol')) else 1)" && pass "R5: generation 2 meets the policy classes" || fail "R5: a class is missing"
echo "Keycloak credentials of $USER1: $(kcreds $USER1)"
[ "$(kc -n $NS get passwords.generators.external-secrets.io -o name | grep -c "$OBJ1-pw-g1-")" = 0 ] && [ "$(kc -n $NS get passwords.generators.external-secrets.io -o name | grep -c "$OBJ1-pw-g2-")" = 5 ] && pass "R6: the generation 1 generators are gone, generation 2's five exist" || fail "R6: generators: $(kc -n $NS get passwords.generators.external-secrets.io -o name | tr '\n' ' ')"
[ "$(kc -n $NS get secret $SEC1 -o jsonpath='{.metadata.annotations.krateo\.io/generated-password-generation}')" = 2 ] && pass "R7: the Secret says generation 2" || fail "R7: Secret generation annotation"
echo "KeycloakUser: $(ku_ready $OBJ1); annotations: $(ku $OBJ1 -o json | jq -c '.metadata.annotations|with_entries(select(.key|startswith("krateo.io/generated")))')"

step "N: an upgrade that changes nothing the password depends on (a new chart version, the same values) does not touch the password"
cp -R "$CHART" $WK/realm-src2; sed -i.bak "s/CHART_VERSION/0.0.1-ci/g" $WK/realm-src2/Chart.yaml && rm -f $WK/realm-src2/Chart.yaml.bak
hm package $WK/realm-src2 -d $WK/pull > /dev/null
SECRV2=$(kc -n $NS get secret $SEC1 -o jsonpath='{.metadata.resourceVersion}')
hm upgrade $REL $WK/pull/krateo-keycloak-realm-0.0.1-ci.tgz -n $NS -f $WK/v2.yaml > $WK/r3.log 2>&1 && pass "N1: helm upgrade to chart version 0.0.1-ci, same values" || { fail "N1: upgrade"; tail $WK/r3.log; exit 1; }
sleep 45
secret_pw $SEC1 $WK/pw2b && cmp -s $WK/pw2 $WK/pw2b && [ "$(kc -n $NS get secret $SEC1 -o jsonpath='{.metadata.resourceVersion}')" = "$SECRV2" ] && pass "N2: the Secret is byte-for-byte the same and was not written again (resourceVersion unchanged)" || fail "N2: the Secret changed on an upgrade that did not touch generation"
dg_ok $USER1 $WK/pw2 && pass "N3: it still signs in" || fail "N3: $DG_CODE"
hm upgrade $REL $RELV -n $NS -f $WK/v2.yaml > $WK/r3b.log 2>&1 || { fail "back to 0.0.0-ci"; exit 1; }

step "U: another field of the account changes with no change of generation (firstName)"
python3 -I - $WK/v2.yaml $WK/v2u.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
for u in v["users"]:
    if u["username"] == "gp-monitor":
        u["firstName"] = "Renamed"
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
PY
hm upgrade $REL $RELV -n $NS -f $WK/v2u.yaml > $WK/r4.log 2>&1 && pass "U0: helm upgrade: firstName changed, generation unchanged" || { fail "U0"; exit 1; }
sleep 100
echo "FACT U: firstName changed, generation unchanged: KeycloakUser '$(ku_ready $OBJ1)'; Keycloak firstName: $(api GET /users/$(kcuid $USER1) | jq -r .firstName) (declared: Renamed); the password still signs in: $(dg $USER1 $WK/pw2; echo $DG_CODE)"
secret_pw $SEC1 $WK/pw2c && cmp -s $WK/pw2 $WK/pw2c && pass "U1: the Secret did not change" || fail "U1: the Secret changed"

# ============================== E: expiry ==============================
shift_cred() { # shift_cred USER DAYS: the age of the account's password credential, moved back in Keycloak's database (test time travel); the user cache is cleared
  kc -n keycloak-system exec deploy/keycloak-postgres -- psql -U keycloak -d keycloak -tA -c "update credential set created_date = created_date - ($2::bigint*86400000) where user_id='$(kcuid $1)' and type='password' returning 1" | grep -q 1 && api POST /clear-user-cache -o /dev/null -w '%{http_code}\\n' | grep -q 204
}
kc_actions() { api GET "/users/$(kcuid $1)" | jq -c '.requiredActions'; }
step "E: expiry ($POLICY_EXPIRE days). The password is 85 days old: still valid"
shift_cred $USER1 85 && pass "E0: the credential's age moved back 85 days" || { fail "E0: shift"; exit 1; }
dg_ok $USER1 $WK/pw2 && pass "E1: at 85 days the password still signs in (control: the clock moved, nothing else)" || fail "E1: $DG_CODE $DG_WHY"
step "E: 91 days old and NOBODY has tried to sign in since: raising generation to 3 renews it"
shift_cred $USER1 6 && echo "age now 91 days; required actions on the account: $(kc_actions $USER1)"
vset $WK/v2u.yaml $WK/v3.yaml $USER1 generation 3
hm upgrade $REL $RELV -n $NS -f $WK/v3.yaml > $WK/r5.log 2>&1 && pass "E2: helm upgrade: generation 3" || { fail "E2"; exit 1; }
for i in $(seq 1 90); do secret_pw $SEC1 $WK/pw3 && ! cmp -s $WK/pw2 $WK/pw3 && dg $USER1 $WK/pw3 && [ "$DG_CODE" = 200 ] && break; sleep 3; done
dg_ok $USER1 $WK/pw3 && pass "E3: the password was past its expiry, nobody had tried it, and generation 3 makes the account sign in again (password grant)" || fail "E3: $DG_CODE $DG_WHY; user: $(ku_ready $OBJ1)"
browser $USER1 $WK/pw3; [ "$BROWSER" = callback ] && [ -z "$BROWSER_PAGES" ] && pass "E4: real browser sign-in with generation 3; no other page" || fail "E4: browser $BROWSER ($BROWSER_PAGES)"
echo "FACT E: after the renewal Keycloak's firstName is $(api GET /users/$(kcuid $USER1) | jq -r .firstName) (the pending change of step U applied with it)"
step "E: 91 days old and the program HAS tried to sign in (the usual case): Keycloak adds a required action to the account"
shift_cred $USER1 91 && pass "E5: age moved back 91 days" || fail "E5: shift"
dg $USER1 $WK/pw3; [ "$DG_CODE" != 200 ] && pass "E6: the expired password no longer signs in ($DG_CODE: $DG_WHY)" || fail "E6: expired password still signs in"
browser $USER1 $WK/pw3; [ "$BROWSER" = stuck-other ] && pass "E7: the browser is stopped by a page that asks for a new password ($BROWSER_PAGES): the program would be stuck" || fail "E7: browser $BROWSER ($BROWSER_PAGES)"
echo "FACT E: required actions on the account after that attempt: $(kc_actions $USER1)"
vset $WK/v3.yaml $WK/v4.yaml $USER1 generation 4
hm upgrade $REL $RELV -n $NS -f $WK/v4.yaml > $WK/r5b.log 2>&1 && pass "E8: helm upgrade: generation 4" || { fail "E8"; exit 1; }
for i in $(seq 1 90); do secret_pw $SEC1 $WK/pw4 && ! cmp -s $WK/pw3 $WK/pw4 && break; sleep 3; done
sleep 30
dg $USER1 $WK/pw4; echo "FACT E: after generation 4 (a new password applied) with the required action still on the account: password grant $DG_CODE ($DG_WHY); required actions: $(kc_actions $USER1)"
browser $USER1 $WK/pw4; echo "FACT E: browser with generation 4's password: $BROWSER ($BROWSER_PAGES)"
step "E: recovery (outside the chart): the required action is removed through the admin API"
api GET "/users/$(kcuid $USER1)" | jq '.requiredActions = []' | api PUT "/users/$(kcuid $USER1)" --data-binary @- -o /dev/null -w '%{http_code}\n' | grep -q 204 && pass "E9: required actions removed (admin API)" || fail "E9: PUT user"
dg_ok $USER1 $WK/pw4 && pass "E10: with the required action removed, generation 4's password signs in: the Secret and Keycloak agree" || fail "E10: $DG_CODE $DG_WHY"
browser $USER1 $WK/pw4; [ "$BROWSER" = callback ] && [ -z "$BROWSER_PAGES" ] && pass "E11: real browser sign-in again; no other page" || fail "E11: browser $BROWSER ($BROWSER_PAGES)"

# ============================== A: rotation by itself ==============================
step "A: gp-auto (rotateEvery 4m): ESO regenerates it, the KOG pushes it, nobody runs anything; the window is measured"
secret_pw gp-gp-auto-password $WK/pwA2; TS=; TK=
for i in $(seq 1 140); do
  secret_pw gp-gp-auto-password $WK/pwA3 && ! cmp -s $WK/pwA2 $WK/pwA3 && { TS=$(date +%s); break; }
  sleep 5
done
if [ -n "$TS" ]; then
  pass "A2: the Secret of gp-auto changed by itself (rotateEvery is 4m, nobody ran anything)"
  dg gp-auto $WK/pwA2; OLDSTILL=$DG_CODE
  for i in $(seq 1 100); do dg gp-auto $WK/pwA3; [ "$DG_CODE" = 200 ] && { TK=$(date +%s); break; }; sleep 3; done
  [ -n "$TK" ] && pass "A3: the new password signs in $((TK-TS)) s after the Secret changed (the KOG pushed it at its next poll)" || fail "A3: $DG_CODE $DG_WHY; user: $(ku_ready gp-gp-auto)"
  echo "WINDOW (rotateEvery): the Secret changed and Keycloak held the new password $((TK-TS)) s later; in between the Secret's password gave 400 and the previous one gave $OLDSTILL"
  dg gp-auto $WK/pwA2; [ "$DG_CODE" != 200 ] && pass "A4: the previous password is refused after the push" || fail "A4: the previous password still signs in"
else fail "A2: the Secret did not change in 700 s"; kc -n $NS get externalsecret gp-gp-auto-pw -o yaml | grep -A12 "^status:" | head -20; fi

# ============================== X: an existing account with a password ==============================
step "X: users[] declares an account that ALREADY exists in Keycloak with a password of its own"
newpw $WK/legacy.p1; mkfix gp-legacy s-gp-legacy $WK/legacy.p1 >/dev/null 2>&1 && pass "X0: account gp-legacy exists with its own password (fixture), then its CR is removed with the orphan policy" || fail "X0: fixture"
kc -n $NS delete keycloakuser.keycloak.ogen.krateo.io fx-gp-legacy --wait=true --timeout=120s >/dev/null 2>&1
python3 -I - $WK/v4.yaml $WK/v4x.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
v["users"].append({"username": "gp-legacy", "firstName": "Fix", "lastName": "Ture", "email": "gp-legacy@example.com", "emailVerified": True, "groups": [], "generatedPassword": {"enabled": True}})
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
PY
hm upgrade $REL $RELV -n $NS -f $WK/v4x.yaml > $WK/r6.log 2>&1 && pass "X1: helm upgrade: gp-legacy declared with generatedPassword" || { fail "X1"; tail $WK/r6.log; exit 1; }
OBJL=$(ku -l app.kubernetes.io/instance=$REL -o json | jq -r '.items[]|select(.spec.username=="gp-legacy")|.metadata.name'); SECL=$(ku $OBJL -o json | jq -r '.spec.credentials[0].valueSecretRef.name')
until_cmd 60 5 secret_pw $SECL $WK/legacy.g1 && pass "X2: its generated Secret exists" || fail "X2: no Secret"
sleep 200
dg gp-legacy $WK/legacy.g1; G1=$DG_CODE; dg gp-legacy $WK/legacy.p1; P1=$DG_CODE
echo "FACT X: existing account with its own password, declared with generatedPassword at generation 1 and left for 200 s: the generated password signs in: $G1; the account's own old password signs in: $P1; KeycloakUser: $(ku_ready $OBJL)"
vset $WK/v4x.yaml $WK/v4y.yaml gp-legacy generation 2
hm upgrade $REL $RELV -n $NS -f $WK/v4y.yaml > $WK/r7.log 2>&1 && pass "X3: helm upgrade: gp-legacy generation 2" || { fail "X3"; exit 1; }
for i in $(seq 1 60); do secret_pw $SECL $WK/legacy.g2 && ! cmp -s $WK/legacy.g1 $WK/legacy.g2 && dg_ok gp-legacy $WK/legacy.g2 && break; sleep 3; done
dg_ok gp-legacy $WK/legacy.g2 && pass "X4: raising generation applies the generated password to the existing account" || fail "X4: $DG_CODE $DG_WHY"
dg gp-legacy $WK/legacy.p1; [ "$DG_CODE" != 200 ] && pass "X5: the account's own old password is replaced (refused now)" || fail "X5: the old password still signs in"

# ============================== D: refusals ==============================
step "D: combinations the render refuses (the full matrix is hack/check-generated-password.py)"
cp -R "$CHART" $WK/realm-src3; sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/realm-src3/Chart.yaml
refuse() { # refuse LABEL NEEDLE VALUESFILE
  if helm template r $WK/realm-src3 -n $NS -f $3 --api-versions external-secrets.io/v1/ExternalSecret --api-versions generators.external-secrets.io/v1alpha1/Password --api-versions identity.krateo.io/v1alpha1/UserLifecycle --api-versions identity.krateo.io/v1alpha1/GroupMembership --api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration > $WK/ref.out 2> $WK/ref.err; then fail "D: $1: rendered"; else grep -q "$2" $WK/ref.err && pass "D: $1: refused, naming it" || fail "D: $1: refused without '$2': $(head -c 300 $WK/ref.err)"; fi
}
python3 -I - $WK/v1.yaml $WK/d1.yaml $WK/d2.yaml $WK/d3.yaml <<'PY'
import sys, yaml
src = open(sys.argv[1]).read()
def edit(out, f):
    v = yaml.safe_load(src); f(v); yaml.safe_dump(v, open(out, "w"), default_flow_style=False)
def user(v, n): return [u for u in v["users"] if u["username"] == n][0]
def d1(v): v["identityLifecycle"] = {"enabled": True, "baseURL": "http://keycloak-service.keycloak-system.svc:8080"}; user(v, "gp-monitor")["deactivated"] = True
def d2(v): user(v, "gp-monitor")["generatedPassword"]["length"] = 8
def d3(v): v["realm"]["passwordPolicy"]["minLength"] = 70
edit(sys.argv[2], d1); edit(sys.argv[3], d2); edit(sys.argv[4], d3)
PY
refuse "deactivated" ": generatedPassword.enabled with deactivated:" $WK/d1.yaml
refuse "length below minLength" ": generatedPassword.length is below realm.passwordPolicy.minLength:" $WK/d2.yaml
refuse "minLength above the realm maximum" ": realm.passwordPolicy asks for more characters" $WK/d3.yaml

# ============================== O: the option is switched off ==============================
step "O: users[gp-monitor].generatedPassword switched off (the entry stays, the option goes)"
vset $WK/v4y.yaml $WK/v5.yaml $USER1 - null
hm upgrade $REL $RELV -n $NS -f $WK/v5.yaml > $WK/r8.log 2>&1 && pass "O0: helm upgrade: generatedPassword removed for gp-monitor" || { fail "O0"; tail $WK/r8.log; exit 1; }
until_cmd 40 3 bash -c "! KUBECONFIG=$KCFG kubectl -n $NS get secret $SEC1" && pass "O1: the Secret $SEC1 is gone (kept only while the option is on)" || fail "O1: Secret still there"
[ "$(kc -n $NS get externalsecret,passwords.generators.external-secrets.io -o name | grep -c "$OBJ1-pw")" = 0 ] && pass "O2: its ExternalSecret and generators are gone" || fail "O2: left over: $(kc -n $NS get externalsecret,passwords.generators.external-secrets.io -o name | grep $OBJ1-pw | tr '\n' ' ')"
ku $OBJ1 -o json | jq -e '.spec | has("credentials") | not' >/dev/null && pass "O3: the KeycloakUser no longer carries credentials" || fail "O3: credentials still in the spec"
sleep 60
dg_ok $USER1 $WK/pw4 && pass "O4: the account's password in Keycloak is unchanged and still signs in (the last generated one; nobody holds it any more)" || fail "O4: $DG_CODE $DG_WHY"
echo "FACT O: KeycloakUser after switch-off: $(ku_ready $OBJ1)"
step "O: switched on again at the SAME generation (4): a new password is generated"
python3 -I - $WK/v5.yaml $WK/v6b.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
for u in v["users"]:
    if u["username"] == "gp-monitor":
        u["generatedPassword"] = {"enabled": True, "generation": 4}
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
PY
hm upgrade $REL $RELV -n $NS -f $WK/v6b.yaml > $WK/r9.log 2>&1 && pass "O5: helm upgrade: option back on at generation 4" || { fail "O5"; exit 1; }
until_cmd 60 3 secret_pw $SEC1 $WK/pw4r && echo "a new Secret exists"
sleep 200
dg $USER1 $WK/pw4r; A=$DG_CODE; dg $USER1 $WK/pw4; B=$DG_CODE
echo "FACT O: re-enabled at the same generation, after 200 s: the regenerated Secret's password signs in: $A; the previous password signs in: $B; same value as before: $(cmp -s $WK/pw4 $WK/pw4r && echo yes || echo no)"
python3 -I - $WK/v6b.yaml $WK/v7.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
for u in v["users"]:
    if u["username"] == "gp-monitor":
        u["generatedPassword"]["generation"] = 5
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
PY
hm upgrade $REL $RELV -n $NS -f $WK/v7.yaml > $WK/r10.log 2>&1 && pass "O6: helm upgrade: generation 5" || { fail "O6"; exit 1; }
for i in $(seq 1 60); do secret_pw $SEC1 $WK/pw5 && ! cmp -s $WK/pw4r $WK/pw5 && dg_ok $USER1 $WK/pw5 && break; sleep 3; done
dg_ok $USER1 $WK/pw5 && pass "O7: a higher generation applies the Secret's password again" || fail "O7: $DG_CODE $DG_WHY"

# ============================== P: no password anywhere it must not be ==============================
step "P: no password in values, rendered objects, status, events or logs (with a positive control)"
: > $WK/needles
for f in $WK/pw1 $WK/pw2 $WK/pw3 $WK/pw4 $WK/pw4r $WK/pw5 $WK/pwA1 $WK/pwA2 $WK/pwA3 $WK/pwB1 $WK/legacy.g1 $WK/legacy.g2 $WK/legacy.p1 $WK/x-secret.p1 $WK/x-secret.p2 $WK/x-name.p1 $WK/x-name.p2 $WK/x-label.p1 $WK/x-label.p2 $WK/x-same.p1; do [ -s $f ] && { cat $f; echo; } >> $WK/needles; done
sort -u $WK/needles -o $WK/needles; echo "$(wc -l < $WK/needles | tr -d ' ') distinct passwords generated or read in this run are searched for"
mkdir -p $WK/corpus; rm -f $WK/corpus/*
hm get all $REL -n $NS > $WK/corpus/helm-all.txt 2>&1
hm get values $REL -n $NS -a -o yaml > $WK/corpus/helm-values.txt 2>&1
hm history $REL -n $NS > $WK/corpus/helm-history.txt 2>&1
for k in keycloakuser.keycloak.ogen.krateo.io keycloakrealm.keycloak.ogen.krateo.io externalsecrets.external-secrets.io passwords.generators.external-secrets.io restdefinition configmaps; do kc -n $NS get $k -o yaml > $WK/corpus/obj-$k.yaml 2>&1; done
kc get events -A -o yaml > $WK/corpus/events.yaml 2>&1
for p in $(kc -n $NS get pods -o name); do kc -n $NS logs $p --all-containers --tail=-1 > $WK/corpus/log-$(basename $p).txt 2>&1; done
for p in $(kc -n external-secrets get pods -o name); do kc -n external-secrets logs $p --tail=-1 > $WK/corpus/log-eso-$(basename $p).txt 2>&1; done
for p in $(kc -n keycloak-system get pods -o name); do kc -n keycloak-system logs $p --tail=-1 > $WK/corpus/log-ks-$(basename $p).txt 2>&1; done
[ -s $OUT/run.log ] && cp $OUT/run.log $WK/corpus/run.log || fail "P: no $OUT/run.log (run this script as: hack/e2e/generated-password.sh 2>&1 | tee \$OUT/run.log)"
cat $WK/corpus/* > $WK/corpus-all.txt; echo "searched: $(ls $WK/corpus | wc -l | tr -d ' ') sources, $(wc -c < $WK/corpus-all.txt | tr -d ' ') bytes"
HITS=$(grep -c -F -f $WK/needles $WK/corpus-all.txt || true)
# the positive control: a source that DOES hold a password (the Secret's own value, decoded) must be found by the same search
kc -n $NS get secret $SEC1 -o jsonpath='{.data.password}' | base64 -d > $WK/control-plain.txt; echo >> $WK/control-plain.txt
CTL=$(grep -c -F -f $WK/needles $WK/control-plain.txt || true)
[ "$CTL" -ge 1 ] && pass "P0: positive control: the search finds a password in a source that holds one" || fail "P0: the search cannot find a known password: the zero below would mean nothing"
[ "$HITS" = 0 ] && pass "P1: none of the generated or read passwords appears in values, rendered objects, status, events, or any log of this run (0 lines)" || fail "P1: $HITS lines of the corpus contain a password"
rm -f $WK/control-plain.txt
echo; echo "SUMMARY FAILS=$FAILS keycloak=$KCVER kog=$KOGV oasgen=$OASGENV eso=$ESOV kc-chart=$KCCHARTV"
exit $FAILS
