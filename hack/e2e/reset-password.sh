#!/usr/bin/env bash
# Kind end-to-end of resetCredentials: Keycloak's "Forgot password?" flow (the built-in flow "reset credentials") before and after the setting,
# with a real headless Chromium behind a TLS proxy, real mails read from a sink, and THIS chart from the working tree.
#
#   OASGEN_VERSION=1.17.0 hack/e2e/reset-password.sh            (KOG_VERSION picks the published keycloak-config-kog; KOG_SOURCE=<checkout> builds one from a tree)
#
# Two realms of one Keycloak: "legacy" (installed with the PUBLISHED chart 0.22.0 and its values, then upgraded to this chart, the setting turned on and off)
# and "fresh" (one install of this chart with the setting on from the start). Every acceptance line is PASS/FAIL; the exit status is the number of FAILs.
#   g  without the setting, Keycloak's default: the mailed link leads to a set-up page for a new code app and signs the person in 
#   e  the setting never used leaves the flow untouched (its steps compared before and after); disableOtpReset on then off brings Keycloak's original state back;
#      forceLogin false is refused against a KOG that cannot write it back
#   f  the upgrade of an existing realm from 0.22.0's values (helm upgrade -f, never --reuse-values)
#   a  a person WITH a code app: mail, new password, not signed in; then a sign-in and step-up (acr_values=gold): the OLD code app is asked and works, no set-up page
#   b  a person without a code app: the mail works, sign-in with the new password
#   c  the link in a different, empty browser: no session afterwards
#   d  the set-password mail for new persons (UPDATE_PASSWORD, VERIFY_EMAIL) still works; whether it leaves a session is reported
# Every credential is generated inside this run and never printed.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.12.0} KOGV=${KOG_VERSION:-0.27.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-reset-password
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
LEG=legacy FRESH=fresh
CALLBACK=http://127.0.0.1:65500/callback
CLIENT=rp-portal
PF_PIDS=()
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${PF_PIDS[@]}"; do kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,keycloakrealm,keycloakuser,keycloakclient,keycloakauthenticationflow,keycloakauthenticationexecution,keycloakclientflowbinding,keycloakrequiredaction -o yaml 2>&1 | sed -E 's/(password|secret|signingCertificate)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(authenticationexecution|realm|user|client|controller)$'); do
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
if [ -n "${KOG_SOURCE:-}" ]; then
  # keycloak-config-kog built from a checkout (a change not released yet), packaged from a COPY with the CHART_VERSION placeholder stamped
  KOGV=0.0.0-ci
  cp -R "$KOG_SOURCE/helm/keycloak-config-kog" $WK/kog-src && sed -i.bak "s/CHART_VERSION/$KOGV/g" $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
  hm package $WK/kog-src -d $WK/pull > /dev/null && echo "keycloak-config-kog $KOGV (checkout $KOG_SOURCE, $(git -C "$KOG_SOURCE" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
else
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
fi
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm 0.22.0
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
# The released CRDs of the GroupMembership kind the chart renders for users[].groups; its controller is installed below, once the chart's
# own Secret for it exists (the chart is installed ONCE, before the controller).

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


step "mail sink (mailpit): the realm's smtp points at it"
kc -n $NS apply -f $HERE/fixtures/mailpit.yaml >/dev/null
kc -n $NS rollout status deploy/mailpit --timeout=300s >/dev/null && pass "mailpit" || { fail "mailpit"; kc -n $NS logs deploy/mailpit --tail=30 2>&1; exit 1; }
pf -n $NS svc/mailpit 18025:8025 & PF_PIDS+=($!)
waitfor 24 curl -fsS http://127.0.0.1:18025/api/v1/messages && pass "port-forward serves the mail sink" || { fail "port-forward mailpit"; exit 1; }
step "a real browser (headless Chromium through Playwright): installed, started"
# Chromium maps the public host to the TLS proxy (reset-password.py); nothing is intercepted.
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

# ---- the scenarios -----------------------------------------------------------------------------------------------------------------
mkdir -p "$OUT/shots"; chmod 700 "$WK"; mkdir -p "$WK/state"; chmod 700 "$WK/state"
kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d > $WK/boot-id
kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d > $WK/boot-secret
chmod 600 $WK/boot-id $WK/boot-secret
# run_pw: one browser scenario (reset-password.py); its output goes to the log and the screen, its FAIL lines are counted here
run_pw() {
  PUBLIC=$KC_PUBLIC_URL TLS_PORT=$TLS_PORT LOCAL=$LOCAL MAIL=http://127.0.0.1:18025 CLIENT=$CLIENT REDIRECT=$CALLBACK STATE=$WK/state \
    BOOT_ID_FILE=$WK/boot-id BOOT_SECRET_FILE=$WK/boot-secret SHOTS=$OUT/shots "$WK/venv/bin/python" -I -u "$HERE/reset-password.py" "$@" > $WK/pw.out 2>&1
  cat $WK/pw.out | tee -a $OUT/scenarios.log
  FAILS=$((FAILS + $(grep -c '^FAIL' $WK/pw.out || true)))
  grep -q -E '^(PASS|FAIL)' $WK/pw.out || { fail "scenario $*: no verdict (the script crashed)"; }
}
: > $OUT/scenarios.log
flowjson() { PUBLIC=$KC_PUBLIC_URL TLS_PORT=$TLS_PORT LOCAL=$LOCAL MAIL=x CLIENT=$CLIENT REDIRECT=$CALLBACK STATE=$WK/state BOOT_ID_FILE=$WK/boot-id BOOT_SECRET_FILE=$WK/boot-secret \
  "$WK/venv/bin/python" -I "$HERE/reset-password.py" flow "$1"; }
sub_req() { jq -r '.[] | select(.name == "Reset - Conditional OTP") | .requirement'; }
email_cfg() { jq -r '.[] | select(.provider == "reset-credential-email") | (.config["force-login"] // "none")'; }

common_values() { # common_values REALM > file: what both realms share; the flow's setting is appended by the caller
  cat <<YAML
realm:
  name: $1
  resetPasswordAllowed: true
  smtp:
    enabled: true
    host: mailpit.$NS.svc.cluster.local
    port: "1025"
    from: keycloak@example.com
    auth: "false"
    starttls: "false"
    ssl: "false"
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
  passwordPolicy:
    minLength: 12
    expireDays: 90
configuration:
  name: kc-$1
userProfile:
  enabled: false
oidcConfig:
  enabled: false
emailActionsClient:
  enabled: false
stepUpLadder:
  enabled: true
parentClient:
  enabled: true
  clientId: $CLIENT
  name: Reset password portal
  redirectUris:
    - $CALLBACK
YAML
}
live_ready() { # live_ready RELEASE: every KOG object (not the *Configuration kinds, which carry no condition by design; groups keycloak.ogen and identity .krateo.io) of the release HAS Ready=True; a missing condition counts as not ready; the list must not be empty and must hold the KeycloakRealm (so the check cannot pass on nothing)
  hm get manifest $1 -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -e '[.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | (length > 0) and any(.[]; .kind == "KeycloakRealm") and all(.[]; ([(.status.conditions // [])[] | select(.type == "Ready")][0].status) == "True")' >/dev/null
}
seen_count() { hm get manifest $1 -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '[.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | length'; }
not_ready_names() { hm get manifest $1 -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not)) | select(([(.status.conditions // [])[] | select(.type == "Ready")][0].status) != "True") | .kind + "/" + .metadata.name + " (" + (([(.status.conditions // [])[] | select(.type == "Ready")][0].status) // "no Ready condition") + ")"'; }
flow_is() { # flow_is REALM SUB-REQUIREMENT EMAIL-CONFIG: Keycloak's flow holds exactly these (EMAIL-CONFIG none = no config attached)
  local f; f=$(flowjson "$1") || return 1
  [ "$(echo "$f" | sub_req)" = "$2" ] && [ "$(echo "$f" | email_cfg)" = "$3" ]
}
wait_flow() { # wait_flow LABEL REALM SUB EMAIL
  until_cmd 120 5 flow_is "$2" "$3" "$4" && pass "$1: Keycloak's flow \"reset credentials\" of realm $2 holds: Reset - Conditional OTP $3, force-login $4" \
    || { fail "$1: the flow of realm $2 did not reach $3 / force-login $4 (last: sub $(flowjson $2 | sub_req), force-login $(flowjson $2 | email_cfg))"; flowjson "$2" | jq -c '.[]' | tail -12; }
}
ready_wait() { # ready_wait LABEL RELEASE
  until_cmd 300 5 live_ready "$2" && pass "$1: every KOG object of release $2 has Ready=True ($(seen_count "$2") looked at, the KeycloakRealm among them)" \
    || { fail "$1: not Ready, or without a Ready condition, in release $2: $(not_ready_names "$2" | tr '\n' ' ')"; }
}
no_reset_crs() { [ -z "$(CRS_RESET leg)" ]; }
CRS_RESET() { kc -n $NS get keycloakauthenticationexecution -l app.kubernetes.io/instance=$1 -o json | jq -r '[.items[] | select(.metadata.name | test("-reset-(otp|email)$")) | .metadata.name] | sort | join(",")'; }

step "f/g: realm $LEG installed with the PUBLISHED chart 0.22.0 and its values (an existing installation); the flow is Keycloak's own"
common_values $LEG > $WK/legacy-values.yaml
hm install leg ./krateo-keycloak-realm-0.22.0.tgz -n $NS -f $WK/legacy-values.yaml > $WK/leg1.log 2>&1 && pass "release leg installed from chart 0.22.0" || { fail "release leg 0.22.0"; tail -20 $WK/leg1.log; exit 1; }
ready_wait "f" leg
flowjson $LEG > $OUT/flow-legacy-0.22.0.json
jq -c '.[]' $OUT/flow-legacy-0.22.0.json | sed 's/^/  reset credentials, as 0.22.0 left it: /'
[ "$(sub_req < $OUT/flow-legacy-0.22.0.json)" = CONDITIONAL ] && [ "$(email_cfg < $OUT/flow-legacy-0.22.0.json)" = none ] \
  && pass "f: Keycloak's original on $KCVER: Reset - Conditional OTP is CONDITIONAL, Send Reset Email (reset-credential-email) has no config" || fail "f: the original flow differs: $(jq -c '.[]|[.name,.requirement]' $OUT/flow-legacy-0.22.0.json | tr '\n' ' ')"
run_pw fixture $LEG
step "g: realm $LEG without the setting: Keycloak's default behaviour, measured"
run_pw forgot $LEG alice default
run_pw forgot $LEG bob default
step "d (without the setting): the set-password mail for a new person with no credential (erin), the setting never used"
run_pw newperson $LEG erin

step "e/f: helm upgrade to THIS chart with the SAME values (never --reuse-values): the flow stays exactly as it was"
hm upgrade leg $CHARTTGZ -n $NS -f $WK/legacy-values.yaml > $WK/leg2.log 2>&1 && pass "f: release leg upgraded from 0.22.0 to this chart with the same values (-f, no --reuse-values)" || { fail "f: upgrade"; tail -20 $WK/leg2.log; exit 1; }
ready_wait "f" leg
sleep 20
[ -z "$(CRS_RESET leg)" ] && pass "e: with resetCredentials unset the chart renders no reset-credentials object" || fail "e: objects rendered: $(CRS_RESET leg)"
flowjson $LEG > $OUT/flow-legacy-unset.json
cmp -s $OUT/flow-legacy-0.22.0.json $OUT/flow-legacy-unset.json && pass "e: the flow's steps (requirement, priority, config) are identical before and after the upgrade with the setting never used" || { fail "e: the flow changed"; diff <(jq . $OUT/flow-legacy-0.22.0.json) <(jq . $OUT/flow-legacy-unset.json) | head -20; }

step "resetCredentials on, existing realm $LEG: helm upgrade -f with disableOtpReset true and forceLogin true"
{ cat $WK/legacy-values.yaml; printf 'resetCredentials:\n  disableOtpReset: true\n  forceLogin: true\n'; } > $WK/legacy-on.yaml
hm upgrade leg $CHARTTGZ -n $NS -f $WK/legacy-on.yaml > $WK/leg3.log 2>&1 && pass "release leg upgraded with resetCredentials on" || { fail "upgrade on"; tail -20 $WK/leg3.log; exit 1; }
ready_wait "on" leg
wait_flow "on" $LEG DISABLED true
flowjson $LEG > $OUT/flow-legacy-on.json
[ "$(jq -c '[.[] | select(.name != "Reset - Conditional OTP") | {provider, priority, requirement}]' $OUT/flow-legacy-on.json)" = "$(jq -c '[.[] | select(.name != "Reset - Conditional OTP") | {provider, priority, requirement}]' $OUT/flow-legacy-0.22.0.json)" ] \
  && pass "on: the steps' priority and requirement outside the two adopted ones are unchanged" || fail "on: other steps changed"
[ "$(jq -c '[.[] | {name, provider, priority}]' $OUT/flow-legacy-on.json)" = "$(jq -c '[.[] | {name, provider, priority}]' $OUT/flow-legacy-0.22.0.json)" ] \
  && pass "on: both adopted steps kept their id-order and priority (adopted in place, not recreated)" || fail "on: a step was recreated or reordered"
kc -n $NS get keycloakauthenticationexecution -l app.kubernetes.io/instance=leg -o json | jq -r '.items[] | select(.metadata.name | test("-reset-")) | .metadata.name + " " + .metadata.annotations["krateo.io/deletion-policy"]'
[ "$(kc -n $NS get keycloakauthenticationexecution -l app.kubernetes.io/instance=leg -o json | jq -r '[.items[] | select(.metadata.name | test("-reset-")) | .metadata.annotations["krateo.io/deletion-policy"]] | unique | join(",")')" = orphan ] \
  && pass "on: both reset-credentials objects carry deletion-policy orphan" || fail "on: a reset-credentials object is not orphan"

step "a, c, b: realm $LEG with the setting on"
run_pw forgot $LEG alice set
run_pw stepup $LEG alice set
run_pw forgot $LEG dave set empty
run_pw forgot $LEG bob set
run_pw signin $LEG bob "person without a code app"
step "d: the set-password mail for a new person (carol has no credential)"
run_pw newperson $LEG carol
step "h: a new person: set-password mail, password (a short one refused), sign-in, first step-up shows the set-up page, next step-up asks the code"
run_pw newperson $LEG frank
run_pw firstapp $LEG frank
step "i: the same kind of person uses Forgot password? before having an app: the mail's flow shows only the password page; the first set-up at the step-up works afterwards"
run_pw forgot $LEG gina set
run_pw firstapp $LEG gina
step "REMOVE_CREDENTIAL: removing a code app is recorded as an event (the default realm.events.types of this chart, applied by the upgrade from 0.22.0)"
run_pw removeapp $LEG dave

step "e: the setting removed from values (null again): the objects go, the changed state stays (a removed CR leaves Keycloak's step as it is)"
hm upgrade leg $CHARTTGZ -n $NS -f $WK/legacy-values.yaml > $WK/leg4.log 2>&1 && pass "release leg upgraded with resetCredentials unset again" || { fail "upgrade unset"; tail -20 $WK/leg4.log; exit 1; }
ready_wait "unset" leg
until_cmd 60 5 no_reset_crs && pass "e: the two objects are gone from the cluster" || fail "e: objects remain: $(CRS_RESET leg)"
sleep 20
flow_is $LEG DISABLED true && pass "e: and Keycloak still holds the hardened state (the orphaned steps were not touched: this is why false exists)" || fail "e: the state changed when the objects were removed"

step "e: disableOtpReset false = Keycloak's original state written back (published keycloak-config-kog $KOGV)"
{ cat $WK/legacy-values.yaml; printf 'resetCredentials:\n  disableOtpReset: false\n'; } > $WK/legacy-off.yaml
hm upgrade leg $CHARTTGZ -n $NS -f $WK/legacy-off.yaml > $WK/leg5.log 2>&1 && pass "release leg upgraded with resetCredentials.disableOtpReset false" || { fail "upgrade off"; tail -20 $WK/leg5.log; exit 1; }
ready_wait "off" leg
wait_flow "off" $LEG CONDITIONAL true
flowjson $LEG > $OUT/flow-legacy-off.json
[ "$(jq -c '[.[] | {name, provider, priority, requirement}]' $OUT/flow-legacy-off.json)" = "$(jq -c '[.[] | {name, provider, priority, requirement}]' $OUT/flow-legacy-0.22.0.json)" ] \
  && pass "e: after on then off, every step's name, priority and requirement equals the original" || { fail "e: steps differ from the original"; diff <(jq . $OUT/flow-legacy-0.22.0.json) <(jq . $OUT/flow-legacy-off.json) | head -20; }
step "e: after disableOtpReset false the set-up page for a code app is back (force-login stays as it was)"
run_pw forgot $LEG alice otpback
step "e: forceLogin false is refused while the installed KeycloakAuthenticationExecution CRD does not compare config values (published KOG $KOGV)"
{ cat $WK/legacy-values.yaml; printf 'resetCredentials:\n  forceLogin: false\n'; } > $WK/legacy-fl.yaml
if hm upgrade leg $CHARTTGZ -n $NS -f $WK/legacy-fl.yaml > $WK/leg6.log 2>&1; then
  if kc get crd keycloakauthenticationexecutions.keycloak.ogen.krateo.io -o json | jq -e '.spec.versions[].schema.openAPIV3Schema.properties.status.properties | has("configValues")' >/dev/null; then pass "e: this KOG compares config values: forceLogin false is accepted"; else fail "e: forceLogin false was accepted by a KOG without status.configValues"; fi
else
  grep -q "forceLogin: false needs a keycloak-config-kog" $WK/leg6.log && pass "e: forceLogin false refused at render, naming the KOG requirement: $(grep -o 'forceLogin: false needs a keycloak-config-kog[^.]*' $WK/leg6.log | head -1 | cut -c1-120)" || { fail "e: forceLogin false failed for another reason"; tail -5 $WK/leg6.log; }
fi

step "new realm $FRESH: ONE helm install of this chart with the setting on from the start"
common_values $FRESH > $WK/fresh-values.yaml
printf 'resetCredentials:\n  disableOtpReset: true\n  forceLogin: true\n' >> $WK/fresh-values.yaml
hm install fresh $CHARTTGZ -n $NS -f $WK/fresh-values.yaml > $WK/fr1.log 2>&1 && pass "release fresh installed once with resetCredentials on" || { fail "fresh install"; tail -20 $WK/fr1.log; exit 1; }
ready_wait "new realm" fresh
wait_flow "new realm" $FRESH DISABLED true
run_pw fixture $FRESH
run_pw forgot $FRESH alice set
run_pw stepup $FRESH alice set
run_pw forgot $FRESH bob set
run_pw signin $FRESH bob "person without a code app"
run_pw newperson $FRESH carol

step "declared person: users[] with a name and an address, no group, never a password: Forgot password? -> first password -> sign in -> first code app at the step-up -> the next step-up asks for the code"
cp $WK/fresh-values.yaml $WK/fresh-values2.yaml
cat >> $WK/fresh-values2.yaml <<'YAML'
users:
  - username: hanna
    email: hanna@example.com
    emailVerified: true
    firstName: Hanna
    lastName: Test
  - username: ivan
    email: ivan@example.com
    firstName: Ivan
    lastName: Test
  - username: june
    firstName: June
    lastName: Test
  - username: kim
    email: kim@example.com
    emailVerified: true
    firstName: Kim
    lastName: Test
    groups: []
  - username: lena
    email: lena-wrong@example.com
    emailVerified: true
    firstName: Lena
    lastName: Test
    groups: []
YAML
hm upgrade fresh $CHARTTGZ -n $NS -f $WK/fresh-values2.yaml > $WK/fr2.log 2>&1 && pass "release fresh upgraded with one declared person" || { fail "fresh upgrade with users[]"; tail -20 $WK/fr2.log; exit 1; }
ready_wait "declared person" fresh
run_pw declared $FRESH hanna hanna@example.com
run_pw declared $FRESH ivan ivan@example.com
run_pw declared $FRESH june ""
run_pw forgot $FRESH hanna set
run_pw signin $FRESH hanna "declared person: after the first password nothing forces a code app"
run_pw firstapp $FRESH hanna
step "a person declared with groups: []: Forgot password? -> first password -> the ACCOUNT PAGE: first code app there, sign out -> only then the group -> sign in with it"
run_pw declared $FRESH kim kim@example.com
run_pw forgot $FRESH kim set
run_pw accountapp $FRESH kim
run_pw groupcase $FRESH kim e2e-newteam
run_pw still $FRESH kim
run_pw declared $FRESH lena lena-wrong@example.com
step "declared person: an upgrade that changes the declared person (last name): the password and the code app stay untouched"
sed -e 's/lastName: Test/lastName: Changed/' -e 's/lena-wrong@/lena@/' $WK/fresh-values2.yaml > $WK/fresh-values3.yaml
hm upgrade fresh $CHARTTGZ -n $NS -f $WK/fresh-values3.yaml > $WK/fr3.log 2>&1 && pass "release fresh upgraded with the declared person changed" || { fail "fresh upgrade 3"; tail -20 $WK/fr3.log; exit 1; }
ready_wait "declared person changed" fresh
run_pw declared $FRESH hanna hanna@example.com Changed
step "an address declared wrongly is corrected in the values: the same account, and Forgot password? goes to the corrected address"
run_pw declared $FRESH lena lena@example.com
run_pw forgot $FRESH lena set
run_pw still $FRESH hanna
step "declared person without emailVerified: the mail goes out, its link first asks to confirm the address; a person without an address gets nothing"
run_pw unverified $FRESH ivan
run_pw noemail $FRESH june
step "declared person: the group (through the admin API; the way through the values is covered by identity-lifecycle's own suite): the token before and after"
run_pw groupcase $FRESH hanna e2e-newadmins
run_pw still $FRESH hanna

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV keycloak-chart=$KCCHARTV authn=$AUTHNV snowplow=$SNOWV oasgen=$OASGENV"
exit $FAILS
