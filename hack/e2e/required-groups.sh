# Sourced by hack/e2e/second-factor.sh when LEG=required-groups, after the same installation (Keycloak, authn, the provider, a real browser). Not run alone.
#
# authn can refuse the members of listed groups unless the sign-in PROVED a second factor (authn chart value secondFactor.requiredGroups, full paths). This leg
# runs it against THIS chart's levels: groupsFullPath, stepUpLadder.realmFlow, secondFactor.amr and secondFactor.oidcConfig (stepUp Require) on, and
# secondFactor.enabled OFF (Keycloak itself asks the members for nothing; authn asks, and the person gives the code at Keycloak's second-factor address).
# Every row goes through the portal client and authn's /oidc/login: the pages are played in the real browser, authn is called as the portal does
# (hack/e2e/realm-flow.py, command rg). Rows: a member with an app, one without, a person outside the list, a group below a listed one, two listed groups,
# the way back (the list emptied) and the wrong order (list on, secondFactor.oidcConfig off), what a member meets at a client that does not go through
# authn, security keys on and off again, and hack/second-factor-count.sql against people known beforehand.
# Uses what second-factor.sh defined: kc, hm, py, pass, fail, settle, want_state, waitfor, api, admin_token, oidc_methods, step_up_field, CHARTTGZ, the variables.

RGKEYS=false
RGOIDC=true
RGENABLED=false
RGPROFILE=false
rg_values() { # the values of this leg; RGKEYS (realmFlowSecurityKeys) and RGOIDC (secondFactor.oidcConfig.enabled)
  cat <<YAML
realm:
  name: $REALM
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
configuration:
  name: keycloak-admin
userProfile:
  enabled: $RGPROFILE
emailActionsClient:
  enabled: false
parentClient:
  enabled: true
  clientId: $CLIENT
  redirectUris:
    - $CALLBACK
publicClients:
  - clientId: $APPC
    redirectUris:
      - $CALLBACK
groupsFullPath: true
groups:
  - name: admins
    children:
      - name: ops
  - name: approvers
  - name: devs
oidcConfig:
  enabled: true
  keycloakUrl: $KC_PUBLIC_URL
  discoveryUrl: $KC_URL/realms/$REALM/.well-known/openid-configuration
  allowedGroups:
    - admins
    - admins/ops
    - approvers
    - devs
  stepUp:
    acrValues:
      - gold
stepUpLadder:
  enabled: true
  realmFlow: true
  realmFlowSecurityKeys: $RGKEYS
resetCredentials:
  disableOtpReset: true
  forceLogin: true
secondFactor:
  amr:
    enabled: true
  oidcConfig:
    enabled: $RGOIDC
    stepUp: "$([ "$RGOIDC" = true ] && echo Require)"
  enabled: $RGENABLED
  groups:
    - admins
YAML
}
rg_rel() { # rg_rel install|upgrade ; the log is $WK/rel.log
  rg_values > $WK/rg-values.yaml
  if [ "$1" = install ]; then hm install sf "$CHARTTGZ" -n $NS -f $WK/rg-values.yaml > $WK/rel.log 2>&1
  else hm upgrade sf "$CHARTTGZ" -n $NS -f $WK/rg-values.yaml > $WK/rel.log 2>&1; fi
}
step_up_field() { kc -n $NS get oidcconfig $OIDCNAME -o json | jq -r '.spec.secondFactor.stepUp // "absent"'; }
# the setting authn's chart renders into its ConfigMap (a JSON list, only when the list is not empty); "unset" when no ConfigMap holds it
rg_env() { kc -n $NS get cm -o json | jq -c '[.items[].data.AUTHN_SECOND_FACTOR_REQUIRED_GROUPS // empty | fromjson] | first // "unset"'; }
authn_pods() { kc -n $NS get pods -o json | jq -r '[.items[]|select(.metadata.name|startswith("authn-"))|select(.metadata.deletionTimestamp|not)|.metadata.uid]|sort|join(",")'; }
authn_list() { # authn_list JSON-LIST: the list authn refuses without proof, rolled on its own (the chart value secondFactor.requiredGroups)
  local pods0; pods0=$(authn_pods)
  hm upgrade authn ./authn-$AUTHNV.tgz -n $NS --reuse-values --set-json "secondFactor.requiredGroups=$1" > $WK/au.log 2>&1 || { fail "authn upgrade with requiredGroups $1"; tail -5 $WK/au.log; return 1; }
  kc -n $NS patch deploy authn --type json -p '[{"op":"add","path":"/spec/template/spec/containers/0/livenessProbe/initialDelaySeconds","value":90}]' >/dev/null 2>&1
  kc -n $NS rollout status deploy/authn --timeout=600s >/dev/null || { fail "authn not Ready with requiredGroups $1"; return 1; }
  steady authn "$AUTHN_LOCAL/strategies" || { fail "authn is not steady behind the port-forward with requiredGroups $1"; return 1; }
  waitfor 36 bash -c "curl -fsS $AUTHN_LOCAL/strategies | jq -e '[.[]|select(.kind==\"oidc\" and .name==\"$OIDCNAME\")]|length==1'" || { fail "authn does not list the OIDCConfig"; return 1; }
  local env; env=$(rg_env)
  [ "$(authn_pods)" != "$pods0" ] && echo "INFO  authn restarted when its list changed to $1 (a new pod; the list is a setting of its Deployment)" || echo "INFO  authn did NOT restart when its list changed to $1"
  if [ "$1" = '[]' ]; then [ "$env" = '"unset"' ] && pass "authn runs with no required group (the setting is not rendered)" || fail "authn is told $env with an empty list"
  else [ "$env" = "$1" ] && pass "authn runs with requiredGroups $env" || fail "authn is told $env, want $1"; fi
}
rgrows() { # rgrows PHASE MINIMUM-VERDICTS ARGS... : the rows of one phase; verdicts are printed and counted, and a run that gave fewer verdicts than expected is a FAIL
  local ph=$1 min=$2 L; shift 2
  L=$(mktemp "$OUT/rows-rg-$ph-XXXXXX.log")
  py ${RGCMD:-rg} "$@" 2>&1 | tee -a "$L" | grep -E '^(PASS|FAIL|INFO)'
  FAILS=$((FAILS + $(grep -c '^FAIL' "$L")))
  local n; n=$(grep -cE '^(PASS|FAIL)' "$L")
  [ "$n" -ge "$min" ] && pass "phase $ph ran to the end ($n verdicts, at least $min expected)" || { fail "phase $ph gave $n verdicts, expected at least $min"; tail -8 "$L"; }
}
rgrows2() { RGCMD=rg2 rgrows "$@"; }
authn_warns() { kc -n $NS logs deploy/authn --tail=-1 2>/dev/null | grep -ci warn; }
grp_ready() { curl -fsS -o /dev/null -H "Authorization: Bearer $(admin_token)" "$LOCAL/admin/realms/$REALM/group-by-path/$1"; }
dbq_count() { # dbq_count GROUP [OLDFLOW] [ALIASES]: the lines of hack/second-factor-count.sql
  kc -n keycloak-system exec -i deploy/keycloak-postgres -- psql -X -qAt -v ON_ERROR_STOP=1 -U keycloak -d keycloak -v realm=$REALM -v group="$1" -v oldflow="${2:-krateo-portal-stepup}" -v aliases="${3:-}" \
    < "$ROOT/hack/second-factor-count.sql" 2>> $WK/count.err
}
cnt() { dbq_count "${2:-sqlcheck}" "${3:-}" "${4:-}" | awk -F'|' -v w="$1" '$2 == w {print $3}'; }
cnt_is() { # cnt_is WHAT WANT TEXT
  local got; got=$(cnt "$1"); [ "$got" = "$2" ] && pass "second-factor-count.sql: $3 ($1 $got)" || { fail "second-factor-count.sql: $3: $1 is '$got', want $2"; tail -3 $WK/count.err; }
}
cnt_atleast() { local got; got=$(cnt "$1"); [ -n "$got" ] && [ "$got" -ge "$2" ] && pass "second-factor-count.sql: $3 ($1 $got)" || fail "second-factor-count.sql: $3: $1 is '$got', want at least $2"; }
roll_realm() { # roll_realm LABEL : upgrade this chart with RGKEYS/RGOIDC, wait for every object, and a short pause so Keycloak has finished the last change
  step "$1"
  rg_rel upgrade && pass "upgrade: $1" || { fail "upgrade: $1"; tail -8 $WK/rel.log; }
  settle && pass "every object of the release is Ready" || fail "objects not Ready after: $1"
  sleep 30
}

step "required groups: this tree with groupsFullPath, the realm flow, amr and oidcConfig on (stepUp Require), secondFactor.enabled off"
# render of this leg first, on its own, so that a refused render is read before anything is waiting for objects
rg_rel install && pass "install" || { fail "install"; tail -20 $WK/rel.log; exit 1; }
settle && pass "every object of the release is Ready" || { fail "objects not Ready"; exit 1; }
want_state "realm_browser_flow=krateo-realm-levels portal_flow=krateo-portal-stepup-levels" && pass "state: $(state)" || { fail "state: $(state)"; exit 1; }
waitfor 60 grp_ready admins/ops && pass "the group /admins/ops exists in Keycloak" || { fail "no group /admins/ops"; exit 1; }
py setup | tee -a $OUT/setup.log
[ "$(oidc_methods)" = "pwd,otp" ] && pass "OIDCConfig secondFactor methods: $(oidc_methods)" || fail "OIDCConfig methods: $(oidc_methods)"
[ "$(step_up_field)" = Require ] && pass "OIDCConfig secondFactor.stepUp: Require" || fail "OIDCConfig secondFactor.stepUp: $(step_up_field)"
[ "$(kc -n $NS get oidcconfig $OIDCNAME -o json | jq -r '.spec.stepUp.acrValues|join(",")')" = gold ] && pass "OIDCConfig stepUp.acrValues: gold (authn offers secondFactorAuthCodeURL only with both blocks)" || fail "OIDCConfig stepUp: $(kc -n $NS get oidcconfig $OIDCNAME -o json | jq -c .spec.stepUp)"
[ "$(kc -n $NS get oidcconfig $OIDCNAME -o json | jq -c '.spec.allowedGroups|sort')" = '["/admins","/admins/ops","/approvers","/devs"]' ] && pass "OIDCConfig allowedGroups are full paths" || fail "OIDCConfig allowedGroups: $(kc -n $NS get oidcconfig $OIDCNAME -o json | jq -c .spec.allowedGroups)"
echo "INFO  authn $AUTHNV, Keycloak $(kc -n keycloak-system get pods -o json | jq -r '[.items[].spec.containers[].image|select(contains("keycloak"))]|first')"

step "a. b. c. d. the list is [\"/admins\"]"
authn_list '["/admins"]' || exit 1
waitfor 36 bash -c "curl -fsS $AUTHN_LOCAL/strategies | jq -e '[.[]|select(.kind==\"oidc\" and .name==\"$OIDCNAME\")|.extensions.secondFactorAuthCodeURL]|first|length>0'" && pass "GET /strategies offers extensions.secondFactorAuthCodeURL" || { fail "no secondFactorAuthCodeURL in /strategies"; exit 1; }
rgrows a 14 a

step "hack/second-factor-count.sql against people known beforehand (group sqlcheck, realm $REALM)"
py sqlfix setup
cnt_is group_exists 1 "the group is found"
cnt_is people 4 "enabled people of the group and its subgroup, each once: with an app, with none, in the subgroup, in both (the disabled one and the service account are left out)"
cnt_is people_no_factor 2 "of these, no code app and no key: the one with none and the one in both groups"
cnt_is people_code_app 2 "of these, a code app: the one in the group and the one in the subgroup"
cnt_is people_key 0 "no security key in the realm yet"
only_key=$(( $(cnt people) - $(cnt people_no_factor) - $(cnt people_code_app) )); [ "$only_key" = 0 ] && pass "second-factor-count.sql: people - people_no_factor - people_code_app = 0: nobody has only a key yet" || fail "second-factor-count.sql: members with only a key: $only_key, want 0"
cnt_atleast people_password 5 "people with a password are seen (the query sees credentials)"
cnt_is clients_old_flow 0 "no client is bound to the old flow"
cnt_atleast clients_bound 1 "bindings are seen (the portal's own)"
[ "$(dbq_count nosuchgroup | awk -F'|' '$2=="group_exists"{print $3} $2=="people"{print "p" $3}' | tr '\n' ' ')" = "0 p0 " ] && pass "second-factor-count.sql: a group that does not exist says group_exists 0 and people 0" || fail "second-factor-count.sql: unknown group: $(dbq_count nosuchgroup | tr '\n' ' ')"
cnt_atleast accounts 5 "accounts are seen (the query sees names)"
cnt_is names_like_alias 0 "no alias given: no name counted"
py sqlfix names
for a in "customer-oidc,customer-saml:3" "customer-other:0" "customer-oidc:2" "customer-saml:1" "customer:4"; do
  got=$(cnt names_like_alias sqlcheck "" "${a%%:*}"); [ "$got" = "${a##*:}" ] && pass "second-factor-count.sql: aliases ${a%%:*}: names_like_alias $got (letters, digits and hyphens only are compared, case ignored)" || fail "second-factor-count.sql: aliases ${a%%:*}: names_like_alias is '$got', want ${a##*:}"
done
# this realm was installed with realmFlow, so the old portal flow was never made: a flow of its own stands for the old steps, named by the query's oldflow
py sqlfix bind
got=$(cnt clients_old_flow sqlcheck sql-old-flow); [ "$got" = 1 ] && pass "second-factor-count.sql: a client bound to the flow named as the old one is counted (clients_old_flow $got)" || fail "second-factor-count.sql: clients_old_flow is '$got' with a client bound to sql-old-flow, want 1"
got=$(cnt clients_old_flow); [ "$got" = 0 ] && pass "second-factor-count.sql: the same client is not counted under another alias (clients_old_flow $got)" || fail "second-factor-count.sql: clients_old_flow is '$got' under the default alias, want 0"
py sqlfix unbind
got=$(cnt clients_old_flow sqlcheck sql-old-flow); [ "$got" = 0 ] && pass "second-factor-count.sql: and none once it is unbound (clients_old_flow $got)" || fail "second-factor-count.sql: clients_old_flow is '$got' after unbinding, want 0"

step "i. two code apps for one member, the first one lost (the list is [\"/admins\"])"
authn_list '["/admins"]' || exit 1
rgrows2 i 5 i

step "e. two groups in the list: [\"/admins\", \"/approvers\"]"
authn_list '["/admins","/approvers"]' || exit 1
rgrows e 10 e

step "h. security keys on (stepUpLadder.realmFlowSecurityKeys true), then off again, with a member who holds a key and a code app"
RGKEYS=true; roll_realm "security keys on"
[ "$(oidc_methods)" = "pwd,otp,pop" ] && pass "OIDCConfig secondFactor methods with keys on: $(oidc_methods)" || fail "OIDCConfig methods with keys on: $(oidc_methods)"
[ "$(kc -n $NS get oidcconfig $OIDCNAME -o json | jq -r '.spec.secondFactor.methods[]|select(.value=="pop")|.method')" = security_key ] && pass "the block maps the amr value pop to security_key" || fail "pop is not mapped to security_key"
rm -f $WK/rg-h1.done $WK/rg-h2.go $WK/rg-hk
py rg h $WK/rg-h1.done $WK/rg-h2.go $WK/rg-hk > $OUT/rows-rg-h.log 2>&1 & HP=$!
for _ in $(seq 1 240); do [ -f $WK/rg-h1.done ] && break; kill -0 $HP 2>/dev/null || break; sleep 5; done
if [ -f $WK/rg-h1.done ]; then
  # a key was registered and used: the rows of the key are in the log; the count of the database follows, then the keys are switched off again
  cnt_is people_key 2 "the two people who registered a key are the only ones in the realm"
  RGKEYS=false; roll_realm "security keys off again"
  [ "$(oidc_methods)" = "pwd,otp" ] && pass "OIDCConfig secondFactor methods with keys off again: $(oidc_methods)" || fail "OIDCConfig methods with keys off again: $(oidc_methods)"
  touch $WK/rg-h2.go
else
  fail "the rows of the key stopped before the key was used"
fi
wait $HP
grep -E '^(PASS|FAIL|INFO)' $OUT/rows-rg-h.log
FAILS=$((FAILS + $(grep -c '^FAIL' $OUT/rows-rg-h.log)))
n=$(grep -cE '^(PASS|FAIL)' $OUT/rows-rg-h.log); [ "$n" -ge 5 ] && pass "phase h ran to the end ($n verdicts, at least 5 expected)" || { fail "phase h gave $n verdicts, expected at least 5"; tail -8 $OUT/rows-rg-h.log; }

step "hack/second-factor-count.sql again: the member with a code app and a key joins the group"
py sqlfix key
cnt_is people 6 "two more people: one with an app and a key, one with a key only"
cnt_is people_no_factor 2 "the key and the app are a factor: the same two have none"
cnt_is people_code_app 3 "one more with a code app"
cnt_is people_key 2 "the two security keys of the realm are still counted after the keys are switched off"
only_key=$(( $(cnt people) - $(cnt people_no_factor) - $(cnt people_code_app) ))
[ "$only_key" = 1 ] && pass "second-factor-count.sql: people - people_no_factor - people_code_app = $only_key: the members whose only factor is a key (the one known person)" || fail "second-factor-count.sql: members with only a key: $only_key, want 1"
cnt_is clients_old_flow 0 "no client is bound to the old flow"

step "f. the way back: the list emptied in a roll of its own"
authn_list '[]' || exit 1
rgrows f1 4 f1

step "f. the wrong order: the list on, secondFactor.oidcConfig off (warning row)"
authn_list '["/admins","/approvers"]' || exit 1
W0=$(authn_warns); P0=$(authn_pods)
RGOIDC=false; roll_realm "secondFactor.oidcConfig off while the list is on"
W1=$(authn_warns); [ "$W0" = "$W1" ] && [ "$(authn_pods)" = "$P0" ] && pass "switching oidcConfig off while the list is on: authn did not restart and logged no new warning about it ($W0 matching lines before and after)" || fail "after oidcConfig off: authn log lines about a missing proof $W0 -> $W1, pods changed: $([ "$(authn_pods)" = "$P0" ] && echo no || echo yes)"
[ -z "$(oidc_methods)" ] && pass "OIDCConfig has no secondFactor block" || fail "OIDCConfig methods: $(oidc_methods)"
sleep 20
rgrows f2 3 f2
step "f. repaired by emptying the list"
authn_list '[]' || exit 1
rgrows f1-repaired 4 f1

srows() { :; }                       # the rows of the other legs are not run here
rel() { rg_rel upgrade; }            # roll (second-factor.sh) upgrades with this leg's values

step "k. the list on, secondFactor.enabled on (the same group), sign-ins running during the switch"
authn_list '["/admins"]' || exit 1
RGOIDC=true RGENABLED=true RGPROFILE=true; roll "k. secondFactor.enabled on" true true true on
rgrows2 k 8 k

step "l. secondFactor.enabled off again while the list stays on, then on again"
RGENABLED=false; roll "l. secondFactor.enabled off" true true false oidc
rgrows2 l 7 l
RGENABLED=true; roll "l. secondFactor.enabled on again" true true true on
rgrows2 k-again 8 k

echo; echo "== done FAILS=$FAILS $(now) =="
