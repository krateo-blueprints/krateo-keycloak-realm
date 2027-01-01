{{- /*
The effective values: this chart's defaults (files/values.defaults.yaml, a copy of values.yaml that CI
keeps equal) with the supplied values merged over them. `helm upgrade --reuse-values` upgrades with the
PREVIOUS release's values and does not apply the new chart's defaults, so a key added since (e.g.
userProfile in 0.3.0, realm.adminEvents in 0.3.1) would be missing and fail with a nil pointer. Every
template and helper reads values through this. Explicit empty values (false, "", []) still win.
*/ -}}
{{- define "kr.values" -}}
{{- $defaults := .Files.Get "files/values.defaults.yaml" | fromYaml | default dict -}}
{{- include "kr.yaml" (mergeOverwrite (deepCopy $defaults) (deepCopy .Values)) -}}
{{- end -}}

{{- /* The values as YAML, whole or not at all: a text that YAML would lose or change stops the render, naming its key. Every value a
template writes comes through here, so a list or a map taken from it is whole too. A template writes such a list or map with toJson, on one line:
YAML also ends a line at U+2028 and U+2029, which toYaml leaves as they are and nindent does not indent. Input: the map of the values. */ -}}
{{- define "kr.yaml" -}}
{{- $yaml := toYaml . -}}
{{- if ne (toJson .) ($yaml | fromYaml | toJson) -}}
{{- fail (printf "%s cannot be written as YAML: check its text for control characters" (include "kr.notWhole" (dict "path" "" "map" .))) -}}
{{- end -}}
{{- $yaml -}}
{{- end -}}

{{- /* The path of the first value that kr.yaml cannot write: through the maps to the key, and for a list its entry number. Input: dict path, map. */ -}}
{{- define "kr.notWhole" -}}
{{- $found := "" -}}
{{- range $k, $x := .map -}}
{{- if and (not $found) (ne (dict $k $x | toJson) (dict $k $x | toYaml | fromYaml | toJson)) -}}
{{- $plain := regexMatch "^[A-Za-z0-9_./-]+$" $k -}}
{{- $found = ternary (printf "%s%s" $.path $k) (printf "%sa key" $.path) $plain -}}
{{- if and $plain (kindIs "map" $x) -}}
{{- $found = include "kr.notWhole" (dict "path" (printf "%s." $found) "map" $x) -}}
{{- else if and $plain (kindIs "slice" $x) -}}
{{- $n := 0 -}}{{- $at := 0 -}}
{{- range $x -}}{{- $n = add1 $n -}}{{- if and (not $at) (ne (dict "x" . | toJson) (dict "x" . | toYaml | fromYaml | toJson)) -}}{{- $at = $n -}}{{- end -}}{{- end -}}
{{- $found = printf "%s, entry number %d," $found $at -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $found -}}
{{- end -}}

{{- define "kr.labels" -}}
app.kubernetes.io/name: krateo-keycloak-realm
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
{{- end -}}

{{- define "kr.deletionPolicy" -}}
{{- $v := include "kr.values" . | fromYaml -}}
krateo.io/deletion-policy: {{ $v.deletionPolicy | quote }}
{{- end -}}

{{- /* The deletion-policy annotation of an object that may carry a policy of its own. Args: root, policy (a client block's own deletionPolicy; "" or absent = the chart's deletionPolicy). */ -}}
{{- define "kr.ownDeletionPolicy" -}}
{{- if .policy -}}
krateo.io/deletion-policy: {{ .policy | quote }}
{{- else -}}
{{- include "kr.deletionPolicy" .root -}}
{{- end -}}
{{- end -}}

{{- define "kr.configurationRef" -}}
{{- $v := include "kr.values" . | fromYaml -}}
configurationRef:
  name: {{ $v.configuration.name | quote }}
  namespace: {{ .Release.Namespace }}
{{- end -}}

{{- /* A Kubernetes object name derived from a Keycloak name (e.g. a group "platform-admins"). */ -}}
{{- define "kr.objName" -}}
{{- . | lower | replace "_" "-" | replace " " "-" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- /* The object name of the GroupMembership for (user, group) of users[].groups: a readable prefix (realm-user-group,
lowercased, every character outside [a-z0-9-] folded to "-", at most 54 characters) and "-" and the first 8 hex digits of
sha256 over the RAW realm, username and group. Always hashed, never "hashed only when truncated": the prefix cannot tell
user "a-b" in group "c" from user "a" in group "b-c", nor "Ada" from "ada", nor two long names cut at the same place,
and the hash of the raw triple can. 54 + "-" + 8 = 63, a valid DNS-1123 label. Input: dict realm, username, group. */ -}}
{{- define "kr.membershipName" -}}
{{- $hash := printf "%s\x00%s\x00%s" .realm .username .group | sha256sum | trunc 8 -}}
{{- $slug := regexReplaceAll "[^a-z0-9-]+" (printf "%s-%s-%s" .realm .username .group | lower) "-" -}}
{{- $prefix := regexReplaceAll "-+$" ($slug | trimPrefix "-" | trunc 54) "" -}}
{{- if $prefix -}}{{ $prefix }}-{{ $hash }}{{- else -}}{{ $hash }}{{- end -}}
{{- end -}}

{{- /* The value of the label identity.krateo.io/user on a username's GroupMembership: the contract identity-lifecycle's leaver
(UserLifecycle) selects by. It lists a user's memberships with the label values LabelForms(username) = the RAW username when that is
a valid label value, and usernames.Bounded(username, 56) (krateo-platformops/plumbing usernames/bounded.go). So this renders:
  - the raw username when it is a valid Kubernetes label value (at most 63 characters, [A-Za-z0-9-_.], alphanumeric at both ends),
    byte-identical to what the chart always rendered for such a name;
  - otherwise Bounded(username, 56), computed byte for byte as plumbing does: a username of at most 56 bytes with no "--" that is a
    DNS-1123 label is kept as is; every other one becomes its bytes outside [a-z0-9-] folded to '-' (one '-' per BYTE, so a
    multi-byte character gives several and an upper-case letter gives one), cut to 56-2-12 = 42 bytes, then "--" and the first 12 hex
    digits of sha256 over the raw username. The caller must then also set the annotation identity.krateo.io/username to the raw
    username (identity-lifecycle accepts a hashed label only with it): include "kr.usernameLabel" differs from the username exactly
    when the annotation is needed.
A username whose bounded form is still not a label value (one that starts with a character outside [a-z0-9], e.g. "_svc") has no
valid label under this frozen contract: fail the render, naming it, instead of an apply error that wedges every later upgrade.
`splitList ""` yields the UTF-8 characters and `len` of a string is its byte length. Input: the raw username. Renders "!invalid" instead when no valid label exists; kr.check then fails (the caller must not render it). */ -}}
{{- define "kr.usernameLabel" -}}
{{- $u := . -}}
{{- if and (le (len $u) 63) (regexMatch "^(([A-Za-z0-9][-A-Za-z0-9_.]*)?[A-Za-z0-9])?$" $u) -}}
{{- $u -}}
{{- else -}}
{{- $b := "" -}}
{{- if and (le (len $u) 56) (not (contains "--" $u)) (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $u) -}}
{{- $b = $u -}}
{{- else -}}
{{- $p := "" -}}
{{- range $r := splitList "" $u -}}
{{- if regexMatch "^[a-z0-9-]$" $r -}}{{- $p = printf "%s%s" $p $r -}}{{- else -}}{{- $p = printf "%s%s" $p (repeat (len $r) "-") -}}{{- end -}}
{{- end -}}
{{- $b = printf "%s--%s" ($p | trunc 42) ($u | sha256sum | trunc 12) -}}
{{- end -}}
{{- if not (regexMatch "^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$" $b) -}}
{{- print "!invalid" -}}
{{- else -}}
{{- $b -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The default object name of a users[] entry's KeycloakUser (used when `name` is not given): <realm>-<username> as kr.objName
folds each (lower-cased, "_" and " " to "-"), cut to 63 and without a trailing "-". When that is already a valid DNS-1123 subdomain
it is returned unchanged: it is the name every existing install has, and a different name would be a different object, with
helm.sh/resource-policy keep leaving the old one behind (two KeycloakUsers for one account). Only when it is NOT valid (an "@" in an
e-mail username, any character outside [a-z0-9-.]) the name could never have been applied, so the change renames nothing: every
character outside [a-z0-9-.] becomes "-", runs of "-" and "." around a "." collapse to one "." and the ends are trimmed (every
label of a subdomain starts and ends alphanumeric), at most 54 characters are kept, and "-" and the first 8 hex digits of sha256
over the RAW "realm\0username" follow, as kr.membershipName does: two different usernames that fold alike stay two objects.
Input: dict realm, username. */ -}}
{{- define "kr.userObjName" -}}
{{- $cur := printf "%s-%s" (include "kr.objName" .realm) (include "kr.objName" .username) | trunc 63 | trimSuffix "-" -}}
{{- if regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $cur -}}
{{- $cur -}}
{{- else -}}
{{- $hash := printf "%s\x00%s" .realm .username | sha256sum | trunc 8 -}}
{{- $slug := regexReplaceAll "^[-.]+" (regexReplaceAll "[-.]*\\.[-.]*" (regexReplaceAll "[^a-z0-9.-]" $cur "-") ".") "" -}}
{{- $prefix := regexReplaceAll "[-.]+$" ($slug | trunc 54) "" -}}
{{- if $prefix -}}{{ $prefix }}-{{ $hash }}{{- else -}}{{ $hash }}{{- end -}}
{{- end -}}
{{- end -}}

{{- /* A simple Go duration (h, m, s only, as values.schema.json restricts it) in seconds. */ -}}
{{- define "kr.durationSeconds" -}}
{{- $d := . -}}
{{- $h := regexFind "[0-9]+h" $d | trimSuffix "h" | default "0" | int -}}
{{- $m := regexFind "[0-9]+m" $d | trimSuffix "m" | default "0" | int -}}
{{- $s := regexFind "[0-9]+s" $d | trimSuffix "s" | default "0" | int -}}
{{- add (mul $h 3600) (mul $m 60) $s -}}
{{- end -}}

{{- /* The checks on an authn OIDCConfig spec.stepUp, for oidcConfig.stepUp and for publicClients[].oidcConfig.stepUp (one
rule set, so the two cannot drift). Args: v (the effective values), stepUp (the map). Renders the word for the first rule broken
(acrValues, maxAge, ttl, notjson, notkey), or nothing; the caller fails with its own sentence, naming its key. */ -}}
{{- define "kr.stepUpProblem" -}}
{{- $v := .v -}}{{- $s := .stepUp -}}
{{- $problem := "" -}}
{{- if not $s.acrValues -}}
{{- $problem = $problem | default "acrValues" -}}
{{- end -}}
{{- /* authn's resolveStepUp/validate (stepup.go): maxAge must be positive and ttl at least MinStepUpTTL = 10m
(the Kubernetes CSR API's minimum, stepup.go:45), else authn marks the config misconfigured and advertises
no step-up. The schema limits both to a simple duration (h, m, s); the seconds are computed here. */ -}}
{{- $maxAge := $s.maxAge | default "5m" -}}
{{- $ttl := $s.ttl | default "15m" -}}
{{- if le (include "kr.durationSeconds" $maxAge | int) 0 -}}
{{- $problem = $problem | default "maxAge" -}}
{{- end -}}
{{- if lt (include "kr.durationSeconds" $ttl | int) 600 -}}
{{- $problem = $problem | default "ttl" -}}
{{- end -}}
{{- $loa := index ($v.realm.attributes | default dict) "acr.loa.map" -}}
{{- if $loa -}}
{{- $map := $loa | fromJson -}}
{{- if hasKey $map "Error" -}}
{{- $problem = $problem | default "notjson" -}}
{{- end -}}
{{- range $s.acrValues -}}
{{- if not (hasKey $map .) -}}
{{- $problem = $problem | default "notkey" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $problem -}}
{{- end -}}

{{- /* With stepUpLadder.enabled the ladder asks for the OTP only at level 2, so a step-up acr of any other level would be
satisfied by the password. Args: v, acrValues. Renders "level2" when one does not map to level 2 (the caller fails with its own sentence), else nothing. */ -}}
{{- define "kr.stepUpLevel2Problem" -}}
{{- $lmap := index (.v.realm.attributes | default dict) "acr.loa.map" | fromJson -}}
{{- $problem := "" -}}
{{- range .acrValues -}}
{{- if ne (printf "%v" (index $lmap .)) "2" -}}
{{- $problem = "level2" -}}
{{- end -}}
{{- end -}}
{{- $problem -}}
{{- end -}}

{{- /* "missing" when the installed KeycloakClientProfiles CRD (ctx.crd, the result of `lookup`) does not accept ctx.field in an executor's
client-uri-fields: the API server would refuse the object in the middle of the apply, with the other objects already changed. An empty crd
(helm template, a client-side dry run, or the KOG not installed) cannot be checked and passes. */ -}}
{{- define "kr.clientUriFieldMissing" -}}
{{- if .crd -}}
{{- range $ver := (dig "spec" "versions" list .crd) -}}
{{- if eq $ver.name "v1" -}}
{{- $allowed := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" "profiles" "items" "properties" "executors" "items" "properties" "configuration" "properties" "client-uri-fields" "items" "enum" list $ver -}}
{{- if and $allowed (not (has $.field $allowed)) -}}
missing
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The state users[].lifecycle asks for: Deactivated, Active, or empty (no UserLifecycle). deactivated: true is an alias for Deactivated;
deactivated: false says nothing. Arg: a users[] entry. */ -}}
{{- define "kr.userState" -}}
{{- if .lifecycle -}}
{{- .lifecycle -}}
{{- else if .deactivated -}}
Deactivated
{{- end -}}
{{- end -}}

{{- /* Every wrong users[] entry, one line each, so that one render names them all. Empty = none. */ -}}
{{- define "kr.userProblems" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $bad := list -}}
{{- $declared := dict -}}
{{- range $v.groups -}}{{- $_ := set $declared .name true -}}{{- end -}}
{{- /* A user with NO `groups` key, or with groups none of which is admitted, can never sign in where sign-in is restricted by group: with oidcConfig.enabled (and the
portal client it is bound to) authn admits only members of oidcConfig.allowedGroups, or of every name in groups[] when that is
empty (the rule oidcconfig.yaml renders). Refuse it at render rather than at the first refused login. `groups: []` is the explicit
opt-out for a user whose membership is managed elsewhere (e.g. by identity-lifecycle's joiner flow). */ -}}
{{- $admitted := $v.oidcConfig.allowedGroups -}}
{{- if not $admitted -}}{{- range $v.groups -}}{{- $admitted = append $admitted .name -}}{{- end -}}{{- end -}}
{{- $restricts := and $v.oidcConfig.enabled $v.parentClient.enabled $admitted -}}
{{- $admittedNames := list -}}{{- range $admitted -}}{{- $admittedNames = append $admittedNames (trimPrefix "/" .) -}}{{- end -}}
{{- /* The aliases whose user name mapper makes names with ${ALIAS} (kr.checkAliasPrefix). */ -}}
{{- $prefixed := list -}}
{{- range $p := $v.identityProviders -}}
{{- range $m := ($p.mappers | default list) -}}
{{- if and (hasSuffix "username-idp-mapper" (toString $m.type)) (contains "${ALIAS}" (toString (($m.config | default dict).template | default ""))) -}}
{{- if not (has $p.alias $prefixed) -}}{{- $prefixed = append $prefixed $p.alias -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $users := dict -}}
{{- $objs := dict -}}
{{- $secrets := dict -}}
{{- $n := 0 -}}
{{- range $u := $v.users -}}
{{- $n = add1 $n -}}
{{- $at := printf "users, entry number %d" $n -}}
{{- $off := eq (include "kr.userState" $u) "Deactivated" -}}
{{- if and $u.deactivated (eq (toString $u.lifecycle) "Active") -}}
{{- $bad = append $bad (printf "%s: deactivated: true contradicts lifecycle: Active. Remove deactivated, or set lifecycle: Deactivated" $at) -}}
{{- end -}}
{{- $k := lower $u.username -}}
{{- if hasKey $users $k -}}
{{- $bad = append $bad (printf "%s: the username is declared twice (Keycloak usernames are case-insensitive)" $at) -}}
{{- end -}}
{{- $_ := set $users $k true -}}
{{- $obj := $u.name | default (include "kr.userObjName" (dict "realm" $v.realm.name "username" $u.username)) -}}
{{- if hasKey $objs $obj -}}
{{- $bad = append $bad (printf "%s: it renders the same KeycloakUser object name as an earlier entry (set a distinct `name`)" $at) -}}
{{- end -}}
{{- $_ := set $objs $obj true -}}
{{- range $a := $prefixed -}}
{{- if hasPrefix (printf "%s-" ($a | lower)) ($u.username | lower) -}}
{{- $bad = append $bad (printf "%s: the name starts with the alias of an identity provider and a hyphen, which is how a user name mapper of that provider names its people (${ALIAS} in its template). Rename the user" $at) -}}
{{- end -}}
{{- end -}}
{{- if and $restricts (not $off) (not (hasKey $u "groups")) -}}
{{- $bad = append $bad (printf "%s declares no groups, so it can't sign in to the realm. Fix: add one of the admitted groups (oidcConfig.allowedGroups, or every name in groups[] when that is empty), or set groups: [] if its membership is managed elsewhere" $at) -}}
{{- end -}}
{{- if and $u.groups (not $off) -}}
{{- /* A non-empty list that holds no admitted group is as unable to sign in as a missing key. `groups: []` is exempt. */ -}}
{{- if $restricts -}}
{{- $any := false -}}
{{- range $u.groups -}}{{- if has . $admittedNames -}}{{- $any = true -}}{{- end -}}{{- end -}}
{{- if not $any -}}
{{- $bad = append $bad (printf "%s: groups contains no group admitted to sign in to the realm (oidcConfig.allowedGroups, or every name in groups[] when that is empty). Add one of them, or set groups: [] if its membership is managed elsewhere" $at) -}}
{{- end -}}
{{- end -}}
{{- $seenG := dict -}}
{{- $gj := 0 -}}
{{- range $g := $u.groups -}}
{{- $gj = add1 $gj -}}
{{- if hasKey $seenG $g -}}
{{- $bad = append $bad (printf "%s, groups entry number %d: the group is listed twice (one membership per group; remove the duplicate). A render check rather than uniqueItems in values.schema.json, which a Kubernetes CRD refuses" $at $gj) -}}
{{- else if not (hasKey $declared $g) -}}
{{- $bad = append $bad (printf "%s, groups entry number %d: the group is not declared in groups[]; a membership of an undeclared group would wait forever. Add it to groups[] or remove it here" $at $gj) -}}
{{- end -}}
{{- $_ := set $seenG $g true -}}
{{- end -}}
{{- if eq (include "kr.usernameLabel" $u.username | trim) "!invalid" -}}
{{- $bad = append $bad (printf "%s: the username has no valid identity.krateo.io/user label value (its bounded form does not start with [a-z0-9]); identity-lifecycle's label contract is frozen, so use a username that starts with a letter or digit" $at) -}}
{{- end -}}
{{- end -}}
{{- /* users[].generatedPassword is for an account that signs in. The plan helper checks the password against realm.passwordPolicy. */ -}}
{{- if and $u.generatedPassword $u.generatedPassword.enabled -}}
{{- if $off -}}
{{- $bad = append $bad (printf "%s: generatedPassword.enabled with %s: a deactivated account is switched off and signs in nowhere, so a password for it is never used. Remove one of the two" $at (ternary "lifecycle: Deactivated" "deactivated" (eq (toString $u.lifecycle) "Deactivated"))) -}}
{{- else if and (hasKey $u "enabled") (not $u.enabled) -}}
{{- $bad = append $bad (printf "%s: generatedPassword.enabled with enabled: false: the account is created disabled and signs in nowhere, so a password for it is never used. Remove one of the two" $at) -}}
{{- else -}}
{{- $plan := include "kr.generatedPasswordPlan" (dict "v" $v "user" $u "obj" $obj) | fromYaml -}}
{{- if eq $plan.problem "classes" -}}
{{- $bad = append $bad (printf "users, entry number %d: realm.passwordPolicy asks for more characters (minLength, or the sum of lowerCase + upperCase + digits + specialChars, each counted at least 1, plus one free character, with at least one lower-case letter, one upper-case letter, one digit and one symbol in every generated password) than it allows (the maxLength(N) entry of realm.passwordPolicy.extra, or Keycloak's default of 64): no password can satisfy it. Fix: lower realm.passwordPolicy.minLength or the class counts, or raise the maxLength(N) entry of realm.passwordPolicy.extra" $n) -}}
{{- else if eq $plan.problem "below" -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword.length is below realm.passwordPolicy.minLength: Keycloak would refuse the password. Raise length or leave it unset (0 derives it from the policy)" $n) -}}
{{- else if eq $plan.problem "exceed" -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword.length must exceed the characters the policy's classes need (the sum of realm.passwordPolicy lowerCase + upperCase + digits + specialChars, each counted at least 1; every generated password carries at least one lower-case letter, one upper-case letter, one digit and one symbol, plus one free character). Raise length or leave it unset" $n) -}}
{{- else if eq $plan.problem "above" -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword.length is above the longest password this realm accepts (Keycloak's default of 64, or the maxLength(N) entry of realm.passwordPolicy.extra). Lower length or leave it unset" $n) -}}
{{- else if eq $plan.problem "minute" -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword.rotateEvery is below one minute" $n) -}}
{{- else if eq $plan.problem "thirds" -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword.rotateEvery is more than two thirds of realm.passwordPolicy.expireDays: too little time left to notice a failed rotation. Use at most two thirds of expireDays" $n) -}}
{{- else if eq $plan.problem "generation" -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword.generation must be 1 or more (it is raised to rotate the password, never lowered)" $n) -}}
{{- else if $plan.problem -}}
{{- $bad = append $bad (printf "users, entry number %d: generatedPassword breaks a rule of this chart" $n) -}}
{{- end -}}
{{- if not $plan.problem -}}
{{- if hasKey $secrets $plan.secret -}}
{{- $bad = append $bad (printf "%s: generatedPassword.secretName is also the Secret of an earlier user: two accounts would write one Secret. Give each its own" $at) -}}
{{- end -}}
{{- $_ := set $secrets $plan.secret true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- join "\n" $bad -}}
{{- end -}}

{{- define "kr.check" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- include "kr.checkIdentityProviders" . -}}
{{- include "kr.checkClosedGroups" . -}}
{{- include "kr.checkExistingAccounts" . -}}
{{- include "kr.checkAliasPrefix" . -}}
{{- include "kr.checkRealmFlow" . -}}
{{- include "kr.checkSecondFactor" . -}}
{{- include "kr.checkInternationalization" . -}}
{{- include "kr.checkPrivacyNotice" . -}}
{{- include "kr.checkGroupChildren" . -}}
{{- /* users[].groups renders one identity-lifecycle GroupMembership per (user, group). Every precondition fails the render,
naming the key: a skipped membership would leave a persona without the group and nothing would say so. Only when at least
one user declares a group, so a release without any renders exactly as before. */ -}}
{{- $declared := dict -}}
{{- range $v.groups -}}{{- $_ := set $declared .name true -}}{{- end -}}
{{- /* Every wrong users[] entry, all in one message (kr.userProblems). Before the checks below, which are about the release, not one entry. */ -}}
{{- $userProblems := include "kr.userProblems" . | trim -}}
{{- if $userProblems -}}
{{- fail $userProblems -}}
{{- end -}}
{{- $withGroups := list -}}
{{- range $v.users -}}
{{- if and .groups (ne (include "kr.userState" .) "Deactivated") -}}
{{- $withGroups = append $withGroups . -}}
{{- end -}}
{{- end -}}
{{- /* users[].lifecycle (and its alias deactivated: true = Deactivated). Deactivated: NO GroupMembership is rendered (groups, if still listed,
are ignored: a deactivated user keeps no membership), and one identity-lifecycle UserLifecycle (state Deactivated) disables the account at
Keycloak, fires the back-channel logout and revokes the user's grants. Active: the memberships of `groups` and one UserLifecycle (state
Active), which enables again an account that this UserLifecycle disabled. Both reach Keycloak with the identityLifecycle client, so they
need identityLifecycle.enabled and baseURL, exactly as users[].groups does, and the UserLifecycle kind. The KeycloakUser's own `enabled` is
NOT touched (the KOG treats it as create-only). */ -}}
{{- $lifecycle := false -}}
{{- $lcKey := "users[].deactivated" -}}
{{- range $v.users -}}
{{- if include "kr.userState" . -}}
{{- $lifecycle = true -}}
{{- end -}}
{{- if .lifecycle -}}
{{- $lcKey = "users[].lifecycle" -}}
{{- end -}}
{{- end -}}
{{- if $lifecycle -}}
{{- if not $v.identityLifecycle.enabled -}}
{{- fail (printf "%s needs identityLifecycle.enabled: the UserLifecycle authenticates with identity-lifecycle's client and Secret, which are rendered only then" $lcKey) -}}
{{- end -}}
{{- if not $v.identityLifecycle.baseURL -}}
{{- fail (printf "%s needs identityLifecycle.baseURL: the base URL of the Keycloak the UserLifecycle controller calls (the admin API, e.g. http://keycloak-service.keycloak-system.svc:8080 in cluster); this chart cannot derive it" $lcKey) -}}
{{- end -}}
{{- $ulApi := "identity.krateo.io/v1alpha1/UserLifecycle" -}}
{{- if not ($.Capabilities.APIVersions.Has $ulApi) -}}
{{- fail (printf "%s needs the kind %s, which this cluster does not serve: install identity-lifecycle (its CRDs chart) first. For an offline render (helm template) pass --api-versions %s" $lcKey $ulApi $ulApi) -}}
{{- end -}}
{{- end -}}
{{- /* users[].generatedPassword: a password made inside the cluster for an account a PROGRAM signs in with. Every refusal names the key.
The plan helper checks the password against realm.passwordPolicy (length and character classes). */ -}}
{{- $genSecrets := dict -}}
{{- range $v.users -}}
{{- if and .generatedPassword .generatedPassword.enabled -}}
{{- $_ := set $genSecrets (.generatedPassword.secretName | default .username) true -}}
{{- end -}}
{{- end -}}
{{- if $genSecrets -}}
{{- range $api := list "external-secrets.io/v1/ExternalSecret" "generators.external-secrets.io/v1alpha1/Password" -}}
{{- if not ($.Capabilities.APIVersions.Has $api) -}}
{{- fail (printf "users[].generatedPassword needs the kind %s, which this cluster does not serve: install the External Secrets Operator (a release serving external-secrets.io/v1 and its Password generator) first. For an offline render (helm template) pass --api-versions %s" $api $api) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $withGroups -}}
{{- $names := list -}}{{- range $withGroups -}}{{- $names = append $names .username -}}{{- end -}}
{{- if not $v.identityLifecycle.enabled -}}
{{- fail "users[].groups needs identityLifecycle.enabled: the GroupMemberships authenticate with identity-lifecycle's client and Secret, which are rendered only then" -}}
{{- end -}}
{{- if not $v.identityLifecycle.baseURL -}}
{{- fail "users[].groups needs identityLifecycle.baseURL: the base URL of the Keycloak the GroupMembership controller calls (the admin API, e.g. http://keycloak-service.keycloak-system.svc:8080 in cluster); this chart cannot derive it" -}}
{{- end -}}
{{- $gmApi := "identity.krateo.io/v1alpha1/GroupMembership" -}}
{{- if not ($.Capabilities.APIVersions.Has $gmApi) -}}
{{- fail (printf "users[].groups needs the kind %s, which this cluster does not serve: install identity-lifecycle (its CRDs chart) first. For an offline render (helm template) pass --api-versions %s" $gmApi $gmApi) -}}
{{- end -}}
{{- end -}}
{{- /* Keycloak stores the realm's event types and listeners as sets, and the KOG compares them as
sets: a duplicate here never matches what Keycloak returns, so the realm would be re-PUT and never
converge. Refuse it at render, naming the key and the value. A render check rather than uniqueItems
in values.schema.json, which crdgen would turn into a CRD-level constraint on existing resources. */ -}}
{{- range $evKey := list "types" "listeners" -}}
{{- $seen := dict -}}
{{- $en := 0 -}}
{{- range (index $v.realm.events $evKey | default list) -}}
{{- $en = add1 $en -}}
{{- if hasKey $seen (toString .) -}}
{{- fail (printf "realm.events.%s, entry number %d: the value is listed twice (Keycloak keeps these as a set; remove the duplicate)" $evKey $en) -}}
{{- end -}}
{{- $_ := set $seen (toString .) true -}}
{{- end -}}
{{- end -}}
{{- if hasKey ($v.realm.attributes | default dict) "adminEventsExpiration" -}}
{{- fail "realm.attributes.adminEventsExpiration is owned by realm.events.expiration (it sets admin-event retention when realm.adminEvents.enabled); remove it from realm.attributes and set realm.events.expiration instead" -}}
{{- end -}}
{{- /* An http:// discovery address has no certificate, so an authority to trust for it checks nothing. */ -}}
{{- if and ($v.oidcConfig.tlsCA | default dict).name (hasPrefix "http://" ($v.oidcConfig.discoveryUrl | default "")) -}}
{{- fail "oidcConfig.tlsCA is set, but oidcConfig.discoveryUrl starts with http://, where there is no certificate to check. Use Keycloak's https address, or leave oidcConfig.tlsCA.name empty" -}}
{{- end -}}
{{- /* oidcConfig.stepUp: authn's OIDCConfig spec.stepUp. values.schema.json holds the CRD's own constraints;
what a schema cannot say is checked here. acrValues is the one required member. When realm.attributes sets
acr.loa.map (the realm's acr -> level map), every acr value authn would accept must be a key of it, or
Keycloak would never issue that acr and no step-up could succeed. Without acr.loa.map nothing is checked:
the acr may come from elsewhere (a flow's own acr, an identity provider). */ -}}
{{- with $v.oidcConfig.stepUp -}}
{{- $suProblem := include "kr.stepUpProblem" (dict "v" $v "stepUp" .) | trim -}}
{{- if eq $suProblem "acrValues" -}}
{{- fail "oidcConfig.stepUp.acrValues is required and needs at least one value (remove oidcConfig.stepUp to leave step-up off)" -}}
{{- else if eq $suProblem "maxAge" -}}
{{- fail "oidcConfig.stepUp.maxAge must be greater than zero (authn refuses a step-up config with maxAge <= 0)" -}}
{{- else if eq $suProblem "ttl" -}}
{{- fail "oidcConfig.stepUp.ttl is under 10m: authn's MinStepUpTTL is 10m (the Kubernetes CSR API's minimum) and it refuses a shorter ttl, so no step-up would be advertised. Use 10m or more" -}}
{{- else if eq $suProblem "notjson" -}}
{{- fail "realm.attributes[\"acr.loa.map\"] is not a JSON object" -}}
{{- else if eq $suProblem "notkey" -}}
{{- fail "oidcConfig.stepUp.acrValues: an acr value is not a key of realm.attributes[\"acr.loa.map\"]; Keycloak would never issue that acr. Add it to the map or remove it from acrValues" -}}
{{- else if $suProblem -}}
{{- fail "oidcConfig.stepUp breaks a rule of this chart (its acrValues, maxAge or ttl)" -}}
{{- end -}}
{{- end -}}
{{- /* stepUpLadder: the ladder grants level 1 (password) and level 2 (OTP) and Keycloak turns a reached level into an acr
through realm.attributes["acr.loa.map"], so the map must name both levels, and authn's step-up must ask for an acr that
means level 2: an acr of level 1 would be satisfied by the password alone and the second factor never asked. */ -}}
{{- if $v.stepUpLadder.enabled -}}
{{- if not $v.parentClient.enabled -}}
{{- fail "stepUpLadder.enabled needs parentClient.enabled: the ladder is bound to the portal client only" -}}
{{- end -}}
{{- /* The KeycloakAuthenticationFlow finds a flow by alias and adopts it, so an alias of one of Keycloak's built-in flows would
rewrite a realm-wide flow. The aliases are DefaultAuthenticationFlows (26.6.3) :44-54 (registration, registration form, browser,
direct grant, reset credentials, forms, saml ecp, clients, first broker login) and :51 (docker auth).
The schema's pattern already rejects those with spaces; the lowercase ones are refused here by name. */ -}}
{{- if has $v.stepUpLadder.flowAlias (list "registration" "registration form" "browser" "direct grant" "reset credentials" "forms" "saml ecp" "clients" "first broker login" "docker auth") -}}
{{- fail "stepUpLadder.flowAlias is the alias of a Keycloak built-in flow: the chart would adopt and rewrite that realm-wide flow. Choose another (default krateo-portal-stepup)" -}}
{{- end -}}
{{- $ladderMap := index ($v.realm.attributes | default dict) "acr.loa.map" -}}
{{- if not $ladderMap -}}
{{- fail "stepUpLadder.enabled needs realm.attributes[\"acr.loa.map\"], the realm's acr -> level map, with a level 1 and a level 2 acr, e.g. '{\"silver\":1,\"gold\":2}'" -}}
{{- end -}}
{{- $lmap := $ladderMap | fromJson -}}
{{- if hasKey $lmap "Error" -}}
{{- fail "realm.attributes[\"acr.loa.map\"] is not a JSON object" -}}
{{- end -}}
{{- $levels := dict -}}
{{- range $acr, $lvl := $lmap -}}
{{- $_ := set $levels (printf "%v" $lvl) $acr -}}
{{- end -}}
{{- range $want := list "1" "2" -}}
{{- if not (hasKey $levels $want) -}}
{{- fail (printf "stepUpLadder.enabled needs realm.attributes[\"acr.loa.map\"] to map an acr to level %s (the ladder's level %s step)" $want $want) -}}
{{- end -}}
{{- end -}}
{{- with $v.oidcConfig.stepUp -}}
{{- $l2 := include "kr.stepUpLevel2Problem" (dict "v" $v "acrValues" .acrValues) | trim -}}
{{- if eq $l2 "level2" -}}
{{- fail "oidcConfig.stepUp.acrValues: an acr value must map to level 2 in realm.attributes[\"acr.loa.map\"] when stepUpLadder.enabled: the ladder asks for the OTP only at level 2, so a step-up for any other acr would be satisfied by the password" -}}
{{- else if $l2 -}}
{{- fail "oidcConfig.stepUp.acrValues breaks a rule of this chart" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* clients[].stepUp: a client asks for a minimum sign-in level (the client attribute minimum.acr.value) and is bound to the ladder's flow. */ -}}
{{- $bindNames := dict -}}
{{- $cs := 0 -}}
{{- range $c := $v.clients -}}
{{- $cs = add1 $cs -}}
{{- with $c.stepUp -}}
{{- if not (hasKey . "acr") -}}
{{- fail (printf "clients, entry number %d: stepUp.acr is required: the name of a level of realm.attributes[\"acr.loa.map\"], or an empty string to take the minimum off" $cs) -}}
{{- end -}}
{{- if .acr -}}
{{- $bn := include "kr.clientBindingName" (dict "v" $v "clientId" $c.clientId) -}}
{{- if hasKey $bindNames $bn -}}
{{- fail (printf "clients, entry number %d: stepUp would get the same object name as the stepUp of an earlier client: their clientIds are the same up to the length the object name allows; give one of them a clientId that differs earlier" $cs) -}}
{{- end -}}
{{- $_ := set $bindNames $bn $c.clientId -}}
{{- if not $v.stepUpLadder.enabled -}}
{{- fail (printf "clients, entry number %d: stepUp needs stepUpLadder.enabled: a minimum sign-in level is asked for only by a sign-in flow that has levels" $cs) -}}
{{- end -}}
{{- if and $v.identityProviders (not $v.stepUpLadder.realmFlow) -}}
{{- fail (printf "clients, entry number %d: stepUp together with identityProviders needs stepUpLadder.realmFlow" $cs) -}}
{{- end -}}
{{- $lm := index $v.realm.attributes "acr.loa.map" | fromJson -}}
{{- if not (hasKey $lm .acr) -}}
{{- fail (printf "clients, entry number %d: stepUp.acr is not a key of realm.attributes[\"acr.loa.map\"]" $cs) -}}
{{- end -}}
{{- if ne (printf "%v" (index $lm .acr)) "2" -}}
{{- fail (printf "clients, entry number %d: stepUp.acr must map to level 2 in realm.attributes[\"acr.loa.map\"]: the second factor is asked for at level 2 only" $cs) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $ids := dict -}}
{{- if $v.parentClient.enabled -}}{{- $_ := set $ids $v.parentClient.clientId true -}}{{- end -}}
{{- $cn := 0 -}}
{{- range $v.clients -}}
{{- $cn = add1 $cn -}}
{{- if not .clientId -}}
{{- fail (printf "clients, entry number %d: every client needs a clientId" $cn) -}}
{{- end -}}
{{- if hasKey $ids .clientId -}}
{{- fail (printf "clients, entry number %d: clientId is declared twice (or equals parentClient.clientId)" $cn) -}}
{{- end -}}
{{- $_ := set $ids .clientId true -}}
{{- if not .redirectUris -}}
{{- fail (printf "clients, entry number %d: redirectUris is required: the relying party's exact redirect URI (e.g. Keystone's OIDCRedirectURI)" $cn) -}}
{{- end -}}
{{- end -}}
{{- $clientSet := dict "identityLifecycle" $v.identityLifecycle "groupsClient" $v.groupsClient "eventsReaderClient" $v.eventsReaderClient "peopleClient" $v.peopleClient "ideClient" $v.ideClient "hermesClient" $v.hermesClient "emailActionsClient" $v.emailActionsClient -}}
{{- range $cliName := list "emailActionsClient" "eventsReaderClient" "groupsClient" "hermesClient" "ideClient" "identityLifecycle" "peopleClient" -}}
{{- $c := get $clientSet $cliName -}}
{{- if and $c.enabled (or (ne $cliName "emailActionsClient") (include "kr.emailActionsRedirects" $v | fromJsonArray)) -}}
{{- if not $c.clientId -}}
{{- fail (printf "%s.clientId is required when %s.enabled" $cliName $cliName) -}}
{{- end -}}
{{- if hasKey $ids $c.clientId -}}
{{- fail (printf "%s.clientId is already used by another client of this chart" $cliName) -}}
{{- end -}}
{{- $_ := set $ids $c.clientId true -}}
{{- end -}}
{{- end -}}
{{- include "kr.checkPublicClients" (dict "v" $v "ids" $ids) -}}
{{- $secretClients := dict "identityLifecycle" $v.identityLifecycle "groupsClient" $v.groupsClient "eventsReaderClient" $v.eventsReaderClient "peopleClient" $v.peopleClient -}}
{{- range $cliName := list "eventsReaderClient" "groupsClient" "identityLifecycle" "peopleClient" -}}
{{- $c := get $secretClients $cliName -}}
{{- if $c.enabled -}}
{{- if or (not $c.secret.name) (not $c.secret.key) -}}
{{- fail (printf "%s.secret.name and .key are required when %s.enabled (the Secret its owner mounts)" $cliName $cliName) -}}
{{- end -}}
{{- if or (not $c.roleClientId) (not $c.roles) -}}
{{- fail (printf "%s.roleClientId and .roles are required when %s.enabled" $cliName $cliName) -}}
{{- end -}}
{{- $seen := dict -}}
{{- $rn := 0 -}}
{{- range $c.roles -}}
{{- $rn = add1 $rn -}}
{{- if hasKey $seen (toString .) -}}
{{- fail (printf "%s.roles, entry number %d: the value is listed twice (compared as a set; remove the duplicate)" $cliName $rn) -}}
{{- end -}}
{{- $_ := set $seen (toString .) true -}}
{{- end -}}
{{- $seenScopes := dict -}}
{{- $sn := 0 -}}
{{- range $c.extraDefaultClientScopes -}}
{{- $sn = add1 $sn -}}
{{- if not (toString .) -}}
{{- fail (printf "%s.extraDefaultClientScopes, entry number %d is empty" $cliName $sn) -}}
{{- end -}}
{{- if hasKey $seenScopes (toString .) -}}
{{- fail (printf "%s.extraDefaultClientScopes, entry number %d: the value is listed twice" $cliName $sn) -}}
{{- end -}}
{{- $_ := set $seenScopes (toString .) true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* peopleClient: this client only reads. Its roles can be fewer than the three, never others, and they are realm-management's. */ -}}
{{- with $v.peopleClient -}}
{{- if .enabled -}}
{{- if ne (toString .roleClientId) "realm-management" -}}
{{- fail "peopleClient.roleClientId must be realm-management: this client only reads" -}}
{{- end -}}
{{- $pn := 0 -}}
{{- range .roles -}}
{{- $pn = add1 $pn -}}
{{- if not (has (toString .) (list "view-users" "view-identity-providers" "view-clients")) -}}
{{- fail (printf "peopleClient.roles, entry number %d: only view-users, view-identity-providers and view-clients are accepted: this client only reads" $pn) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* The events reader (identity-lifecycle's eventsReader): without view-events it reads nothing, without view-users it cannot name a person
(GET /users/{id}), and a realm that does not store the types it writes records for is read incompletely. The list is the reader's own
(identity-lifecycle's `events` docs: the types that get a record). */ -}}
{{- with $v.eventsReaderClient -}}
{{- if .enabled -}}
{{- range $needRole := list "view-events" "view-users" -}}
{{- if not (has $needRole $v.eventsReaderClient.roles) -}}
{{- fail (printf "eventsReaderClient.roles must hold %s: the reader reads the stored events with view-events and looks a person up by id with view-users (query-users is not enough)" $needRole) -}}
{{- end -}}
{{- end -}}
{{- if not $v.realm.events.enabled -}}
{{- fail "eventsReaderClient.enabled needs realm.events.enabled: with the realm's events off there is nothing to read" -}}
{{- end -}}
{{- $stored := $v.realm.events.types | default list -}}
{{- /* The event types the identity provider events reader writes a record for (the user events), as the list below: what the reader records in the version this chart is released with, which is what the render requires. A type missing from
realm.events.types is not stored by Keycloak, so the reader never sees it. The list is written in two repositories (here, and WantedTypes() in identity-lifecycle's internal/idpevents/mapping.go, which a test pins to the same names): whoever changes the reader's table of event types changes both. hack/check-events-reader-client.py pins this copy only. */ -}}
{{- range $evType := list "CODE_TO_TOKEN_ERROR" "IDENTITY_PROVIDER_FIRST_LOGIN_ERROR" "IDENTITY_PROVIDER_LOGIN_ERROR" "IDENTITY_PROVIDER_POST_LOGIN_ERROR" "IDENTITY_PROVIDER_RESPONSE_ERROR" "EXECUTE_ACTIONS_ERROR" "EXECUTE_ACTION_TOKEN_ERROR" "LOGIN" "LOGIN_ERROR" "LOGOUT" "LOGOUT_ERROR" "REMOVE_CREDENTIAL" "REMOVE_CREDENTIAL_ERROR" "RESET_PASSWORD_ERROR" "SEND_RESET_PASSWORD" "SEND_RESET_PASSWORD_ERROR" "UPDATE_CREDENTIAL" "UPDATE_CREDENTIAL_ERROR" "UPDATE_EMAIL" "UPDATE_EMAIL_ERROR" "UPDATE_PROFILE" "UPDATE_PROFILE_ERROR" "VERIFY_EMAIL" "VERIFY_EMAIL_ERROR" "FEDERATED_IDENTITY_LINK" "FEDERATED_IDENTITY_LINK_ERROR" "FEDERATED_IDENTITY_OVERRIDE_LINK" "REMOVE_FEDERATED_IDENTITY" "REGISTER" "REGISTER_ERROR" -}}
{{- if not (has $evType $stored) -}}
{{- fail (printf "eventsReaderClient.enabled needs the realm to store the event types the reader writes records for; add %s to realm.events.types" $evType) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* 0.7.0 moved ideClient.audience to mcp.audience (one value for every MCP client) and dropped ideClient.groupsClaim
(authn reads the claim `groups` and no other). Upgrades carry the old keys: --reuse-values, and a stored composition,
hold 0.6.x's values, its default groupsClaim `groups` included. So a value that agrees passes, and one that would
silently change tokens fails. */ -}}
{{- with $v.ideClient.audience -}}
{{- if ne (toString .) (toString $v.mcp.audience) -}}
{{- fail "ideClient.audience moved to mcp.audience in 0.7.0 (one value for the IDE, Hermes and registered agent clients): set mcp.audience to it, and remove ideClient.audience" -}}
{{- end -}}
{{- end -}}
{{- with $v.ideClient.groupsClaim -}}
{{- if ne (toString .) "groups" -}}
{{- fail "ideClient.groupsClaim is gone in 0.7.0: authn reads the claim named groups and no other, so remove it" -}}
{{- end -}}
{{- end -}}
{{- if and (or $v.ideClient.enabled $v.hermesClient.enabled $v.agentRegistration.enabled) (not $v.mcp.audience) -}}
{{- fail "mcp.audience is required when ideClient, hermesClient or agentRegistration is enabled: the MCP resource the gateway expects in the access token's aud (e.g. https://cmp.example.com/mcp)" -}}
{{- end -}}
{{- if $v.agentRegistration.enabled -}}
{{- if not $v.realm.events.enabled -}}
{{- fail "agentRegistration.enabled needs realm.events.enabled: the cleanup of never-enabled registered clients reads their CLIENT_REGISTER events" -}}
{{- end -}}
{{- /* The cleanup reads registrations OLDER than 7 days, so events kept exactly 7 days expire just as they become
useful; 14 days leaves it a week. Admin events tell a never-enabled client from one an admin enabled and later
disabled (an admin UPDATE on clients/<id>, measured on 26.6.3), which must never be cleaned up. */ -}}
{{- if lt (int64 ($v.realm.events.expiration | default 0)) 1209600 -}}
{{- fail "agentRegistration.enabled needs realm.events.expiration >= 1209600 (14 days): the never-enabled cleanup reads CLIENT_REGISTER events older than 7 days" -}}
{{- end -}}
{{- if not ($v.realm.adminEvents | default dict).enabled -}}
{{- fail "agentRegistration.enabled needs realm.adminEvents.enabled: without admin events the cleanup cannot tell a never-enabled client from one an admin disabled" -}}
{{- end -}}
{{- if lt (int $v.agentRegistration.maxClients) 1 -}}
{{- fail "agentRegistration.maxClients must be >= 1" -}}
{{- end -}}
{{- end -}}
{{- if $v.ideClient.enabled -}}
{{- if not $v.ideClient.redirectUris -}}
{{- fail "ideClient.redirectUris is required when ideClient.enabled (e.g. http://localhost:* and http://127.0.0.1:*)" -}}
{{- end -}}
{{- end -}}
{{- $gn := 0 -}}
{{- range $v.groups -}}
{{- $gn = add1 $gn -}}
{{- if or (hasPrefix "/" .name) (hasPrefix "system:" .name) (hasPrefix "krateo:" .name) -}}
{{- fail (printf "groups, entry number %d: a group name must not start with \"/\" (a group path), \"system:\" (reserved for Kubernetes) or \"krateo:\" (reserved for authn, e.g. krateo:loa:2)" $gn) -}}
{{- end -}}
{{- end -}}
{{- /* oidcConfig.allowedGroups entries are matched by authn against the groups claim. authn issues the krateo:* families (loa, pam,
delegation) itself and they stay BARE, never matchable from an IdP group; system:* is Kubernetes'. The same names are refused for groups[]
above, and an entry "/krateo:x" (what groupsFullPath would render) is refused as well, so the check trims one leading "/" and holds in both modes. */ -}}
{{- $ag := 0 -}}
{{- range $v.oidcConfig.allowedGroups -}}
{{- $ag = add1 $ag -}}
{{- $bare := trimPrefix "/" (toString .) -}}
{{- if or (hasPrefix "system:" $bare) (hasPrefix "krateo:" $bare) -}}
{{- fail (printf "oidcConfig.allowedGroups, entry number %d: after one leading \"/\" it starts with \"system:\" (reserved for Kubernetes) or \"krateo:\" (reserved for authn, e.g. krateo:loa:2, which authn issues itself and never matches from an IdP group). Remove it" $ag) -}}
{{- end -}}
{{- end -}}
{{- $er := 0 -}}
{{- range $v.emailActionsClient.redirectUris -}}
{{- $er = add1 $er -}}
{{- if contains "*" . -}}
{{- fail (printf "emailActionsClient.redirectUris, entry number %d: it holds a wildcard; the client names the landing page, so each entry must be one exact URI" $er) -}}
{{- end -}}
{{- end -}}
{{- if $v.userProfile.enabled -}}
{{- $seen := dict "username" true "email" true "firstName" true "lastName" true -}}
{{- $pa := 0 -}}
{{- range $v.userProfile.attributes -}}
{{- $pa = add1 $pa -}}
{{- if not .name -}}
{{- fail (printf "userProfile.attributes, entry number %d: every attribute needs a name" $pa) -}}
{{- end -}}
{{- if hasKey $seen .name -}}
{{- fail (printf "userProfile.attributes, entry number %d: the name is declared twice, or redeclares a built-in (username, email, firstName and lastName come from Keycloak's default profile)" $pa) -}}
{{- end -}}
{{- $_ := set $seen .name true -}}
{{- end -}}
{{- end -}}
{{- if and $v.parentClient.enabled (not $v.parentClient.redirectUris) -}}
{{- fail "parentClient.redirectUris is required when parentClient.enabled (e.g. https://cmp.example.com/auth?kind=oidc)" -}}
{{- end -}}
{{- if $v.realm.smtp.enabled -}}
{{- if or (not $v.realm.smtp.host) (not $v.realm.smtp.from) -}}
{{- fail "realm.smtp.host and realm.smtp.from are required when realm.smtp.enabled" -}}
{{- end -}}
{{- if eq $v.realm.smtp.authType "token" -}}
{{- if or (not $v.realm.smtp.token.url) (not $v.realm.smtp.token.clientId) -}}
{{- fail "realm.smtp.token.url and .clientId are required when realm.smtp.authType is token" -}}
{{- end -}}
{{- if not $v.realm.smtp.token.scope -}}
{{- fail "realm.smtp.token.scope is required when realm.smtp.enabled and realm.smtp.authType is token: the OAuth2 scope of your mail provider's client-credentials token (there is no default; for Microsoft 365 see examples/microsoft-365)" -}}
{{- end -}}
{{- end -}}
{{- if and (eq $v.realm.smtp.authType "token") (ne ($v.realm.smtp.auth | toString) "true") -}}
{{- fail "realm.smtp.authType token needs realm.smtp.auth \"true\"" -}}
{{- end -}}
{{- end -}}
{{- /* The optional ExternalSecret that produces the credentials Secret: every precondition fails the render, naming the key. */ -}}
{{- $se := $v.realm.smtp.credentialsSecret.externalSecret | default dict -}}
{{- if $se.enabled -}}
{{- $smtpEs := "realm.smtp.credentialsSecret.externalSecret" -}}
{{- if not $v.realm.smtp.enabled -}}
{{- fail (printf "%s.enabled needs realm.smtp.enabled: there is no SMTP credentials Secret to produce" $smtpEs) -}}
{{- end -}}
{{- if ne ($v.realm.smtp.auth | toString) "true" -}}
{{- fail (printf "%s.enabled needs realm.smtp.auth \"true\": with auth off no credentials Secret is used" $smtpEs) -}}
{{- end -}}
{{- if not (dig "secretStoreRef" "name" "" $se) -}}
{{- fail (printf "%s.secretStoreRef.name is required when %s.enabled" $smtpEs $smtpEs) -}}
{{- end -}}
{{- if not (has (dig "secretStoreRef" "kind" "ClusterSecretStore" $se) (list "ClusterSecretStore" "SecretStore")) -}}
{{- fail (printf "%s.secretStoreRef.kind must be ClusterSecretStore or SecretStore" $smtpEs) -}}
{{- end -}}
{{- $secretField := ternary "clientSecret" "password" (eq $v.realm.smtp.authType "token") -}}
{{- range $smtpField := list "username" $secretField -}}
{{- if not (dig $smtpField "key" "" $se) -}}
{{- if eq $smtpField "username" -}}
{{- fail (printf "%s.username.key is required: the remote key of the SMTP user, written under credentialsSecret.userKey" $smtpEs) -}}
{{- end -}}
{{- fail (printf "%s.%s.key is required when realm.smtp.authType is %s: the remote key of the %s" $smtpEs $smtpField (ternary "token" "basic" (eq $smtpField "clientSecret")) (ternary "OAuth2 client secret" "SMTP password" (eq $smtpField "clientSecret"))) -}}
{{- end -}}
{{- end -}}
{{- range $smtpField := list "username" "password" "clientSecret" -}}
{{- if and (dig $smtpField "property" "" $se) (not (dig $smtpField "key" "" $se)) -}}
{{- fail (printf "%s.%s.property is set without %s.%s.key: a property alone names nothing" $smtpEs $smtpField $smtpEs $smtpField) -}}
{{- end -}}
{{- end -}}
{{- $esApi := "external-secrets.io/v1/ExternalSecret" -}}
{{- if not ($.Capabilities.APIVersions.Has $esApi) -}}
{{- fail (printf "%s.enabled needs the kind ExternalSecret (%s), which this cluster does not serve: install the External Secrets Operator (a release serving external-secrets.io/v1) first. For an offline render (helm template) pass --api-versions %s" $smtpEs $esApi $esApi) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* A confidential client's secret, generated ONCE by External Secrets Operator into a Secret.
Args: obj (object-name prefix), name/key (target Secret), length, root (the top context). */ -}}
{{- define "kr.generatedClientSecret" -}}
---
# The client secret, generated once by External Secrets Operator into {{ .name | quote }}. The KOG reads it
# into the client (clientSecretRef); the client's owner reads the same Secret (a relying party such as
# Keystone syncs it into its own namespace; identity-lifecycle mounts it). refreshInterval "0" never
# regenerates it, and `keep` lets it survive an uninstall: a new value is not re-pushed to Keycloak
# while the client's spec is unchanged, so a regenerated secret would silently diverge from the one
# the client's owner holds.
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata:
  name: {{ printf "%s-secret" .obj | quote }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "kr.labels" .root | nindent 4 }}
  annotations:
    helm.sh/resource-policy: keep
spec:
  length: {{ .length | default 48 }}
  digits: 10
  symbols: 0
  noUpper: false
  allowRepeat: true
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: {{ printf "%s-secret" .obj | quote }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "kr.labels" .root | nindent 4 }}
  annotations:
    helm.sh/resource-policy: keep
spec:
  refreshInterval: "0"
  target:
    name: {{ .name | quote }}
    creationPolicy: Owner
    template:
      data:
        {{ .key | quote }}: {{ "{{ .password }}" | quote }}
  dataFrom:
    - sourceRef:
        generatorRef:
          apiVersion: generators.external-secrets.io/v1alpha1
          kind: Password
          name: {{ printf "%s-secret" .obj | quote }}
{{- end -}}

{{- /* users[].generatedPassword: what the password must look like, derived from realm.passwordPolicy, as the YAML of a dict
(length, lower, upper, digits, symbols, body, maxLength, expireDays, generation, secret). Fails the render, naming the key,
for what cannot be satisfied. Input: dict v (the effective values), user (the users[] entry), obj (the KeycloakUser object name).
What it reads: minLength, upperCase, lowerCase, digits, specialChars, and `maxLength(N)` from realm.passwordPolicy.extra. notUsername,
notEmail and history hold for a random password (a collision has a probability of about 2^-140). What it cannot read: any other entry of
`extra` (regexPattern, passwordBlacklist, ...): the render does not check them (docs/configuration.md says so). */ -}}
{{- define "kr.generatedPasswordPlan" -}}
{{- $v := .v -}}
{{- $u := .user -}}
{{- $gp := $u.generatedPassword -}}
{{- $problem := "" -}}
{{- $pp := $v.realm.passwordPolicy | default dict -}}
{{- $minLen := int ($pp.minLength | default 0) -}}
{{- $lower := max 1 (int ($pp.lowerCase | default 0)) -}}
{{- $upper := max 1 (int ($pp.upperCase | default 0)) -}}
{{- $digits := max 1 (int ($pp.digits | default 0)) -}}
{{- $symbols := max 1 (int ($pp.specialChars | default 0)) -}}
{{- /* Keycloak refuses a password longer than 64 characters unless realm.passwordPolicy sets maxLength(N) (its own default). */ -}}
{{- $maxLen := 64 -}}
{{- range ($pp.extra | default list) -}}
{{- $m := regexFindAll "^\\s*maxLength\\(\\s*([0-9]+)\\s*\\)\\s*$" (toString .) 1 -}}
{{- if $m -}}{{- $maxLen = int (regexReplaceAll "[^0-9]" (index $m 0) "") -}}{{- end -}}
{{- end -}}
{{- $need := add $lower $upper $digits $symbols -}}
{{- $floor := max $minLen (add $need 1) -}}
{{- if gt $floor $maxLen -}}
{{- $problem = $problem | default "classes" -}}
{{- end -}}
{{- $length := int ($gp.length | default 0) -}}
{{- if eq $length 0 -}}{{- $length = min (max 32 $floor) $maxLen -}}{{- end -}}
{{- if lt $length $minLen -}}
{{- $problem = $problem | default "below" -}}
{{- end -}}
{{- if le $length $need -}}
{{- $problem = $problem | default "exceed" -}}
{{- end -}}
{{- if gt $length $maxLen -}}
{{- $problem = $problem | default "above" -}}
{{- end -}}
{{- /* rotateEvery: ESO regenerates the password at that interval (refreshPolicy Periodic) and the KOG pushes the changed Secret to Keycloak at its next
poll (3 minutes), so a password that expires is replaced before it does. At most two thirds of expireDays: the last third is the time to notice a failed rotation. */ -}}
{{- $rot := 0 -}}
{{- if $gp.rotateEvery -}}
{{- $rot = int (include "kr.durationSeconds" $gp.rotateEvery) -}}
{{- if lt $rot 60 -}}{{- $problem = $problem | default "minute" -}}{{- end -}}
{{- $exp := mul (int ($pp.expireDays | default 0)) 86400 -}}
{{- if and (gt $exp 0) (gt (mul $rot 3) (mul $exp 2)) -}}
{{- $problem = $problem | default "thirds" -}}
{{- end -}}
{{- end -}}
{{- $gen := int ($gp.generation | default 1) -}}
{{- if lt $gen 1 -}}{{- $problem = $problem | default "generation" -}}{{- end -}}
{{- if $problem -}}
problem: {{ $problem }}
{{- else -}}
length: {{ $length }}
lower: {{ $lower }}
upper: {{ $upper }}
digits: {{ $digits }}
symbols: {{ $symbols }}
body: {{ sub $length $need }}
maxLength: {{ $maxLen }}
expireDays: {{ int ($pp.expireDays | default 0) }}
rotateEvery: {{ $gp.rotateEvery | default "" | quote }}
rotateSeconds: {{ $rot }}
generation: {{ $gen }}
secret: {{ $gp.secretName | default (printf "%s-password" .obj) | quote }}
{{- end -}}
{{- end -}}

{{- /* A user's generated password, made INSIDE the cluster by External Secrets Operator and held by nobody: one Password generator per
piece, and ONE ExternalSecret whose template joins them into the Secret (keys username and password). Why pieces: ESO's Password
generator (go-password, ESO 2.15.0 generators/v1/password) places EXACTLY `digits` digits and `symbols` symbols but draws every other
character from the lower and upper letters at random, so upper and lower case are only likely, never guaranteed. Each class a policy can
require therefore has a generator of exactly its count, and the upper-case piece is lower-case text through the template's upper(): the
password holds at least the required count of each class by construction, not by chance.
The generators are named by `generation`: raising it points the ExternalSecret at NEW generators and (refreshPolicy OnChange) ESO writes
the new password into the SAME Secret. Nothing here is kept: the Secret goes with its ExternalSecret when the option is switched off or the
release removed. Everything in the ExternalSecret's spec, labels and annotations is a function of the user, the Secret name and `generation` ONLY (no chart
version, no policy value, and every one of the five pieces is always present): with OnChange ESO regenerates whenever the ExternalSecret changes, and a new password that Keycloak was not
given locks the account. The policy's values (expireDays, lengths) therefore live on the KeycloakUser's annotations and in the generators,
which ESO does not watch: a policy change takes effect at the next generation.
Args: user, obj, plan (kr.generatedPasswordPlan, as a dict), root (the top context). */ -}}
{{- define "kr.generatedUserPassword" -}}
{{- $p := .plan -}}
{{- $g := printf "%s-pw-g%d" .obj (int $p.generation) -}}
{{- /* the Secret's template is a template of its own: "{{" in a username is written so that it stays text there */ -}}
{{- $username := replace "{{" "{{ `{{` }}" .user.username -}}
{{- $pieces := list -}}
{{- $pieces = append $pieces (dict "k" "body" "length" $p.body "digits" (div (int $p.body) 4) "symbols" 0 "noUpper" false) -}}
{{- $pieces = append $pieces (dict "k" "lower" "length" $p.lower "digits" 0 "symbols" 0 "noUpper" true) -}}
{{- $pieces = append $pieces (dict "k" "upper" "length" $p.upper "digits" 0 "symbols" 0 "noUpper" true) -}}
{{- $pieces = append $pieces (dict "k" "digit" "length" $p.digits "digits" $p.digits "symbols" 0 "noUpper" true) -}}
{{- $pieces = append $pieces (dict "k" "symbol" "length" $p.symbols "digits" 0 "symbols" $p.symbols "noUpper" true) -}}
{{- $expr := "" -}}
{{- range $pc := $pieces -}}{{- $expr = printf "%s{{ .%s%s }}" $expr $pc.k (ternary " | upper" "" (eq $pc.k "upper")) -}}{{- end -}}
{{- range $pc := $pieces }}
---
# One piece of {{ $.user.username | quote }}'s generated password (generation {{ $p.generation }}). It goes with the ExternalSecret below.
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata:
  name: {{ printf "%s-%s" $g $pc.k | quote }}
  namespace: {{ $.root.Release.Namespace }}
  labels:
    {{- include "kr.labels" $.root | nindent 4 }}
spec:
  length: {{ $pc.length }}
  digits: {{ $pc.digits }}
  symbols: {{ $pc.symbols }}
  noUpper: {{ $pc.noUpper }}
  allowRepeat: true
  {{- if gt (int $pc.symbols) 0 }}
  symbolCharacters: "-_."
  {{- end }}
{{- end }}
---
# The password of the account {{ .user.username | quote }}, generated inside the cluster and written into the Secret {{ $p.secret | quote }} (keys username and
# password). Nobody sets or sees it. The KeycloakUser's credentials apply it to Keycloak when generation changes (and on create).
{{- if gt (int $p.rotateSeconds) 0 }}
# It is REGENERATED every {{ $p.rotateEvery | quote }} (users[].generatedPassword.rotateEvery): the KOG pushes each new password to Keycloak at its next poll
# (3 minutes). {{- if gt (int $p.expireDays) 0 }} realm.passwordPolicy.expireDays is {{ $p.expireDays }}, so it is always replaced long before it expires.{{- end }}
{{- else if gt (int $p.expireDays) 0 }}
# IT EXPIRES: realm.passwordPolicy.expireDays is {{ $p.expireDays }}, so Keycloak demands a new password {{ $p.expireDays }} days after the last one was set,
# and a program that cannot answer is locked out. Raise users[].generatedPassword.generation within {{ $p.expireDays }} days of the last change
# (this chart cannot do it by itself).
{{- else }}
# It does not expire (realm.passwordPolicy.expireDays is unset).
{{- end }}
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: {{ printf "%s-pw" .obj | quote }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    app.kubernetes.io/name: krateo-keycloak-realm
    app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
    app.kubernetes.io/managed-by: {{ .root.Release.Service | quote }}
spec:
  {{- if gt (int $p.rotateSeconds) 0 }}
  refreshPolicy: Periodic
  refreshInterval: {{ $p.rotateEvery | quote }}
  {{- else }}
  refreshPolicy: OnChange
  {{- end }}
  target:
    name: {{ $p.secret | quote }}
    creationPolicy: Owner
    template:
      metadata:
        labels:
          krateo.io/generated-password: "true"
          app.kubernetes.io/name: krateo-keycloak-realm
          app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
        annotations:
          krateo.io/generated-password-username: {{ $username | quote }}
          krateo.io/generated-password-generation: {{ $p.generation | quote }}
      data:
        username: {{ $username | quote }}
        password: {{ $expr | quote }}
  dataFrom:
    {{- range $pc := $pieces }}
    - sourceRef:
        generatorRef:
          apiVersion: generators.external-secrets.io/v1alpha1
          kind: Password
          name: {{ printf "%s-%s" $g $pc.k | quote }}
      rewrite:
        - regexp:
            source: "^password$"
            target: {{ $pc.k | quote }}
    {{- end }}
{{- end -}}

{{- /* The `mcp` client scope's id: deterministic (a UUIDv5-shaped digest of the realm name), so its mappers
(KeycloakClientScopeProtocolMapper clientScopeId) can name the scope without looking it up. Keycloak honours a
caller-chosen client-scope id (measured on 26.6.3). Arg: the effective values. */ -}}
{{- define "kr.mcpScopeId" -}}
{{- $h := sha256sum (printf "krateo-keycloak-realm/%s/client-scope/mcp" .realm.name) -}}
{{- printf "%s-%s-5%s-8%s-%s" (substr 0 8 $h) (substr 8 12 $h) (substr 13 16 $h) (substr 17 20 $h) (substr 20 32 $h) -}}
{{- end -}}

{{- /* The distinct origins (<scheme>://<host[:port]>, in order of first appearance) of a list of URIs, as a JSON list.
Args: uris (the list), kind (portal or email: which caller, so which fix the error gives). Never
a wildcard: a URI whose origin cannot be derived (no scheme, or a wildcard in the host or port) fails the render. */ -}}
{{- define "kr.originsOf" -}}
{{- $origins := list -}}
{{- $on := 0 -}}
{{- range $u := .uris -}}
{{- $on = add1 $on -}}
{{- $origin := regexFind "^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]+" (toString $u) -}}
{{- if or (not $origin) (contains "*" $origin) -}}
{{- fail (printf "parentClient.redirectUris, entry number %d has no derivable origin (it needs a scheme and a host without a wildcard); %s" $on (ternary "set parentClient.postLogoutRedirectUris explicitly (\"+\" or a \"##\"-separated list)" "set emailActionsClient.redirectUris explicitly or disable emailActionsClient" (eq $.kind "portal"))) -}}
{{- end -}}
{{- if not (has $origin $origins) -}}
{{- $origins = append $origins $origin -}}
{{- end -}}
{{- end -}}
{{- toJson $origins -}}
{{- end -}}

{{- /* The portal client's post.logout.redirect.uris attribute (Keycloak joins the entries with "##").
An explicit parentClient.postLogoutRedirectUris (including "+") is rendered unchanged. When it is unset, the
list is every parentClient.redirectUris entry (what "+" meant) plus <scheme>://<host[:port]>/login for each distinct
origin of those entries (kr.originsOf): the portal's RP-initiated logout returns the browser to its /login page. */ -}}
{{- define "kr.portalPostLogoutUris" -}}
{{- $c := .parentClient -}}
{{- if $c.postLogoutRedirectUris -}}
{{- $c.postLogoutRedirectUris -}}
{{- else -}}
{{- $out := list -}}
{{- range $u := $c.redirectUris -}}
{{- if not (has $u $out) -}}
{{- $out = append $out $u -}}
{{- end -}}
{{- end -}}
{{- range $o := include "kr.originsOf" (dict "uris" $c.redirectUris "kind" "portal") | fromJsonArray -}}
{{- $login := printf "%s/login" $o -}}
{{- if not (has $login $out) -}}
{{- $out = append $out $login -}}
{{- end -}}
{{- end -}}
{{- join "##" $out -}}
{{- end -}}
{{- end -}}

{{- /* The email-actions client's redirect URIs, as a JSON list (empty: the client is not rendered). An explicit
emailActionsClient.redirectUris is used unchanged. Otherwise <scheme>://<host[:port]>/login for each distinct origin of
parentClient.redirectUris (kr.originsOf), when the portal client is enabled. */ -}}
{{- define "kr.emailActionsRedirects" -}}
{{- $a := .emailActionsClient -}}
{{- if not $a.enabled -}}
[]
{{- else if $a.redirectUris -}}
{{- toJson $a.redirectUris -}}
{{- else if .parentClient.enabled -}}
{{- $out := list -}}
{{- range $o := include "kr.originsOf" (dict "uris" .parentClient.redirectUris "kind" "email") | fromJsonArray -}}
{{- $out = append $out (printf "%s/login" $o) -}}
{{- end -}}
{{- toJson $out -}}
{{- else -}}
[]
{{- end -}}
{{- end -}}

{{- /* identityProviders[]: the object name of a KeycloakIdentityProvider or KeycloakIdentityProviderMapper. A readable prefix
(the parts joined with "-", lowercased, every character outside [a-z0-9-] folded to "-", at most 54 characters) and "-" and
the first 8 hex digits of sha256 over the RAW parts, so ("a-b", "c") and ("a", "b-c") never collide and the name is a valid
DNS-1123 label. Input: a list of parts. */ -}}
{{- define "kr.idpObjName" -}}
{{- $hash := join "\x00" . | sha256sum | trunc 8 -}}
{{- $slug := regexReplaceAll "[^a-z0-9-]+" (join "-" . | lower) "-" -}}
{{- $prefix := regexReplaceAll "-+$" ($slug | trimPrefix "-" | trunc 54) "" -}}
{{- if $prefix -}}{{ $prefix }}-{{ $hash }}{{- else -}}{{ $hash }}{{- end -}}
{{- end -}}

{{- /* identityProviders[]: the Keycloak group path a mapper's `group` names. A bare name is a groups[] name and gets its
leading "/"; a value starting with "/" is a full path kept as is. */ -}}
{{- define "kr.idpGroupPath" -}}
{{- if hasPrefix "/" . -}}{{ . }}{{- else -}}/{{ . }}{{- end -}}
{{- end -}}

{{- /* The canonical group-name helper of docs/groups-full-path.md, copied verbatim (hack/check-include-ancestors.py holds the copy equal to the doc's). */ -}}
{{- define "groupName" -}}
{{- $g := . -}}
{{- if not (contains "/" $g) -}}
{{- $g -}}
{{- else -}}
{{- $s := regexReplaceAll "[^a-z0-9-]+" (lower $g) "-" | trimAll "-" | trunc 40 | trimSuffix "-" -}}
{{- printf "%s-%s" (default "g" $s) (sha256sum $g | trunc 8) -}}
{{- end -}}
{{- end -}}

{{- /* identityProviders[].mappers[].includeAncestors: the extra mappers that make a brokered user an explicit member of every ancestor of
the groups its includeAncestors mappers name. Consumers match group strings exactly (RBAC Group subjects, deny lists, allowedGroups),
so /tenants/test alone misses every grant bound to /tenants. The ancestor is ONE mapper per (provider, ancestor), its regex the anchored
union of the source values, generated from the same mapper list: one source, so the ancestor list cannot drift from the subgroup mappers,
and fail closed, so a source removed from values drops its value from the ancestor too. Mappers naming the same group OR together
(Keycloak 26: AbstractClaimToGroupMapper.updateBrokeredUser and AbstractAttributeToGroupMapper skip a group another mapper already
assigned, context.hasMapperAssignedGroup), so a declared mapper on a generated ancestor would be a second, hidden path into it: refused.
Input: dict "p" (the provider). Output: JSON list of mappers shaped like declared ones (name, type, syncMode,
group, claims or attributes, regex), empty when no mapper sets includeAncestors. When a rule is broken it renders instead a JSON object
{"problem": a word, "mapper": the position of the mapper, counted from 1}, and kr.checkIdentityProviders fails with a sentence naming the key. */ -}}
{{- define "kr.idpAncestors" -}}
{{- $p := .p -}}
{{- $anc := dict -}}
{{- $order := list -}}
{{- $problem := "" -}}
{{- $pos := 0 -}}
{{- range $j, $m := ($p.mappers | default list) -}}
{{- if not $problem -}}
{{- if eq (toString $m.includeAncestors) "true" -}}
{{- if not (has $m.type (list "oidc-advanced-group-idp-mapper" "saml-advanced-group-idp-mapper")) -}}
{{- $problem = "type" -}}{{- $pos = add1 $j -}}
{{- else -}}
{{- $segs := list -}}
{{- if hasPrefix "/" ($m.group | default "") -}}{{- $segs = splitList "/" (trimPrefix "/" $m.group) -}}{{- end -}}
{{- if lt (len $segs) 2 -}}
{{- $problem = "depth" -}}{{- $pos = add1 $j -}}
{{- else -}}
{{- $pairs := ternary ($m.claims | default list) ($m.attributes | default list) (eq $m.type "oidc-advanced-group-idp-mapper") -}}
{{- if ne (len $pairs) 1 -}}
{{- $problem = "pairs" -}}{{- $pos = add1 $j -}}
{{- else -}}
{{- if eq (toString $m.regex) "true" -}}
{{- $problem = "regex" -}}{{- $pos = add1 $j -}}
{{- else -}}
{{- $pair := first $pairs -}}
{{- $sync := $m.syncMode | default "" -}}
{{- range $k := untilStep 1 (len $segs) 1 -}}
{{- if not $problem -}}
{{- $a := printf "/%s" (join "/" (slice $segs 0 $k)) -}}
{{- if not (hasKey $anc $a) -}}
{{- $_ := set $anc $a (dict "type" $m.type "key" $pair.key "sync" $sync "src" $m.name "values" (list)) -}}
{{- $order = append $order $a -}}
{{- end -}}
{{- $e := get $anc $a -}}
{{- if or (ne $e.type $m.type) (ne $e.key $pair.key) (ne $e.sync $sync) -}}
{{- $problem = "share" -}}{{- $pos = add1 $j -}}
{{- else -}}
{{- $_ := set $e "values" (append $e.values $pair.value) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $out := list -}}
{{- range $a := ($order | sortAlpha) -}}
{{- if not $problem -}}
{{- $e := get $anc $a -}}
{{- $name := printf "ancestor-%s" (include "groupName" $a) -}}
{{- range $dj, $m := ($p.mappers | default list) -}}
{{- if not $problem -}}
{{- if eq $m.name $name -}}
{{- $problem = "named" -}}{{- $pos = add1 $dj -}}
{{- else if and $m.group (eq (include "kr.idpGroupPath" $m.group) $a) -}}
{{- $problem = "targets" -}}{{- $pos = add1 $dj -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not $problem -}}
{{- $vals := list -}}
{{- range ($e.values | uniq | sortAlpha) -}}{{- $vals = append $vals (regexQuoteMeta .) -}}{{- end -}}
{{- $gen := dict "name" $name "type" $e.type "group" $a "regex" true -}}
{{- if $e.sync -}}{{- $_ := set $gen "syncMode" $e.sync -}}{{- end -}}
{{- $pair := list (dict "key" $e.key "value" (printf "^(%s)$" (join "|" $vals))) -}}
{{- $_ := set $gen (ternary "claims" "attributes" (eq $e.type "oidc-advanced-group-idp-mapper")) $pair -}}
{{- $out = append $out $gen -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $problem -}}
{{- dict "problem" $problem "mapper" $pos | toJson -}}
{{- else -}}
{{- toJson $out -}}
{{- end -}}
{{- end -}}

{{- /* identityProviders[]: every precondition fails the render, naming the key. Nothing runs for an empty list. */ -}}
{{- define "kr.checkIdentityProviders" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $declared := dict -}}
{{- range $v.groups -}}{{- $_ := set $declared .name true -}}{{- end -}}
{{- $seen := dict -}}
{{- $ip := 0 -}}
{{- range $i, $p := $v.identityProviders -}}
{{- $ip = add1 $ip -}}
{{- if not $p.alias -}}
{{- fail (printf "identityProviders, entry number %d: alias is required" $ip) -}}
{{- end -}}
{{- if or (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $p.alias)) (gt (len $p.alias) 63) -}}
{{- fail (printf "identityProviders, entry number %d: alias is not DNS-safe: lowercase letters, digits and '-', starting and ending with a letter or digit, at most 63 characters" $ip) -}}
{{- end -}}
{{- if hasKey $seen $p.alias -}}
{{- fail (printf "identityProviders, entry number %d: the alias is declared twice (an alias is the provider's identity in the realm; remove the duplicate)" $ip) -}}
{{- end -}}
{{- $_ := set $seen $p.alias true -}}
{{- if not (has ($p.providerId | default "") (list "oidc" "saml")) -}}
{{- fail (printf "identityProviders, entry number %d: providerId is not supported: use oidc or saml" $ip) -}}
{{- end -}}
{{- if and $p.oidc (ne $p.providerId "oidc") -}}
{{- fail (printf "identityProviders, entry number %d: oidc is set but providerId is saml: oidc settings belong to an oidc provider" $ip) -}}
{{- end -}}
{{- if and $p.saml (ne $p.providerId "saml") -}}
{{- fail (printf "identityProviders, entry number %d: saml is set but providerId is oidc: saml settings belong to a saml provider" $ip) -}}
{{- end -}}
{{- if and $p.clientSecretRef (ne $p.providerId "oidc") -}}
{{- fail (printf "identityProviders, entry number %d: clientSecretRef is set on a saml provider: only an oidc provider has a client secret" $ip) -}}
{{- end -}}
{{- if $p.clientSecretRef -}}
{{- if or (not $p.clientSecretRef.name) (not $p.clientSecretRef.key) -}}
{{- fail (printf "identityProviders, entry number %d: clientSecretRef needs both name and key" $ip) -}}
{{- end -}}
{{- end -}}
{{- range $k, $_ := ($p.config | default dict) -}}
{{- if eq (lower $k) "clientsecret" -}}
{{- fail (printf "identityProviders, entry number %d: config holds a key clientSecret (in any letter case): a client secret is never a value. Reference a Secret with clientSecretRef (name and key)" $ip) -}}
{{- end -}}
{{- end -}}
{{- $seenM := dict -}}
{{- $mj := 0 -}}
{{- range $j, $m := $p.mappers -}}
{{- $mj = add1 $mj -}}
{{- if not $m.name -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: name is required" $ip $mj) -}}
{{- end -}}
{{- if not $m.type -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: type is required (the mapper id Keycloak registers, e.g. oidc-advanced-group-idp-mapper)" $ip $mj) -}}
{{- end -}}
{{- if hasKey $seenM $m.name -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: the name is declared twice (a mapper name is unique within its provider)" $ip $mj) -}}
{{- end -}}
{{- $_ := set $seenM $m.name true -}}
{{- if and $m.claims (ne $p.providerId "oidc") -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: claims is for an oidc provider; a saml provider's mapper selects by attributes" $ip $mj) -}}
{{- end -}}
{{- if and $m.attributes (ne $p.providerId "saml") -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: attributes is for a saml provider; an oidc provider's mapper selects by claims" $ip $mj) -}}
{{- end -}}
{{- if $m.group -}}
{{- $top := $m.group -}}
{{- if hasPrefix "/" $m.group -}}
{{- $segs := splitList "/" (trimPrefix "/" $m.group) -}}
{{- if has "" $segs -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: group is not a valid group path (empty segment)" $ip $mj) -}}
{{- end -}}
{{- $top = first $segs -}}
{{- end -}}
{{- if not (hasKey $declared $top) -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: group is not declared in groups[]; a mapper into an undeclared group would send every sign-in to a group that does not exist. Add it to groups[], or name a full path under a declared group" $ip $mj) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $anc := include "kr.idpAncestors" (dict "p" $p) | trim -}}
{{- if hasPrefix "{" $anc -}}
{{- $res := $anc | fromJson -}}
{{- $pm := 0 -}}
{{- range $p.mappers -}}
{{- $pm = add1 $pm -}}
{{- if eq $pm (int $res.mapper) -}}
{{- if eq $res.problem "type" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: includeAncestors is only for type oidc-advanced-group-idp-mapper or saml-advanced-group-idp-mapper: only an advanced group mapper selects on a claim or attribute value that an ancestor mapper can union" $ip $pm) -}}
{{- else if eq $res.problem "depth" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: includeAncestors needs a mapper whose group is a full path of depth 2 or more (e.g. /tenants/test); a shorter group has no ancestor" $ip $pm) -}}
{{- else if eq $res.problem "pairs" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: includeAncestors needs exactly one %s pair: the ancestor's regex is the union of ONE source value per mapper" $ip $pm (ternary "claims" "attributes" (eq .type "oidc-advanced-group-idp-mapper"))) -}}
{{- else if eq $res.problem "regex" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: includeAncestors needs regex not true: the source value must be a literal, since the ancestor's regex quotes it" $ip $pm) -}}
{{- else if eq $res.problem "share" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: includeAncestors: this mapper and an earlier one share an ancestor but differ in type, claim/attribute key or syncMode; an ancestor is one mapper, so its sources must agree" $ip $pm) -}}
{{- else if eq $res.problem "named" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: a generated ancestor mapper (includeAncestors) is named like this declared mapper, which already uses the name; rename the declared mapper" $ip $pm) -}}
{{- else if eq $res.problem "targets" -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d targets a group that includeAncestors already manages. Mappers on the same group OR together, so this would be a second path into it that the generated mapper does not show. Add the value as an includeAncestors mapper into a subgroup of it instead" $ip $pm) -}}
{{- else -}}
{{- fail (printf "identityProviders, entry number %d, mappers entry number %d: includeAncestors breaks a rule of this chart" $ip $pm) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- fail (printf "identityProviders, entry number %d: includeAncestors breaks a rule of this chart (no mapper of the provider matches the one the check named)" $ip) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* groupsClosedToIdentityProviders: no mapper of identityProviders[].mappers may lead into a listed group or a group below it,
whether it names the group in `group` or in config.group (any mapper type). Whole path parts are compared: /admins holds /admins/x,
not /administrators. The mappers that includeAncestors generates need no look of their own: an ancestor at or below a listed group
means its source mapper is below it too. A listed group must be declared in groups[], so that a typing mistake protects nothing silently. */ -}}
{{- define "kr.checkClosedGroups" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $listed := $v.groupsClosedToIdentityProviders | default list -}}
{{- if $listed -}}
{{- $declared := dict -}}
{{- $queue := list -}}
{{- range $v.groups -}}{{- $queue = append $queue (dict "g" . "at" "") -}}{{- end -}}
{{- range $depth := until 8 -}}
{{- $next := list -}}
{{- range $queue -}}
{{- $path := printf "%s/%s" .at .g.name -}}
{{- $_ := set $declared $path true -}}
{{- $at := $path -}}
{{- range .g.children -}}{{- $next = append $next (dict "g" . "at" $at) -}}{{- end -}}
{{- end -}}
{{- $queue = $next -}}
{{- end -}}
{{- $closed := list -}}
{{- range $i, $name := $listed -}}
{{- $path := include "kr.idpGroupPath" $name -}}
{{- if not (hasKey $declared $path) -}}
{{- fail (printf "groupsClosedToIdentityProviders, entry number %d: %s is not declared in groups[], so listing it would protect nothing. Write a groups[] name or the full path of a declared subgroup" (add1 $i) $name) -}}
{{- end -}}
{{- $closed = append $closed $path -}}
{{- end -}}
{{- range $p := $v.identityProviders -}}
{{- range $m := $p.mappers -}}
{{- range $group := list ($m.group | default "") (dig "group" "" ($m.config | default dict) | toString) -}}
{{- if $group -}}
{{- $target := printf "/%s/" (join "/" (without (splitList "/" $group) "")) -}}
{{- range $c := $closed -}}
{{- if hasPrefix (printf "%s/" $c) $target -}}
{{- fail (printf "identityProviders: provider %s, mapper %s leads into the group %s, and groupsClosedToIdentityProviders lists %s: no mapper of an identity provider may lead into a listed group or below it" $p.alias $m.name $group $c) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
The realm's password policy and brute-force fields, as the YAML of a dict of KeycloakRealm spec keys. Empty (so the render is
byte-identical to a chart without these values) while nothing is set. Renders Keycloak's policy expression from the structured
realm.passwordPolicy, in a fixed order, and fails the render for a combination that would silently do nothing.
*/ -}}
{{- define "kr.realmSecurity" -}}
{{- $r := (include "kr.values" . | fromYaml).realm -}}
{{- $pp := $r.passwordPolicy | default dict -}}
{{- $bf := $r.bruteForce | default dict -}}
{{- /* realm.bruteForce.preset: a named set of values that the explicit keys override. An explicit enabled: false wins and the preset then contributes nothing. */ -}}
{{- $preset := toString ($bf.preset | default "") -}}
{{- if $preset -}}
{{- $presets := dict "standard" (dict "enabled" true "failureFactor" 10 "waitIncrementSeconds" 300 "maxFailureWaitSeconds" 900 "permanentLockout" false) -}}
{{- if not (hasKey $presets $preset) -}}{{- fail "realm.bruteForce.preset is not a known preset (known: standard)" -}}{{- end -}}
{{- $merged := dict -}}
{{- if not (eq (toString (get $bf "enabled")) "false") -}}
{{- range $k, $v := (get $presets $preset) -}}{{- $_ := set $merged $k $v -}}{{- end -}}
{{- end -}}
{{- range $k, $v := $bf -}}
{{- if and (ne $k "preset") (not (kindIs "invalid" $v)) (ne (toString $v) "0") -}}{{- $_ := set $merged $k $v -}}{{- end -}}
{{- end -}}
{{- if hasKey $bf "enabled" -}}{{- if not (kindIs "invalid" $bf.enabled) -}}{{- $_ := set $merged "enabled" $bf.enabled -}}{{- end -}}{{- end -}}
{{- $bf = $merged -}}
{{- end -}}
{{- $out := dict -}}
{{- $parts := list -}}
{{- $names := dict "minLength" "length" "upperCase" "upperCase" "lowerCase" "lowerCase" "digits" "digits" "specialChars" "specialChars" -}}
{{- range $k := list "minLength" "upperCase" "lowerCase" "digits" "specialChars" -}}
{{- $n := int (index $pp $k | default 0) -}}
{{- if gt $n 0 -}}{{- $parts = append $parts (printf "%s(%d)" (index $names $k) $n) -}}{{- end -}}
{{- end -}}
{{- if $pp.notUsername -}}{{- $parts = append $parts "notUsername" -}}{{- end -}}
{{- if $pp.notEmail -}}{{- $parts = append $parts "notEmail" -}}{{- end -}}
{{- if gt (int ($pp.history | default 0)) 0 -}}{{- $parts = append $parts (printf "passwordHistory(%d)" (int $pp.history)) -}}{{- end -}}
{{- if gt (int ($pp.expireDays | default 0)) 0 -}}{{- $parts = append $parts (printf "forceExpiredPasswordChange(%d)" (int $pp.expireDays)) -}}{{- end -}}
{{- range ($pp.extra | default list) -}}
{{- if not (trim (toString .)) -}}{{- fail "realm.passwordPolicy.extra: an entry is blank" -}}{{- end -}}
{{- $parts = append $parts (trim (toString .)) -}}
{{- end -}}
{{- if $parts -}}{{- $_ := set $out "passwordPolicy" (join " and " $parts) -}}{{- end -}}
{{- $enabled := get $bf "enabled" -}}
{{- $details := dict -}}
{{- range $k := list "failureFactor" "waitIncrementSeconds" "maxFailureWaitSeconds" "minimumQuickLoginWaitSeconds" "quickLoginCheckMilliSeconds" "maxDeltaTimeSeconds" "maxTemporaryLockouts" -}}
{{- if gt (int64 (index $bf $k | default 0)) 0 -}}{{- $_ := set $details $k (int64 (index $bf $k)) -}}{{- end -}}
{{- end -}}
{{- if hasKey $bf "permanentLockout" -}}{{- if not (kindIs "invalid" $bf.permanentLockout) -}}{{- $_ := set $details "permanentLockout" $bf.permanentLockout -}}{{- end -}}{{- end -}}
{{- if and $details (not (eq (toString $enabled) "true")) -}}
{{- range $detailKey := list "failureFactor" "maxDeltaTimeSeconds" "maxFailureWaitSeconds" "maxTemporaryLockouts" "minimumQuickLoginWaitSeconds" "permanentLockout" "quickLoginCheckMilliSeconds" "waitIncrementSeconds" -}}
{{- if hasKey $details $detailKey -}}
{{- fail (printf "realm.bruteForce.%s is set but realm.bruteForce.enabled is not true: the detail would be ignored or would apply to a realm whose protection is not declared. Set enabled: true, or remove it" $detailKey) -}}
{{- end -}}
{{- end -}}
{{- fail "realm.bruteForce has a detail key set but realm.bruteForce.enabled is not true: the detail would be ignored or would apply to a realm whose protection is not declared. Set enabled: true, or remove the detail" -}}
{{- end -}}
{{- $ss := $r.sessions | default dict -}}
{{- $idle := int64 ($ss.ssoSessionIdleTimeout | default 0) -}}
{{- $max := int64 ($ss.ssoSessionMaxLifespan | default 0) -}}
{{- if and (gt $idle 0) (gt $max 0) (gt $idle $max) -}}
{{- fail "realm.sessions.ssoSessionIdleTimeout is greater than realm.sessions.ssoSessionMaxLifespan: a session can never idle longer than it may live, so the idle timeout would never apply. Lower the idle timeout or raise the maximum lifespan" -}}
{{- end -}}
{{- if gt $idle 0 -}}{{- $_ := set $out "ssoSessionIdleTimeout" $idle -}}{{- end -}}
{{- if gt $max 0 -}}{{- $_ := set $out "ssoSessionMaxLifespan" $max -}}{{- end -}}
{{- $atl := int64 ($ss.accessTokenLifespan | default 0) -}}
{{- if gt $atl 0 -}}{{- $_ := set $out "accessTokenLifespan" $atl -}}{{- end -}}
{{- if not (kindIs "invalid" $enabled) -}}{{- $_ := set $out "bruteForceProtected" $enabled -}}{{- end -}}
{{- range $k, $x := $details -}}{{- $_ := set $out $k $x -}}{{- end -}}
{{- if $out -}}
{{- $gone := include "kr.realmFieldsMissing" (dict "crd" (lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" (printf "keycloakrealms.%s" (include "kr.values" . | fromYaml).resourceGroup)) "keys" (keys $out | sortAlpha)) | trim | default "[]" | fromJsonArray -}}
{{- range $goneKey := list "accessTokenLifespan" "bruteForceProtected" "failureFactor" "maxDeltaTimeSeconds" "maxFailureWaitSeconds" "maxTemporaryLockouts" "minimumQuickLoginWaitSeconds" "passwordPolicy" "permanentLockout" "quickLoginCheckMilliSeconds" "ssoSessionIdleTimeout" "ssoSessionMaxLifespan" "waitIncrementSeconds" -}}
{{- if has $goneKey $gone -}}
{{- fail (printf "the KeycloakRealm CRD installed in this cluster does not declare spec.%s, which realm.passwordPolicy / realm.bruteForce / realm.sessions renders: it would prune it silently and the value would never reach Keycloak. Fix: upgrade keycloak-config-kog to a release whose KeycloakRealm declares them (the passwordPolicy and brute-force fields arrive with krateo-blueprints/keycloak-provider-kog#144), or unset those values" $goneKey) -}}
{{- end -}}
{{- end -}}
{{- if $gone -}}
{{- fail "the KeycloakRealm CRD installed in this cluster does not declare a spec key that realm.passwordPolicy / realm.bruteForce / realm.sessions renders: it would prune it silently and the value would never reach Keycloak. Fix: upgrade keycloak-config-kog to a release whose KeycloakRealm declares them (the passwordPolicy and brute-force fields arrive with krateo-blueprints/keycloak-provider-kog#144), or unset those values" -}}
{{- end -}}
{{- toYaml $out -}}
{{- end -}}
{{- end -}}

{{- /*
Renders the list of the keys it does not declare, as JSON (the caller then fails with its own sentence), when the installed KeycloakRealm CRD (ctx.crd, the result of `lookup`) does not declare a key the chart is about to render:
the CRD prunes an undeclared field silently, so the policy would never reach Keycloak while the resource stays Ready. An empty crd
(helm template, or the KOG not installed yet) cannot be checked and passes; the apply then fails on the missing kind.
*/ -}}
{{- define "kr.realmFieldsMissing" -}}
{{- if .crd -}}
{{- range $ver := (dig "spec" "versions" list .crd) -}}
{{- if eq $ver.name "v1" -}}
{{- $props := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" dict $ver -}}
{{- $missing := list -}}
{{- range $k := $.keys -}}{{- if not (hasKey $props $k) -}}{{- $missing = append $missing $k -}}{{- end -}}{{- end -}}
{{- if $missing -}}
{{- toJson $missing -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /*
Fails the render when the installed KeycloakAuthenticationExecution CRD (ctx.crd, the result of `lookup`) does not declare the status field
configValues. A keycloak-config-kog without it compares only that an authenticator config is attached, never its values, so a changed value
(resetCredentials.forceLogin true -> false, the only case that needs it) would never reach Keycloak while the resource stays Ready. An empty crd (helm template, or the KOG not
installed yet) cannot be checked and passes; the apply then fails on the missing kind.
*/ -}}
{{- define "kr.requireExecutionConfigValues" -}}
{{- if .crd -}}
{{- range $ver := (dig "spec" "versions" list .crd) -}}
{{- if eq $ver.name "v1" -}}
{{- if not (hasKey (dig "schema" "openAPIV3Schema" "properties" "status" "properties" dict $ver) "configValues") -}}
{{- fail "resetCredentials.forceLogin: false needs a keycloak-config-kog whose KeycloakAuthenticationExecution compares authenticator config values (status.configValues; krateo-blueprints/keycloak-provider-kog#158): the installed CRD does not declare it, so changing force-login back after it was set to true would never be written to Keycloak. Upgrade keycloak-config-kog, or use true or leave resetCredentials.forceLogin unset" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The groups authn admits at sign-in, as a JSON list: `explicit` (oidcConfig.allowedGroups, or a public client's own list) or,
when that is empty, every name in groups[]. authn matches them against the groups claim verbatim: under groupsFullPath a name
becomes "/name" (an entry that already starts with "/" is a full path and stays as is), and under groupsFullPathTransition
(the dual window of a flip) each group is admitted in BOTH forms it can appear in while the mappers are being reconciled,
bare name first. A bare name or a top-level path ("/admins") had a bare form: render "admins" and "/admins". A nested path
("/org-a/dev") never had one: path only. One helper for the portal's OIDCConfig and the public clients', so they cannot drift.
Args: v (the effective values), explicit (a list, possibly empty). */ -}}
{{- define "kr.allowedGroups" -}}
{{- $v := .v -}}
{{- $groups := .explicit | default list -}}
{{- if not $groups -}}{{- range $v.groups -}}{{- $groups = append $groups .name -}}{{- end -}}{{- end -}}
{{- if eq (toString $v.groupsFullPath) "true" -}}
{{- $both := eq (toString $v.groupsFullPathTransition) "true" -}}
{{- $paths := list -}}
{{- range $groups -}}
{{- $path := ternary . (printf "/%s" .) (hasPrefix "/" .) -}}
{{- if and $both (not (contains "/" (trimPrefix "/" $path))) -}}{{- $paths = append $paths (trimPrefix "/" $path) -}}{{- end -}}
{{- $paths = append $paths $path -}}
{{- end -}}
{{- $groups = $paths | uniq -}}
{{- end -}}
{{- toJson $groups -}}
{{- end -}}

{{- /* The `groups` protocol mapper every sign-in client of this chart carries (the portal and publicClients[]), as one list
item at column 0: the group membership in the shape groupsFullPath sets, in the ID token, the access token and userinfo.
Args: v (the effective values), claim (the claim name). */ -}}
{{- define "kr.groupsMapper" -}}
- name: groups
  protocol: openid-connect
  protocolMapper: oidc-group-membership-mapper
  consentRequired: false
  config:
    full.path: {{ ternary "true" "false" (eq (toString .v.groupsFullPath) "true") | quote }}
    claim.name: {{ .claim | quote }}
    id.token.claim: "true"
    access.token.claim: "true"
    userinfo.token.claim: "true"
{{- end -}}

{{- /* The amr mapper of a client (switch secondFactor.amr.enabled): writes the reference values of the steps a person passed into the
`amr` claim of the ID token and the access token (and the token introspection). Rendered on the clients the chart owns and renders an
OIDCConfig for, next to the groups mapper; not on a built-in client scope. */ -}}
{{- define "kr.amrMapper" -}}
- name: amr
  protocol: openid-connect
  protocolMapper: oidc-amr-mapper
  consentRequired: false
  config:
    id.token.claim: "true"
    access.token.claim: "true"
    introspection.token.claim: "true"
{{- end -}}

{{- /* The spec of a public sign-in client, from `realm:` on, at column 0: a public client (no secret), authorization code with
PKCE S256 only (no implicit, direct access grant or service account; device and CIBA are set off, token exchange stays at Keycloak's default,
off), the `groups` mapper, and no client scopes or mappers of its own beyond that, so it gets the realm's default scopes (acr,
profile, email, ...) exactly as the portal client does. The portal client (client.yaml) and publicClients[] both render through
this helper, which is what keeps the two from drifting.
Args: v, clientId, name, redirectUris, webOrigins (optional), noWebOrigins (optional; when the key is present and webOrigins is empty, `webOrigins: []` is rendered, because Keycloak otherwise derives the origins from redirectUris when it creates a client), rootUrl (optional), postLogout (optional; the attribute is rendered
when the key is present), claim (the groups claim name), amr (bool: also the amr mapper). */ -}}
{{- define "kr.signInClientSpec" -}}
realm: {{ .v.realm.name | quote }}
clientId: {{ .clientId | quote }}
name: {{ .name | quote }}
enabled: true
protocol: openid-connect
publicClient: true
standardFlowEnabled: true
implicitFlowEnabled: false
directAccessGrantsEnabled: false
serviceAccountsEnabled: false
{{- with .rootUrl }}
rootUrl: {{ . | quote }}
{{- end }}
{{- with .baseUrl }}
baseUrl: {{ . | quote }}
{{- end }}
redirectUris: {{ toJson .redirectUris }}
{{- if .webOrigins }}
webOrigins: {{ toJson .webOrigins }}
{{- else if hasKey . "noWebOrigins" }}
webOrigins: []
{{- end }}
attributes:
  pkce.code.challenge.method: S256
  {{- include "kr.noDeviceNoCiba" . | nindent 2 }}
  {{- if hasKey . "postLogout" }}
  post.logout.redirect.uris: {{ .postLogout | quote }}
  {{- end }}
protocolMappers:
  {{- include "kr.groupsMapper" (dict "v" .v "claim" .claim) | nindent 2 }}
  {{- if .amr }}
  {{- include "kr.amrMapper" . | nindent 2 }}
  {{- end }}
{{- end -}}

{{- /* The OAuth 2.0 device grant and CIBA off, on every client this chart makes. Include it inside a client's `attributes`, once. */ -}}
{{- define "kr.noDeviceNoCiba" -}}
oauth2.device.authorization.grant.enabled: "false"
oidc.ciba.grant.enabled: "false"
{{- end -}}

{{- /* The KeycloakClient object name of a client of this chart. */ -}}
{{- define "kr.clientObjName" -}}
{{- printf "%s-%s" (include "kr.objName" .realm) (include "kr.objName" .clientId) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- /* publicClients[]: every precondition fails the render, naming the entry and the key. Args: v, ids (the clientIds of the
chart's other clients, as a dict; this adds the entries'). */ -}}
{{- define "kr.checkPublicClients" -}}
{{- $v := .v -}}
{{- $ids := .ids -}}
{{- $objs := dict -}}
{{- range $id, $unused := $ids -}}{{- $_ := set $objs (include "kr.clientObjName" (dict "realm" $v.realm.name "clientId" $id)) $id -}}{{- end -}}
{{- $cfgNames := dict -}}
{{- if $v.oidcConfig.name -}}{{- $_ := set $cfgNames $v.oidcConfig.name "oidcConfig.name" -}}{{- end -}}
{{- $pcn := 0 -}}
{{- range $c := $v.publicClients -}}
{{- $pcn = add1 $pcn -}}
{{- if not $c.clientId -}}
{{- fail (printf "publicClients, entry number %d: clientId is required" $pcn) -}}
{{- end -}}
{{- if hasKey $ids $c.clientId -}}
{{- fail (printf "publicClients, entry number %d: clientId is already used by another client of this chart (parentClient, clients[], identityLifecycle, ideClient, hermesClient, emailActionsClient or another publicClients entry)" $pcn) -}}
{{- end -}}
{{- $obj := include "kr.clientObjName" (dict "realm" $v.realm.name "clientId" $c.clientId) -}}
{{- if hasKey $objs $obj -}}
{{- fail (printf "publicClients, entry number %d: clientId renders the KeycloakClient object name that another client already has (Kubernetes object names fold case, `_` and spaces); choose a clientId that differs by more than that" $pcn) -}}
{{- end -}}
{{- $_ := set $ids $c.clientId true -}}
{{- $_ := set $objs $obj $c.clientId -}}
{{- if not $c.redirectUris -}}
{{- fail (printf "publicClients, entry number %d: redirectUris is required: the native app's exact redirect URIs (e.g. http://127.0.0.1:8250/callback)" $pcn) -}}
{{- end -}}
{{- $seenUri := dict -}}
{{- $pur := 0 -}}
{{- range $c.redirectUris -}}
{{- $pur = add1 $pur -}}
{{- if or (not .) (regexMatch "\\s" .) -}}
{{- fail (printf "publicClients, entry number %d, redirectUris entry number %d: it is empty or holds whitespace" $pcn $pur) -}}
{{- end -}}
{{- if contains "*" . -}}
{{- fail (printf "publicClients, entry number %d, redirectUris entry number %d: it holds a wildcard. A public client has no secret, so a redirect URI is the only thing that keeps an authorization code from another page: list each exact URI. A loopback URI such as http://127.0.0.1:8250/callback needs no wildcard for its port (Keycloak matches the port of a 127.0.0.1 redirect loosely, RFC 8252 section 7.3)" $pcn $pur) -}}
{{- end -}}
{{- if hasKey $seenUri . -}}
{{- fail (printf "publicClients, entry number %d, redirectUris entry number %d: it is listed twice" $pcn $pur) -}}
{{- end -}}
{{- $_ := set $seenUri . true -}}
{{- end -}}
{{- $pwo := 0 -}}
{{- range $c.webOrigins -}}
{{- $pwo = add1 $pwo -}}
{{- if contains "*" . -}}
{{- fail (printf "publicClients, entry number %d, webOrigins entry number %d: it holds a wildcard; list each exact origin (or leave webOrigins empty, the default)" $pcn $pwo) -}}
{{- end -}}
{{- end -}}
{{- if and $c.stepUp (not $v.stepUpLadder.enabled) -}}
{{- fail (printf "publicClients, entry number %d: stepUp needs stepUpLadder.enabled: the step-up browser flow it binds the client to is rendered only then" $pcn) -}}
{{- end -}}
{{- $o := $c.oidcConfig | default dict -}}
{{- if $o.enabled -}}
{{- if not $o.name -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.name is required when oidcConfig.enabled (the authn OIDCConfig object name; it must differ from oidcConfig.name)" $pcn) -}}
{{- end -}}
{{- if hasKey $cfgNames $o.name -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.name is already used by oidcConfig.name or by another publicClients entry: every OIDCConfig of this chart needs its own name" $pcn) -}}
{{- end -}}
{{- $_ := set $cfgNames $o.name (printf "another publicClients entry") -}}
{{- /* `listed: false` (the default) is what keeps the entry's OIDCConfig out of authn's GET /strategies, i.e. off the portal's sign-in buttons. An
OIDCConfig CRD older than authn-crds 0.63.0 has no `listed` field, so the API server would PRUNE it silently and authn (whose absent-`listed` default is
"listed") would advertise a CLI client as a sign-in button. So where the cluster's CRD is readable and its served v1alpha1 schema lacks `listed`, the render
fails. `lookup` returns nothing for `helm template` and `--dry-run=client` (no cluster), where nothing is applied, so the check skips there; every real
install or upgrade renders against the cluster and is checked. This is the same CRD `lookup` pattern kr.realmFieldsMissing already uses (keycloakrealms), which runs
in every render that sets passwordPolicy without error. */ -}}
{{- if not (eq (toString $o.listed) "true") -}}
{{- $crd := lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "oidcconfigs.oidc.authn.krateo.io" -}}
{{- if $crd -}}
{{- range $ver := $crd.spec.versions -}}
{{- if and $ver.served (eq $ver.name "v1alpha1") -}}
{{- $props := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" (dict) $ver -}}
{{- if not (hasKey $props "listed") -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.listed: the cluster's OIDCConfig CRD (oidcconfigs.oidc.authn.krateo.io) has no `listed` field, so the API server would prune listed: false and authn would advertise the client as a sign-in button. Install authn-crds >= 0.63.0 first, or remove this entry's oidcConfig" $pcn) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not $v.oidcConfig.keycloakUrl -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.enabled needs oidcConfig.keycloakUrl: its issuer is the portal OIDCConfig's, <keycloakUrl>/realms/<realm.name>" $pcn) -}}
{{- end -}}
{{- if not $o.redirectURI -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.redirectURI is required when oidcConfig.enabled: one of the client's redirectUris" $pcn) -}}
{{- end -}}
{{- if not (has $o.redirectURI $c.redirectUris) -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.redirectURI is not one of the client's redirectUris: Keycloak would refuse the sign-in" $pcn) -}}
{{- end -}}
{{- $pag := 0 -}}
{{- range $o.allowedGroups -}}
{{- $pag = add1 $pag -}}
{{- $bare := trimPrefix "/" (toString .) -}}
{{- if or (hasPrefix "system:" $bare) (hasPrefix "krateo:" $bare) -}}
{{- fail (printf "publicClients, entry number %d, oidcConfig.allowedGroups entry number %d: after one leading \"/\" it starts with \"system:\" (reserved for Kubernetes) or \"krateo:\" (reserved for authn). Remove it" $pcn $pag) -}}
{{- end -}}
{{- end -}}
{{- with $o.stepUp -}}
{{- $psProblem := include "kr.stepUpProblem" (dict "v" $v "stepUp" .) | trim -}}
{{- if eq $psProblem "acrValues" -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp.acrValues is required and needs at least one value (remove oidcConfig.stepUp to leave step-up off)" $pcn) -}}
{{- else if eq $psProblem "maxAge" -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp.maxAge must be greater than zero (authn refuses a step-up config with maxAge <= 0)" $pcn) -}}
{{- else if eq $psProblem "ttl" -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp.ttl is under 10m: authn's MinStepUpTTL is 10m (the Kubernetes CSR API's minimum) and it refuses a shorter ttl, so no step-up would be advertised. Use 10m or more" $pcn) -}}
{{- else if eq $psProblem "notjson" -}}
{{- fail "realm.attributes[\"acr.loa.map\"] is not a JSON object" -}}
{{- else if eq $psProblem "notkey" -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp.acrValues: an acr value is not a key of realm.attributes[\"acr.loa.map\"]; Keycloak would never issue that acr. Add it to the map or remove it from acrValues" $pcn) -}}
{{- else if $psProblem -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp breaks a rule of this chart (its acrValues, maxAge or ttl)" $pcn) -}}
{{- end -}}
{{- if $v.stepUpLadder.enabled -}}
{{- if not $c.stepUp -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp needs stepUp: true while stepUpLadder.enabled, or the client is not bound to the ladder and Keycloak would never ask the second factor it advertises" $pcn) -}}
{{- end -}}
{{- $l2 := include "kr.stepUpLevel2Problem" (dict "v" $v "acrValues" .acrValues) | trim -}}
{{- if eq $l2 "level2" -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp.acrValues: an acr value must map to level 2 in realm.attributes[\"acr.loa.map\"] when stepUpLadder.enabled: the ladder asks for the OTP only at level 2, so a step-up for any other acr would be satisfied by the password" $pcn) -}}
{{- else if $l2 -}}
{{- fail (printf "publicClients, entry number %d: oidcConfig.stepUp.acrValues breaks a rule of this chart" $pcn) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* groups[].children: every precondition fails the render, naming the key path. Nothing runs when no group declares children.
A subgroup is identified by its full path, which a name containing "/" would make ambiguous, and two siblings of one name are one
Keycloak group (Keycloak answers 409), so both are refused here instead of at the first reconcile. The KeycloakSubGroup kind is served
by keycloak-config-kog >= 0.27.0; the chart's own floor stays 0.26.0 (an annotation cannot be conditional), so this check is what
refuses an older KOG. */ -}}
{{- define "kr.checkGroupChildren" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $any := false -}}
{{- range $v.groups -}}{{- if .children -}}{{- $any = true -}}{{- end -}}{{- end -}}
{{- if $any -}}
{{- $sgApi := printf "%s/v1alpha1/KeycloakSubGroupConfiguration" $v.resourceGroup -}}
{{- if not ($.Capabilities.APIVersions.Has $sgApi) -}}
{{- fail "groups[].children needs the kind KeycloakSubGroupConfiguration (version v1alpha1, in the API group set by resourceGroup), which this cluster does not serve: install keycloak-config-kog >= 0.27.0 first. For an offline render (helm template) pass --api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakSubGroupConfiguration (with another resourceGroup, use that group in place of keycloak.ogen.krateo.io)" -}}
{{- end -}}
{{- $gc := 0 -}}
{{- range $i, $g := $v.groups -}}
{{- $gc = add1 $gc -}}
{{- if and $g.children (contains "/" $g.name) -}}
{{- fail (printf "groups, entry number %d: name contains \"/\" and has children: a subgroup's parent is addressed by the full path, so the name of a group that has children must not contain \"/\"" $gc) -}}
{{- end -}}
{{- if $g.children -}}
{{- $cp := include "kr.checkGroupChildrenOf" (dict "path" (printf "/%s" $g.name) "children" $g.children) | trim -}}
{{- if eq $cp "name" -}}
{{- fail (printf "groups, entry number %d: one of its subgroups (children, at any depth) has no name: name is required" $gc) -}}
{{- else if eq $cp "slash" -}}
{{- fail (printf "groups, entry number %d: the name of one of its subgroups (children, at any depth) contains \"/\": a name is one path segment (nest it under children to make a deeper subgroup)" $gc) -}}
{{- else if eq $cp "dots" -}}
{{- fail (printf "groups, entry number %d: the name of one of its subgroups (children, at any depth) is not allowed (a path segment can't be \".\" or \"..\")" $gc) -}}
{{- else if eq $cp "long" -}}
{{- fail (printf "groups, entry number %d: the name of one of its subgroups (children, at any depth) is longer than 255 characters" $gc) -}}
{{- else if eq $cp "twice" -}}
{{- fail (printf "groups, entry number %d: a name of its subgroups (children, at any depth) is declared twice under the same parent (sibling names are unique; remove the duplicate)" $gc) -}}
{{- else if eq $cp "path" -}}
{{- fail (printf "groups, entry number %d: a subgroup (children, at any depth) has a parent path longer than 1024 characters" $gc) -}}
{{- else if $cp -}}
{{- fail (printf "groups, entry number %d: one of its subgroups (children, at any depth) breaks a rule of this chart" $gc) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* Input: dict path (the parent's full path), children. Recursive. Renders the word of the first rule broken (name, slash, dots, long,
twice, path), in the order the rules were checked, or nothing; kr.checkGroupChildren fails with a sentence naming the group at the top. */ -}}
{{- define "kr.checkGroupChildrenOf" -}}
{{- $seen := dict -}}
{{- $problem := "" -}}
{{- range $i, $c := .children -}}
{{- if not $problem -}}
{{- if not $c.name -}}
{{- $problem = "name" -}}
{{- else if contains "/" $c.name -}}
{{- $problem = "slash" -}}
{{- else if or (eq $c.name ".") (eq $c.name "..") -}}
{{- $problem = "dots" -}}
{{- else if gt (len $c.name) 255 -}}
{{- $problem = "long" -}}
{{- else if hasKey $seen $c.name -}}
{{- $problem = "twice" -}}
{{- else -}}
{{- $_ := set $seen $c.name true -}}
{{- $full := printf "%s/%s" $.path $c.name -}}
{{- if gt (len $.path) 1024 -}}
{{- $problem = "path" -}}
{{- else if $c.children -}}
{{- $problem = include "kr.checkGroupChildrenOf" (dict "path" $full "children" $c.children) | trim -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $problem -}}
{{- end -}}

{{- /* groups[].children: one KeycloakSubGroup per child, depth first. Input: dict root (the chart context), values, path (the
parent's full path), children. Recursive. */ -}}
{{- define "kr.subGroups" -}}
{{- $root := .root -}}
{{- $v := .values -}}
{{- $path := .path -}}
{{- range .children }}
---
apiVersion: {{ printf "%s/v1" $v.resourceGroup | quote }}
kind: KeycloakSubGroup
metadata:
  name: {{ include "kr.idpObjName" (list $v.realm.name "subgroup" (printf "%s/%s" $path .name)) | quote }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    {{- include "kr.labels" $root | nindent 4 }}
  annotations:
    {{- include "kr.deletionPolicy" $root | nindent 4 }}
    helm.sh/resource-policy: keep
spec:
  {{- include "kr.configurationRef" $root | nindent 2 }}
  realm: {{ $v.realm.name | quote }}
  parent: {{ $path | quote }}
  name: {{ .name | quote }}
  {{- with .attributes }}
  attributes: {{ toJson . }}
  {{- end }}
{{- if .children }}
{{- include "kr.subGroups" (dict "root" $root "values" $v "path" (printf "%s/%s" $path .name) "children" .children) }}
{{- end }}
{{- end }}
{{- end -}}

{{- /* A confidential, service-account-only client of the realm with its generated Secret, its exact realm-management roles and its extra default
client scopes: the one shape identity-lifecycle's controller client and the groups service's client share. Args: root (the chart context),
v (the effective values), il (the client's values block: clientId, name?, secret {name, key, length?}, roleClientId, roles,
extraDefaultClientScopes), who (the owner's name, for the comments), consumer (what authenticates with it, for the comments),
viewEvents (add view-events to the roles: identity-lifecycle's report of never-enabled registrations). */ -}}
{{- define "kr.serviceAccountClient" -}}
{{- $root := .root }}
{{- $v := .v }}
{{- $il := .il }}
{{- $policy := .policy | default "" }}
{{- $obj := printf "%s-%s" (include "kr.objName" $v.realm.name) (include "kr.objName" $il.clientId) | trunc 63 | trimSuffix "-" }}
{{- $secret := $il.secret | default dict }}
{{ include "kr.generatedClientSecret" (dict "obj" $obj "name" $secret.name "key" $secret.key "length" $secret.length "root" $root) }}
---
# {{ .who }}'s own client: confidential, service account only (no browser flow, no password
# grant). {{ .consumer }} authenticates with client_credentials using the Secret above, which it mounts.
apiVersion: {{ printf "%s/v1" $v.resourceGroup | quote }}
kind: KeycloakClient
metadata:
  name: {{ $obj | quote }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    {{- include "kr.labels" $root | nindent 4 }}
  annotations:
    {{- include "kr.ownDeletionPolicy" (dict "root" $root "policy" $policy) | nindent 4 }}
spec:
  {{- include "kr.configurationRef" $root | nindent 2 }}
  realm: {{ $v.realm.name | quote }}
  clientId: {{ $il.clientId | quote }}
  name: {{ $il.name | default $il.clientId | quote }}
  enabled: true
  protocol: openid-connect
  publicClient: false
  standardFlowEnabled: false
  implicitFlowEnabled: false
  directAccessGrantsEnabled: false
  serviceAccountsEnabled: true
  clientSecretRef:
    name: {{ $secret.name | quote }}
    key: {{ $secret.key | quote }}
  attributes:
    {{- include "kr.noDeviceNoCiba" . | nindent 4 }}
---
# Exactly these roles of {{ $il.roleClientId | quote }} on the client's service account: a role added by hand is
# removed, and deleting this CR removes them all (keycloak-config-kog >= 0.8.0).
apiVersion: {{ printf "%s/v1" $v.resourceGroup | quote }}
kind: KeycloakServiceAccountRoleMapping
metadata:
  name: {{ printf "%s-roles" $obj | quote }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    {{- include "kr.labels" $root | nindent 4 }}
  annotations:
    {{- include "kr.ownDeletionPolicy" (dict "root" $root "policy" $policy) | nindent 4 }}
spec:
  {{- include "kr.configurationRef" $root | nindent 2 }}
  realm: {{ $v.realm.name | quote }}
  clientId: {{ $il.clientId | quote }}
  roleClientId: {{ $il.roleClientId | quote }}
  {{- $roles := $il.roles }}
  {{- /* identity-lifecycle's report of never-enabled registrations reads events ONLY: view-clients would expose every
  client secret of the realm (measured on 26.6.3). */}}
  {{- if and .viewEvents (not (has "view-events" $roles)) }}
  {{- $roles = append $roles "view-events" }}
  {{- end }}
  roles: {{ toJson $roles }}
{{- /* extraDefaultClientScopes: one KeycloakClientDefaultClientScope per entry, assigned to the client as a DEFAULT scope so
every token it obtains carries it. Keycloak ignores defaultClientScopes on a client update, so the client's own spec cannot
carry it (and the CR works on a client that already exists). The scope must exist in the realm: a missing one keeps its CR not
Ready, and nothing else. */ -}}
{{- range $scope := $il.extraDefaultClientScopes }}
---
apiVersion: {{ printf "%s/v1" $v.resourceGroup | quote }}
kind: KeycloakClientDefaultClientScope
metadata:
  name: {{ printf "%s-%s" $obj (include "kr.objName" $scope) | trunc 63 | trimSuffix "-" | quote }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    {{- include "kr.labels" $root | nindent 4 }}
  annotations:
    {{- include "kr.ownDeletionPolicy" (dict "root" $root "policy" $policy) | nindent 4 }}
spec:
  {{- include "kr.configurationRef" $root | nindent 2 }}
  realm: {{ $v.realm.name | quote }}
  clientId: {{ $il.clientId | quote }}
  clientScope: {{ $scope | quote }}
{{- end }}
{{- end -}}

{{- /* ---- stepUpLadder.realmFlow: the realm's sign-in flow records levels (see docs/realm-flow.md). One set of helpers builds every flow, so the realm's and the portal's cannot drift. ---- */ -}}

{{- /* The effective alias of the portal's step-up flow: the flow of stepUpLadder.flowAlias, or, with realmFlow, its levels version <flowAlias>-levels (a NEW flow: the existing one is left as it is and unbound, because
a step cannot be turned into a sub-flow in place). Every client binding of the ladder reads it from here. */ -}}
{{- define "kr.ladderAlias" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- if $v.stepUpLadder.realmFlow -}}{{ printf "%s-levels" $v.stepUpLadder.flowAlias }}{{- else -}}{{ $v.stepUpLadder.flowAlias }}{{- end -}}
{{- end -}}

{{- /* Level 2: "code or key", with the set-up of a code app when the person has neither. A CONDITIONAL "have" sub-flow (a factor is configured: code OR key) and a CONDITIONAL "setup" sub-flow that runs only when "have" did not.
Args: flow (parent flow alias), t (name prefix), age, given (optional: the alias of the sub-flow of the second factor block in which the code or key is asked at level 1; see below). Returns a JSON list of steps.
With "given", a person who gives the code or key in the same sign-in is asked for it once. A CONDITIONAL sub-flow "given" comes FIRST (priority 15, before "have" at 20) and lets level 2 pass on the proof that the block's sub-flow succeeded; "have" runs only when that sub-flow did not succeed (its condition looks at "given", and Keycloak counts a flow that is missing, disabled or not successful as not executed, so while "given" is being written "have" asks as before), and "setup" only when no code or key was used in the sign-in. */ -}}
{{- define "kr.lvHaveSetup" -}}
{{- $f := .flow -}}{{- $t := .t -}}{{- $have := printf "%s-have" $f -}}{{- $setup := printf "%s-setup" $f -}}
{{- $s := list -}}
{{- $s = append $s (dict "n" (printf "%s-have" $t) "flow" $f "sub" $have "req" "CONDITIONAL" "prio" 20) -}}
{{- $s = append $s (dict "n" (printf "%s-have-conf" $t) "flow" $have "provider" "conditional-user-configured" "req" "REQUIRED" "prio" 10) -}}
{{- if .given -}}
{{- $s = append $s (dict "n" (printf "%s-have-nb" $t) "flow" $have "provider" "conditional-sub-flow-executed" "req" "REQUIRED" "prio" 15 "del" true "config" (dict "flow_to_check" (printf "%s-given" $f) "check_result" "not-executed")) -}}
{{- end -}}
{{- $otp := dict "n" (printf "%s-have-otp" $t) "flow" $have "provider" "auth-otp-form" "req" "ALTERNATIVE" "prio" 20 -}}
{{- $key := dict "n" (printf "%s-have-key" $t) "flow" $have "provider" "webauthn-authenticator" "req" "ALTERNATIVE" "prio" 30 -}}
{{- if .age -}}
{{- $_ := set $otp "config" (include "kr.sfRef" (dict "value" "otp" "age" .age) | fromJson) -}}
{{- $_ := set $key "config" (include "kr.sfRef" (dict "value" "pop" "age" .age) | fromJson) -}}
{{- end -}}
{{- $s = append $s $otp -}}
{{- $s = append $s $key -}}
{{- $s = append $s (dict "n" (printf "%s-setup" $t) "flow" $f "sub" $setup "req" "CONDITIONAL" "prio" 30) -}}
{{- $s = append $s (dict "n" (printf "%s-setup-not" $t) "flow" $setup "provider" "conditional-sub-flow-executed" "req" "REQUIRED" "prio" 10 "config" (dict "flow_to_check" $have "check_result" "not-executed")) -}}
{{- if .given -}}
{{- /* no code or key was used in this sign-in; the two conditions of this flow are of two kinds */ -}}
{{- $s = append $s (dict "n" (printf "%s-setup-nb" $t) "flow" $setup "provider" "conditional-credential" "req" "REQUIRED" "prio" 15 "del" true "config" (dict "credentials" "otp##webauthn" "included" "false")) -}}
{{- end -}}
{{- /* what "setup" asks: one REQUIRED sub-flow with two alternatives, the key first and then a sub-flow with the code form (its set-up is offered to a person with neither); the step "-setup-otp" of earlier releases stays in the render as DISABLED so that an upgrade switches it off */ -}}
{{- $pick := printf "%s-pick" $setup -}}{{- $pickotp := printf "%s-pick-otp" $setup -}}
{{- $skey := dict "n" (printf "%s-setup-pick-key" $t) "flow" $pick "provider" "webauthn-authenticator" "req" "ALTERNATIVE" "prio" 10 -}}
{{- $sotp := dict "n" (printf "%s-setup-pick-code" $t) "flow" $pickotp "provider" "auth-otp-form" "req" "REQUIRED" "prio" 10 -}}
{{- if .age -}}
{{- $_ := set $skey "config" (include "kr.sfRef" (dict "value" "pop" "age" .age) | fromJson) -}}
{{- $_ := set $sotp "config" (include "kr.sfRef" (dict "value" "otp" "age" .age) | fromJson) -}}
{{- end -}}
{{- $psub := dict "n" (printf "%s-setup-pick-code-flow" $t) "flow" $pick "sub" $pickotp "req" "ALTERNATIVE" "prio" 20 -}}
{{- $s = append $s (dict "n" (printf "%s-setup-otp" $t) "flow" $setup "provider" "auth-otp-form" "req" "DISABLED" "prio" 20) -}}
{{- $s = append $s (dict "n" (printf "%s-setup-pick" $t) "flow" $setup "sub" $pick "req" "REQUIRED" "prio" 30 "waitFor" (include "kr.lvWaitFor" (dict "steps" (list $skey $psub $sotp)) | fromJson)) -}}
{{- $s = append $s $skey -}}
{{- $s = append $s $psub -}}
{{- $s = append $s $sotp -}}
{{- if .given -}}
{{- $gf := printf "%s-given" $f -}}
{{- $g := list -}}
{{- $g = append $g (dict "n" (printf "%s-given-done" $t) "flow" $gf "provider" "conditional-sub-flow-executed" "req" "REQUIRED" "prio" 10 "del" true "config" (dict "flow_to_check" .given "check_result" "executed")) -}}
{{- $g = append $g (dict "n" (printf "%s-given-pass" $t) "flow" $gf "provider" "allow-access-authenticator" "req" "REQUIRED" "prio" 20 "del" true) -}}
{{- $s = append $s (dict "n" (printf "%s-given" $t) "flow" $f "sub" $gf "req" "CONDITIONAL" "prio" 15 "del" true "waitFor" (include "kr.lvWaitFor" (dict "steps" $g) | fromJson)) -}}
{{- $s = concat $s $g -}}
{{- end -}}
{{- $s | toJson -}}
{{- end -}}

{{- /* A browser flow with levels: cookie and identity provider redirector as Keycloak's own browser flow; forms: level 1 = password and, when ordinary, Keycloak's standard "Browser - Conditional 2FA" (its condition and its code form; the standard one's other steps are DISABLED in Keycloak); level 2 LAST = code or key. Keycloak reads the level of each credential from its LAST occurrence in the flow, so a flow without a key step has no level for a key, and registering or removing one would ask for nothing.
Args: flow (alias), t (name prefix), ordinary (bool). Returns a JSON list of steps (every one with a requirement other than DISABLED counts for waitFor). */ -}}
{{- define "kr.lvLadder" -}}
{{- $F := .flow -}}{{- $t := .t -}}{{- $sf := .sf | default dict -}}{{- $age := $sf.age | default 0 -}}
{{- /* secondFactor.amr: every step that proves a factor carries a reference value (so Keycloak puts it in amr); secondFactor.enabled: the block for the groups is added at level 1. */ -}}
{{- $s := list -}}
{{- $s = append $s (dict "n" (printf "%s-cookie" $t) "flow" $F "provider" "auth-cookie" "req" "ALTERNATIVE" "prio" 10) -}}
{{- $s = append $s (dict "n" (printf "%s-idp" $t) "flow" $F "provider" "identity-provider-redirector" "req" "ALTERNATIVE" "prio" 25) -}}
{{- $s = append $s (dict "n" (printf "%s-forms" $t) "flow" $F "sub" (printf "%s-forms" $F) "req" "ALTERNATIVE" "prio" 30) -}}
{{- $s = append $s (dict "n" (printf "%s-loa1" $t) "flow" (printf "%s-forms" $F) "sub" (printf "%s-loa1" $F) "req" "CONDITIONAL" "prio" 10) -}}
{{- $s = append $s (dict "n" (printf "%s-loa1-cond" $t) "flow" (printf "%s-loa1" $F) "provider" "conditional-level-of-authentication" "req" "REQUIRED" "prio" 10 "config" (dict "loa-condition-level" "1" "loa-max-age" "36000")) -}}
{{- $pwd := dict "n" (printf "%s-pwd" $t) "flow" (printf "%s-loa1" $F) "provider" "auth-username-password-form" "req" "REQUIRED" "prio" 20 -}}
{{- if $age -}}{{- $_ := set $pwd "config" (include "kr.sfRef" (dict "value" "pwd" "age" $age) | fromJson) -}}{{- end -}}
{{- $s = append $s $pwd -}}
{{- /* the block sits at priority 25, between the password step (20) and the ordinary two-factor step (30), which keeps its priority: a priority cannot be changed on a step, the provider would delete the sub-flow and create it again with its children, and sign-ins in that time fail */ -}}
{{- if $sf.block -}}
{{- $s = concat $s (include "kr.sfBlock" (dict "v" $sf.v "flow" (printf "%s-loa1" $F) "t" $t "prio" 25 "age" $age) | fromJsonArray) -}}
{{- end -}}
{{- if .ordinary -}}
{{- $c := printf "%s-loa1-2fa" $F -}}
{{- $s = append $s (dict "n" (printf "%s-2fa" $t) "flow" (printf "%s-loa1" $F) "sub" $c "req" "CONDITIONAL" "prio" 30) -}}
{{- if $sf.block -}}
{{- $s = append $s (dict "n" (printf "%s-2fa-grp" $t) "flow" $c "provider" "conditional-user-attribute" "req" "REQUIRED" "prio" 5 "del" true "config" (include "kr.sfGroupCond" (dict "v" $sf.v "not" true) | fromJson)) -}}
{{- end -}}
{{- $s = append $s (dict "n" (printf "%s-2fa-conf" $t) "flow" $c "provider" "conditional-user-configured" "req" "REQUIRED" "prio" 10) -}}
{{- $o2 := dict "n" (printf "%s-2fa-otp" $t) "flow" $c "provider" "auth-otp-form" "req" "ALTERNATIVE" "prio" 20 -}}
{{- if $age -}}{{- $_ := set $o2 "config" (include "kr.sfRef" (dict "value" "otp" "age" $age) | fromJson) -}}{{- end -}}
{{- $s = append $s $o2 -}}
{{- end -}}
{{- $s = append $s (dict "n" (printf "%s-loa2" $t) "flow" (printf "%s-forms" $F) "sub" (printf "%s-loa2" $F) "req" "CONDITIONAL" "prio" 20) -}}
{{- $s = append $s (dict "n" (printf "%s-loa2-cond" $t) "flow" (printf "%s-loa2" $F) "provider" "conditional-level-of-authentication" "req" "REQUIRED" "prio" 10 "config" (dict "loa-condition-level" "2" "loa-max-age" "0")) -}}
{{- $s = concat $s (include "kr.lvHaveSetup" (dict "flow" (printf "%s-loa2" $F) "t" (printf "%s-l2" $t) "age" $age "given" (ternary (printf "%s-loa1-block-have" $F) "" (default false $sf.block))) | fromJsonArray) -}}
{{- $s | toJson -}}
{{- end -}}

{{- /* The secondFactor parameters of the ladders, one place: {amr, block, age, v}. amr is secondFactor.amr.enabled; block is secondFactor.enabled (which needs amr). */ -}}
{{- define "kr.lvSf" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $sf := $v.secondFactor -}}
{{- $amr := $sf.amr.enabled -}}
{{- dict "amr" $amr "block" $sf.enabled "age" (ternary (include "kr.sfMaxAge" . | int) 0 $amr) "v" $v | toJson -}}
{{- end -}}

{{- /* The steps of the realm's flow ("r") or the portal's flow ("p"), the same list for the flow objects and for waitFor. Args: root, kind. Returns a JSON list. */ -}}
{{- define "kr.lvSteps" -}}
{{- $v := include "kr.values" .root | fromYaml -}}
{{- if eq .kind "r" -}}
{{- include "kr.lvLadder" (dict "flow" $v.stepUpLadder.realmFlowAlias "t" "r" "ordinary" true "sf" (include "kr.lvSf" .root | fromJson)) -}}
{{- else -}}
{{- include "kr.lvLadder" (dict "flow" (include "kr.ladderAlias" .root) "t" "p" "ordinary" false "sf" (include "kr.lvSf" .root | fromJson)) -}}
{{- end -}}
{{- end -}}

{{- /* The flow Keycloak runs after EVERY sign-in through an identity provider (postBrokerLoginFlowAlias of each provider, with realmFlow). Such a sign-in passes by the forms of the ladder, so without it no level is
recorded: a request for level 2 would start at level 1, a password this person does not have here. The sign-in at the provider counts as level 1; when the client asked for level 2 the same "code or key, or set up a code app" follows.
Args: flow, t, age (the references of secondFactor.amr; 0 = none), given (optional: the alias of the sub-flow of the block, see kr.lvHaveSetup), atLevel1 (more steps inside level 1, after its own; secondfactor.yaml).
The first step always lets the person through: a flow of conditional steps alone ends in an error when none of them applies. */ -}}
{{- define "kr.lvAfterProviderAlias" -}}{{- $v := include "kr.values" . | fromYaml -}}{{ printf "%s-after-provider" $v.stepUpLadder.realmFlowAlias }}{{- end -}}
{{- define "kr.lvAfterProvider" -}}
{{- $F := .flow -}}{{- $t := .t -}}{{- $age := .age | default 0 -}}{{- $s := list -}}
{{- $s = append $s (dict "n" (printf "%s-pass" $t) "flow" $F "provider" "allow-access-authenticator" "req" "REQUIRED" "prio" 10) -}}
{{- $s = append $s (dict "n" (printf "%s-loa1" $t) "flow" $F "sub" (printf "%s-loa1" $F) "req" "CONDITIONAL" "prio" 20) -}}
{{- $s = append $s (dict "n" (printf "%s-loa1-cond" $t) "flow" (printf "%s-loa1" $F) "provider" "conditional-level-of-authentication" "req" "REQUIRED" "prio" 10 "config" (dict "loa-condition-level" "1" "loa-max-age" "36000")) -}}
{{- $s = append $s (dict "n" (printf "%s-loa1-pass" $t) "flow" (printf "%s-loa1" $F) "provider" "allow-access-authenticator" "req" "REQUIRED" "prio" 20) -}}
{{- range .atLevel1 -}}{{- $s = append $s . -}}{{- end -}}
{{- $s = append $s (dict "n" (printf "%s-loa2" $t) "flow" $F "sub" (printf "%s-loa2" $F) "req" "CONDITIONAL" "prio" 30) -}}
{{- $s = append $s (dict "n" (printf "%s-loa2-cond" $t) "flow" (printf "%s-loa2" $F) "provider" "conditional-level-of-authentication" "req" "REQUIRED" "prio" 10 "config" (dict "loa-condition-level" "2" "loa-max-age" "0")) -}}
{{- $s = concat $s (include "kr.lvHaveSetup" (dict "flow" (printf "%s-loa2" $F) "t" (printf "%s-l2" $t) "age" $age "given" (.given | default "")) | fromJsonArray) -}}
{{- $s | toJson -}}
{{- end -}}

{{- /* waitFor of a binding, computed from the steps that are rendered (never typed): the number of steps of the flow tree and the number of them that carry a config. Args: steps (list). Returns JSON {executions, configured}. */ -}}
{{- define "kr.lvWaitFor" -}}
{{- $n := 0 -}}{{- $m := 0 -}}
{{- range .steps -}}{{- if ne .req "DISABLED" -}}{{- $n = add $n 1 -}}{{- if .config -}}{{- $m = add $m 1 -}}{{- end -}}{{- end -}}{{- end -}}
{{- dict "executions" $n "configured" $m | toJson -}}
{{- end -}}

{{- /* One step as a KeycloakAuthenticationExecution. Args: root, v, p (object name prefix), step. */ -}}
{{- define "kr.lvExec" -}}
{{- $st := .step -}}
{{ "\n" }}---
apiVersion: {{ printf "%s/v1" .v.resourceGroup | quote }}
kind: KeycloakAuthenticationExecution
metadata:
  name: {{ printf "%s-%s" .p $st.n | trunc 63 | trimSuffix "-" | quote }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "kr.labels" .root | nindent 4 }}
  annotations:
    {{- if $st.del }}
    {{- /* the steps of the second factor block: removing them (switch secondFactor.enabled off) takes them out of the flow, whatever deletionPolicy says; they would otherwise keep asking for the factor */}}
    krateo.io/deletion-policy: delete
    {{- else }}
    {{- include "kr.deletionPolicy" .root | nindent 4 }}
    {{- end }}
spec:
  {{- include "kr.configurationRef" .root | nindent 2 }}
  realm: {{ .v.realm.name | quote }}
  flowAlias: {{ $st.flow | quote }}
  {{- if $st.sub }}
  subFlow: true
  alias: {{ $st.sub | quote }}
  description: {{ printf "levels: %s" $st.n | quote }}
  {{- else }}
  provider: {{ $st.provider }}
  {{- end }}
  requirement: {{ $st.req }}
  priority: {{ $st.prio }}
  {{- with $st.waitFor }}
  waitFor:
    executions: {{ int .executions }}
    configured: {{ int .configured }}
  {{- end }}
  {{- if $st.config }}
  configAlias: {{ printf "%s-%s" .p $st.n | quote }}
  config: {{ toJson $st.config }}
  {{- end }}
{{- end -}}

{{- /* One authentication flow object. Args: root, v, p, name, alias, description, del (optional: deletion-policy delete whatever deletionPolicy says). */ -}}
{{- define "kr.lvFlow" -}}
{{ "\n" }}---
apiVersion: {{ printf "%s/v1" .v.resourceGroup | quote }}
kind: KeycloakAuthenticationFlow
metadata:
  name: {{ printf "%s-%s" .p .name | trunc 63 | trimSuffix "-" | quote }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "kr.labels" .root | nindent 4 }}
  annotations:
    {{- if .del }}
    krateo.io/deletion-policy: delete
    {{- else }}
    {{- include "kr.deletionPolicy" .root | nindent 4 }}
    {{- end }}
spec:
  {{- include "kr.configurationRef" .root | nindent 2 }}
  realm: {{ .v.realm.name | quote }}
  alias: {{ .alias | quote }}
  description: {{ .description | quote }}
  providerId: basic-flow
  topLevel: true
  builtIn: false
{{- end -}}

{{- /* waitFor on a sub-flow: without the field the API server would drop it silently and the sub-flow would be on while it is half-built. One lookup for every setting that needs it: it renders "missing" when the installed CRD lacks the field, and the caller fails with its own sentence. Args: v. */ -}}
{{- define "kr.executionWaitForMissing" -}}
{{- $crd := lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" (printf "keycloakauthenticationexecutions.%s" .v.resourceGroup) -}}
{{- if $crd -}}
{{- range $ver := $crd.spec.versions -}}
{{- if and $ver.served (eq $ver.name "v1") -}}
{{- if not (hasKey (dig "schema" "openAPIV3Schema" "properties" "spec" "properties" (dict) $ver) "waitFor") -}}
missing
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "kr.checkRealmFlow" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $s := $v.stepUpLadder -}}
{{- if and $s.realmFlowSecurityKeys (not $s.realmFlow) -}}{{- fail "stepUpLadder.realmFlowSecurityKeys needs stepUpLadder.realmFlow: a key is protected only where the flows have levels" -}}{{- end -}}
{{- if $s.realmFlow -}}
{{- if not $s.enabled -}}{{- fail "stepUpLadder.realmFlow needs stepUpLadder.enabled: the realm's flow and the portal's flow are built from the same ladder" -}}{{- end -}}
{{- if eq $s.realmFlowAlias $s.flowAlias -}}{{- fail "stepUpLadder.realmFlowAlias must differ from stepUpLadder.flowAlias" -}}{{- end -}}
{{- /* waitFor (a binding waits for the whole flow) exists only in a keycloak-config-kog that has it, on BOTH binding kinds; the API server would drop it silently otherwise (same lookup pattern as the OIDCConfig fields). */ -}}
{{- range $kind := list "keycloakrealmflowbindings" "keycloakclientflowbindings" -}}
{{- $crd := lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" (printf "%s.%s" $kind $v.resourceGroup) -}}
{{- if $crd -}}
{{- range $ver := $crd.spec.versions -}}
{{- if $ver.served -}}
{{- if not (hasKey (dig "schema" "openAPIV3Schema" "properties" "spec" "properties" (dict) $ver) "waitFor") -}}
{{- fail (printf "stepUpLadder.realmFlow: the cluster's %s CRD has no `waitFor` field, so a binding could point at a half-built flow. Install a keycloak-config-kog that serves it first" $kind) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if include "kr.executionWaitForMissing" (dict "v" $v) | trim -}}
{{- fail "stepUpLadder.realmFlow: the cluster's KeycloakAuthenticationExecution CRD has no `waitFor` field, so a sub-flow of the levels could be on while it is half-built. Install keycloak-config-kog >= 0.31.0 first" -}}
{{- end -}}
{{- if $s.realmFlowSecurityKeys -}}
{{- /* Clients bound to the old step-up flow by another chart (a binding object that this release does not own) keep that flow, which does not accept a key. */ -}}
{{- $own := dict -}}
{{- $objs := lookup (printf "%s/v1" $v.resourceGroup) "KeycloakClientFlowBinding" "" "" -}}
{{- if $objs -}}{{- range $o := $objs.items -}}
{{- if and (eq (dig "spec" "flowAlias" "" $o) $s.flowAlias) (ne (dig "metadata" "labels" "app.kubernetes.io/instance" "" $o) $.Release.Name) -}}
{{- $_ := set $own (printf "%s/%s (client %s)" $o.metadata.namespace $o.metadata.name (dig "spec" "clientId" "" $o)) true -}}
{{- end -}}
{{- end -}}{{- end -}}
{{- if $own -}}
{{- fail "stepUpLadder.realmFlowSecurityKeys: some KeycloakClientFlowBinding objects still bind a client to the old step-up flow (stepUpLadder.flowAlias) and it does not accept a key. Bind them to the ladder's portal flow first. To find them, run kubectl get KeycloakClientFlowBinding --all-namespaces -o yaml (the check looks in every namespace, not only the release namespace) and look for objects whose spec.flowAlias equals the old flow's alias (stepUpLadder.flowAlias) and whose label app.kubernetes.io/instance is not this release's name; spec.clientId names the client of each" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* ---- secondFactor (docs/second-factor.md): three switches, rolled one after the other: amr (references), oidcConfig (the block authn reads), enabled (the block for the groups). The flows are the realm flow's and the portal flow's (realmflow.yaml), built by kr.lvLadder; there is one realm binding. ---- */ -}}

{{- /* The reference max age of every step that proves a factor, in seconds: the longest session the realm can hold
(Keycloak's 10 h default when the realm caps nothing; the larger of the ordinary and the Remember-me cap). A shorter age would drop the factor
from amr while the session lives. */ -}}
{{- define "kr.sfMaxAge" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $m := $v.realm.sessions.ssoSessionMaxLifespan | default 36000 | int -}}
{{- if $v.realm.rememberMe -}}{{- $r := $v.realm.rememberMeSessions.maxLifespan | int -}}{{- if gt $r $m -}}{{- $m = $r -}}{{- end -}}{{- end -}}
{{- $m -}}
{{- end -}}

{{- /* One reference config: the value and its max age, as a JSON object. */ -}}
{{- define "kr.sfRef" -}}
{{- dict "default.reference.value" .value "default.reference.maxAge" (toString .age) | toJson -}}
{{- end -}}

{{- /* The group condition: member of a group carrying the attribute (include_group_attributes also reads the parents). Args: v, not (bool). */ -}}
{{- define "kr.sfGroupCond" -}}
{{- $c := dict "attribute_name" .v.secondFactor.attribute.name "attribute_expected_value" .v.secondFactor.attribute.value "include_group_attributes" "true" -}}
{{- if .not -}}{{- $_ := set $c "not" "true" -}}{{- end -}}
{{- $c | toJson -}}
{{- end -}}

{{- /* The block: CONDITIONAL, the group condition first (a REQUIRED block holding only conditional sub-flows fails every ordinary person), then have/setup.
Args: v, flow, t, prio, age, extra (a list of {n, provider, config}: more REQUIRED conditions of the block). */ -}}
{{- define "kr.sfBlock" -}}
{{- $b := printf "%s-block" .flow -}}
{{- $s := list -}}
{{- $s = append $s (dict "n" (printf "%s-block" .t) "flow" .flow "sub" $b "req" "CONDITIONAL" "prio" .prio) -}}
{{- $s = append $s (dict "n" (printf "%s-block-grp" .t) "flow" $b "provider" "conditional-user-attribute" "req" "REQUIRED" "prio" 10 "config" (include "kr.sfGroupCond" (dict "v" .v "not" false) | fromJson)) -}}
{{- $p := 11 -}}
{{- range .extra -}}
{{- $s = append $s (dict "n" (printf "%s-%s" $.t .n) "flow" $b "provider" .provider "req" "REQUIRED" "prio" $p "config" .config) -}}
{{- $p = add $p 1 -}}
{{- end -}}
{{- $s = concat $s (include "kr.lvHaveSetup" (dict "flow" $b "t" (printf "%s-b" .t) "age" .age) | fromJsonArray) -}}
{{- range $st := $s -}}{{- $_ := set $st "del" true -}}{{- end -}}
{{- /* the block goes into a flow people sign in through: it stays DISABLED until its own steps are all there (half-built it would refuse the members) */ -}}
{{- $_ := set (first $s) "waitFor" (include "kr.lvWaitFor" (dict "steps" (rest $s)) | fromJson) -}}
{{- $s | toJson -}}
{{- end -}}

{{- /* The user attribute, one per upstream provider, that holds what the provider's token said; written only by the provider's mapper (admin-only in the user profile). */ -}}
{{- define "kr.sfUpstreamAttr" -}}
{{- printf "idp-%s-confirmed" (regexReplaceAll "[^a-z0-9]+" (lower .) "-" | trimAll "-") -}}
{{- end -}}

{{- /* The one anchored expression for a provider's accepted values: plain values, each escaped. */ -}}
{{- define "kr.sfAccepted" -}}
{{- $q := list -}}{{- range . -}}{{- $q = append $q (regexQuoteMeta .) -}}{{- end -}}
{{- printf "^(%s)$" (join "|" $q) -}}
{{- end -}}

{{- /* The alias of the post broker login flow of a provider. Args: (list flowAlias providerAlias). */ -}}
{{- define "kr.sfPblAlias" -}}
{{- $a := index . 1 -}}
{{- $slug := regexReplaceAll "[^a-zA-Z0-9]+" $a "-" | trimAll "-" | trunc 24 | trimSuffix "-" -}}
{{- printf "%s-pbl-%s-%s" (index . 0) $slug (sha256sum $a | trunc 6) -}}
{{- end -}}

{{- /* The block authn reads (OIDCConfig spec.secondFactor, switch secondFactor.oidcConfig.enabled): which amr values prove which kind of factor. A key (pop) counts only where keys are on, upstream_mfa only when a provider's factor counts. Args: root. */ -}}
{{- define "kr.sfOidcConfig" -}}
{{- $v := include "kr.values" . | fromYaml -}}
secondFactor:
  claim: amr
  {{- with $v.secondFactor.oidcConfig.stepUp }}
  stepUp: {{ . | quote }}
  {{- end }}
  methods:
    - value: pwd
      method: password
    - value: otp
      method: otp
    {{- if $v.stepUpLadder.realmFlowSecurityKeys }}
    - value: pop
      method: security_key
    {{- end }}
    {{- if and $v.secondFactor.enabled $v.secondFactor.upstreams }}
    - value: upstream_mfa
      method: external_second_factor
    {{- end }}
{{- end -}}

{{- /* secondFactor.upstreams is not available together with secondFactor.enabled in this version. This is the one place that refuses it:
delete this define and its include in kr.checkSecondFactor to lift the refusal. With enabled false, upstreams renders as it always did. */ -}}
{{- define "kr.checkSecondFactorUpstreams" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- if and $v.secondFactor.enabled $v.secondFactor.upstreams -}}
{{- fail "secondFactor.upstreams is not available together with secondFactor.enabled in this version: leave upstreams empty" -}}
{{- end -}}
{{- end -}}

{{- /* The three switches of secondFactor, rolled one after the other on a running installation: amr, oidcConfig, enabled. Each is refused without the one before it. */ -}}
{{- define "kr.checkSecondFactor" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $sf := $v.secondFactor -}}
{{- include "kr.checkSecondFactorUpstreams" . -}}
{{- if or $sf.amr.enabled $sf.oidcConfig.enabled $sf.enabled -}}
{{- if not (and $v.stepUpLadder.enabled $v.stepUpLadder.realmFlow) -}}{{- fail "secondFactor needs stepUpLadder.enabled and stepUpLadder.realmFlow: the references and the block are part of the realm's flow with levels, which is also the one realm binding" -}}{{- end -}}
{{- end -}}
{{- if and $sf.oidcConfig.enabled (not $sf.amr.enabled) -}}{{- fail "secondFactor.oidcConfig.enabled needs secondFactor.amr.enabled first: authn would ask for an amr value that no flow records yet, and every step-up would fail" -}}{{- end -}}
{{- if $sf.oidcConfig.enabled -}}
{{- /* authn's spec.secondFactor exists only from authn-crds newer than 0.81.0; the API server would drop it silently (same lookup pattern as `listed`). */ -}}
{{- $crd := lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "oidcconfigs.oidc.authn.krateo.io" -}}
{{- if $crd -}}
{{- range $ver := $crd.spec.versions -}}
{{- if and $ver.served (eq $ver.name "v1alpha1") -}}
{{- $spec := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" (dict) $ver -}}
{{- if and (hasKey $spec "secondFactor") $sf.oidcConfig.stepUp (not (hasKey (dig "secondFactor" "properties" (dict) $spec) "stepUp")) -}}
{{- fail "secondFactor.oidcConfig.stepUp: the cluster's OIDCConfig CRD (oidcconfigs.oidc.authn.krateo.io) has no `secondFactor.stepUp` field, so the API server would drop it and authn would refuse every step-up without a proving value. Install authn-crds >= 0.88.0 first" -}}
{{- end -}}
{{- if not (hasKey $spec "secondFactor") -}}
{{- fail "secondFactor.oidcConfig.enabled: the cluster's OIDCConfig CRD (oidcconfigs.oidc.authn.krateo.io) has no `secondFactor` field, so the API server would drop it and authn could not tell who proved a factor. Install authn-crds newer than 0.81.0 first" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $sf.enabled -}}
{{- if include "kr.executionWaitForMissing" (dict "v" $v) | trim -}}
{{- fail "secondFactor.enabled: the cluster's KeycloakAuthenticationExecution CRD has no `waitFor` field, so the members of the groups could be refused while the block is being written. Install keycloak-config-kog >= 0.31.0 first" -}}
{{- end -}}
{{- if not (and $sf.amr.enabled $sf.oidcConfig.enabled) -}}{{- fail "secondFactor.enabled needs secondFactor.amr.enabled and secondFactor.oidcConfig.enabled first (roll them one after the other: references, then the block authn reads, then the second factor itself)" -}}{{- end -}}
{{- if not $sf.groups -}}{{- fail "secondFactor.enabled needs secondFactor.groups: the names of the groups (declared in groups[]) whose members give a second factor at every sign-in" -}}{{- end -}}
{{- if not (and (kindIs "bool" $v.resetCredentials.disableOtpReset) $v.resetCredentials.disableOtpReset (kindIs "bool" $v.resetCredentials.forceLogin) $v.resetCredentials.forceLogin) -}}
{{- fail "secondFactor.enabled needs resetCredentials.disableOtpReset: true and resetCredentials.forceLogin: true: the \"Forgot password?\" mail then sets a password and nothing else, and the person signs in as usual" -}}
{{- end -}}
{{- $decl := dict -}}{{- range $v.groups -}}{{- $_ := set $decl .name . -}}{{- end -}}
{{- $sfg := 0 -}}
{{- range $sf.groups -}}
{{- $sfg = add1 $sfg -}}
{{- if not (hasKey $decl .) -}}{{- fail (printf "secondFactor.groups, entry number %d: the group is not declared in groups[]" $sfg) -}}{{- end -}}
{{- $g := get $decl . -}}
{{- if and $g.attributes (hasKey $g.attributes $sf.attribute.name) -}}
{{- fail (printf "secondFactor.groups, entry number %d: the group declares in groups[].attributes the attribute that the chart sets itself (secondFactor.attribute.name) on every group named in secondFactor.groups; remove it from the group" $sfg) -}}
{{- end -}}
{{- end -}}
{{- if not $v.userProfile.enabled -}}{{- fail "secondFactor.enabled needs userProfile.enabled: the attribute a provider's mapper writes is declared admin-only in the user profile, so the chart needs the user profile" -}}{{- end -}}
{{- $seen := dict -}}
{{- $aliases := dict -}}{{- range $v.identityProviders -}}{{- $_ := set $aliases .alias . -}}{{- end -}}
{{- $sfu := 0 -}}
{{- range $i, $u := $sf.upstreams -}}
{{- $sfu = add1 $sfu -}}
{{- if not (hasKey $aliases $u.alias) -}}{{- fail (printf "secondFactor.upstreams, entry number %d: alias is not the alias of an identityProviders[] entry" $sfu) -}}{{- end -}}
{{- if hasKey $seen $u.alias -}}{{- fail (printf "secondFactor.upstreams, entry number %d: the alias is listed twice" $sfu) -}}{{- end -}}
{{- $_ := set $seen $u.alias true -}}
{{- if ne (get $aliases $u.alias).providerId "oidc" -}}{{- fail (printf "secondFactor.upstreams, entry number %d: the alias is a saml provider; only OIDC providers can confirm a factor (a SAML provider is always asked for ours: leave it out of upstreams)" $sfu) -}}{{- end -}}
{{- if not $u.acceptedValues -}}{{- fail (printf "secondFactor.upstreams, entry number %d: acceptedValues needs at least one value" $sfu) -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* ---- identityProviders[].existingAccounts (docs/configuration.md): a first sign-in through the provider always gets a NEW account; a name or an address that belongs to an existing account is refused, never linked. ---- */ -}}

{{- /* The alias of the first sign-in flow the chart renders for it, one flow for every provider that uses it. */ -}}
{{- define "kr.fsAlias" -}}first-sign-in-new-account{{- end -}}

{{- /* "true" when some provider sets existingAccounts. */ -}}
{{- define "kr.fsUsed" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $u := false -}}
{{- range $v.identityProviders -}}{{- if .existingAccounts -}}{{- $u = true -}}{{- end -}}{{- end -}}
{{- $u -}}
{{- end -}}

{{- /* The one step of the flow, a JSON list for kr.lvExec. Keycloak's authenticator for a first sign-in that has no account here, as REQUIRED: when the name
or the address belongs to an existing account it answers with an error page and creates and links nothing (IdpCreateUserIfUniqueAuthenticator, "Only show
error message if the authenticator was required"). No step of this flow confirms, verifies or links. Name, address and the other details come from the provider. */ -}}
{{- define "kr.fsSteps" -}}
{{- $F := include "kr.fsAlias" . -}}
{{- $s := list -}}
{{- $s = append $s (dict "n" "create" "flow" $F "provider" "idp-create-user-if-unique" "req" "REQUIRED" "prio" 10 "del" true) -}}
{{- $s | toJson -}}
{{- end -}}

{{- /* Preconditions of identityProviders[].existingAccounts. */ -}}
{{- define "kr.checkExistingAccounts" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- if eq (include "kr.fsUsed" .) "true" -}}
{{- $A := include "kr.fsAlias" . -}}
{{- $taken := dict -}}
{{- range $b := list "registration" "registration form" "browser" "direct grant" "reset credentials" "forms" "saml ecp" "clients" "first broker login" "docker auth" "http challenge" -}}{{- $_ := set $taken $b "a built-in flow of Keycloak" -}}{{- end -}}
{{- $s := $v.stepUpLadder -}}
{{- if $s.enabled -}}
{{- $_ := set $taken $s.flowAlias "stepUpLadder.flowAlias" -}}
{{- $_ := set $taken (include "kr.ladderAlias" .) "stepUpLadder's portal flow" -}}
{{- if $s.realmFlow -}}
{{- $_ := set $taken $s.realmFlowAlias "stepUpLadder.realmFlowAlias" -}}
{{- $_ := set $taken (include "kr.lvAfterProviderAlias" .) "the flow after a sign-in through a provider" -}}
{{- end -}}
{{- end -}}
{{- if $v.secondFactor.enabled -}}
{{- $_ := set $taken $v.secondFactor.directGrantFlowAlias "secondFactor.directGrantFlowAlias" -}}
{{- range $v.identityProviders -}}{{- $_ := set $taken (include "kr.sfPblAlias" (list $s.realmFlowAlias .alias)) "a post broker login flow of secondFactor" -}}{{- end -}}
{{- end -}}
{{- if hasKey $taken $A -}}
{{- fail "identityProviders[].existingAccounts renders the first sign-in flow first-sign-in-new-account, which is already the alias of a built-in flow of Keycloak, of a flow of stepUpLadder or of secondFactor, or of the flow after a sign-in through a provider. Change that alias" -}}
{{- end -}}
{{- end -}}
{{- $ea := 0 -}}
{{- range $i, $p := $v.identityProviders -}}
{{- $ea = add1 $ea -}}
{{- /* A provider says what its first sign-in does: existingAccounts: refuse, or a flow of the installation's choosing (firstBrokerLoginFlowAlias; Keycloak's own is "first broker login"). */ -}}
{{- if not (or $p.existingAccounts $p.firstBrokerLoginFlowAlias) -}}
{{- fail (printf "identityProviders, entry number %d does not say what its first sign-in does. Choose one: existingAccounts: refuse (a name or address of an existing account is refused), or firstBrokerLoginFlowAlias: <flow> (a flow of your own choosing; Keycloak's own is \"first broker login\")" $ea) -}}
{{- end -}}
{{- if $p.existingAccounts -}}
{{- if ne (toString $p.existingAccounts) "refuse" -}}
{{- fail (printf "identityProviders, entry number %d: existingAccounts is not supported: the only value is refuse" $ea) -}}
{{- end -}}
{{- if $p.firstBrokerLoginFlowAlias -}}
{{- fail (printf "identityProviders, entry number %d: existingAccounts and firstBrokerLoginFlowAlias are both set. existingAccounts: refuse names the provider's first sign-in flow itself; remove one of the two" $ea) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* A user name mapper whose template starts a local name with ${ALIAS} (oidc-username-idp-mapper, saml-username-idp-mapper and the like): the name is "<alias>-<outside name>".
Two providers whose aliases overlap on a hyphen ("a" and "a-b") and a local account that already starts with such an alias and a hyphen could then meet in one
name. Refused only where a provider USES such a template, so releases without one are not affected. */ -}}
{{- define "kr.checkAliasPrefix" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $prefixed := list -}}
{{- range $p := $v.identityProviders -}}
{{- range $m := ($p.mappers | default list) -}}
{{- if and (hasSuffix "username-idp-mapper" (toString $m.type)) (contains "${ALIAS}" (toString (($m.config | default dict).template | default ""))) -}}
{{- if not (has $p.alias $prefixed) -}}{{- $prefixed = append $prefixed $p.alias -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $prefixed -}}
{{- $pa := 0 -}}
{{- range $a := $v.identityProviders -}}
{{- $pa = add1 $pa -}}
{{- $pb := 0 -}}
{{- range $b := $v.identityProviders -}}
{{- $pb = add1 $pb -}}
{{- if and (ne $a.alias $b.alias) (hasPrefix (printf "%s-" $a.alias) $b.alias) (or (has $a.alias $prefixed) (has $b.alias $prefixed)) -}}
{{- fail (printf "identityProviders, entry number %d: its alias followed by a hyphen is the beginning of the alias of entry number %d, and one of the two uses a user name mapper with ${ALIAS} in its template, so a local name made for one of them could also be a name made for the other. Rename one of the aliases so that none is the beginning of another" $pa $pb) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The keycloak-config-kog release that declares KeycloakRealm.spec.supportedLocales is set at release and is written ONLY in the sentence of realm.yaml that names it. */ -}}

{{- /* realm.internationalization: the three keys must agree before anything is applied, in plain sentences. enabled true needs at least one
supported locale; a defaultLocale, when there are supported locales, must be one of them; no locale twice. Unset renders nothing and is not checked. */ -}}
{{- define "kr.checkInternationalization" -}}
{{- $v := include "kr.values" . | fromYaml -}}
{{- $i := $v.realm.internationalization | default dict -}}
{{- $locales := $i.supportedLocales | default list -}}
{{- $seen := dict -}}
{{- $sl := 0 -}}
{{- range $l := $locales -}}
{{- $sl = add1 $sl -}}
{{- if hasKey $seen $l -}}
{{- fail (printf "realm.internationalization.supportedLocales lists a language twice (entry number %d repeats an earlier one): each language is listed once" $sl) -}}
{{- end -}}
{{- $_ := set $seen $l true -}}
{{- end -}}
{{- if and (eq (toString $i.enabled) "true") (not $locales) -}}
{{- fail "realm.internationalization.enabled is true but realm.internationalization.supportedLocales is empty: list at least one language (for example en and it), or leave enabled unset" -}}
{{- end -}}
{{- if and $i.defaultLocale $locales (not (has $i.defaultLocale $locales)) -}}
{{- fail "realm.internationalization.defaultLocale is not one of realm.internationalization.supportedLocales: add it to the list or choose one of them" -}}
{{- end -}}
{{- end -}}

{{- /* realm.privacyNotice: enabled true needs addresses and a default language among them; addresses with enabled unset would show nothing, silently. */ -}}
{{- define "kr.checkPrivacyNotice" -}}
{{- $r := (include "kr.values" . | fromYaml).realm -}}
{{- $p := $r.privacyNotice | default dict -}}
{{- $urls := $p.urls | default dict -}}
{{- if hasKey ($r.attributes | default dict) "krateoPrivacyNotice" -}}
{{- fail "realm.attributes.krateoPrivacyNotice is owned by realm.privacyNotice; remove it from realm.attributes and set realm.privacyNotice instead" -}}
{{- end -}}
{{- range $l, $u := $urls -}}
{{- if not (regexMatch "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$" $l) -}}
{{- fail "realm.privacyNotice.urls has a key that is not a locale code: use codes such as en, it or pt-BR" -}}
{{- end -}}
{{- end -}}
{{- if and $urls (kindIs "invalid" $p.enabled) -}}
{{- fail "realm.privacyNotice.urls is set but realm.privacyNotice.enabled is not: set enabled to true to show the link, or to false to show none" -}}
{{- end -}}
{{- if eq (toString $p.enabled) "true" -}}
{{- if not $urls -}}
{{- fail "realm.privacyNotice.enabled is true but realm.privacyNotice.urls is empty: give the address of the notice in at least one language" -}}
{{- end -}}
{{- if not (hasKey $urls ($p.defaultLanguage | default "")) -}}
{{- fail "realm.privacyNotice.defaultLanguage is not one of the languages in realm.privacyNotice.urls: choose one of them" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* An OIDCConfig whose CRD does not declare graphics.displayNameKey would have the API server drop it silently, so the button text would
stay untranslated while everything looks applied. Where the cluster's CRD is readable and lacks it, this renders "missing" and the caller fails with its own sentence (same lookup pattern as `listed`;
`helm template` has no cluster and skips). ctx.crd is the result of that lookup. */ -}}
{{- define "kr.oidcGraphicsKeyMissing" -}}
{{- if .crd -}}
{{- range $ver := .crd.spec.versions -}}
{{- if and $ver.served (eq $ver.name "v1alpha1") -}}
{{- $g := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" "graphics" "properties" (dict) $ver -}}
{{- if not (hasKey $g "displayNameKey") -}}
missing
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* An OIDCConfig whose CRD does not declare spec.providerSignOut would have the API server drop it silently, so a sign-out would never end the session at the provider
while everything looks applied. Where the cluster's CRD is readable and lacks it, the render fails (same lookup pattern as displayNameKey; `helm template` has no cluster and
skips). ctx.crd is the result of that lookup; it renders "missing" and the caller fails with its own sentence. */ -}}
{{- define "kr.oidcProviderSignOutMissing" -}}
{{- if .crd -}}
{{- range $ver := .crd.spec.versions -}}
{{- if and $ver.served (eq $ver.name "v1alpha1") -}}
{{- $sp := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" (dict) $ver -}}
{{- if not (hasKey $sp "providerSignOut") -}}
missing
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* spec.tlsCA of an OIDCConfig, for the portal's and every public client's: they read the same discovery document. Nothing while oidcConfig.tlsCA.name is
empty. authn reads the Secret in its own namespace only, which is this release's. Args: v, root. */ -}}
{{- define "kr.oidcTlsCA" -}}
{{- $ca := .v.oidcConfig.tlsCA | default dict -}}
{{- if $ca.name -}}
{{- if include "kr.oidcTlsCAMissing" (dict "crd" (lookup "apiextensions.k8s.io/v1" "CustomResourceDefinition" "" "oidcconfigs.oidc.authn.krateo.io")) | trim -}}
{{- fail "oidcConfig.tlsCA is set, but the cluster's OIDCConfig CRD (oidcconfigs.oidc.authn.krateo.io) has no spec.tlsCA, so the API server would drop it and every sign-in would fail. Install authn-crds >= 0.93.0 first, or leave oidcConfig.tlsCA.name empty" -}}
{{- end -}}
tlsCA:
  name: {{ $ca.name | quote }}
  namespace: {{ .root.Release.Namespace }}
  key: {{ $ca.key | quote }}
{{- end -}}
{{- end -}}

{{- /* Renders "missing" where the cluster's OIDCConfig CRD is readable and does not declare spec.tlsCA (same lookup pattern as providerSignOut; `helm template` has
no cluster and skips). ctx.crd is the result of that lookup. */ -}}
{{- define "kr.oidcTlsCAMissing" -}}
{{- if .crd -}}
{{- range $ver := .crd.spec.versions -}}
{{- if and $ver.served (eq $ver.name "v1alpha1") -}}
{{- $sp := dig "schema" "openAPIV3Schema" "properties" "spec" "properties" (dict) $ver -}}
{{- if not (hasKey $sp "tlsCA") -}}
missing
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The object name of the KeycloakClientFlowBinding of a clients[] entry with stepUp: the ladder's name prefix, "-cl-" and the clientId, cut at 63 characters. Args: v, clientId. */ -}}
{{- define "kr.clientBindingName" -}}
{{- $p := printf "%s-%s" (include "kr.objName" .v.realm.name) (include "kr.objName" .v.stepUpLadder.flowAlias) | trunc 40 | trimSuffix "-" -}}
{{- printf "%s-cl-%s" $p (include "kr.objName" .clientId) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
