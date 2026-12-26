#!/usr/bin/env bash
# Kind end-to-end of stepUpLadder.realmFlow (the realm's browser flow with levels) and realmFlowSecurityKeys, with real browser sign-ins.
#
#   KOG_REF=feat/realm-flow-binding BASE_CHART=0.22.0 hack/e2e/realm-flow.sh      (from the repo root; needs kind, kubectl, helm, jq, openssl, python3, git, docker)
#
# Env: KOG_REF (git ref of the public keycloak-provider-kog repository, packaged here: the binding kinds carry waitFor; empty = the published
# KOG_VERSION), BASE_CHART (the chart the cluster starts from: a published version such as 0.22.0, or ref:<git ref> of this repository, such as ref:origin/main),
# OUT. Credentials are generated inside this run and never printed. Exit status: the number of FAIL lines.
# Order: install BASE_CHART with the step-up ladder (the old flow) -> rows on the old flow -> upgrade to this tree with realmFlow while sign-ins
# through the portal client and a plain client run -> rows -> sessions of before the switch still refresh -> a second client bound to the old flow by its own
# binding object -> realmFlowSecurityKeys refused, then allowed after rebinding -> realmFlow off again (Keycloak's own flow, the old portal flow) -> on again.
set -uo pipefail
OASGENV=${OASGEN_VERSION:-1.17.0} AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.12.0} KOGV=${KOG_VERSION:-0.27.0} ILV=${IDENTITY_LIFECYCLE_VERSION:-0.18.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-realm-flow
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
REALM=rflow
REL=rf
OIDCNAME=keycloak
UP=upstream
# The upstream realm is served under its own host name (a second Service of the same Keycloak), so the realm under test reaches it in cluster.
UPSTREAM_URL=http://upstream-idp.keycloak-system.svc.cluster.local:8080
CALLBACK=http://127.0.0.1:65500/callback
CLIENT=rf-portal
APPC=rf-app
PF_PIDS=()
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${PF_PIDS[@]}"; do kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,keycloakrealm,keycloakgroup,keycloaksubgroup,keycloakuser,keycloakidentityprovider,keycloakidentityprovidermapper,oidcconfig -o yaml 2>&1 | sed -E 's/(password|secret|signingCertificate)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(subgroup|group|realm|user|controller)$'); do
      kc -n $NS logs "$d" --tail=-1 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
    kc -n $NS logs deploy/authn --tail=300 > "$OUT/authn.log" 2>&1
    kc -n $NS logs deploy/oasgen-provider --tail=300 > "$OUT/oasgen.log" 2>&1
    kc -n $NS logs deploy/snowplow --tail=300 > "$OUT/snowplow.log" 2>&1
    kc -n keycloak-system logs keycloak-0 --tail=300 > "$OUT/keycloak.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
  fi
  kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  df -h / | tail -1
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

echo "start $(now) load: $(uptime); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
step "kind cluster"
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
# keycloak-config-kog: the published chart, or (KOG_REF set) packaged from that ref of the public repository (waitFor on both flow binding kinds)
if [ -n "${KOG_REF:-}" ]; then
  git clone -q https://github.com/krateo-blueprints/keycloak-provider-kog.git $WK/kogsrc && git -C $WK/kogsrc checkout -q "$KOG_REF" || { fail "KOG_REF $KOG_REF"; exit 1; }
  KOGV=0.0.0-ref; sed -i.bak "s/CHART_VERSION/$KOGV/g" $WK/kogsrc/helm/keycloak-config-kog/Chart.yaml && rm -f $WK/kogsrc/helm/keycloak-config-kog/Chart.yaml.bak
  hm package $WK/kogsrc/helm/keycloak-config-kog --version $KOGV -d $WK/pull >/dev/null && echo "keycloak-config-kog from $KOG_REF ($(git -C $WK/kogsrc rev-parse --short HEAD))" | tee -a $OUT/versions.txt
else
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
fi
# KOG_BASE: the published version installed FIRST; the one above then replaces it in place, before the realm chart is upgraded and while sign-ins run.
KOG_BASE=${KOG_BASE:-}; KOG_FIRST=${KOG_BASE:-$KOGV}
[ -n "$KOG_BASE" ] && pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOG_BASE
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

step "keycloak-config-kog $KOG_FIRST"
hm install keycloak-config-kog ./keycloak-config-kog-$KOG_FIRST.tgz -n $NS \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOG_FIRST" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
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
uapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$UP$p" "$@"; }
rapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"; }
until_cmd() { local t=$1 s=$2; shift 2; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done; return 1; }
gen() { openssl rand -hex 16 | tr -d '\n'; }

# ---------------------------------------------------------------- this chart, from the working tree, and the base chart
BASE=${BASE_CHART:-0.22.0}
case "$BASE" in
  ref:*) mkdir -p $WK/basesrc && git -C "$ROOT" archive "${BASE#ref:}" helm/krateo-keycloak-realm | tar -x -C $WK/basesrc && BASEDIR=$WK/basesrc/helm/krateo-keycloak-realm \
           && sed -i.bak "s/CHART_VERSION/0.0.0-base/g" $BASEDIR/Chart.yaml && rm -f $BASEDIR/Chart.yaml.bak ;;
  *) hm pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm --version "$BASE" -d $WK/pull >/dev/null 2>&1 || { fail "pull realm chart $BASE"; exit 1; }
     BASEDIR=$WK/pull/krateo-keycloak-realm-$BASE.tgz ;;
esac
echo "base chart: $BASE" | tee -a $OUT/versions.txt

values() { # values REALMFLOW KEYS
  cat <<YAML
realm:
  name: $REALM
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
configuration:
  name: keycloak-admin
userProfile:
  enabled: false
emailActionsClient:
  enabled: false
parentClient:
  enabled: true
  clientId: $CLIENT
  redirectUris:
    - $CALLBACK
publicClients:
  - clientId: $APPC
    redirectUris:
      - $CALLBACK
oidcConfig:
  enabled: false
stepUpLadder:
  enabled: true
YAML
  [ "$1" = true ] && printf '  realmFlow: true\n'
  [ "$2" = true ] && printf '  realmFlowSecurityKeys: true\n'
  return 0
}
rel() { # rel install|upgrade DIR REALMFLOW KEYS ; the log is $WK/rel.log
  local what=$1 dir=$2; values "$3" "$4" > $WK/rf-values.yaml
  if [ $what = install ]; then hm install rf "$dir" -n $NS -f $WK/rf-values.yaml > $WK/rel.log 2>&1
  else hm upgrade rf "$dir" -n $NS -f $WK/rf-values.yaml > $WK/rel.log 2>&1; fi
}
state() { py state 2>/dev/null | tr '\n' ' '; }
py() { mkdir -p $OUT/shots; env SHOTS=$OUT/shots PUBLIC=$KC_PUBLIC_URL LOCAL=$LOCAL TLS_PORT=$TLS_PORT REALM=$REALM PORTAL=$CLIENT APPCLIENT=$APPC CALLBACK=$CALLBACK \
  BOOT_ID_FILE=$WK/boot-id BOOT_SECRET_FILE=$WK/boot-secret WORK=$WK OLD_ALIAS=krateo-portal-stepup "$WK/venv/bin/python" -I -u $HERE/realm-flow.py "$@"; }
want_state() { # retry while the realm does not exist yet (exit 3); stop at once on anything that cannot heal (exit 4)
  local want=$1 out rc
  for _ in $(seq 1 90); do
    out=$(py state 2>$WK/state.err); rc=$?; out=$(printf '%s' "$out" | tr '\n' ' ')
    [ "${out% }" = "${want% }" ] && return 0
    [ "$rc" = 4 ] && { echo "state cannot be read: $(tail -3 $WK/state.err | tr '\n' ' ')"; return 1; }
    sleep 5
  done; echo "state is: $(state)"; return 1; }
count() { grep -c "$1" $OUT/$2 2>/dev/null || true; }
rows() { py rows $1 2>&1 | tee -a $OUT/rows-$1.log | grep -E '^(PASS|FAIL|INFO)'; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/rows-$1.log))); }


step "a real browser (headless Chromium through Playwright): installed, started"
# The browser resolves the public host to the TLS proxy and the upstream realm's host to the Keycloak port-forward (hack/e2e/browser-signin.py);
# nothing is intercepted, so the pages, the redirects and the cookies are the browser's own.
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
IDP=

kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d > $WK/boot-id
kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d > $WK/boot-secret; chmod 600 $WK/boot-secret
crd_waits() { # both flow binding kinds are served with spec.waitFor
  local k; for k in keycloakclientflowbindings keycloakrealmflowbindings; do
    kc get crd $k.keycloak.ogen.krateo.io -o json 2>/dev/null | jq -e '[.spec.versions[]|select(.served)|(.schema.openAPIV3Schema.properties.spec.properties // {})|has("waitFor")]|any' >/dev/null || return 1
  done; kc get crd keycloakrealmflowbindingconfigurations.keycloak.ogen.krateo.io >/dev/null 2>&1; }
# one named object, Ready=True (a new object has no Ready until the provider has read it back from Keycloak)
ready_named() { kc -n $NS get keycloakclientflowbinding "$1" -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' >/dev/null 2>&1; }
ready_binding() { kc -n $NS get keycloakclientflowbinding -o json | jq -e '[.items[]|.status.conditions[]?|select(.type=="Ready")|.status]|length>0 and all(.=="True")' >/dev/null; }

step "1. the base chart ($BASE) with the step-up ladder: Keycloak's own browser flow for the realm, the old ladder for the portal"
rel install "$BASEDIR" false false && pass "install $BASE" || { fail "install base"; tail -20 $WK/rel.log; exit 1; }
want_state "realm_browser_flow=browser portal_flow=krateo-portal-stepup" && pass "base state: $(state)" || { fail "base state"; exit 1; }
# The base chart has no waitFor: its binding can be Ready while the flow is still being filled. Wait until the old flow stops growing (two reads 30 s apart agree).
n0=-1; for _ in $(seq 1 30); do n1=$(py dump krateo-portal-stepup 2>/dev/null | wc -l | tr -d ' '); [ "$n1" -ge 8 ] && [ "$n1" = "$n0" ] && break; n0=$n1; sleep 30; done
py dump krateo-portal-stepup > $OUT/old-portal-flow.txt 2>&1; echo "old portal flow: $(wc -l < $OUT/old-portal-flow.txt | tr -d ' ') executions" 
py setup | tee -a $OUT/setup.log
rows before
py session save | tee -a $OUT/session.log

step "2. upgrade to this tree with stepUpLadder.realmFlow, while sign-ins run"
rm -f $WK/stop; : > $OUT/loop.log
py loop $WK/stop $OUT/loop.log > $OUT/loop.out 2>&1 & LOOP=$!
sleep 40
if [ -n "$KOG_BASE" ]; then
  K0=$(date +%s)
  (cd $WK/pull && hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system) > $WK/k2.log 2>&1 \
    && pass "keycloak-config-kog $KOG_BASE upgraded in place to $KOGV" || { fail "KOG upgrade"; tail -20 $WK/k2.log; exit 1; }
  waitfor 120 crd_waits && pass "both flow binding kinds are served with spec.waitFor $(( $(date +%s) - K0 )) s after the upgrade" || { fail "waitFor is not served"; kc get crd | grep flowbinding; exit 1; }
  waitfor 60 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready after the KOG upgrade" || { fail "RDs not Ready after the KOG upgrade"; kc -n $NS get restdefinitions; exit 1; }
  want_state "realm_browser_flow=browser portal_flow=krateo-portal-stepup" && pass "the KOG upgrade alone changes no flow: $(state)" || fail "the KOG upgrade changed a flow: $(state)"
fi
T0=$(date -u +%H:%M:%S)
rel upgrade "$CHARTTGZ" true false && pass "upgrade with realmFlow" || { fail "upgrade with realmFlow"; tail -20 $WK/rel.log; exit 1; }
want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "switched: $(state)" || fail "state after the switch: $(state)"
T1=$(date -u +%H:%M:%S); sleep 40; touch $WK/stop; wait $LOOP 2>/dev/null
echo "switch window $T0 .. $T1 (UTC)"
awk -v a=$T0 -v b=$T1 '{w=($1>=a && $1<=b)?"in-window":"outside"; r=($4=="OK")?"ok":"fail"; n[w" "r]++; if(r=="fail") print w, $0} END{for(k in n) print "count", k, n[k]+0}' $OUT/loop.log | tee $OUT/loop-summary.txt
OUTF=$(awk -v a=$T0 -v b=$T1 '!($1>=a && $1<=b) && $4!="OK"' $OUT/loop.log | wc -l | tr -d ' ')
[ "$OUTF" = 0 ] && pass "sign-ins outside the switch window: 0 failures" || fail "sign-ins outside the switch window: $OUTF failures"
py dump krateo-portal-stepup-levels > $OUT/new-portal-flow.txt 2>&1; py dump krateo-realm-levels > $OUT/new-realm-flow.txt 2>&1
rows on
py session check | tee -a $OUT/session.log; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/session.log)))
KEYCLOAK_TOKEN=$(admin_token) python3 $ROOT/hack/check-old-flow-clients.py --url $LOCAL --realm $REALM --alias krateo-portal-stepup > $OUT/old-flow-clients.txt 2>&1
[ $? = 0 ] && pass "no client is bound to the old flow: $(head -1 $OUT/old-flow-clients.txt)" || { fail "clients still on the old flow"; cat $OUT/old-flow-clients.txt; }

# Read-only queries on Keycloak's own database (the session is read only): table names of Keycloak 26.8.3's JPA entities.
dbq() { kc -n keycloak-system exec deploy/keycloak-postgres -- env PGOPTIONS='-c default_transaction_read_only=on' psql -U keycloak -d keycloak -tA -c "$1" 2>$WK/dbq.err; }
# (a) the clients of a realm whose browser flow is the flow with this alias
clients_on_flow() { dbq "select c.client_id from client_auth_flow_bindings b join authentication_flow f on f.id=b.flow_id join client c on c.id=b.client_id join realm r on r.id=c.realm_id where r.name='$REALM' and b.binding_name='browser' and f.alias='$1' order by 1" | tr '\n' ' '; }
# (b) the number of people of the realm with a security key
people_with_key() { dbq "select count(distinct u.id) from credential k join user_entity u on u.id=k.user_id join realm r on r.id=u.realm_id where r.name='$REALM' and k.type in ('webauthn','webauthn-passwordless')" | tr -d ' \n'; }

step "3. a second client bound to the old flow by its own binding object"
c=$(api POST /clients -o /dev/null -w '%{http_code}' -d '{"clientId":"rf-other","enabled":true,"publicClient":true,"standardFlowEnabled":true,"redirectUris":["'$CALLBACK'"],"attributes":{"pkce.code.challenge.method":"S256"}}')
[ "$c" = 201 ] && pass "client rf-other created" || { fail "client rf-other not created (HTTP $c)"; }
kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientFlowBinding
metadata:
  name: rf-other-old
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  clientId: rf-other
  type: browser
  flowAlias: krateo-portal-stepup
YAML
waitfor 60 ready_named rf-other-old && pass "the second binding (rf-other-old) is Ready" || fail "second binding not Ready"
CO=$(clients_on_flow krateo-portal-stepup)
[ "$CO" = "rf-other " ] && pass "database: the clients bound to the old flow: $CO" || fail "database: clients bound to the old flow: '$CO' ($(tail -1 $WK/dbq.err))"
py keycheck rf-other 2>&1 | tee -a $OUT/keys.log | grep -E '^(PASS|FAIL|INFO)'; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/keys.log)))
rel upgrade "$CHARTTGZ" true true; rc=$?
if [ $rc != 0 ] && grep -qF "stepUpLadder.realmFlowSecurityKeys: some KeycloakClientFlowBinding objects still bind a client to the old step-up flow" $WK/rel.log; then pass "realmFlowSecurityKeys is refused because of the binding"; else fail "realmFlowSecurityKeys was not refused because of the binding (rc $rc): $(grep -m1 Error $WK/rel.log | cut -c1-300)"; fi
kc -n $NS patch keycloakclientflowbinding rf-other-old --type merge -p '{"spec":{"flowAlias":"krateo-portal-stepup-levels"}}' >/dev/null
# Ready carries no observedGeneration, so it cannot tell that the patch was applied: read the database until it shows the new binding, and say how long that took
T_REB=$SECONDS
for _ in $(seq 1 24); do CO=$(clients_on_flow krateo-portal-stepup); NEW=$(clients_on_flow krateo-portal-stepup-levels); [ -z "$CO" ] && case " $NEW" in *" rf-other "*) break;; esac; sleep 5; done
W_REB=$((SECONDS - T_REB)); [ "$W_REB" -le 60 ] && pass "the database showed the rebinding within 60 s of the patch ($W_REB s)" || fail "the database showed the rebinding only $W_REB s after the patch"
echo "INFO  the database showed the rebinding $W_REB s after the patch (the binding object stays Ready through an update: its conditions carry no observedGeneration)"
[ -z "$CO" ] && case " $NEW" in *" rf-other "*) true;; *) false;; esac && [ ! -s $WK/dbq.err ] && pass "database: after the rebinding no client is bound to the old flow; the new flow holds: $NEW" || fail "database: clients bound to the old flow after the rebinding: '$CO' ($(tail -1 $WK/dbq.err))"
rel upgrade "$CHARTTGZ" true true && pass "after rebinding to the new flow the chart renders with realmFlowSecurityKeys" || { fail "keys render after rebinding"; tail -5 $WK/rel.log; exit 1; }
sleep 30
K0=$(people_with_key)
rows keys
K1=$(people_with_key); [ -n "$K0" ] && [ -n "$K1" ] && [ $((K1 - K0)) = 1 ] && pass "database: exactly one more person has a security key after the registration ($K0 -> $K1)" || fail "database: people with a key $K0 -> $K1 ($(tail -1 $WK/dbq.err))"

py keyrows > $OUT/keyrows.log 2>&1; rc=$?; grep -E '^(PASS|FAIL|INFO)' $OUT/keyrows.log; n=$(grep -cE '^(PASS|FAIL)' $OUT/keyrows.log)
[ "$rc" = 0 ] || FAILS=$((FAILS + rc)); [ "$n" = 16 ] || { fail "the key rows did not run to the end ($n of 16 verdicts)"; tail -5 $OUT/keyrows.log; }
py keycheck rf-other 2>&1 | tee -a $OUT/keys.log | grep -E '^(PASS|FAIL|INFO)'; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/keys.log)))
screens=$(ls $OUT/shots 2>/dev/null | wc -l | tr -d ' '); echo "screenshots: $screens"

step "4. off: Keycloak's own flow and the old portal flow bound again"
kc -n $NS delete keycloakclientflowbinding rf-other-old >/dev/null
rel upgrade "$CHARTTGZ" false false && pass "upgrade with realmFlow off" || { fail "off"; tail -5 $WK/rel.log; exit 1; }
want_state "realm_browser_flow=browser portal_flow=krateo-portal-stepup" && pass "off: $(state)" || fail "off state: $(state)"
rows off
step "5. on again"
rel upgrade "$CHARTTGZ" true false && pass "on again" || { fail "on again"; tail -5 $WK/rel.log; exit 1; }
want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "on again: $(state)" || fail "on-again state: $(state)"
rows on

echo; echo "== done FAILS=$FAILS $(now) =="
exit $FAILS
