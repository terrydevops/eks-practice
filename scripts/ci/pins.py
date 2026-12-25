#!/usr/bin/env python3
"""Version pins: nothing third-party gets in through a tag or range that can move.

  1. CI: every tool image in scripts/security.sh is name:tag@sha256:<digest>, every
     action in .github/workflows is pinned by full commit SHA
  2. app manifests: every container image is name:tag@sha256:<digest>
  3. ArgoCD / Flux: every upstream chart has one exact version (this repo itself
     may be followed by branch)
  4. every Terraform root layer has a .terraform.lock.hcl
  5. .trivyignore.yaml: every accepted finding has a reason and expires in at most
     MAX_DAYS days, so an exception cannot become permanent
  6. negative fixtures in tests/security/pins are each rejected

Bump tag and digest together:  docker buildx imagetools inspect <name:tag>
Runs inside the alpine/k8s image -- locally via scripts/security.sh.
"""
import datetime
import glob
import os
import re
import sys

import yaml

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))

MAX_DAYS = 90
# This repo, as the manifests name it: the GitOps Bridge annotation (ApplicationSets),
# the templatefile variable (gitops-bootstrap) and the placeholder (flux/), which is the
# real value after checkout with the localvals filter. The URL itself is not listed, so
# CI rejects a manifest that hard-codes it. Never write it here: scripts/ is not filtered.
OWN_REPO = {"{{.metadata.annotations.gitops_repo_url}}", "${gitops_repo_url}", "__GIT_REPO_URL__"}
if os.path.exists("local.env"):
    with open("local.env", encoding="utf-8") as env:
        OWN_REPO |= {ln.split("=", 1)[1].strip() for ln in env if ln.startswith("GIT_REPO_URL=")}
# Skeleton only: never initialised or applied yet. Remove when prod is built.
NO_LOCK_YET = {f"v2/envs/prod/{x}" for x in ("network", "cluster", "gitops")}
IMAGE = re.compile(r"^[^\s:@]+(?::\d+/[^\s:@]+)?:[\w.-]+@sha256:[0-9a-f]{64}$")
EXACT = re.compile(r"^v?\d+\.\d+\.\d+(?:[-+][\w.+-]+)?$")


def walk(node):
    """Yield every mapping in a YAML tree."""
    if isinstance(node, dict):
        yield node
        for v in node.values():
            yield from walk(v)
    elif isinstance(node, list):
        for v in node:
            yield from walk(v)


def check_images(doc):
    for m in walk(doc):
        img = m.get("image")
        if isinstance(img, str) and not IMAGE.match(img):
            yield f"image not pinned by digest: {img}"


def check_actions(doc):
    for m in walk(doc):
        uses = m.get("uses")
        if isinstance(uses, str) and not re.search(r"@[0-9a-f]{40}$", uses):
            yield f"action not pinned by commit SHA: {uses}"


def check_charts(doc):
    for m in walk(doc):
        if "repoURL" in m and "targetRevision" in m and m["repoURL"] not in OWN_REPO:
            if not EXACT.match(str(m["targetRevision"])):
                yield f"chart version not exact: {m.get('chart', m['repoURL'])} {m['targetRevision']}"
        elif "repoURL" in m and ("chart" in m or "path" in m) and "targetRevision" not in m:
            yield f"no targetRevision: {m['repoURL']}"
        if "chart" in m and "sourceRef" in m and not EXACT.match(str(m.get("version", ""))):
            yield f"chart version not exact: {m['chart']} {m.get('version')}"


def check_exceptions(doc, today=None):
    today = today or datetime.date.today()
    for kind, entries in (doc or {}).items():
        for e in entries or []:
            name = f"exception {e.get('id')}"
            if not e.get("statement"):
                yield f"{name}: no reason (statement)"
            if not e.get("paths"):
                yield f"{name}: no paths, would apply everywhere"
            exp = e.get("expired_at")
            if not isinstance(exp, datetime.date):
                yield f"{name}: no expiry date"
            elif exp < today:
                yield f"{name}: expired on {exp}"
            elif (exp - today).days > MAX_DAYS:
                yield f"{name}: expires more than {MAX_DAYS} days ahead"


CHECKS = {"actions": check_actions, "images": check_images, "charts": check_charts, "exceptions": check_exceptions}


def run(path, *checks):
    with open(path, encoding="utf-8") as f:
        docs = list(yaml.safe_load_all(f))
    return [f"{path}: {msg}" for c in checks for d in docs for msg in c(d)]


def main():
    bad = run(".trivyignore.yaml", check_exceptions)
    workflows = glob.glob(".github/workflows/*.y*ml")
    if not workflows:
        bad.append("no workflows found")
    for f in workflows:
        bad += run(f, check_actions, check_images)
    with open("scripts/security.sh", encoding="utf-8") as f:
        images = re.findall(r"\bimage=(\S+)", f.read())
    if not images:
        bad.append("scripts/security.sh: no tool images found")
    bad += [f"scripts/security.sh: image not pinned by digest: {i}" for i in images if not IMAGE.match(i)]
    files = [f for f in glob.glob("v2/**/*.yaml", recursive=True)
             if "/templates/" not in f and "/.terraform/" not in f and "/kyverno-policies/" not in f]
    if not files:
        bad.append("no manifests found")
    for f in files:
        checks = [check_charts]
        if f.startswith(("v2/gitops/apps/", "v2/gitops/flux/apps/")):
            checks.append(check_images)
        bad += run(f, *checks)
    for d in ["v2/ci", *glob.glob("v2/envs/*/*")]:
        if d not in NO_LOCK_YET and not os.path.exists(f"{d}/.terraform.lock.hcl"):
            bad.append(f"{d}: no .terraform.lock.hcl")
    print(f"checked {len(files) + len(workflows) + 2} files")

    fixtures = sorted(glob.glob("tests/security/pins/*.yaml"))
    if not fixtures:
        bad.append("no negative fixtures found")
    for f in fixtures:
        # e.g. images-tag-only.yaml -> check_images; "# expect: <text>" in the file
        with open(f, encoding="utf-8") as fh:
            want = re.search(r"^# expect: (.+)$", fh.read(), re.M)
        got = run(f, CHECKS[os.path.basename(f).split("-")[0]])
        if want and any(want.group(1) in g for g in got):
            print(f"ok: {f} rejected ({want.group(1)})")
        else:
            bad.append(f"{f}: fixture was not rejected as expected, got {got}")

    for b in bad:
        print("FAIL:", b)
    return 1 if bad else 0


sys.exit(main())
