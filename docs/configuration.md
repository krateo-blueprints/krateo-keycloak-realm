---
type: Configuration
title: krateo-keycloak-realm — configuration
description: The values surface: deletion policy, the KOG Configuration and token Secret, realm settings and mail (password or token), groups, and the portal client.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm
tags: [configuration]
timestamp: 2026-11-11T00:00:00Z
---

# Configuration

| value | default | meaning |
|---|---|---|
| `deletionPolicy` | `orphan` | `orphan`: deleting a resource leaves the Keycloak object; `delete`: removes it |
| `resourceGroup` | `keycloak.ogen.krateo.io` | the KOG's API group (match keycloak-config-kog's `resourceGroup`) |
| `configuration.name` | `keycloak-admin` | name of the per-kind Configurations |
| `configuration.tokenSecret.{name,key}` | `keycloak-admin-token` / `token` | the KOG's token Secret, in the release namespace |
| `realm.name` / `displayName` / `enabled` | `krateo` / `Krateo` / `true` | |
| `realm.registrationAllowed` | `false` | accounts only through an administrator-approved joiner flow |
| `realm.resetPasswordAllowed` / `verifyEmail` / `loginWithEmailAllowed` | `true` | |
| `realm.actionTokenGeneratedByAdminLifespan` | `259200` | set-password link lifetime, seconds (72 h) |
| `realm.rememberMe` | `false` | the Remember me checkbox on the sign-in page. A ticked session gets a persistent identity cookie and `rememberMeSessions`' timeouts; unticked sessions are unchanged |
| `realm.rememberMeSessions.idleTimeout` / `maxLifespan` | `0` / `0` | SSO idle / max lifespan (seconds) of a Remember me session; `0` = the realm's ordinary SSO timeouts. Needs keycloak-config-kog >= 0.9.2, whose CRD declares them (an older one prunes them silently) |
| `realm.events.{enabled,types,listeners}` | on, 23 types (logins, the set-password link, credential/profile/email changes), `jboss-logging` | `types` must be Keycloak EventType names: CI checks them against `hack/testdata/keycloak-26.6.3-event-types.json` |
| `realm.events.expiration` | `7776000` (90 days) | seconds Keycloak keeps user events, and admin events when they are on |
| `realm.attributes` | `{}` | extra Keycloak realm attributes, string to string, merged with the `adminEventsExpiration` attribute the chart derives from `realm.events.expiration`. Setting `adminEventsExpiration` here fails the render; use `realm.events.expiration`. For step-up authentication, declare the level-of-assurance map as a JSON string: `acr.loa.map: '{"silver":1,"gold":2}'` (silver = 1, gold = 2) |
| `realm.adminEvents.{enabled,includeRepresentation}` | `true` / `false` | record Admin API changes; `includeRepresentation` would store each change's JSON body (personal data for users) |
| `realm.smtp.enabled` | `false` | when true, `host` and `from` are required |
| `realm.smtp.{host,port,from,fromDisplayName,replyTo,auth,starttls,ssl}` | port `"587"`, auth/starttls `"true"`, ssl `"false"` | all strings |
| `realm.smtp.authType` | `basic` | `basic` or `token` |
| `realm.smtp.token.{url,clientId,scope}` | scope `https://outlook.office365.com/.default` | required in token mode |
| `realm.smtp.credentialsSecret.{name,userKey,passwordKey,clientSecretKey}` | `keycloak-smtp`, `username`, `password`, `clientSecret` | |
| `groups[]` | `admins`, `devs`, `sre`, `tenants` | `{name, attributes?}`; names are emitted verbatim in the token's `groups` claim and become the user's Kubernetes groups with no mapping layer, so they must match RBAC subjects (on Krateo: `admins`, `devs`, `sre`); names must not start with `/`, `system:` or `krateo:`. `attributes` maps each key to a list of strings (`{pf: ["a"]}`) and needs keycloak-config-kog >= 0.10.0: an older KeycloakGroup CRD types each value as a string and refuses the group (measured), and from 0.10.0 keys Keycloak already holds are kept on update |
| `users[]` | `[]` | realm users this chart owns, e.g. a demo's personas: `{username (3-255 characters, the realm user profile's username rule), name?, firstName?, lastName?, email?, emailVerified?, enabled? (default true)}`; `name` is the KeycloakUser object name (default `<realm>-<username>`): set it to the existing CR's name to adopt a hand-made user in place. **No credentials are rendered**: a user sets the first password with the login page's "Forgot password?" (`realm.resetPasswordAllowed` + `realm.smtp`). Each KeycloakUser carries `helm.sh/resource-policy: keep` and the chart's `deletionPolicy`, so neither an uninstall nor a feature-off deletes a person. Group membership is not set here (identity-lifecycle's GroupMembership manages it). Put real addresses only in private values. The chart always renders the `KeycloakUserConfiguration` users need (with keep); an existing hand-made one of the same name is adopted in place |
| `userProfile.enabled` | `true` | render the realm's whole user profile (needs keycloak-config-kog >= 0.7.0): Keycloak's default `username`, `email`, `firstName`, `lastName` verbatim, then `attributes` |
| `userProfile.attributes[]` | `krateo-access-request-uid` (admin view/edit only, length <= 36) | Keycloak attribute shape: `name`, `displayName`, `group`, `multivalued`, `validations`, `annotations`, `required`, `permissions{view,edit}`, `selector`; a built-in name is refused |
| `parentClient.{enabled,clientId,name,rootUrl}` | `true`, `krateo-portal`, `Krateo portal`, `""` | |
| `parentClient.redirectUris[]` | `[]` | **required** when enabled: the **portal frontend's** OIDC callback page, not an authn URL (authn never receives the browser redirect; the frontend passes it the code). Rendered into both the client's `redirectUris` and the OIDCConfig's `redirectURI`. With path-based exposure it must not fall under another component's prefix: if authn is routed at `/auth`, a callback under `/auth` reaches authn and sign-in fails. |
| `parentClient.webOrigins[]` / `groupsClaim` | `[]` / `groups` | |
| `parentClient.postLogoutRedirectUris` | `""` (derived) | where Keycloak may send the browser after RP-initiated logout (`post_logout_redirect_uri`), `##`-separated (Keycloak's separator for this attribute). Empty derives an explicit list: every `redirectUris` entry (what `"+"` meant) plus `<scheme>://<host[:port]>/login` for each distinct origin of those entries, because the portal logs out to its `/login` page; never a wildcard. A `redirectUris` entry with no derivable origin (no scheme, or a wildcard in the host or port) fails the render until this is set. Set explicitly (`"+"` or a list), it is rendered unchanged. |
| `clients[]` | `[]` | confidential relying parties (e.g. Keystone): `{clientId, name?, redirectUris (required), webOrigins?, postLogoutRedirectUris?, groupsClaim?, backchannelLogout{url, sessionRequired}?, secret{name, key, length}?}` |
| `clients[].secret` | name `<clientId>-client-secret`, key `client-secret`, length 48 | the Secret External Secrets Operator generates once for the client |
| `identityLifecycle.enabled` | `false` | identity-lifecycle's own client: confidential, service account only, plus a KeycloakServiceAccountRoleMapping (needs keycloak-config-kog >= 0.8.0) |
| `identityLifecycle.agentClientRequests.enabled` | `false` | renders the `KeycloakClientEnablementConfiguration` identity-lifecycle's agentClientRequests needs (its `kog.configurationRef`, default `keycloak-admin`); requires `identityLifecycle.enabled` and keycloak-config-kog >= 0.17.0, else the render fails |
| `identityLifecycle.{clientId,secret.name,secret.key}` | `identity-lifecycle`, `identity-lifecycle-idp`, `clientSecret` | the client and the generated Secret identity-lifecycle mounts (`accessRequest.keycloak.clientSecretRef`) |
| `identityLifecycle.{roleClientId,roles[]}` | `realm-management`, `manage-users`/`view-users`/`query-groups` | exactly the roles its service account holds; a duplicate is refused |
| `ideClient.enabled` / `clientId` / `name` | `false` / `krateo-ide` / `Krateo IDE (MCP)` | the public client IDEs sign in with for the MCP endpoint (needs keycloak-config-kog >= 0.9.1 with oasgen-provider >= 0.67.0, which match its two protocol mappers by name) |
| `ideClient.redirectUris[]` | `http://localhost:*`, `http://127.0.0.1:*` | loopback only (the IDE picks the port) |
| `ideClient.audience` / `groupsClaim` | removed in 0.7.0 | `audience` moved to `mcp.audience`; a value carried over passes only if it is the same, otherwise the render **fails**, naming the new key. `groupsClaim` is gone (always `groups`, the only claim authn reads) |
| `emailActionsClient.enabled` / `clientId` / `name` | `true` / `krateo-email-actions` / `Krateo email actions` | the client that names the landing page of Keycloak's emailed account-action links (identity-lifecycle's `execute-actions-email` with `client_id` + `redirect_uri`). Public, no secret, and it cannot get a code or a token: standard, implicit and direct-grant flows, service account, OAuth2 device grant, CIBA and token exchange are all off, and it holds no client scopes, mappers, web origins or post-logout URIs. Renders only with `parentClient.enabled` (or an explicit `redirectUris`) |
| `emailActionsClient.redirectUris[]` | `[]` (derived) | empty derives `<scheme>://<host[:port]>/login` for each distinct origin of `parentClient.redirectUris` (the same origin derivation as `parentClient.postLogoutRedirectUris`; an entry with no derivable origin, such as a wildcard host, fails the render until this is set or `emailActionsClient.enabled` is `false`). Set, the exact URIs are used instead (no wildcard). `parentClient.redirectUris` is never touched: `/login` is not a valid destination for authorization codes |
| `mcp.audience` | `""` (unset) | **required** when `ideClient`, `hermesClient` or `agentRegistration` is enabled: the MCP resource the gateway expects in the access token's `aud`, byte-for-byte (`https://<portal host>/mcp`, no trailing slash). One value for every MCP client |
| `hermesClient.enabled` / `clientId` / `name` | `false` / `hermes` / `Hermes Agent (MCP)` | Hermes Agent's pre-registered public client: PKCE S256, code flow only, redirect exactly `http://127.0.0.1/callback` (any port) |
| `agentRegistration.enabled` | `false` | anonymous dynamic client registration for personal agents (needs keycloak-config-kog >= 0.16.0, `realm.events.enabled`, `realm.events.expiration` >= 1209600 (14 days) and `realm.adminEvents.enabled`); see usage |
| `realm.offlineSessions.maxLifespan` | `2592000` (30 d) | maximum lifetime of an offline session, in seconds, realm-wide; `0` = no maximum (Keycloak's default) |
| `agentRegistration.maxClients` | `200` | Keycloak's Max Clients Limit registration policy |
| `oidcConfig.enabled` / `name` | `true` / `keycloak` | render authn's OIDCConfig (only where the `oidc.authn.krateo.io/v1alpha1` API exists); `name` is the `?name=` of `/oidc/login` |
| `oidcConfig.keycloakUrl` | `""` | **required** when enabled: Keycloak's public base URL (the keycloak chart's `keycloak.hostname`); issuer = `<keycloakUrl>/realms/<realm.name>` |
| `oidcConfig.discoveryUrl` | `""` | where authn reads discovery; empty = `<issuer>/.well-known/openid-configuration` |
| `oidcConfig.allowedGroups[]` | `admins`, `devs`, `sre` | groups admitted at sign-in; empty = every name in `groups`. `tenants` is deliberately not admitted by default: a tenants-only user has no RBAC unless tenant onboarding is installed, so add it where onboarding exists |
| `oidcConfig.additionalScopes` | `""` | |
| `oidcConfig.graphics.{displayName,icon,backgroundColor,textColor}` | `Sign in with Keycloak`, `key`, `""`, `""` | the login button |
| `oidcConfig.stepUp.acrValues[]` | unset | enables step-up: authn's OIDCConfig `spec.stepUp`. Unset renders no `stepUp` key (authn's `/strategies` advertises none). When set, `acrValues` is required: at least one ID-token `acr` value, none empty or containing whitespace. When `realm.attributes["acr.loa.map"]` is set, every entry must be a key of that JSON map, or the render fails naming the entry; without the map nothing is checked (the acr may come from elsewhere) |
| `oidcConfig.stepUp.maxAge` / `ttl` | unset | rendered only when given; authn's defaults are `5m` and `15m`. Hours, minutes and seconds only (`10m`, `1h`, `1h30m`, `90s`; no fractions). `ttl` under `10m` fails the render: authn's `MinStepUpTTL` is 10m (the Kubernetes CSR API's minimum) and it refuses less; `maxAge` must be above zero. The portal frontend also needs `ttl` of at least `10m` for its step-up session |
| `stepUpLadder.enabled` | `false` | opt-in step-up ladder for the portal client (0.8.0). Renders a `KeycloakAuthenticationFlow`, nine `KeycloakAuthenticationExecution`, a `KeycloakClientFlowBinding` (the portal client's `browser` flow, by alias), a `KeycloakRequiredAction` (`CONFIGURE_TOTP`, enabled, not a default action) and the four Configurations they need. Needs keycloak-config-kog >= 0.19.0: the render fails where `KeycloakClientFlowBindingConfiguration` is not served (offline: `--api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakClientFlowBindingConfiguration`). Also requires `parentClient.enabled`; `realm.attributes["acr.loa.map"]` naming a level 1 and a level 2 acr (e.g. `{"silver":1,"gold":2}`); and, when `oidcConfig.stepUp` is set, every `acrValues` entry mapping to level 2 (an acr of level 1 would be satisfied by the password alone) |
| `stepUpLadder.flowAlias` | `krateo-portal-stepup` | the browser flow's alias; the subflows are `<alias>-forms`, `-loa1`, `-loa2`. Not a Keycloak built-in flow's alias |
| (fixed) | | the conditions' `loa-max-age` are not values: level 1 is 36000 s (Keycloak's default), level 2 is 0 (the OTP is asked on every level 2 request) |

Microsoft documents `https://outlook.office365.com/.default` as the SMTP client-credentials scope;
the Keycloak server admin guide's example shows `https://outlook.office.com/.default`. The token URL
embeds the Entra tenant id: identifying, not secret, and visible wherever values are readable.
