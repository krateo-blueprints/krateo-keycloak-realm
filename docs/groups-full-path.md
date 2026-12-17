---
type: Reference
title: krateo-keycloak-realm — group names as Kubernetes object names
description: The canonical rule, shared by every Krateo chart, for deriving a Kubernetes object name from a group string once groups can be full paths (/acme/dev).
resource: oci://ghcr.io/krateo-blueprints/charts/krateo-keycloak-realm
tags: [groups, groupsFullPath, naming]
timestamp: 2026-12-17T00:00:00Z
---

# Group strings as object names

With `groupsFullPath: true` a group is a path such as `/acme/dev`, which is not a valid Kubernetes object name. Every chart that
names an object after a group (a RoleBinding, a ClusterRoleBinding, a policy) derives the name with the one helper below. It is
copied verbatim into each chart; do not adapt it, so two charts always derive the same name for the same group.

```gotemplate
{{- define "groupName" -}}
{{- $g := . -}}
{{- if not (contains "/" $g) -}}
{{- $g -}}
{{- else -}}
{{- $s := regexReplaceAll "[^a-z0-9-]+" (lower $g) "-" | trimAll "-" | trunc 40 | trimSuffix "-" -}}
{{- printf "%s-%s" (default "g" $s) (sha256sum $g | trunc 8) -}}
{{- end -}}
{{- end -}}
```

## Rule

- A string without `/` is returned unchanged (byte-identical to the names charts render today).
- Otherwise: lowercase it, replace each run of characters outside `[a-z0-9-]` with one `-`, trim `-` at both ends, truncate to 40
  characters, trim a trailing `-`, fall back to `g` if nothing is left.
- Then append `-` and the first 8 hex digits of the sha256 of the ORIGINAL string, so two groups that sanitise alike
  (`/a/b` and `/a-b`) still get different names.

## What the helper is not for

- **The binding's subject is always the exact original group string** (`/acme/dev`, or `dev` while `groupsFullPath` is false). Only
  object NAMES use the helper; never put the derived name in a `subjects[].name` or in any claim comparison.
- A caller that adds its own suffix (for example `-read-<x>`) is responsible for staying within its kind's name length (63 or
  253 characters). The helper's output is at most 49 characters (40 + `-` + 8).

## Test vectors

| group | name |
|---|---|
| `admins` | `admins` |
| `platform-admins` | `platform-admins` |
| `/admins` | `admins-40bbcd59` |
| `/acme/dev` | `acme-dev-efbac2ff` |
| `/acme.dev` | `acme-dev-c6fc06e2` |
| `/Acme/Dev` | `acme-dev-3adbc4e4` |
| `/a-b` | `a-b-590bb8f6` |
| `/a/b` | `a-b-662b7b62` |
| `/x/` | `x-85c374be` |
| `/äöü` | `g-b89339fa` |
| `/very-long-organisation-name-here/and-a-long-tenant-name-too` | `very-long-organisation-name-here-and-a-l-cf51be08` |

`hack/check-group-name.py` extracts the helper from this file, renders it against these vectors with Helm, and requires an exact match;
a copy in another chart can run the same vectors.
