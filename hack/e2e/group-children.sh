#!/usr/bin/env bash
# Kind end-to-end of groups[].children (KeycloakSubGroup) against a real Keycloak: THIS chart, from the working tree, installed with
# plain helm next to the full delegation stack and the published keycloak-config-kog chart that serves KeycloakSubGroup.
#
#   KC_CHART_VERSION=0.4.2  KOG_VERSION=0.27.0 hack/e2e/group-children.sh   # Keycloak 26.6.3
#   KC_CHART_VERSION=0.10.0 KOG_VERSION=0.27.0 hack/e2e/group-children.sh   # Keycloak 26.8.3
#
# Acceptance lines (PASS/FAIL), each positive with a control:
#   declare    tenants -> children [pre, test -> children [env]]: /tenants/test and /tenants/test/env exist exactly once with their attributes
#   adopt      /tenants/pre is made by hand BEFORE it is declared: the CR is Ready with the SAME id and its attributes unchanged;
#              control: /tenants/undeclared (hand-made, not declared) and two top-level groups keep their ids and attributes
#   keep       removing a child from values leaves its group in Keycloak (and its object in the cluster, helm.sh/resource-policy: keep);
#              deleting that object by hand leaves the group too (deletion-policy orphan); control: with deletionPolicy delete the same
#              deletion removes the group, so the annotation is what protected it
#   refusals   "/" in a name and a duplicate sibling fail helm with their messages and the key path; a valid input passes
# Every credential is generated inside this script and never printed. Exit status: the number of FAIL lines.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.10.0} KOGV=${KOG_VERSION:?KOG_VERSION (a keycloak-config-kog release serving KeycloakClientDefaultClientScope)}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-group-children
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
REALM=gc
PF_PID=
SG=keycloaksubgroup.keycloak.ogen.krateo.io
KG=keycloakgroup.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$SG,$KG -o yaml 2>&1 | sed -E 's/(password|secret)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | grep -E -- '-(subgroup|group|realm)-controller$'); do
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

step "keycloak-config-kog $KOGV (every kind; 0.27.0 serves KeycloakSubGroup)"
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_URL --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
kc -n $NS get restdefinitions -o json | jq -r '.items[] | .metadata.name as $n | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved") | "\($n) StatusFieldsResolved=\(.status)"'
kc -n $NS get restdefinitions -o json | jq -e '[.items[] | (.status.conditions // [])[] | select(.type == "StatusFieldsResolved" and .status != "True")] | length == 0' >/dev/null \
  && pass "no RestDefinition has StatusFieldsResolved=False" || fail "a RestDefinition has unresolved status fields"
waitfor 60 kc get crd keycloaksubgroups.keycloak.ogen.krateo.io && pass "KeycloakSubGroup CRD served" || { fail "CRDs missing"; kc get crd | grep -i keycloak; exit 1; }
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
# Strict Ready: at every poll of every wait, each KeycloakSubGroup is read once (Ready and status.found together, never torn). Ready=True while
# status.found is not true is a VIOLATION: a FAIL with oasgen >= 1.16.0 (STAMP_EXPECT=fixed), a labelled KNOWN-FAIL (oasgen#1282) before it.
RF_TOTAL=0; RF_BAD=0; RF_ABSENT=0
rf_sample() {
  local l
  l=$(kc -n $NS get $SG -o json 2>/dev/null | jq -r '.items[]? | [.metadata.name, ([.status.conditions[]? | select(.type=="Ready")][0].status // "none"), ((.status.found // "unset") | tostring)] | @tsv') || return 0
  while IFS=$'\t' read -r n r f; do
    [ -n "$n" ] || continue
    RF_TOTAL=$((RF_TOTAL+1)); [ "$f" != true ] && RF_ABSENT=$((RF_ABSENT+1))
    if [ "$r" = True ] && [ "$f" != true ]; then
      RF_BAD=$((RF_BAD+1))
      if [ "${STAMP_EXPECT:-}" = fixed ]; then echo "READY-SAMPLE $n ($(date -u +%H:%M:%SZ)): ready=$r found=$f VIOLATION (STAMP_EXPECT=fixed)"
      else echo "KNOWN-FAIL (oasgen#1282): READY-SAMPLE $n ($(date -u +%H:%M:%SZ)): ready=$r found=$f"; fi
    fi
  done <<< "$l"
}
until_cmd() { # until_cmd TRIES SLEEP CMD...: a poll, success on the first zero exit
  local t=$1 s=$2; shift 2
  for _ in $(seq 1 "$t"); do rf_sample; "$@" >/dev/null 2>&1 && return 0; sleep "$s"; done
  return 1
}
ready() { [ "$(kc -n $NS get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
gen() { openssl rand -hex 16 | tr -d '\n'; }
secret() { # secret NAME VALUE: the value goes in through stdin, never an argument or a log
  printf %s "$2" | kc -n $NS create secret generic "$1" --from-file=password=/dev/stdin >/dev/null
}



KCVER=$(curl -fsS -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/serverinfo" | jq -r .systemInfo.version)
echo "Keycloak server version: $KCVER" | tee -a $OUT/versions.txt

CHARTTGZ=$WK/pull/krateo-keycloak-realm-0.0.0-ci.tgz
GROUPS_BASE='[{"name":"tenants"},{"name":"bystander","attributes":{"owner":["chart"]}}]'
realm_helm() { # realm_helm install|upgrade GROUPS-JSON [extra helm args]: this chart, release gc
  local verb=$1 groups=$2; shift 2
  hm $verb gc $CHARTTGZ -n $NS --set realm.name=$REALM --set oidcConfig.enabled=false \
    --set 'parentClient.redirectUris[0]=https://portal.example.com/auth' --set-json "groups=$groups" "$@"
}
gp() { api GET "/group-by-path/$1"; }
gid() { gp "$1" | jq -r '.id // empty'; }
gattrs() { gp "$1" | jq -cS '.attributes // {}'; }
kids() { local i; i=$(gid "$1"); [ -n "$i" ] && api GET "/groups/$i/children?max=1000" | jq -c '[.[].name] | sort' || echo null; }
nkids() { kids "$1" | jq --arg n "$2" '[.[] | select(. == $n)] | length'; }
mkgroup() { # mkgroup PARENTPATH-or-"" NAME ATTRS-JSON
  local body; body=$(jq -nc --arg n "$2" --argjson a "$3" '{name:$n, attributes:$a}')
  if [ -z "$1" ]; then api POST /groups -d "$body" -o /dev/null; else api POST "/groups/$(gid "$1")/children" -d "$body" -o /dev/null; fi
}
has_group() { [ -n "$(gid "$1")" ]; }
sgcr() { kc -n $NS get $SG -o json | jq -r --arg p "$1" --arg n "$2" '[.items[] | select(.spec.parent == $p and .spec.name == $n)][0].metadata.name // empty'; }
sg_ready() { local c; c=$(sgcr "$1" "$2"); [ -n "$c" ] && ready $SG "$c"; }

step "release gc: the groups tenants and bystander (no children yet), then hand-made groups the chart does not declare"
realm_helm install "$GROUPS_BASE" > $WK/r1.log 2>&1 && pass "release gc installed (groups only)" || { fail "release gc"; tail -20 $WK/r1.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io gc && pass "realm gc Ready" || { fail "realm not Ready"; kc -n $NS get keycloakrealm; exit 1; }
until_cmd 120 5 ready $KG gc-tenants && until_cmd 60 5 ready $KG gc-bystander && pass "KeycloakGroups tenants and bystander Ready" || { fail "KeycloakGroups not Ready"; kc -n $NS get $KG; exit 1; }
[ "$(kc -n $NS get $SG -o name | wc -l | tr -d ' ')" = 0 ] && pass "no KeycloakSubGroup before children are declared" || fail "a KeycloakSubGroup exists"
mkgroup "" legacy '{"owner":["hand"]}'
mkgroup tenants pre '{"owner":["hand"]}'
mkgroup tenants undeclared '{"x":["1"]}'
TEN=$(gid tenants); BYS=$(gid bystander); LEG=$(gid legacy); PRE=$(gid tenants/pre); UND=$(gid tenants/undeclared)
BYS_A=$(gattrs bystander); LEG_A=$(gattrs legacy); UND_A=$(gattrs tenants/undeclared)
[ -n "$TEN" ] && [ -n "$BYS" ] && [ -n "$LEG" ] && [ -n "$PRE" ] && [ -n "$UND" ] && pass "setup: tenants, bystander, legacy, and hand-made /tenants/pre and /tenants/undeclared exist" || { fail "setup"; exit 1; }

step "a. declare: tenants -> children [pre, test -> children [env]]"
CHILDREN='[{"name":"tenants","children":[{"name":"pre"},{"name":"test","attributes":{"tier":["gold"]},"children":[{"name":"env","attributes":{"stage":["dev"]}}]}]},{"name":"bystander","attributes":{"owner":["chart"]}}]'
realm_helm upgrade "$CHILDREN" > $WK/r2.log 2>&1 && pass "helm upgrade with children" || { fail "upgrade with children"; tail -20 $WK/r2.log; exit 1; }
kc -n $NS get keycloaksubgroupconfiguration.keycloak.ogen.krateo.io keycloak-admin >/dev/null 2>&1 && pass "KeycloakSubGroupConfiguration rendered" || fail "no KeycloakSubGroupConfiguration"
[ "$(kc -n $NS get $SG -o name | wc -l | tr -d ' ')" = 3 ] && pass "exactly three KeycloakSubGroup objects" || fail "KeycloakSubGroup count $(kc -n $NS get $SG -o name | wc -l)"
# The three objects are created together, so env's first apply finds no /tenants/test and is a no-op; rest-dynamic-controller applies it again
# only at its resync (60 to 165 s measured), and oasgen <= 1.15.0 shows Ready=True for a moment right after that no-op while status.found is
# false (oasgen#1282). So the wait is on the REAL state (the group exists in Keycloak and the object reports found), never on Ready alone.
until_cmd 90 5 has_group tenants/test && until_cmd 90 5 has_group tenants/test/env && pass "/tenants/test and /tenants/test/env exist in Keycloak (waited for the group, not for Ready)" || { fail "a declared subgroup was not created within 450 s"; kc -n $NS get $SG -o json | jq -c '.items[]|{n:.metadata.name,s:.status}' | head -5; }
sg_found() { local c; c=$(sgcr "$1" "$2"); [ -n "$c" ] && [ "$(kc -n $NS get $SG "$c" -o jsonpath='{.status.found}')" = true ] && ready $SG "$c"; }
until_cmd 60 5 sg_found /tenants test && pass "/tenants/test Ready with status.found true" || fail "test not Ready with found"
until_cmd 60 5 sg_found /tenants/test env && pass "/tenants/test/env Ready with status.found true" || fail "env not Ready with found"
until_cmd 60 5 sg_found /tenants pre && pass "/tenants/pre Ready with status.found true" || fail "pre not Ready with found"
[ "$(nkids tenants test)" = 1 ] && [ "$(nkids tenants/test env)" = 1 ] && pass "/tenants/test and /tenants/test/env exist exactly once" || fail "counts: $(kids tenants) / $(kids tenants/test)"
[ "$(gattrs tenants/test)" = '{"tier":["gold"]}' ] && pass "/tenants/test attributes $(gattrs tenants/test)" || fail "test attributes $(gattrs tenants/test)"
[ "$(gattrs tenants/test/env)" = '{"stage":["dev"]}' ] && pass "/tenants/test/env attributes $(gattrs tenants/test/env)" || fail "env attributes $(gattrs tenants/test/env)"
[ -z "$(gid tenants/env)" ] && [ -z "$(gid tenants/test/test)" ] && pass "control: nothing landed at the wrong depth" || fail "a group landed at the wrong depth"

step "b. adopt: /tenants/pre was made by hand first"
[ "$(gid tenants/pre)" = "$PRE" ] && [ "$(nkids tenants pre)" = 1 ] && pass "adopted: still one /tenants/pre with the SAME id" || fail "pre changed: $(kids tenants)"
[ "$(gattrs tenants/pre)" = '{"owner":["hand"]}' ] && pass "adopted group unchanged: $(gattrs tenants/pre)" || fail "pre attributes $(gattrs tenants/pre)"

step "c. controls: undeclared sibling and top-level groups untouched"
[ "$(gid tenants/undeclared)" = "$UND" ] && [ "$(gattrs tenants/undeclared)" = "$UND_A" ] && pass "control: the undeclared sibling is untouched (same id, attributes $UND_A)" || fail "undeclared sibling changed"
[ "$(kids tenants)" = '["pre","test","undeclared"]' ] && pass "tenants holds exactly pre, test, undeclared: $(kids tenants)" || fail "tenants children $(kids tenants)"
[ "$(gid tenants)" = "$TEN" ] && [ "$(gid bystander)" = "$BYS" ] && [ "$(gid legacy)" = "$LEG" ] && pass "control: top-level groups keep their ids" || fail "a top-level id changed"
[ "$(gattrs bystander)" = "$BYS_A" ] && [ "$(gattrs legacy)" = "$LEG_A" ] && pass "control: top-level attributes unchanged" || fail "top-level attributes changed"
ready $KG gc-tenants && pass "the top-level KeycloakGroup is still Ready" || fail "KeycloakGroup not Ready"

step "d. removing a child from values leaves its group (and object) in place"
ENV_ID=$(gid tenants/test/env); TEST_ID=$(gid tenants/test)
[ -n "$ENV_ID" ] && [ -n "$TEST_ID" ] && pass "the ids of test and env are known (non-empty) before the removal steps" || fail "empty ids: a removal step below would compare nothing with nothing"
NOENV='[{"name":"tenants","children":[{"name":"pre"},{"name":"test","attributes":{"tier":["gold"]}}]},{"name":"bystander","attributes":{"owner":["chart"]}}]'
realm_helm upgrade "$NOENV" > $WK/r3.log 2>&1 && pass "helm upgrade without env" || { fail "upgrade without env"; tail -20 $WK/r3.log; }
sleep 20
[ -n "$(sgcr /tenants/test env)" ] && pass "the env object is still in the cluster (helm.sh/resource-policy: keep)" || fail "the env object was deleted"
[ "$(gid tenants/test/env)" = "$ENV_ID" ] && pass "the env group is still in Keycloak, same id" || fail "env group gone or replaced"
NOTEST='[{"name":"tenants","children":[{"name":"pre"}]},{"name":"bystander","attributes":{"owner":["chart"]}}]'
realm_helm upgrade "$NOTEST" > $WK/r4.log 2>&1 && pass "helm upgrade without test and env" || { fail "upgrade without test"; tail -20 $WK/r4.log; }
sleep 20
[ "$(gid tenants/test)" = "$TEST_ID" ] && [ "$(gid tenants/test/env)" = "$ENV_ID" ] && pass "test and env are both still in Keycloak" || fail "a removed child's group is gone"
[ -n "$(sgcr /tenants test)" ] && [ -n "$(sgcr /tenants/test env)" ] && pass "both objects are still in the cluster" || fail "an object was deleted"
kc -n $NS get $SG -o json | jq -e '[.items[] | .metadata.annotations["krateo.io/deletion-policy"] == "orphan" and .metadata.annotations["helm.sh/resource-policy"] == "keep"] | all' >/dev/null && pass "every KeycloakSubGroup carries deletion-policy orphan and resource-policy keep" || fail "annotations missing"
kc -n $NS delete $SG "$(sgcr /tenants/test env)" --timeout=300s >/dev/null && pass "kubectl delete of the env object" || fail "env delete hung"
[ "$(gid tenants/test/env)" = "$ENV_ID" ] && pass "deletion-policy orphan: the env group is STILL in Keycloak after its object is deleted" || fail "the env group was deleted"

step "e. control: with deletionPolicy delete the same deletion removes the group (the annotation is what protected it)"
DEL='[{"name":"tenants","children":[{"name":"pre"},{"name":"test","children":[{"name":"env","attributes":{"stage":["dev"]}}]}]},{"name":"bystander","attributes":{"owner":["chart"]}}]'
realm_helm upgrade "$DEL" --set deletionPolicy=delete > $WK/r5.log 2>&1 && pass "helm upgrade with deletionPolicy=delete and env declared again" || { fail "upgrade with delete"; tail -20 $WK/r5.log; }
until_cmd 60 5 sg_found /tenants/test env && pass "env Ready again with status.found true (adopted by the re-created object)" || fail "env not Ready again"
[ "$(gid tenants/test/env)" = "$ENV_ID" ] && pass "the same env group (same id)" || fail "env group replaced"
[ "$(kc -n $NS get $SG "$(sgcr /tenants/test env)" -o jsonpath='{.metadata.annotations.krateo\.io/deletion-policy}')" = delete ] && pass "env object carries deletion-policy delete" || fail "annotation not delete"
kc -n $NS delete $SG "$(sgcr /tenants/test env)" --timeout=300s >/dev/null && pass "kubectl delete of the env object (policy delete)" || fail "env delete hung"
has_group tenants/test/env && fail "the env group still exists although the policy is delete" || pass "control: the env group is gone (the policy is what decides)"
[ "$(gid tenants/test)" = "$TEST_ID" ] && [ "$(gid tenants/pre)" = "$PRE" ] && pass "control: its parent and sibling are intact" || fail "parent or sibling changed"

step "f. refusals fail helm with their messages; a valid input passes"
chk_refusal() { # chk_refusal LABEL GROUPS-JSON TEXT
  local out rc; out=$(realm_helm upgrade "$2" --dry-run 2>&1); rc=$?
  [ $rc != 0 ] && echo "$out" | grep -qF "$3" && pass "refused ($1): $(echo "$out" | grep -F "$3" | head -1 | cut -c1-200)" || fail "$1: rc=$rc, expected text $3: $(echo "$out" | head -3 | cut -c1-200)"
}
chk_refusal 'slash in a name' '[{"name":"tenants","children":[{"name":"a/b"}]}]' 'groups, entry number 1: the name of one of its subgroups (children, at any depth) contains "/"'
chk_refusal 'duplicate siblings' '[{"name":"tenants","children":[{"name":"a"},{"name":"a"}]}]' 'groups, entry number 1: a name of its subgroups (children, at any depth) is declared twice under the same parent'
chk_refusal 'duplicate nested' '[{"name":"tenants","children":[{"name":"a","children":[{"name":"z"},{"name":"z"}]}]}]' 'groups, entry number 1: a name of its subgroups (children, at any depth) is declared twice under the same parent'
out=$(realm_helm upgrade "$DEL" --dry-run 2>&1) && pass "control: the valid input passes a dry run" || fail "valid input refused: $(echo "$out" | head -3)"

echo "READY-SAMPLES total=$RF_TOTAL absent=$RF_ABSENT violations=$RF_BAD STAMP_EXPECT=${STAMP_EXPECT:-unset}"
[ "$RF_ABSENT" -gt 0 ] && pass "instrument: $RF_ABSENT samples saw an object with status.found not true" || fail "instrument saw no absent sample (total=$RF_TOTAL)"
if [ "${STAMP_EXPECT:-}" = fixed ]; then
  [ "$RF_BAD" = 0 ] && pass "STRICT-READY: none of $RF_TOTAL samples had Ready=True while status.found was not true (STAMP_EXPECT=fixed)" || fail "STRICT-READY: $RF_BAD of $RF_TOTAL samples had Ready=True while status.found was not true"
else
  pass "READY (relaxed, oasgen < 1.16.0): $RF_BAD of $RF_TOTAL samples had Ready=True while status.found was not true (KNOWN-FAIL oasgen#1282 when > 0)"
fi
echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV"
exit $FAILS
