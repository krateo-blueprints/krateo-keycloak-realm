---
type: Standard
title: krateo-keycloak-realm — the realm's sign-in flow with levels
description: stepUpLadder.realmFlow, what it renders, what people notice, and what changes for clients that ask for a level.
tags: [authentication, levels, step-up, keycloak]
---

# The realm's sign-in flow records levels

`stepUpLadder.realmFlow` (off by default; needs `stepUpLadder.enabled`) makes the realm's own sign-in flow record levels, so Keycloak asks for the **existing** factor before it adds or removes one, whichever client the person is signed in through.

## What is rendered (keycloak-config-kog objects only)

* A browser flow `stepUpLadder.realmFlowAlias`: Keycloak's standard browser flow with **level 1** (the password form, and the standard "Conditional 2FA", unchanged: a code is asked for people who have a code app) and **level 2 last** (`loa-max-age` 0): a code **or** a key, with the set-up of a code app for a person who has neither.
* The portal's step-up flow in the same shape, as a **new** flow `<flowAlias>-levels`. The portal client and every `publicClients[].stepUp` client are bound to it. The previous flow is left as it is, unbound (a step cannot be turned into a sub-flow in place); with `deletionPolicy: delete` it goes away.
* A `KeycloakRealmFlowBinding` (type `browser`) binds the realm to its flow. It waits (`spec.waitFor`) until every step of the flow exists and carries its configuration; the two numbers are computed from what the chart renders, and `hack/check-realm-flow.py` counts the rendered objects to prove it. Deleting the binding puts Keycloak's own flow back, so switching the setting off is: bindings first, flows after.
* The required actions `webauthn-register-passwordless` and `CONFIGURE_RECOVERY_AUTHN_CODES` are disabled: no flow of this realm accepts them, so they would have no level.

Rule for the chart: every factor type that a flow accepts at level 2 has a level in **every** flow bound to a client or to the realm. That is why the portal's flow accepts a key too.

## What people notice

* Plain sign-ins do not change: a person without an app signs in with the password; a person with a code app is asked for it, as before.
* Before a factor is added or removed (the account page, or `kc_action`), the existing factor is asked for. A REST removal of a code app with a token of any client of this realm is refused unless the session has level 2.
* A first factor (a person with none) is set up as before.
* A client that asks `acr_values=gold` on the realm flow gets acr `gold` now (it got `silver`, or none, before), and a person with a code app is asked for it a second time on that path. Tokens of re-used sessions carry the level that was reached.

## Upgrading from a release without it

Set `stepUpLadder.realmFlow: true`. Needs a keycloak-config-kog that serves `KeycloakRealmFlowBinding` with `spec.waitFor`, checked at render. Setting it back to `false` removes the bindings (the realm gets its own flow back), then the new flows (with the delete policy), and binds the portal to its previous flow again.
