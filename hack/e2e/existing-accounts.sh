#!/usr/bin/env bash
# Kind end-to-end of identityProviders[].existingAccounts against a real Keycloak: a person who signs in through an identity provider for the first time,
# and a name or an address that belongs to an existing account. Two realms of one Keycloak: "upstream" (the provider, a test fixture made through the admin API)
# and "down" (the realm under test, made by THIS chart from the working tree). Two providers (OIDC and SAML) and one more OIDC provider that writes names and
# addresses with capital letters. The browser's exchange is played with an HTTP client and one cookie jar per browser (hack/e2e/existing-accounts.py); mails
# are read from a sink (mailpit).
#
#   OASGEN_VERSION=1.17.0 KC_CHART_VERSION=0.10.0 [LADDER=0] hack/e2e/existing-accounts.sh
#
# Arms, run one after the other on the same realm by helm upgrade:
#   K  Keycloak's own "first broker login", trustEmail true            F  the same, trustEmail false
#   R  identityProviders[].existingAccounts: refuse, trustEmail false, provider syncMode IMPORT, group mappers FORCE
# After the rows of R, one provider is paused (enabled: false) and enabled again: a person who signed in through it is refused in between and comes back as the same account.
# Rows (docs in hack/e2e/existing-accounts.py): a a new person; b the same address; c the same name (and capital letters); d a name that is an address and the reverse;
#   x (R, P) the same person through the OIDC and the SAML provider with one address, both directions: the second sign-in is refused, the first account stays;
#   e (K, F) level 2 after a link; f the provider changes name, first name and address, and groups; g the switch K -> R and back by helm upgrade, with sign-ins while it
#   happens; and the uninstall. The rows of K and F print FACT lines; the rows of R print PASS or FAIL, and the exit status is the number of FAIL lines.
# LADDER=1 (default) runs the realm with stepUpLadder.realmFlow (the flow after every sign-in through a provider is then in use); LADDER=0 without it.
# Every credential is generated inside this script and never printed.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.89.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93} KCCHARTV=${KC_CHART_VERSION:-0.10.0} KOGV=${KOG_VERSION:-0.36.0} ESOV=${ESO_VERSION:-2.15.0}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-existing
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
REALM=down
UP=upstream
# The upstream realm is served under its own host name (a second Service of the same Keycloak), so the realm under test, in the same
# Keycloak, reaches it on a URL that resolves inside the cluster.
UPSTREAM_URL=http://upstream-idp.keycloak-system.svc.cluster.local:8080
CALLBACK=http://127.0.0.1:65500/callback
PF_PID=
PF_PID2=
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  [ -n "$PF_PID2" ] && kill "$PF_PID2" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,keycloakrealm,keycloakidentityprovider,keycloakidentityprovidermapper,keycloakauthenticationflow,keycloakauthenticationexecution -o yaml 2>&1 | sed -E 's/(password|secret|signingCertificate)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(identityprovider|identityprovidermapper|authenticationflow|authenticationexecution|realm)-controller$'); do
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
pull oci://ghcr.io/external-secrets/charts/external-secrets $ESOV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
# The published realm chart an installation updates from (arm K0).
PUBV=${PUBLISHED_VERSION:-0.31.0}
pull oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm $PUBV
# This chart (the working tree), packaged from a COPY so the CHART_VERSION placeholder is stamped without touching the tree.
cp -R "$CHART" $WK/realm-src
sed -i.bak "s/CHART_VERSION/0.0.0-ci/g" $WK/realm-src/Chart.yaml && rm -f $WK/realm-src/Chart.yaml.bak
hm package $WK/realm-src -d $WK/pull > /dev/null && echo "krateo-keycloak-realm 0.0.0-ci (this checkout $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null))" | tee -a $OUT/versions.txt

step "namespaces, ESO"
kc create ns krateo-system >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets $ESOV" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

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
waitfor 60 kc get crd keycloakauthenticationexecutions.keycloak.ogen.krateo.io && pass "KeycloakAuthenticationExecution CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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




LADDER=${LADDER:-1}
KC_PORT_MAIL=18025
step "mail sink (mailpit): the realm's smtp points at it"
kc -n $NS apply -f $HERE/fixtures/mailpit.yaml >/dev/null
kc -n $NS rollout status deploy/mailpit --timeout=300s >/dev/null && pass "mailpit" || { fail "mailpit"; kc -n $NS logs deploy/mailpit --tail=30 2>&1; exit 1; }
kc -n $NS port-forward svc/mailpit $KC_PORT_MAIL:8025 > $WK/pf2.log 2>&1 & PF_PID2=$!
waitfor 24 curl -fsS http://127.0.0.1:$KC_PORT_MAIL/api/v1/messages && pass "port-forward serves the mail sink" || { fail "port-forward mailpit"; exit 1; }
KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt
CHARTTGZ=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz
mkdir -p $WK/state && chmod 700 $WK/state
# The event types the realm saves are declared in the release's values (realm.events.types): the chart's own list and what the suite reads.
# A list in values replaces the chart's list, so the defaults are taken from the chart itself.
EVENT_TYPES_EXTRA="IDENTITY_PROVIDER_FIRST_LOGIN_ERROR IDENTITY_PROVIDER_LOGIN_ERROR IDENTITY_PROVIDER_LINK_ACCOUNT_ERROR IDENTITY_PROVIDER_POST_LOGIN_ERROR IDENTITY_PROVIDER_RESPONSE_ERROR"
EVENT_TYPES=$( { hm show values $CHARTTGZ | awk '/^  events:/{e=1;next} e&&/^    types:/{t=1;next} t&&/^      - /{print $2;next} t&&/^ *#/{next} t{exit}'; printf '%s\n' $EVENT_TYPES_EXTRA; } | sort -u )
EVENT_TYPES_CSV=$(printf '%s' "$EVENT_TYPES" | paste -sd, -)
[ "$(printf '%s\n' "$EVENT_TYPES" | wc -l)" -gt 6 ] && pass "event types declared: $(printf '%s\n' "$EVENT_TYPES" | wc -l)" || { fail "event types: the chart's defaults were not read ($EVENT_TYPES_CSV)"; exit 1; }
kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-id}' | base64 -d > $WK/boot-id
kc -n keycloak-system get secret keycloak-bootstrap-service -o jsonpath='{.data.client-secret}' | base64 -d > $WK/boot-secret
chmod 600 $WK/boot-id $WK/boot-secret
pyenv() { # the scenario script's environment, then its arguments
  env LOCAL=$LOCAL PUBLIC=$KC_PUBLIC_URL UPSTREAM_URL=$UPSTREAM_URL MAIL=http://127.0.0.1:$KC_PORT_MAIL EVENT_TYPES=$EVENT_TYPES_CSV OFF="${OFF:-}" STATE=$WK/state CALLBACK=$CALLBACK REALM=$REALM LADDER=$LADDER KCVER=$KCVER \
    BOOT_ID_FILE=$WK/boot-id BOOT_SECRET_FILE=$WK/boot-secret PAGES=$OUT/pages python3 -I -u "$HERE/existing-accounts.py" "$@"
}
count_out() { # count_out LABEL: print what a scenario command printed, count its FAIL lines, a missing SUMMARY line is a failure
  cat $WK/py-$1.out | tee -a $OUT/scenarios.log
  FAILS=$((FAILS + $(grep -c '^FAIL' $WK/py-$1.out || true)))
  grep -q '^SUMMARY' $WK/py-$1.out || fail "$1: no verdict (the scenario script crashed)"
}
run_py() { # run_py LABEL ARGS...: one scenario command
  local l=$1; shift
  pyenv "$@" > $WK/py-$l.out 2>&1
  count_out $l
}
: > $OUT/scenarios.log

step "the upstream realm (a test fixture): groups, two OIDC clients, one SAML client; the clients' secrets go into Secrets by reference"
kc -n keycloak-system get svc keycloak-service -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"upstream-idp"},spec:{selector:.spec.selector,ports:[{port:8080,targetPort:.spec.ports[0].targetPort}]}}' | kc -n keycloak-system apply -f - >/dev/null \
  && pass "Service upstream-idp created (same pods as keycloak-service)" || { fail "Service upstream-idp"; exit 1; }
run_py upstream upstream-setup
[ "$(curl -fsS "$LOCAL/realms/upstream/.well-known/openid-configuration" | jq -r .issuer)" = "$UPSTREAM_URL/realms/upstream" ] && pass "upstream issuer is $UPSTREAM_URL/realms/upstream (frontendUrl)" || fail "upstream issuer differs"
kc -n $NS create secret generic upstream-oidc-client --from-file=clientSecret=$WK/state/up-secret-oidc >/dev/null && pass "Secret upstream-oidc-client" || fail "Secret upstream-oidc-client"
kc -n $NS create secret generic upstream-caps-client --from-file=clientSecret=$WK/state/up-secret-caps >/dev/null && pass "Secret upstream-caps-client" || fail "Secret upstream-caps-client"

# ---- the release under test --------------------------------------------------------------------------------------------------
# mkvalues ARM [back]: K, F or R; "back" is the way back from R: every provider names Keycloak's own flow again.
prefix_mapper() { # arm P: the user name mapper that gives each person the name "<alias>-<name at the provider>" (IMPORT: made once)
  [ "$arm" = P ] || return 0
  printf '      - name: local-name\n        type: %s\n        syncMode: IMPORT\n        config:\n          template: "%s"\n          target: LOCAL\n' "$1" "$2"
}
off_line() { case " ${OFF:-} " in *" $1 "*) echo '    enabled: false';; esac; }  # the providers listed in OFF are disabled
mkvalues() {
  local arm=$1 back=${2:-} trust sync fo ft
  case $arm in K|K0) trust=true sync=FORCE;; F) trust=false sync=FORCE;; R|P) trust=false sync=IMPORT;; esac
  if [ "$arm" = K0 ]; then fo=''; ft=''   # the published chart, an installation without a line about the first sign-in
  elif [ "$arm" = R ] || [ "$arm" = P ]; then fo='    existingAccounts: refuse'; ft=$fo
  else fo='    firstBrokerLoginFlowAlias: first broker login'; ft=$fo; fi
  cat <<YAML
realm:
  name: $REALM
  smtp:
    enabled: true
    host: mailpit.$NS.svc.cluster.local
    port: "1025"
    from: keycloak@example.com
    auth: "false"
    starttls: "false"
    ssl: "false"
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
  bruteForce:
    enabled: true
    failureFactor: 3
    waitIncrementSeconds: 60
    maxFailureWaitSeconds: 120
  events:
    types:
$(printf '      - %s\n' $EVENT_TYPES)
configuration:
  name: keycloak-admin
oidcConfig:
  enabled: false
userProfile:
  enabled: false
emailActionsClient:
  enabled: false
parentClient:
  enabled: true
  clientId: downstream-app
  name: Downstream application
  redirectUris:
    - $CALLBACK
groups:
  - name: alpha
  - name: beta
YAML
  case $arm$back in R|P) printf 'accountLinking:\n  selfService: false\n';; Kback) printf 'accountLinking:\n  selfService: true\n';; esac
  [ "$LADDER" = 1 ] && cat <<YAML
stepUpLadder:
  enabled: true
  realmFlow: true
YAML
  cat <<YAML
identityProviders:
  - alias: up-oidc
    providerId: oidc
$(off_line up-oidc)
    trustEmail: $trust
    syncMode: $sync
$fo
    clientSecretRef:
      name: upstream-oidc-client
      key: clientSecret
    oidc:
      clientId: downstream-broker
      clientAuthMethod: client_secret_post
      issuer: $UPSTREAM_URL/realms/upstream
      authorizationUrl: $UPSTREAM_URL/realms/upstream/protocol/openid-connect/auth
      tokenUrl: $UPSTREAM_URL/realms/upstream/protocol/openid-connect/token
      jwksUrl: $UPSTREAM_URL/realms/upstream/protocol/openid-connect/certs
      useJwksUrl: true
      validateSignature: true
      defaultScope: openid email profile
    mappers:
      - name: team-a-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: alpha
        claims:
          - key: groups
            value: team-a
      - name: team-b-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: beta
        claims:
          - key: groups
            value: team-b
$(prefix_mapper oidc-username-idp-mapper '${ALIAS}-${CLAIM.preferred_username}')
  - alias: up-saml
    providerId: saml
$(off_line up-saml)
    trustEmail: $trust
    syncMode: $sync
$ft
    saml:
      entityId: $KC_PUBLIC_URL/realms/$REALM
      idpEntityId: $UPSTREAM_URL/realms/upstream
      singleSignOnServiceUrl: $UPSTREAM_URL/realms/upstream/protocol/saml
      validateSignature: true
      wantAuthnRequestsSigned: false
      postBindingAuthnRequest: true
      postBindingResponse: true
      nameIDPolicyFormat: urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified
      principalType: SUBJECT
    config:
      useMetadataDescriptorUrl: "true"
      metadataDescriptorUrl: $UPSTREAM_URL/realms/upstream/protocol/saml/descriptor
    mappers:
      - name: team-a-to-group
        type: saml-advanced-group-idp-mapper
        syncMode: FORCE
        group: alpha
        attributes:
          - key: groups
            value: team-a
      - name: team-b-to-group
        type: saml-advanced-group-idp-mapper
        syncMode: FORCE
        group: beta
        attributes:
          - key: groups
            value: team-b
      - name: import-email
        type: saml-user-attribute-idp-mapper
        syncMode: INHERIT
        config:
          attribute.name: email
          user.attribute: email
      - name: import-firstName
        type: saml-user-attribute-idp-mapper
        syncMode: INHERIT
        config:
          attribute.name: firstName
          user.attribute: firstName
      - name: import-lastName
        type: saml-user-attribute-idp-mapper
        syncMode: INHERIT
        config:
          attribute.name: lastName
          user.attribute: lastName
$(prefix_mapper saml-username-idp-mapper '${ALIAS}-${NAMEID}')
  - alias: up-caps
    providerId: oidc
    trustEmail: $trust
    syncMode: $sync
$ft
    clientSecretRef:
      name: upstream-caps-client
      key: clientSecret
    oidc:
      clientId: caps-broker
      clientAuthMethod: client_secret_post
      issuer: $UPSTREAM_URL/realms/upstream
      authorizationUrl: $UPSTREAM_URL/realms/upstream/protocol/openid-connect/auth
      tokenUrl: $UPSTREAM_URL/realms/upstream/protocol/openid-connect/token
      jwksUrl: $UPSTREAM_URL/realms/upstream/protocol/openid-connect/certs
      useJwksUrl: true
      validateSignature: true
      defaultScope: openid
    mappers:
      - name: team-a-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: alpha
        claims:
          - key: groups
            value: team-a
$(prefix_mapper oidc-username-idp-mapper '${ALIAS}-${CLAIM.preferred_username}')
YAML
}
live_ready() { # every KOG object of the release (not the *Configuration kinds, which carry no condition) HAS Ready=True; the list must hold the realm
  hm get manifest ea -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -e '[.items[] | select((.apiVersion | test("^keycloak[.]ogen[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not))] | (length > 0) and any(.[]; .kind == "KeycloakRealm") and all(.[]; ([(.status.conditions // [])[] | select(.type == "Ready")][0].status) == "True")' >/dev/null
}
not_ready_names() { hm get manifest ea -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq -r '.items[] | select((.apiVersion | test("^keycloak[.]ogen[.]krateo[.]io/")) and (.kind | endswith("Configuration") | not)) | select(([(.status.conditions // [])[] | select(.type == "Ready")][0].status) != "True") | .kind + "/" + .metadata.name'; }
all_ready() { # all_ready LABEL
  until_cmd 240 5 live_ready && pass "$1: every object of the release is Ready ($(hm get manifest ea -n $NS | kc -n $NS get -f - -o json 2>/dev/null | jq '[.items[] | select(.kind | endswith("Configuration") | not)] | length') objects)" \
    || { fail "$1: not Ready: $(not_ready_names | tr '\n' ' ')"; }
}
same_as_published() { # rows b before and after the update: the same answers (names and numbers left out), and enough of them
  # Per run of rows b under Keycloak's own flow: two providers with b1 (8 facts) and b2 (9 facts) each and one with b-capitals (3 facts) = 37; fewer than MIN means a run that ended early.
  local f='\] b(1|2|-capitals)[ :]' min=30 n0 n1 c0 c1
  n0=$(grep '^FACT' $WK/py-rows-K0.out | grep -E "$f" | sed -E 's/\bk0-/k-/g; s/\[K0\//[K\//g; s/[0-9]+/N/g')
  n1=$(grep '^FACT' $WK/py-rows-K.out | grep -E "$f" | sed -E 's/[0-9]+/N/g')
  c0=$(printf '%s\n' "$n0" | grep -c . || true); c1=$(printf '%s\n' "$n1" | grep -c . || true)
  echo "facts of rows b compared: published chart $PUBV $c0, this chart $c1 (at least $min expected, 37 calculated)"
  [ "$c0" -ge $min ] && [ "$c1" -ge $min ] && [ "$n0" = "$n1" ] && pass "update from the published chart $PUBV with only the line added: rows b answer the same ($c0 facts on each side)" \
    || { fail "update from the published chart $PUBV: rows b answer differently or too few facts ($c0 and $c1)"; diff <(printf '%s\n' "$n0") <(printf '%s\n' "$n1") | head -20; }
}
events_stable() { # a new pass of the realm controller finds the realm as declared: no update of the realm, the event types still held
  local d u0 p0 u1 p1 t=0 up='External resource is up to date' upd='Successfully requested update of external resource'
  d=$(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-realm-controller$' | head -1)
  [ -n "$d" ] || { fail "events: the realm controller deployment was not found"; return; }
  cnt() { kc -n $NS logs $d --tail=-1 2>/dev/null | grep -F '"kind":"KeycloakRealm"' | grep -cF -- "$1" || true; }
  p0=$(cnt "$up"); u0=$(cnt "$upd")
  until [ "$(cnt "$up")" -gt "$p0" ] || [ $t -ge 330 ]; do sleep 10; t=$((t+10)); done
  p1=$(cnt "$up"); u1=$(cnt "$upd")
  [ "$p1" -gt "$p0" ] && pass "events: the realm controller passed again ('$up' $p0 -> $p1, $t s)" || fail "events: no new pass of the realm controller within $t s"
  [ "$u1" = "$u0" ] && pass "events: no update of the realm in that pass ($u0 -> $u1)" || fail "events: the realm controller updated the realm ($u0 -> $u1 update lines)"
  run_py events-held events-held
}
arm() { # arm LABEL ARM [back]: helm install or upgrade to the arm's values, everything Ready, Keycloak holds it
  local label=$1 a=$2 back=${3:-} chart=${ARM_CHART:-$CHARTTGZ}
  mkvalues $a $back > $WK/vals-$label.yaml
  if hm status ea -n $NS >/dev/null 2>&1; then hm upgrade ea $chart -n $NS -f $WK/vals-$label.yaml > $WK/h-$label.log 2>&1; else hm install ea $chart -n $NS -f $WK/vals-$label.yaml > $WK/h-$label.log 2>&1; fi \
    && pass "release ea: arm $label" || { fail "release ea arm $label"; tail -20 $WK/h-$label.log; exit 1; }
  all_ready "arm $label"
  run_py await-$label await $a
}

step "arm K0: the published chart $PUBV, providers without a line about the first sign-in (what Keycloak does when no flow is named)"
ARM_CHART=$WK/pull/krateo-keycloak-realm-$PUBV.tgz arm K0 K0
run_py idp-flow-K0 idp-flow
run_py rows-K0 rows K0 b
step "arm K: the update from the published chart to this one, adding only the line firstBrokerLoginFlowAlias: first broker login"
arm K K
run_py idp-flow-K idp-flow
run_py rows-K rows K
same_as_published
step "the event types stay: one more pass of the realm controller does not change them"
events_stable
step "arm F: the same with trustEmail false"
arm F F
run_py rows-F rows F
step "a confirmation mail is sent under Keycloak's own flow and not opened (rows mail)"
run_py mail-before mail-before
step "one provider is disabled, then the switch from F to R while sign-ins run (rows g)"
OFF=up-saml arm Fd F
pyenv g-window 240 > $WK/py-window.out 2>&1 &
WIN=$!
sleep 20
OFF=up-saml arm Rd R
wait $WIN
count_out window
step "the disabled provider is enabled after the mails have expired"
arm R R
run_py mail-refused mail-refused
step "arm R: existingAccounts refuse, trustEmail false, provider syncMode IMPORT, group mappers FORCE"
run_py g-switched g-switched
run_py rows-R rows R
step "a provider paused with enabled: false, then enabled again: the person's link stays, and they are in again as the same account"
run_py pause-before pause-before
OFF=up-oidc arm Rpause R
run_py pause-off pause-off
arm Runpause R
run_py pause-on pause-on
step "what the first sign-in does when the provider leaves out a detail"
run_py left-out-R left-out R
step "arm P: R plus a user name mapper that gives each person the name <alias>-<name at the provider>"
arm P P
run_py left-out-P left-out P
run_py rows-P rows P a b c d f k p x
# The row report of existing-accounts-cases.sh, through the same main loop (STRICT_ROWS=1, rows named): a row that applies nowhere in arm P ends with status 90 and
# the line NOTHING RAN; a row that applies ends with status 0 and RAN n checks. The second pass makes other people (NAME_SUFFIX); its FAIL lines count like any.
strict_py() { # strict_py LABEL WANT_STATUS WANT_LINE ROW: one named row, the status and a line of the report are checked
  local l=$1 want=$2 pat=$3; shift 3
  STRICT_ROWS=1 ROWS_NAMED=1 NAME_SUFFIX=-strict pyenv rows P "$@" > $WK/py-$l.out 2>&1; local rc=$?
  count_out $l
  if [ "$want" = 0 ]; then
    [ $rc -eq 0 ] || [ "$(grep -c '^FAIL' $WK/py-$l.out || true)" -gt 0 ] || fail "$l: the status is $rc, expected 0"
  else
    [ $rc -eq "$want" ] && pass "$l: the status is $want" || fail "$l: the status is $rc, expected $want"
  fi
  grep -Eq "$pat" $WK/py-$l.out && pass "$l: the report has a line like $pat" || fail "$l: the report has no line like $pat"
}
strict_py strict-nothing 90 '^NOTHING RAN: row i ' i
strict_py strict-ran 0 '^RAN [1-9][0-9]* checks: row a for ' a
step "the way back: every provider names Keycloak's own flow again"
arm back K back
run_py g-back g-back
step "uninstall: the providers and the flow go, the realm stays"
hm uninstall ea -n $NS > $WK/un.log 2>&1 && pass "helm uninstall ea" || { fail "uninstall"; tail $WK/un.log; }
run_py gone gone

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV ladder=$LADDER"
exit $FAILS
