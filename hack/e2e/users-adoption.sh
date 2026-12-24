#!/usr/bin/env bash
# Kind end-to-end of users[].name through Krateo's composition controller (core-provider's composition-dynamic-controller).
# The chart is installed as a RELEASED CompositionDefinition (the asset attached to the GitHub release), so Helm runs inside the
# composition controller, which takes ownership of existing objects. Question measured: does `users[].name` adopt an EXISTING,
# kubectl-applied KeycloakUser in place (same uid, no write to Keycloak), and can a hand-made GroupMembership for the same user
# and group then be retired without touching Keycloak?
#
#   hack/e2e/users-adoption.sh           (needs kind, kubectl, helm, jq, openssl, python3, curl, docker)
#
# REALM_SOURCE=release (default): the chart is the RELEASED $REALM_VERSION (the control arm).
# REALM_SOURCE=tree: the chart is THIS checkout, packaged and served from inside the cluster as a .tgz URL (a CompositionDefinition
#   takes "oci or tgz full url"), so the composition controller installs the working-tree templates. This arm runs the whole
#   control scenario unchanged and then step 10: an adopted user whose username is an e-mail address (not a valid label value),
#   which the released chart cannot apply (its GroupMembership label is invalid) and the tree chart labels with
#   usernames.Bounded(username, 56) plus the identity.krateo.io/username annotation.
#
# Env: OUT (artifact dir, ./out), and every version below (defaults: krateo-platformops/installer 0.3.872 component pins).
# Every credential is generated inside this run; nothing here prints or stores one. Each scenario line is a CHECK; the first
# failure stops the run (the cleanup trap then dumps the logs). Exit status: 0 when every CHECK passed.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HERE=$ROOT/hack/e2e
NAME=${CLUSTER_NAME:-kc-adopt-e2e}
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
# chk NAME STATUS TEXT: STATUS 0 passes; anything else prints FAIL and stops the run. Call it at top level, never in $( ).
chk() { local n=$1 s=$2; shift 2; if [ "$s" = 0 ]; then echo "CHECK $n PASS  $*"; else echo "CHECK $n FAIL  $*"; FAILS=$((FAILS+1)); exit 1; fi; }

# Versions: krateo-platformops/installer 0.3.872, chart/files/component-pins.min.yaml (core-provider and core-provider-crds are the
# umbrella chart's dependencies in chart/Chart.yaml, not pins). Keycloak, Postgres and ESO are fixtures, as in stepup-ladder.sh.
CPV=${CORE_PROVIDER_VERSION:-2.13.179} CPCRDV=${CORE_PROVIDER_CRDS_VERSION:-2.13.179}
OASGENV=${OASGEN_VERSION:-1.11.0} OASGENCRDV=${OASGEN_CRDS_VERSION:-1.11.0}
KOGV=${KOG_VERSION:-0.24.0}
REALMV=${REALM_VERSION:-0.18.0}
REALM_SOURCE=${REALM_SOURCE:-release}   # release | tree
TREEV=0.99.0                            # the version the tree chart is packaged as (never a release version)
ILCRDV=${IDENTITY_LIFECYCLE_CRDS_VERSION:-0.12.0} ILV=${IDENTITY_LIFECYCLE_VERSION:-0.12.0}
AUTHNV=${AUTHN_VERSION:-0.74.0} SNOWV=${SNOWPLOW_VERSION:-1.12.93}
KCCHARTV=${KC_CHART_VERSION:-0.4.2} ESOV=${ESO_VERSION:-2.15.0}
KC_IMAGE=${KC_IMAGE:-ghcr.io/krateo-blueprints/krateo-keycloak:26.6.3-0.1.0@sha256:9fd9eb78e2433757397a202d98e7ca4340f2a6b9e5f75144a33b964763ba6845}
# Only the RestDefinitions this scenario's realm values need (realm, groups, users, the identity-lifecycle client and its role
# mapping, the membership kind).
KOG_RDS=${KOG_RDS_ENABLED:-realm client group user serviceaccountrolemapping usergroupmembership}
ALL_RDS="realm client protocolmapper clientscope group user identityprovider idpmapper authenticationflow requiredaction userprofile clientscopeprotocolmapper clientregistrationpolicy defaultclientregistrationpolicy clientprofiles clientpolicies authenticationexecution serviceaccountrolemapping clientoptionalclientscope clientenablement clientflowbinding userrealmrolemapping usergroupmembership"

NS=krateo-system
REALM=krateo
COMP=realm-e2e
CFG=keycloak-admin
# The Helm release name is chosen by the composition controller; step 1 reads it (release_name) once the composition exists.
RELEASE=""
ADOPTEE_OBJ=adoptee-hand
ADOPTEE_USER=adoptee
ADOPTEE_EMAIL=adoptee@example.invalid
HAND_GM=adoptee-hand-admins
ADOPTEE2_OBJ=adoptee2-hand
ADOPTEE2_USER=adoptee2@example.invalid
KC_PUBLIC_URL=https://keycloak.example.com
KC_SVC=http://keycloak-service.keycloak-system.svc.cluster.local:8080
KCURL=http://127.0.0.1:18080
UGM=keycloakusergroupmembership.keycloak.ogen.krateo.io
KUSER=keycloakuser.keycloak.ogen.krateo.io
USER_RDC=deploy/keycloak-config-kog-user-controller
UGM_RDC=deploy/keycloak-config-kog-usergroupmembership-controller

cleanup() {
  rc=$?
  echo "== cleanup rc=$rc FAILS=$FAILS $(now)"
  jobs -p | xargs -r kill 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > $OUT/pods.txt 2>&1
    kc get events -A --sort-by=.lastTimestamp 2>&1 | tail -200 > $OUT/events.txt
    kc -n $NS get compositiondefinitions.core.krateo.io -o yaml > $OUT/compositiondefinition.yaml 2>&1
    kc get crd -o name 2>/dev/null | grep -i 'composition.krateo.io' > $OUT/composition-crds.txt
    for k in $(kc get crd -o name 2>/dev/null | grep -i 'keycloakrealms.composition.krateo.io' | sed 's#.*/##'); do kc -n $NS get $k -o yaml > $OUT/composition.yaml 2>&1; done
    hm -n $NS list -a -o json > $OUT/helm-list.json 2>&1; hm -n $NS history "${RELEASE:-$COMP}" -o json > $OUT/helm-history.json 2>&1
    kc -n $NS get keycloakrealm,keycloakgroup,keycloakuser,keycloakclient,keycloakserviceaccountrolemapping,keycloakusergroupmembership -o wide > $OUT/crs.txt 2>&1
    kc -n $NS get keycloakuser,groupmemberships.identity.krateo.io,keycloakusergroupmembership -o yaml 2>/dev/null | grep -v -i 'secret' > $OUT/users-and-memberships.yaml
    kc -n $NS get keycloakrealm,keycloakgroup,keycloakuser,keycloakclient,keycloakserviceaccountrolemapping,keycloakusergroupmembership -o json 2>/dev/null \
      | jq -r '.items[]|[.kind,.metadata.name,((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))]|@tsv' > $OUT/crs-ready.tsv
    kc -n keycloak-system logs deploy/keycloak-operator --tail=80 > $OUT/keycloak-operator.log 2>&1
    kc -n keycloak-system logs keycloak-0 --tail=200 > $OUT/keycloak.log 2>&1
    for d in $(kc -n $NS get deploy -o name 2>/dev/null | sed 's#.*/##'); do kc -n $NS logs deploy/$d --tail=-1 > $OUT/log-$d.log 2>&1; done
    kind delete cluster --name $NAME --kubeconfig "$KCFG" 2>&1 | tail -2
  fi
  rm -f "$KCFG"
}
trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
dump_crs() { kc -n $NS get "$@" -o json 2>/dev/null | jq -r '.items[]|"  "+.kind+"/"+.metadata.name+": "+((.status.conditions // [])|map(select(.type=="Ready"))|.[0]|((.status // "-")+" "+(.reason // "")+" "+((.message // "")|.[0:300])))' ; }
waitfor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }

step "kind cluster"
echo "start $(now) $(uptime); kind $(kind version); helm $(helm version --short)"
kind get clusters 2>&1 | grep -qx "$NAME" && { echo "cluster $NAME exists, refusing"; exit 3; }
kind create cluster --name $NAME --kubeconfig "$KCFG" --wait 180s || exit 1
export KUBECONFIG=$KCFG   # for the sh -c waits below; kc and hm still pass it explicitly
[ "$(kc config current-context)" = "kind-$NAME" ] || { echo "wrong context"; exit 2; }
kc version -o json | jq -r '"kubernetes server "+.serverVersion.gitVersion'

step "pull charts"
mkdir -p $WK/pull && cd $WK/pull
: > $OUT/versions.txt
pull() { hm pull "$1" --version "$2" > $WK/pull.log 2>&1 || { fail "pull $1 $2"; cat $WK/pull.log; exit 1; }; echo "$1 $2 $(grep -i '^Digest' $WK/pull.log)" | tee -a $OUT/versions.txt; }
P=oci://ghcr.io/krateo-platformops/charts
pull $P/core-provider-crds $CPCRDV; pull $P/core-provider $CPV
pull $P/oasgen-provider-crds $OASGENCRDV; pull $P/oasgen-provider $OASGENV
pull $P/authn-crds $AUTHNV; pull $P/authn $AUTHNV
pull $P/snowplow-crds $SNOWV; pull $P/snowplow $SNOWV
pull $P/identity-lifecycle-crds $ILCRDV; pull $P/identity-lifecycle $ILV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-operator $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak $KCCHARTV
pull oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog $KOGV
pull oci://ghcr.io/external-secrets/charts/external-secrets $ESOV
case "$REALM_SOURCE" in
  release) echo "krateo-keycloak-realm $REALMV (CompositionDefinition asset of the GitHub release)" | tee -a $OUT/versions.txt ;;
  tree) echo "krateo-keycloak-realm WORKING TREE $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown), packaged as $TREEV" | tee -a $OUT/versions.txt ;;
  *) echo "REALM_SOURCE must be release or tree"; exit 2 ;;
esac

step "namespaces, ESO"
kc create ns $NS >/dev/null; kc create ns keycloak-system >/dev/null
hm install external-secrets ./external-secrets-$ESOV.tgz -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 8m > $WK/eso.log 2>&1 \
  && pass "external-secrets $ESOV" || { fail "ESO"; tail -20 $WK/eso.log; exit 1; }

step "Postgres + Keycloak $KCCHARTV (image $KC_IMAGE)"
openssl rand -hex 16 | tr -d '\n' | kc -n keycloak-system create secret generic keycloak-db --from-literal=username=keycloak --from-file=password=/dev/stdin >/dev/null
kc -n keycloak-system apply -f $HERE/fixtures/postgres.yaml >/dev/null
kc -n keycloak-system rollout status deploy/keycloak-postgres --timeout=300s >/dev/null && pass "postgres" || { fail "postgres"; exit 1; }
hm install keycloak-operator ./keycloak-operator-$KCCHARTV.tgz -n keycloak-system --set watchNamespaces=keycloak-system --set startupProbe.failureThreshold=60 > $WK/kcop.log 2>&1 && pass "keycloak-operator chart" || { fail "kc operator"; tail $WK/kcop.log; exit 1; }
kc -n keycloak-system rollout status deploy/keycloak-operator --timeout=600s >/dev/null && pass "keycloak operator Ready" || { fail "operator not Ready"; kc -n keycloak-system get pods; exit 1; }
hm install keycloak ./keycloak-$KCCHARTV.tgz -n keycloak-system \
  --set keycloak.image=$KC_IMAGE --set keycloak.hostname=$KC_PUBLIC_URL --set keycloak.ingress.enabled=false \
  --set-json 'keycloak.additionalOptions=[{"name":"hostname-backchannel-dynamic","value":"true"}]' \
  --set db.provider=external --set db.host=keycloak-postgres --set db.secret.create=false --set db.secret.name=keycloak-db > $WK/kc.log 2>&1 \
  && pass "keycloak chart $KCCHARTV" || { fail "keycloak chart"; tail -20 $WK/kc.log; exit 1; }
waitfor 240 kc -n keycloak-system wait --for=condition=Ready keycloak/keycloak --timeout=5s && pass "Keycloak CR Ready" || { fail "Keycloak not Ready"; kc -n keycloak-system get pods,keycloak; exit 1; }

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
hm install oasgen-provider-crds ./oasgen-provider-crds-$OASGENCRDV.tgz -n $NS --wait > $WK/o1.log 2>&1 && pass "oasgen-provider-crds $OASGENCRDV" || { fail "oasgen crds"; tail $WK/o1.log; exit 1; }
hm install oasgen-provider ./oasgen-provider-$OASGENV.tgz -n $NS -f $WK/oasgen-values.yaml --wait --timeout 10m > $WK/o2.log 2>&1 && pass "oasgen-provider $OASGENV" || { fail "oasgen"; tail $WK/o2.log; exit 1; }

step "keycloak-config-kog $KOGV (RestDefinitions: $KOG_RDS)"
RDSET=()
for r in $ALL_RDS; do
  case " $KOG_RDS " in *" $r "*) ;; *) RDSET+=(--set "restDefinitions.$r.enabled=false");; esac
done
hm install keycloak-config-kog ./keycloak-config-kog-$KOGV.tgz -n $NS \
  --set keycloak.baseUrl=$KC_SVC --set auth.bootstrap.enabled=true --set auth.bootstrap.namespace=keycloak-system "${RDSET[@]}" > $WK/k1.log 2>&1 \
  && pass "keycloak-config-kog $KOGV" || { fail "KOG chart"; tail -20 $WK/k1.log; exit 1; }
waitfor 120 kc -n $NS get secret keycloak-admin-token && pass "admin token Secret exists (ESO)" || { fail "ESO did not mint keycloak-admin-token"; kc -n $NS get externalsecret,secretstore; exit 1; }
waitfor 180 kc -n $NS wait --for=condition=Ready restdefinition --all --timeout=5s && pass "every RestDefinition Ready" || { fail "RDs not Ready"; kc -n $NS get restdefinitions; exit 1; }
waitfor 60 kc -n $NS wait --for=condition=Ready pods --all --timeout=5s || kc -n $NS get pods
for d in $USER_RDC $UGM_RDC; do kc -n $NS get $d -o name >/dev/null 2>&1 || { fail "no $d"; kc -n $NS get deploy; exit 1; }; done

step "core-provider $CPV (+ crds $CPCRDV), identity-lifecycle-crds $ILCRDV"
hm install core-provider-crds ./core-provider-crds-$CPCRDV.tgz -n $NS --wait > $WK/c1.log 2>&1 && pass "core-provider-crds $CPCRDV" || { fail "core-provider-crds"; tail $WK/c1.log; exit 1; }
hm install core-provider ./core-provider-$CPV.tgz -n $NS --set chartInspector.replicaCount=1 > $WK/c2.log 2>&1 && pass "core-provider chart $CPV" || { fail "core-provider chart"; tail $WK/c2.log; exit 1; }
kc -n $NS rollout status deploy/core-provider --timeout=600s >/dev/null && pass "core-provider Ready" || { fail "core-provider not Ready"; kc -n $NS get pods; kc -n $NS logs deploy/core-provider --tail=60; exit 1; }
hm install identity-lifecycle-crds ./identity-lifecycle-crds-$ILCRDV.tgz -n $NS > $WK/il1.log 2>&1 && pass "identity-lifecycle-crds $ILCRDV" || { fail "identity-lifecycle-crds"; tail $WK/il1.log; exit 1; }

# ---- helpers for the scenario ----
pf() { while true; do kc port-forward "$@" >/dev/null 2>&1; sleep 1; done; }
pf -n keycloak-system svc/keycloak-service 18080:8080 &
tok() { kc -n $NS get secret keycloak-admin-token -o jsonpath='{.data.token}' | base64 -d; }
# kca PATH: GET the realm's admin API (the bearer token goes through a header file, never an argument or the log).
kca() { local h; h=$(mktemp); printf 'Authorization: Bearer %s\n' "$(tok)" > "$h"; curl -sf -H @"$h" "$KCURL/admin/realms/$REALM$1"; local r=$?; rm -f "$h"; return $r; }
waitfor 30 curl -sf http://127.0.0.1:18080/realms/$REALM/.well-known/openid-configuration >/dev/null 2>&1 || true
uid_kc() { kca "/users?exact=true&username=$1" | jq -r '.[0].id // empty'; }
# rep USERNAME: the fields the check compares, canonical (sorted keys), one JSON object. Nothing secret: credentials only as a count.
rep() {
  local id u c g; id=$(uid_kc "$1"); [ -n "$id" ] || return 1
  u=$(kca "/users/$id") && c=$(kca "/users/$id/credentials" | jq length) && g=$(kca "/users/$id/groups" | jq '[.[].path]|sort') || return 1
  jq -S -n --argjson u "$u" --argjson c "$c" --argjson g "$g" '{id:$u.id,createdTimestamp:$u.createdTimestamp,username:$u.username,email:$u.email,emailVerified:$u.emailVerified,enabled:$u.enabled,firstName:$u.firstName,lastName:$u.lastName,attributes:$u.attributes,requiredActions:($u.requiredActions|sort),federatedIdentities:$u.federatedIdentities,credentialsCount:$c,groups:$g}'
}
groups_of() { local id; id=$(uid_kc "$1"); [ -n "$id" ] && kca "/users/$id/groups" | jq -c '[.[].path]|sort'; }
membership_name() { python3 -I -c 'import hashlib,re,sys
r,u,g=sys.argv[1:]
h=hashlib.sha256(("%s\0%s\0%s"%(r,u,g)).encode()).hexdigest()[:8]
s=re.sub(r"[^a-z0-9-]+","-",("%s-%s-%s"%(r,u,g)).lower())
p=re.sub(r"-+$","",s.removeprefix("-")[:54])
print(p+"-"+h if p else h)' "$@"; }
rlog() { kc -n $NS logs "$1" --tail=-1 2>/dev/null; }
# events_sig KIND NAME: the ExternalResource events as sorted [reason,count,lastTimestamp].
events_sig() { kc -n $NS get events --field-selector "involvedObject.kind=$1,involvedObject.name=$2" -o json | jq -c '[.items[]|select(.reason|test("ExternalResource"))|[.reason,(.count // 1),(.lastTimestamp // .eventTime // .metadata.creationTimestamp)]]|sort'; }
event_count() { kc -n $NS get events --field-selector "involvedObject.kind=$1,involvedObject.name=$2" -o json | jq --arg r "$3" '[.items[]|select(.reason==$r)]|length'; }
# hits FILE NAME REGEX: the lines of FILE naming NAME that match REGEX, counted.
hits() { grep -F -- "$2" "$1" | grep -cE "$3" || true; }
# The composition controller names the Helm release itself (label krateo.io/release-name, status.releaseName), not after the Composition.
release_name() { kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o jsonpath='{.metadata.labels.krateo\.io/release-name}' 2>/dev/null; }
hrev() { hm -n $NS history "$RELEASE" --max 1 -o json 2>/dev/null | jq -r '.[0].revision // 0'; }
hstatus() { hm -n $NS history "$RELEASE" --max 1 -o json 2>/dev/null | jq -r '.[0].status // "-"'; }
# rev: what changes when the controller applies a new spec: the Helm revision (when the release is a Helm secret in $NS), the
# composition's status.digest and status.observedGeneration.
rev() { echo "helm=$(hrev) digest=$(kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o jsonpath='{.status.digest}') observedGeneration=$(kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o jsonpath='{.status.observedGeneration}')"; }
settled() { kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o json | jq -e '.status.observedGeneration==.metadata.generation' >/dev/null; }
comp_ref() { kc get crd -o name | sed 's#.*/##' | grep -i '^keycloakrealms\.composition\.krateo\.io$' | head -1; }
cdc_deploy() { kc -n $NS get deploy -o name | sed 's#.*/##' | grep -i 'keycloakrealm' | head -1; }
comp_ready() { kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' >/dev/null; }
comp_conditions() { kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o json | jq -r '(.status.conditions // [])[]|"  "+.type+"="+.status+" "+(.reason // "")+" "+((.message // "")|.[0:400])'; }
# settle_revisions: wait until the controller has finished with the spec: observedGeneration equals generation, the composition is
# Ready, the newest Helm revision is "deployed" and the revision number has not changed for QUIET seconds. One spec change can
# write more than one revision, with a gap between the operations; reading before the last one would see an object in between.
# Bounded by LIMIT seconds. Prints how many revisions were written and how long settling took.
settle_revisions() {
  local first=$1 quiet=${QUIET:-20} limit=${LIMIT:-240} start=$SECONDS last cur since=$SECONDS
  last=$(hrev)
  while [ $((SECONDS - start)) -lt "$limit" ]; do
    cur=$(hrev)
    if [ "$cur" != "$last" ]; then last=$cur; since=$SECONDS; fi
    if [ $((SECONDS - since)) -ge "$quiet" ] && settled && comp_ready && [ "$(hstatus)" = deployed ]; then
      echo "settled: $((last - first)) Helm revision(s) written ($first -> $last), $((SECONDS - start)) s to settle (revision unchanged for $quiet s)"
      return 0
    fi
    sleep 5
  done
  echo "not settled after $limit s: revision $last (was $first), status $(hstatus), $(rev)"
  return 1
}
# patch_users JSON: replace the composition's users[] with the given array and wait for a new Helm revision, then until the controller has settled.
patch_users() {
  local before after first
  before=$(rev); first=$(hrev)
  kc -n $NS patch "$CKIND.composition.krateo.io/$COMP" --type merge -p "$(jq -nc --argjson u "$1" '{spec:{users:$u}}')" >/dev/null || return 1
  for _ in $(seq 1 120); do after=$(rev); [ "$after" != "$before" ] && settled && break; sleep 5; done
  echo "composition state $before -> $after (helm release $RELEASE status $(hstatus))"
  [ "$after" != "$before" ] && settled || return 1
  settle_revisions "$first"
}

U_CTRL='{"username":"ctrl","groups":["tenants"]}'
U_ADOPT='{"name":"adoptee-hand","username":"adoptee","groups":["admins"]}'
U_CTRL2='{"username":"ctrl2","groups":["tenants"]}'
U_ADOPT2='{"name":"adoptee2-hand","username":"adoptee2@example.invalid","groups":["admins"]}'

# ======================================================================================================================
step "1. CompositionDefinition krateo-keycloak-realm ($REALM_SOURCE) and the Composition"
if [ "$REALM_SOURCE" = tree ]; then
  # The working-tree chart, stamped with a version no release has, packaged with helm and served by a pod in the cluster:
  # the CompositionDefinition's chart.url may be a .tgz URL, so no registry, no push and no release is needed.
  mkdir -p $WK/tree/chart $WK/tree/out
  cp -R $ROOT/helm/krateo-keycloak-realm $WK/tree/chart/
  sed -i.bak "s/CHART_VERSION/$TREEV/g" $WK/tree/chart/krateo-keycloak-realm/Chart.yaml && rm -f $WK/tree/chart/krateo-keycloak-realm/Chart.yaml.bak
  helm package $WK/tree/chart/krateo-keycloak-realm -d $WK/tree/out >/dev/null; chk "1-tree-package" $? "working-tree chart packaged as $TREEV"
  TGZ=krateo-keycloak-realm-$TREEV.tgz
  kc -n $NS create configmap chartsrv --from-file=$TGZ=$WK/tree/out/$TGZ >/dev/null; chk "1-tree-cm" $? "chart archive stored in ConfigMap chartsrv"
  kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: chartsrv, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: chartsrv}}
  template:
    metadata: {labels: {app: chartsrv}}
    spec:
      containers:
        - name: nginx
          image: nginx:1.27-alpine
          ports: [{containerPort: 80}]
          volumeMounts: [{name: charts, mountPath: /usr/share/nginx/html}]
      volumes:
        - name: charts
          configMap: {name: chartsrv}
---
apiVersion: v1
kind: Service
metadata: {name: chartsrv, namespace: $NS}
spec:
  selector: {app: chartsrv}
  ports: [{port: 8080, targetPort: 80}]
YAML
  chk "1-tree-serve-apply" $? "chart server applied"
  kc -n $NS rollout status deploy/chartsrv --timeout=300s >/dev/null; chk "1-tree-serve" $? "chart server Ready"
  cat > $WK/cd.yaml <<YAML
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata:
  name: krateo-keycloak-realm
  namespace: $NS
spec:
  chart:
    url: http://chartsrv.$NS.svc.cluster.local:8080/$TGZ
YAML
  cp $WK/cd.yaml $OUT/compositiondefinition-tree.yaml
else
  curl -fsSL -o $WK/cd.yaml "https://github.com/krateo-blueprints/krateo-keycloak-realm/releases/download/$REALMV/compositiondefinition.yaml"
  grep -q "version: $REALMV\$" $WK/cd.yaml && ! grep -q CHART_VERSION $WK/cd.yaml; chk "1-cd-asset" $? "release asset names version $REALMV and is stamped"
  cp $WK/cd.yaml $OUT/compositiondefinition-asset.yaml
fi
kc apply -f $WK/cd.yaml >/dev/null; chk "1-cd-apply" $? "CompositionDefinition applied"
waitfor 120 kc -n $NS wait --for=condition=Ready compositiondefinition.core.krateo.io/krateo-keycloak-realm --timeout=5s; chk "1-cd-ready" $? "CompositionDefinition Ready"
kc -n $NS get compositiondefinition.core.krateo.io/krateo-keycloak-realm -o json | jq '{apiVersion:.status.apiVersion,kind:.status.kind,chart:.spec.chart}'
CAPI=$(kc -n $NS get compositiondefinition.core.krateo.io/krateo-keycloak-realm -o jsonpath='{.status.apiVersion}')
CKIND_NAME=$(kc -n $NS get compositiondefinition.core.krateo.io/krateo-keycloak-realm -o jsonpath='{.status.kind}')
CKIND=$(echo "$CKIND_NAME" | tr 'A-Z' 'a-z')s
[ -n "$CAPI" ] && [ -n "$CKIND_NAME" ]; chk "1-cd-kind" $? "composition kind $CKIND_NAME $CAPI"
# The tree chart's identityLifecycle client gets the kc-admin-api scope by default (a KeycloakClientDefaultClientScope, which the KOG
# pinned here may not serve and which Keycloak 26.6.3 has no scope for); this run is about users, so the tree arm opts out. The
# released chart has no such key.
NOSCOPE=""; [ "$REALM_SOURCE" = tree ] && NOSCOPE="    extraDefaultClientScopes: []"
cat > $WK/comp.yaml <<YAML
apiVersion: $CAPI
kind: $CKIND_NAME
metadata:
  name: $COMP
  namespace: $NS
spec:
  parentClient:
    enabled: false
  emailActionsClient:
    enabled: false
  oidcConfig:
    enabled: false
  userProfile:
    enabled: false
  identityLifecycle:
    enabled: true
    baseURL: $KC_SVC
$NOSCOPE
  groups:
    - name: admins
    - name: tenants
  users:
    - username: ctrl
      groups:
        - tenants
YAML
kc apply -f $WK/comp.yaml >/dev/null; chk "1-comp-apply" $? "Composition $COMP created (identityLifecycle enabled, groups admins and tenants, control user ctrl in tenants, configuration.name left at its default)"
waitfor 120 comp_ready; chk "1-comp-ready" $? "Composition Ready ($(rev))"
RELEASE=$(release_name); [ -n "$RELEASE" ]; chk "1-release" $? "Helm release name chosen by the composition controller: $RELEASE"
kc -n $NS get keycloakuserconfiguration.keycloak.ogen.krateo.io/$CFG -o name >/dev/null; chk "1-cfg-default" $? "configuration.name left at its default: the chart rendered Configuration $CFG"
! kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o json | jq -e '.spec.configuration.name' >/dev/null 2>&1 || echo "(composition spec carries configuration.name: $(kc -n $NS get "$CKIND.composition.krateo.io/$COMP" -o jsonpath='{.spec.configuration.name}'))"
for t in keycloakrealm keycloakgroup keycloakuser keycloakclient keycloakserviceaccountrolemapping; do
  waitfor 90 kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$RELEASE --timeout=5s || dump_crs $t.keycloak.ogen.krateo.io
  kc -n $NS wait --for=condition=Ready $t.keycloak.ogen.krateo.io -l app.kubernetes.io/instance=$RELEASE --timeout=5s >/dev/null; chk "1-$t" $? "$t objects of the release Ready"
done
waitfor 60 kc -n $NS get secret identity-lifecycle-idp; chk "1-idp-secret" $? "identity-lifecycle-idp Secret exists (ESO)"
hm install identity-lifecycle ./identity-lifecycle-$ILV.tgz -n $NS \
  --set groupMemberships.kog.configurationRef.name=$CFG --set groupMemberships.kog.configurationRef.namespace=$NS \
  --set "identityProvider.secretRefs[0].namespace=$NS" --set "identityProvider.secretRefs[0].name=identity-lifecycle-idp" > $WK/il2.log 2>&1
chk "1-il" $? "identity-lifecycle $ILV installed (kog.configurationRef -> $CFG/$NS)"; tail -3 $WK/il2.log >/dev/null
kc -n $NS rollout status deploy/identity-lifecycle-controller --timeout=300s >/dev/null; chk "1-il-ready" $? "identity-lifecycle controller Ready"
CTRL_OBJ=krateo-ctrl
waitfor 60 kc -n $NS wait --for=condition=Ready $KUSER/$CTRL_OBJ --timeout=5s; chk "1-ctrl-user" $? "ctrl KeycloakUser Ready"
[ -n "$(uid_kc ctrl)" ]; chk "1-ctrl-kc" $? "ctrl exists in Keycloak"
# POSITIVE CONTROL for the write instrument: ctrl's creation must show in the user rdc log and as an Event.
rlog $USER_RDC > $WK/ulog.txt
N=$(hits $WK/ulog.txt $CTRL_OBJ 'Successfully requested creation'); [ "${N:-0}" -ge 1 ]; chk "1-ctl-log" $? "CONTROL: user rdc log has $N 'Successfully requested creation' line(s) naming $CTRL_OBJ"
grep -F $CTRL_OBJ $WK/ulog.txt | grep -E 'Successfully requested creation' | head -2 | cut -c1-300
N=$(event_count KeycloakUser $CTRL_OBJ CreatedExternalResource); [ "${N:-0}" -ge 1 ]; chk "1-ctl-event" $? "CONTROL: $N CreatedExternalResource Event(s) on $CTRL_OBJ"
waitfor 120 sh -c "kubectl -n $NS get groupmemberships.identity.krateo.io -l identity.krateo.io/user=ctrl -o json | jq -e '[.items[]|select(.status.phase==\"Member\")]|length==1'"; chk "1-ctrl-gm" $? "ctrl's chart GroupMembership is Member"
G=$(groups_of ctrl); [ "$G" = '["/tenants"]' ]; chk "1-ctrl-groups" $? "ctrl is in $G in Keycloak"

step "2. kubectl apply (client-side) the hand-made KeycloakUser $ADOPTEE_OBJ"
cat > $WK/hand-user.yaml <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakUser
metadata:
  name: $ADOPTEE_OBJ
  namespace: $NS
  annotations:
    krateo.io/deletion-policy: orphan
spec:
  configurationRef:
    name: $CFG
    namespace: $NS
  realm: $REALM
  username: $ADOPTEE_USER
  email: $ADOPTEE_EMAIL
  emailVerified: true
  enabled: true
  groups:
    - admins
  requiredActions: []
YAML
kc apply -f $WK/hand-user.yaml >/dev/null; chk "2-apply" $? "hand-made $ADOPTEE_OBJ applied with kubectl (no Helm labels or annotations)"
waitfor 90 kc -n $NS wait --for=condition=Ready $KUSER/$ADOPTEE_OBJ --timeout=5s; chk "2-ready" $? "$ADOPTEE_OBJ Ready"
[ -n "$(uid_kc $ADOPTEE_USER)" ]; chk "2-kc" $? "user $ADOPTEE_USER exists in Keycloak"

step "3. kubectl apply the hand-made GroupMembership $HAND_GM"
cat > $WK/hand-gm.yaml <<YAML
apiVersion: identity.krateo.io/v1alpha1
kind: GroupMembership
metadata:
  name: $HAND_GM
  namespace: $NS
spec:
  username: $ADOPTEE_USER
  group: admins
  identityProvider:
    type: keycloak
    baseURL: $KC_SVC
    realm: $REALM
    clientID: identity-lifecycle
    clientSecretRef:
      name: identity-lifecycle-idp
      key: clientSecret
      namespace: $NS
YAML
kc apply -f $WK/hand-gm.yaml >/dev/null; chk "3-apply" $? "hand-made GroupMembership $HAND_GM applied"
waitfor 120 sh -c "kubectl -n $NS get groupmemberships.identity.krateo.io/$HAND_GM -o json | jq -e '.status.phase==\"Member\"'"; chk "3-member" $? "$HAND_GM phase Member"
waitfor 60 sh -c "kubectl -n $NS get $UGM/$HAND_GM -o json | jq -e '.status.member==true'"; chk "3-ugm" $? "KeycloakUserGroupMembership $HAND_GM status.member=true"
G=$(groups_of $ADOPTEE_USER); [ "$G" = '["/admins"]' ]; chk "3-kc-group" $? "$ADOPTEE_USER is in $G in Keycloak"

step "4. BASELINE (after a 60 s settle)"
sleep 60
kc -n $NS get $KUSER/$ADOPTEE_OBJ -o json > $OUT/user-baseline.json
BASE_UID=$(jq -r .metadata.uid $OUT/user-baseline.json)
BASE_SPEC=$(jq -S .spec $OUT/user-baseline.json)
BASE_CFGREF=$(jq -S .spec.configurationRef $OUT/user-baseline.json)
echo "baseline uid: $BASE_UID"; echo "baseline spec:"; echo "$BASE_SPEC"
rep $ADOPTEE_USER > $OUT/rep-baseline.json; chk "4-rep" $? "Keycloak representation of $ADOPTEE_USER captured"; cat $OUT/rep-baseline.json
rlog $USER_RDC > $OUT/user-rdc-baseline.log; BASE_ULINES=$(wc -l < $OUT/user-rdc-baseline.log | tr -d ' ')
rlog $UGM_RDC > $OUT/ugm-rdc-baseline.log; BASE_GLINES=$(wc -l < $OUT/ugm-rdc-baseline.log | tr -d ' ')
echo "user rdc log lines: $BASE_ULINES; membership rdc log lines: $BASE_GLINES"
BASE_EV=$(events_sig KeycloakUser $ADOPTEE_OBJ); echo "events on $ADOPTEE_OBJ: $BASE_EV"
N=$(hits $OUT/user-rdc-baseline.log $ADOPTEE_OBJ 'Successfully requested creation'); [ "${N:-0}" -ge 1 ]; chk "4-ctl-log" $? "CONTROL: baseline user rdc log has $N creation line(s) naming $ADOPTEE_OBJ (the instrument sees this object's create)"
date -u +%Y-%m-%dT%H:%M:%SZ > $OUT/t5.txt

step "5. ADOPT: composition users[] gets {name: $ADOPTEE_OBJ, username: $ADOPTEE_USER, groups: [admins]}"
CDC=$(cdc_deploy); echo "composition controller: $CDC"
rlog deploy/$CDC > $OUT/cdc-before.log; CDC_LINES=$(wc -l < $OUT/cdc-before.log | tr -d ' ')
patch_users "[$U_CTRL,$U_ADOPT]"; chk "5-revision" $? "the controller applied the new spec and the composition is Ready ($(rev))"
comp_conditions
rlog deploy/$CDC | tail -n +$((CDC_LINES+1)) > $OUT/cdc-after-adopt.log
! grep -iE 'cannot be imported|invalid ownership|ownership metadata|exists and cannot' $OUT/cdc-after-adopt.log >/dev/null && ! comp_conditions | grep -iE 'cannot be imported|invalid ownership|ownership'; chk "5-no-ownership-error" $? "no 'cannot be imported' or ownership error in the composition controller log or conditions"
echo "composition controller log lines since step 5 (head):"; head -20 $OUT/cdc-after-adopt.log | cut -c1-300

# Report only: what each Helm revision rendered, to explain why one spec change wrote more than one revision.
helm_dump() {
  local L=$1 n
  hm -n $NS history "$RELEASE" -o json > $OUT/helm-history-$L.json 2>&1
  echo "helm history of $RELEASE ($L):"; hm -n $NS history "$RELEASE" --max 20 2>&1 | cut -c1-260
  for n in $(hm -n $NS history "$RELEASE" -o json 2>/dev/null | jq -r '.[].revision'); do
    hm -n $NS get manifest "$RELEASE" --revision $n > $OUT/manifest-rev$n.yaml 2>&1
    hm -n $NS get values "$RELEASE" --revision $n -o json > $OUT/values-rev$n.json 2>&1
    python3 -I -c 'import re,sys
docs=re.split(r"(?m)^---\s*$",open(sys.argv[1]).read())
for d in docs:
    if re.search(r"(?m)^kind: KeycloakUser$",d) and re.search(r"(?m)^  name: adoptee-hand$",d): print(d.strip())' $OUT/manifest-rev$n.yaml > $OUT/adoptee-doc-rev$n.yaml
    echo "revision $n: $(wc -l < $OUT/manifest-rev$n.yaml | tr -d ' ') manifest lines; adoptee-hand document: $(wc -l < $OUT/adoptee-doc-rev$n.yaml | tr -d ' ') lines"
  done
  local prev=""
  for n in $(hm -n $NS history "$RELEASE" -o json 2>/dev/null | jq -r '.[].revision'); do
    if [ -n "$prev" ]; then
      echo "--- manifest diff revision $prev -> $n ($(diff $OUT/manifest-rev$prev.yaml $OUT/manifest-rev$n.yaml | grep -c '^[<>]') changed lines):"
      diff $OUT/manifest-rev$prev.yaml $OUT/manifest-rev$n.yaml | head -60 | cut -c1-200
      echo "--- values diff revision $prev -> $n:"; diff <(jq -S . $OUT/values-rev$prev.json) <(jq -S . $OUT/values-rev$n.json) | head -40
      echo "--- adoptee-hand document diff revision $prev -> $n:"; diff $OUT/adoptee-doc-rev$prev.yaml $OUT/adoptee-doc-rev$n.yaml | head -40
    fi
    prev=$n
  done
  echo "adoptee-hand document as rendered in the latest revision:"; cat $OUT/adoptee-doc-rev$prev.yaml
}
helm_dump after-adopt

step "6. CHECKS after adoption, read twice 60 s apart"
GM_CHART=$(membership_name $REALM $ADOPTEE_USER admins); echo "kr.membershipName(krateo, adoptee, admins) computed here = $GM_CHART"
reads() {
  local L=$1 u id N
  kc -n $NS get $KUSER/$ADOPTEE_OBJ -o json > $OUT/user-$L.json
  jq -e --arg u "$BASE_UID" '.metadata.uid==$u' $OUT/user-$L.json >/dev/null; chk "6a-uid-$L" $? "KeycloakUser $ADOPTEE_OBJ has the SAME uid ($BASE_UID)"
  jq -e --arg c "$RELEASE" --arg n "$NS" '.metadata.annotations["meta.helm.sh/release-name"]==$c and .metadata.annotations["meta.helm.sh/release-namespace"]==$n and .metadata.labels["app.kubernetes.io/managed-by"]=="Helm"' $OUT/user-$L.json >/dev/null
  chk "6a-helm-meta-$L" $? "carries meta.helm.sh/release-name=$RELEASE, release-namespace=$NS and managed-by=Helm"
  jq -e '.metadata.annotations["helm.sh/resource-policy"]=="keep" and .metadata.annotations["krateo.io/deletion-policy"]=="orphan"' $OUT/user-$L.json >/dev/null; chk "6a-policies-$L" $? "helm.sh/resource-policy=keep and krateo.io/deletion-policy=orphan"
  [ "$(jq -S .spec.configurationRef $OUT/user-$L.json)" = "$BASE_CFGREF" ]; chk "6a-cfgref-$L" $? "configurationRef unchanged ($(echo $BASE_CFGREF | jq -c .))"
  echo "post-adoption spec ($L):"; jq -S .spec $OUT/user-$L.json
  for f in email emailVerified groups requiredActions; do
    echo "  spec.$f: baseline=$(echo "$BASE_SPEC" | jq -c ".$f // \"<absent>\"") now=$(jq -c ".spec.$f // \"<absent>\"" $OUT/user-$L.json)"
  done
  rep $ADOPTEE_USER > $OUT/rep-$L.json; chk "6b-rep-$L" $? "Keycloak representation read"
  diff $OUT/rep-baseline.json $OUT/rep-$L.json > $OUT/rep-diff-$L.txt; chk "6b-identical-$L" $? "Keycloak representation byte-identical to the baseline (diff: $(wc -l < $OUT/rep-diff-$L.txt | tr -d ' ') lines)"
  rlog $USER_RDC | tail -n +$((BASE_ULINES+1)) > $OUT/user-rdc-since-$L.log
  N=$(hits $OUT/user-rdc-since-$L.log $ADOPTEE_OBJ 'Successfully requested (creation|update)'); [ "${N:-1}" = 0 ]
  chk "6c-zero-writes-$L" $? "zero 'Successfully requested creation|update' lines naming $ADOPTEE_OBJ in the user rdc log since step 4 ($(wc -l < $OUT/user-rdc-since-$L.log | tr -d ' ') new lines in all)"
  [ "$(events_sig KeycloakUser $ADOPTEE_OBJ)" = "$BASE_EV" ]; chk "6c-events-$L" $? "no new Created/Updated/DeletedExternalResource Event on $ADOPTEE_OBJ (events identical to the baseline)"
  kc -n $NS get groupmemberships.identity.krateo.io/$GM_CHART -o json > $OUT/gm-chart-$L.json; chk "6d-gm-exists-$L" $? "the chart's GroupMembership exists as $GM_CHART (computed independently)"
  jq -e '.status.phase=="Member"' $OUT/gm-chart-$L.json >/dev/null; chk "6d-gm-phase-$L" $? "chart GroupMembership phase Member"
  kc -n $NS get $UGM/$GM_CHART -o json | jq -e '.status.member==true' >/dev/null; chk "6d-ugm-$L" $? "its KeycloakUserGroupMembership status.member=true"
}
reads r1
sleep 60
reads r2
echo "chart GM spec:"; jq -S .spec $OUT/gm-chart-r2.json | jq -c '{username,group}'

step "6.5 POSITIVE CONTROL for the delete instrument: a hand-made membership WITHOUT the orphan annotation"
CTRL_GM=ctrl-hand-admins
sed -e "s/^  name: $HAND_GM\$/  name: $CTRL_GM/" -e "s/^  username: $ADOPTEE_USER\$/  username: ctrl/" $WK/hand-gm.yaml > $WK/ctrl-gm.yaml
grep -q "name: $CTRL_GM" $WK/ctrl-gm.yaml && grep -q 'username: ctrl$' $WK/ctrl-gm.yaml; chk "6.5-manifest" $? "control GroupMembership manifest built"
kc apply -f $WK/ctrl-gm.yaml >/dev/null; chk "6.5-apply" $? "hand-made GroupMembership $CTRL_GM applied (user ctrl, group admins)"
waitfor 120 sh -c "kubectl -n $NS get groupmemberships.identity.krateo.io/$CTRL_GM -o json | jq -e '.status.phase==\"Member\"'"; chk "6.5-member" $? "$CTRL_GM phase Member"
waitfor 60 sh -c "kubectl -n $NS get $UGM/$CTRL_GM -o json | jq -e '.status.member==true'"; chk "6.5-ugm" $? "its KeycloakUserGroupMembership status.member=true"
! kc -n $NS get $UGM/$CTRL_GM -o json | jq -e '.metadata.annotations["krateo.io/deletion-policy"]' >/dev/null 2>&1; chk "6.5-no-orphan" $? "its KOG object carries NO krateo.io/deletion-policy annotation"
G=$(groups_of ctrl); [ "$G" = '["/admins","/tenants"]' ]; chk "6.5-in-admins" $? "ctrl is in $G in Keycloak"
rlog $UGM_RDC > $WK/glogc0.txt; GLC0=$(wc -l < $WK/glogc0.txt | tr -d ' ')
kc -n $NS delete groupmemberships.identity.krateo.io/$CTRL_GM --wait=false >/dev/null; chk "6.5-delete" $? "GroupMembership $CTRL_GM deleted"
waitfor 120 sh -c "! kubectl -n $NS get groupmemberships.identity.krateo.io/$CTRL_GM && ! kubectl -n $NS get $UGM/$CTRL_GM"
chk "6.5-gone" $? "$CTRL_GM and its KeycloakUserGroupMembership are gone"
waitfor 24 sh -c "kubectl -n $NS get events --field-selector involvedObject.kind=KeycloakUserGroupMembership,involvedObject.name=$CTRL_GM -o json | jq -e '[.items[]|select(.reason==\"DeletedExternalResource\")]|length>=1'" || true
rlog $UGM_RDC | tail -n +$((GLC0+1)) > $OUT/ugm-rdc-since-ctrl-delete.log
echo "Events on the KOG object $CTRL_GM:"; kc -n $NS get events --field-selector involvedObject.kind=KeycloakUserGroupMembership,involvedObject.name=$CTRL_GM -o json | jq -r '.items[]|[.reason,.type,(.message|.[0:160])]|@tsv'
echo "membership rdc log lines naming $CTRL_GM since the delete:"; grep -F $CTRL_GM $OUT/ugm-rdc-since-ctrl-delete.log | jq -r '[.timestamp,.msg]|@tsv' 2>/dev/null | cut -c1-220
NEV=$(event_count KeycloakUserGroupMembership $CTRL_GM DeletedExternalResource)
NLG=$(hits $OUT/ugm-rdc-since-ctrl-delete.log $CTRL_GM 'Successfully requested deletion|releasing finalizer|External resource is gone|[Dd]eleting external|[Dd]eleted external')
echo "CONTROL instrument: DeletedExternalResource events=$NEV, delete-ish rdc log lines=$NLG"
[ "${NEV:-0}" -ge 1 ] || [ "${NLG:-0}" -ge 1 ]; chk "6.5-delete-seen" $? "CONTROL: the delete instrument fires without the orphan annotation (events=$NEV, log lines=$NLG)"
for _ in $(seq 1 24); do G=$(groups_of ctrl); [ "$G" = '["/tenants"]' ] && break; sleep 5; done
[ "$G" = '["/tenants"]' ]; chk "6.5-removed" $? "CONTROL: ctrl is NO LONGER in /admins per the admin API (groups now $G)"

step "7. RETIRE the hand-made membership"
kc -n $NS annotate $UGM/$HAND_GM krateo.io/deletion-policy=orphan --overwrite >/dev/null; chk "7b-annotate" $? "KeycloakUserGroupMembership $HAND_GM annotated krateo.io/deletion-policy=orphan"
kc -n $NS get $UGM/$HAND_GM -o json | jq -e '.metadata.annotations["krateo.io/deletion-policy"]=="orphan"' >/dev/null; chk "7b-annotated" $? "annotation present"
rlog $UGM_RDC > $WK/glog0.txt; GL0=$(wc -l < $WK/glog0.txt | tr -d ' ')
kc -n $NS delete groupmemberships.identity.krateo.io/$HAND_GM --wait=false >/dev/null; chk "7c-delete" $? "GroupMembership $HAND_GM deleted"
waitfor 120 sh -c "! kubectl -n $NS get groupmemberships.identity.krateo.io/$HAND_GM && ! kubectl -n $NS get $UGM/$HAND_GM"
chk "7c-gone" $? "GroupMembership $HAND_GM and its KeycloakUserGroupMembership are gone"
rlog $UGM_RDC | tail -n +$((GL0+1)) > $OUT/ugm-rdc-since-retire.log
echo "membership rdc log since the retire (lines naming $HAND_GM):"; grep -F $HAND_GM $OUT/ugm-rdc-since-retire.log | cut -c1-300 | head -20
N=$(event_count KeycloakUserGroupMembership $HAND_GM DeletedExternalResource); [ "${N:-1}" = 0 ]; chk "7d-no-delete-event" $? "no DeletedExternalResource Event on the KeycloakUserGroupMembership $HAND_GM"
N=$(hits $OUT/ugm-rdc-since-retire.log $HAND_GM 'Successfully requested (deletion|delete)|[Dd]eleting external|[Dd]eleted external'); [ "${N:-1}" = 0 ]; chk "7d-no-delete-line" $? "no delete line naming $HAND_GM in the membership rdc log since the retire"
for i in 1 2; do
  G=$(groups_of $ADOPTEE_USER); [ "$G" = '["/admins"]' ]; chk "7d-still-admin-$i" $? "$ADOPTEE_USER still in $G per the admin API (read $i)"
  CG=$(groups_of ctrl); [ "$CG" = '["/tenants"]' ]; chk "7d-control-$i" $? "CONTROL: the group read works, ctrl is in $CG"
  kc -n $NS get groupmemberships.identity.krateo.io/$GM_CHART -o json | jq -e '.status.phase=="Member"' >/dev/null; chk "7d-chart-gm-$i" $? "chart GroupMembership still Member"
  [ $i = 1 ] && sleep 60
done

step "8. LATER UPGRADE: add control user ctrl2"
patch_users "[$U_CTRL,$U_ADOPT,$U_CTRL2]"; chk "8-revision" $? "the controller applied the new spec and the composition is Ready ($(rev))"
helm_dump after-ctrl2
waitfor 90 kc -n $NS wait --for=condition=Ready $KUSER/krateo-ctrl2 --timeout=5s; chk "8-ctrl2" $? "ctrl2 KeycloakUser Ready"
[ -n "$(uid_kc ctrl2)" ]; chk "8-ctrl2-kc" $? "CONTROL: ctrl2 created in Keycloak"
rlog $USER_RDC > $WK/ulog2.txt
N=$(hits $WK/ulog2.txt krateo-ctrl2 'Successfully requested creation'); [ "${N:-0}" -ge 1 ]; chk "8-ctl-log" $? "CONTROL: $N creation line(s) naming krateo-ctrl2"
sleep 30
reads r3

step "9. EXIT path (read only, nothing deleted)"
echo "KeycloakUser $ADOPTEE_OBJ metadata after adoption:"
jq '{annotations:(.metadata.annotations|with_entries(select(.key|test("helm|deletion-policy")))),labels:(.metadata.labels // {}),ownerReferences:(.metadata.ownerReferences // [])}' $OUT/user-r3.json
echo "chart GroupMembership $GM_CHART metadata:"
jq '{annotations:(.metadata.annotations // {}),labels:.metadata.labels,ownerReferences:(.metadata.ownerReferences // [])}' $OUT/gm-chart-r2.json
echo "A values removal of $ADOPTEE_OBJ: helm.sh/resource-policy=keep makes Helm leave the KeycloakUser; krateo.io/deletion-policy=orphan makes the KOG leave the Keycloak user if the CR is ever deleted. The chart GroupMembership has neither: it is deleted, and identity-lifecycle removes the user from the group."
if [ "$REALM_SOURCE" = tree ]; then
step "10. E-MAIL USERNAME: hand-made $ADOPTEE2_OBJ ($ADOPTEE2_USER) adopted via users[].name; its chart GroupMembership label must be the bounded form"
# What identity-lifecycle selects by (plumbing usernames/bounded.go, computed here independently of the chart's template): the
# raw username is not a label value (an "@"), so the label is Bounded(username, 56) and the annotation carries the raw username.
BOUNDED=$(python3 -I -c 'import hashlib,sys
u=sys.argv[1].encode()
p=bytes(c if (97<=c<=122 or 48<=c<=57 or c==45) else 45 for c in u)[:42]
print(p.decode()+"--"+hashlib.sha256(u).hexdigest()[:12])' "$ADOPTEE2_USER")
echo "Bounded($ADOPTEE2_USER, 56) computed here = $BOUNDED"
sed -e "s/^  name: $ADOPTEE_OBJ\$/  name: $ADOPTEE2_OBJ/" -e "s/^  username: $ADOPTEE_USER\$/  username: $ADOPTEE2_USER/" -e "s/^  email: .*/  email: $ADOPTEE2_USER/" $WK/hand-user.yaml > $WK/hand-user2.yaml
grep -q "name: $ADOPTEE2_OBJ\$" $WK/hand-user2.yaml && grep -q "username: $ADOPTEE2_USER\$" $WK/hand-user2.yaml; chk "10-yaml" $? "hand-made user manifest derived from $ADOPTEE_OBJ's"
kc apply -f $WK/hand-user2.yaml >/dev/null; chk "10-apply" $? "hand-made $ADOPTEE2_OBJ applied with kubectl"
waitfor 90 kc -n $NS wait --for=condition=Ready $KUSER/$ADOPTEE2_OBJ --timeout=5s; chk "10-ready" $? "$ADOPTEE2_OBJ Ready"
[ -n "$(uid_kc $ADOPTEE2_USER)" ]; chk "10-kc" $? "user $ADOPTEE2_USER exists in Keycloak"
BASE2_UID=$(kc -n $NS get $KUSER/$ADOPTEE2_OBJ -o jsonpath='{.metadata.uid}')
patch_users "[$U_CTRL,$U_ADOPT,$U_CTRL2,$U_ADOPT2]"; chk "10-revision" $? "the controller applied the new spec and the composition is Ready ($(rev))"
GM2=$(membership_name $REALM $ADOPTEE2_USER admins); echo "kr.membershipName($REALM, $ADOPTEE2_USER, admins) computed here = $GM2"
waitfor 120 sh -c "kubectl -n $NS get groupmemberships.identity.krateo.io/$GM2 -o json | jq -e '.status.phase==\"Member\"'"; chk "10-member" $? "chart GroupMembership $GM2 phase Member"
kc -n $NS get groupmemberships.identity.krateo.io/$GM2 -o json > $OUT/gm-adoptee2.json
jq -e --arg b "$BOUNDED" '.metadata.labels["identity.krateo.io/user"]==$b' $OUT/gm-adoptee2.json >/dev/null
chk "10-label" $? "label identity.krateo.io/user is the bounded form $BOUNDED (got $(jq -r '.metadata.labels["identity.krateo.io/user"]' $OUT/gm-adoptee2.json))"
jq -e --arg u "$ADOPTEE2_USER" '.metadata.annotations["identity.krateo.io/username"]==$u' $OUT/gm-adoptee2.json >/dev/null
chk "10-annotation" $? "annotation identity.krateo.io/username carries the raw username (got $(jq -r '.metadata.annotations["identity.krateo.io/username"]' $OUT/gm-adoptee2.json))"
jq -e --arg u "$ADOPTEE2_USER" '.spec.username==$u' $OUT/gm-adoptee2.json >/dev/null; chk "10-spec" $? "spec.username is the raw username"
# identity-lifecycle's own selection (the leaver deletes what this finds): the bounded label value selects exactly this membership
SEL=$(kc -n $NS get groupmemberships.identity.krateo.io -l "identity.krateo.io/user=$BOUNDED" -o json | jq -c '[.items[].metadata.name]')
[ "$SEL" = "[\"$GM2\"]" ]; chk "10-selection" $? "kubectl get groupmemberships -l identity.krateo.io/user=$BOUNDED finds exactly $GM2 (got $SEL)"
kc -n $NS get $KUSER/$ADOPTEE2_OBJ -o json | jq -e --arg u "$BASE2_UID" '.metadata.uid==$u' >/dev/null; chk "10-uid" $? "KeycloakUser $ADOPTEE2_OBJ adopted in place: the SAME uid ($BASE2_UID)"
G=$(groups_of $ADOPTEE2_USER); [ "$G" = '["/admins"]' ]; chk "10-kc-group" $? "$ADOPTEE2_USER is in $G in Keycloak"
fi

echo "SUMMARY FAILS=$FAILS $(now)"
exit $FAILS
