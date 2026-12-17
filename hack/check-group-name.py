#!/usr/bin/env python3
"""CI gate: the `groupName` helper in docs/groups-full-path.md, extracted from the doc itself, renders every test vector of the doc's table
exactly (rendered by Helm). SELF-TEST: a helper with a different hash length must fail the same comparison."""
import json, re, shutil, subprocess, sys, tempfile
from pathlib import Path

DOC = Path("docs/groups-full-path.md").read_text()
m = re.search(r"```gotemplate\n(.*?)```", DOC, re.S)
if not m:
    sys.exit("::error::no gotemplate block in docs/groups-full-path.md")
HELPER = m.group(1)
VECTORS = re.findall(r"^\| `([^`]+)` \| `([^`]+)` \|$", DOC, re.M)
if len(VECTORS) != 11:
    sys.exit(f"::error::expected 11 vectors in the doc, found {len(VECTORS)}")


def render(helper):
    work = Path(tempfile.mkdtemp(prefix="groupname-"))
    try:
        (work / "templates").mkdir()
        (work / "Chart.yaml").write_text("apiVersion: v2\nname: t\nversion: 0.0.0\n")
        (work / "templates" / "_h.tpl").write_text(helper)
        (work / "templates" / "o.yaml").write_text('out:\n{{- range .Values.in }}\n  - {{ include "groupName" . | quote }}\n{{- end }}\n')
        (work / "values.yaml").write_text("in: " + json.dumps([v[0] for v in VECTORS], ensure_ascii=False) + "\n")
        p = subprocess.run(["helm", "template", "t", str(work)], capture_output=True, text=True)
        if p.returncode != 0:
            sys.exit(f"::error::render failed: {p.stderr.strip()[:400]}")
        return [json.loads(l[4:]) for l in p.stdout.splitlines() if l.startswith("  - ")]
    finally:
        shutil.rmtree(work, ignore_errors=True)


got = render(HELPER)
bad = [(g, w, o) for (g, w), o in zip(VECTORS, got) if w != o]
if bad or len(got) != len(VECTORS):
    sys.exit("::error::" + "; ".join(f"{g!r}: want {w!r}, got {o!r}" for g, w, o in bad) + f" ({len(got)} rendered)")
mut = render(HELPER.replace("trunc 8", "trunc 7"))
if all(w == o for (g, w), o in zip(VECTORS, mut)):
    sys.exit("::error::SELF-TEST: a helper with a shorter hash passed the vectors")
print(f"groupName ok: {len(VECTORS)} vectors rendered exactly; a 7-hex variant is caught")
