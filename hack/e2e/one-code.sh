# Sourced by hack/e2e/second-factor.sh when LEG=one-code, after the same installation (Keycloak, authn, the provider, a real browser). Not run alone.
#
# A person who gives the code in the same sign-in is asked for it once. This tree is installed with stepUpLadder.realmFlow, security keys, and the three secondFactor switches on
# (group admins). Three KeycloakClient objects are created directly (not through this chart):
#   Z   public, standard flow only, PKCE S256, the groups and amr mappers, a KeycloakClientFlowBinding (browser) to the ladder's flow, and a minimum level (level 2)
#   X   the same without the minimum level (the address asks for level 2)
#   P   the same without the binding and without the minimum level
# Rows (hack/e2e/one-code.py): members and people outside the group, with and without a code app, with a key, in a fresh browser, in a second request, after a session at P.
# OC_MEASURE=1 prints every row. Uses what second-factor.sh defined: kc, hm, rel, py, pass, fail, settle, want_state, waitfor, api, CHARTTGZ.

OCFLOW=krateo-portal-stepup-levels
ocpy() { mkdir -p $OUT/shots; env SHOTS=$OUT/shots PUBLIC=$KC_PUBLIC_URL LOCAL=$LOCAL TLS_PORT=$TLS_PORT REALM=$REALM PORTAL=$CLIENT APPCLIENT=$APPC CALLBACK=$CALLBACK \
  AUTHN_URL=$AUTHN_LOCAL OIDC_NAME=$OIDCNAME BOOT_ID_FILE=$WK/boot-id BOOT_SECRET_FILE=$WK/boot-secret WORK=$WK OC_MEASURE="${OC_MEASURE:-}" \
  "$WK/venv/bin/python" -I -u $HERE/${OCPY:-one-code.py} "$@"; }
ocrows() { ocpy "$@" 2>&1 | tee -a $OUT/rows-oc-$1.log | grep -E '^(PASS|FAIL|INFO|ROW|MARK)'; FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/rows-oc-$1.log))); }
oc_client() { # oc_client NAME MINIMUM(a level name, or empty)
  local minimum=""; [ -n "$2" ] && minimum="
    minimum.acr.value: \"$2\""
  kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClient
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  clientId: $1
  name: $1
  enabled: true
  protocol: openid-connect
  publicClient: true
  standardFlowEnabled: true
  implicitFlowEnabled: false
  directAccessGrantsEnabled: false
  serviceAccountsEnabled: false
  redirectUris:
    - $CALLBACK
  attributes:
    pkce.code.challenge.method: S256$minimum
  protocolMappers:
    - name: groups
      protocol: openid-connect
      protocolMapper: oidc-group-membership-mapper
      consentRequired: false
      config:
        full.path: "false"
        claim.name: groups
        id.token.claim: "true"
        access.token.claim: "true"
        userinfo.token.claim: "true"
    - name: amr
      protocol: openid-connect
      protocolMapper: oidc-amr-mapper
      consentRequired: false
      config:
        id.token.claim: "true"
        access.token.claim: "true"
        introspection.token.claim: "true"
YAML
}
oc_binding() { # oc_binding CLIENT
  kc -n $NS apply -f - >/dev/null <<YAML
apiVersion: keycloak.ogen.krateo.io/v1
kind: KeycloakClientFlowBinding
metadata:
  name: $1
  namespace: $NS
spec:
  configurationRef:
    name: keycloak-admin
    namespace: $NS
  realm: $REALM
  clientId: $1
  type: browser
  flowAlias: $OCFLOW
YAML
}
oc_ready() { kc -n $NS get "$1" "$2" -o json | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length==1' >/dev/null 2>&1; }
oc_setup() {
  step "0. this tree with realmFlow, keys and every secondFactor switch on"
  rel install true true true && pass "install" || { fail "install"; tail -20 $WK/rel.log; exit 1; }
  settle && pass "every object of the release is Ready" || { fail "objects not Ready"; exit 1; }
  want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "state: $(state)" || { fail "state: $(state)"; exit 1; }
  py setup | tee -a $OUT/setup.log
  step "1. three clients that another chart declares"
  oc_client oc-z gold; oc_client oc-x ""; oc_client oc-p ""
  for c in oc-z oc-x oc-p; do
    waitfor 60 oc_ready keycloakclient.keycloak.ogen.krateo.io $c && pass "KeycloakClient $c is Ready" || fail "KeycloakClient $c is not Ready"
  done
  oc_binding oc-z; oc_binding oc-x
  for c in oc-z oc-x; do
    waitfor 60 oc_ready keycloakclientflowbinding.keycloak.ogen.krateo.io $c && pass "KeycloakClientFlowBinding $c is Ready" || fail "KeycloakClientFlowBinding $c is not Ready"
  done
}

if [ -z "${OC_NO_RUN:-}" ]; then
oc_setup
step "2. rows"
ocrows rows
echo; echo "== done FAILS=$FAILS $(now) =="
exit $FAILS
fi
