---
type: Guide
title: krateo-keycloak-realm — second factor
description: A second factor (code app or security key) at every sign-in for the members of the given groups; what the chart renders, what was measured on Keycloak 26.8.3, and what to do at every Keycloak update.
tags: [second-factor, mfa, authentication, keycloak]
---

# Second factor

`secondFactor.enabled` (off by default) asks the members of the named groups for a code (an authenticator app) or a security key at **every** sign-in, whatever the way in. Nothing is rendered, and nothing in Keycloak changes, while it is off: the default render is byte-identical to the chart without the setting.

## Values

| key | meaning |
|---|---|
| `secondFactor.groups` | names of groups declared in `groups[]`; the chart sets the group attribute on exactly these |
| `secondFactor.attribute.name` / `.value` | the group attribute the condition reads (default `second-factor: required`) |
| `secondFactor.flowAlias`, `directGrantFlowAlias` | aliases of the realm browser flow and the direct grant flow |
| `secondFactor.referenceMaxAge` | max age of every reference value; 0 = the longest session the realm can hold |
| `secondFactor.upstreams[]` | OIDC identity providers whose own second factor counts: `alias`, `claim` (`amr` or `acr`), `acceptedValues` (plain values) |

It needs `stepUpLadder.enabled`, `userProfile.enabled` and `realm.attributes["acr.loa.map"]` with a level 1 and a level 2 acr. The "Forgot password?" flow is a separate setting; the second factor requires it to be on and does not render it.

## What is rendered (keycloak-config-kog objects only)

* A group attribute on every named group. The "user attribute" condition with `include_group_attributes` reads it for subgroups too, so nobody can take themselves out of the rule.
* **One block**, built by one helper and used in every flow: `[member?] -> has a code app or a key: ask for one of them -> has none: set up a code app now`. The block is a **CONDITIONAL** sub-flow whose **first child is the group condition**. A REQUIRED block that holds only conditional children fails every ordinary person (Keycloak raises an authentication flow exception); this was measured.
* The realm browser flow and the portal's step-up flow, both as ladders: level 1 = password (reference `pwd`), the block and, in the realm flow only, Keycloak's standard "code if you have one" for people outside the groups; level 2 **last** = code or key, always asked (`loa-max-age` 0). Keycloak reads the level of each credential from its last occurrence in the flow, so removing a factor needs level 2: a session at level 1 is refused (403 "Insufficient level of authentication"), and the account page's delete action steps up by itself.
* The direct grant flow: members are refused (a password grant cannot ask for a second factor); the others sign in as before.
* Per identity provider a post broker login flow that starts with `allow-access-authenticator` REQUIRED (without it a CONDITIONAL-only flow ends the sign-in with an error) and then the block. A provider listed in `upstreams` is skipped only when its token confirmed a factor: the provider's mapper writes the claim into an admin-only user attribute at every sign-in (a missing claim empties it), and a silent step puts the fixed value `upstream_mfa` into `amr` and `acr` for that session. A SAML provider, or one that is not listed, is always asked for ours.
* `KeycloakRealmFlowBinding` objects (browser, directGrant) bind the realm's flows. Deleting a binding restores Keycloak's built-in flow; switching the setting off removes the bindings first, then the flows, so there is no gap.
* `spec.secondFactor` in **every** OIDCConfig the chart renders (the command-line clients' too): `claim: amr`, with `pwd` = password, `otp` = otp, `pop` = security_key, `upstream_mfa` = external_second_factor. It needs authn-crds newer than 0.81.0; the render fails with a sentence if the installed CRD has no such field.

## Reference max age

Every step that proves a factor carries `default.reference.value` and `default.reference.maxAge`. The age is the realm's longest session (the larger of `ssoSessionMaxLifespan`, 10 h when unset, and the remember-me maximum). A shorter age empties `amr` while the session lives. It is a different setting from the level 2 condition's `loa-max-age`, which stays 0.

## Measured on Keycloak 26.8.3 (summary)

* Wrong codes count like wrong passwords (brute force); nobody without the password can reach the code page, so nobody can lock another person's second factor.
* Adding a second code app or key within five minutes of the code asks for the code first; later it asks for the password, then the code.
* Mailed links (set password, e-mail confirmation) open in a foreign browser without a session and without a way into the portal; in a browser that holds another account's session they are refused and keep that session.
* `amr` is `[pwd]`, `[pwd, otp]` or `[pwd, pop]`; after the reference max age it is `[]`; the first set-up says `[pwd]` only.

## Every Keycloak update

The silent `upstream_mfa` step puts a configuration on `allow-access-authenticator`, which Keycloak documents as not configurable (the factory says so); it is honoured on 26.8.3. The end-to-end arm (added once the KOG serves `KeycloakRealmFlowBinding`) takes the Keycloak image as an input and **fails loudly** if a Keycloak stops honouring it (the claim would vanish and every confirmed customer would be asked twice, or, worse, the claim would be missing silently). Run it with the new image at every Keycloak update.
