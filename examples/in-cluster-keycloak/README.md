---
type: Example
title: krateo-keycloak-realm — in-cluster Keycloak example
description: authn calls Keycloak at its https Service inside the cluster and trusts a private certificate authority; the issuer and the sign-in page stay public.
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm
tags: [example, oidc, tls]
timestamp: 2027-01-02T00:00:00Z
---

# in-cluster-keycloak

[values.yaml](values.yaml) declares the realm `krateo` whose OIDCConfig points authn at Keycloak's https Service, with the
certificate authority from the Secret `keycloak-ca`.

It needs the keycloak chart with a certificate from krateo-private-ca and the option `hostname-backchannel-dynamic`, and the Secret
`keycloak-ca` in the release namespace. [Usage](../../docs/usage.md#in-cluster) has the values of all three charts.

```console
$ helm install realm oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm \
    --version X.Y.Z -n krateo-system -f examples/in-cluster-keycloak/values.yaml
```
