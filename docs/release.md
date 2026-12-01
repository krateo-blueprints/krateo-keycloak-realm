---
type: Runbook
title: krateo-keycloak-realm — release
description: How a release ships: a plain-semver tag on a main commit that passed lint publishes the chart to GHCR and the Marketplace index (blueprints channel).
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm
tags: [release, oci, ghcr]
timestamp: 2026-11-11T00:00:00Z
---

# Release

Tag a commit on `main` whose `lint` run passed with a plain semver (`X.Y.Z`, no `v`). Nothing is bumped by
hand: `version: CHART_VERSION` in `helm/krateo-keycloak-realm/Chart.yaml` and `spec.chart.version: CHART_VERSION`
in `helm/krateo-keycloak-realm/compositiondefinition.yaml` are stamped from the tag.

[`release.yaml`](../.github/workflows/release.yaml), on a `[0-9]+.[0-9]+.[0-9]+` tag, runs three jobs around the
org-wide reusable
[`release-oci`](https://github.com/krateo-platformops/.github/blob/main/.github/workflows/release-oci.yaml)
(repository standard rule R5):

1. `preflight` refuses the tag unless the tagged commit has a completed, successful run of `lint.yaml`
   (which runs every gate in `hack/`);
2. `release-oci` (channel `blueprints`, `oci_repo` `oci://ghcr.io/krateo-blueprints/charts`) refuses a tag not on
   `main`, a version that is not plain `X.Y.Z` and a missing `PACKAGES_TOKEN`; stamps and ships the
   CompositionDefinition inside the archive; gates the archive for the **blueprints** channel; pushes
   `oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm:X.Y.Z` (refusing to replace a published version
   whose contents differ), checks it is anonymously pullable, and publishes the bytes pulled back from GHCR to
   the Marketplace index;
3. `packages-are-our-chart` checks the built packages are exactly `krateo-keycloak-realm` at the tag, and
   `release-assets` attaches the stamped `compositiondefinition.yaml` to the GitHub release.

Verify that the OCI archive's sha256 equals the index entry's digest.
