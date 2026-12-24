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

# keycloak-config-kog: the published chart, by version (KeycloakClientFlowBinding arrived in 0.19.0, KeycloakRealm emailTheme in 0.20.0,
# KeycloakUserGroupMembership in 0.23.0, whose Configuration the chart renders with identityLifecycle.enabled).
KOGV=${KOG_VERSION:-0.23.0}
# Keycloak: the Krateo image (official Keycloak 26.6.3 plus the `krateo` login and email theme, pre-built for postgres, health and
# metrics at the root path), pinned by digest. The operator treats a custom image as already built and starts it with --optimized.
KC_IMAGE=${KC_IMAGE:-ghcr.io/krateo-blueprints/krateo-keycloak:26.6.3-0.1.0@sha256:9fd9eb78e2433757397a202d98e7ca4340f2a6b9e5f75144a33b964763ba6845}
OASGENV=${OASGEN_VERSION:-1.11.0} AUTHNV=${AUTHN_VERSION:-0.62.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.4.2}
ESOV=${ESO_VERSION:-2.15.0}
# identity-lifecycle, the RELEASED charts at the version the installer pins (krateo-platformops/installer chart/files/component-pins.min.yaml,
# identity-lifecycle-crd and identity-lifecycle), for the users[].groups arm.
ILV=${IDENTITY_LIFECYCLE_VERSION:-0.8.1}
NS=krateo-system
THEMED_REALM=themed CONTROL_REALM=themecontrol REALM_CR=krateo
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
    kc -n $NS logs deploy/identity-lifecycle-controller --tail=300 > $OUT/identity-lifecycle.log 2>&1
    kc -n $NS get groupmemberships.identity.krateo.io -o yaml 2>/dev/null | grep -v -i secret > $OUT/groupmemberships.yaml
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

step "pull charts (keycloak-config-kog $KOGV); stamp this chart"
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
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
pull $P/identity-lifecycle-crds $ILV; pull $P/identity-lifecycle $ILV
stamp_chart "$CHART" $WK/chart-on 0.11.0-ci

step "namespaces, ESO"
kc create ns $NS >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets $ESOV" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak $KCCHARTV (image $KC_IMAGE)"
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f $HERE/fixtures/postgres.yaml >/dev/null
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
KCIMG=$(hm show values ./keycloak-operator-$KCCHARTV.tgz | grep -E '^keycloakImage:' | awk '{print $2}')
echo "Keycloak default image of chart keycloak-operator $KCCHARTV: $KCIMG" | tee -a $OUT/versions.txt
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.image=$KC_IMAGE --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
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

step "keycloak-config-kog $KOGV"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_SVC --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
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

step "this chart (working tree, 0.11.0-ci): stepUpLadder.enabled, oidcConfig.stepUp {gold, 5m, 15m}"
cat > $WK/realm-values.yaml <<YAML
groupsFullPath: true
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
  emailTheme: krateo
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
CRS="keycloakrealm.keycloak.ogen.krateo.io/krateo keycloakclient.keycloak.ogen.krateo.io/krateo-krateo-portal keycloakclient.keycloak.ogen.krateo.io/krateo-krateo-email-actions"
waitfor 60 kc -n $NS wait --for=condition=Ready $CRS --timeout=5s && pass "realm, portal client and email-actions client Ready" || { fail "realm/portal/email-actions client not Ready"; dump_crs keycloakrealm.keycloak.ogen.krateo.io keycloakclient.keycloak.ogen.krateo.io; }
# Recorded for the logout check (l1-l4 in acceptance.py): the attribute the chart rendered with the default postLogoutRedirectUris.
echo "post.logout.redirect.uris (rendered) = $(kc -n $NS get keycloakclient.keycloak.ogen.krateo.io krateo-krateo-portal -o jsonpath='{.spec.attributes.post\.logout\.redirect\.uris}')" | tee -a $OUT/accept.log
# Recorded for check m: the email-actions client as rendered (the chart's defaults: derived <origin>/login, restrictive flags).
echo "email-actions client (rendered) = $(kc -n $NS get keycloakclient.keycloak.ogen.krateo.io krateo-krateo-email-actions -o jsonpath='{.spec}')" | tee -a $OUT/accept.log
# Theme realms, two more releases of the same chart, each with its own Configurations and nothing else (the portal client for the
# login request, no OIDCConfig, no user profile, no groups). The krateo theme draws its login pages in the browser (React), and the ladder checks above read
# Keycloak's server-rendered forms, so THE LADDER REALM KEEPS KEYCLOAK'S LOGIN THEME and takes only emailTheme=krateo (emails are
# server-rendered, and m9 reads one). The login theme is asserted on $THEMED_REALM (loginTheme and emailTheme krateo) against
# $CONTROL_REALM (neither).
theme_realm() { # release realm [extra helm args]
  local rel=$1 rn=$2; shift 2
  hm install $rel $WK/chart-on -n $NS --set realm.name=$rn --set configuration.name=$rel-admin \
    --set "parentClient.redirectUris[0]=$PORTAL_REDIRECT" --set emailActionsClient.enabled=false --set oidcConfig.enabled=false --set userProfile.enabled=false \
    --set-json 'groups=[]' "$@" > $WK/$rel.log 2>&1 \
    && pass "krateo-keycloak-realm release $rel (realm $rn)" || { fail "chart release $rel"; tail -20 $WK/$rel.log; exit 1; }
  waitfor 60 kc -n $NS wait --for=condition=Ready keycloakrealm.keycloak.ogen.krateo.io/$rn --timeout=5s && pass "realm $rn Ready" \
    || { fail "realm $rn not Ready"; dump_crs keycloakrealm.keycloak.ogen.krateo.io; }
  waitfor 60 kc -n $NS wait --for=condition=Ready keycloakclient.keycloak.ogen.krateo.io/$rn-krateo-portal --timeout=5s && pass "portal client of realm $rn Ready" \
    || { fail "portal client of realm $rn not Ready"; dump_crs keycloakclient.keycloak.ogen.krateo.io; }
}
theme_realm theme-on $THEMED_REALM --set realm.loginTheme=krateo --set realm.emailTheme=krateo
theme_realm theme-control $CONTROL_REALM
for r in $REALM_CR $THEMED_REALM $CONTROL_REALM; do
  echo "realm CR themes (rendered) $r = $(kc -n $NS get keycloakrealm.keycloak.ogen.krateo.io $r -o jsonpath='loginTheme={.spec.loginTheme} emailTheme={.spec.emailTheme}')" | tee -a $OUT/accept.log
done
for t in keycloakrequiredaction keycloakauthenticationflow keycloakauthenticationexecution keycloakclientflowbinding; do
  waitfor 60 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/name=krateo-keycloak-realm --timeout=5s \
    && pass "$t Ready" || { fail "$t not Ready"; dump_crs $t.keycloak.ogen.krateo.io; }
done
kc -n $NS get keycloakclientflowbinding -o json | jq -e '[.items[]|select(.metadata.annotations["krateo.io/external-create-pending"] != null)]|length==0' >/dev/null \
  && pass "no krateo.io/external-create-pending annotation remains on the binding" || fail "the binding still carries krateo.io/external-create-pending"
kc -n $NS get oidcconfig keycloak -o name > /dev/null 2>&1 && pass "chart rendered the OIDCConfig" || fail "no OIDCConfig named keycloak"

step "test fixtures: users, identity provider"
kc -n $NS apply -f $HERE/fixtures/keycloak.yaml >/dev/null && pass "fixtures applied" || fail "fixtures not applied"
for t in keycloakuser keycloakidentityprovider; do
  waitfor 60 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/part-of=stepup-ladder-e2e --timeout=5s \
    && pass "$t fixtures Ready" || { fail "$t fixtures not Ready"; dump_crs $t.keycloak.ogen.krateo.io; }
done

step "users[].groups: identity-lifecycle $ILV (released charts) and a realm released from THIS chart with declared users"
UG_REALM=usergroups UG_USER=ug-member UG_CONTROL=ug-control UG_REL=user-groups
hm install identity-lifecycle-crds ./identity-lifecycle-crds-$ILV.tgz -n $NS > $WK/il1.log 2>&1 && pass "identity-lifecycle-crds $ILV" || { fail "identity-lifecycle-crds"; tail $WK/il1.log; exit 1; }
cat > $WK/ug-values.yaml <<YAML
realm:
  name: $UG_REALM
configuration:
  name: $UG_REL-admin
parentClient:
  redirectUris:
    - $PORTAL_REDIRECT
emailActionsClient:
  enabled: false
oidcConfig:
  enabled: false
userProfile:
  enabled: false
identityLifecycle:
  enabled: true
  baseURL: $KC_SVC
  # This run is about the ladder and users; Keycloak 26.6.3 has no kc-admin-api scope (see hack/e2e/admin-api-scope.sh).
  extraDefaultClientScopes: []
users:
  - username: $UG_USER
    firstName: Group
    lastName: Member
    email: $UG_USER@example.test
    emailVerified: true
    groups:
      - tenants
      - devs
  - username: $UG_CONTROL
    firstName: Group
    lastName: Control
    email: $UG_CONTROL@example.test
    emailVerified: true
identityProviders:
  - alias: upstream-oidc
    providerId: oidc
    firstBrokerLoginFlowAlias: first broker login
    displayName: Upstream (OIDC)
    syncMode: FORCE
    clientSecretRef:
      name: ug-idp-client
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
        group: tenants
        claims:
          - key: groups
            value: team-a
  - alias: upstream-saml
    providerId: saml
    firstBrokerLoginFlowAlias: first broker login
    saml:
      entityId: https://keycloak.example.invalid/realms/usergroups
      idpEntityId: https://idp.example.invalid/saml
      singleSignOnServiceUrl: https://idp.example.invalid/saml/sso
      validateSignature: false
YAML
# identityProviders[]: the oidc client credential is a Secret in the release namespace (generated here, never printed), referenced by name and key.
kc -n $NS create secret generic ug-idp-client --from-literal=clientSecret="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)" >/dev/null && pass "client secret for the brokered provider created" || { fail "client secret for the brokered provider"; exit 1; }
# The same values with devs removed from the user's list: the update path.
sed '/^      - devs$/d' $WK/ug-values.yaml > $WK/ug-values-nodevs.yaml
! grep -q '^      - devs$' $WK/ug-values-nodevs.yaml && grep -q '^      - tenants$' $WK/ug-values-nodevs.yaml || { fail "ug values edit"; exit 1; }
hm install $UG_REL $WK/chart-on -n $NS -f $WK/ug-values.yaml > $WK/ug1.log 2>&1 && pass "krateo-keycloak-realm release $UG_REL (users[].groups)" || { fail "chart release $UG_REL"; tail -20 $WK/ug1.log; exit 1; }
kc -n $NS get groupmemberships.identity.krateo.io -o name | wc -l | tr -d ' ' | grep -qx 2 && pass "chart rendered 2 GroupMemberships" || fail "chart did not create 2 GroupMemberships"
waitfor 60 kc -n $NS wait --for=condition=Ready keycloakrealm.keycloak.ogen.krateo.io/$UG_REALM --timeout=5s && pass "realm $UG_REALM Ready" || { fail "realm $UG_REALM not Ready"; dump_crs keycloakrealm.keycloak.ogen.krateo.io; }
waitfor 60 kc -n $NS wait --for=condition=Ready keycloakgroup.keycloak.ogen.krateo.io,keycloakuser.keycloak.ogen.krateo.io,keycloakclient.keycloak.ogen.krateo.io,keycloakserviceaccountrolemapping.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$UG_REL --timeout=5s \
  && pass "groups, users, identity-lifecycle client and its role mapping Ready" || { fail "user-groups realm objects not Ready"; dump_crs keycloakgroup.keycloak.ogen.krateo.io keycloakuser.keycloak.ogen.krateo.io keycloakclient.keycloak.ogen.krateo.io keycloakserviceaccountrolemapping.keycloak.ogen.krateo.io; }
waitfor 60 kc -n $NS get secret identity-lifecycle-idp && pass "identity-lifecycle-idp Secret exists (ESO)" || { fail "identity-lifecycle-idp Secret missing"; kc -n $NS get externalsecret; exit 1; }
# The controller reads the client Secret straight from the API server: grant exactly that Secret through secretRefs (the preferred grant).
hm install identity-lifecycle ./identity-lifecycle-$ILV.tgz -n $NS \
  --set "identityProvider.secretRefs[0].namespace=$NS" --set "identityProvider.secretRefs[0].name=identity-lifecycle-idp" > $WK/il2.log 2>&1 \
  && pass "identity-lifecycle $ILV (secretRefs: identity-lifecycle-idp)" || { fail "identity-lifecycle chart"; tail $WK/il2.log; exit 1; }
kc -n $NS rollout status deploy/identity-lifecycle-controller --timeout=300s >/dev/null && pass "identity-lifecycle controller Ready" || { fail "identity-lifecycle controller not Ready"; kc -n $NS get pods; kc -n $NS logs deploy/identity-lifecycle-controller --tail=40; exit 1; }

step "realm.smtp.credentialsSecret.externalSecret: (1) from nothing, (2) taking over a hand-made Secret (ESO $ESOV, kubernetes provider; values never printed)"
# The source: one Secret in this namespace read through a SecretStore of ESO's kubernetes provider (no external service).
printf '%s\n' "user=$(openssl rand -hex 8)" "pass=$(openssl rand -hex 16)" | kc -n $NS create secret generic smtp-es-src --from-env-file=/dev/stdin >/dev/null \
  && pass "ESO source Secret smtp-es-src created" || { fail "ESO source Secret"; exit 1; }
kc -n $NS apply -f - >/dev/null <<YAML && pass "SecretStore smtp-es-store (kubernetes provider) and its RBAC applied" || { fail "SecretStore smtp-es-store"; exit 1; }
apiVersion: v1
kind: ServiceAccount
metadata: {name: smtp-es-reader}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: smtp-es-reader}
rules:
  - apiGroups: [""]
    resources: [secrets]
    resourceNames: [smtp-es-src]
    verbs: [get, list, watch]
  - apiGroups: [authorization.k8s.io]
    resources: [selfsubjectrulesreviews]
    verbs: [create]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: smtp-es-reader}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: smtp-es-reader}
subjects:
  - {kind: ServiceAccount, name: smtp-es-reader, namespace: $NS}
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: smtp-es-store}
spec:
  provider:
    kubernetes:
      remoteNamespace: $NS
      server:
        caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt}
      auth:
        serviceAccount: {name: smtp-es-reader}
YAML
waitfor 60 kc -n $NS wait --for=condition=Ready secretstore/smtp-es-store --timeout=5s && pass "SecretStore smtp-es-store Ready" || { fail "SecretStore not Ready"; kc -n $NS get secretstore smtp-es-store -o jsonpath='{.status.conditions}'; }
# A value of a Secret key, compared without printing it.
sv() { kc -n $NS get secret "$1" -o json | jq -r --arg k "$2" '.data[$k] // empty' ; }
same() { [ -n "$(sv "$1" "$2")" ] && [ "$(sv "$1" "$2")" = "$(sv "$3" "$4")" ]; }
smtp_es_values() { # name  [extra --set ...]; basic auth to mailpit, the credentials Secret named $1
  local n=$1; shift
  cat > $WK/$n.yaml <<YAML
realm:
  smtp:
    enabled: true
    host: mailpit.$NS.svc.cluster.local
    port: "1025"
    from: keycloak@example.test
    auth: "true"
    starttls: "false"
    ssl: "false"
    authType: basic
    credentialsSecret:
      name: $n
YAML
}
ES_SET=(--set realm.smtp.credentialsSecret.externalSecret.enabled=true --set realm.smtp.credentialsSecret.externalSecret.secretStoreRef.kind=SecretStore
  --set realm.smtp.credentialsSecret.externalSecret.secretStoreRef.name=smtp-es-store
  --set realm.smtp.credentialsSecret.externalSecret.username.key=smtp-es-src --set realm.smtp.credentialsSecret.externalSecret.username.property=user
  --set realm.smtp.credentialsSecret.externalSecret.password.key=smtp-es-src --set realm.smtp.credentialsSecret.externalSecret.password.property=pass
  --set realm.smtp.credentialsSecret.externalSecret.refreshInterval=10s)
# (1) from nothing: no Secret exists; the chart renders the ExternalSecret; the Secret appears with the right keys; the realm is Ready.
smtp_es_values smtp-es-new
theme_realm smtp-es-new smtpes1 -f $WK/smtp-es-new.yaml "${ES_SET[@]}"
waitfor 60 kc -n $NS get secret smtp-es-new && pass "(1) Secret smtp-es-new produced by ESO" || { fail "(1) Secret smtp-es-new missing"; kc -n $NS get externalsecret smtp-es-new -o jsonpath='{.status.conditions}'; }
[ "$(kc -n $NS get secret smtp-es-new -o json | jq -c '.data|keys')" = '["password","username"]' ] && pass "(1) the Secret has exactly the keys username and password (authType basic)" || fail "(1) unexpected keys in smtp-es-new"
same smtp-es-new username smtp-es-src user && same smtp-es-new password smtp-es-src pass && pass "(1) the values equal the source's (compared, not printed)" || fail "(1) values differ from the source"
kc -n $NS get secret smtp-es-new -o json | jq -e '[.metadata.ownerReferences[]?|select(.kind=="ExternalSecret")]|length==1' >/dev/null && pass "(1) the Secret is owned by the ExternalSecret" || fail "(1) no ExternalSecret owner reference"
kc -n $NS get externalsecret smtp-es-new -o json | jq -e '.metadata.annotations["helm.sh/resource-policy"]=="keep"' >/dev/null && pass "(1) the ExternalSecret carries helm.sh/resource-policy: keep" || fail "(1) no keep annotation"
# control: a different source value is not equal (the comparison can fail)
printf 'other-%s' "$(openssl rand -hex 8)" | kc -n $NS create secret generic smtp-es-ctl --from-file=user=/dev/stdin >/dev/null
same smtp-es-ctl user smtp-es-src user && fail "(1) control: a different value compared equal" || pass "(1) control: the comparison tells a different value apart"
# (2) takeover: a hand-made Secret with other values exists first; the release runs with the option OFF (realm Ready on it),
# then the option is switched on with helm upgrade.
{ printf 'username=hand-%s\n' "$(openssl rand -hex 8)"; printf 'password=hand-%s\n' "$(openssl rand -hex 16)"; } | kc -n $NS create secret generic smtp-es-take --from-env-file=/dev/stdin >/dev/null \
  && pass "(2) hand-made Secret smtp-es-take created" || { fail "(2) hand-made Secret"; exit 1; }
UID0=$(kc -n $NS get secret smtp-es-take -o jsonpath='{.metadata.uid}')
smtp_es_values smtp-es-take
theme_realm smtp-es-take smtpes2 -f $WK/smtp-es-take.yaml
same smtp-es-take username smtp-es-src user && fail "(2) the hand-made Secret already equals the source" || pass "(2) before: the hand-made values differ from the source"
hm upgrade smtp-es-take $WK/chart-on -n $NS --reuse-values "${ES_SET[@]}" > $WK/smtp-es-take-up.log 2>&1 \
  && pass "(2) helm upgrade with externalSecret.enabled" || { fail "(2) upgrade"; tail -20 $WK/smtp-es-take-up.log; }
waitfor 60 same smtp-es-take username smtp-es-src user && same smtp-es-take password smtp-es-src pass && pass "(2) the Secret now holds the source's values" || { fail "(2) the Secret was not updated"; kc -n $NS get externalsecret smtp-es-take -o jsonpath='{.status.conditions}'; }
[ "$(kc -n $NS get secret smtp-es-take -o jsonpath='{.metadata.uid}')" = "$UID0" ] && pass "(2) same Secret UID (updated in place, not recreated)" || fail "(2) the Secret was recreated"
kc -n $NS get secret smtp-es-take -o json | jq -e '[.metadata.ownerReferences[]?|select(.kind=="ExternalSecret")]|length==1' >/dev/null && pass "(2) the owner reference is set" || fail "(2) no owner reference after takeover"
waitfor 60 kc -n $NS wait --for=condition=Ready keycloakrealm.keycloak.ogen.krateo.io/smtpes2 --timeout=5s && pass "(2) realm smtpes2 still Ready" || { fail "(2) realm not Ready after takeover"; dump_crs keycloakrealm.keycloak.ogen.krateo.io; }
waitfor 60 kc -n $NS wait --for=condition=Ready keycloakrealm.keycloak.ogen.krateo.io/smtpes1 --timeout=5s && pass "(1) realm smtpes1 Ready" || { fail "(1) realm not Ready"; dump_crs keycloakrealm.keycloak.ogen.krateo.io; }

step "port-forwards, acceptance"
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
pf -n keycloak-system svc/keycloak-service 18080:8080 &
pf -n $NS svc/authn 18082:8082 &
pf -n $NS svc/mailpit 18025:8025 &
waitfor 30 curl -sf http://127.0.0.1:18080/realms/krateo/.well-known/openid-configuration && pass "Keycloak reachable through the port-forward" || fail "Keycloak not reachable"
waitfor 30 curl -sf http://127.0.0.1:18082/strategies && pass "authn reachable through the port-forward" || fail "authn not reachable"
export UG_REALM UG_USER UG_CONTROL
export KUBECONFIG=$KCFG NS KC_URL=http://127.0.0.1:18080 AUTHN_URL=http://127.0.0.1:18082 MAIL_URL=http://127.0.0.1:18025 \
       REALM=krateo THEMED_REALM=$THEMED_REALM CONTROL_REALM=$CONTROL_REALM CLIENT_ID=krateo-portal REDIRECT_URI="$PORTAL_REDIRECT" FLOW_ALIAS=$FLOW_ALIAS OIDC_CONFIG=keycloak
step "identityProviders[]: the providers and their mapper are Ready and listed by Keycloak"
IDP_REL=$UG_REL python3 -I -u $HERE/identity-providers.py 2>&1 | tee $OUT/identity-providers.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "identityProviders[]" || fail "identityProviders[]"

step "users[].groups: membership in Keycloak, then devs removed from values"
python3 -I -u $HERE/user-groups.py before 2>&1 | tee $OUT/user-groups.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "users[].groups before the upgrade" || fail "users[].groups before the upgrade"
hm upgrade $UG_REL $WK/chart-on -n $NS -f $WK/ug-values-nodevs.yaml > $WK/ug2.log 2>&1 && pass "helm upgrade $UG_REL with devs removed" || { fail "helm upgrade $UG_REL"; tail -20 $WK/ug2.log; }
python3 -I -u $HERE/user-groups.py after 2>&1 | tee -a $OUT/user-groups.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "users[].groups after the upgrade" || fail "users[].groups after the upgrade"
step "identityProviders[]: removing the mapper, then the SAML provider, from values removes them from Keycloak"
python3 - $WK/ug-values-nodevs.yaml $WK/ug-values-nomapper.yaml $WK/ug-values-nosaml.yaml <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
oidc = [p for p in v["identityProviders"] if p["alias"] == "upstream-oidc"][0]
saml = [p for p in v["identityProviders"] if p["alias"] == "upstream-saml"][0]
oidc["mappers"] = []
v["identityProviders"] = [oidc, saml]
yaml.safe_dump(v, open(sys.argv[2], "w"), default_flow_style=False)
v["identityProviders"] = [oidc]
yaml.safe_dump(v, open(sys.argv[3], "w"), default_flow_style=False)
PY
hm upgrade $UG_REL $WK/chart-on -n $NS -f $WK/ug-values-nomapper.yaml > $WK/ug3.log 2>&1 && pass "helm upgrade $UG_REL with the mapper removed" || { fail "helm upgrade $UG_REL (mapper removed)"; tail -20 $WK/ug3.log; }
IDP_REL=$UG_REL python3 -I -u $HERE/identity-providers.py mapper-removed 2>&1 | tee -a $OUT/identity-providers.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "mapper removed from Keycloak" || fail "mapper removed from Keycloak"
hm upgrade $UG_REL $WK/chart-on -n $NS -f $WK/ug-values-nosaml.yaml > $WK/ug4.log 2>&1 && pass "helm upgrade $UG_REL with the SAML provider removed" || { fail "helm upgrade $UG_REL (saml removed)"; tail -20 $WK/ug4.log; }
IDP_REL=$UG_REL python3 -I -u $HERE/identity-providers.py saml-removed 2>&1 | tee -a $OUT/identity-providers.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "SAML provider removed from Keycloak" || fail "SAML provider removed from Keycloak"
if [ $FAILS != 0 ]; then kc -n $NS get groupmemberships.identity.krateo.io -o json | jq -r '.items[]|.metadata.name+" "+(.spec.group)+" "+((.status // {})|tostring|.[0:600])'; kc -n $NS logs deploy/identity-lifecycle-controller --tail=80; fi

step "acceptance"
timeout 1200 python3 -I -u $HERE/acceptance.py 2>&1 | tee $OUT/accept.log
[ "${PIPESTATUS[0]}" = 0 ] && pass "acceptance" || fail "acceptance"
echo "SUMMARY FAILS=$FAILS $(now)"
exit $FAILS
