#!/usr/bin/env bash
# The cases of hack/e2e/existing-accounts.sh against a platform that already exists: a person who signs in through an identity provider for the first time
# while a name or an address belongs to an existing account here. It installs nothing and changes no configuration of the realm under test; it makes made-up
# people (example.com addresses) in the realm under test and in the outside provider's realm, and leaves them there. Run it against a test installation.
#
# Fill in the variables below (or export them) and run:   hack/e2e/existing-accounts-cases.sh
#
# What it assumes
#   - Keycloak reached over https at KC_URL, realm REALM, with identity providers PROVIDERS (alias:oidc or alias:saml, comma separated) that sign people in
#     through the realm UP_REALM of the outside Keycloak at UP_URL. The providers are already set up the way ARM says:
#       R  identityProviders[].existingAccounts: refuse, trustEmail false, provider syncMode IMPORT, a group mapper (FORCE) from the outside group UP_GROUP_A to
#          the group GROUP_A here. Every row PASSes or FAILs; the exit status is the number of FAILs.
#       K or F  Keycloak's own "first broker login" (K: trustEmail true, F: false). The rows only print FACT lines.
#       P  as R, plus a user name mapper that names each person "<alias>-<name at the provider>".
#   - CLIENT is a client of REALM with the redirect address CALLBACK (any address nobody listens on is fine: the script reads the redirect, it does not follow it).
#   - The admin API of both realms is reached with a client of the realm ADMIN_REALM that has client credentials and may manage users and read events (the
#     files ADMIN_ID_FILE and ADMIN_SECRET_FILE hold its id and secret; nothing is printed). ADMIN_URL / UP_ADMIN_URL are where the admin API is reached when that
#     is not KC_URL / the same Keycloak.
#   - The group GROUP_A exists in REALM and UP_GROUP_A in UP_REALM. The outside realm lets the script create users (admin API) and does not require a second step.
#   - With trustEmail false and realm.verifyEmail true a new person is asked to confirm the address by mail. MAIL is the address of a mail sink with the API of
#     mailpit (/api/v1/messages) that receives the realm's mail; without it the rows that need a mail FAIL (R) or print what they could.
#   - Row j needs REALM to declare brute-force protection with failureFactor 3, waitIncrementSeconds 60 and maxFailureWaitSeconds 120 (realm.bruteForce of the
#     release); the row checks that Keycloak holds them and fails otherwise.
#   - REALM saves the event type IDENTITY_PROVIDER_FIRST_LOGIN_ERROR (realm.events.types of the release; the script writes no setting, it checks that Keycloak
#     holds it, or the types listed in EVENT_TYPES, comma separated) so that the refusal can be checked by the event error federated_identity_account_exists as
#     well as by the HTTP status 409.
#   - ROWS: the rows to run: a (a new person), b (the same address), c (the same name, capitals), d (a name that is an address and the reverse; arm P: the prefixed name against an address, and the reverse), f (changed
#     name, address and groups), h (the way out: the old account deleted), j (five refusals do not lock the existing account), p (arm P: the alias in the name),
#     i (adding a provider on the account page; arm K or R), x (arm R or P: the same person signs in through the OIDC and then the SAML provider with the same
#     address, and the other way round; needs one provider of each kind in PROVIDERS). Default: a b c d.
# What it says about the rows: at the end, one line per asked row and provider, "RAN n checks: row ..." or "SKIPPED row ... for <provider>: it checked nothing
# here; the row applies to: ...". The exit status is the number of FAIL lines (at most 89). If you named the rows yourself (ROWS=...) and one of them checked nothing
# for any provider, and no row failed, the exit status is 90 (the line NOTHING RAN names the row): the platform or the arm does not offer what the row needs.
set -u
KC_URL=${KC_URL:-https://keycloak.example.com}
REALM=${REALM:-platform}
UP_URL=${UP_URL:-https://idp.example.com}
UP_REALM=${UP_REALM:-outside}
CA_FILE=${CA_FILE:-}                       # a PEM file for curl and python; empty: the system's roots
NAMESPACE=${NAMESPACE:-keycloak-system}    # only used to read the admin client's Secret when ADMIN_ID_FILE is not given
ADMIN_URL=${ADMIN_URL:-$KC_URL}
UP_ADMIN_URL=${UP_ADMIN_URL:-$ADMIN_URL}
ADMIN_REALM=${ADMIN_REALM:-master}
ADMIN_ID_FILE=${ADMIN_ID_FILE:-}
ADMIN_SECRET_FILE=${ADMIN_SECRET_FILE:-}
ADMIN_SECRET_NAME=${ADMIN_SECRET_NAME:-keycloak-bootstrap-service}   # a Secret with client-id and client-secret, read with kubectl when the files are not given
PROVIDERS=${PROVIDERS:-up-oidc:oidc,up-saml:saml}
CLIENT=${CLIENT:-downstream-app}
CALLBACK=${CALLBACK:-http://127.0.0.1:65500/callback}
GROUP_A=${GROUP_A:-alpha}
UP_GROUP_A=${UP_GROUP_A:-team-a}
MAIL=${MAIL:-}
ARM=${ARM:-R}
[ -n "${ROWS:-}" ] && ROWS_NAMED=1 || ROWS_NAMED=0   # rows named by the person who runs this, or the default list
ROWS=${ROWS:-a b c d}

HERE=$(cd "$(dirname "$0")" && pwd)
WK=$(mktemp -d); chmod 700 "$WK"
trap 'rm -rf "$WK"' EXIT
if [ -z "$ADMIN_ID_FILE" ]; then
  kubectl -n "$NAMESPACE" get secret "$ADMIN_SECRET_NAME" -o jsonpath='{.data.client-id}' | base64 -d > "$WK/id" 2>/dev/null
  kubectl -n "$NAMESPACE" get secret "$ADMIN_SECRET_NAME" -o jsonpath='{.data.client-secret}' | base64 -d > "$WK/secret" 2>/dev/null
  ADMIN_ID_FILE=$WK/id; ADMIN_SECRET_FILE=$WK/secret
fi
CURL=(curl -fsS --max-time 30); [ -n "$CA_FILE" ] && CURL+=(--cacert "$CA_FILE")
"${CURL[@]}" "$KC_URL/realms/$REALM/.well-known/openid-configuration" >/dev/null || { echo "FAIL  $KC_URL/realms/$REALM is not reachable over https (CA_FILE?)"; exit 1; }
"${CURL[@]}" "$UP_URL/realms/$UP_REALM/.well-known/openid-configuration" >/dev/null || { echo "FAIL  $UP_URL/realms/$UP_REALM is not reachable over https (CA_FILE?)"; exit 1; }
[ -s "$ADMIN_ID_FILE" ] && [ -s "$ADMIN_SECRET_FILE" ] || { echo "FAIL  no admin client: set ADMIN_ID_FILE and ADMIN_SECRET_FILE"; exit 1; }
# one admin token must come out of the files, before any row runs
tok=$("${CURL[@]}" "$ADMIN_URL/realms/$ADMIN_REALM/protocol/openid-connect/token" -d grant_type=client_credentials \
  --data-urlencode "client_id=$(cat "$ADMIN_ID_FILE")" --data-urlencode "client_secret=$(cat "$ADMIN_SECRET_FILE")" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("access_token",""))')
[ -n "$tok" ] || { echo "FAIL  the admin client gets no token"; exit 1; }
env KC_URL="$KC_URL" REALM="$REALM" UP_URL="$UP_URL" UP_REALM="$UP_REALM" CA_FILE="$CA_FILE" ADMIN_URL="$ADMIN_URL" UP_ADMIN_URL="$UP_ADMIN_URL" ADMIN_REALM="$ADMIN_REALM" \
  BOOT_ID_FILE="$ADMIN_ID_FILE" BOOT_SECRET_FILE="$ADMIN_SECRET_FILE" PROVIDERS="$PROVIDERS" CLIENT="$CLIENT" CALLBACK="$CALLBACK" GROUP_A="$GROUP_A" UP_GROUP_A="$UP_GROUP_A" \
  MAIL="$MAIL" STATE="$WK" LADDER="${LADDER:-1}" STRICT_ROWS=1 ROWS_NAMED="$ROWS_NAMED" python3 -I -u "$HERE/existing-accounts.py" rows "$ARM" $ROWS
