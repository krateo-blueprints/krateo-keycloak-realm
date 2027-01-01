#!/usr/bin/env bash
# Kind end-to-end of realm.internationalization (the languages of the sign-in pages) and oidcConfig.graphics.displayNameKey, through THIS chart from the
# working tree and a published keycloak-config-kog, against a Keycloak that ships the Krateo sign-in pages (the keycloak chart's own image). One release,
# one realm, a real headless browser (hack/e2e/languages-page.py) that reads the sign-in page in a language and signs in.
#
#   OASGEN_VERSION=1.18.0 [KOG_VERSION=0.36.0] [KC_CHART_VERSION=0.17.0] hack/e2e/languages.sh
#   KOG_CHART=<the chart's source folder, or a packaged .tgz> instead of KOG_VERSION: a keycloak-config-kog that is not published yet. A folder holds the
#   placeholder CHART_VERSION, which is stamped with KOG_LOCAL_VERSION (default 0.32.0-rc.local) and packaged like the release does.
#
# Cases (PASS or FAIL; FACT lines print what was measured and is not a verdict):
#   0  the published chart (PUBLISHED_VERSION, default 0.31.0) on this keycloak-config-kog, no languages: the page is English even for a browser asking for Italian
#   1  the update to this chart with no languages: the KeycloakRealm object and Keycloak's own representation of the realm are identical before and after,
#      apart from what this release changes by default: ten event types added to the default list (expected exactly, nothing removed) and, in the object only,
#      editUsernameAllowed false, a key the published chart does not set (Keycloak holds false before and after)
#   2  enabled, supportedLocales [en, it], defaultLocale en: Keycloak holds exactly that; English by default, Italian with ui_locales=it and with
#      Accept-Language it; one known sentence each, and the other language's sentence is not on the page (the counter-check)
#   3  defaultLocale it: the page for a browser with no usable choice is Italian; a browser asking for English still gets English
#   4  oidcConfig.graphics.displayNameKey reaches the OIDCConfig object (authn's own answer is printed as a fact)
#   5  Italian taken out of the list: gone in Keycloak; all the keys taken out of the values: Keycloak keeps the last languages it was given; enabled false
#      (with defaultLocale it) switches the choice off: every page is English, also for a browser with no usable choice
#   6  a KeycloakRealm kind without supportedLocales (the installed CRD with the field taken out, the shape of the keycloak-config-kog release before the
#      languages, whose chart is checked to lack it): the render is refused, naming the key and the release the chart names; controls with and without
#   7  the way back to the published chart, from a realm with the languages on ([en, it], default it): the realm is unchanged, the page is still Italian, a person
#      signs in; and from a realm with enabled false (default it): unchanged, English
# Pages only: no mail is read here.
# Every credential is generated inside this script and never printed. Exit status: the number of FAIL lines.
set -uo pipefail
PUBV=${PUBLISHED_VERSION:-0.31.0}  # the last published realm chart: the start and the way back
OLDKOGV=${OLD_KOG_VERSION:-0.31.0}  # the keycloak-config-kog release before the languages
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.89.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.17.0} KOGV=${KOG_VERSION:-0.36.0}
SETTLE=${SETTLE_SECONDS:-150}  # how long to wait for more passes of the realm controller where nothing is expected to change
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-languages
[ -n "${KOG_CHART:-}" ] && KOG_CHART=$(cd "$(dirname "$KOG_CHART")" && pwd)/$(basename "$KOG_CHART")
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
AUTHN_URL=http://authn.krateo-system.svc.cluster.local:8082
LOCAL=http://127.0.0.1:18080
NS=krateo-system
AUTHN_LOCAL=http://127.0.0.1:18082
REALM=lang
REL=lang
CLIENT=downstream-app
CALLBACK=https://portal.example.com/auth
OIDCNAME=keycloak
DISPLAY_KEY=signInWithKeycloak
PF_PIDS=()
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${PF_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,keycloakrealm,keycloakclient,oidcconfig -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(realm|client)-controller$'); do
      kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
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

step "a real browser (headless Chromium through Playwright): installed, started (first, so a missing browser shows in minutes)"
PW_PINNED=1.49.1
BROWSER_IMAGE=${BROWSER_IMAGE:-mcr.microsoft.com/playwright:v$PW_PINNED-noble}
python3 -m venv "$WK/venv" && "$WK/venv/bin/pip" install -q playwright > "$WK/pip.log" 2>&1 || { tail "$WK/pip.log"; fail "pip install playwright"; exit 1; }
SUDO=""; [ "$(id -u)" != 0 ] && SUDO=sudo
# CHROME_PATH: an installed Chrome or Chromium to use instead of Playwright's own browser (for a network that refuses Playwright's download).
if [ -n "${CHROME_PATH:-}" ]; then
  [ -x "$CHROME_PATH" ] || { fail "CHROME_PATH $CHROME_PATH is not executable"; exit 1; }
  export CHROME_PATH
  echo "FACT  browser: the installed $CHROME_PATH"
else
$SUDO "$WK/venv/bin/playwright" install-deps chromium > "$WK/pw-deps.log" 2>&1 || { tail -5 "$WK/pw-deps.log"; fail "playwright install-deps"; exit 1; }
if ! timeout 600 "$WK/venv/bin/playwright" install chromium chromium-headless-shell > "$WK/pw-install.log" 2>&1; then
  # The browser download is blocked from some networks: take the browsers out of Microsoft's Playwright image instead (the Python package pinned to its version).
  echo "(the browser download failed: $(tail -2 "$WK/pw-install.log" | tr '\n' ' ' | cut -c1-200); taking the browsers from $BROWSER_IMAGE)"
  "$WK/venv/bin/pip" install -q "playwright==$PW_PINNED" > "$WK/pip2.log" 2>&1 || { tail "$WK/pip2.log"; fail "pip install playwright==$PW_PINNED"; exit 1; }
  docker pull -q "$BROWSER_IMAGE" > "$WK/pw-pull.log" 2>&1 && docker create --name pw-browsers "$BROWSER_IMAGE" > /dev/null && docker cp pw-browsers:/ms-playwright "$WK/ms-playwright" > /dev/null 2>&1 \
    || { tail -3 "$WK/pw-pull.log"; fail "the browsers could not be taken from $BROWSER_IMAGE"; exit 1; }
  docker rm pw-browsers > /dev/null 2>&1; export PLAYWRIGHT_BROWSERS_PATH=$WK/ms-playwright
  echo "FACT  browser: from the image $BROWSER_IMAGE"
fi
fi
"$WK/venv/bin/python" -I - > "$WK/pw-probe.log" 2>&1 <<'PY' && pass "headless Chromium installed and it starts" || { fail "the headless browser cannot start: $(tail -3 "$WK/pw-probe.log" | tr '\n' ' ')"; exit 1; }
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    import os
    b = p.chromium.launch(executable_path=os.environ.get("CHROME_PATH") or None); pg = b.new_page(); pg.goto("data:text/html,<title>ok</title>"); assert pg.title() == "ok"; b.close()
PY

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
pull oci://ghcr.io/external-secrets/charts/external-secrets 2.15.0
if [ -n "${KOG_CHART:-}" ]; then
  if [ -d "$KOG_CHART" ]; then
    KOGV=${KOG_LOCAL_VERSION:-0.32.0-rc.local}
    cp -R "$KOG_CHART" $WK/kog-src
    grep -rl CHART_VERSION $WK/kog-src | while read -r f; do sed -i.bak "s/CHART_VERSION/$KOGV/g" "$f" && rm -f "$f.bak"; done
    hm package $WK/kog-src -d $WK/pull > /dev/null || { fail "package the local keycloak-config-kog"; exit 1; }
  else
    KOGV=$(hm show chart "$KOG_CHART" | sed -n 's/^version: *//p')
    cp "$KOG_CHART" "$WK/pull/keycloak-config-kog-$KOGV.tgz"
  fi
  echo "keycloak-config-kog $KOGV (local: $(basename "$KOG_CHART"))" | tee -a $OUT/versions.txt
else
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
fi
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm $PUBV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $OLDKOGV
# This chart (the working tree), packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$CHART" $WK/realm-src
sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/realm-src/Chart.yaml && rm -f $WK/realm-src/Chart.yaml.bak
hm package $WK/realm-src -d $WK/pull > /dev/null && echo "krateo-keycloak-realm 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt

step "namespaces, ESO"
kc create ns krateo-system >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-2.15.0.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets 2.15.0" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak $KCCHARTV (operator + keycloak charts)"
# credentials are generated and piped straight into Secrets: never echoed, never held by this shell
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f - >/dev/null <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: keycloak-postgres
spec:
  selector:
    matchLabels:
      app: keycloak-postgres
  template:
    metadata:
      labels:
        app: keycloak-postgres
    spec:
      containers:
        - name: postgres
          image: postgres:17-alpine
          env:
            - name: POSTGRES_USER
              value: keycloak
            - name: POSTGRES_DB
              value: keycloak
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: keycloak-db
                  key: password
            - name: PGDATA
              value: /var/lib/postgresql/data/pgdata
          ports:
            - containerPort: 5432
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql/data
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: keycloak-postgres
spec:
  selector:
    app: keycloak-postgres
  ports:
    - port: 5432
YAML
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
# The chart's startupProbe failureThreshold (3) is tight for a small node; watchNamespaces defaults to krateo-system.
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-$KCCHARTV.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator $KCCHARTV: $KCIMG" | tee -a $OUT/versions.txt
OPDEP=deploy/keycloak-operator
kc -n keycloak-system rollout status $OPDEP --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }
kc -n keycloak-system get pods -o json | jq -r '.items[]|.metadata.name as $n|.status.containerStatuses[]?|[$n,.image,.imageID]|@tsv' | tee -a $OUT/versions.txt

step "authn $AUTHNV, snowplow $SNOWV, oasgen-provider $OASGENV"
openssl genrsa 2048 2>/dev/null | kc -n krateo-system create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
hm install authn-crds ./authn-crds-$AUTHNV.tgz -n krateo-system --wait > $WK/a1.log 2>&1 && pass "authn-crds" || { fail "authn-crds"; tail $WK/a1.log; exit 1; }
hm install authn ./authn-$AUTHNV.tgz -n krateo-system > $WK/a2.log 2>&1 && pass "authn chart" || { fail "authn chart"; tail $WK/a2.log; exit 1; }
kc -n krateo-system patch deploy authn --type json -p '[{"op":"add","path":"/spec/template/spec/containers/0/livenessProbe/initialDelaySeconds","value":90}]' >/dev/null 2>&1 || echo "(authn liveness patch n/a)"
kc -n krateo-system rollout status deploy/authn --timeout=600s >/dev/null && pass "authn Ready" || { fail "authn not Ready"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/authn --tail=40; exit 1; }
hm install snowplow-crds ./snowplow-crds-$SNOWV.tgz -n krateo-system --wait > $WK/s1.log 2>&1 && pass "snowplow-crds" || { fail "snowplow-crds"; tail $WK/s1.log; exit 1; }
hm install snowplow ./snowplow-$SNOWV.tgz -n krateo-system --set service.type=ClusterIP \
  --set resources.limits.cpu=2 --set resources.limits.memory=2Gi --set resources.requests.cpu=1 --set resources.requests.memory=512Mi > $WK/s2.log 2>&1 \
  && pass "snowplow chart" || { fail "snowplow chart"; tail $WK/s2.log; exit 1; }
kc -n krateo-system rollout status deploy/snowplow --timeout=900s >/dev/null && pass "snowplow Ready" || { fail "snowplow not Ready"; kc -n krateo-system get pods; kc -n krateo-system logs deploy/snowplow --tail=40; exit 1; }
cat > $WK/oasgen-values.yaml <<YAML
rdc:
  env:
    URL_SNOWPLOW: http://snowplow.krateo-system.svc.cluster.local:8081
    URL_AUTHN: $AUTHN_URL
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
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENV.tgz -n krateo-system --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n krateo-system -f $WK/oasgen-values.yaml --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

step "keycloak-config-kog $KOGV (every kind)"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloakrealms.keycloak.ogen.krateo.io && pass "KeycloakRealm CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods


step "port-forwards: Keycloak (admin API), authn, and the public host's TLS proxy"
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
PF_PIDS=()
pf -n keycloak-system svc/keycloak-service 18080:8080 & PF_PIDS+=($!)
pf -n $NS svc/authn 18082:8082 & PF_PIDS+=($!)
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward Keycloak"; exit 1; }
waitfor 24 curl -fsS "$AUTHN_LOCAL/strategies" && pass "port-forward serves authn" || { fail "port-forward authn"; exit 1; }
# The public host is served by a real TLS proxy in the cluster in front of Keycloak (what an ingress is), port-forwarded to TLS_PORT here; the browser
# reaches it by name (--host-resolver-rules in languages-page.py) and accepts the test certificate, so the pages and their scripts are the browser's own.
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
kc -n keycloak-system rollout status deploy/public-proxy --timeout=300s >/dev/null && pass "TLS proxy for $KC_HOST in front of Keycloak" || { fail "TLS proxy"; exit 1; }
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
api() { # api METHOD PATH [curl args]: the realm under test
  local m=$1 p=$2; shift 2
  curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM$p" "$@"
}
until_cmd() { # until_cmd TRIES SLEEP CMD...: a poll, success on the first zero exit
  local t=$1 s=$2; shift 2
  for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done
  return 1
}
ready() { [ "$(kc -n $NS get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
gen() { openssl rand -hex 16 | tr -d '\n'; }
KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt

VERIFIER=$(openssl rand -hex 32)
bsi() { # bsi MODE ARGS...: the browser script; prints its KEY=value lines
  VERIFIER=$VERIFIER TLS_PORT=$TLS_PORT PUBLIC=$KC_PUBLIC_URL REALM=$REALM CLIENT=$CLIENT REDIRECT=$CALLBACK \
    "$WK/venv/bin/python" -I -u "$HERE/languages-page.py" "$@"
}

# ---- the sentences that tell the languages apart: the same link on the sign-in page, in the theme's two languages ------------------
SEN_EN="Forgot password?"
SEN_IT="Password dimenticata?"
PG_LANG=; PG_TEXT=; PG_THEME=
page() { # page ACCEPT UI: the sign-in page as that browser (browser language ACCEPT, request parameter ui_locales UI) sees it
  local o; o=$(bsi page "$1" "$2" 2>$WK/page.err) || { sleep 5; o=$(bsi page "$1" "$2" 2>$WK/page.err); }
  PG_LANG=$(printf '%s\n' "$o" | sed -n 's/^LANG=//p'); PG_THEME=$(printf '%s\n' "$o" | sed -n 's/^THEME=//p'); PG_TEXT=$(printf '%s\n' "$o" | sed -n 's/^TEXT=//p')
  [ -n "$PG_TEXT" ] || { echo "(no page text: $(tail -3 $WK/page.err | tr '\n' ' ' | cut -c1-300))"; }
}
speaks() { # speaks LABEL ACCEPT UI en|it: the page is in that language: its sentence is there and the other one is not (the counter-check)
  local want other
  if [ "$4" = it ]; then want=$SEN_IT other=$SEN_EN; else want=$SEN_EN other=$SEN_IT; fi
  page "$2" "$3"
  case ",$PG_THEME," in *,krateo,*) ;; *) fail "$1: the page did not load the krateo theme (loaded: $PG_THEME)"; return;; esac
  if printf '%s' "$PG_TEXT" | grep -qF -- "$want" && ! printf '%s' "$PG_TEXT" | grep -qF -- "$other"; then
    pass "$1: the page is $4 (\"$want\" is there, \"$other\" is not; html lang=$PG_LANG)"
  else
    fail "$1: want the page in $4, got html lang=$PG_LANG, text: $(printf '%s' "$PG_TEXT" | cut -c1-240)"
  fi
}
signs_in() { # signs_in LABEL ACCEPT: the browser fills the form; the verdict is the request to the client's redirect URI with a code, and Keycloak's own LOGIN event
  local o r since; since=$(( $(date +%s) * 1000 - 5000 ))
  o=$(bsi signin "$2" lang-person $WK/person.pw 2>$WK/page.err); r=$(printf '%s\n' "$o" | sed -n 's/^RESULT=//p')
  if [ "$r" = callback ]; then pass "$1: a person signs in with the password and the browser is sent back to the client with a code"
  else fail "$1: the sign-in ended as '$r': $(printf '%s\n' "$o" | grep -E '^(URL|TITLE|ERROR)=' | tr '\n' ' ' | cut -c1-500) $(tail -2 $WK/page.err | tr '\n' ' ' | cut -c1-200)"; fi
  # Independent of the browser: Keycloak stored one LOGIN for this person after the start, and no LOGIN_ERROR.
  local ev; ev=$(api GET "/events?user=$(api GET '/users?username=lang-person&exact=true' | jq -r '.[0].id')&max=100" | jq -c --argjson t "$since" '[.[] | select(.time >= $t) | .type] | {login: (map(select(. == "LOGIN")) | length), error: (map(select(. == "LOGIN_ERROR")) | length)}')
  echo "FACT  $1: Keycloak's stored events for the person since the sign-in began: $ev"
  printf '%s' "$ev" | jq -e '.login == 1 and .error == 0' >/dev/null && pass "$1: Keycloak stored exactly one LOGIN for the person and no LOGIN_ERROR" || fail "$1: Keycloak did not store exactly one LOGIN and no LOGIN_ERROR for the person ($ev)"
}
realm_is() { [ "$(api GET "" | jq -c "$1")" = "$2" ]; }  # realm_is JQ-EXPRESSION EXPECTED-JSON, on Keycloak's own representation
realm_langs() { api GET "" | jq -c '{enabled: .internationalizationEnabled, supported: ((.supportedLocales // []) | sort), default: (.defaultLocale // "")}'; }
langs_are() { [ "$(realm_langs)" = "$1" ]; }

# ---- the release under test -------------------------------------------------------------------------------------------------
INTL=none   # none | on_en | on_it | en_only | off | partial_default
OIDC=0
mkvalues() {
  cat <<YAML
realm:
  name: $REALM
  loginTheme: krateo
YAML
  case $INTL in
    on_en) printf '  internationalization:\n    enabled: true\n    supportedLocales:\n      - en\n      - it\n    defaultLocale: en\n';;
    on_it) printf '  internationalization:\n    enabled: true\n    supportedLocales:\n      - en\n      - it\n    defaultLocale: it\n';;
    en_only) printf '  internationalization:\n    enabled: true\n    supportedLocales:\n      - en\n    defaultLocale: en\n';;
    off) printf '  internationalization:\n    enabled: false\n    supportedLocales:\n      - en\n      - it\n    defaultLocale: it\n';;
  esac
  cat <<YAML
configuration:
  name: keycloak-admin
userProfile:
  enabled: false
emailActionsClient:
  enabled: false
parentClient:
  enabled: true
  clientId: $CLIENT
  name: Languages test application
  redirectUris:
    - $CALLBACK
YAML
  if [ "$OIDC" = 1 ]; then
    cat <<YAML
oidcConfig:
  enabled: true
  name: $OIDCNAME
  keycloakUrl: $KC_PUBLIC_URL
  discoveryUrl: $KC_URL/realms/$REALM/.well-known/openid-configuration
  graphics:
    displayNameKey: $DISPLAY_KEY
YAML
  else
    printf 'oidcConfig:\n  enabled: false\n'
  fi
}
up() { # up CHARTFILE [extra helm args]: install or upgrade the one release with the values of the current state
  local f=$1; shift
  mkvalues > $WK/values.yaml
  hm upgrade --install $REL "$f" -n $NS -f $WK/values.yaml "$@" > $WK/up.log 2>&1
}
THIS=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz
PUB=$WK/pull/krateo-keycloak-realm-$PUBV.tgz
crd_has() { kc get crd keycloakrealms.keycloak.ogen.krateo.io -o json | jq -e --arg k "$1" '[.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties | has($k)] | any' >/dev/null; }

step "keycloak-config-kog $KOGV: the KeycloakRealm kind declares the three keys; $OLDKOGV's chart does not"
for k in internationalizationEnabled supportedLocales defaultLocale; do
  crd_has $k && pass "the installed KeycloakRealm CRD declares spec.$k (keycloak-config-kog $KOGV)" || fail "the installed KeycloakRealm CRD lacks spec.$k"
done
asset_count() { # the number of lines of the chart's realm description that mention supportedLocales; "missing" when the chart has no such file
  local a n; a=$(tar -tzf "$1" | grep -E '/assets/realm\.ya?ml$' | head -1)
  [ -n "$a" ] || { echo missing; return; }
  n=$(tar -xzOf "$1" "$a" | grep -c 'supportedLocales'); echo "${n:-0}"
}
N_OLD=$(asset_count $WK/pull/keycloak-config-kog-$OLDKOGV.tgz); N_NEW=$(asset_count $WK/pull/keycloak-config-kog-$KOGV.tgz)
echo "FACT  the realm API description in the chart mentions supportedLocales: $OLDKOGV $N_OLD times, $KOGV $N_NEW times"
{ [ "$N_OLD" = 0 ] && [ "$N_NEW" != missing ] && [ "$N_NEW" -gt 0 ]; } && pass "the chart $OLDKOGV does not describe supportedLocales, the chart $KOGV does" || fail "supportedLocales in the chart's realm description: $OLDKOGV $N_OLD, $KOGV $N_NEW"

# ======================================================================================================================
step "case 0: the published chart $PUBV on keycloak-config-kog $KOGV, no languages: the realm, a person, the sign-in page"
INTL=none; OIDC=0
up $PUB && pass "release $REL installed from the published chart $PUBV" || { fail "install $PUBV"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $REALM && pass "realm $REALM Ready" || { fail "realm not Ready"; kc -n $NS get keycloakrealm; exit 1; }
until_cmd 120 5 ready keycloakclient.keycloak.ogen.krateo.io $REALM-$CLIENT && pass "client $CLIENT Ready" || fail "client not Ready"
until_cmd 60 5 realm_is '.loginTheme' '"krateo"' && pass "Keycloak holds loginTheme krateo" || fail "loginTheme: $(api GET "" | jq -c .loginTheme)"
# the person: made through the admin API (a fixture, not part of what is tested); the password goes through a file, never an argument or a log
gen > $WK/person.pw
jq -n --rawfile p $WK/person.pw '{username: "lang-person", enabled: true, email: "lang-person@example.com", emailVerified: true, firstName: "Lang", lastName: "Person", credentials: [{type: "password", value: $p, temporary: false}]}' \
  | curl -sS -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$REALM/users" -d @- | grep -qx 201 \
  && pass "a person is made through the admin API" || fail "the person was not created"
echo "FACT  languages of the realm: $(realm_langs)"
signs_in "case 0" en
sleep 30  # the realm controller has had its first passes
speaks "case 0 (control)" it "" en   # a browser asking for Italian, no languages set: the page is English

# ======================================================================================================================
step "case 1: this chart, still no languages: nothing in the realm changes"
api GET "" | jq -S . > $WK/realm-before.json
kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io $REALM -o json | jq -S '.spec' > $WK/cr-before.json
up $THIS && pass "helm upgrade to this chart (no languages)" || { fail "upgrade to this chart"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $REALM && pass "realm $REALM Ready" || fail "realm not Ready"
kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io $REALM -o json | jq -S '.spec' > $WK/cr-after.json
# This release adds event types to the default list on purpose. The comparison expects EXACTLY these additions to the stored event types (the old list, then the
# named new ones, nothing removed) and nothing else different.
NEW_EVENT_TYPES='["IDENTITY_PROVIDER_LOGIN_ERROR","IDENTITY_PROVIDER_FIRST_LOGIN_ERROR","IDENTITY_PROVIDER_POST_LOGIN_ERROR","IDENTITY_PROVIDER_RESPONSE_ERROR","FEDERATED_IDENTITY_LINK","FEDERATED_IDENTITY_LINK_ERROR","FEDERATED_IDENTITY_OVERRIDE_LINK","REMOVE_FEDERATED_IDENTITY","REGISTER","REGISTER_ERROR"]'
EK=$(jq -r 'to_entries[] | select((.value | type) == "array" and (.value | index("LOGIN_ERROR"))) | .key' $WK/cr-before.json | head -1)
if [ -n "$EK" ] && jq -e --arg k "$EK" --argjson n "$NEW_EVENT_TYPES" '.[$k] == ($b[0][$k] + $n)' --slurpfile b $WK/cr-before.json $WK/cr-after.json >/dev/null; then
  pass "the KeycloakRealm object's $EK is the old list with exactly the ten event types added in this release, in this order, nothing removed"
else
  fail "the KeycloakRealm object's ${EK:-event types} is not the old list plus the ten added types"
fi
jq -S --arg k "${EK:-enabledEventTypes}" 'del(.[$k])' $WK/cr-before.json > $WK/cr-before-cmp.json
jq -S --arg k "${EK:-enabledEventTypes}" 'del(.[$k])' $WK/cr-after.json > $WK/cr-after-cmp.json
# The one other addition expected: editUsernameAllowed, absent before and false after. It leaves the comparison only when exactly that holds.
if jq -e 'has("editUsernameAllowed") | not' $WK/cr-before.json >/dev/null && jq -e '.editUsernameAllowed == false' $WK/cr-after.json >/dev/null; then
  pass "the KeycloakRealm object gains editUsernameAllowed: false, which the published chart does not set"
  jq -S 'del(.editUsernameAllowed)' $WK/cr-after-cmp.json > $WK/cr-after-cmp.tmp && mv $WK/cr-after-cmp.tmp $WK/cr-after-cmp.json
else
  fail "the KeycloakRealm object's editUsernameAllowed is not: absent before, false after"
fi
if diff -u $WK/cr-before-cmp.json $WK/cr-after-cmp.json > $WK/cr.diff; then pass "apart from those additions the KeycloakRealm object holds the same spec before and after the upgrade (no key about languages)"; else fail "the KeycloakRealm spec differs after the upgrade, apart from the expected additions"; head -30 $WK/cr.diff; fi
jq -e 'has("supportedLocales") or has("internationalizationEnabled") or has("defaultLocale")' $WK/cr-after.json >/dev/null && fail "the KeycloakRealm object carries a key about languages" || pass "the KeycloakRealm object carries no key about languages"
echo "waiting $SETTLE s for two more passes of the realm controller before Keycloak is read"
sleep $SETTLE
api GET "" | jq -S . > $WK/realm-after.json
if jq -e --argjson n "$NEW_EVENT_TYPES" '(.enabledEventTypes | sort) == (($b[0].enabledEventTypes + $n) | unique | sort)' --slurpfile b $WK/realm-before.json $WK/realm-after.json >/dev/null; then
  pass "Keycloak's enabledEventTypes is the old set plus exactly the ten event types added in this release"
else
  fail "Keycloak's enabledEventTypes is not the old set plus the ten added types"
fi
jq -S 'del(.enabledEventTypes)' $WK/realm-before.json > $WK/realm-before-cmp.json; jq -S 'del(.enabledEventTypes)' $WK/realm-after.json > $WK/realm-after-cmp.json
if diff -u $WK/realm-before-cmp.json $WK/realm-after-cmp.json > $WK/realm.diff; then pass "apart from those event types Keycloak's representation of the realm is identical before and after ($(wc -l < $WK/realm-after-cmp.json | tr -d ' ') lines)"; else fail "the realm in Keycloak changed with no languages set, apart from the event types"; head -40 $WK/realm.diff; fi
speaks "case 1" it "" en    # still English for a browser asking for Italian: nothing was turned on
signs_in "case 1" en

# ======================================================================================================================
step "case 2: languages on: en and it, defaultLocale en"
INTL=on_en
up $THIS && pass "helm upgrade with realm.internationalization (en, it; default en)" || { fail "upgrade with languages"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 langs_are '{"enabled":true,"supported":["en","it"],"default":"en"}' && pass "Keycloak holds internationalizationEnabled true, supportedLocales [en, it], defaultLocale en" || fail "Keycloak holds $(realm_langs), want enabled true, [en,it], en"
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $REALM && pass "realm $REALM Ready" || fail "realm not Ready"
speaks "case 2, a browser with a language the realm does not list (fr)" fr "" en   # no usable choice: defaultLocale en
speaks "case 2, ui_locales=it" fr it it
speaks "case 2, Accept-Language it" it "" it
speaks "case 2, Accept-Language en" en "" en
speaks "case 2, ui_locales=de (not listed)" fr de en

# ======================================================================================================================
step "case 3: defaultLocale it: the page without any choice is Italian"
INTL=on_it
up $THIS && pass "helm upgrade with defaultLocale it" || { fail "upgrade defaultLocale it"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 langs_are '{"enabled":true,"supported":["en","it"],"default":"it"}' && pass "Keycloak holds defaultLocale it (still [en, it])" || fail "Keycloak holds $(realm_langs), want enabled true, [en,it], it"
speaks "case 3, a browser with a language the realm does not list (fr)" fr "" it
speaks "case 3, Accept-Language en" en "" en   # the person's own choice still wins over the default
speaks "case 3, ui_locales=it" fr it it
signs_in "case 3, the Italian page" fr

# ======================================================================================================================
step "case 4: oidcConfig.graphics.displayNameKey arrives (authn-crds $AUTHNV)"
OIDC=1
up $THIS && pass "helm upgrade with oidcConfig.graphics.displayNameKey $DISPLAY_KEY" || { fail "upgrade displayNameKey"; tail -20 $WK/up.log; exit 1; }
dk() { kc -n $NS get oidcconfig.oidc.authn.krateo.io $OIDCNAME -o jsonpath='{.spec.graphics.displayNameKey}' 2>/dev/null; }
dk_is() { [ "$(dk)" = "$DISPLAY_KEY" ]; }
until_cmd 24 5 dk_is && pass "the OIDCConfig object holds graphics.displayNameKey $DISPLAY_KEY" || fail "the OIDCConfig holds displayNameKey '$(dk)', want $DISPLAY_KEY"
# authn's own answer, as a fact (what it serves is authn's, not this chart's)
S=$(curl -fsS "$AUTHN_LOCAL/strategies" 2>/dev/null | jq -c '[.. | objects | select(has("displayNameKey")) | .displayNameKey]' 2>/dev/null)
echo "FACT  authn $AUTHNV /strategies carries displayNameKey: ${S:-nothing readable}"
OIDC=0
up $THIS && pass "helm upgrade with the OIDCConfig off again" || fail "upgrade oidc off"

# ======================================================================================================================
step "case 5: a language taken out of the list, then all the keys out of the values, then the choice switched off (defaultLocale it)"
INTL=en_only
up $THIS && pass "helm upgrade with supportedLocales [en], defaultLocale en" || { fail "upgrade en only"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 langs_are '{"enabled":true,"supported":["en"],"default":"en"}' && pass "Keycloak holds supportedLocales [en]: it is gone" || fail "Keycloak holds $(realm_langs), want [en]"
speaks "case 5, Accept-Language it, Italian no longer listed" it "" en
speaks "case 5, ui_locales=it, Italian no longer listed" fr it en
INTL=none
up $THIS && pass "helm upgrade with realm.internationalization taken out of the values altogether" || { fail "upgrade none"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $REALM && pass "realm $REALM Ready" || fail "realm not Ready"
kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io $REALM -o json | jq -e '.spec | has("supportedLocales") or has("internationalizationEnabled") or has("defaultLocale")' >/dev/null \
  && fail "the KeycloakRealm object still carries a key about languages" || pass "the KeycloakRealm object carries no key about languages again"
echo "waiting $SETTLE s: a pass of the realm controller after the keys left the object"
sleep $SETTLE
langs_are '{"enabled":true,"supported":["en"],"default":"en"}' && pass "the keys out of the values write nothing: Keycloak keeps enabled true, [en], default en (the last languages it was given)" || fail "Keycloak holds $(realm_langs) after the keys left the values; the documentation says it keeps [en]"
INTL=off
up $THIS && pass "helm upgrade with enabled false (list [en, it], defaultLocale it)" || { fail "upgrade off"; tail -20 $WK/up.log; exit 1; }
until_cmd 120 5 realm_is '.internationalizationEnabled' 'false' && pass "Keycloak holds internationalizationEnabled false" || fail "Keycloak holds $(realm_langs), want enabled false"
speaks "case 5, choice off, Accept-Language it" it "" en
speaks "case 5, choice off, a browser with no usable choice: defaultLocale it is not used either" fr "" en
speaks "case 5, choice off, ui_locales=it" fr it en

# ======================================================================================================================
step "case 6: a keycloak-config-kog whose KeycloakRealm lacks supportedLocales: the render is refused, naming the release"
CRDN=keycloakrealms.keycloak.ogen.krateo.io
PROP=$(kc get crd $CRDN -o json | jq -c '[.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.supportedLocales][0]')
[ "$PROP" != null ] && pass "the installed CRD declares spec.supportedLocales" || fail "the installed CRD of $KOGV does not declare spec.supportedLocales"
kc get crd $CRDN -o json | jq 'del(.spec.versions[].schema.openAPIV3Schema.properties.spec.properties.supportedLocales)' | kc replace -f - >/dev/null && pass "the field is taken out of the CRD (the shape of $OLDKOGV, whose chart does not describe it)" || fail "could not edit the CRD"
FLOOR=$(sed -n 's/.*declares KeycloakRealm.spec.supportedLocales (>= \([^)]*\)).*/\1/p' "$CHART/templates/realm.yaml")
[ -n "$FLOOR" ] && echo "the release named in the refusal is read from the chart: $FLOOR" || fail "could not read the release the chart names"
INTL=on_en
mkvalues > $WK/values.yaml
RF=$(hm upgrade $REL $THIS -n $NS -f $WK/values.yaml --dry-run=server 2>&1); RFC=$?
{ [ $RFC != 0 ] && echo "$RF" | grep -q "does not declare spec.supportedLocales" && echo "$RF" | grep -qF "(>= $FLOOR)"; } \
  && pass "the upgrade is refused: it names spec.supportedLocales and keycloak-config-kog >= $FLOOR" || fail "no refusal naming spec.supportedLocales and >= $FLOOR (rc=$RFC): $(echo "$RF" | head -3 | cut -c1-400)"
echo "FACT  the refusal reads: $(echo "$RF" | tr '\n' ' ' | cut -c1-500)"
INTL=none
mkvalues > $WK/values.yaml
RN=$(hm upgrade $REL $THIS -n $NS -f $WK/values.yaml --dry-run=server 2>&1); RNC=$?
[ $RNC = 0 ] && pass "control: without languages the same CRD is accepted" || fail "control: refused without languages: $(echo "$RN" | head -3 | cut -c1-300)"
kc get crd $CRDN -o json | jq --argjson p "$PROP" '(.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.supportedLocales) = $p' | kc replace -f - >/dev/null && pass "the field is back in the CRD" || fail "could not restore the CRD"
INTL=on_en
mkvalues > $WK/values.yaml
RG=$(hm upgrade $REL $THIS -n $NS -f $WK/values.yaml --dry-run=server 2>&1); RGC=$?
[ $RGC = 0 ] && pass "control: with the field declared the same upgrade is accepted" || fail "control: refused with the field declared: $(echo "$RG" | head -3 | cut -c1-300)"

# ======================================================================================================================
step "case 7: the way back to the published chart $PUBV, from a realm with the languages on, then from one with the choice switched off"
back() { # back LABEL EXPECTED-LANGS: upgrade to the published chart; Ready; the realm keeps what it held
  INTL=none; OIDC=0
  up $PUB && pass "$1: helm upgrade back to chart $PUBV" || { fail "$1: way back"; tail -20 $WK/up.log; exit 1; }
  until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $REALM && pass "$1: realm $REALM Ready" || fail "$1: realm not Ready after the way back"
  until_cmd 120 5 ready keycloakclient.keycloak.ogen.krateo.io $REALM-$CLIENT && pass "$1: client $CLIENT Ready" || fail "$1: client not Ready after the way back"
  echo "waiting $SETTLE s for the realm controller before Keycloak is read"
  sleep $SETTLE
  echo "FACT  $1: after the way back the realm holds $(realm_langs)"
  [ "$(realm_langs)" = "$2" ] && pass "$1: the way back writes nothing about languages: the realm still holds $2" || fail "$1: the languages changed with the way back: $(realm_langs), want $2"
}
INTL=on_it; OIDC=0
up $THIS && pass "7a: helm upgrade to this chart with the languages on ([en, it], default it)" || { fail "7a: upgrade on"; tail -20 $WK/up.log; exit 1; }
ON='{"enabled":true,"supported":["en","it"],"default":"it"}'
until_cmd 120 5 langs_are "$ON" && pass "7a: Keycloak holds $ON" || fail "7a: Keycloak holds $(realm_langs), want $ON"
speaks "7a, before the way back" fr "" it
back "7a" "$ON"
speaks "7a, after the way back: the page is still Italian" fr "" it
speaks "7a, after the way back: a browser asking for English" en "" en
signs_in "7a, after the way back" fr
INTL=off; OIDC=0
up $THIS && pass "7b: helm upgrade to this chart with enabled false (default it)" || { fail "7b: upgrade off"; tail -20 $WK/up.log; exit 1; }
OFFL='{"enabled":false,"supported":["en","it"],"default":"it"}'
until_cmd 120 5 langs_are "$OFFL" && pass "7b: Keycloak holds $OFFL" || fail "7b: Keycloak holds $(realm_langs), want $OFFL"
speaks "7b, before the way back" fr "" en
back "7b" "$OFFL"
speaks "7b, after the way back: English for a browser with no usable choice" fr "" en
speaks "7b, after the way back: English for a browser asking for Italian" it "" en
signs_in "7b, after the way back" it

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV published_chart=$PUBV"
exit $FAILS
