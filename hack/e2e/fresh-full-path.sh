#!/usr/bin/env bash
# Kind end-to-end of a FRESH install in full-path mode: an empty cluster, THIS chart (the working tree) installed once with
# groupsFullPath: true and groupsFullPathTransition: false (no later helm upgrade), then REAL browser sign-ins whose tokens are read.
#
#   KOG_VERSION=0.36.0 KC_CHART_VERSION=0.14.0 OASGEN_VERSION=1.17.0 hack/e2e/fresh-full-path.sh
#
# Setup: groups admins, devs, tenants -> [test, other]; oidcConfig.allowedGroups /admins, /devs, /tenants/test; local users made by the
# chart's users[] (admin in admins, dev in devs), one more local user in /tenants and /tenants/test (see "memberships" below); one upstream realm
# of the same Keycloak as an OIDC identity provider with includeAncestors mappers (team-a -> /tenants/test, team-b -> /tenants/other).
# Acceptance lines (PASS/FAIL, labelled A1..A8), the exit status is the number of FAIL lines:
#   A1  every KOG object of the one install HAS Ready=True (kinds named), and the release was installed exactly once
#   A2  the local admin's id_token groups claim is exactly ["/admins"] (the whole sorted list, never "contains")
#   A3  the user in tenants and tenants/test: exactly ["/tenants","/tenants/test"]
#   A4  a brokered user from the upstream realm mapped to /tenants/test: exactly ["/tenants","/tenants/test"] and nothing of /tenants/other
#   A5  no groups entry of any token read here (id tokens and authn's results) lacks a leading "/"
#   A6  authn admits the admitted users (status 200, groups in its result and in its JWT equal the full paths) and refuses a user in no
#       allowed group at authn: HTTP 403, reason Forbidden, cause GroupNotAllowed
#   A7  control: the real admin claim compared with the bare form ["admins"] MUST mismatch (the comparison can fail)
#   A8  the allowedGroups of every OIDCConfig the chart created are full paths only
# authn adds its own marker group krateo:principal:human to a human's result and JWT: by design (the krateo: prefix is reserved for authn, and the chart
# refuses it in allowedGroups). A6 therefore expects the full paths PLUS exactly that marker, as whole sorted lists (any other extra entry fails); A5 requires
# every entry of a KEYCLOAK token to start with "/" without exception, and of authn's lists every entry but that marker; the A5 control shows no Keycloak
# token holds a krateo: entry, so the marker cannot come from the identity provider.
# loginTheme krateo is set on the realm (T1..T3): the sign-ins and the first password are done by a real headless browser (hack/e2e/browser-signin.py), and the pages must
# load the krateo theme (the upstream realm, with no loginTheme, is the control).
# The first administrator (R0..R3, then A2): declared only in users[] (no password anywhere in values), with the realm's smtp pointing at a mailpit sink.
#   R1 a sign-in attempt before anything fails; R2 Forgot password? delivers exactly one mail; R3 the emailed link lets the user set a password with no
#   administrator and no Admin API call (the only Admin API use for this user is a read of its credentials list, R0); then A2 is that user's sign-in.
# Every credential is generated inside this script and never printed; JWT payloads are decoded here and only groups and subjects are printed.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.14.0} KOGV=${KOG_VERSION:-0.36.0} ILV=${IDENTITY_LIFECYCLE_VERSION:-0.18.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-fresh-fullpath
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
REALM=fullpath
REL=fp
OIDCNAME=keycloak
UP=upstream
# The upstream realm is served under its own host name (a second Service of the same Keycloak), so the realm under test reaches it in cluster.
UPSTREAM_URL=http://upstream-idp.keycloak-system.svc.cluster.local:8080
CALLBACK=http://127.0.0.1:65500/callback
CLIENT=fp-portal
PF_PIDS=()
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  for p in "${PF_PIDS[@]}"; do kill "$p" 2>/dev/null; done
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,keycloakrealm,keycloakgroup,keycloaksubgroup,keycloakuser,keycloakidentityprovider,keycloakidentityprovidermapper,groupmemberships.identity.krateo.io,oidcconfig -o yaml 2>&1 | sed -E 's/(password|secret|signingCertificate)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(subgroup|group|realm|user|controller)$'); do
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

step "kind cluster (oasgen $OASGENV, authn $AUTHNV, snowplow $SNOWV, identity-lifecycle $ILV)"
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
pull $P/identity-lifecycle-crds $ILV; pull $P/identity-lifecycle $ILV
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

step "keycloak-config-kog $KOGV, identity-lifecycle-crds $ILV"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
waitfor 60 kc get crd keycloaksubgroups.keycloak.ogen.krateo.io && pass "KeycloakSubGroup CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods
# The released CRDs of the GroupMembership kind the chart renders for users[].groups; its controller is installed below, once the chart's
# own Secret for it exists (the chart is installed ONCE, before the controller).
hm install identity-lifecycle-crds ./identity-lifecycle-crds-$ILV.tgz -n $NS > $WK/il1.log 2>&1 && pass "identity-lifecycle-crds $ILV" || { fail "identity-lifecycle-crds"; tail $WK/il1.log; exit 1; }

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
KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt

step "the upstream realm (a test fixture, made through the admin API): groups, users, one confidential OIDC client"
kc -n keycloak-system get svc keycloak-service -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"upstream-idp"},spec:{selector:.spec.selector,ports:[{port:8080,targetPort:.spec.ports[0].targetPort}]}}' | kc -n keycloak-system apply -f - >/dev/null \
  && pass "Service upstream-idp created (same pods as keycloak-service)" || { fail "Service upstream-idp"; exit 1; }
c=$(jq -n --arg r $UP --arg f "$UPSTREAM_URL" '{realm:$r,enabled:true,attributes:{frontendUrl:$f}}' | rapi POST "" --data-binary @- -o /dev/null -w '%{http_code}')
[ "$c" = 201 ] && pass "upstream realm $UP created" || { fail "upstream realm: HTTP $c"; exit 1; }
[ "$(curl -fsS "$LOCAL/realms/$UP/.well-known/openid-configuration" | jq -r .issuer)" = "$UPSTREAM_URL/realms/$UP" ] && pass "upstream issuer is $UPSTREAM_URL/realms/$UP (frontendUrl)" || fail "upstream issuer differs"
for g in team-a team-b; do uapi POST /groups -d "$(jq -nc --arg n $g '{name:$n}')" -o /dev/null; done
gen > $WK/up-secret
jq -n --rawfile s $WK/up-secret --arg cb "$KC_PUBLIC_URL/realms/$REALM/broker/upstream-oidc/endpoint" \
  '{clientId:"downstream-broker",protocol:"openid-connect",publicClient:false,standardFlowEnabled:true,directAccessGrantsEnabled:false,secret:$s,redirectUris:[$cb],
    protocolMappers:[{name:"groups",protocol:"openid-connect",protocolMapper:"oidc-group-membership-mapper",config:{"claim.name":"groups","full.path":"false","id.token.claim":"true","access.token.claim":"true","userinfo.claim":"true"}}]}' > $WK/up-client.json
c=$(uapi POST /clients --data-binary @$WK/up-client.json -o /dev/null -w '%{http_code}'); rm -f $WK/up-client.json
[ "$c" = 201 ] && pass "upstream client downstream-broker created (confidential, groups claim without full paths)" || { fail "upstream client: HTTP $c"; exit 1; }
# the same secret, by reference, for the provider under test
kc -n $NS create secret generic upstream-oidc-client --from-file=clientSecret=$WK/up-secret >/dev/null && pass "Secret upstream-oidc-client created for clientSecretRef" || fail "client secret Secret"
uid() { uapi GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
ugid() { uapi GET "/group-by-path/$1" | jq -r '.id // empty'; }
mkuser() { # mkuser NAME GROUP
  local n=$1 g=$2 id c
  c=$(jq -nc --arg u $n '{username:$u,email:($u+"@example.com"),firstName:"First",lastName:"Last",enabled:true,emailVerified:true}' | uapi POST /users --data-binary @- -o /dev/null -w '%{http_code}')
  [ "$c" = 201 ] || { fail "upstream user $n: HTTP $c"; return; }
  id=$(uid $n)
  gen > $WK/pw-$n
  jq -n --rawfile v $WK/pw-$n '{type:"password",temporary:false,value:$v}' | uapi PUT /users/$id/reset-password --data-binary @- -o /dev/null
  uapi PUT /users/$id/groups/$(ugid $g) -o /dev/null
}
mkuser up-test team-a; mkuser up-other team-b
[ "$(uapi GET /users/$(uid up-test)/groups | jq -c '[.[].name]')" = '["team-a"]' ] && pass "upstream users: up-test in team-a, up-other in team-b" || fail "upstream users' groups differ"

step "mail sink (mailpit): the realm's smtp points at it"
kc -n $NS apply -f $HERE/fixtures/mailpit.yaml >/dev/null
kc -n $NS rollout status deploy/mailpit --timeout=300s >/dev/null && pass "mailpit" || { fail "mailpit"; kc -n $NS logs deploy/mailpit --tail=30 2>&1; exit 1; }
pf -n $NS svc/mailpit 18025:8025 & PF_PIDS+=($!)
waitfor 24 curl -fsS http://127.0.0.1:18025/api/v1/messages && pass "port-forward serves the mail sink" || { fail "port-forward mailpit"; exit 1; }

step "ONE helm install of THIS chart: groupsFullPath true, groupsFullPathTransition false, from an empty realm"
cat > $WK/fp-values.yaml <<YAML
realm:
  name: $REALM
  loginTheme: krateo
  accountTheme: krateo
  resetPasswordAllowed: true
  smtp:
    enabled: true
    host: mailpit.$NS.svc.cluster.local
    port: "1025"
    from: keycloak@example.com
    auth: "false"
    starttls: "false"
    ssl: "false"
configuration:
  name: keycloak-admin
userProfile:
  enabled: false
emailActionsClient:
  enabled: false
parentClient:
  enabled: true
  clientId: $CLIENT
  name: Full path portal
  redirectUris:
    - $CALLBACK
groupsFullPath: true
groupsFullPathTransition: false
groups:
  - name: admins
  - name: devs
  - name: tenants
    children:
      - name: test
      - name: other
oidcConfig:
  enabled: true
  name: $OIDCNAME
  keycloakUrl: $KC_PUBLIC_URL
  discoveryUrl: $KC_URL/realms/$REALM/.well-known/openid-configuration
  allowedGroups:
    - /admins
    - /devs
    - /tenants/test
# A second OIDCConfig the chart creates (a public client), so assertion A8 covers every OIDCConfig and not only the portal's.
publicClients:
  - clientId: example-cli
    name: Example CLI
    redirectUris:
      - http://127.0.0.1:8250/callback
    oidcConfig:
      enabled: true
      name: example-cli
      redirectURI: http://127.0.0.1:8250/callback
identityLifecycle:
  enabled: true
  baseURL: $KC_URL
users:
  # The first administrator: no password anywhere in values; it sets one through "Forgot password?" (step "the first administrator").
  # firstName and lastName are declared: Keycloak 26's default user profile requires them, and without them the first sign-in after the reset stops at
  # an update-profile page (measured in an earlier run of this test: "Please specify this field").
  - username: fp-admin
    firstName: Full
    lastName: Admin
    email: fp-admin@example.com
    emailVerified: true
    groups:
      - admins
  - username: fp-dev
    firstName: Full
    lastName: Dev
    email: fp-dev@example.com
    emailVerified: true
    groups:
      - devs
  # Both memberships of this user are managed outside the chart (below): users[].groups names top-level groups only, so it cannot say
  # /tenants/test, and the chart refuses a users[] entry whose groups hold no admitted group unless groups is [].
  - username: fp-tenant
    firstName: Full
    lastName: Tenant
    email: fp-tenant@example.com
    emailVerified: true
    groups: []
identityProviders:
  - alias: upstream-oidc
    providerId: oidc
    trustEmail: true
    firstBrokerLoginFlowAlias: first broker login
    syncMode: FORCE
    clientSecretRef:
      name: upstream-oidc-client
      key: clientSecret
    oidc:
      clientId: downstream-broker
      clientAuthMethod: client_secret_post
      issuer: $UPSTREAM_URL/realms/$UP
      authorizationUrl: $UPSTREAM_URL/realms/$UP/protocol/openid-connect/auth
      tokenUrl: $UPSTREAM_URL/realms/$UP/protocol/openid-connect/token
      jwksUrl: $UPSTREAM_URL/realms/$UP/protocol/openid-connect/certs
      useJwksUrl: true
      validateSignature: true
      defaultScope: openid email profile
    mappers:
      - name: team-a-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: /tenants/test
        includeAncestors: true
        claims:
          - key: groups
            value: team-a
      - name: team-b-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: /tenants/other
        includeAncestors: true
        claims:
          - key: groups
            value: team-b
YAML
hm install $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml > $WK/r1.log 2>&1 && pass "release $REL installed (one helm install; groupsFullPath true, transition false)" || { fail "release $REL"; tail -20 $WK/r1.log; exit 1; }
[ "$(hm history $REL -n $NS -o json | jq length)" = 1 ] && pass "release $REL has exactly one revision (no later helm upgrade)" || fail "release $REL has $(hm history $REL -n $NS -o json | jq length) revisions"
hm get values $REL -n $NS -o json | jq -e '.groupsFullPath == true and .groupsFullPathTransition == false' >/dev/null && pass "release values: groupsFullPath true, groupsFullPathTransition false" || fail "release values differ"

step "identity-lifecycle $ILV controller (reads the Secret the chart's ExternalSecret mints) and the memberships of fp-tenant"
waitfor 60 kc -n $NS get secret identity-lifecycle-idp && pass "identity-lifecycle-idp Secret exists (ESO)" || { fail "identity-lifecycle-idp Secret missing"; kc -n $NS get externalsecret; exit 1; }
hm install identity-lifecycle ./identity-lifecycle-$ILV.tgz -n $NS \
  --set groupMemberships.kog.configurationRef.name=keycloak-admin --set groupMemberships.kog.configurationRef.namespace=$NS \
  --set "identityProvider.secretRefs[0].namespace=$NS" --set "identityProvider.secretRefs[0].name=identity-lifecycle-idp" > $WK/il2.log 2>&1 \
  && pass "identity-lifecycle $ILV (secretRefs: identity-lifecycle-idp)" || { fail "identity-lifecycle chart"; tail $WK/il2.log; exit 1; }
kc -n $NS rollout status deploy/identity-lifecycle-controller --timeout=300s >/dev/null && pass "identity-lifecycle controller Ready" || { fail "identity-lifecycle controller not Ready"; kc -n $NS get pods; kc -n $NS logs deploy/identity-lifecycle-controller --tail=40; exit 1; }
# The GroupMembership kind is the chart's own (identity-lifecycle's); these two carry full paths, which it accepts.
for g in tenants tenants/test; do
  n=fpx-fp-tenant-${g//\//-}
  kc -n $NS apply -f - >/dev/null <<YAML || fail "GroupMembership $n not applied"
apiVersion: identity.krateo.io/v1alpha1
kind: GroupMembership
metadata:
  name: $n
  labels:
    identity.krateo.io/user: fp-tenant
    app.kubernetes.io/part-of: fresh-full-path-e2e
spec:
  username: fp-tenant
  group: /$g
  identityProvider:
    type: keycloak
    baseURL: $KC_URL
    realm: $REALM
    clientID: identity-lifecycle
    clientSecretRef:
      name: identity-lifecycle-idp
      key: clientSecret
      namespace: $NS
YAML
done

step "A1: every declared kind of the one install becomes Ready"
# The live objects of the release's manifest, read back from the cluster. Kinds that carry no Ready condition by design are named, never skipped silently.
live_ready() { # every KOG object (not the *Configuration kinds, which carry no condition by design; groups keycloak.ogen and identity .krateo.io) of the release HAS Ready=True; a missing condition counts as not ready; the list must not be empty and must hold the KeycloakRealm (so the check cannot pass on nothing)
  hm get manifest $REL -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -e '[.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | (length > 0) and any(.[]; .kind == "KeycloakRealm") and all(.[]; ([(.status.conditions // [])[] | select(.type == "Ready")][0].status) == "True")' >/dev/null
}
seen_count() { hm get manifest $REL -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '[.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | length'; }
not_ready_names() { hm get manifest $REL -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '.items[] | select((.apiVersion | test("^(keycloak[.]ogen|identity)[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not)) | select(([(.status.conditions // [])[] | select(.type == "Ready")][0].status) != "True") | .kind + "/" + .metadata.name + " (" + (([(.status.conditions // [])[] | select(.type == "Ready")][0].status) // "no Ready condition") + ")"'; }
xready() { kc -n $NS get groupmemberships.identity.krateo.io -l app.kubernetes.io/part-of=fresh-full-path-e2e -o json | jq -e '(.items | length == 2) and ([.items[] | [.status.conditions[]? | select(.type == "Ready")][0].status] | all(. == "True"))' >/dev/null; }
until_cmd 300 5 live_ready && until_cmd 60 5 xready && A1=ok || { A1=bad; echo "not Ready, or without a Ready condition: $(not_ready_names | tr '\n' ' ')"; }
hm get manifest $REL -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '.items[] | [.kind, .metadata.name, (([.status.conditions[]? | select(.type == "Ready")][0].status) // "no-Ready-condition")] | @tsv' | sort | tee $OUT/ready.tsv
if [ $A1 = ok ]; then
  pass "A1: every KOG object of release $REL has Ready=True ($(seen_count) looked at, the KeycloakRealm among them; $(awk -F'\t' '$3=="True"' $OUT/ready.tsv | wc -l | tr -d ' ') objects; the two extra GroupMemberships of fp-tenant too)"
else
  fail "A1: objects not Ready: $(awk -F'\t' '$3!="True" && $3!="no-Ready-condition"' $OUT/ready.tsv | tr '\t' ' ' | tr '\n' ';')"
fi
awk -F'\t' '$3=="no-Ready-condition"{print $1}' $OUT/ready.tsv | sort -u | tr '\n' ' ' | sed 's/^/kinds with no Ready condition (configuration or generator objects): /'; echo
[ "$(awk -F'\t' '$3=="True"{print $1}' $OUT/ready.tsv | sort -u | grep -cE '^(KeycloakRealm|KeycloakGroup|KeycloakSubGroup|KeycloakUser|KeycloakClient|GroupMembership|KeycloakIdentityProvider|KeycloakIdentityProviderMapper)$')" = 8 ] \
  && pass "A1: the Ready kinds include realm, group, subgroup, user, client, group membership, identity provider and mapper" || fail "A1: a core kind is missing from the Ready objects: $(awk -F'\t' '$3=="True"{print $1}' $OUT/ready.tsv | sort -u | tr '\n' ' ')"

step "state before any sign-in: Keycloak holds what the install declared"
has_group() { [ -n "$(api GET "/group-by-path/$1" | jq -r '.id // empty')" ]; }
until_cmd 60 5 has_group admins && until_cmd 60 5 has_group tenants/test && until_cmd 60 5 has_group tenants/other && pass "groups /admins and /tenants/test and /tenants/other exist in Keycloak" || { fail "a declared group is missing"; exit 1; }
client_present() { [ "$(api GET "/clients?clientId=$CLIENT" | jq 'length')" = 1 ]; }
idp_present() { [ "$(api GET /identity-provider/instances/upstream-oidc | jq -r .alias)" = upstream-oidc ]; }
until_cmd 60 5 client_present && pass "client $CLIENT exists in Keycloak" || { fail "client $CLIENT missing"; exit 1; }
until_cmd 60 5 idp_present && pass "identity provider upstream-oidc exists in Keycloak" || { fail "provider missing"; exit 1; }
dn_uid() { api GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
have_user() { [ -n "$(dn_uid "$1")" ]; }
dn_groups() { api GET "/users/$(dn_uid "$1")/groups" | jq -c '[.[].path] | sort'; }
# the local users' passwords are fixtures set through the admin API (the chart renders no credential)
for u in fp-admin fp-dev fp-tenant; do
  until_cmd 60 5 have_user $u || { fail "user $u is not in Keycloak"; exit 1; }
  [ $u = fp-admin ] && continue  # the first administrator gets no password from this script (below)
  gen > $WK/pw-$u
  c=$(jq -n --rawfile v $WK/pw-$u '{type:"password",temporary:false,value:$v}' | api PUT /users/$(dn_uid $u)/reset-password --data-binary @- -o /dev/null -w '%{http_code}')
  [ "$c" = 204 ] && echo "password set for $u" || fail "password for $u: HTTP $c"
done
mem_is() { [ "$(dn_groups "$1")" = "$2" ]; }
until_cmd 60 5 mem_is fp-admin '["/admins"]' && until_cmd 60 5 mem_is fp-dev '["/devs"]' && until_cmd 60 5 mem_is fp-tenant '["/tenants","/tenants/test"]' \
  && pass "Keycloak memberships: fp-admin /admins; fp-dev /devs; fp-tenant /tenants and /tenants/test" \
  || fail "memberships: admin $(dn_groups fp-admin) dev $(dn_groups fp-dev) tenant $(dn_groups fp-tenant)"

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
bsi() { # bsi MODE ARGS...: the browser script, secrets only through files; prints its KEY=value lines
  VERIFIER=$VERIFIER TLS_PORT=$TLS_PORT UPSTREAM_PORT=18080 PUBLIC=$KC_PUBLIC_URL UPSTREAM=$UPSTREAM_URL REALM=$REALM CLIENT=$CLIENT REDIRECT=$CALLBACK MAIL=http://127.0.0.1:18025 \
    CODE_FILE=$WK/code THEMES_FILE=$WK/themes.txt SHOTS=$OUT/shots "$WK/venv/bin/python" -I -u "$HERE/browser-signin.py" "$@"
}
drive() { # drive USER -> RESULT=callback | loginerror | stuck ; CODE (never printed): a real browser sign-in to the portal client
  local user=$1
  rm -f $WK/code; RESULT=stuck; LAST_PAGE_ERR=; CODE=
  bsi signin $user $WK/pw-$user $IDP > $WK/bsi.out 2>&1
  sed "s/^/  [$user] /" $WK/bsi.out | grep -v '^  \[[^]]*\] \(result\|error\|code\)=' 
  RESULT=$(sed -n 's/^result=//p' $WK/bsi.out); LAST_PAGE_ERR=$(sed -n 's/^error=//p' $WK/bsi.out)
  [ -z "$RESULT" ] && { RESULT=stuck; LAST_PAGE_ERR="the browser script failed: $(tail -3 $WK/bsi.out | tr '\n' ' ' | cut -c1-200)"; }
  [ "$RESULT" = callback ] && [ -s $WK/code ] && CODE=$(cat $WK/code)
  [ "$RESULT" = callback ] && [ -z "$CODE" ] && { RESULT=stuck; LAST_PAGE_ERR="no code at the callback"; }
  rm -f $WK/code
}
# the payload of a JWT on stdin-less argument, as JSON (decoded here, never printed whole)
claims() { local p; p=$(printf %s "$1" | cut -d. -f2 | tr '_-' '/+'); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; printf %s "$p" | base64 -d 2>/dev/null; }
# every groups list read by this run: {src, user, groups}, for the leading-slash check A5
: > $WK/seen.jsonl
seen() { jq -nc --arg s "$1" --arg u "$2" --argjson g "$3" '{src:$s,user:$u,groups:$g}' >> $WK/seen.jsonl; }
# the portal client's groups claim and subject for the sign-in just driven (the code exchange); prints "SUB<TAB>GROUPS-JSON", or ERR<status>
id_claims() {
  local c; c=$(curl -sS -o $WK/dtok.json -w '%{http_code}' -X POST "$LOCAL/realms/$REALM/protocol/openid-connect/token" -d grant_type=authorization_code -d client_id=$CLIENT \
    --data-urlencode "code=$CODE" --data-urlencode "redirect_uri=$CALLBACK" --data-urlencode "code_verifier=$VERIFIER")
  [ "$c" = 200 ] || { echo "ERR$c"; return; }
  claims "$(jq -r .id_token $WK/dtok.json)" | jq -r '[(.preferred_username // .sub), ((.groups // []) | sort | tojson)] | @tsv'
}
TOKEN_GOT=
token_check() { # token_check ID USER WANT-JSON LABEL: a fresh browser sign-in, the id_token's whole sorted groups claim equals WANT (TOKEN_GOT is empty when it failed)
  local id=$1 u=$2 want=$3 label=$4 out sub got
  TOKEN_GOT=
  drive $u
  [ "$RESULT" = callback ] || { fail "$id: $label: $u sign-in ended RESULT=$RESULT ($LAST_PAGE_ERR)"; return; }
  out=$(id_claims)
  case "$out" in ERR*) fail "$id: $label: $u code exchange $out"; return;; esac
  sub=$(echo "$out" | cut -f1); got=$(echo "$out" | cut -f2)
  seen idtoken "$u" "$got"
  [ "$got" = "$want" ] && pass "$id: $label: $u (token user $sub) id_token groups claim == $want" || fail "$id: $label: $u (token user $sub) id_token groups claim is $got, want $want"
  TOKEN_GOT=$got
}
IDP=
step "the first administrator: no credential, then Forgot password? -> mail -> new password, no Admin API call"
# read-only look (Admin API GET), the only Admin API use for fp-admin: the user has no credential at all
[ "$(api GET /users/$(dn_uid fp-admin)/credentials | jq length)" = 0 ] && pass "R0: fp-admin has no credential in Keycloak" || fail "R0: fp-admin already has a credential"
gen > $WK/pw-fp-admin   # a guess at a password: there is none to know
drive fp-admin
[ "$RESULT" = loginerror ] && pass "R1: before anything else, a sign-in attempt for fp-admin fails (login page answers invalid credentials: $LAST_PAGE_ERR)" || fail "R1: a sign-in attempt for fp-admin ended RESULT=$RESULT, want loginerror"
rm -f $WK/pw-fp-admin
bsi reset fp-admin fp-admin@example.com $WK/pw-fp-admin > $WK/reset.out 2>&1; cat $WK/reset.out
grep -qx 'forgot_link_on_signin_page=yes' $WK/reset.out && pass "R2: the realm's real sign-in page offers Forgot password?" || fail "R2: no Forgot password? link on the sign-in page"
grep -qx 'mails=1' $WK/reset.out && pass "R2: Forgot password? for fp-admin delivered exactly one mail to the sink (fp-admin@example.com)" || fail "R2: mails to the sink: $(grep '^mails=' $WK/reset.out)"
grep -qx 'link_found=yes' $WK/reset.out && grep -qx 'link_host=keycloak.example.com' $WK/reset.out && pass "R3: the mail holds a reset link on host keycloak.example.com (the realm's public host; link and token not printed)" || fail "R3: no reset link in the mail on keycloak.example.com"
grep -qx 'password_form=yes' $WK/reset.out && [ -s $WK/pw-fp-admin ] && pass "R3: following the emailed link in a browser with no session led to a new-password form, submitted by the user (no administrator, no Admin API call)" || fail "R3: the emailed link did not lead to a password form"
IDP=
token_check A2 fp-admin '["/admins"]' "local admin (first administrator, password set through Forgot password?), real browser sign-in"; ADMIN_GOT=$TOKEN_GOT
token_check A2 fp-dev '["/devs"]' "local dev"
token_check A3 fp-tenant '["/tenants","/tenants/test"]' "local user in tenants and tenants/test"
IDP=upstream-oidc
token_check A4 up-test '["/tenants","/tenants/test"]' "brokered user from upstream team-a (mapped to /tenants/test, includeAncestors)"
[ -n "$TOKEN_GOT" ] && echo "$TOKEN_GOT" | jq -e 'map(select(. == "/tenants/other")) | length == 0' >/dev/null && pass "A4: the brokered up-test token carries nothing from /tenants/other" || fail "A4: the brokered up-test token carries /tenants/other: $TOKEN_GOT"
token_check A4 up-other '["/tenants","/tenants/other"]' "brokered control from upstream team-b (mapped to /tenants/other)"
IDP=

step "T: the realm's sign-in pages carry our theme; the upstream realm's do not"
[ "$(api GET "" | jq -r .loginTheme)" = krateo ] && pass "T1: Keycloak holds loginTheme krateo for realm $REALM (declared by realm.loginTheme)" || fail "T1: realm loginTheme is $(api GET "" | jq -r .loginTheme)"
[ "$(api GET "" | jq -r .accountTheme)" = krateo ] && pass "T4: Keycloak holds accountTheme krateo for realm $REALM (declared by realm.accountTheme; keycloak-config-kog $KOGV)" || fail "T4: realm accountTheme is $(api GET "" | jq -r .accountTheme)"
cat $WK/themes.txt | sort -u | sed 's/^/browser saw login theme: /'
grep -qx "$REALM=krateo" <(sort -u $WK/themes.txt | grep "^$REALM=") && pass "T2: every sign-in page of realm $REALM loaded only the krateo theme's resources (real browser)" || fail "T2: themes seen for realm $REALM: $(sort -u $WK/themes.txt | grep "^$REALM=" | tr '\n' ' ')"
sort -u $WK/themes.txt | grep -q "^$UP=" && ! sort -u $WK/themes.txt | grep "^$UP=" | grep -q krateo && pass "T3: control: the upstream realm's sign-in page (no loginTheme) loaded the stock theme, not krateo ($(sort -u $WK/themes.txt | grep "^$UP=" | tr '\n' ' '))" || fail "T3: control: themes seen for realm $UP: $(sort -u $WK/themes.txt | grep "^$UP=" | tr '\n' ' ')"

step "A7: the comparison can fail"
BARE='["admins"]'
if [ -z "$ADMIN_GOT" ]; then fail "A7: no admin claim was read (the sign-in failed above), nothing to compare"
elif [ "$ADMIN_GOT" = "$BARE" ]; then fail "A7: control: the real admin claim $ADMIN_GOT EQUALS the bare form $BARE (full paths not in force, or the comparison cannot fail)"
else pass "A7: control: the real admin claim $ADMIN_GOT does not equal the bare form $BARE (the comparison mismatches, as it must)"; fi
[ -n "$ADMIN_GOT" ] && [ "$(echo "$ADMIN_GOT" | jq -c 'map(ltrimstr("/"))')" = "$BARE" ] && pass "A7: control: the same claim with its leading slash stripped equals $BARE (the strip is the only difference)" || fail "A7: control: the stripped claim is not $BARE"

step "A6: authn admits and refuses (OIDCConfig $OIDCNAME, allowedGroups /admins /devs /tenants/test)"
authn_login() { # authn_login USER -> AUTHN_CODE (HTTP), body in $WK/authn.json; a fresh browser sign-in whose code goes to authn
  local u=$1
  drive $u
  [ "$RESULT" = callback ] || { AUTHN_CODE="signin:$RESULT($LAST_PAGE_ERR)"; return; }
  printf 'X-Auth-Code: %s\nX-Code-Verifier: %s\n' "$CODE" "$VERIFIER" > $WK/authn-h
  AUTHN_CODE=$(curl -sS -o $WK/authn.json -w '%{http_code}' -H @$WK/authn-h "$AUTHN_LOCAL/oidc/login?name=$OIDCNAME")
  rm -f $WK/authn-h
}
AUTHN_OWN=krateo:principal:human
# authn_idp_groups LIST-JSON WANT-JSON: LIST is exactly WANT plus the one group authn issues itself (compared as whole sorted lists)
authn_idp_groups() { [ "$(echo "$1" | jq -c --arg o "$AUTHN_OWN" 'map(select(. != $o))')" = "$2" ] && echo "$1" | jq -e --arg o "$AUTHN_OWN" 'map(select(startswith("krateo:"))) == [$o]' >/dev/null; }
authn_admit() { # authn_admit USER WANT-JSON
  local u=$1 want=$2 rg jg jwt
  authn_login $u
  [ "$AUTHN_CODE" = 200 ] || { fail "A6: authn did NOT admit $u: $AUTHN_CODE $(jq -c '{code, reason, cause: .details.causes[0].reason}' $WK/authn.json 2>/dev/null)"; return; }
  rg=$(jq -c '(.groups // []) | sort' $WK/authn.json)
  seen authn "$u" "$rg"
  jwt=$(jq -r '.accessToken // empty' $WK/authn.json)
  if [ -n "$jwt" ]; then jg=$(claims "$jwt" | jq -c '(.groups // []) | sort'); seen authn-jwt "$u" "$jg"; else jg=none; fi
  echo "  authn admitted $u ($(jq -r '.user.username // "?"' $WK/authn.json)): status $AUTHN_CODE, result groups $rg, JWT groups $jg"
  # authn adds its own reserved principal group (krateo:principal:human, bare by design: docs/configuration.md, oidcConfig.allowedGroups reserved names)
  # to what it returns. The identity provider's groups are everything else; the added group must be exactly that one, so nothing else can hide here.
  authn_idp_groups "$rg" "$want" && pass "A6: authn admitted $u (200); the groups in its result are $want plus authn's own $AUTHN_OWN" || fail "A6: authn admitted $u but its result groups are $rg, want $want plus $AUTHN_OWN"
  if [ "$jg" = none ]; then echo "  (authn's result carries no accessToken; JWT comparison not applicable)"
  else authn_idp_groups "$jg" "$want" && pass "A6: the groups in authn's JWT for $u are $want plus authn's own $AUTHN_OWN" || fail "A6: the groups in authn's JWT for $u are $jg, want $want plus $AUTHN_OWN"; fi
}
authn_admit fp-admin '["/admins"]'
authn_admit fp-dev '["/devs"]'
authn_admit fp-tenant '["/tenants","/tenants/test"]'
IDP=upstream-oidc
authn_admit up-test '["/tenants","/tenants/test"]'
authn_login up-other
IDP=
if [ "$AUTHN_CODE" = 403 ]; then
  rs=$(jq -r '.reason // "?"' $WK/authn.json); cs=$(jq -r '.details.causes[0].reason // "?"' $WK/authn.json)
  echo "  authn refused up-other (groups /tenants, /tenants/other): status $AUTHN_CODE reason $rs cause $cs"
  [ "$rs" = Forbidden ] && [ "$cs" = GroupNotAllowed ] && pass "A6: authn REFUSED up-other, in no allowed group: HTTP 403, reason Forbidden, cause GroupNotAllowed" || fail "A6: authn refused up-other with reason $rs cause $cs, want Forbidden/GroupNotAllowed"
else
  fail "A6: authn answered HTTP $AUTHN_CODE for up-other (in no allowed group), want 403: $(jq -c '{code, reason, cause: .details.causes[0].reason}' $WK/authn.json 2>/dev/null)"
fi

step "A5: no groups entry lacks a leading /"
N=$(jq -s '[.[].groups[]] | length' $WK/seen.jsonl); SRC=$(jq -sr '[.[].src] | unique | join(",")' $WK/seen.jsonl)
echo "groups lists read: $(jq -s length $WK/seen.jsonl) (sources $SRC), $N entries"
jq -c '{src,user,groups}' $WK/seen.jsonl
jq -s -e '[.[] | select(.src == "idtoken") | .groups[] | select(startswith("krateo:"))] == []' $WK/seen.jsonl >/dev/null \
  && pass "A5 control: no Keycloak token entry starts with krateo: (the marker below comes from authn, not from the identity provider)" || fail "A5 control: a Keycloak token carries a krateo: entry: $(jq -sc '[.[] | select(.src == "idtoken") | .groups[] | select(startswith("krateo:"))]' $WK/seen.jsonl)"
# id tokens carry the realm's groups only: every entry starts with /. authn's own lists add authn's one reserved group (bare by design).
if [ "${N:-0}" -ge 8 ] && jq -s -e --arg o "$AUTHN_OWN" '[.[] | select(.src == "idtoken") | .groups[] | select(startswith("/") | not)] == []
    and [.[] | select(.src != "idtoken") | .groups[] | select(startswith("/") | not) | select(. != $o)] == []
    and ([.[] | select(.src == "idtoken")] | length) >= 5 and ([.[] | select(.src != "idtoken")] | length) >= 8' $WK/seen.jsonl >/dev/null; then
  pass "A5: all $N groups entries read here start with / (id tokens: every entry; authn results and JWTs: every entry but authn's own $AUTHN_OWN)"
else
  fail "A5: $N entries read; without a leading /: $(jq -sc '[.[] | {src, bare: [.groups[] | select(startswith("/") | not)]} | select(.bare | length > 0)]' $WK/seen.jsonl)"
fi

step "A8: the allowedGroups of every OIDCConfig the chart created are full paths only"
kc -n $NS get oidcconfig -l app.kubernetes.io/instance=$REL -o json | jq -r '.items[] | .metadata.name + ": " + ((.spec.allowedGroups // []) | tojson)'
kc -n $NS get oidcconfig -l app.kubernetes.io/instance=$REL -o json | jq -e '(.items | map(.metadata.name) | sort) == ["example-cli","'$OIDCNAME'"]
  and ([.items[] | (.spec.allowedGroups // []) | (length > 0) and all(startswith("/"))] | all)' >/dev/null \
  && pass "A8: both OIDCConfigs ($OIDCNAME, example-cli) hold allowedGroups that are non-empty and every entry starts with /" \
  || fail "A8: an OIDCConfig of release $REL holds a bare or empty allowedGroups"

step "T5: the refusal where the installed KeycloakRealm CRD lacks accountTheme (the CRD of $KOGV with the field taken out, the shape of a KOG before 0.28.0), then the field back"
CRDN=keycloakrealms.keycloak.ogen.krateo.io
PROP=$(kc get crd $CRDN -o json | jq -c '[.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.accountTheme][0]')
[ "$PROP" != null ] && pass "T5: the installed CRD declares spec.accountTheme ($PROP)" || fail "T5: the installed CRD of $KOGV does not declare spec.accountTheme"
kc get crd $CRDN -o json | jq 'del(.spec.versions[].schema.openAPIV3Schema.properties.spec.properties.accountTheme)' | kc replace -f - >/dev/null && pass "T5: the field is taken out of the CRD" || fail "T5: could not edit the CRD"
RF=$(hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --dry-run=server 2>&1); RFC=$?
{ [ $RFC != 0 ] && echo "$RF" | grep -q "does not declare spec.accountTheme" && echo "$RF" | grep -q "keycloak-config-kog to >= 0.28.0"; } && pass "T5: the upgrade is refused naming realm.accountTheme and keycloak-config-kog >= 0.28.0" || { fail "T5: no refusal (rc=$RFC): $(echo "$RF" | head -3 | cut -c1-300)"; }
kc get crd $CRDN -o json | jq --argjson p "$PROP" '(.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.accountTheme) = $p' | kc replace -f - >/dev/null && pass "T5: the field is back in the CRD" || fail "T5: could not restore the CRD"
RG=$(hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --dry-run=server 2>&1); RGC=$?
[ $RGC = 0 ] && pass "T5: with the field declared the same upgrade is accepted (control)" || fail "T5: control: the upgrade is refused with the field declared: $(echo "$RG" | head -3 | cut -c1-300)"

step "T6: realm.editUsernameAllowed against a real Keycloak (keycloak-config-kog $KOGV): false by default, null leaves the value alone, false and true arrive"
EUV() { api GET "" | jq -r .editUsernameAllowed; }
eu_is() { [ "$(EUV)" = "$1" ]; }
dn_is() { [ "$(api GET "" | jq -r .displayName)" = "$1" ]; }
[ "$(kc get crd $CRDN -o json | jq -r '[.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.editUsernameAllowed][0] != null')" = true ] \
  && pass "T6: the installed CRD declares spec.editUsernameAllowed" || fail "T6: the installed CRD of $KOGV does not declare spec.editUsernameAllowed (needs keycloak-config-kog >= 0.30.0)"
[ "$(kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL -o json | jq -c '[.items[].spec.editUsernameAllowed]')" = '[false]' ] \
  && pass "T6: default: the KeycloakRealm of the install declares editUsernameAllowed false" || fail "T6: default: the KeycloakRealm does not declare false"
until_cmd 72 5 eu_is false && pass "T6: default: Keycloak holds editUsernameAllowed false" || fail "T6: default: Keycloak holds $(EUV)"
# null: a value set by hand in the console stays, across an update that does reach Keycloak (a displayName edit is the control)
hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.editUsernameAllowed=null > $WK/t6n.log 2>&1 && pass "T6: upgrade with realm.editUsernameAllowed=null" || { fail "T6: upgrade null"; tail -5 $WK/t6n.log; }
[ "$(kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL -o json | jq -r '[.items[].spec | has("editUsernameAllowed")] | any')" = false ] \
  && pass "T6: null: the KeycloakRealm carries no editUsernameAllowed" || fail "T6: null: the KeycloakRealm carries editUsernameAllowed"
BODY=$(api GET "" | jq -c '.editUsernameAllowed = true'); api PUT "" -d "$BODY" -o /dev/null
eu_is true && pass "T6: null: true set by hand in Keycloak" || fail "T6: null: the hand change did not take"
hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.editUsernameAllowed=null --set realm.displayName="Full path edited" > $WK/t6a.log 2>&1 && pass "T6: null: upgrade with an edited displayName" || { fail "T6: upgrade"; tail -5 $WK/t6a.log; }
until_cmd 72 5 dn_is "Full path edited" \
  && pass "T6: null: control: the displayName edit reached Keycloak (an update was sent)" || fail "T6: null: control: the displayName edit never reached Keycloak"
eu_is true && pass "T6: null: editUsernameAllowed is still true after that update" || fail "T6: null: the update changed editUsernameAllowed to $(EUV)"
# false is a declaration: it arrives
hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.displayName="Full path edited" --set realm.editUsernameAllowed=false > $WK/t6b.log 2>&1 && pass "T6: upgrade with realm.editUsernameAllowed=false" || { fail "T6: upgrade false"; tail -5 $WK/t6b.log; }
until_cmd 72 5 eu_is false && pass "T6: false arrived: Keycloak holds editUsernameAllowed false" || fail "T6: false did not arrive (Keycloak holds $(EUV))"
# put back by hand to true: the declaration is repaired at the next poll
BODY=$(api GET "" | jq -c '.editUsernameAllowed = true'); api PUT "" -d "$BODY" -o /dev/null
until_cmd 72 5 eu_is false && pass "T6: false: true set by hand was put back to false" || fail "T6: false: the hand change stayed (Keycloak holds $(EUV))"
# true arrives
hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.displayName="Full path edited" --set realm.editUsernameAllowed=true > $WK/t6c.log 2>&1 && pass "T6: upgrade with realm.editUsernameAllowed=true" || { fail "T6: upgrade true"; tail -5 $WK/t6c.log; }
until_cmd 72 5 eu_is true && pass "T6: true arrived: Keycloak holds editUsernameAllowed true" || fail "T6: true did not arrive (Keycloak holds $(EUV))"
# the refusal where the installed CRD lacks the field (the live CRD with the field taken out, the shape of a KOG before 0.30.0): null is accepted and carries nothing; the default, false and true are refused
EUPROP=$(kc get crd $CRDN -o json | jq -c '[.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.editUsernameAllowed][0]')
kc get crd $CRDN -o json | jq 'del(.spec.versions[].schema.openAPIV3Schema.properties.spec.properties.editUsernameAllowed)' | kc replace -f - >/dev/null && pass "T6: editUsernameAllowed is taken out of the CRD"
RU=$(hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.editUsernameAllowed=null --dry-run=server 2>&1); RUC=$?
{ [ $RUC = 0 ] && ! echo "$RU" | grep -q "editUsernameAllowed"; } && pass "T6: null on a CRD without the field: accepted, and nothing about the field is rendered" || fail "T6: null on a CRD without the field (rc=$RUC): $(echo "$RU" | head -3 | cut -c1-300)"
for v in default false true; do
  X=(); [ $v = default ] || X=(--set realm.editUsernameAllowed=$v)
  RX=$(hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml ${X[@]+"${X[@]}"} --dry-run=server 2>&1); RXC=$?
  { [ $RXC != 0 ] && echo "$RX" | grep -q "does not declare spec.editUsernameAllowed" && echo "$RX" | grep -q "keycloak-config-kog to >= 0.30.0" && echo "$RX" | grep -q "In a Helm values file, realm.editUsernameAllowed: null"; } && pass "T6: $v on a CRD without the field is refused, naming keycloak-config-kog >= 0.30.0 first" || fail "T6: $v on a CRD without the field (rc=$RXC): $(echo "$RX" | head -3 | cut -c1-300)"
done
kc get crd $CRDN -o json | jq --argjson p "$EUPROP" '(.spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema.properties.spec.properties.editUsernameAllowed) = $p' | kc replace -f - >/dev/null && pass "T6: the field is back in the CRD"

step "T7: realm.bruteForce.preset against a real Keycloak: the preset alone, then with failureFactor set on top"
BFV() { api GET "" | jq -c '[.bruteForceProtected, .failureFactor, .waitIncrementSeconds, .maxFailureWaitSeconds, .permanentLockout]'; }
bf_is() { [ "$(BFV)" = "$1" ]; }
[ "$(kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL -o json | jq -r '[.items[].spec | has("bruteForceProtected")] | any')" = false ] \
  && pass "T7: no preset: the KeycloakRealm of the install carries no brute-force setting" || fail "T7: no preset: the KeycloakRealm carries bruteForceProtected"
hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.displayName="Full path edited" --set realm.bruteForce.preset=standard > $WK/t7a.log 2>&1 && pass "T7: upgrade with realm.bruteForce.preset=standard" || { fail "T7: upgrade preset"; tail -5 $WK/t7a.log; }
[ "$(kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL -o json | jq -c '.items[0].spec | [.bruteForceProtected, .failureFactor, .waitIncrementSeconds, .maxFailureWaitSeconds, .permanentLockout]')" = '[true,10,300,900,false]' ] \
  && pass "T7: the rendered KeycloakRealm shows the preset's numbers (true, 10, 300, 900, false)" || fail "T7: the rendered KeycloakRealm: $(kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$REL -o json | jq -c '.items[0].spec')"
until_cmd 72 5 bf_is '[true,10,300,900,false]' && pass "T7: the preset alone arrived: Keycloak holds [protected, factor, wait, max, permanent] = $(BFV)" || fail "T7: the preset did not arrive (Keycloak holds $(BFV))"
hm upgrade $REL $CHARTTGZ -n $NS -f $WK/fp-values.yaml --set realm.displayName="Full path edited" --set realm.bruteForce.preset=standard --set realm.bruteForce.failureFactor=5 > $WK/t7b.log 2>&1 && pass "T7: upgrade with the preset and failureFactor=5" || { fail "T7: upgrade preset+factor"; tail -5 $WK/t7b.log; }
until_cmd 72 5 bf_is '[true,5,300,900,false]' && pass "T7: the explicit failureFactor wins: Keycloak holds $(BFV)" || fail "T7: preset plus failureFactor did not arrive (Keycloak holds $(BFV))"

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV keycloak-chart=$KCCHARTV authn=$AUTHNV snowplow=$SNOWV oasgen=$OASGENV identity-lifecycle=$ILV"
exit $FAILS
