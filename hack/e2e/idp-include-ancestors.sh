#!/usr/bin/env bash
# Kind end-to-end of identityProviders[].mappers[].includeAncestors against a real Keycloak, with a REAL brokered sign-in. THIS chart (the
# working tree) is the realm under test (release gc); a second realm of the same Keycloak is the upstream OIDC provider. The upstream
# realm, its users and passwords are test fixtures made through the admin API (they are not under test; the realm under test is).
#
#   KC_CHART_VERSION=0.10.0 KOG_VERSION=0.27.0 OASGEN_VERSION=1.17.0 hack/e2e/idp-include-ancestors.sh
#
# Setup: groups tenants -> [test, other]; groupsFullPath true; one OIDC and one SAML provider (same assertions for both), FORCE, mappers team-a -> /tenants/test and
# team-b -> /tenants/other, both includeAncestors: true. Acceptance lines (PASS/FAIL), the exit status is the number of FAIL lines:
#   render   per provider, exactly one generated ancestor-tenants-<hash> mapper next to the declared ones, and Keycloak holds the
#            generated mapper with group /tenants, regex ^(team-a|team-b)$, syncMode FORCE
#   signin   a team-a user's downstream id_token groups claim is exactly {/tenants, /tenants/test}; team-b's {/tenants, /tenants/other}
#   controls a user in an upstream group nothing maps gets []; a user in upstream group team-a-ext gets [] (the regex is anchored);
#            a user in no upstream group gets []
#   leave    after the team-a user is removed from team-a upstream and signs in again, the claim is [] (FORCE removes /tenants too)
# Every credential is generated inside this script and never printed. Query strings are never traced.
set -uo pipefail
OASGENV=${OASGEN_VERSION:?OASGEN_VERSION} AUTHNV=${AUTHN_VERSION:-0.61.0} SNOWV=${SNOWPLOW_VERSION:-1.12.90} KCCHARTV=${KC_CHART_VERSION:-0.10.0} KOGV=${KOG_VERSION:?KOG_VERSION (a keycloak-config-kog release serving KeycloakClientDefaultClientScope)}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CHART=$ROOT/helm/krateo-keycloak-realm
NAME=kc-idp-ancestors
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
UP=upstream
# The upstream realm is served under its own host name (a second Service of the same Keycloak), so the realm under test, in the same
# Keycloak, reaches it on a URL that resolves inside the cluster.
UPSTREAM_URL=http://upstream-idp.keycloak-system.svc.cluster.local:8080
CALLBACK=http://127.0.0.1:65500/callback
PF_PID=
SG=keycloaksubgroup.keycloak.ogen.krateo.io
KG=keycloakgroup.keycloak.ogen.krateo.io
cleanup() {
  rc=$?
  echo "== cleanup rc=$rc $(now)"
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  if [ -s "$KCFG" ]; then
    kc get pods -A -o wide > "$OUT/final-pods.txt" 2>&1
    kc -n $NS get restdefinition,$SG,$KG,keycloakidentityproviders,keycloakidentityprovidermappers -o yaml 2>&1 | sed -E 's/(password|secret|signingCertificate)[^ ]*: .*/\1: [redacted]/I' > "$OUT/crs.yaml"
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
uapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms/$UP$p" "$@"; }
rapi() { local m=$1 p=$2; shift 2; curl -sS -X "$m" -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' "$LOCAL/admin/realms$p" "$@"; }

step "the upstream realm (a test fixture, made through the admin API): groups, users, one confidential OIDC client"
kc -n keycloak-system get svc keycloak-service -o json | jq '{apiVersion:"v1",kind:"Service",metadata:{name:"upstream-idp"},spec:{selector:.spec.selector,ports:[{port:8080,targetPort:.spec.ports[0].targetPort}]}}' | kc -n keycloak-system apply -f - >/dev/null \
  && pass "Service upstream-idp created (same pods as keycloak-service)" || { fail "Service upstream-idp"; exit 1; }
c=$(jq -n --arg r $UP --arg f "$UPSTREAM_URL" '{realm:$r,enabled:true,attributes:{frontendUrl:$f}}' | rapi POST "" --data-binary @- -o /dev/null -w '%{http_code}')
[ "$c" = 201 ] && pass "upstream realm $UP created" || { fail "upstream realm: HTTP $c"; exit 1; }
[ "$(curl -fsS "$LOCAL/realms/$UP/.well-known/openid-configuration" | jq -r .issuer)" = "$UPSTREAM_URL/realms/$UP" ] && pass "upstream issuer is $UPSTREAM_URL/realms/$UP (frontendUrl)" || fail "upstream issuer differs"
for g in team-a team-b team-c team-a-ext; do uapi POST /groups -d "$(jq -nc --arg n $g '{name:$n}')" -o /dev/null; done
uapi GET /groups | jq -e '[.[].name] | sort == ["team-a","team-a-ext","team-b","team-c"]' >/dev/null && pass "upstream groups: team-a, team-a-ext, team-b, team-c" || fail "upstream groups: $(uapi GET /groups | jq -c '[.[].name]')"
gen > $WK/up-secret
jq -n --rawfile s $WK/up-secret --arg cb "$KC_PUBLIC_URL/realms/$REALM/broker/upstream-oidc/endpoint" \
  '{clientId:"downstream-broker",protocol:"openid-connect",publicClient:false,standardFlowEnabled:true,directAccessGrantsEnabled:false,secret:$s,redirectUris:[$cb],
    protocolMappers:[{name:"groups",protocol:"openid-connect",protocolMapper:"oidc-group-membership-mapper",config:{"claim.name":"groups","full.path":"false","id.token.claim":"true","access.token.claim":"true","userinfo.claim":"true"}}]}' > $WK/up-client.json
c=$(uapi POST /clients --data-binary @$WK/up-client.json -o /dev/null -w '%{http_code}'); rm -f $WK/up-client.json
[ "$c" = 201 ] && pass "upstream client downstream-broker created (confidential, groups claim without full paths)" || { fail "upstream client: HTTP $c"; exit 1; }
# the same secret, by reference, for the provider under test
kc -n $NS create secret generic upstream-oidc-client --from-file=clientSecret=$WK/up-secret >/dev/null && pass "Secret upstream-oidc-client created for clientSecretRef" || fail "client secret Secret"
# the SAML client: its client id is the entity id the realm under test uses as a service provider (signed assertions, POST binding)
jq -n --arg e "$KC_PUBLIC_URL/realms/$REALM" --arg acs "$KC_PUBLIC_URL/realms/$REALM/broker/upstream-saml/endpoint" \
  '{clientId:$e,protocol:"saml",enabled:true,redirectUris:[$acs],
    attributes:{"saml.server.signature":"true","saml.assertion.signature":"false","saml.force.post.binding":"true","saml.authnstatement":"true","saml.signature.algorithm":"RSA_SHA256","saml.client.signature":"false","saml_name_id_format":"username","saml_assertion_consumer_url_post":$acs,"saml_single_logout_service_url_post":($acs+"/logout_response")},
    protocolMappers:[
      {name:"email",protocol:"saml",protocolMapper:"saml-user-property-mapper",config:{"user.attribute":"email","attribute.name":"email","friendly.name":"email","attribute.nameformat":"Basic"}},
      {name:"firstName",protocol:"saml",protocolMapper:"saml-user-property-mapper",config:{"user.attribute":"firstName","attribute.name":"firstName","friendly.name":"firstName","attribute.nameformat":"Basic"}},
      {name:"lastName",protocol:"saml",protocolMapper:"saml-user-property-mapper",config:{"user.attribute":"lastName","attribute.name":"lastName","friendly.name":"lastName","attribute.nameformat":"Basic"}},
      {name:"groups",protocol:"saml",protocolMapper:"saml-group-membership-mapper",config:{"attribute.name":"groups","friendly.name":"groups","full.path":"false","single":"false","attribute.nameformat":"Basic"}}]}' > $WK/up-saml.json
c=$(uapi POST /clients --data-binary @$WK/up-saml.json -o /dev/null -w '%{http_code}'); rm -f $WK/up-saml.json
[ "$c" = 201 ] && pass "upstream SAML client created (entity id = the realm under test, signed assertions, groups attribute without full paths)" || { fail "upstream SAML client: HTTP $c"; exit 1; }
uid() { uapi GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
ugid() { uapi GET "/group-by-path/$1" | jq -r '.id // empty'; }
mkuser() { # mkuser NAME GROUP-or-empty
  local n=$1 g=$2 id c
  c=$(jq -nc --arg u $n '{username:$u,email:($u+"@example.invalid"),firstName:"First",lastName:"Last",enabled:true,emailVerified:true}' | uapi POST /users --data-binary @- -o /dev/null -w '%{http_code}')
  [ "$c" = 201 ] || { fail "upstream user $n: HTTP $c"; return; }
  id=$(uid $n)
  gen > $WK/pw-$n
  jq -n --rawfile v $WK/pw-$n '{type:"password",temporary:false,value:$v}' | uapi PUT /users/$id/reset-password --data-binary @- -o /dev/null
  [ -z "$g" ] || uapi PUT /users/$id/groups/$(ugid $g) -o /dev/null
}
mkuser u-a team-a; mkuser u-rm team-a; mkuser u-b team-b; mkuser u-c team-c; mkuser u-ext team-a-ext; mkuser u-none ""
mkuser s-a team-a; mkuser s-rm team-a; mkuser s-b team-b; mkuser s-c team-c; mkuser s-ext team-a-ext; mkuser s-none ""
ugroups() { uapi GET "/users/$1/groups" | jq -c '[.[].name] | sort'; }
[ "$(ugroups $(uid u-a))" = '["team-a"]' ] && [ "$(ugroups $(uid u-ext))" = '["team-a-ext"]' ] && [ "$(ugroups $(uid u-none))" = '[]' ] && pass "upstream users: u-a in team-a, u-ext in team-a-ext, u-none in no group" || fail "upstream users' groups differ"

step "release gc: THIS chart with identityProviders[].mappers[].includeAncestors"
cat > $WK/dn-values.yaml <<YAML
realm:
  name: $REALM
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
groupsFullPath: true
groups:
  - name: tenants
    children:
      - name: test
      - name: other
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
  - alias: upstream-saml
    providerId: saml
    trustEmail: true
    firstBrokerLoginFlowAlias: first broker login
    syncMode: FORCE
    saml:
      entityId: $KC_PUBLIC_URL/realms/$REALM
      idpEntityId: $UPSTREAM_URL/realms/$UP
      singleSignOnServiceUrl: $UPSTREAM_URL/realms/$UP/protocol/saml
      validateSignature: true
      wantAuthnRequestsSigned: false
      postBindingAuthnRequest: true
      postBindingResponse: true
      nameIDPolicyFormat: urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified
      principalType: SUBJECT
    # No pinned certificate: Keycloak reads the upstream realm's signing keys from its descriptor.
    config:
      useMetadataDescriptorUrl: "true"
      metadataDescriptorUrl: $UPSTREAM_URL/realms/$UP/protocol/saml/descriptor
    mappers:
      - name: team-a-to-group
        type: saml-advanced-group-idp-mapper
        syncMode: FORCE
        group: /tenants/test
        includeAncestors: true
        attributes:
          - key: groups
            value: team-a
      - name: team-b-to-group
        type: saml-advanced-group-idp-mapper
        syncMode: FORCE
        group: /tenants/other
        includeAncestors: true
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
YAML
hm install gc $CHARTTGZ -n $NS -f $WK/dn-values.yaml > $WK/r1.log 2>&1 && pass "release gc installed" || { fail "release gc"; tail -20 $WK/r1.log; exit 1; }
until_cmd 120 5 ready keycloakrealm.keycloak.ogen.krateo.io gc && pass "realm gc Ready" || { fail "realm not Ready"; kc -n $NS get keycloakrealm; exit 1; }
IDPK=keycloakidentityprovider.keycloak.ogen.krateo.io; IDMK=keycloakidentityprovidermapper.keycloak.ogen.krateo.io
until_cmd 120 5 ready $KG gc-tenants && pass "KeycloakGroup tenants Ready" || { fail "tenants not Ready"; exit 1; }
gid() { api GET "/group-by-path/$1" | jq -r '.id // empty'; }
has_group() { [ -n "$(gid "$1")" ]; }
until_cmd 90 5 has_group tenants/test && until_cmd 90 5 has_group tenants/other && pass "/tenants/test and /tenants/other exist in Keycloak" || { fail "a declared subgroup was not created"; exit 1; }
# the mappers: wait for the state (Keycloak lists them all), never for Ready alone
idm() { api GET /identity-provider/instances/$1/mappers; }
mappers_present() { [ "$(idm $1 | jq 'length')" = $2 ]; }
step "render: per provider, two declared source mappers and ONE generated ancestor mapper, in the cluster and in Keycloak"
for spec in upstream-oidc:3:oidc-advanced-group-idp-mapper:are.claim.values.regex:claims upstream-saml:6:saml-advanced-group-idp-mapper:are.attribute.values.regex:attributes; do
  IFS=: read -r idp want_n mtype rxkey pairkey <<< "$spec"
  until_cmd 120 5 mappers_present $idp $want_n && pass "$idp: Keycloak holds $want_n mappers" || { fail "$idp: mapper count in Keycloak: $(idm $idp | jq -c '[.[].name]')"; kc -n $NS get $IDMK; exit 1; }
  [ "$(kc -n $NS get $IDMK -o json | jq --arg a $idp '[.items[] | select(.spec.alias == $a)] | length')" = $want_n ] && pass "render: $idp has exactly $want_n KeycloakIdentityProviderMapper objects" || fail "render: $idp object count differs"
  kc -n $NS get $IDMK -o json | jq -e --arg a $idp '[.items[] | select(.spec.alias == $a) | .spec.name] | map(select(startswith("ancestor-"))) | length == 1 and (.[0] | startswith("ancestor-tenants-"))' >/dev/null \
    && pass "render: $idp has exactly one generated mapper, ancestor-tenants-<hash>" || fail "render: $idp generated mappers: $(kc -n $NS get $IDMK -o json | jq -c --arg a $idp '[.items[] | select(.spec.alias == $a) | .spec.name]')"
  idm $idp | jq -e --arg t $mtype --arg rk $rxkey --arg pk $pairkey '.[] | select(.name | startswith("ancestor-tenants-")) | .identityProviderMapper == $t and .config.group == "/tenants" and .config.syncMode == "FORCE"
     and .config[$rk] == "true" and (.config[$pk] | fromjson) == [{"key":"groups","value":"^(team-a|team-b)$"}]' >/dev/null \
    && pass "render: $idp: Keycloak holds the ancestor mapper: group /tenants, syncMode FORCE, regex true, groups ^(team-a|team-b)\$" || fail "render: $idp: the ancestor mapper in Keycloak is $(idm $idp | jq -c '.[] | select(.name | startswith("ancestor-"))')"
done

step "brokered sign-in: a browser's exchange, played with curl and one cookie jar"
# The sign-in needs the portal client and the provider in Keycloak: wait for that state itself (a sign-in before the client exists is HTTP 400).
client_present() { [ "$(api GET "/clients?clientId=downstream-app" | jq 'length')" = 1 ]; }
idp_present() { [ "$(api GET /identity-provider/instances/upstream-oidc | jq -r .alias)" = upstream-oidc ]; }
until_cmd 120 5 client_present && pass "the client downstream-app exists in Keycloak" || { fail "client downstream-app never appeared"; kc -n $NS get keycloakclient.keycloak.ogen.krateo.io; exit 1; }
until_cmd 60 5 idp_present && pass "the identity provider upstream-oidc exists in Keycloak" || { fail "provider never appeared"; exit 1; }
VERIFIER=$(openssl rand -hex 32); CHALLENGE=$(printf %s "$VERIFIER" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
pub2local() { local u=${1//$KC_PUBLIC_URL/$LOCAL}; echo "${u//$UPSTREAM_URL/$LOCAL}"; }
trace_url() { echo "$1" | sed -E 's#\?.*##'; }
drive() { # drive USER -> RESULT=callback | loginerror | stuck ; CODE
  local user=$1 url method=GET logins=0 i code loc kind action jar hdr page body out
  jar=$WK/jar-$user-$RANDOM; hdr=$WK/hdr; page=$WK/page.html; body=$WK/body
  : > $jar; RESULT=stuck; LAST_PAGE_ERR=; CODE=
  url="$LOCAL/realms/$REALM/protocol/openid-connect/auth?client_id=downstream-app&response_type=code&scope=openid&redirect_uri=$CALLBACK&kc_idp_hint=$IDP&code_challenge=$CHALLENGE&code_challenge_method=S256"
  for i in $(seq 1 25); do
    if [ "$method" = POST ]; then
      code=$(curl -sS -b $jar -c $jar -o $page -D $hdr -w '%{http_code}' -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data-binary @$body "$url")
    else
      code=$(curl -sS -b $jar -c $jar -o $page -D $hdr -w '%{http_code}' "$url")
    fi
    echo "  [$user] hop $i $method $(trace_url "$url") -> $code"
    case $code in
      30?)
        loc=$(grep -i '^location:' $hdr | head -1 | tr -d '\r' | sed -E 's/^[Ll]ocation: *//')
        case "$loc" in "$CALLBACK"*) RESULT=callback; CODE=$(echo "$loc" | sed -nE 's/.*[?&]code=([^&]*).*/\1/p'); return;; esac
        case "$loc" in http*) ;; /*) loc="$LOCAL$loc";; esac
        url=$(pub2local "$loc"); method=GET;;
      200)
        out=$(BROKER_USER=$user BROKER_PASS=$(cat "$WK/pw-$user") python3 -I "$HERE/form.py" $page $body)
        kind=$(echo "$out" | jq -r .kind); action=$(echo "$out" | jq -r .action)
        echo "  [$user] page kind=$kind"
        case $kind in
          login) logins=$((logins+1)); if [ $logins -ge 2 ]; then RESULT=loginerror; LAST_PAGE_ERR=$(echo "$out" | jq -r .error); return; fi;;
          autosubmit) ;;
          *) RESULT=stuck; LAST_PAGE_ERR=$(echo "$out" | jq -r .error); cp $page "$OUT/stuck-$user.html"; return;;
        esac
        url=$(pub2local "$action"); method=POST;;
      *) RESULT=stuck; LAST_PAGE_ERR="HTTP $code"; cp $page "$OUT/stuck-$user.html"; return;;
    esac
  done
}
claims() { local p; p=$(printf %s "$1" | cut -d. -f2 | tr '_-' '/+'); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; printf %s "$p" | base64 -d 2>/dev/null; }
# the downstream portal client's groups claim for the sign-in just driven (the code exchange; no token is printed)
id_groups() {
  local c; c=$(curl -sS -o $WK/dtok.json -w '%{http_code}' -X POST "$LOCAL/realms/$REALM/protocol/openid-connect/token" -d grant_type=authorization_code -d client_id=downstream-app \
    --data-urlencode "code=$CODE" --data-urlencode "redirect_uri=$CALLBACK" --data-urlencode "code_verifier=$VERIFIER")
  [ "$c" = 200 ] || { echo "ERR$c"; return; }
  claims "$(jq -r .id_token $WK/dtok.json)" | jq -c '(.groups // []) | sort'
}
dn_uid() { api GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'; }
dn_groups() { api GET "/users/$(dn_uid "$1")/groups" | jq -c '[.[].path] | sort'; }
signin() { # signin USER WANT-JSON LABEL: the token's groups claim and the downstream membership both equal WANT (order-insensitive)
  local u=$1 want=$2 label=$3 got mem
  drive $u
  [ "$RESULT" = callback ] || { fail "signin: $u sign-in ended RESULT=$RESULT ($LAST_PAGE_ERR)"; return; }
  got=$(id_groups); mem=$(dn_groups $u)
  [ "$got" = "$want" ] && pass "signin: $label: $u token groups claim == $want" || fail "signin: $label: $u token groups claim is $got, want $want"
  [ "$mem" = "$want" ] && pass "signin: $label: $u downstream group membership == $want" || fail "signin: $label: $u membership is $mem, want $want"
}
legs() { # legs PREFIX IDP LABEL: the sign-in assertions of one protocol
  local p=$1; IDP=$2
  step "$3: brokered sign-ins through $IDP"
  signin $p-a '["/tenants","/tenants/test"]' "$3 team-a"
  signin $p-b '["/tenants","/tenants/other"]' "$3 team-b"
  signin $p-c '[]' "$3 control: upstream group team-c, which nothing maps"
  signin $p-ext '[]' "$3 anchor control: upstream group team-a-ext (the ancestor regex is anchored)"
  signin $p-none '[]' "$3 control: no upstream group"
  step "$3 leave: removing the user from team-a upstream, then signing in again"
  signin $p-rm '["/tenants","/tenants/test"]' "$3 before removal: $p-rm in team-a"
  local c; c=$(uapi DELETE /users/$(uid $p-rm)/groups/$(ugid team-a) -o /dev/null -w '%{http_code}')
  [ "$c" = 204 ] && [ "$(ugroups $(uid $p-rm))" = '[]' ] && pass "$3 leave: $p-rm removed from team-a upstream (upstream groups [])" || fail "$3 leave: removal HTTP $c, groups $(ugroups $(uid $p-rm))"
  signin $p-rm '[]' "$3 after removal: $p-rm signs in again (FORCE removes /tenants/test AND /tenants)"
}
legs u upstream-oidc oidc
legs s upstream-saml saml

echo; echo "SUMMARY fails=$FAILS keycloak=$KCVER kog=$KOGV"
exit $FAILS
