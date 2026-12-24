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
#   groupsClient   (any Keycloak) release grp: the groups-service client's own token creates, describes, changes and deletes a group, adds and removes a
#               person, reads the members, the identity providers and a provider's mappers; a call outside its roles (create a provider or a client,
#               change the realm) is 403
#   eventsReaderClient (any Keycloak) release evr, in five states: on (the client in Keycloak, its service account holds exactly view-events and
#               view-users, kc-admin-api is a default scope, and its own token reads GET /events with 200); off with deletionPolicy orphan (its three CRs
#               are gone, the Password generator, the ExternalSecret and the Secret stay, the client stays in Keycloak with its rights and its token
#               still works); on again (the same client is adopted, same internal id, the Secret unchanged by sha256, everything Ready);
#               the published chart BACK_VERSION without the key and this chart again (the client and its Secret stay the same both ways); and
#               eventsReaderClient.deletionPolicy delete then off, the chart-wide policy staying orphan (the client is gone from Keycloak, the Secret stays; the realm and the portal client
#               keep the orphan policy and stay)
#   deletionPolicy of groupsClient and identityLifecycle (any Keycloak) release grp goes to the published chart PREV_VERSION and straight back to this
#               chart; its groups client is switched off with orphan (it stays, its Secret still gets a token), on again, and off with its own delete (it
#               is gone; the realm, the portal client, the person, the group and the provider keep their ids); its Secret is removed; on again makes a new
#               client. Release main: identity-lifecycle's client off with delete
#   < 26.8.2    both releases reconcile; main's KeycloakClientDefaultClientScope is not Ready (the scope does not exist), ctrl renders none;
#               the same call is 200 for both (no scope check on that Keycloak)
# Every credential is generated inside this script and never printed. Exit status: the number of FAIL lines.
set -uo pipefail
BACKV=${BACK_VERSION:-0.31.0}  # the published chart of the way back: one from before eventsReaderClient
PREVV=${PREV_VERSION:-0.32.0}  # the published chart the deletion policy steps start from: it has groupsClient, without a deletionPolicy of its own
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
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm $BACKV
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm $PREVV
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

step "groupsClient: a third release (grp) whose groups-service client does the whole job with its OWN token"
# identity-lifecycle's groups service calls Keycloak's admin API with this client: create, describe, rename, delete a group, add and remove a
# person, read the members, and read the identity providers and their mappers. Its service account holds exactly manage-users and
# view-identity-providers of realm-management. The provider and the person are declared by the chart (no admin API for the fixtures).
GREALM=grp
GSCOPES='["kc-admin-api"]'; [ "$ADMINAPI" = 1 ] || GSCOPES='[]'
kc -n $NS create secret generic grp-upstream-idp --from-literal=clientSecret="$(gen)" >/dev/null && pass "client secret for the declared provider created"
cat > $WK/grp-values.yaml <<YAML
realm:
  name: $GREALM
configuration:
  name: keycloak-admin-grp
oidcConfig:
  enabled: false
parentClient:
  redirectUris:
    - https://portal.example.com/auth
groupsClient:
  enabled: true
  secret:
    name: gc-grp
users:
  - username: grp-person
    firstName: Group
    lastName: Person
    email: grp-person@example.com
    emailVerified: true
identityProviders:
  - alias: upstream-oidc
    providerId: oidc
    firstBrokerLoginFlowAlias: first broker login
    syncMode: FORCE
    clientSecretRef:
      name: grp-upstream-idp
      key: clientSecret
    oidc:
      clientId: broker
      clientAuthMethod: client_secret_post
      issuer: https://idp.example.invalid/realms/upstream
      authorizationUrl: https://idp.example.invalid/realms/upstream/protocol/openid-connect/auth
      tokenUrl: https://idp.example.invalid/realms/upstream/protocol/openid-connect/token
      jwksUrl: https://idp.example.invalid/realms/upstream/protocol/openid-connect/certs
    mappers:
      - name: team-a-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: admins
        claims:
          - key: groups
            value: team-a
YAML
hm install grp $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/grp-values.yaml --set-json "groupsClient.extraDefaultClientScopes=$GSCOPES" > $WK/r-grp.log 2>&1 \
  && pass "release grp installed (groupsClient.enabled)" || { fail "release grp"; tail -20 $WK/r-grp.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $GREALM && pass "realm grp Ready" || { fail "realm grp not Ready"; kc -n $NS get keycloakrealm; }
until_cmd 120 5 ready $KCL grp-identity-lifecycle-groups && pass "client grp/identity-lifecycle-groups Ready" || { fail "groups client not Ready"; kc -n $NS get $KCL grp-identity-lifecycle-groups -o yaml | sed -n '/status:/,$p' | head -30; }
until_cmd 120 5 ready keycloakserviceaccountrolemapping.keycloak.ogen.krateo.io grp-identity-lifecycle-groups-roles && pass "roles grp Ready" || fail "roles grp not Ready"
[ "$ADMINAPI" = 1 ] && { until_cmd 120 5 ready $KD grp-identity-lifecycle-groups-kc-admin-api && pass "kc-admin-api default scope Ready" || fail "kc-admin-api default scope not Ready"; }
until_cmd 120 5 ready keycloakuser.keycloak.ogen.krateo.io grp-grp-person && pass "user grp-person Ready" || fail "user grp-person not Ready"
gapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$GREALM$p" "$@"; }
idp_there() { [ "$(gapi GET /identity-provider/instances/upstream-oidc | jq -r .alias)" = upstream-oidc ]; }
mapper_there() { [ "$(gapi GET /identity-provider/instances/upstream-oidc/mappers | jq 'length')" -ge 1 ]; }
until_cmd 60 5 idp_there && until_cmd 60 5 mapper_there && pass "the declared provider and its mapper exist in Keycloak" || fail "provider or mapper missing in grp"
gc_token() { # the groups client's own client_credentials token; the secret is read from its Secret and never printed
  local sec; sec=$(kc -n $NS get secret gc-grp -o jsonpath='{.data.clientSecret}' | base64 -d)
  curl -sS "$LOCAL/realms/$GREALM/protocol/openid-connect/token" -d grant_type=client_credentials -d client_id=identity-lifecycle-groups \
    --data-urlencode "client_secret=$sec" | jq -r '.access_token // empty'
}
GT=$(gc_token); [ -n "$GT" ] || { fail "no groups-client token"; exit 1; }
echo "grp token: scope=$(claims "$GT" | jq -r .scope) roles=$(claims "$GT" | jq -c '.resource_access["realm-management"].roles // [] | sort')"
claims "$GT" | jq -e '(.resource_access["realm-management"].roles // []) as $r | ($r | index("manage-users")) != null and ($r | index("view-identity-providers")) != null and ($r | index("manage-clients") | not) and ($r | index("manage-realm") | not) and ($r | index("manage-identity-providers") | not)' >/dev/null \
  && pass "the token holds manage-users and view-identity-providers, and none of manage-clients, manage-realm, manage-identity-providers" || fail "the token's realm-management roles differ"
gcall() { # gcall METHOD PATH [curl args]: with the groups client's own token; prints the HTTP status, the body goes to $WK/gc.json
  local m=$1 p=$2; shift 2
  curl -sS -o $WK/gc.json -D $WK/gc.hdr -w '%{http_code}' -X "$m" -H "Authorization: Bearer $GT" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$GREALM$p" "$@"
}
C=$(gcall POST /groups -d '{"name":"e2e-group","attributes":{}}'); [ "$C" = 201 ] && pass "groups client: create a group -> 201" || fail "create a group -> $C"
GID=$(grep -i '^location:' $WK/gc.hdr | tr -d '\r' | sed -E 's#.*/##')
C=$(gcall GET /groups/$GID); [ "$C" = 200 ] && [ "$(jq -r .name $WK/gc.json)" = e2e-group ] && pass "groups client: describe it -> 200, name e2e-group" || fail "describe -> $C"
C=$(gcall POST /groups/$GID/children -d '{"name":"e2e-child"}'); [ "$C" = 201 ] && pass "groups client: create a child group -> 201" || fail "create a child -> $C"
C=$(gcall PUT /groups/$GID -d '{"name":"e2e-group","description":"renamed by the groups client"}'); [ "$C" = 204 ] && pass "groups client: change a group's description -> 204" || fail "change a group -> $C"
UID_=$(gcall GET "/users?username=grp-person&exact=true" >/dev/null; jq -r '.[0].id // empty' $WK/gc.json)
[ -n "$UID_" ] && pass "groups client: find the person (GET /users) -> an id" || fail "the groups client cannot find the person"
C=$(gcall PUT /users/$UID_/groups/$GID); [ "$C" = 204 ] && pass "groups client: add the person to the group -> 204" || fail "add a person -> $C"
gcall GET /groups/$GID/members >/dev/null; jq -e 'map(.username) == ["grp-person"]' $WK/gc.json >/dev/null && pass "groups client: the group's members are exactly grp-person" || fail "members: $(jq -c 'map(.username)' $WK/gc.json)"
C=$(gcall DELETE /users/$UID_/groups/$GID); [ "$C" = 204 ] && pass "groups client: remove the person from the group -> 204" || fail "remove a person -> $C"
gcall GET /groups/$GID/members >/dev/null; jq -e 'length == 0' $WK/gc.json >/dev/null && pass "groups client: the group has no members again" || fail "members after removal: $(jq -c 'map(.username)' $WK/gc.json)"
C=$(gcall GET /identity-provider/instances); [ "$C" = 200 ] && jq -e 'map(.alias) | index("upstream-oidc") != null' $WK/gc.json >/dev/null && pass "groups client: list the identity providers -> 200, upstream-oidc is there" || fail "list providers -> $C"
C=$(gcall GET /identity-provider/instances/upstream-oidc/mappers); [ "$C" = 200 ] && jq -e 'map(select(.identityProviderMapper == "oidc-advanced-group-idp-mapper" and .config.group == "/admins")) | length == 1' $WK/gc.json >/dev/null && pass "groups client: read the provider's mappers -> 200, team-a-to-group into /admins (the chart renders the declared name admins as the path /admins)" || fail "read mappers -> $C, mappers: $(jq -c 'map({name, type: .identityProviderMapper, group: .config.group})' $WK/gc.json 2>&1 | cut -c1-400)"
C=$(gcall DELETE /groups/$GID); [ "$C" = 204 ] && pass "groups client: delete the group (and its child) -> 204" || fail "delete a group -> $C"
C=$(gcall GET /groups/$GID); [ "$C" = 404 ] && pass "groups client: the deleted group is gone -> 404" || fail "deleted group -> $C"
# controls: what is outside its roles is refused (403), so the roles are not wider than they look
C=$(gcall POST /identity-provider/instances -d '{"alias":"x","providerId":"oidc"}'); [ "$C" = 403 ] && pass "control: create an identity provider (needs manage-identity-providers) -> 403" || fail "control: create a provider -> $C, want 403"
C=$(gcall GET /clients); [ "$C" = 403 ] && pass "control: list clients (needs view-clients) -> 403" || fail "control: list clients -> $C, want 403"
C=$(gcall POST /clients -d '{"clientId":"x"}'); [ "$C" = 403 ] && pass "control: create a client (needs manage-clients) -> 403" || fail "control: create a client -> $C, want 403"
C=$(curl -sS -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer $GT" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$GREALM" -d '{"displayName":"x"}'); [ "$C" = 403 ] && pass "control: change the realm (needs manage-realm) -> 403" || fail "control: change the realm -> $C, want 403"

step "eventsReaderClient: switched off and on again (release evr), then with its own deletionPolicy delete"
# The events reader's client is built by the same template as identityLifecycle's. What switching it off does is measured here, in four
# states of ONE release: on; off (deletionPolicy orphan, the chart's default); on again; off with eventsReaderClient.deletionPolicy delete. No secret is
# printed: the Secret is compared by its sha256.
ER=evr; ERC=identity-lifecycle-events; EOBJ=evr-identity-lifecycle-events; ESEC=identity-lifecycle-events-idp
RMK=keycloakserviceaccountrolemapping.keycloak.ogen.krateo.io
PKG=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz
ESCOPES='["kc-admin-api"]'; [ "$ADMINAPI" = 1 ] || ESCOPES='[]'
cat > $WK/evr-values.yaml <<YAML
realm:
  name: $ER
configuration:
  name: keycloak-admin-evr
oidcConfig:
  enabled: false
parentClient:
  redirectUris:
    - https://portal.example.com/auth
YAML
evr_up() { # evr_up ENABLED OWNPOLICY: the chart-wide deletionPolicy stays orphan; OWNPOLICY is eventsReaderClient.deletionPolicy ("" = the chart's)
  hm upgrade --install evr $PKG -n $NS -f $WK/evr-values.yaml --set-json "eventsReaderClient.extraDefaultClientScopes=$ESCOPES" \
    --set eventsReaderClient.enabled=$1 --set eventsReaderClient.deletionPolicy="$2" > $WK/r-evr.log 2>&1
}
eapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$ER$p" "$@"; }
ev_cid() { eapi GET "/clients?clientId=$ERC" | jq -r '.[0].id // empty'; }
ev_token() { # the client's own client_credentials token; the secret is read from its Secret and never printed
  local sec; sec=$(kc -n $NS get secret $ESEC -o jsonpath='{.data.clientSecret}' 2>/dev/null | base64 -d)
  curl -sS "$LOCAL/realms/$ER/protocol/openid-connect/token" -d grant_type=client_credentials -d client_id=$ERC \
    --data-urlencode "client_secret=$sec" | jq -r '.access_token // empty'
}
ev_events_code() { local t; t=$(ev_token); [ -n "$t" ] || { echo no-token; return; }; curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $t" "$LOCAL/admin/realms/$ER/events?max=1"; }
ev_direct_roles() { # the client roles of realm-management mapped DIRECTLY to the service account, sorted
  local cid sa rm; cid=$(ev_cid); [ -n "$cid" ] || { echo no-client; return; }
  sa=$(eapi GET /clients/$cid/service-account-user | jq -r '.id // empty'); rm=$(eapi GET '/clients?clientId=realm-management' | jq -r '.[0].id')
  eapi GET /users/$sa/role-mappings/clients/$rm | jq -r 'map(.name) | sort | join(",")'
}
ev_secret_hash() { kc -n $NS get secret $ESEC -o jsonpath='{.data.clientSecret}' 2>/dev/null | openssl dgst -sha256 | awk '{print $NF}'; }
ev_cr_count() { # how many of the chart's CRs of the client exist
  local n=0; kc -n $NS get $KCL $EOBJ >/dev/null 2>&1 && n=$((n+1)); kc -n $NS get $RMK $EOBJ-roles >/dev/null 2>&1 && n=$((n+1))
  kc -n $NS get $KD $EOBJ-kc-admin-api >/dev/null 2>&1 && n=$((n+1)); echo $n
}
WANTCR=3; [ "$ADMINAPI" = 1 ] || WANTCR=2
ev_all_ready() { ready $KCL $EOBJ && ready $RMK $EOBJ-roles && { [ "$ADMINAPI" != 1 ] || ready $KD $EOBJ-kc-admin-api; }; }
ev_cr_gone() { [ "$(ev_cr_count)" = 0 ]; }
ev_assert_client() { # ev_assert_client LABEL: the client, its rights and its token, as they are in Keycloak now
  local l=$1 cid t
  cid=$(ev_cid); [ -n "$cid" ] && pass "$l: the client is in Keycloak" || { fail "$l: the client is not in Keycloak"; return; }
  [ "$(ev_direct_roles)" = "view-events,view-users" ] && pass "$l: its service account holds exactly view-events and view-users of realm-management" || fail "$l: service account roles are '$(ev_direct_roles)'"
  if [ "$ADMINAPI" = 1 ]; then
    [ "$(eapi GET /clients/$cid/default-client-scopes | jq -r 'map(.name) | index("kc-admin-api") != null')" = true ] && pass "$l: kc-admin-api is a default scope of the client" || fail "$l: kc-admin-api is not a default scope"
  fi
  t=$(ev_token); [ -n "$t" ] || { fail "$l: no token"; return; }
  if [ "$ADMINAPI" = 1 ]; then has_scope "$t" && pass "$l: the token carries kc-admin-api" || fail "$l: the token lacks kc-admin-api"; fi
  claims "$t" | jq -e '(.resource_access["realm-management"].roles // []) as $r | ($r | index("view-events")) != null and ($r | index("view-users")) != null and (($r - ["view-events","view-users","query-users","query-groups"]) | length == 0)' >/dev/null \
    && pass "$l: the token's realm-management roles are view-events and view-users (and the two read roles view-users contains), nothing that writes" || fail "$l: the token's roles are $(claims "$t" | jq -c '.resource_access["realm-management"].roles')"
  [ "$(ev_events_code)" = 200 ] && pass "$l: GET /admin/realms/$ER/events with the client's own token -> 200" || fail "$l: GET events -> $(ev_events_code), want 200"
}
ev_generators() { # ev_generators LABEL: the Password generator and the ExternalSecret of the client's Secret
  local k; for k in passwords.generators.external-secrets.io externalsecrets.external-secrets.io; do
    kc -n $NS get $k $EOBJ-secret >/dev/null 2>&1 && pass "$1: $k/$EOBJ-secret exists" || fail "$1: $k/$EOBJ-secret is missing"
  done
  kc -n $NS get secret $ESEC >/dev/null 2>&1 && pass "$1: the Secret $ESEC exists" || fail "$1: the Secret $ESEC is missing"
}

# 1. on
evr_up true "" && pass "release evr installed (eventsReaderClient.enabled, deletionPolicy orphan)" || { fail "release evr"; tail -20 $WK/r-evr.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io $ER && pass "realm evr Ready" || fail "realm evr not Ready"
until_cmd 120 5 ev_all_ready && pass "on: the client and its role mapping$([ "$ADMINAPI" = 1 ] && echo ', and its default scope,') are Ready" || { fail "on: not all Ready"; kc -n $NS get $KCL,$RMK,$KD 2>&1 | grep evr; }
[ "$(ev_cr_count)" = $WANTCR ] && pass "on: $WANTCR CRs of the client exist" || fail "on: $(ev_cr_count) CRs of the client, want $WANTCR"
ev_assert_client "on"
CID1=$(ev_cid); H1=$(ev_secret_hash)
[ -n "$H1" ] && [ "$H1" != "$(printf '' | openssl dgst -sha256 | awk '{print $NF}')" ] && pass "on: the Secret holds a value" || fail "on: the Secret is empty"
ev_generators "on"

# 2. off, deletionPolicy orphan (the chart's default)
step "evr: enabled=false, deletionPolicy orphan"
evr_up false "" && pass "helm upgrade with eventsReaderClient.enabled=false" || { fail "upgrade off"; tail -20 $WK/r-evr.log; exit 1; }
until_cmd 60 5 ev_cr_gone && pass "off: the client's CRs ($WANTCR) are gone from the cluster" || fail "off: $(ev_cr_count) of the client's CRs are still there"
ev_generators "off"
sleep 20  # time for a wrongly deleting controller to act before Keycloak is read
[ "$(ev_cid)" = "$CID1" ] && pass "off: the client stays in Keycloak, same internal id (deletionPolicy orphan)" || fail "off: the client in Keycloak is '$(ev_cid)', was $CID1"
[ "$(ev_secret_hash)" = "$H1" ] && pass "off: the Secret is unchanged (sha256)" || fail "off: the Secret changed"
ev_assert_client "off"

# 3. on again
step "evr: enabled=true again"
evr_up true "" && pass "helm upgrade with eventsReaderClient.enabled=true" || { fail "upgrade on again"; tail -20 $WK/r-evr.log; exit 1; }
until_cmd 120 5 ev_all_ready && pass "again: the client and its role mapping$([ "$ADMINAPI" = 1 ] && echo ', and its default scope,') are Ready" || { fail "again: not all Ready"; kc -n $NS get $KCL,$RMK,$KD 2>&1 | grep evr; }
[ "$(ev_cr_count)" = $WANTCR ] && pass "again: $WANTCR CRs of the client exist" || fail "again: $(ev_cr_count) CRs, want $WANTCR"
[ "$(ev_cid)" = "$CID1" ] && pass "again: the same client is adopted (same internal id)" || fail "again: the client's id is '$(ev_cid)', was $CID1"
[ "$(ev_secret_hash)" = "$H1" ] && pass "again: the Secret is unchanged (sha256)" || fail "again: the Secret changed"
ev_assert_client "again"

# 3b. the last published chart, which has no eventsReaderClient, straight from "on" with the key out of the values; then this chart again
step "evr: the published chart $BACKV without the key, then this chart again"
BPKG=$WK/pull/krateo-keycloak-realm-$BACKV.tgz
hm template evr $BPKG -n $NS -f $WK/evr-values.yaml --set eventsReaderClient.enabled=true > $WK/back-key.yaml 2> $WK/back-key.log && ! grep -q "$ERC" $WK/back-key.yaml \
  && pass "back: $BACKV knows no eventsReaderClient: with the key set it renders, and nothing of the client" || { fail "back: $BACKV with the key set does not render, or renders the client"; tail -5 $WK/back-key.log; }
hm upgrade evr $BPKG -n $NS -f $WK/evr-values.yaml > $WK/r-evr.log 2>&1 && pass "back: helm upgrade to $BACKV" || { fail "back: upgrade to $BACKV"; tail -20 $WK/r-evr.log; exit 1; }
until_cmd 60 5 ev_cr_gone && pass "back: the client's CRs ($WANTCR) are gone from the cluster" || fail "back: $(ev_cr_count) of the client's CRs are still there"
until_cmd 60 5 ready keycloakrealm.keycloak.ogen.krateo.io $ER && pass "back: realm evr Ready under $BACKV" || fail "back: realm evr not Ready under $BACKV"
ev_generators "back"
sleep 20
[ "$(ev_cid)" = "$CID1" ] && pass "back: the client stays in Keycloak, same internal id" || fail "back: the client in Keycloak is '$(ev_cid)', was $CID1"
[ "$(ev_secret_hash)" = "$H1" ] && pass "back: the Secret is unchanged (sha256)" || fail "back: the Secret changed"
ev_assert_client "back"
evr_up true "" && pass "forward: helm upgrade to this chart with eventsReaderClient.enabled=true" || { fail "forward: upgrade"; tail -20 $WK/r-evr.log; exit 1; }
until_cmd 120 5 ev_all_ready && pass "forward: all of the client's CRs are Ready" || { fail "forward: not all Ready"; kc -n $NS get $KCL,$RMK,$KD 2>&1 | grep evr; }
[ "$(ev_cid)" = "$CID1" ] && pass "forward: the same client is adopted (same internal id)" || fail "forward: the client's id is '$(ev_cid)', was $CID1"
[ "$(ev_secret_hash)" = "$H1" ] && pass "forward: the Secret is unchanged (sha256)" || fail "forward: the Secret changed"
ev_assert_client "forward"

# 4. off with the client's own deletionPolicy delete (the chart-wide one stays orphan): the policy is read from the CR, so it is set while the client is on, and only then is the client switched off
step "evr: eventsReaderClient.deletionPolicy delete, then enabled=false"
evr_up true delete && pass "helm upgrade, eventsReaderClient.deletionPolicy delete (chart-wide deletionPolicy orphan), still on" || { fail "upgrade policy"; tail -20 $WK/r-evr.log; exit 1; }
ann() { [ "$(kc -n $NS get $KCL $EOBJ -o jsonpath='{.metadata.annotations.krateo\.io/deletion-policy}' 2>/dev/null)" = delete ]; }
until_cmd 24 5 ann && pass "the client's CR carries krateo.io/deletion-policy: delete" || fail "the client's CR does not carry the delete policy"
pol() { kc -n $NS get "$1" "$2" -o jsonpath='{.metadata.annotations.krateo\.io/deletion-policy}' 2>/dev/null; }
[ "$(pol $RMK $EOBJ-roles)" = delete ] && pass "its role mapping carries delete" || fail "its role mapping carries '$(pol $RMK $EOBJ-roles)'"
[ "$ADMINAPI" != 1 ] || { [ "$(pol $KD $EOBJ-kc-admin-api)" = delete ] && pass "its default scope carries delete" || fail "its default scope carries '$(pol $KD $EOBJ-kc-admin-api)'"; }
[ "$(pol keycloakrealm.keycloak.ogen.krateo.io $ER)" = orphan ] && pass "the realm's CR still carries orphan" || fail "the realm's CR carries '$(pol keycloakrealm.keycloak.ogen.krateo.io $ER)'"
[ "$(pol $KCL $ER-krateo-portal)" = orphan ] && pass "the portal client's CR still carries orphan" || fail "the portal client's CR carries '$(pol $KCL $ER-krateo-portal)'"
until_cmd 120 5 ev_all_ready || fail "delete: not all Ready"
[ "$(ev_cid)" = "$CID1" ] && pass "delete: still the same client (a policy change touches nothing in Keycloak)" || fail "delete: the client changed"
evr_up false delete && pass "helm upgrade with eventsReaderClient.enabled=false, eventsReaderClient.deletionPolicy delete" || { fail "upgrade off delete"; tail -20 $WK/r-evr.log; exit 1; }
until_cmd 60 5 ev_cr_gone && pass "delete: the client's CRs are gone from the cluster" || fail "delete: $(ev_cr_count) of the client's CRs remain"
gone_in_kc() { [ -z "$(ev_cid)" ]; }
until_cmd 36 5 gone_in_kc && pass "delete: the client is gone from Keycloak" || fail "delete: the client is still in Keycloak"
[ "$(ev_events_code)" = no-token ] && pass "delete: its credentials no longer get a token" || fail "delete: a token is still issued"
ev_generators "delete"
[ "$(eapi GET "" | jq -r .realm)" = $ER ] && pass "delete: the realm is still in Keycloak" || fail "delete: the realm is gone"
[ -n "$(eapi GET '/clients?clientId=krateo-portal' | jq -r '.[0].id // empty')" ] && pass "delete: the portal client is still in Keycloak" || fail "delete: the portal client is gone"

step "hack/admin-roles.sql: nobody but the programs holds an administration role; each kind given by hand is counted"
ar() { # ar WHAT: one number of the query, for the realm main and the group ops
  kc -n keycloak-system exec -i deploy/keycloak-postgres -- psql -X -qAt -v ON_ERROR_STOP=1 -U keycloak -d keycloak -v realm=$REALM -v group=ops \
    < "$ROOT/hack/admin-roles.sql" 2>> $WK/ar.log | awk -F'|' -v w="$1" '$2 == w {print $3}'
}
is() { # is WHAT WANT TEXT
  local got; got=$(ar "$1"); [ "$got" = "$2" ] && pass "admin roles: $3 ($1 $got)" || { fail "admin roles: $3: $1 is '$got', want $2"; tail -3 $WK/ar.log; }
}
code() { api "$@" -o /dev/null -w '%{http_code}'; }
is group_exists 0 "the group isn't there yet"
code POST /groups -d '{"name":"ops"}' >/dev/null; code POST /users -d '{"username":"pat","enabled":true}' >/dev/null
OPS=$(api GET '/groups?search=ops&exact=true' | jq -r '.[0].id'); PAT=$(api GET '/users?username=pat&exact=true' | jq -r '.[0].id')
RM=$(api GET '/clients?clientId=realm-management' | jq -r '.[0].id')
VU=$(api GET /clients/$RM/roles/view-users | jq -c '[{id, name}]')
is group_exists 1 "the group is found"
is group_admin_roles 0 "a new group holds none"; is groups_with_role 0 "no group holds one"; is people_with_role 0 "no person holds one"
is programs_with_role 1 "identity-lifecycle's service account is seen, and only as a program"
is default_role 0 "the default role holds none"; is fine_grained 0 "fine-grained admin permissions are off"
C=$(code POST /groups/$OPS/role-mappings/clients/$RM -d "$VU"); [ "$C" = 204 ] || fail "role to the group -> $C"
is group_admin_roles 1 "a role given to the group by hand is counted"; is groups_with_role 1 "and the group with it"; is people_with_role 0 "but no person"
C=$(code DELETE /groups/$OPS/role-mappings/clients/$RM -d "$VU"); [ "$C" = 204 ] || fail "role from the group -> $C"
is group_admin_roles 0 "taken away again"
# a role inside a role inside a role, given to a person
for n in inner outer; do C=$(code POST /roles -d "{\"name\":\"$n\"}"); [ "$C" = 201 ] || fail "role $n -> $C"; done
C=$(code POST /roles/inner/composites -d "$VU"); [ "$C" = 204 ] || fail "inner -> $C"
C=$(code POST /roles/outer/composites -d "$(api GET /roles/inner | jq -c '[{id, name}]')"); [ "$C" = 204 ] || fail "outer -> $C"
C=$(code POST /users/$PAT/role-mappings/realm -d "$(api GET /roles/outer | jq -c '[{id, name}]')"); [ "$C" = 204 ] || fail "outer to the person -> $C"
is people_with_role 1 "a role two levels down, given to a person by hand, is counted"; is programs_with_role 1 "the programs stay the same"
C=$(code POST /roles/default-roles-$REALM/composites -d "$VU"); [ "$C" = 204 ] || fail "default role -> $C"
is default_role 1 "a role inside the default role is counted"
C=$(code PUT "" -d '{"adminPermissionsEnabled":true}'); [ "$C" = 204 ] || fail "fine-grained on -> $C"
is fine_grained 1 "fine-grained admin permissions switched on are seen"
M=$(ar master_people)
C=$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/master/users" -d '{"username":"extra","enabled":true}')
[ "$C" = 201 ] && is master_people $((M + 1)) "one more person in master is one more" || fail "person in master -> $C"

step "groupsClient.deletionPolicy: from the published chart $PREVV straight to this chart, then the client is ended"
GOBJ=grp-identity-lifecycle-groups; GCID=identity-lifecycle-groups
grp_up() { # grp_up CHART [helm args]: release grp; the chart-wide deletionPolicy stays orphan
  local c=$1; shift
  hm upgrade grp $WK/pull/krateo-keycloak-realm-$c.tgz -n $NS -f $WK/grp-values.yaml --set-json "groupsClient.extraDefaultClientScopes=$GSCOPES" "$@" > $WK/r-grp.log 2>&1
}
cid_in() { curl -sS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$1/clients?clientId=$2" | jq -r 'if type == "array" then (.[0].id // "none") else "error" end'; }  # none only for an empty list
crs_of() { # crs_of OBJ: how many of the client's CRs exist
  local n=0; kc -n $NS get $KCL $1 >/dev/null 2>&1 && n=$((n+1)); kc -n $NS get $RMK $1-roles >/dev/null 2>&1 && n=$((n+1))
  kc -n $NS get $KD $1-kc-admin-api >/dev/null 2>&1 && n=$((n+1)); echo $n
}
crs_gone() { [ "$(crs_of $1)" = 0 ]; }
crs_ready() { ready $KCL $1 && ready $RMK $1-roles && { [ "$ADMINAPI" != 1 ] || ready $KD $1-kc-admin-api; }; }
crs_policy() { # crs_policy OBJ WANT: every CR of the client carries WANT
  [ "$(pol $KCL $1)" = "$2" ] && [ "$(pol $RMK $1-roles)" = "$2" ] && { [ "$ADMINAPI" != 1 ] || [ "$(pol $KD $1-kc-admin-api)" = "$2" ]; }
}
grp_rest() { # the ids of what must stay: realm, portal client, person, group, provider (a missing one shows as null or none)
  echo "$(gapi GET "" | jq -r .id) $(cid_in $GREALM krateo-portal) $(gapi GET '/users?username=grp-person&exact=true' | jq -r '.[0].id') $(gapi GET '/groups?search=admins&exact=true' | jq -r '.[0].id') $(gapi GET /identity-provider/instances/upstream-oidc | jq -r .internalId)"
}
G1=$(cid_in $GREALM $GCID); REST1=$(grp_rest)
[ "$(printf '%s\n' $REST1 | grep -cE '^[0-9a-f-]{36}$')" = 5 ] && pass "grp: the realm, the portal client, the person, the group and the provider have ids" || fail "grp: ids of the rest: $REST1"
grp_up $PREVV && pass "grp: helm upgrade to the published $PREVV, the groups client on" || { fail "grp: upgrade to $PREVV"; tail -20 $WK/r-grp.log; exit 1; }
until_cmd 120 5 crs_ready $GOBJ && [ "$(cid_in $GREALM $GCID)" = "$G1" ] && pass "grp under $PREVV: the client's CRs are Ready, same client" || fail "grp under $PREVV: not Ready, or another client"
grp_up 0.0.0-ci && pass "grp: helm upgrade from $PREVV straight to this chart" || { fail "grp: upgrade from $PREVV"; tail -20 $WK/r-grp.log; exit 1; }
until_cmd 120 5 crs_ready $GOBJ && [ "$(cid_in $GREALM $GCID)" = "$G1" ] && pass "grp: the client's CRs are Ready, same client" || fail "grp: not Ready, or another client"
[ -n "$(gc_token)" ] && pass "grp: the client gets a token" || fail "grp: no token"
grp_up 0.0.0-ci --set groupsClient.enabled=false && until_cmd 60 5 crs_gone $GOBJ && pass "grp off (orphan): the client's CRs are gone" || fail "grp off (orphan): $(crs_of $GOBJ) CRs remain"
sleep 20  # time for a wrongly deleting controller to act before Keycloak is read
[ "$(cid_in $GREALM $GCID)" = "$G1" ] && [ -n "$(gc_token)" ] && pass "grp off (orphan): the client stays in Keycloak and its Secret still gets a token" || fail "grp off (orphan): the client is gone or gets no token"
grp_up 0.0.0-ci --set groupsClient.deletionPolicy=delete && until_cmd 120 5 crs_ready $GOBJ && pass "grp on with its own deletionPolicy delete: Ready" || fail "grp on with delete: not Ready"
until_cmd 24 5 crs_policy $GOBJ delete && pass "grp: all of the client's CRs carry delete" || fail "grp: not all of the client's CRs carry delete"
[ "$(pol keycloakrealm.keycloak.ogen.krateo.io $GREALM)" = orphan ] && [ "$(pol $KCL $GREALM-krateo-portal)" = orphan ] && pass "grp: the realm and the portal client carry orphan" || fail "grp: the realm or the portal client does not carry orphan"
[ "$(cid_in $GREALM $GCID)" = "$G1" ] && pass "grp: still the same client" || fail "grp: the client changed"
grp_up 0.0.0-ci --set groupsClient.deletionPolicy=delete --set groupsClient.enabled=false && until_cmd 60 5 crs_gone $GOBJ && pass "grp off (delete): the client's CRs are gone" || fail "grp off (delete): $(crs_of $GOBJ) CRs remain"
gone_from() { [ "$(cid_in $1 $2)" = none ]; }
until_cmd 36 5 gone_from $GREALM $GCID && pass "grp off (delete): the client is gone from Keycloak" || fail "grp off (delete): the client is still in Keycloak"
[ -z "$(gc_token)" ] && pass "grp off (delete): its Secret no longer gets a token" || fail "grp off (delete): a token is still issued"
REST2=$(grp_rest); [ "$REST2" = "$REST1" ] && pass "grp off (delete): the realm, the portal client, the person, the group and the provider are the same as before" || fail "grp off (delete): the rest changed: $REST1 -> $REST2"
kc -n $NS get secret gc-grp >/dev/null 2>&1 && pass "grp off (delete): the generated Secret stays" || fail "grp off (delete): the Secret is gone"
GH1=$(kc -n $NS get secret gc-grp -o jsonpath='{.data.clientSecret}' | openssl dgst -sha256 | awk '{print $NF}')
kc -n $NS delete externalsecrets.external-secrets.io,passwords.generators.external-secrets.io $GOBJ-secret >/dev/null 2>&1 || fail "grp: deleting the ExternalSecret and the generator"
sec_gone() { case "$(kc -n $NS get secret gc-grp 2>&1)" in *"not found"*) return 0;; esac; return 1; }  # no pipe: with pipefail kubectl's own exit code would count
until_cmd 24 5 sec_gone && pass "grp: with its ExternalSecret and generator deleted, the Secret is gone too" || fail "grp: the Secret is still there"
grp_up 0.0.0-ci && until_cmd 120 5 crs_ready $GOBJ && pass "grp on again: Ready" || fail "grp on again: not Ready"
G2=$(cid_in $GREALM $GCID); [ "$G2" != "$G1" ] && [ "$G2" != none ] && [ "$G2" != error ] && [ -n "$(gc_token)" ] && [ "$(kc -n $NS get secret gc-grp -o jsonpath='{.data.clientSecret}' | openssl dgst -sha256 | awk '{print $NF}')" != "$GH1" ] && pass "grp on again: a new client, and its new Secret gets a token" || fail "grp on again: client '$G2' (was $G1), the old Secret, or no token"

step "identityLifecycle.deletionPolicy: identity-lifecycle's client of release main is ended"
MOBJ=main-identity-lifecycle
main_up() { hm upgrade main $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS --reset-values --set realm.name=main --set configuration.name=keycloak-admin-main --set oidcConfig.enabled=false \
  --set parentClient.redirectUris[0]=https://portal.example.com/auth --set identityLifecycle.baseURL=$KC_URL --set identityLifecycle.secret.name=il-main --set identityLifecycle.deletionPolicy=delete \
  --set-json "identityLifecycle.extraDefaultClientScopes=$GSCOPES" --set identityLifecycle.enabled=$1 > $WK/r-main.log 2>&1; }
MP1=$(cid_in main krateo-portal)
main_up true && until_cmd 120 5 crs_ready $MOBJ && until_cmd 24 5 crs_policy $MOBJ delete && pass "main: identity-lifecycle's client on with delete: Ready, all of its CRs carry delete" || { fail "main: on with delete"; tail -5 $WK/r-main.log; }
[ -n "$(il_token main)" ] && pass "main: the client gets a token" || fail "main: no token"
main_up false && until_cmd 60 5 crs_gone $MOBJ && until_cmd 36 5 gone_from main identity-lifecycle && pass "main off (delete): the client is gone from the cluster and from Keycloak" || fail "main off (delete): CRs $(crs_of $MOBJ), client $(cid_in main identity-lifecycle)"
[ -z "$(il_token main)" ] && pass "main off (delete): its Secret no longer gets a token" || fail "main off (delete): a token is still issued"
[ "$MP1" != none ] && [ "$(cid_in main krateo-portal)" = "$MP1" ] && ready keycloakrealm.keycloak.ogen.krateo.io main && pass "main off (delete): the realm and the portal client are the same as before" || fail "main off (delete): the realm or the portal client changed"
[ "$(cid_in ctrl identity-lifecycle)" != none ] && pass "control: the same client of the other realm (ctrl) is untouched" || fail "control: ctrl's client is gone"

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV"
exit $FAILS
