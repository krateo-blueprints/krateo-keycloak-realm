# krateo-keycloak-realm

## What is this

A Helm chart that declares a Krateo platform's **parent Keycloak realm** as
[keycloak-config-kog](https://github.com/krateo-blueprints/keycloak-provider-kog) custom
resources: realm settings (self-registration off, set-password and verify-email links by email,
user events), its groups, and the portal's public PKCE OIDC client with a `groups` claim. The KOG's
controllers reconcile them against Keycloak and heal changes made in the Keycloak console.

## Install

Requires keycloak-config-kog >= 0.30.0 (with oasgen-provider >= 0.67.0) installed and authenticated
against the target Keycloak. 0.30.0 declares `editUsernameAllowed`, which this chart declares by default; an older KOG's
CRD would prune it silently, so the render refuses it there. Pin the two together. With `agentRegistration.enabled` it needs keycloak-config-kog >= 0.36.0 (the render says so where an older one is installed): update the provider first, then this chart; going back, this chart first. With `stepUpLadder.realmFlow` on it needs keycloak-config-kog >= 0.31.0 (the render says so where an older one is installed): update the provider first, and going back, this chart first.
Install in the KOG's namespace:

```console
$ helm install realm oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm \
    --version 0.1.0 -n krateo-system -f values.yaml
```

## Configure

See [docs/configuration.md](docs/configuration.md). The portal client's `redirectUris` is required;
outgoing mail is off until `realm.smtp.enabled`.

## Sign-in languages

Off by default: with nothing set, the realm keeps what it holds (English on a new one) and the render is unchanged.

```yaml
realm:
  internationalization:
    enabled: true
    supportedLocales:
      - en
      - it
    defaultLocale: en
```

`enabled: true` needs at least one `supportedLocales` entry, and `defaultLocale` must be one of them. The texts of a language come from the Keycloak theme; a language the theme has no texts for shows English. `supportedLocales` needs a keycloak-config-kog whose KeycloakRealm declares it, otherwise the render fails and names it. `oidcConfig.graphics.displayNameKey` (and the same key of a listed public client) lets the portal translate the sign-in button; it needs authn-crds >= 0.66.0, the first release whose OIDCConfig declares `graphics.displayNameKey` (the render fails, naming it, where the installed CRD lacks it).

How Keycloak chooses, read from the source of Keycloak 26.8.3 (not run here):

- With the choice **off**, every page is English. With it **on**, the order is: the language the person picked in the page's language menu, the `locale` attribute of the account, the client's `ui_locales`, the locale cookie, the browser's `Accept-Language`, then `defaultLocale`, then English. Each step counts only if its language is in `supportedLocales`, so with an **empty** list nothing matches and the realm gets `defaultLocale`, or English when none is set.
- A mail sent from the admin side to someone who has never signed in (an invitation, a set-password link) ignores the caller's `Accept-Language`; it uses the account's `locale` attribute if there is one, otherwise `defaultLocale`, otherwise English. A "Forgot password" mail asked for on the sign-in page follows the person's own browser as above.
- The `locale` attribute is written when a person picks a language in the page's language menu and signs in, not by opening a page in that language: the browser's language is never stored.

So to send invitations in Italian, set `defaultLocale: it` or have whatever creates the account set its `locale` attribute to `it`; with `defaultLocale: en` they are English until the person picks Italian once.

Changing it later: a language taken out of `supportedLocales` is gone from the realm at the next pass (the list is written as given). Taking `realm.internationalization` out of your values altogether writes nothing, so the realm keeps the languages it was last given. To switch the choice off, set `enabled: false` (the list may stay): every page is then English, also for a browser that asks for another language and with `defaultLocale` set. `supportedLocales: []` is the same as unset: it clears nothing. Going back to a chart release that does not know these keys leaves the realm as it is, languages on or off: **whoever goes back and does not want the languages any more sets `enabled: false` before going back.** Pages are run for each of these by `hack/e2e/languages.sh` (workflow `e2e-languages`); no mail is read there.

## Privacy notice

An installation can show a link to its privacy notice on every sign-in page, one https address per language. Off by default.

```yaml
realm:
  privacyNotice:
    enabled: true
    defaultLanguage: en
    urls:
      en: https://www.example.com/privacy
      it: https://www.example.com/it/privacy
```

The login theme `krateo` draws the link, in the page's language, from version 0.4.0 on. To take it away, set `enabled: false`; see [docs/configuration.md](docs/configuration.md).

## Step-up ladder

`stepUpLadder.enabled` (off by default, 0.8.0) renders a browser flow bound to the portal client only, so authn's step-up
(`oidcConfig.stepUp`, `acr_values=gold`) reaches a second factor: level 1 (silver) is cookie or password, level 2 (gold)
adds the OTP, and a user without an authenticator is sent to `CONFIGURE_TOTP`. It needs keycloak-config-kog >= 0.19.0 and
`realm.attributes["acr.loa.map"]` naming levels 1 and 2; see [docs/usage.md](docs/usage.md#the-step-up-ladder-080).

`resetCredentials` (both keys `null` by default) hardens Keycloak's built-in "Forgot password?" flow: Keycloak's default flow lets the emailed link also reset or add a code app and sign the person in. `disableOtpReset: true` makes the mail set a new password only (a lost code app then needs an administrator), `forceLogin: true` leaves the person signed out after the link. Three-state: `false` writes Keycloak's original back. Recommended with `stepUpLadder`; see docs/configuration.md.

## A minimum sign-in level for a client

`clients[].stepUp: {acr: gold}` (off by default) lets a confidential client ask for a minimum sign-in level: Keycloak raises every request for that client to the level, whatever the address says and also for a person who is signed in already, and the second factor is asked at the client's own sign-in. It needs `stepUpLadder.enabled` and an `acr` of level 2 in `realm.attributes["acr.loa.map"]`; the client's device and CIBA sign-ins are switched off by the same render. See the comments in `values.yaml` and [docs/configuration.md](docs/configuration.md).

To take it off again, first set `stepUp: {acr: ""}` and apply: the minimum is removed and the binding goes. Then leave `stepUp` out.

## Signing out ends the session at the provider

`oidcConfig.providerSignOut: {sessions: Current}` (off by default, also under `publicClients[].oidcConfig`) passes authn's `spec.providerSignOut` to the OIDCConfig: signing out of the portal ends the person's session at the provider as well. It needs authn-crds >= 0.94.0; where the installed CRD lacks the field the render fails, naming the key.

## Keycloak's in-cluster address for authn

`oidcConfig.discoveryUrl` can point authn at Keycloak's https Service inside the cluster, and `oidcConfig.tlsCA: {name, key}` (off by default) names the Secret with the
certificate authority it then trusts (authn's `spec.tlsCA`, authn-crds >= 0.93.0). People, the issuer and the sign-in page stay on the public address. The complete
set-up with the keycloak chart and krateo-private-ca: [docs/usage.md](docs/usage.md#in-cluster).

## Public clients for native and command-line apps

`publicClients[]` (off by default, empty list) renders additional **public** OIDC clients that sign users in exactly like the portal client: no
secret, authorization code with PKCE S256 only (no direct access grant, implicit, service account, device, CIBA or token exchange), the same
`groups` claim (the `groupsFullPath` shape) and the same default client scopes (`acr`, `profile`, `email`), rendered through the same helper
as the portal client so they cannot drift. Redirect URIs are exact (a loopback URI such as `http://127.0.0.1:8250/callback` needs no wildcard for
its port); a wildcard is refused. Per entry, `stepUp: true` also binds the step-up ladder's browser flow (so `acr_values=gold` asks the OTP and
`max_age` is honoured), and `oidcConfig.enabled` renders an authn `OIDCConfig` next to the portal's, with the portal's issuer, discovery URL and
allowed groups, no secret, and `listed: false` by default (not a button on the portal's sign-in page; authn >= 0.63.0's CRD declares `listed`).
Where the cluster's `OIDCConfig` CRD is older than authn-crds 0.63.0 (no `listed` field, so `listed: false` would be pruned and authn would advertise the
CLI as a sign-in button), the render of an entry with `listed` false is refused, naming `publicClients[N].oidcConfig.listed`; the check reads the CRD with
`lookup`, so it applies to every real install and upgrade and is skipped by an offline `helm template` (nothing is applied there).
See [docs/usage.md](docs/usage.md#public-clients-for-native-and-command-line-apps) and the comments in `values.yaml`.

## Group memberships

### Keycloak >= 26.8.2: the Admin REST API needs the `kc-admin-api` scope

Keycloak 26.8.2 (CVE-2026-19688) answers **401** on `/admin/realms/...` to a token that does not carry the built-in
`kc-admin-api` client scope (its `scope` and an `aud` naming the realm's Admin API URL). Keycloak assigns that scope only to
`admin-cli` and `security-admin-console`, so a service-account client that calls the Admin API with a `client_credentials`
token (identity-lifecycle's client does, on every user, group and consent lookup) gets 401 until the scope is assigned to it.
`identityLifecycle.extraDefaultClientScopes` (default `[kc-admin-api]`) does that: one `KeycloakClientDefaultClientScope` per
entry, assigned as a default scope, so it works on a client that already exists (Keycloak ignores `defaultClientScopes` on a
client update). It needs keycloak-config-kog >= 0.26.0; the render fails (never skips) where the kind is not served, and an
offline `helm template` passes `--api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakClientDefaultClientScopeConfiguration`.

- **Upgrading Keycloak to >= 26.8.2:** give every Admin-API service account `kc-admin-api`, or it gets 401. For this chart's
  client that is the default; keep it.
- **Keycloak < 26.8.2** has no such scope: set `identityLifecycle.extraDefaultClientScopes: []` there (a CR naming a missing scope
  stays not Ready, harmlessly, and nothing else is affected). The key also takes any other scope names to add.
- Other service-account clients you create that call the Admin API need the same scope.

identity-lifecycle's GroupMembership controller (>= 0.12.0) creates a `KeycloakUserGroupMembership` for every
`GroupMembership`: those of its joiner flow and the ones `users[].groups` renders. Each names a
`KeycloakUserGroupMembershipConfiguration` by `groupMemberships.kog.configurationRef` (default `keycloak-admin`, the
name this chart gives every Configuration). With `identityLifecycle.enabled: true` the chart renders it, named
`configuration.name`, with the same token Secret and `keep` policy as the other Configurations; no extra value is needed.
The kind comes with keycloak-config-kog >= 0.23.0: the render fails (never skips) when the cluster does not serve it, and an
offline `helm template` passes
`--api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakUserGroupMembershipConfiguration`.

## Brokered identity providers

`groups[].children` (off by default) declares subgroups: each `{name, attributes?, children?}` renders a `KeycloakSubGroup` whose parent is the full path of its ancestors (up to 6 levels), needs keycloak-config-kog >= 0.27.0 (the render fails, naming it, where the kind is not served), adopts a subgroup that already exists, and never deletes one when it is removed from values (`deletionPolicy` and `helm.sh/resource-policy: keep`; see `docs/log.md`).

`identityProviders[]` (off by default, empty renders nothing) lets the realm broker sign-in from upstream identity providers,
OIDC or SAML, with attribute or claim to group mappers, entirely from values. Each provider renders a `KeycloakIdentityProvider`
and each mapper a `KeycloakIdentityProviderMapper`, with the `KeycloakIdentityProviderConfiguration` (and the mapper one, when
a mapper is declared) named `configuration.name`. They need keycloak-config-kog >= 0.10.0; the render fails, naming the kind,
where it is not served, and an offline `helm template` passes
`--api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakIdentityProviderConfiguration` (and `...MapperConfiguration`).

The client credential is a reference, never a value: `clientSecretRef` names a key of a Secret in the release namespace, which
you create yourself. A `clientSecret` entry in `config` is refused. A mapper's `group` is a `groups[]` name (or a full path under
one); the render fails for any other.

A provider's group mappers apply to every person who signs in through it, linked accounts included. Map only to groups meant
for them.

```yaml
groups:
  - name: tenants
identityProviders:
  - alias: upstream-oidc
    providerId: oidc
    firstBrokerLoginFlowAlias: first broker login
    displayName: Upstream (OIDC)
    syncMode: FORCE
    clientSecretRef:
      name: upstream-oidc-client
      key: clientSecret
    oidc:
      clientId: broker
      clientAuthMethod: client_secret_post
      issuer: https://idp.example.invalid/realms/upstream
      authorizationUrl: https://idp.example.invalid/realms/upstream/protocol/openid-connect/auth
      tokenUrl: https://idp.example.invalid/realms/upstream/protocol/openid-connect/token
      jwksUrl: https://idp.example.invalid/realms/upstream/protocol/openid-connect/certs
      validateSignature: true
    mappers:
      - name: team-a-to-group
        type: oidc-advanced-group-idp-mapper
        syncMode: FORCE
        group: tenants
        claims:
          - key: groups
            value: team-a
  - alias: upstream-saml
    providerId: saml
    firstBrokerLoginFlowAlias: first broker login
    saml:
      entityId: https://keycloak.example.invalid/realms/krateo
      idpEntityId: https://idp.example.invalid/saml
      singleSignOnServiceUrl: https://idp.example.invalid/saml/sso
      signingCertificate: MIIC...
      validateSignature: true
    mappers:
      - name: team-a-to-group
        type: saml-advanced-group-idp-mapper
        syncMode: FORCE
        group: tenants
        attributes:
          - key: groups
            value: team-a
```

Providers and mappers grant access, so they always render `krateo.io/deletion-policy: delete`, whatever `deletionPolicy` says:
removing one from values (or uninstalling) removes it from Keycloak and ends the trust or the grant (deleting a provider removes
users' federated links, not the users). A mapper's full-path `group` (`/tenants/sub`) should exist in Keycloak (declare it
under `groups[].children`, or create it there). If it does not, the sign-in still works: Keycloak logs a warning, skips the mapper, and the
person does not get that group (measured on 26.6.3 and 26.8.3).

A mapper into a subgroup (`/tenants/test`) puts the user in that group only, but consumers match group strings exactly, so a grant bound
to `/tenants` misses them. `includeAncestors: true` on the mapper (default `false`) adds ONE generated mapper per provider and ancestor
(`ancestor-tenants-<hash>`, group `/tenants`, regex `^(team-a|team-b)$` of the source values, sorted and escaped) from the same list, so it
cannot drift. One source means the ancestor list cannot drift from the subgroup mappers, and it fails closed: a source removed from values drops its value
from the ancestor too. Mappers on the same group OR together (Keycloak 26, `AbstractClaimToGroupMapper.updateBrokeredUser` and
`AbstractAttributeToGroupMapper` skip a group another mapper already assigned), so a declared mapper on an ancestor this provider generates
would be a second, hidden path into it; the render refuses it (a provider without `includeAncestors` may still map `/tenants`). The render
also fails for the other combinations listed in `values.yaml`.

Group membership by mapper is re-applied at every sign-in only with `syncMode: FORCE`. Brokering does not end a downstream
session when the upstream user is removed or disabled; bound sessions with the realm's SSO timeouts.

## Agent client requests

identity-lifecycle's `agentClientRequests` feature (>= 0.7.2) enables a client an agent registered itself
disabled. It needs a `KeycloakClientEnablementConfiguration` (keycloak-config-kog >= 0.17.0). Set
`identityLifecycle.enabled: true` and `identityLifecycle.agentClientRequests.enabled: true` here to render it,
named `configuration.name` (`keycloak-admin`), with the same token Secret and `keep` policy as the other
Configurations. On the identity-lifecycle side set `agentClientRequests.enabled: true`; its
`agentClientRequests.kog.configurationRef` defaults to `keycloak-admin`, so it needs no change unless you rename
`configuration.name`. The render fails (never skips) if `identityLifecycle.enabled` is off or the kind is not
served; an offline `helm template` passes
`--api-versions keycloak.ogen.krateo.io/v1alpha1/KeycloakClientEnablementConfiguration`.

## Examples

- [examples/microsoft-365](examples/microsoft-365/README.md): the realm with Microsoft 365 mail
  (token / XOAUTH2 authentication).

## Docs

The bundle starts at [docs/index.md](docs/index.md).

## Develop & release

`hack/` holds the CI gates (schema `required` keys, Configuration `keep`, deletion policy). A
plain-semver tag releases the chart: [docs/release.md](docs/release.md).

`hack/e2e/` holds the kind end-to-ends. `stepup-ladder.sh` installs the chart from the working tree with plain Helm.
`users-adoption.sh` (workflow `e2e-users-adoption`) installs a RELEASED chart through core-provider's composition controller
and checks that `users[].name` adopts an existing, kubectl-applied KeycloakUser in place, with no write to Keycloak.
