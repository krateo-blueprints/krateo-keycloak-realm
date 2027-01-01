#!/usr/bin/env bash
# Kind end-to-end of secondFactor, rolled in its three switches one after the other (amr, oidcConfig, enabled) and backed out in the opposite order,
# on top of stepUpLadder.realmFlow, with real browser sign-ins.
#
#   hack/e2e/second-factor.sh      (from the repo root; needs kind, kubectl, helm, jq, openssl, python3, git, docker)
#
# Env: KOG_VERSION (the published keycloak-config-kog; KOG_REF, a git ref of the public keycloak-provider-kog repository, packages that instead), OUT. Credentials are generated
# inside this run and never printed. Exit status: the number of FAIL lines.
# Order: install this tree with realmFlow (all switches off) -> rows -> switch 1 (amr) -> rows -> switch 2 (oidcConfig) -> rows, the OIDCConfig block ->
# switch 3 (enabled) -> rows, one browser binding -> back out 3, 2, 1 with the rows of each state.
# LEG=required-groups runs hack/e2e/required-groups.sh instead, after the same installation; LEG=one-code runs hack/e2e/one-code.sh.
# With BASE_CHART (a published version that has stepUpLadder.realmFlow) and KOG_BASE instead: install both with realmFlow on and keys off -> rows -> upgrade
# keycloak-config-kog in place -> upgrade to this tree with switches 1 and 2 in ONE step (stepUp Record where authn serves it) -> rows -> Require -> back to BASE_CHART.
# With KOG_LATE=1 as well: this tree is first tried on KOG_BASE (refused with realmFlow: nothing created; accepted without it), then keycloak-config-kog is upgraded, then this tree
# is installed on top of it -> Require -> back to BASE_CHART, then keycloak-config-kog back (KOG_BACK).
set -uo pipefail
OASGENV=${OASGEN_VERSION:-1.18.0} AUTHNV=${AUTHN_VERSION:-0.89.0} SNOWV=${SNOWPLOW_VERSION:-1.12.96} KCCHARTV=${KC_CHART_VERSION:-0.12.0} KOGV=${KOG_VERSION:-0.36.0} ILV=${IDENTITY_LIFECYCLE_VERSION:-0.18.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-second-factor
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
REALM=sfe2e
REL=sf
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
# KOG_BACK: the version to go back to at the end (status fields can only be appended, so it is not always KOG_BASE); KOG_BACK_REF packages it from a commit
KOG_BACK=${KOG_BACK:-$KOG_BASE}
if [ -n "${KOG_BACK_REF:-}" ]; then
  git clone -q https://github.com/krateo-blueprints/keycloak-provider-kog.git $WK/kogback && git -C $WK/kogback checkout -q "$KOG_BACK_REF" || { fail "KOG_BACK_REF $KOG_BACK_REF"; exit 1; }
  sed -i.bak "s/CHART_VERSION/$KOG_BACK/g" $WK/kogback/helm/keycloak-config-kog/Chart.yaml && rm -f $WK/kogback/helm/keycloak-config-kog/Chart.yaml.bak
  hm package $WK/kogback/helm/keycloak-config-kog -d $WK/pull >/dev/null && echo "keycloak-config-kog $KOG_BACK from $KOG_BACK_REF" | tee -a $OUT/versions.txt
elif [ -n "$KOG_BACK" ] && [ "$KOG_BACK" != "$KOG_BASE" ]; then pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOG_BACK
fi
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
# steady DEPLOYMENT URL : call it after every restart of a Deployment that is reached through pf. A forward stays on the pod it began with, and "rollout status" returns while
# the old pod is still ending, so that pod can answer once more and then drop the next request. This waits until only the Deployment's own number of pods is left and
# none is ending, then until URL answers 5 times in a row, one second apart; 60 s in all. It prints how long the old pod stayed and how many requests failed meanwhile.
steady() {
  local d=$1 url=$2 t0 want left row=0 bad=0 gone=; t0=$(date +%s)
  want=$(kc -n $NS get deploy "$d" -o jsonpath='{.spec.replicas}')
  while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
    if [ -z "$gone" ]; then
      left=$(kc -n $NS get pods -o json | jq -r --arg d "$d-" '[.items[]|select(.metadata.name|startswith($d))]|"\(length) \([.[]|select(.metadata.deletionTimestamp)]|length)"')
      [ "$left" = "$want 0" ] && gone=$(( $(date +%s) - t0 )) || { sleep 1; continue; }
    fi
    if curl -fsS --max-time 5 -o /dev/null "$url" 2>/dev/null; then row=$((row+1)); else row=0; bad=$((bad+1)); fi
    [ $row = 5 ] && { echo "INFO  $d: the old pod was gone ${gone} s after the roll-out, the forward answers 5 times in a row after $(( $(date +%s) - t0 )) s ($bad requests failed before that)"; return 0; }
    sleep 1
  done
  echo "INFO  $d is not steady after 60 s: pods and ending pods '$left' (want '$want 0'), $row answers in a row, $bad failed"; return 1
}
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

# ---------------------------------------------------------------- this chart, from the working tree
values() { # values AMR OIDC SF   (each true or false)
  cat <<YAML
realm:
  name: $REALM
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
configuration:
  name: keycloak-admin
userProfile:
  enabled: true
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
      enabled: true
      name: $APPC
      redirectURI: $CALLBACK
groups:
  - name: admins
oidcConfig:
  enabled: true
  keycloakUrl: $KC_PUBLIC_URL
  discoveryUrl: $KC_URL/realms/$REALM/.well-known/openid-configuration
stepUpLadder:
  enabled: true
  realmFlow: true
  realmFlowSecurityKeys: ${KEYS:-true}
resetCredentials:
  disableOtpReset: true
  forceLogin: true
YAML
  [ -n "${OLD:-}" ] || cat <<YAML
secondFactor:
  amr:
    enabled: $1
  oidcConfig:
    enabled: $2
    stepUp: "${STEPUP:-}"
  enabled: $3
  groups:
    - admins
YAML
}
rel() { # rel install|upgrade AMR OIDC SF ; the log is $WK/rel.log
  local what=$1; values "$2" "$3" "$4" > $WK/sf-values.yaml
  # NAME_NULL=1: a provider before keycloak-config-kog 0.30.0 has no editUsernameAllowed, so the field is left out
  [ -z "${NAME_NULL:-}" ] || sed -i.bak 's/^realm:$/realm:\n  editUsernameAllowed: null/' $WK/sf-values.yaml
  if [ $what = install ]; then hm install sf "${CH:-$CHARTTGZ}" -n $NS -f $WK/sf-values.yaml > $WK/rel.log 2>&1
  else hm upgrade sf "${CH:-$CHARTTGZ}" -n $NS -f $WK/sf-values.yaml > $WK/rel.log 2>&1; fi
}
py() { mkdir -p $OUT/shots; env SHOTS=$OUT/shots PUBLIC=$KC_PUBLIC_URL LOCAL=$LOCAL TLS_PORT=$TLS_PORT REALM=$REALM PORTAL=$CLIENT APPCLIENT=$APPC CALLBACK=$CALLBACK \
  AUTHN_URL=$AUTHN_LOCAL OIDC_NAME=$OIDCNAME BOOT_ID_FILE=$WK/boot-id BOOT_SECRET_FILE=$WK/boot-secret WORK=$WK "$WK/venv/bin/python" -I -u $HERE/realm-flow.py "$@"; }
state() { py state 2>/dev/null | tr '\n' ' '; }
want_state() { # retry while the realm does not exist yet (exit 3); stop at once on anything that cannot heal (exit 4)
  local want=$1 out rc
  for _ in $(seq 1 90); do
    out=$(py state 2>$WK/state.err); rc=$?; out=$(printf '%s' "$out" | tr '\n' ' ')
    [ "${out% }" = "${want% }" ] && return 0
    [ "$rc" = 4 ] && { echo "state cannot be read: $(tail -3 $WK/state.err | tr '\n' ' ')"; return 1; }
    sleep 5
  done; echo "state is: $(state)"; return 1; }
# every KOG object of the release HAS Ready=True (a missing condition counts as not ready); the kinds ending in Configuration never get one
not_ready() { kc -n $NS get keycloakauthenticationflow,keycloakauthenticationexecution,keycloakrealmflowbinding,keycloakclientflowbinding,keycloakrequiredaction,keycloakrealm,keycloakclient,keycloakgroup,keycloakuserprofile \
  -l app.kubernetes.io/instance=sf -o json 2>/dev/null | jq -r '[.items[]|select(.kind|endswith("Configuration")|not)] as $i | if ([$i[]|select(.kind=="KeycloakRealm")]|length)==0 then "no KeycloakRealm listed" else ($i[]|select(([.status.conditions[]?|select(.type=="Ready")|.status]|first) != "True")|.kind+"/"+.metadata.name) end'; }
all_ready() { [ -z "$(not_ready)" ]; }
settle() { # settle: the release's objects are all Ready, then a short pause so Keycloak has finished the last change
  for _ in $(seq 1 60); do all_ready && { sleep 10; return 0; }; sleep 5; done; echo "not Ready: $(not_ready | tr '\n' ' ')"; return 1; }
srows() { py sf $1 ${2:-} 2>&1 | tee -a $OUT/rows-sf-$1.log | grep -E '^(PASS|FAIL|INFO)'; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/rows-sf-$1.log))); }
bindings() { kc -n $NS get keycloakrealmflowbinding -o json | jq -r '[.items[]|.spec.type]|sort|join(",")'; }
oidc_methods() { kc -n $NS get oidcconfig $OIDCNAME -o json | jq -r '(.spec.secondFactor.methods // [])|map(.value)|join(",")'; }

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

kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d > $WK/boot-id
kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d > $WK/boot-secret; chmod 600 $WK/boot-secret

. "$HERE/signin-window.sh"
PREV_SF=false
roll() { # roll LABEL AMR OIDC SF PHASE : upgrade while sign-ins run, wait for every object, then the rows of that state
  step "$1"
  rm -f $WK/stop; : > $OUT/loop-$5.log
  py loop $WK/stop $OUT/loop-$5.log members > $OUT/loop-$5.out 2>&1 & local LP=$!
  sleep 30; local T0; T0=$(stamp)
  rel upgrade "$2" "$3" "$4" && pass "upgrade: $1" || { fail "upgrade: $1"; tail -8 $WK/rel.log; touch $WK/stop; wait $LP 2>/dev/null; exit 1; }
  settle && pass "every object of the release is Ready" || fail "objects not Ready after: $1"
  local T1; T1=$(stamp); sleep 30; touch $WK/stop; wait $LP 2>/dev/null
  sw_count $T0 $T1 $OUT/loop-$5.log
  local L=$OUT/loop-$5.log
  # a failure outside the window, or a sign-in that died in the script itself (ERROR) anywhere, is a FAIL
  local OF; OF=$(sw_bad_outside $T0 $T1 $L)
  [ "$OF" = 0 ] && pass "sign-ins around the switch ($1): 0 failures outside the window, none that died in the script ($(wc -l < $L | tr -d ' ') in all)" || fail "sign-ins around the switch ($1): $OF failures outside the window or in the script"
  # inside the window: refused sign-ins (no token: they fail closed) are listed, with the first and the last second and what the person saw
  sw_refused_list $T0 $T1 $L
  local RW; RW=$(sw_refused $T0 $T1 $L)
  [ "$RW" = 0 ] && pass "no refused sign-in in the window of the switch ($1)" || fail "$RW refused sign-ins in the window of the switch ($1)"
  # a member's token with no code asked, outside the window, is a FAIL: before the window by the state before, after it by the state this step set
  local V; V=$(sw_member_no_code $T0 $T1 $PREV_SF $4 $L)
  [ "$V" = 0 ] && pass "no member got a token without the second factor outside the window ($1)" || fail "$V member sign-ins got a token without the second factor outside the window ($1)"
  echo "INFO  in the window: $(sw_member_no_code_inside $T0 $T1 $L) member sign-ins got a token without a code (the block was not in place yet or no longer)"
  PREV_SF=$4
  srows "$5" $([ "$5" = off ] && echo after)
}

# LEG=required-groups: authn's secondFactor.requiredGroups against this chart's levels (the three switches of the other legs are not rolled here)
if [ "${LEG:-}" = required-groups ]; then
  . "$HERE/required-groups.sh"
  exit $FAILS
fi

# LEG=one-code: a person who gives the code in the same sign-in is asked for it once (hack/e2e/one-code.sh)
if [ "${LEG:-}" = one-code ]; then
  . "$HERE/one-code.sh"
  exit $FAILS
fi

crd_has() { kc get crd oidcconfigs.oidc.authn.krateo.io -o json | jq -e "[.spec.versions[]|select(.served)|(.schema.openAPIV3Schema.properties.spec.properties.secondFactor.properties // {})|has(\"$1\")]|any" >/dev/null; }
step_up_field() { kc -n $NS get oidcconfig $OIDCNAME -o json | jq -r '.spec.secondFactor.stepUp // "absent"'; }
# The settings of the sign-in steps, as declared and as Keycloak holds them (hack/step-settings.sql, hack/step-settings-compare.py): the provider corrects a
# declared setting that was changed by hand. cmp_steps LABEL writes $OUT/steps-LABEL.txt and returns the compare script's own exit status.
cmp_steps() {
  kc get keycloakauthenticationexecutions.keycloak.ogen.krateo.io -A -o json > $WK/declared.json || return 9
  kc -n keycloak-system exec -i deploy/keycloak-postgres -- psql -X -qAt -U keycloak -d keycloak -v ON_ERROR_STOP=1 < $ROOT/hack/step-settings.sql > $WK/held.jsonl || return 9
  python3 -I $ROOT/hack/step-settings-compare.py $WK/declared.json $WK/held.jsonl > $OUT/steps-$1.txt; local rc=$?
  sed 's/^/INFO    /' $OUT/steps-$1.txt; return $rc
}
step_config_id() { api GET "/authentication/flows/$(jq -rn --arg f "$1" '$f|@uri')/executions" | jq -r --arg p "$2" '[.[]|select(.providerId==$p and .level==0)][0].authenticationConfig // empty'; }
step_config() { api GET "/authentication/config/$1"; }
# sign-ins that run while the provider itself is replaced: no flow changes, so not one may fail, at any moment
signins_start() { rm -f $WK/stop; : > $OUT/loop-$1.log; py loop $WK/stop $OUT/loop-$1.log members > $OUT/loop-$1.out 2>&1 & SLP=$!; sleep 30; }
signins_end() { # NAME LABEL
  sleep 30; touch $WK/stop; wait $SLP 2>/dev/null; local n b; n=$(wc -l < $OUT/loop-$1.log | tr -d ' '); b=$(awk '$4!="OK"' $OUT/loop-$1.log | wc -l | tr -d ' ')
  [ "$n" -ge 5 ] && [ "$b" = 0 ] && pass "sign-ins while $2: none of $n failed" || fail "sign-ins while $2: $b of $n failed (at least 5 are needed)"
}
# (Keycloak shows a setting it has no name for as "**********", so for "by.hand" only its presence is read here)
steps_before() { # one declared setting changed by hand and one undeclared added on step A; one undeclared added on step B
  cmp_steps before; local rc=$?
  [ $rc = 0 ] && grep -qE 'with-settings-compared=([2-9]|[1-9][0-9])' $OUT/steps-before.txt && pass "step settings: nothing differs before anything is changed by hand" || { fail "step settings before the change: exit $rc"; return; }
  jq -r --arg r "$REALM" '[.items[]|select(.spec.realm==$r and (.spec.config//{}|length)>0)|. as $i|(.spec.config|keys|map(select(test("max-?age";"i")))) as $k|select($k|length>0)|[$i.metadata.namespace+"/"+$i.metadata.name,$i.spec.flowAlias,$i.spec.provider,$k[0]]]|sort|.[0:2][]|@tsv' $WK/declared.json > $WK/steps.tsv
  [ "$(wc -l < $WK/steps.tsv | tr -d ' ')" = 2 ] || { fail "step settings: two declared steps with a max age were not found"; return; }
  IFS=$'\t' read -r A_NAME A_FLOW A_PROV A_KEY < <(sed -n 1p $WK/steps.tsv); IFS=$'\t' read -r B_NAME B_FLOW B_PROV B_KEY < <(sed -n 2p $WK/steps.tsv)
  A_ID=$(step_config_id "$A_FLOW" "$A_PROV"); B_ID=$(step_config_id "$B_FLOW" "$B_PROV")
  [ -n "$A_ID" ] && [ -n "$B_ID" ] && [ "$A_ID" != "$B_ID" ] || { fail "step settings: the settings of $A_NAME and $B_NAME were not found in Keycloak"; return; }
  A_OLD=$(step_config "$A_ID" | jq -r --arg k "$A_KEY" '.config[$k]')
  step_config "$A_ID" | jq --arg k "$A_KEY" '.config[$k]="4242"|.config["by.hand"]="4343"' | api PUT "/authentication/config/$A_ID" -d @- ; step_config "$B_ID" | jq '.config["by.hand"]="4343"' | api PUT "/authentication/config/$B_ID" -d @-
  [ "$(step_config "$A_ID" | jq -r --arg k "$A_KEY" '.config[$k]+" "+(.config|has("by.hand")|tostring)')" = "4242 true" ] && [ "$(step_config "$B_ID" | jq -r '.config|has("by.hand")')" = true ] && pass "step settings: changed by hand: $A_KEY of $A_NAME" || { fail "step settings: the change by hand did not take"; return; }
  sleep 210
  cmp_steps changed; rc=$?
  [ $rc = 1 ] && [ "$(grep -c '^WOULD BE CORRECTED' $OUT/steps-changed.txt)" = 1 ] && grep -qF "WOULD BE CORRECTED $A_NAME " $OUT/steps-changed.txt && grep -qE "settings that differ: $A_KEY\$" $OUT/steps-changed.txt && pass "step settings: exactly the changed step and its setting are named" || fail "step settings after the change: exit $rc"
  grep -q 'ONLY IN KEYCLOAK.*by.hand' $OUT/steps-changed.txt && pass "step settings: the undeclared setting of that step is named" || fail "step settings: the undeclared setting is not named"
  grep -qE '4242|4343' $OUT/steps-changed.txt && fail "step settings: a value was printed" || pass "step settings: no value is printed"
  : > $WK/empty.jsonl; python3 -I $ROOT/hack/step-settings-compare.py $WK/declared.json $WK/empty.jsonl > /dev/null; [ $? = 2 ] && pass "step settings: an empty side is refused, not reported as clean" || fail "step settings: an empty side was accepted"
  STEPS_CHANGED=yes
}
steps_after() {
  [ "${STEPS_CHANGED:-}" = yes ] || return
  local T0=$SECONDS now=""
  for _ in $(seq 1 60); do A_ID=$(step_config_id "$A_FLOW" "$A_PROV"); now=$(step_config "$A_ID" | jq -r --arg k "$A_KEY" '.config[$k]'); [ "$now" = "$A_OLD" ] && break; sleep 10; done
  [ "$now" = "$A_OLD" ] && pass "step settings: the new provider put the declared setting back ($((SECONDS-T0)) s after its objects were Ready)" || fail "step settings: the declared setting was not put back in 10 min"
  echo "INFO  undeclared setting on the corrected step: $(step_config "$A_ID" | jq -r 'if .config["by.hand"] then "kept" else "gone" end'); on the step that was not corrected: $(step_config "$(step_config_id "$B_FLOW" "$B_PROV")" | jq -r 'if .config["by.hand"] then "kept" else "gone" end')"
  cmp_steps after; [ $? = 0 ] && pass "step settings: nothing differs after the upgrade" || fail "step settings: something still differs after the upgrade"
}
kog_up() { # STEP
  step "$1. keycloak-config-kog $KOG_BASE -> $KOGV in place"
  signins_start kog-up
  (cd $WK/pull && hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system) > $WK/k2.log 2>&1 \
    && pass "keycloak-config-kog upgraded in place" || { fail "KOG upgrade"; tail -20 $WK/k2.log; exit 1; }
  waitfor 120 bash -c "kubectl --kubeconfig $KCFG get crd keycloakidentityproviders.keycloak.ogen.krateo.io -o json | jq -e '[.spec.versions[]|select(.served)|(.schema.openAPIV3Schema.properties.spec.properties // {})|has(\"postBrokerLoginFlowAlias\")]|any'" \
    && pass "the new CRDs are served" || { fail "the new CRDs are not served"; exit 1; }
  waitfor 60 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && settle && pass "every RestDefinition and every object of the release is Ready after it" || { fail "not Ready after the KOG upgrade"; exit 1; }
  want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "it changes no flow" || fail "the KOG upgrade changed a flow: $(state)"
  signins_end kog-up "the provider is upgraded"
  steps_after
}
kog_back() { # STEP STATE: the state of the switches at that moment
  step "$1. keycloak-config-kog $KOGV -> $KOG_BACK in place"
  signins_start kog-back
  IDS=$(kc get keycloakauthenticationexecutions.keycloak.ogen.krateo.io -A -o json | jq -S '[.items[]|{n:(.metadata.namespace+"/"+.metadata.name),u:.metadata.uid,i:.status.id}]|sort_by(.n)')
  (cd $WK/pull && hm upgrade keycloak-config-kog ./keycloak-config-kog-$KOG_BACK.tgz -n $NS \
    --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system) > $WK/k3.log 2>&1 \
    && pass "keycloak-config-kog back at $KOG_BACK in place" || { fail "KOG back"; tail -20 $WK/k3.log; exit 1; }
  sleep 60
  waitfor 60 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && settle && pass "every RestDefinition and every object of the release is Ready after it" || { fail "not Ready after going back"; exit 1; }
  signins_end kog-back "the provider goes back"
  # with the older provider's controllers at work for a while: nothing is created again, nothing moves
  sleep 240; settle && pass "still Ready 4 min later" || fail "not Ready 4 min later"
  [ "$(kc get keycloakauthenticationexecutions.keycloak.ogen.krateo.io -A -o json | jq -S '[.items[]|{n:(.metadata.namespace+"/"+.metadata.name),u:.metadata.uid,i:.status.id}]|sort_by(.n)')" = "$IDS" ] \
    && pass "the same sign-in steps as before, none created again ($(jq length <<<"$IDS"))" || fail "sign-in steps were created again"
  want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "it changes no flow" || fail "going back changed a flow: $(state)"
  cmp_steps back && pass "step settings: nothing differs" || fail "step settings: something differs after going back"
  srows $2 after
  echo "INFO  waitFor served by $KOG_BACK: $(kc get crd keycloakauthenticationexecutions.keycloak.ogen.krateo.io -o json | jq '[.spec.versions[]|select(.served)|(.schema.openAPIV3Schema.properties.spec.properties // {})|has("waitFor")]|any')"
}
if [ -n "${BASE_CHART:-}" ]; then
BASETGZ=$WK/pull/krateo-keycloak-realm-$BASE_CHART.tgz
hm pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm --version "$BASE_CHART" -d $WK/pull > $WK/pull.log 2>&1 || { fail "pull realm chart $BASE_CHART"; exit 1; }
KEYS=false
step "0. realm chart $BASE_CHART with realmFlow, keys off, keycloak-config-kog $KOG_FIRST"
CH=$BASETGZ OLD=1; rel install false false false && pass "install" || { fail "install"; tail -20 $WK/rel.log; exit 1; }
settle && pass "every object of the release is Ready" || { fail "objects not Ready"; exit 1; }
want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "state: $(state)" || { fail "state: $(state)"; exit 1; }
py setup | tee -a $OUT/setup.log
srows off
if [ -n "$KOG_BASE" ] && [ -z "${KOG_LATE:-}" ]; then
  step "0b. a setting changed by hand before the provider is upgraded"; steps_before
  kog_up 1
fi
if [ -n "$KOG_BASE" ] && [ -n "${KOG_LATE:-}" ]; then
  # this tree on the older provider: stepUpLadder.realmFlow needs a keycloak-config-kog that serves waitFor on the sign-in steps (0.31.0), so the render refuses it
  # and nothing is created; with realmFlow off the same tree is accepted (a server-side dry run, which creates nothing either). Then the provider first, then this tree.
  step "0c. this tree on keycloak-config-kog $KOG_BASE: refused with realmFlow, accepted without it"
  REV0=$(hm history sf -n $NS -o json | jq 'length'); EXE0=$(kc get keycloakauthenticationexecutions.keycloak.ogen.krateo.io -A -o name | wc -l | tr -d ' ')
  CH=$CHARTTGZ OLD=""; STEPUP=""; NAME_NULL=1
  if rel upgrade false false false; then fail "this tree was rendered with realmFlow on keycloak-config-kog $KOG_BASE"
  elif grep -qF "stepUpLadder.realmFlow: the cluster's KeycloakAuthenticationExecution CRD has no \`waitFor\` field" $WK/rel.log && grep -qF "Install keycloak-config-kog >= 0.31.0 first" $WK/rel.log; then pass "refused with realmFlow on keycloak-config-kog $KOG_BASE, naming keycloak-config-kog >= 0.31.0"
  else fail "refused with another message: $(tail -3 $WK/rel.log | cut -c1-300)"; fi
  [ "$(hm history sf -n $NS -o json | jq 'length')" = "$REV0" ] && [ "$(kc get keycloakauthenticationexecutions.keycloak.ogen.krateo.io -A -o name | wc -l | tr -d ' ')" = "$EXE0" ] && pass "nothing was created or changed by the refused upgrade (release revision $REV0, $EXE0 sign-in steps)" || fail "the refused upgrade changed the release or the sign-in steps"
  values false false false | sed 's/^realm:$/realm:\n  editUsernameAllowed: null/; s/^  realmFlow: true$/  realmFlow: false/; s/^  realmFlowSecurityKeys: .*$/  realmFlowSecurityKeys: false/' > $WK/sf-values-off.yaml
  hm upgrade sf "$CHARTTGZ" -n $NS -f $WK/sf-values-off.yaml --dry-run=server > $WK/rel-off.log 2>&1 && pass "with realmFlow off the same tree is accepted on keycloak-config-kog $KOG_BASE (dry run on the server, nothing created)" || { fail "with realmFlow off the tree is refused on keycloak-config-kog $KOG_BASE"; tail -5 $WK/rel-off.log; }
  cmp_steps late && pass "step settings: nothing differs before the provider is upgraded" || fail "step settings: something differs before the provider is upgraded"
  NAME_NULL=""
  kog_up 2b
  cmp_steps lateup && pass "step settings: nothing differs after the provider is upgraded" || fail "step settings: something differs after the provider is upgraded"
fi
py session save | tee -a $OUT/session.log
CH=$CHARTTGZ OLD=""; STEPUP=""; crd_has stepUp && STEPUP=Record
echo "INFO  authn-crds $AUTHNV serves secondFactor.stepUp: $([ -n "$STEPUP" ] && echo yes || echo no)"
if [ -z "$STEPUP" ]; then
  STEPUP=Record; rel upgrade true true false && fail "stepUp was rendered although the CRD has no such field" || { grep -q 'has no `secondFactor.stepUp` field' $WK/rel.log && pass "stepUp is refused by the render where the CRD has no such field" || fail "stepUp refused with another message: $(tail -3 $WK/rel.log | cut -c1-300)"; }
  STEPUP=""
fi
roll "2. this tree, switches 1 and 2 in one step" true true false oidc
[ "$(oidc_methods)" = "pwd,otp" ] && pass "OIDCConfig secondFactor methods: $(oidc_methods) (no key while keys are off)" || fail "OIDCConfig methods: $(oidc_methods)"
[ "$(step_up_field)" = "${STEPUP:-absent}" ] && pass "OIDCConfig secondFactor.stepUp: $(step_up_field)" || fail "OIDCConfig secondFactor.stepUp: $(step_up_field)"
py session check 2>&1 | tee -a $OUT/session.log | grep -E '^(PASS|FAIL|INFO)'; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/session.log)))
# switch 3 puts a block into a flow in use: it is refused where the provider cannot hold a sub-flow back until it is complete
if kc get crd keycloakauthenticationexecutions.keycloak.ogen.krateo.io -o json | jq -e '[.spec.versions[]|select(.served)|(.schema.openAPIV3Schema.properties.spec.properties // {})|has("waitFor")]|any' >/dev/null; then
  echo "INFO  keycloak-config-kog $KOGV serves waitFor on a sub-flow"
elif rel upgrade true true true; then fail "switch 3 was rendered although the CRD has no waitFor"
elif grep -q 'CRD has no `waitFor` field' $WK/rel.log; then pass "switch 3 is refused by the render where the provider has no waitFor on a sub-flow"
else fail "switch 3 refused with another message: $(tail -3 $WK/rel.log | cut -c1-300)"; fi
if [ -n "$STEPUP" ]; then
  STEPUP=Require; roll "3. stepUp Require" true true false oidc
  [ "$(step_up_field)" = Require ] && pass "OIDCConfig secondFactor.stepUp: Require" || fail "OIDCConfig secondFactor.stepUp: $(step_up_field)"
fi
CH=$BASETGZ OLD=1; roll "4. back to realm chart $BASE_CHART" false false false off
[ -z "$(oidc_methods)" ] && pass "OIDCConfig has no secondFactor block again" || fail "OIDCConfig methods after going back: $(oidc_methods)"
want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "the flows are the same as before" || fail "state after going back: $(state)"
[ -n "$KOG_BASE" ] && kog_back 5 off
echo; echo "== done FAILS=$FAILS $(now) =="
exit $FAILS
fi

step "0. this tree with realmFlow and keys, every secondFactor switch off"
rel install false false false && pass "install" || { fail "install"; tail -20 $WK/rel.log; exit 1; }
settle && pass "every object of the release is Ready" || { fail "objects not Ready"; exit 1; }
want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "state: $(state)" || { fail "state: $(state)"; exit 1; }
py setup | tee -a $OUT/setup.log
srows off
[ "$(bindings)" = browser ] && pass "one realm binding: $(bindings)" || fail "realm bindings: $(bindings)"
[ -z "$(oidc_methods)" ] && pass "OIDCConfig has no secondFactor block" || fail "OIDCConfig methods: $(oidc_methods)"

roll "1. switch amr" true false false amr
[ -z "$(oidc_methods)" ] && pass "switch 1 leaves the OIDCConfig alone" || fail "OIDCConfig methods after switch 1: $(oidc_methods)"
# authn serves spec.secondFactor from the version after 0.81.0; where its CRD has no such field the render must REFUSE switch 2 (and so switch 3)
authn_has_sf() { kc get crd oidcconfigs.oidc.authn.krateo.io -o json | jq -e '[.spec.versions[]|select(.served)|(.schema.openAPIV3Schema.properties.spec.properties // {})|has("secondFactor")]|any' >/dev/null; }
if authn_has_sf; then
roll "2. switch oidcConfig" true true false oidc
[ "$(oidc_methods)" = "pwd,otp,pop" ] && pass "OIDCConfig secondFactor methods: $(oidc_methods)" || fail "OIDCConfig methods after switch 2: $(oidc_methods)"
roll "3. switch enabled (the second factor itself)" true true true on
[ "$(bindings)" = "browser,directGrant" ] && pass "exactly one browser binding and one directGrant: $(bindings)" || fail "realm bindings: $(bindings)"
[ "$(kc -n $NS get keycloakrealmflowbinding -o json | jq '[.items[]|select(.spec.type=="browser")]|length')" = 1 ] && pass "ONE browser binding" || fail "more than one browser binding"

roll "4. back out 3" true true false oidc
[ "$(bindings)" = browser ] && pass "after backing out: $(bindings)" || fail "bindings after backing out 3: $(bindings)"
roll "5. back out 2" true false false amr
[ -z "$(oidc_methods)" ] && pass "OIDCConfig has no secondFactor block again" || fail "OIDCConfig methods after backing out 2: $(oidc_methods)"
else
step "2. switch oidcConfig is refused: this authn ($AUTHNV) has no spec.secondFactor"
if rel upgrade true true false; then fail "switch 2 was rendered although the OIDCConfig CRD has no secondFactor field"
elif grep -q 'has no `secondFactor` field' $WK/rel.log; then pass "switch 2 refused by the render, naming the CRD: $(grep -o 'Install authn-crds[^"]*' $WK/rel.log | head -1)"
else fail "switch 2 refused with another message: $(tail -3 $WK/rel.log | cut -c1-300)"; fi
rel upgrade true true true >/dev/null 2>&1 && fail "switch 3 was rendered without switch 2" || pass "switch 3 refused as well"
[ "$(bindings)" = browser ] && pass "the refused upgrades changed nothing: $(bindings)" || fail "bindings after the refusals: $(bindings)"
fi
roll "6. back out 1" false false false off

echo; echo "== done FAILS=$FAILS $(now) =="
exit $FAILS
