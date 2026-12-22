#!/usr/bin/env bash
# Kind end-to-end of users[].deactivated (the leaver): THIS chart, from the working tree, installed with plain helm next to Keycloak, authn,
# snowplow, oasgen-provider, the published keycloak-config-kog chart and identity-lifecycle (its released CRDs and controller).
#
#   KC_CHART_VERSION=0.4.2  EXPECT_KC=26.6.3 OASGEN_VERSION=1.15.0 KOG_VERSION=0.26.0 hack/e2e/user-deactivated.sh
#   KC_CHART_VERSION=0.10.0 EXPECT_KC=26.8.3 OASGEN_VERSION=1.15.0 KOG_VERSION=0.26.0 hack/e2e/user-deactivated.sh
#
# Scenario (hack/e2e/user-deactivated.py has the checks s1, k1-k6, r1-r3): two users with passwords are created by test fixtures (KeycloakUser
# CRs with credentials, deleted with the orphan policy so the Keycloak users stay) and the chart's users[] then adopts them by username
# (the KOG's findby); both sign in; users[leaver].deactivated is set; the KeycloakUser, the UserLifecycle, the events, the refresh token, the
# GroupMemberships and a resync window are asserted; the leaver's entry is then dropped and nothing is re-enabled.
# Every credential is generated inside this script and never printed. Exit status: the number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.63.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.10.0} KOGV=${KOG_VERSION:?KOG_VERSION} ILV=${IDENTITY_LIFECYCLE_VERSION:-0.16.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-user-deactivated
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
NS=krateo-system
REALM=krateo
PORTAL_REDIRECT='https://portal.example.com/auth?kind=oidc'
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  jobs -p | xargs -r kill 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get keycloakrealm,keycloakclient,keycloakuser,userlifecycle,groupmembership -o wide > "$OUT/crs.txt" 2>&1
    kc -n $NS get userlifecycle,groupmembership -o yaml 2>/dev/null | grep -v -i secret > "$OUT/identity-crs.yaml"
    kc -n $NS get events --sort-by=.lastTimestamp 2>&1 | tail -120 > "$OUT/ns-events.txt"
    kc -n $NS logs deploy/identity-lifecycle-controller --tail=300 > "$OUT/identity-lifecycle.log" 2>&1
    kc -n $NS get keycloakclient,keycloakuser,userlifecycle -o json 2>/dev/null \
      | jq -r '.items[]|[.kind,.metadata.name,((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))]|@tsv' > "$OUT/crs-ready.tsv"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(client|user|usergroupmembership)-controller$'); do
      kc -n $NS logs "$d" --tail=200 > "$OUT/log-$(basename "$d").txt" 2>&1
    done
    kc -n $NS logs deploy/authn --tail=200 > "$OUT/authn.log" 2>&1
    kc -n $NS logs deploy/oasgen-provider --tail=200 > "$OUT/oasgen.log" 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -100 > "$OUT/events.txt"
    kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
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
pull $P/identity-lifecycle-crds $ILV; pull $P/identity-lifecycle $ILV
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



step "identity-lifecycle-crds $ILV"
hm install identity-lifecycle-crds ./identity-lifecycle-crds-$ILV.tgz -n $NS > $WK/il1.log 2>&1 && pass "identity-lifecycle-crds $ILV" || { fail "identity-lifecycle-crds"; tail $WK/il1.log; exit 1; }

step "this chart (working tree), phase 1: the realm, identity-lifecycle's client, no users yet"
EXTRA_SCOPES='"kc-admin-api"'
[ "${EXPECT_KC:-}" = 26.6.3 ] && EXTRA_SCOPES=''
cat > $WK/realm-values.yaml <<YAML
parentClient:
  redirectUris:
    - $PORTAL_REDIRECT
emailActionsClient:
  enabled: false
oidcConfig:
  enabled: false
identityLifecycle:
  enabled: true
  baseURL: $KC_URL
  extraDefaultClientScopes: [$EXTRA_SCOPES]
YAML
# CHAIN=hardened: a realm with the sign-in switches on, written into the values and printed, so that the log says what it was measured with
if [ "${CHAIN:-}" = hardened ]; then
python3 - $WK/realm-values.yaml $KC_PUBLIC_URL $KC_URL <<'PY'
import sys, yaml
f, pub, inc = sys.argv[1:4]
v = yaml.safe_load(open(f))
v["stepUpLadder"] = {"enabled": True, "realmFlow": True}
v["realm"] = {
    "attributes": {"acr.loa.map": '{"silver":1,"gold":2}'},
    "passwordPolicy": {"minLength": 12, "notUsername": True, "notEmail": True, "history": 5, "expireDays": 90},
    "bruteForce": {"enabled": True, "failureFactor": 5, "waitIncrementSeconds": 900, "maxFailureWaitSeconds": 43200, "permanentLockout": False},
    "sessions": {"accessTokenLifespan": 300, "ssoSessionIdleTimeout": 1800, "ssoSessionMaxLifespan": 3600},
}
v["oidcConfig"] = {"enabled": True, "keycloakUrl": pub, "discoveryUrl": inc + "/realms/krateo/.well-known/openid-configuration",
                   "stepUp": {"acrValues": ["gold"], "maxAge": "5m", "ttl": "15m"}}
v["publicClients"] = [{"clientId": "hard-cli", "redirectUris": ["http://127.0.0.1:8250/callback"], "stepUp": True,
                       "oidcConfig": {"enabled": True, "name": "hard-cli", "redirectURI": "http://127.0.0.1:8250/callback", "stepUp": {"acrValues": ["gold"], "maxAge": "4m"}}}]
v["resetCredentials"] = {"disableOtpReset": True, "forceLogin": True}
yaml.safe_dump(v, open(f, "w"), default_flow_style=False)
PY
echo "== the effective values of this run (realm chart, switches and numbers) =="; cat $WK/realm-values.yaml; echo "== end of values =="
fi
hm install krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/realm-values.yaml > $WK/r1.log 2>&1 \
  && pass "krateo-keycloak-realm (working tree), no users" || { fail "realm chart"; tail -20 $WK/r1.log; exit 1; }
for t in keycloakrealm keycloakgroup keycloakclient keycloakserviceaccountrolemapping; do
  waitfor 90 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm --timeout=5s \
    && pass "$t Ready" || { fail "$t not Ready"; kc -n $NS get $t.keycloak.ogen.krateo.io -o json | jq -r '.items[]|"  "+.kind+"/"+.metadata.name+": "+((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))'; }
done
waitfor 60 kc -n $NS get secret identity-lifecycle-idp && pass "identity-lifecycle-idp Secret exists (ESO)" || { fail "identity-lifecycle-idp Secret missing"; exit 1; }
hm install identity-lifecycle ./identity-lifecycle-$ILV.tgz -n $NS \
  --set groupMemberships.kog.configurationRef.name=keycloak-admin --set groupMemberships.kog.configurationRef.namespace=$NS \
  --set "identityProvider.secretRefs[0].namespace=$NS" --set "identityProvider.secretRefs[0].name=identity-lifecycle-idp" > $WK/il2.log 2>&1 \
  && pass "identity-lifecycle $ILV" || { fail "identity-lifecycle chart"; tail $WK/il2.log; exit 1; }
kc -n $NS rollout status deploy/identity-lifecycle-controller --timeout=300s >/dev/null && pass "identity-lifecycle controller Ready" || { fail "identity-lifecycle controller not Ready"; kc -n $NS get pods; kc -n $NS logs deploy/identity-lifecycle-controller --tail=40; exit 1; }

step "test users with passwords (generated here, never printed): fixtures, then orphaned so the chart adopts them by username"
LEAVER=dl-leaver CONTROL=dl-control
{
  for u in $LEAVER $CONTROL; do printf '%s-password=%s\n' "$u" "$(openssl rand -hex 16)"; done
} | kc -n $NS create secret generic dl-test --from-env-file=/dev/stdin >/dev/null && pass "test Secret created" || { fail "test Secret"; exit 1; }
{
for u in $LEAVER $CONTROL; do cat <<YAML
---
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: fixture-$u
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: user-deactivated-e2e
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
  firstName: Dl
  lastName: Test
  email: $u@example.test
  requiredActions: []
  credentials:
    - type: password
      temporary: false
      valueSecretRef:
        name: dl-test
        key: $u-password
YAML
done; } | kc -n $NS apply -f - >/dev/null && pass "user fixtures applied" || { fail "user fixtures"; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready keycloakuser.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=user-deactivated-e2e --timeout=5s && pass "fixture users Ready" || { fail "fixture users not Ready"; exit 1; }
kc -n $NS delete keycloakuser.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=user-deactivated-e2e --wait=true --timeout=120s >/dev/null && pass "fixture CRs deleted (orphan: the Keycloak users stay)" || { fail "fixture delete"; exit 1; }

step "this chart, phase 2: users[] adopt the two users; memberships via identity-lifecycle"
cat >> $WK/realm-values.yaml <<YAML
users:
  - username: $LEAVER
    firstName: Dl
    lastName: Test
    email: $LEAVER@example.test
    emailVerified: true
    groups:
      - admins
      - devs
  - username: $CONTROL
    firstName: Dl
    lastName: Test
    email: $CONTROL@example.test
    emailVerified: true
    groups:
      - admins
YAML
hm upgrade krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/realm-values.yaml > $WK/r2.log 2>&1 \
  && pass "helm upgrade: users" || { fail "helm upgrade users"; tail -20 $WK/r2.log; exit 1; }
waitfor 90 kc -n $NS wait --for=condition=Ready keycloakuser.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm --timeout=5s && pass "chart users Ready" || { fail "chart users not Ready"; kc -n $NS get keycloakuser -o yaml | sed -n '/status:/,$p' | head -30; }

step "port-forwards"
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
pf -n keycloak-system svc/keycloak-service 18080:8080 &
waitfor 30 curl -sf http://127.0.0.1:18080/realms/$REALM/.well-known/openid-configuration && pass "Keycloak reachable through the port-forward" || { fail "Keycloak not reachable"; exit 1; }
KC_URL_IN=$KC_URL
export KUBECONFIG=$KCFG NS REALM KC_URL=http://127.0.0.1:18080 PORTAL_CLIENT=krateo-portal PORTAL_REDIRECT LEAVER CONTROL CHAIN RT_FILE=$WK/rt.json RESYNC_WINDOW=${RESYNC_WINDOW:-420}
hardened() { [ "${CHAIN:-}" = hardened ]; }
acc() { timeout 1500 python3 -I -u $HERE/user-deactivated.py "$1" 2>&1 | tee -a $OUT/accept.log; [ "${PIPESTATUS[0]}" = 0 ] && pass "acceptance $1" || fail "acceptance $1"; }

if hardened; then
step "the hardened realm's settings, read back from Keycloak and the cluster (a difference stops the run)"
# The flows are bound only once every step is there (spec.waitFor), which takes minutes on a fresh realm: wait for the bindings and the steps,
# each Ready, and for at least one realm binding and two client bindings, so that an empty list never counts as ready.
flows_ready() { kc -n $NS get keycloakrealmflowbindings.keycloak.ogen.krateo.io,keycloakclientflowbindings.keycloak.ogen.krateo.io,keycloakauthenticationflows.keycloak.ogen.krateo.io,keycloakauthenticationexecutions.keycloak.ogen.krateo.io -o json | jq -e '
  [.items[] | {k: .kind, r: ([.status.conditions[]? | select(.type == "Ready") | .status] | first)}]
  | (map(select(.k == "KeycloakRealmFlowBinding")) | length) >= 1 and (map(select(.k == "KeycloakClientFlowBinding")) | length) >= 2 and all(.[]; .r == "True")' >/dev/null 2>&1; }
F0=$(date +%s)
waitfor 120 flows_ready && pass "every flow, step and flow binding is Ready ($(( $(date +%s) - F0 )) s)" || { fail "flows and bindings not Ready after 600 s"; kc -n $NS get keycloakrealmflowbindings,keycloakclientflowbindings,keycloakauthenticationexecutions -o wide | tail -45; exit 1; }
acc hardset; [ "$FAILS" = 0 ] || { echo "a setting is not what was asked for: stopping"; exit 1; }
fi
step "both users sign in"
hardened || acc signin

step "users[$LEAVER].deactivated: true"
python3 - $WK/realm-values.yaml $WK/values-deact.yaml $WK/values-dropped.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
u = [x for x in v["users"] if x["username"] == "dl-leaver"][0]
u["deactivated"] = True   # its groups stay listed: they must be ignored
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
v["users"] = [x for x in v["users"] if x["username"] != "dl-leaver"]
yaml.safe_dump(v, open(sys.argv[3], "w"), default_flow_style=False)
PY
hardened || { hm upgrade krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/values-deact.yaml > $WK/r3.log 2>&1 \
  && pass "helm upgrade: $LEAVER deactivated" || { fail "helm upgrade deactivated"; tail -20 $WK/r3.log; exit 1; }
acc deactivated; }

step "the leaver's entry is dropped from users[]"
hardened || { hm upgrade krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/values-dropped.yaml > $WK/r4.log 2>&1 \
  && pass "helm upgrade: entry dropped" || { fail "helm upgrade dropped"; tail -20 $WK/r4.log; exit 1; }
acc dropped; }
if [ "${CHAIN:-}" = 1 ] || hardened; then
step "the chain: a new administrator declared in users[] (name, address verified, no group): first password, code app, sessions, a hand-made UserLifecycle Deactivated then Active, then a group through the values"
export CHAIN_USER=dl-new CHAIN_STATE=$WK/chain.json
python3 - $WK/values-dropped.yaml $WK/values-chain.yaml $WK/values-chain-group.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
v["users"].append({"username": "dl-new", "firstName": "New", "lastName": "Admin", "email": "dl-new@example.test", "emailVerified": True, "groups": []})
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
v["users"][-1]["groups"] = ["admins"]
yaml.safe_dump(v, open(sys.argv[3], "w"), default_flow_style=False)
PY
hm upgrade krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/values-chain.yaml > $WK/r5.log 2>&1 \
  && pass "helm upgrade: the new administrator declared" || { fail "helm upgrade chain"; tail -20 $WK/r5.log; exit 1; }
acc chain1
step "chain: a UserLifecycle made by hand (not users[].deactivated), state Deactivated"
cat <<YAML | kc apply -f - >/dev/null && pass "UserLifecycle dl-new-chain applied (Deactivated)" || fail "UserLifecycle apply"
apiVersion: identity.krateo.io/v1alpha1
kind: UserLifecycle
metadata:
  name: dl-new-chain
spec:
  username: dl-new
  state: Deactivated
  identityProvider:
    type: keycloak
    baseURL: $KC_URL_IN
    realm: $REALM
    clientID: identity-lifecycle
    clientSecretRef:
      name: identity-lifecycle-idp
      key: clientSecret
      namespace: $NS
YAML
RESYNC_WINDOW=300 acc chain2
step "chain: state Active"
kc patch userlifecycles.identity.krateo.io dl-new-chain --type merge -p '{"spec":{"state":"Active"}}' >/dev/null && pass "UserLifecycle dl-new-chain Active" || fail "UserLifecycle patch"
acc chain3
step "chain: every session ended, then the group through the values"
acc chain5a
hm upgrade krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/values-chain-group.yaml > $WK/r6.log 2>&1 \
  && pass "helm upgrade: users[].groups for the new administrator" || { fail "helm upgrade chain group"; tail -20 $WK/r6.log; exit 1; }
acc chain5b
fi

echo; echo "SUMMARY FAILS=$FAILS keycloak=${EXPECT_KC:-?} kog=$KOGV authn=$AUTHNV il=$ILV"
exit $FAILS
