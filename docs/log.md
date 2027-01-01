---
type: Log
title: krateo-keycloak-realm — log
description: Curated history of krateo-keycloak-realm.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm
tags: [log, history]
timestamp: 2026-11-11T00:00:00Z
---

# Log

## 2027-01-02 — 0.37.0: `oidcConfig.tlsCA`

`oidcConfig.tlsCA` (`name`, `key`; off while `name` is empty): the private certificate authority authn trusts for Keycloak, so that `oidcConfig.discoveryUrl` can be Keycloak's https Service inside the cluster. It renders authn's `spec.tlsCA` into the portal's OIDCConfig and those of `publicClients[]`. Unset, the render is unchanged. It needs authn and authn-crds 0.93.0 or later. Refused at render: an OIDCConfig kind without the field, and `tlsCA` together with an `http` address. The release now has notes: they warn about an `http` `discoveryUrl` and say what `tlsCA` needs. The complete set-up with the keycloak chart and krateo-private-ca is in [usage](usage.md#in-cluster). **tests**: `hack/check-tls-ca.py`, `hack/e2e/internal-address.sh`.

**going back**: remove `discoveryUrl` and `tlsCA` together before you go back to a version without `tlsCA`.

## 2026-12-31 — 0.36.0: `peopleClient`

`peopleClient` (off by default): a client that reads people, identity providers and clients. Confidential, service account only, with exactly `view-users`, `view-identity-providers` and `view-clients` of `realm-management` and the default scope `kc-admin-api`. It only reads: a role can be left out, any other role or another `roleClientId` is refused. With it off the render is unchanged. It needs Keycloak 26.8.0 or later.

## 2026-12-31 — 0.35.0: `realm.privacyNotice`

`realm.privacyNotice` (`enabled`, `defaultLanguage`, `urls`; unset by default): an installation can show a link to its privacy notice on the sign-in pages, one https address per language. It renders the realm attribute `krateoPrivacyNotice`, which the login theme `krateo` reads from version 0.4.0 on; an older theme shows no link. `enabled: false` takes the link away again. Unset renders what it did before. **tests**: `hack/check-privacy-notice.py`.

**going back**: set `enabled: false` and apply it before you go back to a version without this setting. Otherwise the link stays on the sign-in pages.

## 2026-12-31 — 0.35.0: `groupsClosedToIdentityProviders`

Groups that no outside provider's mapper may lead into can be listed (names or full paths of declared groups; empty by default, so nothing changes). A mapper of `identityProviders[].mappers` that leads into a listed group or below it, through `group` or `config.group`, makes the render fail, naming the provider, the mapper and the group. An entry that `groups[]` does not declare fails the render too. It looks at the mappers in the values only, not at mappers made by hand in Keycloak, and not at roles. Use it together with `groupsFullPath` `true`.

## 2026-12-31 — 0.35.0: new defaults: usernames, device grant and CIBA, invitations

**upgrade note.** Five things change for an existing installation that sets nothing new:

1. `realm.editUsernameAllowed` is `false` by default: people cannot change their own username. To allow it set `true`. Where it was switched on by hand and is to stay on, write `true` before the upgrade. In a Helm values file, `null` keeps what the realm holds, as before; in a composition say `true` or `false`, whichever the realm is to have, because `kubectl apply` does not keep an empty value.
2. The OAuth 2.0 device grant and CIBA are off on every client the chart makes. No client entry has a setting for them.
3. The email-actions client has a base URL, its first redirect URI, when that is an absolute `http` or `https` address. No setting leaves it out.
4. With `stepUpLadder.enabled`, the `CONFIGURE_TOTP` required action (the code app) has priority 58 instead of 10, after the password action: a person who has to do both is asked for the password first. No setting keeps the earlier order.
5. With `agentRegistration.enabled`, keycloak-config-kog 0.36.0 or later is needed. With an older one the render is refused, naming that version, and nothing changes: update the provider first.

**needs**: keycloak-config-kog 0.30.0 or later. Where the installed `KeycloakRealm` kind has no `editUsernameAllowed` the render says so and creates nothing: update the provider to 0.30.0 or later first (in a Helm values file, `realm.editUsernameAllowed: null` leaves the field out).

## 2026-12-31 — 0.35.0: `agentRegistration.trustedClientHosts`

Extra hosts a registering client may name as its website and logo, next to `127.0.0.1` (empty by default). A second executor in the client profile keeps every other address on `127.0.0.1`.

**needs**: with `agentRegistration.enabled` this version needs keycloak-config-kog 0.36.0 or later, with or without extra hosts: the client profile names `frontChannelLogoutUrl`. Where the installed `KeycloakClientProfiles` kind does not accept it the render says so and creates nothing. Update the provider first, then this chart; going back, this chart first, then the provider.

## 2026-12-31 — 0.35.0: `users[].lifecycle`

`users[].lifecycle: Active | Deactivated` renders one identity-lifecycle `UserLifecycle` with that state; left out, none. `deactivated: true` stays as an alias for `Deactivated`, and is refused together with `lifecycle: Active`. After `Deactivated`, set `Active` first, then remove the line. Every wrong `users[]` entry is now named in one message.

**tests**: helm-unittest in `helm/krateo-keycloak-realm/tests/` (not in the package).

## 2026-12-29 — 0.34.2: text fields are checked and quoted

Text fields are checked and quoted: names, Secret keys, client ids and URLs have a pattern and a maximum length in `values.schema.json`, and the templates quote every text or write its list as JSON. A text that YAML cannot carry (a control character) stops the render, naming its key. The rendered objects are unchanged. **tests**: `hack/check-text-fields.py`; the gates that compare a render with an earlier one compare the objects, not the text (`hack/_norm.py`).

## 2026-12-25 — 0.34.0: the code is asked once in a sign-in that gives it

**secondFactor**: with `secondFactor.enabled` and the levels flow together (`stepUpLadder.realmFlow`), a person who gives the code or key in the same sign-in is asked for it once. Level 2 gets a third CONDITIONAL sub-flow `<level 2>-given`, placed before `have` (the condition "sub-flow executed" on the block's `have` sub-flow, then `allow-access-authenticator`; it waits for its two steps), and the level 2 `have` sub-flow gets the opposite condition on `<level 2>-given` (a flow that is missing, disabled or not successful counts as not executed, so `have` still asks while `given` is being written at an upgrade), `setup` a condition that no code or key was used in the sign-in. Nothing else changes: a sign-in that did not give the code is still asked at level 2, and every render without the block is the same as before. `hack/check-one-code.py` guards the shape and `hack/e2e/one-code.sh` is the end-to-end leg.

## 2026-12-25 — 0.33.2: the set-up part of level 2 asks for the key first

**sign-in levels**: the set-up part of level 2 (the part for a person with neither a code app nor a key) is now one required sub-flow with two alternatives: the key, and then a sub-flow with the code form, whose set-up is offered to a person with neither. A person who has a key is asked for it there as well. No setting is added; the render with `stepUpLadder.realmFlow` off is unchanged. The earlier code form step of that part stays in the flow as DISABLED.

**needs**: with `stepUpLadder.realmFlow` on this version needs keycloak-config-kog 0.31.0 or later (the set-up part of level 2 waits for its steps); the render says so ("Install keycloak-config-kog >= 0.31.0 first") where the installed `KeycloakAuthenticationExecution` kind has no `waitFor`, and creates nothing. Update the provider first; going back, this chart first. With `realmFlow` off nothing changes.

**tests**: `hack/e2e/existing-accounts.py` has a new row `x`: the same person, with one address, signs in for the first time through the OIDC provider and then through the SAML provider, and the other way round; with `existingAccounts: refuse` the second sign-in is refused (HTTP 409, `federated_identity_account_exists`), the first account stays unchanged with one linked provider, and the person gets in again through the first provider. Arms R and P; the default rows of `existing-accounts-cases.sh` stay `a b c d`. Row `d` now runs in arm P too: a name at the provider that is an existing address gets an account of its own under the prefixed name (existing account unchanged, no link, no mail to it); a prefixed name equal to an existing address, and an outside address equal to an existing name that looks like an address, are refused.

## 2026-12-26 — 0.33.1: a deletion policy for the groups service's client and identity-lifecycle's client

`groupsClient.deletionPolicy` and `identityLifecycle.deletionPolicy` (`""` by default, `orphan`, `delete`), like `eventsReaderClient.deletionPolicy`: with `delete` set while the client is on, switching it off deletes that one client in Keycloak and nothing else. The steps are in docs/configuration.md. Unset renders byte for byte as before. **tests**: `hack/check-client-deletion-policy.py`; `hack/e2e/admin-api-scope.sh` goes from the published 0.32.0 straight to this chart, switches the groups client off with `orphan` (it stays and gets a token) and with `delete` (it is gone; the realm, the portal client, the person, the group and the provider are the same as before), removes its Secret, and switches it on again; the same with `delete` for identity-lifecycle's client. The workflows install one fixed Helm version (4.3.3).

## 2026-12-24 — 0.33.0: a minimum sign-in level for a client, signing out at the provider

### `clients[].stepUp`: a client can ask for a minimum sign-in level

`clients[].stepUp: {acr}` (off by default) gives a confidential client the attribute `minimum.acr.value` and binds it to the ladder's flow, so every request for it is raised to that level, also from a signed-in browser, and the second factor is asked at the client's own sign-in. The same render switches the client's device and CIBA sign-ins off. To take it off, first `stepUp: {acr: ""}` (removes the minimum, no binding), then leave it out. Refused at render, each with one sentence: `stepUp` without `stepUpLadder.enabled`, an `acr` that is not in `realm.attributes["acr.loa.map"]`, an `acr` that is not level 2, an empty `stepUp`. Needs keycloak-config-kog >= 0.19.0. Without `stepUp` the render is byte for byte what it was (`hack/check-client-step-up.py`). The cases are in `hack/e2e/public-clients.sh`.

### `oidcConfig.providerSignOut`: signing out of the portal ends the session at the provider

`oidcConfig.providerSignOut.sessions` (`Current`, the only value; also `publicClients[].oidcConfig.providerSignOut`) passes authn's `spec.providerSignOut` to the OIDCConfig. Unset renders nothing. Needs authn-crds >= 0.94.0: where the installed OIDCConfig CRD lacks the field the render fails, naming the key. Gate: `hack/check-provider-sign-out.py`.

## 2026-12-24 — 0.32.0: sign-in languages, what a first sign-in through an outside provider does, more stored events, the events reader client

### Breaking: `secondFactor.upstreams` is not available together with `secondFactor.enabled`

`secondFactor.enabled: true` with a non-empty `secondFactor.upstreams` now stops at render: "secondFactor.upstreams is not available together with secondFactor.enabled in this version: leave upstreams empty". `upstreams` with `enabled: false` renders as before.

**Breaking.** A release that sets both stops at render. **What to do:** set `secondFactor.upstreams: []` (every sign-in through such a provider then gets the realm's own second factor like any other), or keep `secondFactor.enabled: false`. The refusal is one named check (`kr.checkSecondFactorUpstreams` in `_helpers.tpl`); `hack/check-second-factor.py` expects it.

### Breaking: Every outside provider says what its first sign-in does

A provider of `identityProviders[]` now sets `existingAccounts: refuse` or `firstBrokerLoginFlowAlias` (a flow of your own choosing; Keycloak's own is `first broker login`). With neither, the render stops with a sentence that names both. Both together are refused, as before. No new key.

**Breaking.** A release with a provider that sets neither stops at render. The line `firstBrokerLoginFlowAlias: first broker login` keeps what the release does today: a provider that names none uses the realm's first broker login flow, which is Keycloak's own `first broker login` unless the realm was changed, and the line names that flow. `hack/e2e/existing-accounts.sh` updates from the published chart to this one with only that line added and compares the answers.

**`existingAccounts: refuse` on a provider that is already in use: in this order.** (1) `enabled: false` on the provider; its `firstBrokerLoginFlowAlias` stays (a provider that names none so far gets `first broker login`, see above). (2) Wait: the lifespan of the realm's confirmation mail plus the lifespan of actions a person asks for, plus 10 minutes, and never less than 21 minutes (Keycloak's defaults are 5 minutes each; a realm that sets `actionTokenGeneratedByUserLifespan`, or its value for `idp-verify-account-via-email`, waits longer). (3) Set `existingAccounts: refuse` in place of `firstBrokerLoginFlowAlias`. (4) `enabled: true`. A first sign-in that began before the change is finished the way it began, and the wait lets those run out. People who are already linked can't use the provider while it is off, and sign in as before afterwards. A new provider sets the key from the start and needs no wait. The new flow is in place when the execution whose name ends in `<realm name>-fs-create` is Ready.

### The default `realm.events.types` grows by ten types

The stored event types of a realm that does not set `realm.events.types` go from 25 to 35. They come with the update whenever `realm.events.enabled` is on (the default), with or without `eventsReaderClient`:

- **Failures of a sign-in through an outside provider:** `IDENTITY_PROVIDER_LOGIN_ERROR`, `IDENTITY_PROVIDER_FIRST_LOGIN_ERROR`, `IDENTITY_PROVIDER_POST_LOGIN_ERROR`, `IDENTITY_PROVIDER_RESPONSE_ERROR`. Failures only: they are the only event of a refused attempt.
- **Linking:** `FEDERATED_IDENTITY_LINK`, `FEDERATED_IDENTITY_LINK_ERROR`, `FEDERATED_IDENTITY_OVERRIDE_LINK`, `REMOVE_FEDERATED_IDENTITY`. A few events when a person links or unlinks an outside provider.
- **Account creation:** `REGISTER`, `REGISTER_ERROR`. One per new account and one per failed attempt at the registration form.

Nothing is removed from the list, and nothing else in the realm changes (`hack/e2e/languages.sh` compares the realm before and after the update and expects exactly these ten). Whoever wants the shorter list sets `realm.events.types` themselves; a list that is set is never changed. The release before renders the shorter list.

### `eventsReaderClient`: the client of identity-lifecycle's identity provider events reader

`eventsReaderClient` (`enabled` false by default, `clientId` `identity-lifecycle-events`, `secret` `identity-lifecycle-events-idp` / `clientSecret`, `roleClientId` `realm-management`, `roles` `view-events` and `view-users`, `extraDefaultClientScopes` `[kc-admin-api]`, `deletionPolicy` `""`), built by the same template as `identityLifecycle`'s and `groupsClient`'s. The reader (`identity-lifecycle events`) writes the realm's stored user events as audit records. With the key on the render is refused unless `realm.events.enabled` is true and `realm.events.types` holds every type the reader writes a record for (the default list does). The default list of stored event types has every type the reader writes a record for; the ten types this release adds to it are in the section above, and they come with the update whether the reader is on or not. With the client off, its own objects render byte for byte as before; the events list is the one thing that differs.

**Switching it off.** The client, its role mapping and its default scope leave the cluster; the Secret, its generator and its `ExternalSecret` stay. With the chart's default `deletionPolicy: orphan` the client stays in Keycloak with its rights and its token still works. `eventsReaderClient.deletionPolicy` (`""` default = the chart's, `orphan` or `delete`) is the client's own policy and reaches only its three objects: to remove the client in Keycloak as well, set it to `delete` while the client is still on, then switch it off. On again adopts the same client and leaves the Secret unchanged. `hack/e2e/admin-api-scope.sh` measures all four states.

**Why view-users.** The reader names a person by looking the account up by id; Keycloak's `GET /users/{id}` needs `view-users` or `manage-users` (`query-users` alone is refused). Both roles are required by the render.

**Needs.** keycloak-config-kog >= 0.8.0 (>= 0.26.0 for the scope). Gate: `hack/check-events-reader-client.py`.

### `realm.internationalization` and `graphics.displayNameKey`: sign-in pages and mails in more than one language

`realm.internationalization` (`enabled`, `supportedLocales`, `defaultLocale`) renders `internationalizationEnabled`, `supportedLocales` and `defaultLocale` into the KeycloakRealm, each only when set; unset renders what it did (`hack/check-internationalization.py` compares byte for byte with the merge base). `oidcConfig.graphics.displayNameKey` and the same key of a listed public client's `oidcConfig.graphics` reach the OIDCConfig only when set.
**Run end to end.** `hack/e2e/languages.sh` (workflow `e2e-languages`) sets the languages through this chart and keycloak-config-kog and reads the sign-in page in a real browser: the update from the published chart with no languages leaves the realm in Keycloak identical apart from the event types this release adds (exactly those), and the `KeycloakRealm` object gains only those and `editUsernameAllowed: false`, the languages arrive exactly as set, the page is Italian with `ui_locales`, with `Accept-Language` and as `defaultLocale`, a language taken out of the list goes, the keys taken out of the values leave the realm as it was, the refusal names the release where the installed KeycloakRealm lacks `supportedLocales`, and the way back to the published chart keeps what the realm held, languages on or off. Pages only; no mail is read.

**Checks.** `enabled: true` without a locale, a `defaultLocale` that is not in the list, a locale listed twice and a malformed code each fail the render with a plain sentence. `supportedLocales` is refused where the installed KeycloakRealm CRD lacks it, `displayNameKey` where the OIDCConfig CRD lacks it (an older CRD would drop them silently). The keycloak-config-kog release that declares `supportedLocales` is written in one place, `kr.kogSupportedLocalesFloor`.
**Needs.** A keycloak-config-kog whose KeycloakRealm declares `supportedLocales` (0.32.0); the texts of a second language come from the Keycloak theme, not from this chart.

## 2026-12-23 — 0.31.0: `identityProviders[].existingAccounts`: a first sign-in never links to an existing account

**What.** New optional key per provider, the only value `refuse` (unset renders exactly what it did, `hack/check-existing-accounts.py` compares byte for byte with the merge base). The chart renders one first sign-in flow of its own, `first-sign-in-new-account`, once for every provider that sets it: `idp-create-user-if-unique` (REQUIRED, the only step; name, address and the other details come from the provider). With that step REQUIRED, Keycloak answers a name or an address that belongs to an existing account with an error page and creates and links nothing. The flow has no step that confirms, verifies or links. The provider names it in `firstBrokerLoginFlowAlias`; the two keys together are refused, and so is an alias another flow of the chart already has.

**Needs.** keycloak-config-kog 0.26.0 (the chart's floor); the render names the kind where it is not served. Works with and without `stepUpLadder.realmFlow` and `secondFactor`, whose flows are unchanged.

**Examples.** The commented provider example now shows `trustEmail: false`, `syncMode: IMPORT` on the provider and `FORCE` on the group mappers, and says what each does.

**Upgrading.** Switching the key on points the provider at the new flow once it exists (Keycloak refuses a flow that is not there); people already linked sign in as before. Switching it off removes the flow after the provider stops naming it. On a provider that is already in use, follow the order under `existingAccounts` in docs/configuration.md.

## 2026-12-23 — 0.31.0: `accountLinking.selfService` and a render check for the alias prefix

**What.** New realm-wide key `accountLinking.selfService` (null renders nothing; false disables Keycloak's required action `idp_link`, so a signed-in person cannot add a provider to their own account; true enables it). One orphaned `KeycloakRequiredAction` with Keycloak's own name and priority. The render also refuses a provider whose alias plus a hyphen begins another provider's alias, and a `users[]` name that begins with such an alias and a hyphen, but only where a provider uses `${ALIAS}` in a user name mapper (the documented way to give people a local name that carries the provider's alias).

**Needs.** keycloak-config-kog >= 0.19.0 (`KeycloakRequiredAction`) for the key. Nothing for the check.

## 2026-12-23 — `e2e-second-factor`: a leg for authn's `secondFactor.requiredGroups`, and `hack/second-factor-count.sql`

The new leg `required groups` runs authn's list of groups that must prove a second factor against this chart's levels (`secondFactor.enabled` stays false), with the rows of a member with and without a code app, a group below a listed one, two listed groups, the way back, the wrong order (list on, `secondFactor.oidcConfig` off: 403 `SignInMethodNotAllowed`), the clients that do not go through authn, and security keys on and off again (docs/second-factor.md). `hack/second-factor-count.sql` counts, as numbers only, who in a group could give a second factor today; proven in the same leg.

## 2026-12-23 — 0.30.0: `secondFactor`: a code or a security key at every sign-in for the members of the given groups, in three switches

**Why.** Some people (for example the administrators) must give a second factor at every sign-in, in every way in, with the proof visible in the token (`amr`).

**What.** `secondFactor` (off by default; `docs/second-factor.md`), built into the one realm flow of `stepUpLadder.realmFlow`: `amr.enabled` (reference values on the steps that prove a factor), `oidcConfig.enabled` (`spec.secondFactor` in every OIDCConfig) and `enabled` (the block for the groups, the direct grant flow, a post broker login flow per identity provider). Each switch is refused without the one before it; `enabled` also needs `resetCredentials.disableOtpReset` and `forceLogin` both true. There is one realm browser binding (never two on one field); every binding carries `waitFor`, and so does the block itself (it stays switched off in Keycloak until its own steps are there). `oidcConfig.stepUp` (`Record` or `Require`) says what authn does with a step-up whose token proves no factor.

**Needs.** Switch 1: nothing newer than before (from 0.33.2 on, `stepUpLadder.realmFlow` itself needs keycloak-config-kog 0.31.0 or later). Switch 2: authn-crds newer than 0.81.0, and 0.88.0 or later for `oidcConfig.stepUp`. Switch 3: keycloak-config-kog 0.31.0 or later. The render refuses each switch, with the reason, where the installed CRD lacks the field.

**Upgrading.** All switches off, the render is the previous release's (`hack/check-second-factor.py`). Roll the switches one after the other, each after the previous one is Ready (1 and 2 may go together with `stepUp: Record`); back out in the opposite order. Backing out switch 1 leaves the reference values on the existing steps; they have no effect without the mapper.

## 2026-12-23 — `hack/admin-roles.sql`: who holds administration rights in a realm

A read-only query for Keycloak's database, numbers only: administration roles on a named group, on groups, on people, on programs and in the default role, whether fine-grained admin
permissions are on, and the number of people in `master`. The chart gives such roles to programs only, and nothing compares the roles of groups and people with a declaration. Proven in `e2e-admin-api-scope`, with each kind given by hand as the control.

## 2026-12-23 — 0.30.0: `parentClient.baseUrl`: a way back to the portal from Keycloak's pages

New value, empty by default (nothing rendered). With the portal's address in it, Keycloak's error and information pages link back to it, while Keycloak still knows which client the person came from (not once the sign-in's cookies are gone).

## 2026-12-23 — 0.29.0: people from an identity provider reach level 2

**What.** With `stepUpLadder.realmFlow`, every `identityProviders[]` entry gets `postBrokerLoginFlowAlias: <realmFlowAlias>-after-provider`, and that flow is rendered: the sign-in at the provider
counts as level 1, and level 2 is code or key, or the set-up of a code app. Before, a person without a password in the realm was shown a password form for a critical action and could not go on.
**Changes an existing realm** that has both `realmFlow` and a provider: one flow with its steps is new, and each provider gets the one field. Needs no new value. Proven with keycloak-upstream-realm's `e2e-brokered-signin`.

## 2026-12-23 — 0.28.0: `realm.bruteForce.preset`: one named set of brute-force values

**What.** `realm.bruteForce.preset` (`""` by default, enum `""` and `standard`) expands to `enabled: true`, `failureFactor: 10`, `waitIncrementSeconds: 300`,
`maxFailureWaitSeconds: 900`, `permanentLockout: false` in `kr.realmSecurity`. Keys set explicitly override the preset; an explicit `enabled: false` wins and
the preset then renders nothing. **The default render does not change** (unset stays unset). The schema stays closed, no conditionals; an unknown value is refused
by the enum. `hack/check-realm-security.py` proves unset, `""`, preset alone, preset plus one explicit key, preset plus `enabled: false` and the refusal; the step T7 of
`e2e-fresh-full-path` proves the preset alone and the preset with `failureFactor` on top against a real Keycloak. The behaviour of the setting is measured and written in `configuration.md`.
Release text: a finished "Forgot password?" lifts a pause only when `resetCredentials.forceLogin` is not `true`; with it, the new password is set and refused until the pause is over, so lift it by waiting or with the console switch "Temporarily locked".

**Why a preset and not a changed default.** An upgrade without explicit values would switch the pause on in every existing realm, including accounts that programs sign
in with, which fail more often than people; a paused account cannot sign in even with the right password and the page does not say so.
**Why no "new installation" detection in the chart.** `.Release.IsInstall` is true only for the first install, so the next upgrade would render nothing and the
declaration would disappear; `lookup` returns nothing under `helm template` and GitOps renderers, so those would apply the preset to existing installations. A value set
by the installer for new installations is visible and stays on upgrade. Changing the default itself belongs to a major release marked as breaking.

## 2026-12-22 — 0.27.0: `realm.editUsernameAllowed`: whether users may change their own username

**What.** `realm.editUsernameAllowed` (default unset) renders `KeycloakRealm.spec.editUsernameAllowed`, Keycloak's "Edit username" setting: unset renders
nothing, `false` and `true` are declarations that are put back at the next poll if changed in the console. **The default render does not change.** The
field exists only in keycloak-config-kog >= 0.30.0, so where the value is set the render looks the installed CRD up and fails, naming the version,
if the field is not declared (an older CRD would prune it silently); `helm template` has no cluster and renders it. `hack/check-realm-themes.py` (lint) proves
unset, false and true and the refusal against fake CRDs; the step T6 of `e2e-fresh-full-path` proves them against a real Keycloak (unset leaves a value set
in the console alone across an update, false and true arrive) and the refusal against the live CRD without the field.

## 2026-12-22 — 0.27.0: `realm.accountTheme`

**What.** A string value, `""` by default, rendered into the KeycloakRealm as `spec.accountTheme` only when non-empty (same as `loginTheme` and
`emailTheme`), so Keycloak keeps its own value otherwise. The field exists only in keycloak-config-kog >= 0.28.0; an older CRD would prune it silently, so the render looks the installed CRD up and fails, naming the
key and the fix. `helm template` cannot look anything up and renders it. The default render is unchanged. `hack/check-realm-themes.py` (lint) proves
the default, the set value, the refusal where the CRD lacks the field, and that a CRD declaring it passes.

## 2026-12-22 — 0.26.0: `users[].generatedPassword`: a password made in the cluster for an account a program signs in with

**Why.** `users[]` renders no credentials (a person sets a password by mail), but a program's account (a monitoring check that signs in through the browser pages and only reads) has no mailbox and no person.

**What.** `users[].generatedPassword` (`enabled` false by default, `length`, `generation`, `rotateEvery`, `secretName`) renders External Secrets' Password generators (one per character class), one `ExternalSecret` and `spec.credentials[]` on the `KeycloakUser` (a `valueSecretRef`, `applyOn: always`, `temporary: false`). The Secret (`<KeycloakUser name>-password` by default; keys `username` and `password`; label `krateo.io/generated-password`) is the one the consumer reads, and it keeps its name through rotations. The password satisfies `realm.passwordPolicy` (length and classes derived from it; at least one lower-case, one upper-case, one digit and one symbol are guaranteed, not likely; the render refuses what cannot be satisfied and says that `extra` is not checked apart from `maxLength(N)`). `rotateEvery` regenerates it by itself (at most half of `expireDays`); `generation` forces a new one. Details, what happens at expiry, for an account that already exists and when it is switched off: `docs/configuration.md`.

**Upgrading.** Nothing renders differently with it off: the default render is byte for byte origin/main's (`hack/check-generated-password.py`), and an installation from chart 0.22.0's values upgrades without `--reuse-values` (the end-to-end test does it). New keys are declared in `values.schema.json` (closed: `additionalProperties: false`, bounds, no conditionals); the installer's closed schema needs the same node.

**Checks.** `hack/check-generated-password.py` in lint (default render, the credential by reference, the five generators and every class's count over a matrix of policies, an `ExternalSecret` that depends on `generation` and `rotateEvery` only, every refusal); `hack/e2e/generated-password.sh` (`e2e-generated-password`): Keycloak 26.8.3, keycloak-config-kog 0.27.0, External Secrets 2.15.0, real browser and password-grant sign-ins before and after a rotation, an expired password, an account that already has one, the option switched off and on, and a search for any password in values, objects, events and logs with a positive control.

**Not changed, and why.** The expired-password required action cannot be cleared by this chart (the KOG treats `requiredActions` as create-only), and the KOG re-sends the current Secret value on every update of the `KeycloakUser` (`applyOn` has only `always` and `create`): both are documented, and a KOG option that sends a credential only when its Secret changed would remove the second.

## 2026-12-22 — 0.25.0: `stepUpLadder.realmFlow`: the realm's sign-in flow records levels

**Why.** Keycloak asks for the existing factor before a factor is added or removed when the sign-in flow records levels. With levels in the realm's own flow too, it does so whichever client the person came through.

**What.** `stepUpLadder.realmFlow` (off by default; `docs/realm-flow.md`): a realm browser flow with level 1 (password, the standard "Conditional 2FA") and level 2 last (code or key), bound by `KeycloakRealmFlowBinding` with a `waitFor` computed from the rendered tree; the portal's flow as a new `<flowAlias>-levels` flow with the same level 2; the unused credential actions disabled; `stepUpLadder.realmFlowSecurityKeys` (off by default) enables `webauthn-register` once every client of the old step-up flow is bound to the new one (`hack/check-old-flow-clients.py` counts them). A later release removes the old flow, so a client created from an old template fails visibly instead of going on without protection.

**Upgrading.** Off, the render is byte-identical to the previous release (`hack/check-realm-flow.py`). On needs a keycloak-config-kog that serves `KeycloakRealmFlowBinding` with `spec.waitFor`.

## 2026-12-22 — 0.24.0: `resetCredentials`: the "Forgot password?" mail sets a new password only

**Why.** Keycloak's standard "Forgot password?" flow (the built-in flow `reset credentials`) lets the emailed link also reset or add a code app (the step `Reset OTP`) and sign the person in. Some installations want the mail to do one thing: set a new password, after which the person signs in with it and with their existing code app. Measured on Keycloak 26.8.3 (`hack/e2e/reset-password.sh`).

**What.** `resetCredentials` has two three-state keys, both `null` by default (nothing rendered, Keycloak's flow untouched):
- `disableOtpReset`: `true` sets the sub-flow `Reset - Conditional OTP` of `reset credentials` to DISABLED for everybody, so the mail sets a new password only; `false` writes Keycloak's original state (CONDITIONAL) back.
- `forceLogin`: `true` sets the config `force-login` of the step `Send Reset Email` (`reset-credential-email`): after the link the person is not signed in; they sign in with the new password and, where one is asked for, their existing code app; `false` writes Keycloak's original behaviour back.

Each is one `KeycloakAuthenticationExecution` that ADOPTS the existing built-in step by (realm, flow, provider or alias): no priority is declared, so the controller never deletes and recreates it, and the deletion policy is `orphan` whatever `deletionPolicy` says, so a custom resource never deletes a built-in step. An orphaned object leaves Keycloak's step as it is, so removing a key from your values does NOT undo the setting; set `false`. The schema is closed (booleans or null only); `hack/check-reset-credentials.py` in lint.

**A lost code app.** With `disableOtpReset: true` a person who lost their code app cannot reset it by mail: an administrator removes it. Recommended together with `stepUpLadder`.

**Events.** The default `realm.events.types` now also records `REMOVE_CREDENTIAL` and `REMOVE_CREDENTIAL_ERROR` (a person removes a code app of their own; an administrator's removal is in the admin events). Set `realm.events.types` explicitly to keep a shorter list.

**Upgrading.** With both keys unset the render is byte-identical to 0.23.0 except for the two new default event types. `forceLogin: true` works with keycloak-config-kog 0.27.0; `forceLogin: false` after `true` needs a KOG that compares authenticator config values (krateo-blueprints/keycloak-provider-kog#158) and is refused at render against an older CRD.

**Proof.** `hack/e2e/reset-password.sh` (workflow `e2e-reset-password`), real Chromium and real mails on Keycloak 26.8.3.

## 2026-12-22 — 0.23.0: `groupsClient`: the client of identity-lifecycle's groups service; a correction about mappers and missing groups

**Why.** identity-lifecycle's groups service (the portal's group management) calls Keycloak's admin API with a client of its own, which this chart should declare like identity-lifecycle's.

**What.** `groupsClient` (`enabled` false by default, `clientId` `identity-lifecycle-groups`, `secret` `identity-lifecycle-groups-idp` / `clientSecret`, `roleClientId` `realm-management`, `roles` `manage-users` and `view-identity-providers`, `extraDefaultClientScopes` `[kc-admin-api]`): the same template as `identityLifecycle`'s client (now one helper, `kr.serviceAccountClient`), so a confidential, service-account-only client, a generated Secret, exactly those roles and the default scope. The Configurations it needs are rendered once even when both clients are on. `view-users` and `query-groups` are not needed: `manage-users` covers the reads.

**Upgrading.** Nothing renders differently with it off: the default render, and the render with `identityLifecycle` on in every combination checked (agent requests, no scope, users with groups, ide and hermes clients), is byte-identical to 0.22.0. The only changed text is the refusal messages of `identityLifecycle.secret`/`roles`/`extraDefaultClientScopes` ("the Secret its owner mounts").

**Correction.** The README, `values.yaml` and `docs/configuration.md` said a mapper whose group does not exist makes sign-ins through it fail. Measured on Keycloak 26.6.3 and 26.8.3: the sign-in works, Keycloak logs one warning ("Unable to find group by path ... referenced by mapper") and skips the mapper, and the person does not get that group; creating the group heals it at the next sign-in. The entries below that say otherwise were true to what we believed then and are left as written.

**Checks.** `hack/check-groups-client.py` (defaults, shape, both clients together, refusals, closed schema with bounds) in lint; an arm of `hack/e2e/admin-api-scope.sh` that uses the client's own token.

## 2026-12-21 — 0.22.0: `realm.smtp.credentialsSecret.externalSecret`: an optional ExternalSecret for the SMTP Secret

**Why.** `realm.smtp.credentialsSecret` names a Secret somebody had to create by hand before the first install.

**What.** `realm.smtp.credentialsSecret.externalSecret` (`enabled` false by default, `refreshInterval` 1h, `secretStoreRef {kind, name}`, remote `username`, `password` (basic) or `clientSecret` (token), each `{key, property}`) renders ONE `ExternalSecret` (`external-secrets.io/v1`) named like the Secret: `creationPolicy: Owner`, `helm.sh/resource-policy: keep` (identity-lifecycle reads the same Secret), the username under `userKey` and only the secret the `authType` uses. Refused, naming the key path: without `realm.smtp.enabled`, with `auth` not `"true"`, an empty store name, a missing remote key, a cluster not serving the kind. The schema nodes are closed with `maxLength` on every string. A hand-made Secret of the same name is taken over in place (docs/usage.md).

**Upgrading.** Nothing renders differently with it off (default). A rotation of the remote value updates the Secret in place, which the controller does not pick up (oasgen-provider#598): rotate by changing `credentialsSecret.name`.

**Checks.** `hack/check-smtp-external-secret.py` (renders, refusals, schema bounds) in lint; an arm of `hack/e2e/stepup-ladder.sh` (ESO 2.15.0, kubernetes provider): from nothing the Secret appears with the right keys and the realm is Ready; a hand-made Secret with other values is taken over (same UID, new values, owner reference set, realm still Ready).

## 2026-12-21 — 0.22.0: `realm.smtp.token.scope` has no default (was a Microsoft URL)

**Why.** The default `https://outlook.office365.com/.default` was one mail provider's scope in a provider-neutral chart; any other provider's token mode would silently send Microsoft's scope.

**What.** `realm.smtp.token.scope` now defaults to `""` and is required when `realm.smtp.enabled` and `authType` is `token`; the render is refused, naming `realm.smtp.token.scope`. (`token.url` and `token.clientId` were already required the same way.) `examples/microsoft-365` sets the Microsoft scope explicitly. Also corrects a stale comment: since 0.20.0 `groups[].children` creates subgroups (values.yaml, README, docs/configuration.md).

**Upgrading.** Breaking only for token-auth users who relied on the old default: set `realm.smtp.token.scope`. Values carried from earlier releases state the old default explicitly and keep rendering unchanged, and `--reuse-values` carries the stored scope (`hack/check-smtp-scope.py` renders 0.21.0's values.yaml plus token auth and checks the scope it carries, and fails on a chart with the old default put back). The default render (smtp off) is byte-identical to origin/main.

## 2026-12-21 — `identityProviders[].mappers[].includeAncestors`

**Why.** Consumers match group strings exactly (RBAC Group subjects, deny lists, authn `allowedGroups`), so a brokered user mapped into `/tenants/test`
must also be an explicit member of `/tenants`. Writing that mapper by hand duplicates the team list and drifts. One generated mapper is one source (no drift) and fails closed (a source removed
from values drops its value from the ancestor). Mappers on one group OR together in Keycloak 26 (`AbstractClaimToGroupMapper.updateBrokeredUser` skips a
group another mapper assigned), so a declared mapper on a generated ancestor would be a second, hidden path into it and is refused.

**What.** `includeAncestors` (boolean, default `false`) on an `oidc-` or `saml-advanced-group-idp-mapper` renders, per provider and ancestor, ONE extra mapper
(`ancestor-<groupName>`, regex `^(v1|v2|...)$` of the sources' values, sorted, deduplicated, `regexQuoteMeta`-escaped), generated from the same mapper list. Refused,
naming `identityProviders[i].mappers[j].includeAncestors`: another type, a group of depth 1, not exactly one claims/attributes pair, `regex: true`, sources
sharing an ancestor that disagree on type, key or syncMode, a name collision, a declared mapper on the ancestor. The canonical `groupName` helper
(docs/groups-full-path.md) is now also in this chart.

**Upgrading.** Nothing renders differently without the key (`hack/check-include-ancestors.py` compares with origin/main, with a positive control; `hack/e2e/idp-include-ancestors.sh` signs users in through a real upstream realm).

## 2026-12-20 — `publicClients[]`: public clients for native and command-line apps

**Why.** A native or command-line app signs users in through the system browser (authorization code + PKCE, a loopback redirect) and needs
the same identity the portal gets: the `groups` claim, `preferred_username`, `acr`, and the step-up ladder.

**What.** `publicClients[]` (default `[]`) renders one public `KeycloakClient` per entry through `kr.signInClientSpec`, the helper the portal client now
renders through too, so flags, PKCE, scopes and the `groups` mapper cannot drift. Exact redirect URIs only (a wildcard is refused), no web origins by default.
`stepUp: true` adds a `KeycloakClientFlowBinding` of the ladder's flow; `oidcConfig` adds an authn `OIDCConfig` (portal's issuer and discovery URL,
no secret, the portal's allowed groups unless overridden, `listed: false` by default). The allowed-groups derivation and the `stepUp` validation moved
into helpers shared with the portal's OIDCConfig (`kr.allowedGroups`, `kr.checkStepUp`), with unchanged output and messages.

**Upgrading.** Nothing renders differently with `publicClients: []` (gated against the previous release by `hack/check-public-clients.py`).
`oidcConfig.listed` needs authn-crds >= 0.63.0. The keycloak-config-kog floor is unchanged: every kind it renders (`KeycloakClient`,
`KeycloakClientFlowBinding`) is already served by 0.26.0.

## 2026-12-20 — `groups[].children`: subgroups declared in values

**What.** `groups[].children` is a list of `{name, attributes?, children?}`, nested up to 6 levels below a top-level group. Each child renders one `KeycloakSubGroup` (keycloak-config-kog >= 0.27.0): `realm` is the chart's realm, `parent` the full path built from its ancestors, `name` the child. Empty by default: the default render is byte-identical to the release before (gated by `hack/check-group-children.py`, with a positive control).

**Render checks, naming the key path.** A `/` in a name, `.` or `..`, a duplicate sibling name, a `/` in the name of a group that has children, and `KeycloakSubGroupConfiguration` not served (the message names the kind and `keycloak-config-kog >= 0.27.0`). The `requires-keycloak-config-kog` annotation stays at `>= 0.26.0` (annotations cannot be conditional); the render check is what refuses an older KOG.

**Removal.** Every `KeycloakSubGroup` carries the chart's `deletionPolicy` annotation and `helm.sh/resource-policy: keep`. Removing a child from values therefore deletes nothing: helm leaves the object in the cluster (it is no longer managed by values) and the group stays in Keycloak. Deleting that object by hand also leaves the group while `deletionPolicy` is `orphan` (the default); only `deletionPolicy: delete` plus a deletion of the object deletes the Keycloak group, and Keycloak deletes the subgroup's own children with it. The `e2e-group-children` workflow proves each of these, on Keycloak 26.6.3 and 26.8.3.

**Schema.** The children shape is a chain of six `definitions` (`#/definitions/groupChildN`, each referencing the next), not a recursive `$ref` and not `$defs`: core-provider's crdgen resolves only `#/definitions/...`, and cuts a recursive `$ref` off at the second level with `items: {}`, which is not a structural CRD schema (measured). A seventh level is refused by the schema, naming the key path.

**Not here.** `users[].groups` still names top-level groups only; pointing it at a subgroup path is a follow-up.

## 2026-12-20 — `users[].deactivated`: the leaver, declaratively

**Why.** A person who leaves must lose access at once and stay out: the account disabled, their sessions ended, their group memberships and grants removed.
identity-lifecycle's `UserLifecycle` does that, but nothing rendered it from the realm's users.

**What.** `users[].deactivated` (default `false`): no `GroupMembership` is rendered for the user, and one `UserLifecycle` (`state: Deactivated`) is rendered with its `identityProvider`
derived from the chart's `identityLifecycle` values and `realm.name`, so nothing is repeated. It needs `identityLifecycle.enabled`, `baseURL` and the `UserLifecycle` kind served. The
`KeycloakUser` spec is deliberately unchanged: the KOG treats `enabled` as create-only (another owner may change it, and that owner is the `UserLifecycle`), so flipping it would only make
the CR report `Ready=False`. Dropping the entry removes the `UserLifecycle` and leaves the account disabled; re-enabling is outside the chart.

**Upgrading.** Nothing renders differently unless a user sets `deactivated` (gated against the previous release by `hack/check-user-deactivated.py`). The keycloak-config-kog floor is unchanged.

## 2026-12-19 — identity-lifecycle's client gets `kc-admin-api` (Keycloak >= 26.8.2)

**Why.** Keycloak 26.8.2 (CVE-2026-19688) enforces an audience and scope check on the Admin REST API: a token needs the built-in `kc-admin-api` scope,
which the migration gives only to `admin-cli` and `security-admin-console`. identity-lifecycle's service-account client (the only client this chart renders with
`serviceAccountsEnabled`) got 401 on every Admin API lookup.

**What.** `identityLifecycle.extraDefaultClientScopes` (default `[kc-admin-api]`) renders one `KeycloakClientDefaultClientScope` per entry
(keycloak-config-kog >= 0.26.0; `defaultClientScopes` on a client is create-only, so the client's own spec cannot carry it) and the Configuration they need.

**Upgrading.** Needs keycloak-config-kog >= 0.26.0 (the render fails naming it otherwise). On Keycloak < 26.8.2 set `[]`.

## 2026-12-19 — the release after 0.18.0: `users[]` usernames that are not label values or object names

**Bug.** `users[].groups` rendered the GroupMembership label `identity.krateo.io/user` with the raw username, and the KeycloakUser default object
name from `kr.objName`, which only lowercases and folds `_` and spaces. A username that is not a Kubernetes label value (an e-mail address has an `@`;
more than 63 characters is too long) made the apply fail (`metadata.labels: Invalid value`), and then **every later upgrade of the release failed until
the values were reverted**. The same class: an `@` in the default KeycloakUser name is an invalid object name.

**The contract (not invented here).** identity-lifecycle's leaver selects a user's GroupMemberships by the label `identity.krateo.io/user` with the
values `LabelForms(username)`: the raw username when it is a valid label value, and `usernames.Bounded(username, 56)` (plumbing `usernames/bounded.go`).
A hashed value must be accompanied by the annotation `identity.krateo.io/username` holding the raw username.

**What.** The label is the raw username when it is a valid label value (byte-identical to before), otherwise `Bounded(username, 56)` computed
byte for byte in `kr.usernameLabel` (a non-ASCII byte is one `-` each, cut to 42 bytes, `--` and 12 hex digits of sha256), and the GroupMembership then
carries `identity.krateo.io/username: <username>`. The KeycloakUser default name (`kr.userObjName`) is unchanged when the old computation is already a
valid DNS-1123 subdomain, so no existing user is renamed (a rename would leave the old object behind under `keep`: two CRs for one account); otherwise it is
folded to one and suffixed with `-` and 8 hex digits of sha256 over the raw `realm\0username`. A username whose bounded form still cannot be a label value
(it starts with a character outside `[a-z0-9]` once folded, e.g. `_svc` or an upper-case address) fails the render, naming it, instead of an apply error that
wedges the release. No new value, no schema change; the default render and every render whose usernames are label-safe are byte-identical to 0.18.0.

**Checked.** `hack/check-username-labels.py`: Python `Bounded` against plumbing's `bounded_test.go` vectors and vectors measured with the Go function on
multi-byte input; every rendered label value a valid label value and every name a valid DNS-1123 subdomain (label for GroupMembership); an awkward-name sweep;
byte-identity with 0.18.0; and a negative control, the same checks on the 0.18.0 chart, which must fail on the e-mail user's label (lint runs it as a step that
fails when the old chart passes). `e2e-users-adoption` gains a `tree` arm that installs this checkout through the composition controller and adopts an
e-mail-shaped user, checking the bounded label, the annotation and `kubectl get groupmemberships -l identity.krateo.io/user=<bounded>`; the `release` arm is the control.

## 2026-12-19 — 0.17.0: `identityLifecycle.enabled` renders the `KeycloakUserGroupMembershipConfiguration`

**Why.** identity-lifecycle 0.12.0's GroupMembership controller creates a `KeycloakUserGroupMembership` for every `GroupMembership`, each naming a
`KeycloakUserGroupMembershipConfiguration` by `groupMemberships.kog.configurationRef`. The chart rendered every other Configuration but not this one, so on
a real install every `KeycloakUserGroupMembership` failed on a missing Configuration.

**What.** With `identityLifecycle.enabled` the chart renders it: named `configuration.name`, in the release namespace, the same token reference and `keep`
policy as the others. `identityLifecycle.enabled` is the whole condition: `users[].groups`, the chart's only own GroupMembership source, already
refuses to render without it. The render fails, naming keycloak-config-kog >= 0.23.0 and the `--api-versions` string, when the cluster does not serve the
kind. No new value, no schema change.

**Checked.** `hack/check-ugm-configuration.py` (one Configuration with the control KeycloakUserConfiguration, the failure when not served, none when
identityLifecycle is off, a non-default `configuration.name`, `users[].groups` refused without identityLifecycle); every gate that renders with
identityLifecycle now serves the kind; `hack/check-user-groups.py` compares with 0.12.0 apart from the added Configuration.

## 2026-12-19 — 0.18.0: `identityProviders[]`, and `realm.passwordPolicy`, `realm.bruteForce` and `realm.sessions`

**identityProviders[]** (one item of this release). Upstream OIDC or SAML providers and their mappers come from values, rendered as `KeycloakIdentityProvider` and
`KeycloakIdentityProviderMapper` (empty renders nothing). The client secret is by reference only (`clientSecretRef` names a key of a Secret in the release
namespace; a `clientSecret` in `config` is refused). Providers and mappers always render `krateo.io/deletion-policy: delete`, whatever `deletionPolicy` says,
since they grant access. A mapper's full-path `group` must have its top group in `groups[]`, and subgroups must already exist in Keycloak (nothing here creates them).
Needs keycloak-config-kog >= 0.10.0 for the mapper kind's update behaviour; the render fails, naming the kind, where it is not served.

**Password policy, brute force and sessions** (the other item).

**Why.** A realm's password policy and brute-force protection were set by hand in the admin console, so they could not be reproduced from Git.

**What.** Structured values rendered into the KeycloakRealm's `passwordPolicy` expression and brute-force fields (see configuration.md). Everything is
unset by default and renders nothing: the default render is byte-identical to 0.15.0's (measured with `helm template` against the published
tree, and gated by `hack/check-realm-security.py`), so existing installs change nothing. Setting a passwordPolicy or brute-force value needs the keycloak-config-kog release
that declares the ten fields; where the installed CRD lacks them the render fails naming the fields instead of letting the CRD prune them.
No if/then in `values.schema.json` (a newer core-provider enforces it as CEL): plain types, and the cross-field rules are render-time `fail`s.

**Sessions.** `realm.sessions.{ssoSessionIdleTimeout,ssoSessionMaxLifespan,accessTokenLifespan}` (seconds, 0 = unset) render the SSO caps and the access-token lifespan (the Remember-me caps stay `realm.rememberMeSessions`); the render fails, naming both, when idle exceeds max. The gate also renders the published 0.15.0 tree and requires the default render to be byte-identical.

**Rollout.** The installer's closed schema must declare `realm.sessions.{ssoSessionIdleTimeout,ssoSessionMaxLifespan,accessTokenLifespan}`, `realm.passwordPolicy.{minLength,upperCase,lowerCase,digits,specialChars,notUsername,notEmail,history,expireDays,extra}` and
`realm.bruteForce.{enabled,failureFactor,waitIncrementSeconds,maxFailureWaitSeconds,minimumQuickLoginWaitSeconds,quickLoginCheckMilliSeconds,maxDeltaTimeSeconds,permanentLockout,maxTemporaryLockouts}` before the pin.

## 2026-12-17 — 0.16.0: `oidcConfig.allowedGroups` refuses `krateo:` and `system:` names

**Why.** With `groupsFullPath` every allowed group without a leading `/` is prefixed, so `krateo:pam:x` or `system:masters` would render as
`/krateo:pam:x`. authn issues the `krateo:*` families itself and they must stay bare and never be matchable from an IdP group. The chart already refused
the prefixes for `groups[]` names, not for allowedGroups.

**What.** The render fails, naming the entry, when an `oidcConfig.allowedGroups` entry starts with `krateo:` or `system:` after trimming one leading `/`,
whatever `groupsFullPath` says. Other group-valued lists checked: `groups[].name` (already guarded), `users[].groups` (must be declared in `groups[]`, so
guarded through it); `stepUp.acrValues` are acr values, not groups; `stepUpLadder`, `mcp` and `identityLifecycle` hold no group list. No schema change. The
default render is byte-identical to 0.15.0 (`hack/check-allowed-groups-reserved.py` renders the 0.15.0 helpers side by side).

## 2026-12-17 — 0.15.0: `groupsFullPathTransition`, a dual window for flipping `groupsFullPath` on a live realm

**Why.** Flipping `groupsFullPath` changes the OIDCConfig (applied at once) and the KOG's mapper updates (reconciled asynchronously, possibly minutes
later). In between, tokens still carry bare names while `allowedGroups` already holds paths, and authn refuses with 403 GroupNotAllowed.

**What.** `groupsFullPathTransition` (boolean, default `false`, closed schema). While it and `groupsFullPath` are both true, `allowedGroups`
(explicit, or derived from `groups[]`) renders both forms of each group that had one: a bare name or a top-level path gives `admins` and `/admins`;
a nested path (`/org-a/dev`) never had a bare form and renders as a path only. Roll 1 sets both true; roll 2, after one authn certificate lifetime, sets
the transition false. With `groupsFullPath` false the flag changes nothing; with the transition false the render is the 0.14.0 one. The installer's closed
schema must declare `groupsFullPathTransition` before or with the pin.

**Also.** `docs/groups-full-path.md` is the canonical, cross-chart rule (a `groupName` helper and 11 test vectors) for deriving a Kubernetes object name from a
group string such as `/acme/dev`; `hack/check-group-name.py` extracts the helper from the doc and renders every vector.

**Checked.** `hack/check-groups-full-path.py`: both forms, mixed name / top-level path / nested path, transition off and without `groupsFullPath`
equal to the 0.14.0 renders (the 0.14.0 OIDCConfig template, commit 47b7395, rendered side by side as the control), the mappers unchanged, and the
`users[].groups` admission consistent.

## 2026-12-17 — 0.14.0: `groupsFullPath`, one value for the shape of every `groups` claim

**Why.** Hierarchical groups (`/org-a/dev`, `/org-b/dev`) are coming. With `full.path: "false"`, hard-coded in five templates, both emit `dev`,
so an RBAC binding on `dev` would grant both organisations.

**What.** One boolean, `groupsFullPath` (default `false`), drives `full.path` on every `oidc-group-membership-mapper` the chart renders: the
portal client, `clients[]`, `ideClient`, `hermesClient` and the `mcp` scope's `groups` mapper. No per-client override: a claim that is a name
on one client and a path on another is exactly the ambiguity this removes. `oidcConfig.allowedGroups` (and, by default, the names in `groups[]`)
are rendered into the OIDCConfig as `/name` while it is true, an entry that already starts with `/` staying as written, since authn matches the
claim verbatim; the `users[].groups` admission check ignores that leading `/`. Declared in `values.schema.json` (closed) and
`files/values.defaults.yaml`.

**Compatibility.** Off by default: the default render differs from 0.13.0 only in a template comment. Flip it per install after its bindings
match paths. The installer mirrors this chart's closed schema, so it must declare `groupsFullPath` before or with the pin.

**Checked.** `hack/check-groups-full-path.py` (lint): the mapper count read from the rendered text equals the count of mapper objects equals the
five listed sites, every one `"false"` by default and `"true"` with the value on, the OIDCConfig groups follow, a non-boolean is refused, and a
mapper flipped back is caught (self-test). The kind end-to-end (`e2e-stepup-ladder`) realm sets `groupsFullPath: true` and reads the portal
sign-in's id_token (check `n`): a member of `tenants` carries `/tenants`.

## 2026-12-13 — `krateo.io/render-values`: core-provider can render the chart to record its images

Chart.yaml names `render-values.yaml` (packaged; placeholders on example.com for `parentClient.redirectUris` and `oidcConfig.keycloakUrl`, the latter so the render also passes where authn's OIDCConfig API is served) through the annotation
`krateo.io/render-values`, which core-provider >= 2.13.172 passes as user values when it renders the chart (core-provider#906), so the
CompositionDefinition no longer reports `ChartImagesRecorded=NotRendered` for the refused defaults. The chart renders no image, so this
is signal hygiene only; the defaults alone stay refused. `hack/check-render-values.py` packages the chart and requires the file in the
package, a render with it with zero images both with no extra API served and with every gated API served (OIDCConfig, GroupMembership, KeycloakClientEnablementConfiguration, KeycloakClientFlowBindingConfiguration), and the defaults refused with the redirectUris message.

## 2026-12-13 — 0.13.0: a `users[]` entry without `groups` fails the render (BREAKING)

**Why.** The realm admits at sign-in only members of `oidcConfig.allowedGroups` (every name in `groups[]` when empty), so a declared user in
no group renders fine and can never sign in; nothing said so until the first refused login.

**BREAKING for `users[]` entries without a `groups` key, and for entries whose non-empty `groups` hold no admitted group (`tenants` alone under the default `allowedGroups`)**, while `oidcConfig.enabled` and `parentClient.enabled` hold and at least one
group is admitted: the render fails, naming the user, the realm and the admitted groups (for the second case also the user's groups). `groups: []` is exempt from both. **Migrate:** add one of the admitted groups, or
set `groups: []` for a user whose membership is managed elsewhere (it renders no GroupMembership and needs no identityLifecycle or
baseURL). With oidcConfig off the key stays optional. No new value, no schema change; the 0.12.0 render of any `users[]` that
still renders is byte-identical (checked in `hack/check-user-groups.py`).

## 2026-12-13 — 0.12.0: `users[].groups`, declared users get their group memberships

**Why.** `users[]` renders a demo's personas but could not say which groups they are in, so each persona had to be added to a group by
hand or by a hand-made GroupMembership, and a persona signed in with no `groups` claim and no RBAC.

**What.** `users[].groups` (group names, each declared in `groups[]`) renders one identity-lifecycle `GroupMembership` per (user,
group) in the release namespace: `spec.username` / `spec.group`, `spec.identityProvider` from the identity-lifecycle client and Secret
this chart already renders, label `identity.krateo.io/user` (so a UserLifecycle's leaver deletes them), and NO keep policy: the list
is authoritative, a group removed from values removes the membership, while the KeycloakUser stays. `spec.username` and `spec.group`
are immutable in the CRD, so a changed group is a new object that Helm creates and deletes. The name is `<realm>-<user>-<group>`
lowercased and sanitised, cut to 54 characters, plus the first 8 hex digits of a sha256 over the raw triple (always, not only when
cut: the readable part alone cannot tell user `a-b` in `c` from user `a` in `b-c`).

**New value.** `identityLifecycle.baseURL` (default `""`): the Keycloak admin base URL the controller calls. The chart cannot derive
it: `oidcConfig.keycloakUrl` is the public URL and optional, and the installer wires identity-lifecycle's own URL separately.

**Fails, never skips.** With at least one user declaring groups: `identityLifecycle.enabled` false, an empty `baseURL`, a group not in
`groups[]`, a duplicate group, an empty group name, or the GroupMembership kind not served (offline: `--api-versions
identity.krateo.io/v1alpha1/GroupMembership`). Uniqueness is a render check, not `uniqueItems`, which a Kubernetes CRD refuses. A user
without groups renders byte-identically to 0.11.0 and needs none of this.

**Check.** `hack/check-user-groups.py` (fields validated against identity-lifecycle's GroupMembership CRD, a snapshot in `hack/testdata`;
every refusal; name uniqueness and length; the update path; the 0.11.0 regression). The kind workflow also installs the released identity-lifecycle
charts (0.8.1, the installer's pin) with `identityProvider.secretRefs` for the realm's Secret, releases a realm with one user in
`tenants` and `devs` and one control user, and asserts through the Keycloak admin API that the user is in both groups and the control
in none, that each GroupMembership is Ready with member=true, and, after an upgrade removing `devs`, that its object is gone and the
user left `devs` but stays in `tenants`. identity-lifecycle's controller needs `get` on the realm chart's Secret in the release
namespace (`identityProvider.secretRefs`, preferred, or `secretNamespaces`), or the memberships never become Ready.

## 2026-12-12 — 0.11.0: `realm.loginTheme` and `realm.emailTheme`

**Why.** The Krateo Keycloak image ships a `krateo` login and email theme; a realm only uses it when its `loginTheme` and `emailTheme`
are set, and the chart had no way to set them.

**What.** Two string values, `""` by default, rendered into the KeycloakRealm as `spec.loginTheme` / `spec.emailTheme` only when
non-empty, so Keycloak keeps its own value otherwise. `emailTheme` needs keycloak-config-kog >= 0.20.0 (an older KeycloakRealm CRD
has no such field and prunes it). `hack/check-realm-themes.py` renders the values and requires both fields, and every other key the
realm renders, in the KeycloakRealm schema of the released 0.20.0 chart (`hack/testdata`). The Krateo theme shows `realm.displayName`
as the installation name when it is set and differs from the realm name (documented in configuration.md).

**End-to-end.** The kind workflow now runs the Krateo Keycloak image and keycloak-config-kog 0.20.0. The theme draws its login pages
in the browser, while the ladder checks read server-rendered forms, so the ladder realm sets `emailTheme: krateo` only (its emailed
link is asserted to be the Krateo HTML with a text part) and `loginTheme` is asserted on two extra realms: one with both themes (stored,
and its login page serves the theme's bundle) and one with neither (stock keycloak.v2 markup).

## 2026-12-12 — 0.10.0: `emailActionsClient`, the landing page of emailed account-action links

**Why.** After an access request is approved, identity-lifecycle calls Keycloak's `PUT /users/{id}/execute-actions-email`
(`VERIFY_EMAIL`, `UPDATE_PASSWORD`) with `client_id` and `redirect_uri` so the user ends at the portal's `/login` page. Keycloak
accepts the `redirect_uri` only if it is one of that client's redirect URIs. Adding `/login` to the portal client would make it a
valid destination for authorization codes, so it is not added.

**What.** A new client, `krateo-email-actions`, whose only purpose is to hold `<origin>/login`. Its redirect URIs are derived like the
portal's post-logout list (one `/login` per distinct origin of `parentClient.redirectUris`, by one shared helper, with the same failure
on an origin that cannot be derived) or set explicitly with `emailActionsClient.redirectUris`. It is public (no secret) with the
standard, implicit and direct-grant flows, service accounts, the OAuth2 device grant, CIBA and token exchange off, no client scopes, no
protocol mappers, no web origins and no post-logout URIs. The kind end-to-end asks Keycloak 26.6.3 what it stored, and shows that
`execute-actions-email` accepts `<origin>/login` for it and refuses `<origin>/not-allowed` and the portal client with `/login`, that
no code or token can be obtained for it, and where the emailed link ends (the observed answers are in the pull request).

**Upgrading.** On by default whenever the portal client is. A release whose `parentClient.redirectUris` holds a wildcard host or port
(no derivable origin) must set `emailActionsClient.redirectUris` or `emailActionsClient.enabled: false`. The clientId must not equal
another client's. `parentClient.redirectUris` is unchanged.

## 2026-12-10 — 0.8.1: the portal client accepts `<origin>/login` as a post-logout redirect

**Why.** The portal's RP-initiated logout sends the browser to Keycloak's `end_session_endpoint` with
`post_logout_redirect_uri=<portal origin>/login`. The portal client's `post.logout.redirect.uris` defaulted to `"+"` (the same as
`redirectUris`, which holds only the `/auth?kind=oidc` callback), so Keycloak refused `/login` on a stock install.

**What.** `parentClient.postLogoutRedirectUris` now defaults to empty, which renders an explicit `##`-joined list: every
`redirectUris` entry plus `<scheme>://<host[:port]>/login` for each distinct origin of them (query strings and paths dropped, never a
wildcard). A value set by the user, including `"+"`, is rendered unchanged. A `redirectUris` entry with no derivable origin fails the
render and names the key to set. The kind end-to-end asks Keycloak 26.6.3 for the logout page with `/login` and the callback
(accepted) and with `/not-allowed` and another host's `/login` (refused).

**Upgrading.** A release that never set `postLogoutRedirectUris` now also accepts `<origin>/login`; nothing else changes. One whose
`redirectUris` holds a wildcard host or port (no derivable origin) must set `postLogoutRedirectUris` (for example `"+"`, the old value).

## 2026-12-09 — 0.8.0: opt-in step-up ladder for the portal client (`stepUpLadder`)

**Why.** `oidcConfig.stepUp` (0.7.6) makes authn ask for `acr_values=gold`, but Keycloak's default browser flow has no second
factor, so no `gold` was ever issued and the step-up could not complete.

**What.** `stepUpLadder.enabled` (default false) renders a browser flow, its nine executions, a `KeycloakClientFlowBinding`
and a `KeycloakRequiredAction` for `CONFIGURE_TOTP` (enabled, not a default action), plus the four Configurations they need.
Level 1 (cookie or password, no OTP) and level 2 (OTP) follow Keycloak's own level-of-authentication conditions; the
Identity Provider Redirector keeps its place from the default flow. The flow is bound to the portal client only, never the realm.
The render requires `realm.attributes["acr.loa.map"]` with levels 1 and 2 and `oidcConfig.stepUp.acrValues` mapping to level 2.
The conditions' `loa-max-age` are fixed (36000 and 0). A kind end-to-end now runs on every change.

**Upgrading.** Nothing renders differently unless `stepUpLadder.enabled` is set. Enabling it needs keycloak-config-kog >= 0.19.0
(`KeycloakClientFlowBinding`); the render fails, naming the kind, where it is not served.

## 2026-12-09 — 0.7.6: `oidcConfig.stepUp` enables authn step-up

**Why.** The OIDCConfig the chart renders had no `spec.stepUp`, so a platform using the chart could not enable step-up:
authn's `/strategies` advertised none and the portal reported it as not configured.

**What.** `oidcConfig.stepUp` (`acrValues`, `maxAge`, `ttl`), unset by default and rendering no key when unset. The schema
carries authn's constraints (authn-crds 0.31.0 and later: acrValues minItems 1, no whitespace; maxAge and ttl limited to h/m/s durations). When `realm.attributes["acr.loa.map"]` is
set, an acrValues entry that is not a key of it fails the render. A `ttl` under 10m (authn's `MinStepUpTTL`) or a zero `maxAge` fails the render rather than rendering a config authn refuses.

**Upgrading.** No change unless `oidcConfig.stepUp` is set; set it only where authn-crds is 0.31.0 or later (an older CRD
prunes or misses constraints).

## 2026-11-30 — 0.7.2: default groups are Krateo's RBAC names; sign-in admits admins, devs and sre

**Why.** On a shared GKE test cluster a Keycloak user in the old default `platform-admins` was admitted but had no permissions: no RBAC
binds that group, so the portal answered Forbidden on `layouts.widgets.templates.krateo.io`. Group names are emitted verbatim
in the `groups` claim and become the user's Kubernetes groups, so the defaults must be the names Krateo's RBAC binds.

**What.** `groups` defaults to `admins`, `devs`, `sre`, `tenants` (was `tenants`, `platform-admins`).
`oidcConfig.allowedGroups` defaults to `admins`, `devs`, `sre` (was empty, which admitted every user). `tenants` is not
admitted by default: a tenants-only user has no RBAC unless tenant onboarding is installed, so add it where it is.

**Upgrading.** A cluster that overrides neither `groups` nor `oidcConfig.allowedGroups` gets the new values on upgrade.
`platform-admins` leaves the render; with the default `deletionPolicy` (orphan) its Keycloak group stays, unmanaged.
Admission narrows from every user to `admins`/`devs`/`sre`, so tenants-only users are refused unless the cluster sets
`oidcConfig.allowedGroups`. Check each cluster's overrides before pinning.

## 2026-11-24 — 0.7.1: `userProfile.attributes[].validations` is typed and closed

`validations` was a bare object, so a misspelt validator (`lenght`) or option passed the chart and was then pruned by the
KeycloakUserProfile CRD: the attribute had no validation, and nothing said so. The schema now declares exactly the validators
keycloak-config-kog 0.16.0's CRD declares, closed, and `hack/check-userprofile.py` keeps the two equal. `double` bounds are
whole numbers, as in that CRD. The composition CRD core-provider generates from it (2.13.117 and 2.13.128) is fully typed. A value that worked still
works; one that was being dropped is now refused by name. Nothing renders differently.

## 2026-11-24 — 0.7.0: personal agents (Hermes, anonymous registration) and `mcp.*`

**Why.** Personal agents (Hermes, OpenClaw) sign in to the MCP endpoint like IDEs do. Hermes is pre-registered; OpenClaw
registers its own client (RFC 7591), so the realm must accept anonymous registration without opening itself up.

**What.**
- `mcp.audience`: one value for every MCP client. **Breaking:** `ideClient.audience` moved there, and a different value
  left behind fails the render, naming the new key (a silently ignored audience would mint tokens the gateway rejects).
  `ideClient.groupsClaim` is gone: the claim is always `groups`, the only one authn reads. What upgrades carry from 0.6.x
  (its default `groupsClaim: groups`, an equal audience) passes.
- `hermesClient`: public PKCE client, redirect `http://127.0.0.1/callback`.
- The `mcp` client scope (deterministic id, three scope mappers) with ANY MCP client, assigned as optional to `krateo-ide`
  and `hermes`: an unassigned requested scope is a hard `invalid_scope`, and every MCP client requests `scope=mcp`.
- `agentRegistration`: the default Trusted Hosts, Allowed Client Scopes (`mcp`, `offline_access`, next to the realm's default and default-optional scopes) and Max Clients Limit
  policies adopted and tightened (always `orphan`); a created client-disabled policy; the `agent-dcr` client profile and
  policy; `CLIENT_REGISTER` and `CLIENT_DELETE` events; `view-events` for identity-lifecycle's service account (never
  `view-clients`, which exposes every client secret). Refuses to render without user events kept >= 14 days and admin events on.
- `realm.offlineSessions.maxLifespan`, default 30 days, realm-wide: **existing installs get the cap on upgrade**, so an
  offline session older than 30 days ends. `0` keeps Keycloak's behaviour (no maximum).
- Needs keycloak-config-kog >= 0.16.0 (`KeycloakDefaultClientRegistrationPolicy`, `KeycloakClientOptionalClientScope`, the realm's offline-session fields, and missing
  registration-policy keys counting as drift).

**Validated live on kc-roll057** (keycloak-config-kog 0.16.0, oasgen-provider 0.91.1, Keycloak 26.6.3): **five consecutive
fresh installs** with every agent feature on, each converging with nothing touched by hand (19 resources, 4.5 to 9.5 min),
three default policies and no duplicate, and **49 of 49** sign-in and registration checks each time (krateo-ide, Hermes, an
OpenClaw-shaped agent; controls included; every access token's `sub` equal to the portal client's ID token, RS256 with a
`kid`). The existing realm stayed Ready. `mcp.audience` changed in all three places in 12 s, then no update over 7 min; every
uninstall left nothing behind. Two earlier green installs with KOG 0.15.0 had hidden the duplicate-policies race a third one
hit. In-cluster only: the external hostname and the gateway's registration rate limit were not part of it.

**Who can read client secrets.** On Keycloak 26.6.3 realm-management `view-clients` (and `manage-clients`, `realm-admin`)
exposes every confidential client's secret in the realm: in the client list, by id, and at the client-secret endpoint
(measured). This chart grants none of them to any service account: identity-lifecycle's holds `manage-users`, `view-users`,
`query-groups`, and `view-events` when agent registration is on. Outside this chart, the Keycloak admin identity
keycloak-config-kog uses can read them, as it manages the clients.

**Measured on Keycloak 26.6.3 (kc-roll057), and the design follows it.** A 127.0.0.1 redirect matches any port, the path is
exact, and `localhost` is refused. OpenClaw registers its redirect WITH a port, on two paths; a pattern without a port
refused both. Registering with `"scope": "mcp offline_access"` gives `basic` by default and both as optional scopes.
`"openid mcp"` is refused. Registered clients require consent. Offline refresh tokens have no expiry by default; their
access tokens carry `sid` and `typ: Bearer`, which authn requires.
A scope's mappers and a client's default scopes are create-only, which is why the scope mappers are their own CRs.
A client's inline mappers do update, so the IDE and Hermes clients keep theirs inline.

## 2026-11-15 — 0.5.3: Remember me (`realm.rememberMe`, `realm.rememberMeSessions`)

Opt-in values for Keycloak's Remember me: the checkbox on the sign-in page and the SSO idle / max timeouts of
a ticked session. Unticked sessions keep the realm's ordinary timeouts and a browser-session cookie. They are
**always rendered**, with Keycloak's own defaults (`false`, `0`, `0`), so a realm that does not set them
renders what Keycloak already holds, and turning Remember me off again really turns it off. Requested for
the demo film (a sign-in done off camera must survive a headless recording and a ~40-minute act).

Requires keycloak-config-kog >= 0.9.2 (annotation raised from `>= 0.7.1`), which declares the two timeouts,
and so oasgen-provider >= 0.67.0. Measured on a disposable GKE cluster (oasgen-provider 0.71.0,
Keycloak 26.6.3, an existing realm upgraded from 0.5.2 / KOG 0.9.1):
- switched on (true, 28800, 36000): exactly one realm PUT; Keycloak holds the values, the ordinary SSO
  timeouts stay 1800 / 36000; no further PUT over two resyncs; the sign-in page shows the checkbox
  (positive control: the username field on the same page);
- switched off: one PUT, values back to `false` / `0` / `0`, checkbox gone;
- against keycloak-config-kog 0.9.1's CRD the stored CR keeps `rememberMe` but **loses both timeouts**
  and stays Ready: the API server prunes undeclared fields silently. Hence the pair pin.
- Upgrading to 0.5.3 with the defaults causes **one realm PUT** although Keycloak already holds the
  rendered values: rest-dynamic-controller (oasgen-provider 0.71.0) queues an Update on **every** change to
  the CR's spec without comparing first (debug log: `Adding Update event to queue (spec changed)`, then the
  PUT, with no Observe between). Measured both ways: removing the three fields (0.5.3 → 0.5.2) and adding
  them back each caused one PUT; a chart upgrade that changes only labels (no spec change) caused none.
  That PUT replaces the realm `attributes` map with the chart's (oasgen-provider #400), so realm
  attributes set by hand are lost on **any** upgrade that changes the rendered spec, this one included;
  Keycloak's own default keys revert to their defaults.

## 2026-11-14 — 0.5.2: `ideClient` converges; never oasgen-provider 0.66.0

`ideClient` no longer carries a known limit. keycloak-config-kog 0.9.0 declares a client's protocol
mappers a list keyed by name, and oasgen-provider matches them by key, so the order Keycloak returns
`krateo-ide`'s two mappers in is no longer drift. Its requirement is stated where the key is described
(values, schema, configuration, README): keycloak-config-kog >= 0.9.1 with oasgen-provider >= 0.67.0.
The chart-wide minimum stays oasgen-provider >= 0.62.0 for everything else, now excluding 0.66.0
(`>= 0.62.0, != 0.66.0`): on 0.66.0, since retracted, the KeycloakUserProfile this chart always renders
never turned Ready on a fresh install, because it is created together with its realm and a profile whose
realm is not there yet at its first observe looped until its controller restarted (oasgen-provider #674,
fixed in 0.67.0). Proven on a disposable GKE cluster with keycloak-config-kog 0.9.0, oasgen-provider 0.67.0
and Keycloak 26.6.3: this chart installed fresh on a realm that did not exist yet, with `ideClient` and
the portal client, hit that race (the profile's first observe in the same second as the realm's create)
and every object was Ready within 7 minutes; `krateo-ide` took no update in the following 10 minutes,
with the userprofile controller not restarted. Comments, docs and the annotation only; no rendered
object changes.

## 2026-11-14 — `parentClient.redirectUris` is the frontend's callback (docs)

Found while planning a path-mode install (on a shared GKE test cluster): the portal client's redirect URI is the portal
**frontend's** OIDC callback page, which hands the code to authn; authn never receives the browser
redirect. With host-based exposure `https://<portal host>/auth?kind=oidc` reaches the frontend (authn
has its own host). With path-based exposure authn is routed at `/auth` on the same host, so that URL
reaches authn instead and sign-in fails after a successful Keycloak login. Values comments, schema text
and configuration docs now say so. No rendered object changes.

## 2026-11-13 — 0.5.1: `ideClient.audience` described consistently

0.5.0 described `ideClient.audience` as "no default" while its schema (correctly) carries `default: ""`,
so a consumer reading both had to choose which to believe (reported by the installer). It is empty by
default, meaning unset, and the render refuses an empty value when `ideClient.enabled`; the schema,
values comments and configuration docs now say exactly that. No rendered object changes.

## 2026-11-13 — 0.5.0: identity-lifecycle's client and the IDE client

Proven in-cluster (disposable GKE, keycloak-config-kog 0.8.0, oasgen-provider 0.63.1 with the rdc
snowplow/authn wiring): the client and its exact role set converge, hand-made drift is reverted, and
deleting the role mapping removes the roles. `identityLifecycle.enabled` renders identity-lifecycle's own client for access requests (confidential,
service account only, secret generated once into `identity-lifecycle-idp`/`clientSecret` for it to
mount) and a `KeycloakServiceAccountRoleMapping` holding its service account to exactly
`realm-management` `manage-users`, `view-users`, `query-groups` (keycloak-config-kog >= 0.8.0).
`ideClient.enabled` renders `krateo-ide`, the public PKCE client IDEs sign in with for the MCP endpoint:
loopback redirects, lightweight access tokens off, bare-name `groups` and `ideClient.audience` (required,
no default) in the access token. Known limit: its two protocol mappers make its KeycloakClient latch
`DriftNotConverging` until rest-dynamic-controller compares lists of objects by key (requested from
oasgen-provider); the client itself is correct in Keycloak. Both are off by default, so existing installs render unchanged. The
client-secret objects moved into a shared helper (`kr.generatedClientSecret`); `clients[]` renders the
same objects. `hack/check-clients.py`, `check-deletion-policy.py` and `check-configurations-keep.py` now
render every optional client.

## 2026-11-13 — 0.4.0: confidential clients for relying parties

`clients[]` renders confidential KeycloakClients for other services (first user: Keystone federation in
the OpenStack blueprint's S2 verification). Each client's secret is generated once by External Secrets
Operator (a `Password` generator and an `ExternalSecret`, both kept on uninstall) into
`<clientId>-client-secret`, which the client reads through `clientSecretRef` and the relying party
syncs into its own namespace. Optional OIDC back-channel logout (`backchannel.logout.url`, session
required by default). The client Configuration is rendered when only `clients` are declared. CI gate
`hack/check-clients.py`. New key `clients` (default `[]`), so existing installs render unchanged.

## 2026-11-12 — 0.3.3: upgrades with `helm upgrade --reuse-values` work

`helm upgrade --reuse-values` to 0.3.0, 0.3.1 or 0.3.2 failed from an older release with a nil pointer
(`userProfile` from 0.1.0 or 0.2.0, `realm.adminEvents` from 0.3.0): reuse-values upgrades with the
previous release's values and does not apply the new chart's defaults. Every template and helper now
reads values through `kr.values`, which merges the chart's defaults (`files/values.defaults.yaml`, a
copy of values.yaml that CI keeps equal; Helm does not expose values.yaml through `.Files`) under the
supplied values. Explicit `false`, `""` and `[]` still win. Fresh renders are byte-identical to 0.3.2
(default values, the Microsoft 365 example, and an override set with `false` and an empty list). CI
gate `hack/check-reuse-values.py` renders under the values of 0.1.0 to 0.3.2 and requires the same
objects as a default render.

## 2026-11-12 — 0.3.2: duplicate event types and listeners are refused at render

`realm.events.types` and `realm.events.listeners` are sets in Keycloak, and keycloak-config-kog 0.7.1
with oasgen-provider 0.62.0 compares them as sets, so a duplicate in values could never converge (the
realm would be re-PUT and latch `Ready=False`). The chart now fails the render with the key and the
value, e.g. `realm.events.types: "LOGIN" is listed twice`. It is a render-time check on purpose, not
`uniqueItems` in values.schema.json: crdgen turns that into `x-kubernetes-list-type: set` on the
Composition (and Installer) CRDs, a validation tightening on resources that already exist. No CRD field
and no values key changed; the defaults (23 types, 1 listener) are duplicate-free. CI
(`hack/check-event-types.py`) requires a duplicate in either list to fail with that message.

Also measured for 0.3.1 on demo's upgrade path (GKE, oasgen 0.62.0): keycloak-config-kog 0.7.0 with
realm 0.3.1 re-PUT the realm every 3 minutes; `helm upgrade` of the KOG to 0.7.1 alone made it up to
date on the next observation and `Ready=True`, with no controller restart.

## 2026-11-12 — 0.3.1: user and admin events that actually record

Up to 0.3.0 the realm enabled two user event types that are not Keycloak EventTypes
(`SEND_EXECUTE_ACTIONS`, `SEND_ERROR`). Keycloak stored them, recorded nothing, and answered HTTP 500
to queries by them, so the realm kept no user events. 0.3.1 enables 23 real types, keeps events for 90
days (`realm.events.expiration`), and turns admin events on without request bodies
(`realm.adminEvents`; their retention is the realm attribute `adminEventsExpiration`). CI checks every
enabled type against `hack/testdata/keycloak-26.6.3-event-types.json`, the `/admin/serverinfo` list of
Keycloak 26.6.3 (132 types, identical to its `EventType.java`).

Also: `smtpServer.authType` (and the token fields) are rendered only when `realm.smtp.auth` is
`"true"`. Keycloak drops `authType` when auth is off, so the CR never matched the realm.

Measured on GKE (Keycloak 26.6.3) through the joiner flow; see [usage](usage.md#events).

Requires keycloak-config-kog >= 0.7.1 and oasgen-provider >= 0.62.0 (annotations
`krateo.io/requires-*`). Keycloak returns the event types in its own order: with 23 of them,
oasgen-provider 0.61.0 PUT the realm four times, 3 minutes apart, then stopped ("Drift is not
converging") and left it `Ready=False`; 0.62.0 with keycloak-config-kog 0.7.1 issued no PUT over 15
minutes and kept it `Ready=True`, while still restoring an event type removed out of band with one PUT.

## 2026-11-12 — 0.3.0: the realm's user profile

The chart now owns the realm's whole user profile through keycloak-config-kog 0.7.0's
`KeycloakUserProfile`: Keycloak 26's default profile verbatim
(`files/keycloak-26-default-user-profile.json`, read from a fresh realm on Keycloak 26.6.3), then
`userProfile.attributes`. The default attributes declare `krateo-access-request-uid` (admin view and
edit only, at most 36 characters), set by the joiner flow on the users it creates; before 0.3.0
Keycloak dropped it. Unmanaged attributes stay disabled. Needs keycloak-config-kog >= 0.7.0, or
`userProfile.enabled: false` on 0.6.0. Validated live (see keycloak-config-kog's 0.7.0 log entry):
users that existed before the profile still update, the attribute is invisible and read-only to the
user, and a console edit is reverted.

## 2026-11-11 — 0.2.0

Renders authn's `OIDCConfig` from the realm's own client and groups (one source for issuer, client id,
redirect URI and allowed groups), only where authn's API exists, so the portal gets its Keycloak
sign-in. `krateo:` group names are refused (reserved by authn). Validated on GKE end to end through a
CompositionDefinition: a PKCE sign-in admitted a `tenants` member (200) and refused a user in no
allowed group (403). Also in 0.1.x: deletion protection (`orphan`) on every Keycloak resource.

## 2026-11-11 — 0.1.0

First release. Validated live on disposable GKE clusters against keycloak-operator 0.2.4, keycloak
0.2.5 (Keycloak 26.6.3) and keycloak-config-kog 0.6.0 on rest-dynamic-controller 0.56.0 and 0.59.0:
realm, groups and portal client reconcile; a real set-password email is delivered in password mode
and in token (XOAUTH2) mode; uninstall then reinstall completes (the Configurations are kept);
deleting the realm resource with the default policy leaves the realm in Keycloak.
