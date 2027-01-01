---
type: Usage
title: krateo-keycloak-realm — usage
description: Install the realm chart after keycloak-config-kog, choose password or token (XOAUTH2) mail, place the credentials Secret, rotate it, and verify mail end to end.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm
tags: [usage, smtp, xoauth2]
timestamp: 2026-11-11T00:00:00Z
---

# Usage

## Prerequisites

keycloak-config-kog >= 0.7.1 and oasgen-provider >= 0.62.0 (Chart.yaml annotations `krateo.io/requires-*`), in the same namespace, its admin token Secret synced, and a Keycloak
>= 26.2 for token mail.

## User profile

Keycloak keeps one user profile per realm (the attributes users have, and who may see or change
each), and drops any attribute it does not declare. The chart renders the whole profile as one
`KeycloakUserProfile`: Keycloak 26's default profile, verbatim from
`files/keycloak-26-default-user-profile.json` (`username`, `email`, `firstName`, `lastName` and the
`user-metadata` group), followed by `userProfile.attributes`. Keeping the built-ins byte-identical to
Keycloak's default means users that existed before the chart managed the profile, such as migrated
accounts, meet exactly the rules they met before.

The default `attributes` declare `krateo-access-request-uid`, which the joiner flow sets on each user
it creates. It is visible and editable through the Admin API only: the user never sees it in the
account console, and the account API refuses a value the user sends for it (HTTP 400,
`error-user-attribute-read-only`). Add your own attributes after it; a
redeclared built-in fails the render. Changes made to the profile in the admin console are reverted
by the KOG. Uninstalling, or setting `userProfile.enabled: false`, leaves the realm's profile as it is.

## Events

The realm records user events (sign-ins and failures, the set-password link's credential change,
profile and email changes) and admin events (what administrators and service accounts change
through the Admin API), both kept for `realm.events.expiration` (90 days). Admin events store no
request body (`includeRepresentation: false`).

What Keycloak 26.6.3 records for the joiner flow, measured:

| step | recorded |
|---|---|
| the joiner flow creates the user | admin event `CREATE USER` |
| it sends the set-password email | admin event `ACTION USER users/<id>/execute-actions-email` (a failed send records nothing) |
| the user opens the link and sets a password | user event `UPDATE_CREDENTIAL` (no `EXECUTE_ACTION_TOKEN`, no `VERIFY_EMAIL`, though the email becomes verified) |
| a person removes a credential of their own (for example a code app; an administrator's removal is an admin event) | user event `REMOVE_CREDENTIAL` (`REMOVE_CREDENTIAL_ERROR` on failure), with the person and the acting address |
| the user signs in / mistypes the password | `LOGIN` / `LOGIN_ERROR` (`invalid_user_credentials`) |

`realm.events.types` must be Keycloak EventType names. Keycloak accepts any string there without
complaint, records nothing for an unknown one, and answers HTTP 500 to an event query by it. Up to
0.3.0 this chart enabled two names that do not exist (`SEND_EXECUTE_ACTIONS`, `SEND_ERROR`), so it
recorded no user events at all. CI now checks every enabled type against the pinned list.

Each type and listener may appear once. Keycloak keeps both lists as sets and keycloak-config-kog
compares them as sets, so a duplicate would never match the realm, which would be re-PUT and never
converge. Since 0.3.2 the chart refuses a duplicate at render, naming the entry by its position, e.g.
`realm.events.types, entry number 3: the value is listed twice`.

## Confidential clients (relying parties)

`clients[]` declares confidential OIDC clients for other services, such as Keystone federating with
the realm. Each one becomes a KeycloakClient (authorization code flow, the same `groups`
claim as the portal client, optional back-channel logout) whose secret External Secrets Operator
generates once into the Secret `<clientId>-client-secret` (key `client-secret`) in the release
namespace. The relying party syncs that one Secret into its own namespace, for example with an ESO
`ExternalSecret` on the Kubernetes provider, so Keycloak and the relying party always hold the same
value. The generated Secret is never regenerated (`refreshInterval: "0"`) and survives an uninstall
(`helm.sh/resource-policy: keep`): a new value would not reach Keycloak while the client's spec is
unchanged. Requires External Secrets Operator (already a keycloak-config-kog prerequisite).
[examples/openstack-keystone](../examples/openstack-keystone/values.yaml) is the realm Keystone uses,
with back-channel logout to Horizon.

## identity-lifecycle's client

`identityLifecycle.enabled: true` renders the client identity-lifecycle authenticates with for access
requests: confidential, service account only (no browser flow, no password grant), its secret generated
once into `identity-lifecycle-idp` (key `clientSecret`) for identity-lifecycle to mount. A
`KeycloakServiceAccountRoleMapping` keeps its service account holding **exactly** `realm-management`
`manage-users`, `view-users` and `query-groups`: a role added by hand is removed. Needs
keycloak-config-kog >= 0.8.0, whose delegated kinds need Snowplow and authn wired into the
rest-dynamic-controller deployment.

### Group membership of declared users

`users[].groups` (a list of group names, e.g. `tenants`) makes a declared user a member of those realm groups. The chart renders one identity-lifecycle
`GroupMembership` per (user, group); identity-lifecycle's controller adds the user to the group in Keycloak (it waits for a user or
group that does not exist yet). Needs `identityLifecycle.enabled`, `identityLifecycle.baseURL` (the Keycloak the controller calls),
and identity-lifecycle's CRDs installed; the render fails, naming the key, otherwise. The list is authoritative: remove a group and
that membership is deleted, which removes the user from the group (the user itself is kept). Change `groups` in values and
`helm upgrade`; the membership of a changed group is a different object, created and deleted by Helm. Users who join through
identity-lifecycle's joiner flow get their memberships from it, not from here.

**A user must be in an admitted group.** While sign-in is restricted by group (`oidcConfig.enabled` with the portal client, admitting
`oidcConfig.allowedGroups`, or every name in `groups[]` when that is empty), a `users[]` entry with no `groups` key, or with groups
of which none is admitted, fails the render, naming the user by its position: it would be refused at its first sign-in
(`tenants` alone is not admitted by default). Add one of the admitted groups, or write `groups: []` when the user's membership is
managed elsewhere (no admission check applies to it). `groups: []` renders no GroupMembership and needs neither
`identityLifecycle` nor `baseURL`. With `oidcConfig.enabled: false` (or no portal client, or no admitted group) the key stays optional.

identity-lifecycle's controller must be allowed to read the Secret `identityLifecycle.secret.name` in this release's namespace,
through its `identityProvider.secretRefs` (preferred: exactly that Secret) or `secretNamespaces`. Without that the memberships never
become Ready. The end-to-end workflow installs the released identity-lifecycle with `secretRefs` and asserts the chain
(`hack/e2e/user-groups.py`).

## The IDE client (MCP)

`ideClient.enabled: true` renders `krateo-ide`, the client IDEs such as Claude Code and Cursor sign in
with when they reach the platform's MCP endpoint (`claude mcp add --transport http <name>
https://<portal host>/mcp --client-id krateo-ide --callback-port <port>`). It is public (no secret),
authorization code with PKCE S256 only, and redirects to any loopback port. Its access token carries
`preferred_username`, the same `groups` claim as the portal client (bare names, or full paths with `groupsFullPath`), and `mcp.audience`
(`ideClient.audience` before 0.7.0) in `aud`, which the MCP gateway compares byte-for-byte. Set it per install; it has no default. The
issuer is the realm's, the same as the portal's, so authn matches the IDE's user to their portal user.

**Known limit in 0.5.0, gone on current oasgen-provider.** The client has two protocol mappers
(`groups`, `mcp-audience`). Keycloak returns them in its own order, and rest-dynamic-controller up to
oasgen-provider 0.63.1 compared a list of objects by position, so after creating the client correctly
its KeycloakClient latched `Ready=False` with `DriftNotConverging`. Sign-in worked; the condition was
wrong. With oasgen-provider 0.74.0 both `krateo-krateo-ide` and `krateo-krateo-portal` reach
`Available` (measured 2026-11-16 through the installer, krateo-keycloak-realm 0.5.3, Keycloak 26).

## Personal agents: Hermes and anonymous registration (0.7.0)

Personal agents reach the same MCP endpoint as IDEs, and their access tokens must carry the same three claims authn's
`/delegate` reads: `preferred_username`, bare-name `groups`, and `mcp.audience` in `aud`. Lightweight access tokens stay
off on every MCP client: they would drop `sid`, which authn requires of a user token.

**Hermes** (`hermesClient.enabled`) is pre-registered: `hermes`, public, PKCE S256, redirect exactly
`http://127.0.0.1/callback`. Keycloak matches a registered `http://127.0.0.1/<path>` on **any port** (measured on 26.6.3)
and refuses `localhost`, so Hermes must bind `127.0.0.1`.

**The `mcp` client scope** is rendered whenever any MCP client is on, and assigned as **optional** to `krateo-ide` and
`hermes` (`KeycloakClientOptionalClientScope`). Every MCP client requests `scope=mcp`, which the gateway advertises, and
Keycloak answers a requested scope the client does not hold with a hard `invalid_scope` (measured). A client's scope list
is create-only in Keycloak, so the assignment is its own CR and also works on a client that already exists. These two
clients carry the same claims inline; a token then holds the audience and `groups` once (measured).

**Anonymous registration** (`agentRegistration.enabled`) lets an agent such as OpenClaw register its own client at
`/realms/<realm>/clients-registrations/openid-connect`, with no admin token. The chart makes that safe:

| Object | What it enforces |
|---|---|
| `mcp` client scope (fixed id) + 3 `KeycloakClientScopeProtocolMapper`s | the claims above. The agent registers with `"scope": "mcp offline_access"` and authorizes with the same; `"openid mcp"` at registration is refused. The scope's id is derived from the realm name, so the mappers can name it; they follow `mcp.audience` when the host changes (Keycloak ignores mappers on a scope update, hence one CR per mapper) |
| Trusted Hosts (adopted) | redirect and client URIs only on `127.0.0.1`, plus the hosts in `agentRegistration.trustedClientHosts` for the website and the logo; the registering host is not checked (agents register from anywhere) |
| Allowed Client Scopes (adopted) | `mcp` and `offline_access`, plus the realm's own default and default-optional scopes (`email`, `profile`, `roles`, `phone`, ...): `allow-default-scopes` stays `true`, because Keycloak refuses a registration otherwise. Any other scope of the realm, or an unknown one, is refused (measured). OpenClaw always asks for `offline_access`: its MCP SDK adds it whenever discovery offers it |
| Max Clients Limit (adopted) | `agentRegistration.maxClients` registered clients in the realm |
| `krateo client-disabled` (created) | every registered client starts **disabled** until a realm admin enables it |
| `agent-dcr` client profile + policy | on anonymous registrations: PKCE S256, loopback http only, full scope off, and a redirect of exactly `http://127.0.0.1[:port]/oauth/mcp/callback` (OpenClaw with its Gateway running) or `/oauth/callback` (its CLI login). `localhost`, public hosts and any other path are refused |
| `CLIENT_REGISTER`, `CLIENT_DELETE` event types | added to `realm.events.types`: identity-lifecycle's cleanup finds clients registered more than 7 days ago and never enabled from these events and the realm's admin events |

At sign-in a registered client may request exactly the scopes it registered for, plus `openid`; anything else is
`invalid_scope` (measured). Full scope is off on registered clients, so requesting `roles` adds no role the client is not mapped to, and every scope a
client asks for is listed on the consent screen.

A registered client requires **consent**, so the user's first sign-in shows Keycloak's consent screen ("Offline Access",
"mcp"). Its refresh token is an **offline** one; `realm.offlineSessions.maxLifespan` (default 30 days) caps it, so an agent
signs in again at least every 30 days. The cap is realm-wide and applies to every client's offline sessions; `0` removes it
(Keycloak's default, under which an offline session that keeps being used never expires). Removing a user from their group
takes effect at the agent's next refresh: the new access token has no `groups`, and authn refuses it.

**Ending an agent's access** is done in Keycloak, and takes effect at the agent's next refresh: it lasts until the current
access token expires, and authn issues nothing that outlives that token (at most 15 minutes per exchange). authn verifies
tokens, not Keycloak sessions, and has no sign-out of its own. Measured on 26.6.3, with one browser sign-in shared by the
portal, an IDE and an agent:

| Action | The agent's offline session |
|---|---|
| the user signs out of the portal | **keeps working** (the portal's and the IDE's sessions end) |
| an administrator signs the user out (Sessions, Sign out) | **keeps working** |
| revoking the user's consent to the client | ends, for good |
| disabling the client | stops; enabling it again **revives the same token** |
| disabling the user | stops while disabled |
| removing the user from their group | the refreshed token has no `groups`, so authn refuses it |

To end one agent for good, revoke the consent. An agent works only for a person who has signed in to the portal at least
once.

The three default policies are **adopted** (found by name and sub-type) and always `orphan`, whatever `deletionPolicy`
says: deleting a CR must never remove a constraint from the realm. The client profiles and policies CRs own the realm's
**whole** (non-global) profile and policy lists.

Registration requires the realm's user events to be on and kept at least 14 days, and its admin events to be on, or the
render fails: the cleanup reads registrations older than 7 days, and a client an admin enabled and later disabled (an
admin event on it) is never cleaned up.

## Changing the spec can delete keys from the realm's attributes

Keycloak fills some maps with server-side keys the chart does not declare, and the KOG's update sends
each map **whole**. What that does depends on the object, so it was measured rather than assumed
(2026-11-16, oasgen-provider 0.74.0: a free-form probe key seeded through the Admin API, then a spec
change through the installer, Keycloak read before and after):

| object | map | on a spec-change update |
|---|---|---|
| `KeycloakRealm krateo` | `attributes` | **keys are deleted**: the probe key and `realmReusableOtpCode` were gone. Seven defaults (`ciba*`, `oauth2DeviceCodeLifespan`, `oauth2DevicePollingInterval`, `parRequestUriLifespan`) came back, because Keycloak regenerates them, so a check that watched only those would pass for the wrong reason |
| `KeycloakClient krateo-krateo-portal`, `krateo-krateo-ide` | `attributes` | **nothing is deleted**: Keycloak's client update keeps keys the request omits (the probe and `backchannel.logout.*`, `realm_client` all survived a real update) |

The first row is from before keycloak-config-kog 0.10.0. Since then the realm's attributes are merged as well: a key the chart no longer names STAYS in Keycloak
(measured 2027-01-01 with keycloak-config-kog 0.37.0: `krateoPrivacyNotice` was still there after going back to chart 0.33.2). So a setting that was switched on is switched
off first, e.g. `realm.privacyNotice.enabled: false`, applied, and only then is its block removed or an older chart installed.

oasgen-provider 0.74.0's `UnmodelledKeysWouldBeRemoved` Warning names keys for both kinds; for clients
it is a false positive, since the warning cannot tell a vendor that replaces a map from one that merges
it. It fires only on a resync and compares one level deep, so its silence is not evidence either.

So anything set on the realm's `attributes` outside the chart (by hand or by another tool) is lost on
the next spec change. The chart deliberately does not copy Keycloak's defaults into the CR: Keycloak
adds defaults between releases, and a copied list would silently miss the new ones. The fix is
keycloak-config-kog declaring these maps as partial fields (merged with what Keycloak holds), which
needs oasgen-provider >= 0.77.0. Until that release, keep spec changes rare.

## Mail

Password mode (`realm.smtp.authType: basic`): the Secret holds `username` and `password`.

Token mode (`realm.smtp.authType: token`, e.g. Microsoft 365, which disables password SMTP AUTH):
the Secret holds `username` (the sending mailbox) and `clientSecret` (the OAuth2 client secret);
`realm.smtp.token.url`, `.clientId` and `.scope` are values. Keycloak fetches a client-credentials
token and logs in with `AUTH XOAUTH2`. Place the Secret without echoing the secret or exposing it in
process arguments:

```console
$ read -rs -p 'client secret: ' CS && printf %s "$CS" | kubectl -n krateo-system create secret generic \
    keycloak-smtp --from-literal=username=noreply@example.com --from-file=clientSecret=/dev/stdin; unset CS
```

### Producing the Secret with External Secrets Operator

Instead of creating the Secret by hand, `realm.smtp.credentialsSecret.externalSecret` (off by default) renders ONE
`ExternalSecret` (`external-secrets.io/v1`) named like the Secret, with `creationPolicy: Owner`, that produces it from a secret
store. The username is written under `userKey`, and only the secret the `authType` uses: `password` under `passwordKey` (basic)
or `clientSecret` under `clientSecretKey` (token). `key` is the REMOTE key in the store, `property` an optional field of it.

```yaml
realm:
  smtp:
    enabled: true
    # ... host, from, authType ...
    credentialsSecret:
      name: keycloak-smtp
      externalSecret:
        enabled: true
        secretStoreRef: {kind: ClusterSecretStore, name: example-store}
        username: {key: example/smtp, property: user}
        clientSecret: {key: example/smtp, property: client-secret}   # authType token; password for basic
```

The render is refused, naming the key path, when `realm.smtp.enabled` is off, `realm.smtp.auth` is not `"true"`, the store name is
empty, the remote key of the user or of the secret the `authType` uses is missing, or the cluster does not serve
`external-secrets.io/v1` `ExternalSecret` (offline: `--api-versions external-secrets.io/v1/ExternalSecret`).
The ExternalSecret carries `helm.sh/resource-policy: keep`: identity-lifecycle reads the same Secret, so an uninstall must not drop it.

**Taking over a Secret created by hand.** Switch the option on with the Secret still in place. With `creationPolicy: Owner`
(External Secrets Operator 2.15.0, read from its source), an existing Secret that no other controller owns is updated in place,
keeping its UID, and gets the owner reference; a Secret owned by another ExternalSecret is refused. The realm keeps referencing the same Secret name, so it stays Ready.

**Rotating.** ESO re-reads the store every `refreshInterval` and updates the Secret in place; the controller notices that and sends the
realm again (see Rotating credentials below). The measured way is changing `credentialsSecret.name` (the new ExternalSecret produces the new Secret), then delete
the old ExternalSecret and Secret yourself: both are kept on removal.

## Rotating credentials

Create a new Secret, set `realm.smtp.credentialsSecret.name` to it, upgrade, send a test email, then
delete the old Secret. The controller re-sends within about a minute (measured). Since oasgen-provider
0.65.0 it also notices a write to the referenced Secret itself and re-sends at its next resync, about 3
minutes (read from its code, not measured with a realm's SMTP Secret). Microsoft
Entra client secrets expire (at most 24 months), so plan the rotation.

## Verifying

A wrong or missing credential does not fail at apply time: the realm reconciles, and sending fails
with HTTP 500 from execute-actions-email and `KC-SERVICES0029` in the Keycloak log. Keycloak stores
no `SEND_ERROR` event for an administrator-triggered email, so the caller's non-204 is the signal.

## Sign-in (authn)

Where authn is installed, the chart also renders authn's `OIDCConfig` (`oidcConfig.*`), derived from
the same client and groups, so the portal shows "Sign in with Keycloak". The client is public: authn
requires the portal's PKCE verifier and no secret exists.

authn does not verify ID-token signatures; it relies on receiving the token directly from the token
endpoint over **TLS** (OIDC Core 3.1.3.7). Keep that exchange on https:

- **Default:** authn reads discovery from the public `keycloakUrl`, over the public TLS certificate.
  The cluster's pods must reach that public host.
- **In-cluster:** authn calls Keycloak at its https Service inside the cluster. People still use the public address. See below.

Always give `discoveryUrl` an `https` address. The notes of the release warn about an `http` one.

### In-cluster

authn reads Keycloak's discovery document at the address of Keycloak's Service, and trusts the private certificate authority that signed the
certificate there. With Keycloak's option `hostname-backchannel-dynamic` the document then names:

| address | asked at the Service | asked through the public host |
|---|---|---|
| issuer, sign-in page, sign-out | public | public |
| token, userinfo, signing keys | in-cluster | public |

So tokens keep the public issuer, and nothing changes for people or for other clients.

It takes three charts. In this example Keycloak is `keycloak` in the namespace `keycloak-system` (its Service is `<keycloak.name>-service`), authn
and this chart are in `krateo-system`, and the public address is `https://keycloak.example.com`.

**1. krateo-private-ca** (with cert-manager, approver-policy and trust-manager, as its own usage page describes) signs the certificate for Keycloak's two Service names, and publishes the authority's public certificate as a Secret in
authn's namespace:

```yaml
issuance:
  - name: keycloak
    namespaces:
      - keycloak-system
    dnsNames:
      - keycloak-service.keycloak-system.svc
      - keycloak-service.keycloak-system.svc.cluster.local
bundle:
  secret:
    enabled: true
    name: keycloak-ca
    key: ca.crt
    namespaces:
      - krateo-system
```

`bundle.secret` needs trust-manager to be allowed to write that one Secret, in trust-manager's own values:

```yaml
secretTargets:
  enabled: true
  authorizedSecrets:
    - keycloak-ca
```

**2. The keycloak chart** has the certificate issued, serves it on port 8443, and keeps its public `hostname`:

```yaml
keycloak:
  hostname: https://keycloak.example.com
  http:
    tlsSecretName: keycloak-tls
    certificate:
      enabled: true
      issuerRef:
        kind: ClusterIssuer
        name: krateo-private-ca
  additionalOptions:
    - name: hostname-backchannel-dynamic
      value: "true"
```

Where `keycloak.networkPolicy.https` lists who may connect, authn has to be in the list.

**3. This chart**, once the Secret `keycloak-ca` is in `krateo-system` and Keycloak serves the certificate:

```yaml
oidcConfig:
  keycloakUrl: https://keycloak.example.com
  discoveryUrl: https://keycloak-service.keycloak-system.svc:8443/realms/krateo/.well-known/openid-configuration
  tlsCA:
    name: keycloak-ca
    key: ca.crt
```

`krateo` in the address is `realm.name`. The same two settings go into the OIDCConfig of every `publicClients[]` entry.

What to know about `tlsCA`:

- It needs authn and authn-crds 0.93.0 or later. Where the installed OIDCConfig kind has no `spec.tlsCA`, the render fails and says so.
- authn trusts **only** the certificates in that Secret for Keycloak, not the system roots as well. The Secret may hold several certificates.
- Put each certificate on lines of its own. trust-manager writes the authority's certificate without a line break at its end: add one before you append
  another certificate. Two certificates joined on one line (`-----END CERTIFICATE----------BEGIN CERTIFICATE-----`) can't be read, neither of them.
- The Secret must be in this release's namespace, which is authn's own. authn reads it at every sign-in, so a changed authority counts from the next one.
- Name a Secret that holds the public certificate and nothing else. Never name the authority's own Secret (`krateo-private-ca` in `cert-manager`) or the
  one Keycloak serves from (`keycloak-tls`): both hold a private key.
- With an empty `discoveryUrl`, authn calls the public address, and that certificate must then be signed by an authority in the Secret.

| what sign-in answers | meaning |
|---|---|
| `OIDCDiscoveryFailed` | Keycloak can't be reached at `discoveryUrl`, or its certificate isn't signed by an authority in the Secret |
| `OIDCConfigLookupFailed` | the Secret doesn't exist in authn's namespace |
| `OIDCConfigInvalid` | the key in the Secret holds no certificate authn can read, for example because two are joined on one line |

**When Keycloak's certificate is renewed**, the Keycloak operator replaces the Keycloak pod. With one instance nobody can sign in meanwhile: 22 seconds in
the one run measured (kind, one instance), and Keycloak served the new certificate 43 seconds after the renewal began. Several instances were not measured.
Nothing has to be changed in this chart: the authority stays the same.

**Signing out.** The sign-out address stays public. Without `providerSignOut` only the person's browser uses it. With `oidcConfig.providerSignOut`, authn
calls it too: authn must then reach the public address, and the Secret must also hold the authority that signed the public certificate. Otherwise
people are signed out of the portal and end on Keycloak's own sign-out page.

**Going back.** Remove `discoveryUrl` and `tlsCA` together, in one change: authn then calls the public address again and trusts the system roots. Only
then take the certificate away from Keycloak.

`hack/e2e/internal-address.sh` runs this set-up on kind.

### Step-up

`oidcConfig.stepUp` (needs authn-crds 0.31.0 or later, the first release whose OIDCConfig declares `spec.stepUp` with the constraints used here) lets this provider serve
`POST /oidc/stepup`. Unset, no `stepUp` key is rendered and authn advertises no step-up. Example:

```yaml
realm:
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
oidcConfig:
  stepUp:
    acrValues:
      - gold
    maxAge: 5m
    ttl: 15m
```

`acrValues` is required and `maxAge`/`ttl` are optional (authn defaults: 5m, 15m). `ttl` must be 10m or more (authn refuses less, so the render fails; the portal frontend also needs 10m for its
step-up session), and `maxAge` above zero; both are hours, minutes and seconds only. `realm.attributes["acr.loa.map"]` is the
realm's acr-to-level map, and Keycloak only issues the acr values in it; when it is set the chart refuses an
`acrValues` entry that is not one of its keys. When it is not set the chart does not check.

### The step-up ladder (0.8.0)

`oidcConfig.stepUp` alone only makes authn ask Keycloak for `acr_values=gold`; Keycloak's default browser flow never prompts for
a second factor, so the acr it returns is not `gold`. `stepUpLadder.enabled: true` renders the flow that does, bound to the
portal client (`parentClient`) only: a realm-wide browser flow would change every client's sign-in. It is off by default and
needs keycloak-config-kog >= 0.19.0 (`KeycloakClientFlowBinding`); the render fails, naming the kind, where it is not served.

```yaml
realm:
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
oidcConfig:
  keycloakUrl: https://keycloak.example.com
  stepUp:
    acrValues:
      - gold
    maxAge: 5m
    ttl: 15m
stepUpLadder:
  enabled: true
```

The flow (alias `krateo-portal-stepup`, `stepUpLadder.flowAlias`):

```text
krateo-portal-stepup
+-- Cookie                                       ALTERNATIVE
+-- Identity Provider Redirector                 ALTERNATIVE   (a kc_idp_hint login still redirects)
+-- krateo-portal-stepup-forms (subflow)         ALTERNATIVE
    +-- ...-loa1 (subflow)                       CONDITIONAL   level 1 (silver)
    |   +-- Condition - Level of Authentication  REQUIRED      level 1, loa-max-age 36000
    |   +-- Username Password Form               REQUIRED
    +-- ...-loa2 (subflow)                       CONDITIONAL   level 2 (gold)
        +-- Condition - Level of Authentication  REQUIRED      level 2, loa-max-age 0
        +-- OTP Form                             REQUIRED
```

- A plain sign-in (no `acr_values`) is level 1: cookie, or username and password, with no OTP prompt, exactly as today. The
  token carries the acr that `acr.loa.map` gives level 1 (`silver`).
- `acr_values=gold` is level 2: the OTP form on top. A user who has no authenticator yet is sent to `CONFIGURE_TOTP` (the
  chart enables that required action; it is not a default action, so nobody is forced to enroll at a plain sign-in).
- The Identity Provider Redirector sits where Keycloak 26.6.3's default `browser` flow has it (cookie 10, kerberos 20,
  redirector 25, forms 30; `DefaultAuthenticationFlows.browserFlow`), so a `kc_idp_hint` login keeps redirecting. Kerberos,
  disabled by default, and the realm's other flows are untouched. Forgot Password and required actions such as
  `UPDATE_PASSWORD` work as in the default flow.
- `stepUpLadder.flowAlias` must not be a Keycloak built-in flow's alias (`browser`, `registration`, `clients`, `forms`, ...): the chart's flow would adopt and rewrite it; the render refuses it.
- The render requires `realm.attributes["acr.loa.map"]` to map an acr to level 1 and one to level 2, `parentClient.enabled`,
  and, when `oidcConfig.stepUp` is set, every `acrValues` entry to map to level 2: an acr of level 1 would be satisfied by the
  password and the second factor would never be asked.

**Max ages.** The conditions' `loa-max-age` are fixed, not values: level 1 is 36000 seconds (Keycloak's own default), level 2 is 0.
Each says how long a reached level counts for a later request of the same SSO session; 0 means never, so every level 2 request asks
for the OTP again. authn sends `max_age=<oidcConfig.stepUp.maxAge>` (300 for `5m`) on the step-up request, which is the OIDC
`max_age` parameter and a different clock: Keycloak compares it with the SSO session's `auth_time`.

The level-2 (gold) max age is 0 on purpose: Keycloak then asks for a fresh OTP on every gold request and issues a fresh
`auth_time`, which authn's step-up freshness check (`spec.stepUp.maxAge`) relies on. A level-2 max age above authn's `maxAge`
would let Keycloak answer from the SSO session with an old `auth_time`, and authn refuses those step-ups
(`StaleAuthentication`): that is fail-closed, but it breaks step-up. That is why it is not a values key.

| Step-up request | What Keycloak asks | Why |
|---|---|---|
| `acr_values=gold`, `max_age=300`, signed in less than 5 minutes ago | the OTP only | the session is recent enough, and level 1 is remembered (level 1's max age) |
| the same, signed in more than `max_age` seconds ago | the password, then the OTP | `max_age` forces a fresh sign-in; the `gold` token then has a fresh `auth_time`, which authn requires within its own `maxAge` |

**Upgrade note.** The render checks `.Capabilities.APIVersions` for `KeycloakClientFlowBindingConfiguration`. On a real cluster that
kind only appears after oasgen-provider has reconciled keycloak-config-kog 0.19.0's RestDefinitions, so enabling
`stepUpLadder` in the same `helm upgrade` that first installs keycloak-config-kog 0.19.0 fails the render. Enable it in a later
upgrade, once the kind is served. `CONFIGURE_TOTP` is a built-in action that Keycloak registers in every realm at creation
(`DefaultRequiredActions.addConfigureTotpAction`); the chart's CR adopts it by alias and is always `orphan`, so removing the
chart never unregisters it.
Its priority is 58, after Keycloak's own password action (57): a person who has to choose a password and set up the code app is asked for the password first.

The kind end-to-end (`.github/workflows/e2e-stepup-ladder.yaml`, `hack/e2e/`) checks, on kind with Keycloak 26.6.3 and authn
0.62.0: the binding read back from Keycloak; a plain sign-in returns `silver` with no OTP prompt; a step-up within `max_age` asks
only for the OTP and returns `gold`; one past `max_age` asks for the password then the OTP; authn's `/oidc/stepup` grants
`krateo:loa:2` and `/strategies` advertises the step-up; the Forgot Password link and a reset mail; `UPDATE_PASSWORD`;
`CONFIGURE_TOTP` for a user without OTP; and a `kc_idp_hint` redirect.

Measured on GKE (authn 0.41.0, Keycloak 26.6.3, installed through a CompositionDefinition on
core-provider 2.13.82, in-cluster https discovery with a public issuer): the OIDCConfig is rendered;
a member of `tenants` signs in with PKCE and gets username `alice` and groups `[tenants]`; a user in
no allowed group is refused with 403.

## Public clients for native and command-line apps

`publicClients[]` adds public OIDC clients (no secret) for apps that open the system browser and listen on a loopback port. Each entry renders
a `KeycloakClient` through the same helper as the portal client: authorization code with PKCE S256, no direct access grant, implicit or service
account, the `groups` claim in the realm-wide shape (`groupsFullPath`), and the realm's default client scopes, so the ID token carries `groups`,
`preferred_username`, `email` and `acr` as the portal's does.

```yaml
stepUpLadder:
  enabled: true
realm:
  attributes:
    acr.loa.map: '{"silver":1,"gold":2}'
publicClients:
  - clientId: example-cli
    name: Example CLI
    redirectUris:
      - http://127.0.0.1:8250/callback
    stepUp: true
    oidcConfig:
      enabled: true
      name: example-cli
      redirectURI: http://127.0.0.1:8250/callback
      stepUp:
        acrValues:
          - gold
```

- `redirectUris` are exact; a wildcard is refused (a public client has no secret, so the redirect URI is what keeps a code from another page).
  For a loopback URI Keycloak matches the port loosely (RFC 8252 section 7.3), so the port in the list is not binding.
- `stepUp: true` binds the ladder's browser flow to the client as well; `acr_values=gold` then asks the OTP and `max_age` is honoured.
- `oidcConfig` renders an authn `OIDCConfig` with the portal's issuer and discovery URL (so `oidcConfig.keycloakUrl` is required), the entry's
  `clientID`, no secret, and the portal's `allowedGroups` unless overridden. `listed` defaults to `false`: `GET /strategies` does not advertise
  it, so the portal shows no button for it, while `/oidc/login` and `/oidc/stepup` still serve it by name. The CRD field `listed` exists from
  authn-crds 0.63.0; on an older authn CRD it would be pruned and authn (whose default for an absent `listed` is listed) would advertise the client.
  So the render fails, naming `publicClients[N].oidcConfig.listed`, where the cluster's CRD (read with `lookup`) lacks the field; an offline
  `helm template` has no cluster to read and skips the check.
- Checked in CI by `hack/check-public-clients.py` (render, refusals, the default render equal to the previous release's) and end to end on kind
  against Keycloak 26.6.3 and 26.8.3 by `hack/e2e/public-clients.sh`.
