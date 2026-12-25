---
type: Standard
title: krateo-keycloak-realm — second factor
description: A second factor (code app or security key) at every sign-in for the members of the given groups; what the chart renders, what was measured on Keycloak 26.8.3, and what to do at every Keycloak update.
tags: [second-factor, mfa, authentication, keycloak]
---

# Second factor

`secondFactor` asks the members of the named groups for a code (an authenticator app) or a security key at **every** sign-in, whatever the way in. It is built into the realm flow of `stepUpLadder.realmFlow` (see `docs/realm-flow.md`): there is one realm flow, one step list and **one** browser binding. Nothing is rendered, and nothing in Keycloak changes, while every switch is off.

## Three switches, rolled one after the other

A running installation moves in three steps; each is refused without the one before it, and backing out goes in the opposite order.

1. `secondFactor.amr.enabled`: the steps that prove a factor carry a reference value, so Keycloak puts `pwd`, `otp` (and `pop` with keys) in `amr`. Needs `stepUpLadder.realmFlow` (which itself needs keycloak-config-kog 0.31.0 or later) and nothing else. Nobody notices anything; every step-up then says `otp` in `amr`. That includes people from an identity provider. Switch 1 also puts one `oidc-amr-mapper` on each client the chart owns and renders an OIDCConfig for (the portal client and every `publicClients[]` entry with its own OIDCConfig), next to that client's `groups` mapper: `amr` goes into the ID token, the access token and the introspection; the groups claim is unchanged.
2. `secondFactor.oidcConfig.enabled`: `spec.secondFactor` in **every** OIDCConfig the chart renders: `claim: amr`, `pwd` = password, `otp` = otp, `pop` = security_key (only with `stepUpLadder.realmFlowSecurityKeys`), `upstream_mfa` = external_second_factor (only with upstreams). From here on every step-up needs a proving value. With `secondFactor.oidcConfig.stepUp: Record` (authn-crds 0.88.0 or later) nobody is refused: the step-up goes through and authn's log says whether a factor was proven. Switches 1 and 2 can then be rolled together, one real critical action shows that the proof arrives, and `Require` (or leaving `stepUp` empty) makes it strict afterwards. Refused without switch 1; needs authn-crds newer than 0.81.0 (the render fails with a sentence if the installed CRD has no such field).
3. `secondFactor.enabled`: the block for the groups, below. Refused without switches 1 and 2 and without `resetCredentials.disableOtpReset` and `resetCredentials.forceLogin` both `true` (the "Forgot password?" mail then sets a password and nothing else, and the person signs in as usual).

## Values (switch 3)

| key | meaning |
|---|---|
| `secondFactor.groups` | names of groups declared in `groups[]`; the chart sets the group attribute on exactly these |
| `secondFactor.attribute.name` / `.value` | the group attribute the condition reads (default `second-factor: required`) |
| `secondFactor.directGrantFlowAlias` | alias of the direct grant flow (the browser flow is `stepUpLadder.realmFlowAlias`) |
| `secondFactor.upstreams[]` | OIDC identity providers whose own second factor counts: `alias`, `claim` (`amr` or `acr`), `acceptedValues` (plain values). Not available together with `secondFactor.enabled` in this version: the render refuses `enabled: true` with a non-empty `upstreams` (leave it empty) |

It also needs `userProfile.enabled` and `realm.attributes["acr.loa.map"]` with a level 1 and a level 2 acr.

## What is rendered (keycloak-config-kog objects only)

* A group attribute on every named group. The "user attribute" condition with `include_group_attributes` reads it for subgroups too, so a member of a subgroup is covered.
* **One block**, built by one helper and used in every flow: `[member?] -> has a code app or a key: ask for one of them -> has none: set up a code app now`. The block is a **CONDITIONAL** sub-flow whose **first child is the group condition**. The group condition comes first because Keycloak raises an authentication flow exception for a REQUIRED block that holds only conditional children; this was measured.
* The realm's flow and the portal's flow of `stepUpLadder.realmFlow` get the block at level 1 (after the password, reference `pwd`); in the realm flow the standard "code if you have one" step skips the members, who were asked in the block. Level 2 is last: code or key, always asked (`loa-max-age` 0). Keycloak reads the level of each credential from its last occurrence in the flow, so removing a factor needs level 2.
* **A person who gives the code in the same sign-in is asked for it once.** With the block and the levels flow together, level 2 holds a third CONDITIONAL sub-flow, `<level 2>-given`, which comes first (priority 15, before "have" at 20 and "setup" at 30). Its first step is the condition "sub-flow executed" on the block's "have" sub-flow (`<flow>-loa1-block-have`), check result `executed`; its second step is `allow-access-authenticator` REQUIRED. Level 2 passes through it only when the block's code or key step succeeded in that sign-in; "have" of level 2 carries the opposite condition (`not-executed` on `<level 2>-given`; Keycloak counts a flow that is missing, disabled or not successful as not executed, so while `given` is being written, for example at an upgrade, "have" asks for the code or key as before and nobody is refused), and "setup" a condition that no code or key was used in the sign-in (`conditional-credential`, `otp##webauthn`, not included), so they run only when it did not. The two conditions are of two kinds because the provider tells a step by its flow and its provider: two steps of one provider in one flow would be one step. Everything else stays as it was: a sign-in that did not give the code (a second request in the same browser, a session of a client that is not bound to the flow) is asked at level 2 (`loa-max-age` 0), and a person outside the group is asked as before. The sub-flow waits (`waitFor`) for its two steps, so it is DISABLED while it is half-built, and a flow that is missing or misnamed makes the condition false. `hack/check-one-code.py` guards the shape; `hack/e2e/one-code.sh` is the end-to-end leg.
* The direct grant flow: members are refused (a password grant cannot ask for a second factor); the others sign in as before. It has its own `KeycloakRealmFlowBinding` (type `directGrant`), a different field from the browser binding; both carry `waitFor`.
  The refusal of a member's password grant comes from Keycloak as an HTML page with status 401, not as an OAuth error in JSON, so a client that parses the answer as JSON has to expect that.
* Per identity provider a post broker login flow of its own. It is the flow every provider has with `realmFlow` (level 1 is the sign-in at the provider, level 2 the code or key a critical action asks for; it starts with `allow-access-authenticator` REQUIRED, because a flow of conditional steps alone ends the sign-in with an error), with the block inside level 1. A provider listed in `upstreams` is skipped only when its token confirmed a factor: the provider's mapper writes the claim into an admin-only user attribute at every sign-in (a missing claim empties it), and the block's condition reads it.

## Reference max age

Every step that proves a factor carries `default.reference.value` and `default.reference.maxAge`. The age is not a value: it is derived, the realm's longest session (the larger of `ssoSessionMaxLifespan`, 10 h when unset, and the remember-me maximum). A shorter age empties `amr` while the session lives. It is a different setting from the level 2 condition's `loa-max-age`, which stays 0.

## Measured on Keycloak 26.8.3 (summary)

* Wrong codes count like wrong passwords (the realm's brute-force settings); the code page comes after the password.
* Adding a second code app or key within five minutes of the code asks for the code first; later it asks for the password, then the code.
* Mailed links (set password, e-mail confirmation) open in a foreign browser without a session and without a way into the portal; in a browser that holds another account's session they are refused and keep that session.
* `amr` is `[pwd]`, `[pwd, otp]` or `[pwd, pop]`; after the reference max age it is `[]`; the first set-up says `[pwd]` only.

## With authn's `secondFactor.requiredGroups` (measured: authn 0.89.0, Keycloak 26.8.3, keycloak-config-kog 0.31.0)

The leg `required groups` of `e2e-second-factor` sets `groupsFullPath`, `stepUpLadder.realmFlow`, `secondFactor.amr`, `secondFactor.oidcConfig` (`stepUp: Require`) and `oidcConfig.stepUp` (`gold`), with `secondFactor.enabled` **false**, and authn's `secondFactor.requiredGroups`. Every sign-in goes through the portal client, a real browser and authn's `/oidc/login`.

* `requiredGroups` applies to sign-ins through authn. `secondFactor.enabled` applies to every client of the realm, also those that do not go through authn.
* A listed group (`["/admins"]`): a member with a code app gets 403 `SecondFactorRequired` with the password only; the address `extensions.secondFactorAuthCodeURL` of `GET /strategies` asks for the code only (no password) and gives 200; a second sign-in in the same browser session shows no page and gives 200. A member without a code app gets the set-up of an app at that address and 403 `SecondFactorRequired` once more (no proof in that round); with the next code it is 200. A member of a group below a listed one (`/admins/ops`) behaves the same. A person in no listed group gets 200 with the password only, never a code page.
* Two listed groups (`["/admins", "/approvers"]`): a member of either, or of both, behaves as above; a person in neither gets 200.
* The list emptied: members get 200 with the password only. authn restarts whenever its list changes (the list is a setting of its Deployment); setting the same list again restarts nothing.
* Wrong order, the list on and `secondFactor.oidcConfig` off: `/strategies` offers no `secondFactorAuthCodeURL`, members are refused with 403 `SignInMethodNotAllowed`, others get 200. authn does not restart and logs no new warning when the setting is switched off. Emptying the list repairs it.
* Two code apps (each with its own name): the code of either gives 200 (the code page offers both by name). After the first app is deleted on the account page, which asks for the second one's code first, the second app's code gives 200.
* `secondFactor.enabled` switched on while the list is on (published keycloak-config-kog 0.31.0): a member with an app is asked for the code exactly once at the portal client and gets 200; a member without an app is offered the set-up, gets 403 once, then 200 with the new code. Switched off again while the list stays on, members get in as in the rows above; no sign-in was refused during either switch.
* Security keys (`stepUpLadder.realmFlowSecurityKeys` true): a member with a key gets 403 with the password only, then 200 with the key alone, and the token's `amr` is `[pwd, pop]` (the OIDCConfig maps `pop` to `security_key`). With keys switched off again the key credential stays in Keycloak, Keycloak **still accepts the key** at the code address, and authn answers 403 `SecondFactorRequired` (`pop` is no longer mapped); the same person's code still gives 200. Before switching keys off, count the members whose only factor is a key: `people - people_no_factor - people_code_app` of `hack/second-factor-count.sql`; they need a code app first. A person who still has a key can remove it in Keycloak (account page, or an administrator in the admin console) or choose the code at the sign-in page.

`hack/second-factor-count.sql` (numbers only, read-only) was proven in the same leg against known people: with an app, with none, one disabled, one in a subgroup, one in the group and its subgroup (counted once), a service account (left out), a person with an app and a key, a person with only a key (the sum above is then 1, and 0 before any key), and a client bound to a named flow (counted, and not under another alias, and not after the binding is removed). The lines `accounts` and `names_like_alias` were proven with aliases `customer-oidc,customer-saml`: 3 of 5 accounts counted (letters, digits and hyphens only are compared, case ignored).

## Every Keycloak update

The silent `upstream_mfa` step puts a configuration on `allow-access-authenticator`, which Keycloak documents as not configurable (the factory says so); it is honoured on 26.8.3. The end-to-end arm takes the Keycloak image as an input and **fails loudly** if a Keycloak stops honouring it (the `upstream_mfa` value would no longer appear in `amr`). Run it with the new image at every Keycloak update.

## What people notice while a switch is rolled

Each switch changes the live flows step by step (the provider writes one step after the other, each new step is created switched off and then set). The end-to-end run signs people in during every switch and prints what it saw in the window of the upgrade:

* The block of switch 3 stays switched off in Keycloak until all its steps are there (`waitFor` on the sub-flow, keycloak-config-kog 0.31.0 or later; with an older one the render refuses `stepUpLadder.realmFlow`, and so every switch). A block that is on while half-built would refuse members with an ordinary "Invalid username or password" page. The end-to-end run fails on a single refused sign-in during a switch. Priorities of existing steps are never changed by a switch (the block sits at 25, between the password step at 20 and the ordinary two-factor step at 30), because the provider cannot change a priority in place and would delete and create the sub-flow with its steps, which refused sign-ins for about fifteen seconds in the measurement.
* While the block is being built, a member can still get a token without a code (the previous state; in the realm flow also a member who has a code app, once the ordinary two-factor step leaves the members to the block); while it is being removed, a member may no longer be asked. Outside the window of a switch, a member's token without the code is a failure of the run, and so is any refused sign-in or any sign-in that fails in the script itself.

## What is proven live, and what is not

The end-to-end run (`hack/e2e/second-factor.sh`) proves a critical action with the code (`otp` in its token), without it (no token) and for a person with no factor (the set-up is offered, no proof in that round), the update of a realm that already has `realmFlow` with switches 1 and 2 in one step and the way back, the three switches rolled and backed out, the block, the direct grant flow and its removal, the amr mapper, and the sign-ins of every window. The post broker login flows (one per identity provider) and the upstream confirmation are proven by the render only (`hack/check-second-factor.py`); **not proven live yet** (they need a second realm as the upstream). The reference values that switch 1 puts on the steps are not deleted by the provider when the switch is backed out (an omitted `config` says nothing about the config, in this provider as for every omitted field): the 9 on the base steps stay, none of the block's. They have no effect on tokens: the clients lose the amr mapper, so no client gets the claim (the run pins both: the number of references and an empty amr after backing out). Removing them takes an explicit declaration in the provider; until then they stay.

