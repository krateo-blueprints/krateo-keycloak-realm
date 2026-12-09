#!/usr/bin/env bash
# Kind end-to-end of stepUpLadder: Keycloak (keycloak-operator + keycloak charts 0.4.2), keycloak-config-kog,
# oasgen-provider, authn, then THIS chart from the working tree with stepUpLadder.enabled and oidcConfig.stepUp,
# then hack/e2e/acceptance.py drives browser logins with plain HTTP.
#
#   hack/e2e/stepup-ladder.sh            (from the repo root; needs kind, kubectl, helm, jq, openssl, python3, git, docker)
#
# Env: OUT (artifact dir, ./out), plus the versions below. Every credential is generated inside this run and piped
# into a Secret; nothing here prints or stores one. Exit status: the number of FAILed lines.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
HERE=$ROOT/hack/e2e
NAME=${CLUSTER_NAME:-kc-stepup-e2e}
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

# keycloak-config-kog 0.19.0 (KeycloakClientFlowBinding) is not published yet: it is built from a git checkout of
# krateo-blueprints/keycloak-provider-kog at this ref, the head of its PR #115 when this was written.
# switch to the published 0.19.0 before merge (then drop KOG_REPO/KOG_REF and pull the chart like the others)
KOG_REF=d55483c3cc3ad13a1dbc173e987b4a7a1a5cf1c8
KOG_REPO=https://github.com/krateo-blueprints/keycloak-provider-kog.git
OASGENV=${OASGEN_VERSION:-1.11.0} AUTHNV=${AUTHN_VERSION:-0.62.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
ESOV=${ESO_VERSION:-2.15.0}
NS=krateo-system
# The public hostname is an https URL (the keycloak chart's schema requires it); nothing serves it here. Keycloak runs
# with hostname-backchannel-dynamic, so the discovery document read through the in-cluster Service names in-cluster
# token and userinfo endpoints while the issuer and the browser-facing endpoints stay on the public hostname.
KC_PUBLIC_URL=https://keycloak.example.com
KC_SVC=http://keycloak-service.keycloak-system.svc.cluster.local:8080
PORTAL_REDIRECT='https://portal.example.com/auth?kind=oidc'
FLOW_ALIAS=krateo-portal-stepup

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  jobs -p | xargs -r kill 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > $OUT/pods.txt 2>&1
    kc -n $NS get keycloakrealm,keycloakclient,keycloakauthenticationflow,keycloakauthenticationexecution,keycloakclientflowbinding,keycloakrequiredaction,keycloakuser,keycloakidentityprovider -o wide > $OUT/crs.txt 2>&1
    kc -n $NS get oidcconfig -o yaml 2>/dev/null | grep -v -i "secret" > $OUT/oidcconfig.txt
    if [ $rc != 0 ] || [ $FAILS != 0 ]; then
      kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -150 > $OUT/events.txt
      kc -n keycloak-system logs deploy/keycloak-operator --tail=80 > $OUT/keycloak-operator.log 2>&1
      kc -n keycloak-system logs keycloak-0 --tail=200 > $OUT/keycloak.log 2>&1
      kc -n $NS get keycloakrealm,keycloakclient,keycloakauthenticationflow,keycloakauthenticationexecution,keycloakclientflowbinding,keycloakrequiredaction,keycloakuser,keycloakidentityprovider -o json 2>/dev/null \
        | jq -r '.items[]|[.kind,.metadata.name,((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|(.status+" "+(.reason // "")+" "+(.message // "")))]|@tsv' > $OUT/crs-ready.tsv
    fi
    kc -n $NS logs deploy/authn --tail=300 > $OUT/authn.log 2>&1
    for c in clientflowbinding authenticationflow client; do kc -n $NS logs deploy/keycloak-config-kog-$c-controller --tail=150 > $OUT/rdc-$c.log 2>&1; done
    kc -n $NS logs deploy/snowplow --tail=100 > $OUT/snowplow.log 2>&1
    kc -n $NS get keycloakclientflowbinding -o yaml 2>/dev/null | grep -v -i secret > $OUT/binding.yaml
    kc -n $NS logs deploy/oasgen-provider --tail=200 > $OUT/oasgen.log 2>&1
    kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
# Each CR's Ready condition (status text only), printed when a wait fails.
dump_crs() { kc -n $NS get "$@" -o json 2>/dev/null | jq -r '.items[]|"  "+.kind+"/"+.metadata.name+": "+((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))' ; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
stamp_chart() { rm -rf "$2"; cp -r "$1" "$2" && sed -i.bak "s/CHART_VERSION/$3/g" "$2/Chart.yaml" && rm -f "$2/Chart.yaml.bak"; }

# j: stepUpLadder.enabled=false (the default) renders no flow, executions, binding or required action. No cluster needed.
step "j: stepUpLadder disabled renders nothing"
stamp_chart "$CHART" $WK/chart-off 0.0.0-ci
OFF=$(helm template r $WK/chart-off -n $NS --set "parentClient.redirectUris[0]=$PORTAL_REDIRECT" 2>&1)
if [ $? = 0 ] && ! echo "$OFF" | grep -qE '^kind: (KeycloakAuthenticationFlow|KeycloakAuthenticationExecution|KeycloakClientFlowBinding|KeycloakRequiredAction)(Configuration)?$' \
   && echo "$OFF" | grep -q '^kind: KeycloakRealm$'; then
  echo "CHECK j PASS  stepUpLadder.enabled=false renders no flow, execution, binding or required action (and the realm still renders)"
else
  echo "CHECK j FAIL  stepUpLadder.enabled=false rendered ladder objects, or did not render"; FAILS=$((FAILS+1))
fi

step "kind cluster"
echo "start $(now) $(uptime); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }

step "pull charts; package keycloak-config-kog from $KOG_REF; stamp this chart"
mkdir -p $WK/pull && cd $WK/pull
: > $OUT/versions.txt
pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1 $2"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts
pull $P/oasgen-provider-crds $OASGENV; pull $P/oasgen-provider $OASGENV
pull $P/authn-crds $AUTHNV; pull $P/authn $AUTHNV
pull $P/snowplow-crds $SNOWV; pull $P/snowplow $SNOWV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/external-secrets/charts/external-secrets $ESOV
mkdir -p $WK/kogsrc && git -C $WK/kogsrc init -q && git -C $WK/kogsrc fetch -q --depth 1 "$KOG_REPO" "$KOG_REF" \
  && git -C $WK/kogsrc checkout -q FETCH_HEAD && [ "$(git -C $WK/kogsrc rev-parse HEAD)" = "$KOG_REF" ] \
  && stamp_chart $WK/kogsrc/helm/keycloak-config-kog $WK/kogchart 0.19.0-ci && helm package $WK/kogchart -d $WK/pull > $WK/pkg.log 2>&1 \
  && echo "keycloak-config-kog 0.19.0-ci packaged from $KOG_REPO at $KOG_REF" | tee -a $OUT/versions.txt || { fail "package keycloak-config-kog at $KOG_REF"; cat $WK/pkg.log; exit 1; }
stamp_chart "$CHART" $WK/chart-on 0.8.0-ci

step "namespaces, ESO"
kc create ns $NS >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets $ESOV" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak $KCCHARTV"
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f $HERE/fixtures/postgres.yaml >/dev/null
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-$KCCHARTV.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator $KCCHARTV: $KCIMG" | tee -a $OUT/versions.txt
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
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
    URL_SNOWPLOW: http://snowplow.$NS.svc.cluster.local:8081
    URL_AUTHN: http://authn.$NS.svc.cluster.local:8082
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

step "keycloak-config-kog (0.19.0-ci from $KOG_REF)"
hm install keycloak-config-kog ./keycloak-config-kog-0.19.0-ci.tgz -n $NS \
  --set keycloak.baseUrl=$KC_SVC --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog 0.19.0-ci" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods

step "mail sink (mailpit), test credentials (generated here, never printed)"
kc -n $NS apply -f $HERE/fixtures/mailpit.yaml >/dev/null
kc -n $NS rollout status deploy/mailpit --timeout=300s >/dev/null && pass "mailpit" || { fail "mailpit"; kc -n $NS logs deploy/mailpit --tail=30 2>&1; kc -n $NS logs deploy/mailpit --previous --tail=30 2>&1; exit 1; }
# One Secret with a password per test user, the shared OTP seed (raw, as Keycloak's TOTP secret) and its KeycloakUser form.
SEED=$(openssl rand -hex 20)
{
  for u in ladder-otp ladder-nootp ladder-pwupdate ladder-reset; do printf '%s-password=%s\n' "$u" "$(openssl rand -hex 16)"; done
  printf 'otp-seed=%s\n' "$SEED"
  printf 'otp-secret-data={"value":"%s"}\n' "$SEED"
  printf 'idp-client-secret=%s\n' "$(openssl rand -hex 16)"
} | kc -n $NS create secret generic ladder-test --from-env-file=/dev/stdin >/dev/null && pass "test Secret created" || { fail "test Secret"; exit 1; }
unset SEED

step "this chart (working tree, 0.8.0-ci): stepUpLadder.enabled, oidcConfig.stepUp {gold, 5m, 15m}"
cat > $WK/realm-values.yaml <<YAML
parentClient:
  redirectUris:
    - $PORTAL_REDIRECT
oidcConfig:
  keycloakUrl: $KC_PUBLIC_URL
  discoveryUrl: $KC_SVC/realms/krateo/.well-known/openid-configuration
  stepUp:
    acrValues:
      - gold
    maxAge: 5m
    ttl: 15m
realm:
  resetPasswordAllowed: true
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
  smtp:
    enabled: true
    host: mailpit.$NS.svc.cluster.local
    port: "1025"
    from: keycloak@example.test
    auth: "false"
    starttls: "false"
    ssl: "false"
stepUpLadder:
  enabled: true
YAML
hm install krateo-keycloak-realm $WK/chart-on -n $NS -f $WK/realm-values.yaml > $WK/r1.log 2>&1 \
  && pass "krateo-keycloak-realm (working tree)" || { fail "realm chart"; tail -20 $WK/r1.log; exit 1; }
CRS="keycloakrealm.keycloak.ogen.krateo.io/krateo keycloakclient.keycloak.ogen.krateo.io/krateo-krateo-portal"
waitfor 60 kc -n $NS wait --for=condition=Ready $CRS --timeout=5s && pass "realm and portal client Ready" || { fail "realm/portal client not Ready"; dump_crs keycloakrealm.keycloak.ogen.krateo.io keycloakclient.keycloak.ogen.krateo.io; }
if [ "${DIAG_RECOVER_BINDING:-0}" = 1 ]; then
  # DIAGNOSTIC ONLY (not part of the final PR): the documented manual recovery of a create whose outcome was lost.
  echo "DIAG: removing krateo.io/external-create-pending from the binding once the portal client is Ready"
  waitfor 60 kc -n $NS get keycloakclientflowbinding.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm
  kc -n $NS annotate keycloakclientflowbinding.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm krateo.io/external-create-pending- || true
fi
for t in keycloakrequiredaction keycloakauthenticationflow keycloakauthenticationexecution keycloakclientflowbinding; do
  waitfor 60 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm --timeout=5s \
    && pass "$t Ready" || { fail "$t not Ready"; dump_crs $t.keycloak.ogen.krateo.io; }
done
kc -n $NS get oidcconfig keycloak -o name > /dev/null 2>&1 && pass "chart rendered the OIDCConfig" || fail "no OIDCConfig named keycloak"

step "test fixtures: users, identity provider"
kc -n $NS apply -f $HERE/fixtures/keycloak.yaml >/dev/null && pass "fixtures applied" || fail "fixtures not applied"
for t in keycloakuser keycloakidentityprovider; do
  waitfor 60 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=stepup-ladder-e2e --timeout=5s \
    && pass "$t fixtures Ready" || { fail "$t fixtures not Ready"; dump_crs $t.keycloak.ogen.krateo.io; }
done

step "port-forwards, acceptance"
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
pf -n keycloak-system svc/keycloak-service 18080:8080 &
pf -n $NS svc/authn 18082:8082 &
pf -n $NS svc/mailpit 18025:8025 &
waitfor 30 curl -sf http://127.0.0.1:18080/realms/krateo/.well-known/openid-configuration && pass "Keycloak reachable through the port-forward" || fail "Keycloak not reachable"
waitfor 30 curl -sf http://127.0.0.1:18082/strategies && pass "authn reachable through the port-forward" || fail "authn not reachable"
export KUBECONFIG=$KCFG NS KC_URL=http://127.0.0.1:18080 AUTHN_URL=http://127.0.0.1:18082 MAIL_URL=http://127.0.0.1:18025 \
       REALM=krateo CLIENT_ID=krateo-portal REDIRECT_URI="$PORTAL_REDIRECT" FLOW_ALIAS=$FLOW_ALIAS OIDC_CONFIG=keycloak
timeout 1200 python3 -I -u $HERE/acceptance.py 2>&1 | tee $OUT/accept.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "acceptance" || fail "acceptance"
echo "SUMMARY FAILS=$FAILS $(now)"
exit $FAILS
