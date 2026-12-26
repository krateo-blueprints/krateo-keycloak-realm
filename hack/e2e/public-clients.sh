#!/usr/bin/env bash
# Kind end-to-end of publicClients[]: THIS chart, from the working tree, installed with plain helm next to Keycloak, authn, snowplow,
# oasgen-provider and the published keycloak-config-kog chart, with stepUpLadder.enabled and two publicClients entries:
#   example-cli     stepUp true, an OIDCConfig (listed false) with stepUp {gold, 5m, 15m}
#   example-listed  an OIDCConfig with listed true (the control that proves /strategies is read)
#
#   KC_CHART_VERSION=0.10.0 EXPECT_KC=26.8.3 OASGEN_VERSION=1.15.0 KOG_VERSION=0.26.0 hack/e2e/public-clients.sh   # Keycloak 26.8.3
#   KC_CHART_VERSION=0.4.2  EXPECT_KC=26.6.3 OASGEN_VERSION=1.15.0 KOG_VERSION=0.26.0 hack/e2e/public-clients.sh   # Keycloak 26.6.3
#
# It also carries three confidential clients (console-a and console-b with clients[].stepUp gold, console-plain with no stepUp, the control): the
# cases g0 to g6 and g9 of public-clients.py.
#
# hack/e2e/public-clients.py drives and reads everything (see its header for the checks a1..e2); this script builds the cluster and
# prints PASS/FAIL lines for the setup. Every credential is generated inside this script and never printed. Exit status: the number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.63.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.10.0} KOGV=${KOG_VERSION:?KOG_VERSION}
# authn-crds 0.62.0 has no `listed` field on the OIDCConfig CRD (0.63.0 is the first release with it): the CRDs start at the old one, the chart must
# REFUSE a publicClients entry there, and the CRDs are then upgraded to $AUTHNV.
AUTHN_OLD=${AUTHN_OLD_VERSION:-0.62.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-public-clients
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
CLI_REDIRECT=http://127.0.0.1:8250/callback
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  jobs -p | xargs -r kill 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get keycloakrealm,keycloakclient,keycloakclientflowbinding,keycloakuser -o wide > "$OUT/crs.txt" 2>&1
    kc -n $NS get oidcconfig -o yaml 2>/dev/null | grep -v -i secret > "$OUT/oidcconfigs.yaml"
    kc -n $NS get keycloakclient -o yaml 2>/dev/null | grep -v -i secret > "$OUT/keycloakclients.yaml"
    kc -n $NS get keycloakclient,keycloakclientflowbinding,keycloakuser -o json 2>/dev/null \
      | jq -r '.items[]|[.kind,.metadata.name,((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))]|@tsv' > "$OUT/crs-ready.tsv"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(client|clientflowbinding|user)-controller$'); do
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
pull $P/authn-crds $AUTHNV; pull $P/authn-crds $AUTHN_OLD; pull $P/authn $AUTHNV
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
hm install authn-crds ./authn-crds-$AUTHN_OLD.tgz -n krateo-system --wait > $WK/a1.log 2>&1 && pass "authn-crds $AUTHN_OLD (no OIDCConfig.spec.listed)" || { fail "authn-crds"; tail $WK/a1.log; exit 1; }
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


step "port-forward to Keycloak"
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
pf -n keycloak-system svc/keycloak-service 18080:8080 &
waitfor 30 curl -sf http://127.0.0.1:18080/realms/master/.well-known/openid-configuration && pass "Keycloak reachable through the port-forward" || { fail "Keycloak not reachable"; exit 1; }

step "this chart (working tree): stepUpLadder.enabled, two publicClients entries and three confidential clients"
cat > $WK/realm-values.yaml <<YAML
parentClient:
  redirectUris:
    - $PORTAL_REDIRECT
emailActionsClient:
  enabled: false
oidcConfig:
  keycloakUrl: $KC_PUBLIC_URL
  discoveryUrl: $KC_URL/realms/$REALM/.well-known/openid-configuration
  stepUp:
    acrValues:
      - gold
    maxAge: 5m
    ttl: 15m
realm:
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
stepUpLadder:
  enabled: true
publicClients:
  - clientId: example-cli
    name: Example CLI
    redirectUris:
      - $CLI_REDIRECT
    stepUp: true
    oidcConfig:
      enabled: true
      name: example-cli
      redirectURI: $CLI_REDIRECT
      stepUp:
        acrValues:
          - gold
        maxAge: 5m
        ttl: 15m
  - clientId: example-listed
    redirectUris:
      - http://127.0.0.1:8251/callback
    oidcConfig:
      enabled: true
      name: example-listed
      redirectURI: http://127.0.0.1:8251/callback
      listed: true
      graphics:
        displayName: Example (listed)
clients:
  - clientId: console-a
    redirectUris:
      - https://console-a.example.com/cb
    stepUp:
      acr: gold
  - clientId: console-b
    redirectUris:
      - https://console-b.example.com/cb
    stepUp:
      acr: gold
  - clientId: console-plain
    redirectUris:
      - https://console-plain.example.com/cb
YAML
step "listed needs authn-crds >= 0.63.0: the realm release is refused on $AUTHN_OLD, then applies on $AUTHNV"
kc get crd oidcconfigs.oidc.authn.krateo.io -o json | jq -e '.spec.versions[]|select(.name=="v1alpha1")|.schema.openAPIV3Schema.properties.spec.properties|has("listed")|not' >/dev/null \
  && pass "the cluster's OIDCConfig CRD (authn-crds $AUTHN_OLD) has no spec.listed" || fail "the OIDCConfig CRD already has spec.listed"
sed '/^publicClients:/,$d' $WK/realm-values.yaml > $WK/realm-values-nopc.yaml
hm install pc-control $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/realm-values-nopc.yaml --dry-run=server > $WK/ctrl.log 2>&1 \
  && pass "control: publicClients [] renders against the cluster on authn-crds $AUTHN_OLD (helm install --dry-run=server)" || { fail "control render"; tail -20 $WK/ctrl.log; }
if hm install krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/realm-values.yaml > $WK/refuse.log 2>&1; then
  fail "the realm release with publicClients was ACCEPTED on authn-crds $AUTHN_OLD"
else
  grep -F 'publicClients, entry number 1: oidcConfig.listed' $WK/refuse.log | grep -F 'authn-crds >= 0.63.0' | head -1 | cut -c1-300 | sed 's/^/refusal: /'
  grep -qF 'publicClients, entry number 1: oidcConfig.listed' $WK/refuse.log && grep -q 'authn-crds >= 0.63.0' $WK/refuse.log \
    && pass "helm install of the realm with publicClients is REFUSED on authn-crds $AUTHN_OLD, naming the entry, oidcConfig.listed and authn-crds >= 0.63.0" \
    || { fail "refused, but not with the expected message"; tail -5 $WK/refuse.log; }
fi
hm status krateo-keycloak-realm -n $NS >/dev/null 2>&1 && fail "a release krateo-keycloak-realm exists after the refusal" || pass "no release exists after the refusal"
[ -z "$(kc -n $NS get keycloakclient,keycloakrealm,oidcconfig -o name 2>/dev/null)" ] && pass "nothing was applied: no KeycloakRealm, KeycloakClient or OIDCConfig exists" || { fail "objects exist after the refusal"; kc -n $NS get keycloakclient,keycloakrealm,oidcconfig -o name; }
hm upgrade authn-crds ./authn-crds-$AUTHNV.tgz -n krateo-system --wait > $WK/a3.log 2>&1 && pass "authn-crds upgraded to $AUTHNV" || { fail "authn-crds upgrade"; tail $WK/a3.log; exit 1; }
kc get crd oidcconfigs.oidc.authn.krateo.io -o json | jq -e '.spec.versions[]|select(.name=="v1alpha1")|.schema.openAPIV3Schema.properties.spec.properties|has("listed")' >/dev/null \
  && pass "the OIDCConfig CRD now has spec.listed" || fail "the OIDCConfig CRD still lacks spec.listed"
kc -n $NS rollout status deploy/authn --timeout=300s >/dev/null && pass "authn Ready on the upgraded CRDs" || fail "authn not Ready after the CRD upgrade"
hm install krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/realm-values.yaml > $WK/r1.log 2>&1 \
  && pass "krateo-keycloak-realm (working tree): the same values now render and apply on authn-crds $AUTHNV" || { fail "realm chart"; tail -20 $WK/r1.log; exit 1; }
for t in keycloakrealm keycloakgroup keycloakclient keycloakrequiredaction keycloakauthenticationflow keycloakauthenticationexecution keycloakclientflowbinding; do
  waitfor 90 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm --timeout=5s \
    && pass "$t Ready" || { fail "$t not Ready"; kc -n $NS get $t.keycloak.ogen.krateo.io -o json | jq -r '.items[]|"  "+.kind+"/"+.metadata.name+": "+((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))'; }
done
kc -n $NS get keycloakclient.keycloak.ogen.krateo.io krateo-example-cli krateo-example-listed -o name | sed 's/^/rendered CR: /'
kc -n $NS get keycloakclientflowbinding -o json | jq -r '.items[].spec.clientId' | sort | tr '\n' ' ' | sed 's/^/flow bindings of: /'; echo
[ "$(kc -n $NS get keycloakclientflowbinding -o json | jq -r '[.items[].spec.clientId]|sort|join(",")')" = "console-a,console-b,example-cli,krateo-portal" ] \
  && pass "exactly four flow bindings: the portal client, example-cli and the two clients with stepUp (not console-plain)" || fail "unexpected flow bindings"
kc -n $NS get oidcconfig -o name | sort | tr '\n' ' ' | sed 's/^/OIDCConfigs: /'; echo
[ "$(kc -n $NS get oidcconfig -o name | sort | tr '\n' ' ')" = "oidcconfig.oidc.authn.krateo.io/example-cli oidcconfig.oidc.authn.krateo.io/example-listed oidcconfig.oidc.authn.krateo.io/keycloak " ] \
  && pass "three OIDCConfigs: keycloak, example-cli, example-listed" || fail "unexpected OIDCConfigs"

step "test user (password and OTP seed generated here, never printed)"
SEED=$(openssl rand -hex 20)
{
  printf 'password=%s\n' "$(openssl rand -hex 16)"
  printf 'otp-seed=%s\n' "$SEED"
  printf 'otp-secret-data={"value":"%s"}\n' "$SEED"
} | kc -n $NS create secret generic pc-test --from-env-file=/dev/stdin >/dev/null && pass "test Secret created" || { fail "test Secret"; exit 1; }
unset SEED
kc -n $NS apply -f $HERE/fixtures/public-clients.yaml >/dev/null && pass "user fixture applied" || fail "user fixture not applied"
waitfor 60 kc -n $NS wait --for=condition=Ready keycloakuser.keycloak.ogen.krateo.io/pc-user --timeout=5s && pass "users Ready" || { fail "user not Ready"; kc -n $NS get keycloakuser -o yaml | sed -n '/status:/,$p' | head -30; }

step "port-forwards, acceptance"
pf -n $NS svc/authn 18082:8082 &
waitfor 30 curl -sf http://127.0.0.1:18080/realms/$REALM/.well-known/openid-configuration && pass "Keycloak reachable through the port-forward" || fail "Keycloak not reachable"
waitfor 30 curl -sf http://127.0.0.1:18082/strategies && pass "authn reachable through the port-forward" || fail "authn not reachable"
export KUBECONFIG=$KCFG NS REALM KC_URL=http://127.0.0.1:18080 AUTHN_URL=http://127.0.0.1:18082 FLOW_ALIAS=krateo-portal-stepup TEST_USER=pc-user \
       PORTAL_CLIENT=krateo-portal PORTAL_REDIRECT PORTAL_OIDC=keycloak CLI_CLIENT=example-cli CLI_REDIRECT CLI_OIDC=example-cli LISTED_OIDC=example-listed EXPECT_KC="${EXPECT_KC:-}" \
       CON_A=console-a CON_B=console-b CON_PLAIN=console-plain
timeout 1800 python3 -I -u $HERE/public-clients.py 2>&1 | tee $OUT/accept.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "acceptance" || fail "acceptance"
step "the way back: stepUp {acr: \"\"} on console-b, then stepUp left out"
for stage in empty out; do
  if [ $stage = empty ]; then
    awk '/^  - clientId: console-b$/ {inb=1} inb && /^      acr: gold$/ {print "      acr: \"\""; inb=0; next} {print}' $WK/realm-values.yaml > $WK/realm-values-$stage.yaml
  else
    awk '/^  - clientId: console-b$/ {inb=1} inb && /^    stepUp:$/ {next} inb && /^      acr: ""$/ {inb=0; next} {print}' $WK/realm-values-empty.yaml > $WK/realm-values-$stage.yaml
  fi
  hm upgrade krateo-keycloak-realm $WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz -n $NS -f $WK/realm-values-$stage.yaml > $WK/up-$stage.log 2>&1 \
    && pass "realm upgraded with console-b: stepUp $stage" || { fail "realm upgrade ($stage)"; tail -20 $WK/up-$stage.log; }
  bound() { [ "$(kc -n $NS get keycloakclientflowbinding -o json | jq -r '[.items[].spec.clientId]|sort|join(",")')" = "console-a,example-cli,krateo-portal" ]; }
  waitfor 36 bound \
    && pass "flow bindings after the upgrade ($stage): console-b has none" || fail "flow bindings after the upgrade ($stage)"
  timeout 900 python3 -I -u $HERE/public-clients.py off $stage 2>&1 | tee -a $OUT/accept.log
  [ "${PIPESTATUS[0]}" = 0 ] && pass "way back ($stage)" || fail "way back ($stage)"
done
echo; echo "SUMMARY FAILS=$FAILS keycloak=${EXPECT_KC:-?} kog=$KOGV authn=$AUTHNV"
exit $FAILS
