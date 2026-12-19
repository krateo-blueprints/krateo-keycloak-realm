#!/usr/bin/env bash
# Kind end-to-end of identityLifecycle.extraDefaultClientScopes (default [kc-admin-api]) against a Keycloak that enforces the
# Admin REST API scope check (>= 26.8.2): THIS chart, from the working tree, installed with plain helm next to the full delegation
# stack and the published keycloak-config-kog chart that serves KeycloakClientDefaultClientScope.
#
#   KC_CHART_VERSION=0.10.0 KOG_VERSION=<release serving the kind> hack/e2e/admin-api-scope.sh   # Keycloak 26.8.3
#   KC_CHART_VERSION=0.4.2  KOG_VERSION=<release serving the kind> hack/e2e/admin-api-scope.sh   # Keycloak 26.6.3
#
# Two releases of this chart, each with its own realm and Configuration name: `main` with the default key, `ctrl` with
# extraDefaultClientScopes: [] (the control). Acceptance lines (PASS/FAIL):
#   >= 26.8.2   main: the identity-lifecycle client's token carries kc-admin-api in `scope` and the realm's Admin API URL in `aud` (claims
#               only), and GET /admin/realms/<realm>/users?username=x&exact=true is 200; ctrl: the same call is 401 and its token has neither
#   < 26.8.2    both releases reconcile; main's KeycloakClientDefaultClientScope is not Ready (the scope does not exist), ctrl renders none;
#               the same call is 200 for both (no scope check on that Keycloak)
# Every credential is generated inside this script and never printed. Exit status: the number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.10.0} KOGV=${KOG_VERSION:?KOG_VERSION (a keycloak-config-kog release serving KeycloakClientDefaultClientScope)}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-adminapi-scope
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
REALM=main
PF_PID=
KD=keycloakclientdefaultclientscope.keycloak.ogen.krateo.io
KCL=keycloakclient.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$KD -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(clientdefaultclientscope|client)-controller$'); do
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
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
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
waitfor 60 kc get crd keycloakclientdefaultclientscopes.keycloak.ogen.krateo.io && pass "KeycloakClientDefaultClientScope CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods

step "port-forward to Keycloak for the out-of-band admin API"
kc -n keycloak-system port-forward svc/keycloak-service 18080:8080 > $WK/pf.log 2>&1 & PF_PID=$!
waitfor 24 curl -fsS "$LOCAL/realms/master/.well-known/openid-configuration" && pass "port-forward serves Keycloak" || { fail "port-forward"; cat $WK/pf.log; exit 1; }
# The admin token is minted per call from the blueprint's bootstrap service account (60 s lifespan); never printed.
admin_token() {
  local id sec
  id=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d)
  sec=$(kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d)
  curl -fsS "$LOCAL/realms/master/protocol/openid-connect/token" -d grant_type=client_credentials \
    --data-urlencode "client_id=$id" --data-urlencode "client_secret=$sec" | jq -r .access_token
}
[ -n "$(admin_token)" ] && pass "admin token minted from the bootstrap service account" || { fail "no admin token"; exit 1; }
api() { # api METHOD PATH [curl args]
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
secret() { # secret NAME VALUE: the value goes in through stdin, never an argument or a log
  printf %s "$2" | kc -n $NS create secret generic "$1" --from-file=password=/dev/stdin >/dev/null
}


KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt
ADMINAPI=0; [ "$(printf '%s\n%s\n' 26.8.2 "$KCVER" | sort -V | head -1)" = 26.8.2 ] && ADMINAPI=1
echo "Admin API audience/scope check enforced: $ADMINAPI"

KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt
ADMINAPI=0; [ "$(printf '%s\n%s\n' 26.8.2 "$KCVER" | sort -V | head -1)" = 26.8.2 ] && ADMINAPI=1
echo "Admin API audience/scope check enforced: $ADMINAPI"

step "this chart, twice: main (default extraDefaultClientScopes) and ctrl ([])"
install_realm() { # install_realm RELEASE REALM CONFIGURATION SECRETNAME [extra helm args]
  local rel=$1 realm=$2 cfg=$3 sec=$4; shift 4
  hm install "$rel" $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS \
    --set realm.name=$realm --set configuration.name=$cfg --set oidcConfig.enabled=false \
    --set parentClient.redirectUris[0]=https://portal.example.com/auth \
    --set identityLifecycle.enabled=true --set identityLifecycle.baseURL=$KC_URL --set identityLifecycle.secret.name=$sec "$@" > $WK/r-$rel.log 2>&1
}
install_realm main main keycloak-admin-main il-main && pass "release main installed" || { fail "release main"; tail -20 $WK/r-main.log; exit 1; }
install_realm ctrl ctrl keycloak-admin-ctrl il-ctrl --set-json 'identityLifecycle.extraDefaultClientScopes=[]' && pass "release ctrl installed" || { fail "release ctrl"; tail -20 $WK/r-ctrl.log; exit 1; }
kc -n $NS get $KD -o name | sed 's/^/rendered CR: /'
[ "$(kc -n $NS get $KD -o name | wc -l | tr -d ' ')" = 1 ] && pass "exactly one KeycloakClientDefaultClientScope (main's)" || fail "unexpected KeycloakClientDefaultClientScope count"

step "the realms, the identity-lifecycle clients and their service-account roles converge"
for r in main ctrl; do
  until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $r && pass "realm $r Ready" || { fail "realm $r not Ready"; kc -n $NS get keycloakrealm; }
  until_cmd 120 5 ready $KCL $r-identity-lifecycle && pass "client $r/identity-lifecycle Ready" || { fail "client $r not Ready"; kc -n $NS get $KCL $r-identity-lifecycle -o yaml | sed -n '/status:/,$p' | head -30; }
  until_cmd 120 5 ready keycloakserviceaccountrolemapping.keycloak.ogen.krateo.io $r-identity-lifecycle-roles && pass "roles $r Ready" || fail "roles $r not Ready"
done

# --- token helpers (claims only; no token or secret is ever printed)
il_token() { # il_token RELEASE: client_credentials for the identity-lifecycle client of that realm, secret read from its Secret
  local sec; sec=$(kc -n $NS get secret il-$1 -o jsonpath='{.data.clientSecret}' | base64 -d)
  curl -sS "$LOCAL/realms/$1/protocol/openid-connect/token" -d grant_type=client_credentials -d client_id=identity-lifecycle \
    --data-urlencode "client_secret=$sec" | jq -r '.access_token // empty'
}
claims() { local p; p=$(printf %s "$1" | cut -d. -f2 | tr '_-' '/+'); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; printf %s "$p" | base64 -d 2>/dev/null; }
users_code() { curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $2" "$LOCAL/admin/realms/$1/users?username=x&exact=true"; }
has_scope() { claims "$1" | jq -e '(.scope // "") | split(" ") | index("kc-admin-api") != null' >/dev/null; }

if [ "$ADMINAPI" = 1 ]; then
  step "main: the CR assigns kc-admin-api; its token carries it and the Admin API answers 200"
  until_cmd 120 5 ready $KD main-identity-lifecycle-kc-admin-api && pass "KeycloakClientDefaultClientScope Ready" || { fail "KeycloakClientDefaultClientScope not Ready"; kc -n $NS get $KD -o yaml | sed -n '/status:/,$p' | head -30; }
  T=$(il_token main); [ -n "$T" ] || { fail "no main token"; exit 1; }
  echo "main token: scope=$(claims "$T" | jq -r .scope) aud=$(claims "$T" | jq -c .aud)"
  has_scope "$T" && pass "main token scope contains kc-admin-api" || fail "main token scope lacks kc-admin-api"
  claims "$T" | jq -e --arg r "/admin/realms/main" '[.aud] | flatten | map(select(endswith($r))) | length > 0' >/dev/null && pass "main token aud contains the realm's Admin API URL" || fail "main token aud lacks the Admin API URL"
  C=$(users_code main "$T"); [ "$C" = 200 ] && pass "main: GET /admin/realms/main/users?username=x&exact=true -> 200" || fail "main: GET users -> $C, want 200"

  step "ctrl (control): extraDefaultClientScopes [] renders no CR, and the same call is 401"
  T=$(il_token ctrl); [ -n "$T" ] || { fail "no ctrl token"; exit 1; }
  echo "ctrl token: scope=$(claims "$T" | jq -r .scope) aud=$(claims "$T" | jq -c .aud)"
  has_scope "$T" && fail "ctrl token carries kc-admin-api" || pass "ctrl token scope lacks kc-admin-api"
  C=$(users_code ctrl "$T"); [ "$C" = 401 ] && pass "ctrl: GET /admin/realms/ctrl/users?username=x&exact=true -> 401 (the scope is what fixes it)" || fail "ctrl: GET users -> $C, want 401"
else
  step "Keycloak $KCVER (< 26.8.2): no scope check and no kc-admin-api scope"
  sleep 60
  echo "main CR: Ready=$(ready $KD main-identity-lifecycle-kc-admin-api && echo True || echo not-ready)"
  kc -n $NS get $KD main-identity-lifecycle-kc-admin-api -o json | jq -c '{conditions: [.status.conditions[]? | {type, status, reason, message}]}'
  ready $KD main-identity-lifecycle-kc-admin-api && fail "the CR for a missing scope is Ready" || pass "main's CR for the missing kc-admin-api scope is not Ready, nothing else is affected"
  for r in main ctrl; do
    T=$(il_token $r); C=$(users_code $r "$T")
    [ "$C" = 200 ] && pass "$r: GET users -> 200 (no scope check on $KCVER)" || fail "$r: GET users -> $C, want 200"
  done
fi
echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV"
exit $FAILS
