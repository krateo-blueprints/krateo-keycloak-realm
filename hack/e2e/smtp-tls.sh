#!/usr/bin/env bash
# Kind end-to-end of the realm's outgoing mail over TLS with a sign-in: Keycloak's own SMTP client against mail servers that REQUIRE
# STARTTLS (port 587) or implicit TLS (port 465) AND an SMTP sign-in, with certificates from a private authority made in this run.
#
#   KC_BLUEPRINT_SOURCE=<checkout of the Keycloak chart repository> OASGEN_VERSION=1.17.0 hack/e2e/smtp-tls.sh
#
# The private authority reaches Keycloak through keycloak.truststores of the Keycloak chart (a Secret in the release namespace). The realm is
# installed with authType basic and the user and password of a Secret. The mail is the one of "Forgot password?", requested over plain HTTP
# (no browser). Every acceptance line is PASS/FAIL; the exit status is the number of FAILs.
#   a  starttls "true", port 587, authority known: the mail arrives (the sink refuses a message without the TLS upgrade and the sign-in)
#   b  ssl "true", port 465 (implicit TLS), authority known: the mail arrives
#   c  a wrong password: no mail, and Keycloak's log says the sign-in was refused
#   d  a server whose certificate comes from an authority Keycloak does not know: no mail, and Keycloak's log says the certificate path
#      could not be built (control: the same server delivers after its authority is added to the Secret, which restarts Keycloak; the restart is timed)
#   e  the credentials stay out of the logs and the output
# Every credential is generated inside this run and never printed.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.12.0} KCSRC=${KC_BLUEPRINT_SOURCE:?KC_BLUEPRINT_SOURCE (a checkout of the Keycloak chart repository that has keycloak.truststores)} KOGV=${KOG_VERSION:-0.27.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-smtp-tls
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
pull oci://ghcr.io/external-secrets/charts/external-secrets $ESOV
if [ -n "${KOG_SOURCE:-}" ]; then
  # keycloak-config-kog built from a checkout (a change not released yet), packaged from a COPY with the CHART_VERSION placeholder stamped
  KOGV=0.0.0-ci
  cp -R "$KOG_SOURCE/helm/keycloak-config-kog" $WK/kog-src && sed -i.bak "s/CHART_VERSION/$KOGV/g" $WK/kog-src/Chart.yaml && rm -f $WK/kog-src/Chart.yaml.bak
  hm package $WK/kog-src -d $WK/pull > /dev/null && echo "keycloak-config-kog $KOGV (checkout $KOG_SOURCE, $(git -C "$KOG_SOURCE" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
else
  pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
fi
# The Keycloak chart (the checkout: keycloak.truststores is not in a published chart yet), packaged from a COPY with the CHART_VERSION placeholder stamped.
cp -R "$KCSRC/helm/keycloak-operator" $WK/kcop-src && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/kcop-src/Chart.yaml && rm -f $WK/kcop-src/Chart.yaml.bak
hm package $WK/kcop-src -d $WK/pull > /dev/null && echo "keycloak-operator 0.0.0-ci (checkout $KCSRC)" | tee -a $OUT/versions.txt
cp -R "$KCSRC/helm/keycloak" $WK/kc-src && sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/kc-src/Chart.yaml && rm -f $WK/kc-src/Chart.yaml.bak
grep -q truststores $WK/kc-src/values.yaml || { fail "the Keycloak chart in $KCSRC has no keycloak.truststores"; exit 1; }
hm package $WK/kc-src -d $WK/pull > /dev/null && echo "keycloak 0.0.0-ci (checkout $KCSRC, $(git -C "$KCSRC" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
# This chart (the working tree), packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$CHART" $WK/realm-src
sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/realm-src/Chart.yaml && rm -f $WK/realm-src/Chart.yaml.bak
hm package $WK/realm-src -d $WK/pull > /dev/null && echo "krateo-keycloak-realm 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt
CHARTTGZ=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz

step "namespaces, ESO"
kc create ns krateo-system >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets $ESOV" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak (operator + keycloak charts of $KCSRC); its truststore holds the private authority A"
# credentials are generated and piped straight into Secrets: never echoed, never held by this shell
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f $HERE/fixtures/postgres.yaml >/dev/null
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
hm install keycloak-operator ./keycloak-operator-0.0.0-ci.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-0.0.0-ci.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator: $KCIMG" | tee -a $OUT/versions.txt
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
# hostname-backchannel-dynamic: the discovery document read through the in-cluster Service names in-cluster token and userinfo endpoints while the
# issuer and the browser-facing endpoints stay on the public hostname (authn reads it through oidcConfig.discoveryUrl).
# Two private authorities made here: A (known to Keycloak through keycloak.truststores) and B (not known until step d adds it). Each signs the certificate of its
# mail servers; the servers are told apart by their NAMES, and every certificate carries the name it is reached by, so a refusal can only be about the authority.
mkca() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=e2e private authority $1" -keyout $WK/ca-$1.key -out $WK/ca-$1.crt 2>/dev/null; }
mkcert() { # mkcert AUTHORITY NAME: a server certificate for NAME, and the Secret holding it
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=$2" -keyout $WK/$2.key -out $WK/$2.csr 2>/dev/null
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\n' "$2" > $WK/$2.ext
  openssl x509 -req -in $WK/$2.csr -CA $WK/ca-$1.crt -CAkey $WK/ca-$1.key -CAcreateserial -days 2 -extfile $WK/$2.ext -out $WK/$2.crt 2>/dev/null
  kc -n $NS create secret generic tls-$2 --from-file=tls.crt=$WK/$2.crt --from-file=tls.key=$WK/$2.key >/dev/null
}
mkca a; mkca b
kc -n keycloak-system create secret generic mail-ca --from-file=ca-a.crt=$WK/ca-a.crt >/dev/null && pass "the Secret mail-ca holds the PUBLIC certificate of authority A only (no key)"
hm install keycloak ./keycloak-0.0.0-ci.tgz -n keycloak-system \
  --set-json 'keycloak.truststores=[{"name":"mail-ca","secret":{"name":"mail-ca"}}]' \
  --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set-json 'keycloak.additionalOptions=[{"name":"hostname-backchannel-dynamic","value":"true"}]' \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db > $WK/kc.log 2>&1 \
  && pass "keycloak chart with keycloak.truststores" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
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



live_ready() { # live_ready RELEASE: every KOG object (not the *Configuration kinds, which carry no condition by design; groups keycloak.ogen and identity .krateo.io) of the release HAS Ready=True; a missing condition counts as not ready; the list must not be empty and must hold the KeycloakRealm (so the check cannot pass on nothing)
  hm get manifest $1 -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -e '[.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | (length > 0) and any(.[]; .kind == "KeycloakRealm") and all(.[]; ([(.status.conditions // [])[] | select(.type == "Ready")][0].status) == "True")' >/dev/null
}
seen_count() { hm get manifest $1 -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '[.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | length'; }
not_ready_names() { hm get manifest $1 -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not)) | select(([(.status.conditions // [])[] | select(.type == "Ready")][0].status) != "True") | .kind + "/" + .metadata.name + " (" + (([(.status.conditions // [])[] | select(.type == "Ready")][0].status) // "no Ready condition") + ")"'; }
ready_wait() { # ready_wait LABEL RELEASE
  until_cmd 300 5 live_ready "$2" && pass "$1: every KOG object of release $2 has Ready=True ($(seen_count "$2") looked at, the KeycloakRealm among them)" \
    || { fail "$1: not Ready, or without a Ready condition, in release $2: $(not_ready_names "$2" | tr '\n' ' ')"; }
}

step "mail servers: STARTTLS 587 and implicit TLS 465 with the SMTP sign-in required, authority A; one with authority B (unknown to Keycloak)"
SMTP_USER=mailer
gen | tee $WK/smtp-pass >/dev/null; gen > $WK/smtp-pass-wrong
printf '%s:%s\n' "$SMTP_USER" "$(cat $WK/smtp-pass)" > $WK/smtp-auth
kc -n $NS create secret generic mail-auth --from-file=auth=$WK/smtp-auth >/dev/null
# the credentials as the realm chart reads them: keys username and password of Secrets in the release namespace
for s in keycloak-smtp:smtp-pass keycloak-smtp-wrong:smtp-pass-wrong; do
  kc -n $NS create secret generic ${s%%:*} --from-literal=username=$SMTP_USER --from-file=password=$WK/${s##*:} >/dev/null
done
MAILPIT_IMAGE=${MAILPIT_IMAGE:-axllent/mailpit:v1.28.0@sha256:c076638db1e15662150be4fb62b8a6e96ef6ba5bde90c838a0239225854830f7}
mailserver() { # mailserver NAME AUTHORITY PORT MODE (starttls|tls): the Service listens on PORT, the container on an unprivileged port
  local name=$1 ca=$2 port=$3 mode=$4 cport=$(( $3 + 1000 )) flag=--smtp-require-starttls
  [ "$mode" = tls ] && flag=--smtp-require-tls
  mkcert "$ca" "$name.$NS.svc.cluster.local"
  kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name}
spec:
  selector: {matchLabels: {app: $name}}
  template:
    metadata: {labels: {app: $name}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: mailpit
          image: $MAILPIT_IMAGE
          args: [--smtp, "0.0.0.0:$cport", --smtp-tls-cert, /tls/tls.crt, --smtp-tls-key, /tls/tls.key, $flag, --smtp-auth-file, /auth/auth, --disable-version-check]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          ports: [{containerPort: $cport}, {containerPort: 8025}]
          readinessProbe: {httpGet: {path: /readyz, port: 8025}}
          volumeMounts: [{name: tls, mountPath: /tls, readOnly: true}, {name: auth, mountPath: /auth, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes:
        - {name: tls, secret: {secretName: tls-$name.$NS.svc.cluster.local}}
        - {name: auth, secret: {secretName: mail-auth}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: $name}
spec:
  selector: {app: $name}
  ports:
    - {name: smtp, port: $port, targetPort: $cport}
    - {name: http, port: 8025}
YAML
  kc -n $NS rollout status deploy/$name --timeout=300s >/dev/null && pass "$name: $mode required on $port, SMTP sign-in required, certificate from authority $ca for $name.$NS.svc.cluster.local" || { fail "$name"; kc -n $NS logs deploy/$name --tail=20 2>&1; exit 1; }
}
mailserver mail-starttls a 587 starttls
mailserver mail-ssl a 465 tls
mailserver mail-unknown b 587 starttls
SINK_PORT_starttls=18025 SINK_PORT_ssl=18026 SINK_PORT_unknown=18027
pf -n $NS svc/mail-starttls $SINK_PORT_starttls:8025 & PF_PIDS+=($!)
pf -n $NS svc/mail-ssl $SINK_PORT_ssl:8025 & PF_PIDS+=($!)
pf -n $NS svc/mail-unknown $SINK_PORT_unknown:8025 & PF_PIDS+=($!)
for s in starttls ssl unknown; do p=SINK_PORT_$s; waitfor 24 curl -fsS http://127.0.0.1:${!p}/api/v1/messages && pass "the inbox of mail-$s answers" || { fail "inbox mail-$s"; exit 1; }; done
inbox() { curl -fsS http://127.0.0.1:$(eval echo \$SINK_PORT_$1)/api/v1/messages | jq -r --arg a "$2" '[.messages[]? | select(any(.To[]?; .Address == $a))] | length'; }

REALM=smtp
PERSON=alice EMAIL=alice@example.com
FIXTURES=hack
step "the realm $REALM: one install of this chart, mail off; one person with an address"
realm_values() { # realm_values HOST PORT STARTTLS SSL CREDENTIAL-SECRET
  cat <<YAML
realm:
  name: $REALM
  resetPasswordAllowed: true
  smtp:
    enabled: true
    host: $1
    port: "$2"
    from: keycloak@example.com
    auth: "true"
    authType: basic
    starttls: "$3"
    ssl: "$4"
    credentialsSecret:
      name: $5
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
  passwordPolicy:
    minLength: 12
    expireDays: 90
configuration:
  name: kc-$REALM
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
  name: SMTP portal
  redirectUris:
    - $CALLBACK
YAML
}
H_START=mail-starttls.$NS.svc.cluster.local H_SSL=mail-ssl.$NS.svc.cluster.local H_UNK=mail-unknown.$NS.svc.cluster.local
realm_values $H_START 587 true false keycloak-smtp > $WK/realm-a.yaml
hm install smtp $CHARTTGZ -n $NS -f $WK/realm-a.yaml > $WK/r1.log 2>&1 && pass "release smtp installed (starttls on 587, authType basic)" || { fail "realm install"; tail -20 $WK/r1.log; exit 1; }
ready_wait "install" smtp
smtp_is() { # smtp_is HOST PORT STARTTLS SSL: Keycloak's realm holds exactly this mail setting (never prints the password)
  api GET "" | jq -e --arg h "$1" --arg p "$2" --arg s "$3" --arg l "$4" '.smtpServer | (.host == $h and .port == $p and .starttls == $s and .ssl == $l and .auth == "true")' >/dev/null
}
wait_smtp() { until_cmd 120 5 smtp_is "$@" && pass "Keycloak's realm $REALM holds the mail setting: host $1, port $2, starttls $3, ssl $4, auth true" || { fail "the realm's mail setting did not reach host $1 port $2 starttls $3 ssl $4"; api GET "" | jq -c '.smtpServer | del(.password)'; }; }
wait_smtp $H_START 587 true false
api POST /users -d "{\"username\":\"$PERSON\",\"email\":\"$EMAIL\",\"firstName\":\"Alice\",\"lastName\":\"Test\",\"enabled\":true,\"emailVerified\":true}" >/dev/null && pass "the person $PERSON with $EMAIL exists" || { fail "create person"; exit 1; }
forgot() { # forgot: "Forgot password?" asked over plain HTTP; prints the page's own words
  PUBLIC=$KC_PUBLIC_URL TLS_PORT=$TLS_PORT CLIENT=$CLIENT REDIRECT=$CALLBACK "$(command -v python3)" -I "$HERE/smtp-tls.py" forgot $REALM $PERSON 2>&1 | tee -a $OUT/forgot.log
}
kclog_since() { kc -n keycloak-system logs keycloak-0 --since-time="$1" 2>&1; }
# attempt SINK EXPECT LABEL: ask for the mail; delivered = the inbox of SINK grew by one within 60 s; EXPECT yes|no
attempt() {
  local sink=$1 expect=$2 label=$3 before t0 got=no
  before=$(inbox $sink $EMAIL); t0=$(now)
  forgot
  for _ in $(seq 1 30); do [ "$(inbox $sink $EMAIL)" -gt "$before" ] && { got=yes; break; }; sleep 2; done
  [ "$expect" = no ] && sleep 20 && [ "$(inbox $sink $EMAIL)" -gt "$before" ] && got=yes
  LASTLOG=$(kclog_since $t0)
  echo "$LASTLOG" > $OUT/keycloak-log-$(echo "$label" | tr -c 'a-z0-9\n' '-').txt
  local words="arrived"; [ "$expect" = no ] && words="did not arrive"
  [ "$got" = "$expect" ] && pass "$label: the mail $words (inbox $before -> $(inbox $sink $EMAIL))" || fail "$label: expected arrived=$expect, got $got (inbox $before -> $(inbox $sink $EMAIL))"
}

step "a: starttls true, port 587, the authority is known to Keycloak through keycloak.truststores"
attempt starttls yes "a: Forgot password? over STARTTLS with the sign-in"
step "b: ssl true, port 465 (implicit TLS)"
realm_values $H_SSL 465 false true keycloak-smtp > $WK/realm-b.yaml
hm upgrade smtp $CHARTTGZ -n $NS -f $WK/realm-b.yaml > $WK/r2.log 2>&1 && pass "release smtp upgraded (ssl on 465)" || { fail "upgrade b"; tail -20 $WK/r2.log; exit 1; }
ready_wait "b" smtp; wait_smtp $H_SSL 465 false true
attempt ssl yes "b: Forgot password? over implicit TLS with the sign-in"
step "c: a wrong password (starttls, 587)"
realm_values $H_START 587 true false keycloak-smtp-wrong > $WK/realm-c.yaml
hm upgrade smtp $CHARTTGZ -n $NS -f $WK/realm-c.yaml > $WK/r3.log 2>&1 && pass "release smtp upgraded (the other Secret's password)" || { fail "upgrade c"; tail -20 $WK/r3.log; exit 1; }
ready_wait "c" smtp; wait_smtp $H_START 587 true false
attempt starttls no "c: wrong password"
echo "$LASTLOG" | grep -qiE 'AuthenticationFailedException|535|authentication (failed|credentials invalid)' && pass "c: Keycloak's log says the sign-in was refused ($(echo "$LASTLOG" | grep -iE 'AuthenticationFailedException|535|authentication (failed|credentials invalid)' | head -1 | cut -c1-200))" || { fail "c: Keycloak's log does not say the sign-in was refused"; echo "$LASTLOG" | grep -iE 'mail|smtp' | head -5 | cut -c1-250; }
step "d: a server whose certificate comes from an authority Keycloak does not know (starttls, 587, right password)"
realm_values $H_UNK 587 true false keycloak-smtp > $WK/realm-d.yaml
hm upgrade smtp $CHARTTGZ -n $NS -f $WK/realm-d.yaml > $WK/r4.log 2>&1 && pass "release smtp upgraded (the server of authority B)" || { fail "upgrade d"; tail -20 $WK/r4.log; exit 1; }
ready_wait "d" smtp; wait_smtp $H_UNK 587 true false
attempt unknown no "d: authority B not known"
echo "$LASTLOG" | grep -qiE 'PKIX|certification path|SSLHandshakeException|unable to find valid' && pass "d: Keycloak's log says the certificate path could not be built ($(echo "$LASTLOG" | grep -iE 'PKIX|certification path|SSLHandshakeException|unable to find valid' | head -1 | cut -c1-200))" || { fail "d: Keycloak's log does not name the certificate"; echo "$LASTLOG" | grep -iE 'mail|smtp|ssl' | head -5 | cut -c1-250; }
step "d (control): authority B is added to the Secret in keycloak.truststores: Keycloak restarts (timed), then the same server delivers"
POD_BEFORE=$(kc -n keycloak-system get pod keycloak-0 -o jsonpath='{.metadata.uid}')
T0=$(date +%s)
kc -n keycloak-system create secret generic mail-ca --from-file=ca-a.crt=$WK/ca-a.crt --from-file=ca-b.crt=$WK/ca-b.crt --dry-run=client -o yaml | kc -n keycloak-system apply -f - >/dev/null && pass "the Secret mail-ca now holds the public certificates of A and B"
until_cmd 120 2 sh -c "[ \"\$(kubectl --kubeconfig $KCFG -n keycloak-system get pod keycloak-0 -o jsonpath='{.metadata.uid}' 2>/dev/null)\" != '$POD_BEFORE' ]" && pass "a changed source restarts Keycloak: the pod was replaced $(( $(date +%s) - T0 )) s after the change" || fail "the Keycloak pod was NOT replaced within 240 s after the Secret changed"
until_cmd 120 5 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "Keycloak answers again $(( $(date +%s) - T0 )) s after the change" || fail "Keycloak did not answer within 600 s"
waitfor 60 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s
attempt unknown yes "d (control): the same server, authority B now known"

# ---- what the chart's README says about a ConfigMap source: measured here --------------------------------------------------------------------------
kc_helm() { # kc_helm RELEASE TRUSTSTORES-JSON [more helm args]: the Keycloak chart with the same values as the install, a different list (never --reuse-values)
  local rel=$1 ts=$2; shift 2
  hm upgrade --install "$rel" ./keycloak-0.0.0-ci.tgz -n keycloak-system --set-json "keycloak.truststores=$ts" \
    --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
    --set-json 'keycloak.additionalOptions=[{"name":"hostname-backchannel-dynamic","value":"true"}]' \
    --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db "$@" > $WK/kc-up.log 2>&1
}
serving() { curl -fsS --max-time 4 "$LOCAL/realms/master/.well-known/openid-configuration" >/dev/null 2>&1; }
kc_ready() { kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s >/dev/null 2>&1; }
pod_uid() { kc -n keycloak-system get pod keycloak-0 -o jsonpath='{.metadata.uid}' 2>/dev/null; }
swap_realm_host() { # swap_realm_host HOST: the realm's mail server, everything else as in step a
  realm_values "$1" 587 true false keycloak-smtp > $WK/realm-x.yaml
  hm upgrade smtp $CHARTTGZ -n $NS -f $WK/realm-x.yaml > $WK/r-x.log 2>&1 && pass "release smtp upgraded (mail server $1)" || { fail "realm upgrade for $1"; tail -20 $WK/r-x.log; exit 1; }
  ready_wait "mail server" smtp; wait_smtp "$1" 587 true false
}
# until_trusted SINK SECONDS: asks for the mail every 10 s until the inbox grows (the new authority is trusted) or the time is up; prints the seconds
until_trusted() {
  local sink=$1 max=$2 t0 before; t0=$(date +%s); before=$(inbox $sink $EMAIL)
  while [ $(( $(date +%s) - t0 )) -lt "$max" ]; do
    forgot >/dev/null 2>&1
    sleep 8
    [ "$(inbox $sink $EMAIL)" -gt "$before" ] && { echo $(( $(date +%s) - t0 )); return 0; }
  done
  echo none; return 1
}
step "f: which keys of a ConfigMap are read: a ConfigMap source holding a certificate under a key of any name, and a text file that is no certificate"
mkca c; mkca e
mailserver mail-cm c 587 starttls
mailserver mail-cm2 e 587 starttls
SINK_PORT_cm=18028 SINK_PORT_cm2=18029
pf -n $NS svc/mail-cm $SINK_PORT_cm:8025 & PF_PIDS+=($!)
pf -n $NS svc/mail-cm2 $SINK_PORT_cm2:8025 & PF_PIDS+=($!)
for sk in cm cm2; do p=SINK_PORT_$sk; waitfor 24 curl -fsS http://127.0.0.1:${!p}/api/v1/messages || { fail "inbox mail-$sk"; exit 1; }; done
kc -n keycloak-system create configmap mail-ca-cm --from-file=anything.txt=$WK/ca-c.crt --from-literal=notes.md='this file is not a certificate' >/dev/null && pass "the ConfigMap mail-ca-cm holds authority C's public certificate under the key anything.txt and a text file notes.md"
POD0=$(pod_uid); T0=$(date +%s)
TS_BOTH='[{"name":"mail-ca","secret":{"name":"mail-ca"}},{"name":"mail-ca-cm","configMap":{"name":"mail-ca-cm"}}]'
kc_helm keycloak "$TS_BOTH" && pass "helm upgrade keycloak: a ConfigMap entry added next to the Secret" || { fail "helm upgrade with the ConfigMap"; tail -20 $WK/kc-up.log; exit 1; }
until_cmd 120 2 sh -c "[ \"\$(kubectl --kubeconfig $KCFG -n keycloak-system get pod keycloak-0 -o jsonpath='{.metadata.uid}' 2>/dev/null)\" != '$POD0' ]" && echo "MEASURED: adding a ConfigMap entry replaced the pod $(( $(date +%s) - T0 )) s after the upgrade" || fail "f: VOID: the pod was not replaced within 240 s after a ConfigMap entry was added, so the restart time could not be measured"
until_cmd 120 5 serving && pass "Keycloak starts and answers with a text file in the ConfigMap's folder ($(( $(date +%s) - T0 )) s after the upgrade): a file that is no certificate did not stop it" || fail "Keycloak does not answer with notes.md in the ConfigMap"
waitfor 60 kc_ready
echo "MEASURED: the folder of the source in the pod: $(kc -n keycloak-system exec keycloak-0 -- ls /opt/keycloak/conf/truststores/configmap-mail-ca-cm 2>&1 | tr '\n' ' ')"
echo "MEASURED: Keycloak's log about the text file: $(kc -n keycloak-system logs keycloak-0 2>&1 | grep -i -E 'notes.md|truststore|not a valid|could not parse|skipp' | head -3 | cut -c1-240 | tr '\n' '|')"
swap_realm_host mail-cm.$NS.svc.cluster.local
attempt cm yes "f: the certificate under the key anything.txt of the ConfigMap is trusted"

step "g: the CA in the ConfigMap changes (C replaced by E): restart, and the time until the new authority is trusted"
swap_realm_host mail-cm2.$NS.svc.cluster.local
attempt cm2 no "g (before): authority E is not known yet"
POD1=$(pod_uid); T0=$(date +%s)
kc -n keycloak-system create configmap mail-ca-cm --from-file=anything.txt=$WK/ca-e.crt --from-literal=notes.md='this file is not a certificate' --dry-run=client -o yaml | kc -n keycloak-system apply -f - >/dev/null && pass "the ConfigMap's certificate is replaced by E's"
TT=$(until_trusted cm2 420)
[ "$TT" != none ] && pass "g: authority E is trusted $TT s after the change (the mail of Forgot password? arrived)" || fail "g: authority E was not trusted within 420 s"
[ "$(pod_uid)" != "$POD1" ] && echo "MEASURED: a changed ConfigMap replaced the Keycloak pod: yes" || echo "MEASURED: a changed ConfigMap replaced the Keycloak pod: no (the same pod uid)"
waitfor 60 kc_ready
swap_realm_host mail-cm.$NS.svc.cluster.local
attempt cm no "g: authority C is no longer trusted after it left the ConfigMap"

step "e: the credentials stay out of Keycloak's log and the controllers' logs"
kc -n keycloak-system logs keycloak-0 > $WK/kc-all.log 2>&1
for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(realm|controller)$'); do kc -n $NS logs "$d" --tail=-1 >> $WK/kc-all.log 2>&1; done
[ -s $WK/kc-all.log ] && [ "$(grep -c -F -f $WK/smtp-pass -f $WK/smtp-pass-wrong $WK/kc-all.log)" = 0 ] && pass "e: neither SMTP password appears in the logs ($(wc -l < $WK/kc-all.log) lines read)" || fail "e: a password is in the logs, or the logs are empty"

# last, so that it cannot endanger the checks above
step "h: a ConfigMap that does not exist and is not optional: an instance that is RUNNING, then a fresh one"
POD2=$(pod_uid); T0=$(date +%s)
TS_MISSING='[{"name":"mail-ca","secret":{"name":"mail-ca"}},{"name":"mail-ca-cm","configMap":{"name":"mail-ca-cm"}},{"name":"late","configMap":{"name":"late-ca"}}]'
kc_helm keycloak "$TS_MISSING" && pass "helm upgrade keycloak: a third entry names the ConfigMap late-ca, which does not exist" || { fail "helm upgrade with a missing ConfigMap"; tail -20 $WK/kc-up.log; exit 1; }
SERVED=0; TOTAL=0
for _ in $(seq 1 24); do TOTAL=$((TOTAL+1)); serving && SERVED=$((SERVED+1)); sleep 5; done
echo "MEASURED: 120 s after the option was switched on without the ConfigMap: Keycloak answered $SERVED of $TOTAL times; pod replaced: $([ "$(pod_uid)" != "$POD2" ] && echo yes || echo no); pod: $(kc -n keycloak-system get pod keycloak-0 --no-headers 2>&1 | tr -s ' ' | cut -c1-80); Keycloak CR: $(kc -n keycloak-system get keycloak keycloak -o json | jq -c '[.status.conditions[]? | {type, status, message}]' | cut -c1-400)"
echo "MEASURED: annotations of the StatefulSet naming what is missing: $(kc -n keycloak-system get sts keycloak -o json | jq -c '.metadata.annotations | with_entries(select(.key | test("missing|watch")))')"
kc -n keycloak-system create configmap late-ca --from-file=late.crt=$WK/ca-c.crt >/dev/null; T1=$(date +%s)
until_cmd 120 5 serving && echo "MEASURED: the ConfigMap created: Keycloak answers $(( $(date +%s) - T1 )) s later" || fail "h: VOID: Keycloak did not answer within 600 s after the missing ConfigMap was created"
waitfor 120 kc_ready && pass "h: Keycloak is Ready again $(( $(date +%s) - T1 )) s after the ConfigMap was created" || fail "h: Keycloak is not Ready after the ConfigMap was created"
# fresh instance: a second Keycloak (its own database, the same chart) whose only truststore entry is a missing ConfigMap
kc -n keycloak-system exec deploy/keycloak-postgres -- psql -U keycloak -d postgres -c 'create database kcfresh' >/dev/null 2>&1 || fail "h: VOID: the database for the fresh instance could not be made, so the fresh start could not be measured"
if kc_helm kcfresh '[{"name":"nope","configMap":{"name":"no-such-ca"}}]' --set keycloak.name=kcfresh --set db.database=kcfresh --set keycloak.hostname=https://kcfresh.example.com --set bootstrapAdmin.enabled=false --set bootstrapAdmin.service.enabled=false; then
  sleep 90
  echo "MEASURED: a FRESH instance with a missing, non-optional ConfigMap after 90 s: pods: $(kc -n keycloak-system get pods -l app.kubernetes.io/instance=kcfresh --no-headers 2>&1 | tr -s ' ' | cut -c1-90 | tr '\n' '|'); Keycloak CR: $(kc -n keycloak-system get keycloak kcfresh -o json 2>/dev/null | jq -c '[.status.conditions[]? | {type, status, message}]' | cut -c1-300)"
  kc -n keycloak-system create configmap no-such-ca --from-file=ca.crt=$WK/ca-c.crt >/dev/null; T2=$(date +%s)
  waitfor 120 kc -n keycloak-system wait --for=condition=Ready keycloak/kcfresh --timeout=5s && echo "MEASURED: the fresh instance is Ready $(( $(date +%s) - T2 )) s after the ConfigMap was created" || fail "h: the fresh instance was NOT Ready 600 s after the ConfigMap was created"
else
  fail "h: VOID: the fresh instance could not be installed, so the fresh start could not be measured: $(tail -3 $WK/kc-up.log | tr '\n' ' ' | cut -c1-300)"
fi

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV oasgen=$OASGENV authn=$AUTHNV snowplow=$SNOWV"
exit $FAILS
