---
type: Standard
title: krateo-keycloak-realm — the realm's sign-in flow with levels
description: stepUpLadder.realmFlow, what it renders, what people notice, and what changes for clients that ask for a level.
tags: [authentication, levels, step-up, keycloak]
---

# The realm's sign-in flow records levels

`stepUpLadder.realmFlow` (off by default; needs `stepUpLadder.enabled`) makes the realm's own sign-in flow record levels, so Keycloak asks for the **existing** factor before it adds or removes one, whichever client the person is signed in through.

## What is rendered (keycloak-config-kog objects only)

* A browser flow `stepUpLadder.realmFlowAlias`: Keycloak's standard browser flow with **level 1** (the password form, and the standard "Conditional 2FA": its condition and its code form, so a code is asked for people who have a code app; the other steps of the standard one are disabled in Keycloak) and **level 2 last** (`loa-max-age` 0): a code **or** a key, with the set-up of a code app for a person who has neither.
* The portal's step-up flow in the same shape, as a **new** flow `<flowAlias>-levels`. The portal client and every `publicClients[].stepUp` client are bound to it. The previous flow is left as it is, unbound (a step cannot be turned into a sub-flow in place); with `deletionPolicy: delete` it goes away.
* A `KeycloakRealmFlowBinding` (type `browser`) binds the realm to its flow, and the portal clients' `KeycloakClientFlowBinding` objects to the new portal flow. Each waits (`spec.waitFor`) until every step of its flow exists and carries its configuration, so nothing is bound to a half-built flow; the numbers are computed from what the chart renders, and `hack/check-realm-flow.py` counts the rendered objects to prove it. Deleting the binding puts Keycloak's own flow back, so switching the setting off is: bindings first, flows after.
* The required actions `webauthn-register-passwordless` and `CONFIGURE_RECOVERY_AUTHN_CODES` are disabled: no flow of this realm accepts them, so they would have no level. `webauthn-register` is disabled too until `stepUpLadder.realmFlowSecurityKeys` is on. Only `enabled` changes; Keycloak's own name and priority are kept. The one exception is `CONFIGURE_TOTP` (the code app), whose priority is 58, so it comes after the password action (57): a person who has to choose a password and set up the code app is asked for the password first.

Rule for the chart: every factor type that a flow accepts at level 2 has a level in **every** flow bound to a client or to the realm, and every enabled credential action has its step at level 2 in every bound flow (`hack/check-realm-flow.py`). That is why the portal's flow accepts a key too.

## People who sign in through an identity provider

A sign-in through a provider of `identityProviders[]` passes by the forms of the flow, so on its own it records no level. A request for level 2 then starts at level 1 and shows a password form, to a person who has no password in this realm. With `realmFlow` every provider therefore names a flow that Keycloak runs after each of its sign-ins (`postBrokerLoginFlowAlias`, alias `<realmFlowAlias>-after-provider`):

* the sign-in at the provider counts as level 1;
* when the client asked for level 2, "code or key" follows, or the set-up of a code app for a person who has neither (the set-up part asks a person who has a key for the key first). The factor belongs to this realm; what the provider itself may have checked is not looked at.

When the sign-in is older than the client allows (`max_age`), Keycloak shows its sign-in form with the provider's button: the person goes to the provider once more and then gives the code. Nothing is rendered without `realmFlow` or without a provider.

## Security keys

`stepUpLadder.realmFlowSecurityKeys` (needs `realmFlow`, off by default) enables `webauthn-register`; both flows accept a code or a key at level 2 either way. **Before switching security keys on, every client that uses the old step-up flow has to be bound to the new one**: other charts may bind clients to it by name, and the rule above has to hold for every client. Count them in Keycloak (read-only, prints numbers and client ids only, expected 0):

    KEYCLOAK_TOKEN=... python3 hack/check-old-flow-clients.py --url <keycloak url> --realm <realm> --alias <stepUpLadder.flowAlias>

With `realmFlowSecurityKeys` the render also refuses while a `KeycloakClientFlowBinding` that this release does not own still names the old flow.

What a key does then (`e2e-realm-flow`, with a simulated key; try a real one in the browsers you support):

* A key is registered on the account page (Account security, Signing in), after the existing factor. **Known limit:** an invitation offers the code app only, because Keycloak can force one kind when a person has none; a key is added afterwards.
* For a critical action the person chooses between code and key ("Try another way"). A person with only a key is asked for the key, and no app is demanded.
* A person may have several keys; each needs a name of its own. Two are the best protection against losing one.
* **Losing one of several factors:** use another one, and delete the lost key on the account page, or let an administrator do it (admin console: Users, the person, Credentials, delete the entry). The other factors stay.
* **Losing the last one:** the person can still sign in with the password but reaches no level 2, and nothing new is offered. After an administrator has made sure who is asking and deleted the entry, the person sets up a code app at the next critical action, and can then add a new key.

## What people notice

* Plain sign-ins do not change: a person without an app signs in with the password; a person with a code app is asked for it, as before.
* Before a factor is added or removed (the account page, or `kc_action`), the existing factor is asked for. A REST removal of a code app with a token of any client of this realm is refused unless the session has level 2.
* A first factor (a person with none) is set up as before.
* A client that asks `acr_values=gold` on the realm flow gets acr `gold` now (it got `silver`, or none, before), and a person with a code app is asked for it a second time on that path (a known point, to be solved later). Tokens of re-used sessions carry the level that was reached.

## Upgrading from a release without it

Set `stepUpLadder.realmFlow: true`. Needs keycloak-config-kog 0.31.0 or later: it serves `spec.waitFor` on the flow bindings and on the sign-in steps (the set-up part of level 2 waits for its steps), checked at render for both, with the sentence "Install keycloak-config-kog >= 0.31.0 first". Update the provider first; going back, this chart first. Setting it back to `false` removes the realm binding (the realm gets Keycloak's own flow back), binds the portal clients to the previous flow again, and removes the new flows (with the delete policy). The required actions this release disabled stay as they are (nothing is rendered when it is off, so the chart cannot undo them): enable them in the admin console, or with a `KeycloakRequiredAction` that sets `enabled: true`.

## End-to-end

`hack/e2e/realm-flow.sh` (workflow `e2e-realm-flow`) runs it on kind with real browser sign-ins, starting from the published 0.22.0 and 0.24.0, the second with keycloak-config-kog upgraded in place first: the factor changes asked for the existing factor through the account console, a plain client and the portal; REST removals refused; plain sign-ins unchanged; the switch and the switch back while sign-ins run (failures outside the switch window are counted separately); sessions open before the switch; a second client bound to the old flow by its own binding object; security keys off, refused while that binding exists, and on after it is rebound. `keycloak-config-kog` is packaged from a git ref (`KOG_REF`) until the release that carries `waitFor` on both binding kinds is published.
