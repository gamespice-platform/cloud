#!/usr/bin/env python3
"""Refuses a converted-map pack whose library props would draw as missing: check_world_models.py SOURCE_DIR

Every `worlds/<id>/<id>.json` (or flat `worlds/<id>.json`) that uses lib/ stand-ins must name, in `licence.model_store`,
a folder inside SOURCE_DIR holding each model those props use. The repository's copy names the shared store
(`../../model-library`); `bsp.py bundle` (tools/stage_packs.sh) copies the models beside the world and rewrites the path to
`models`. A hand-staged copy keeps the repository path (surf_bathroom_final dev.3, Dec 2026: no vending machines).
"""
import json
import os
import sys


def worlds(root):
    base = os.path.join(root, "worlds")
    for name in sorted(os.listdir(base)) if os.path.isdir(base) else []:
        nested = os.path.join(base, name, name + ".json")
        if os.path.isfile(nested):
            yield nested
        elif name.endswith(".json") and name.count(".") == 1:
            yield os.path.join(base, name)


def check(root):
    root = os.path.realpath(root)
    bad = []
    for path in worlds(root):
        try:
            with open(path, encoding="utf-8") as f:
                doc = json.load(f)
        except (OSError, ValueError):
            continue
        if not isinstance(doc, dict) or not isinstance(doc.get("licence"), dict):
            continue
        lic = doc["licence"]
        used = {p.get("stand_in") for p in doc.get("props") or [] if str(p.get("stand_in") or "").startswith("lib/")}
        files = {r.get("store_file") for r in lic.get("model_stand_ins") or [] if r.get("stand_in") in used} - {None, ""}
        if not files:
            continue
        rel = os.path.relpath(path, root)
        named = str(lic.get("model_store") or "")
        store = os.path.realpath(os.path.join(os.path.dirname(path), named))
        if not named or not store.startswith(root + os.sep) or not os.path.isdir(store):
            bad.append("%s: licence.model_store %r is not a folder of this pack (stage it with tools/stage_packs.sh)" % (rel, named))
            continue
        missing = sorted(f for f in files if not os.path.isfile(os.path.join(store, f)))
        if missing:
            bad.append("%s: %d model(s) missing under %r, first %s" % (rel, len(missing), named, missing[0]))
    return bad


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    errors = check(sys.argv[1])
    for e in errors:
        print("check_world_models: " + e, file=sys.stderr)
    sys.exit(1 if errors else 0)
