#!/usr/bin/env python3
"""Builds the screen map.

    python3 tools/screen-map/build.py [--screens DIR] [--out DIR] [--check]

1. Extracts screens and links from the iOS source (extract_ios.py).
2. Merges in screen-map.notes.yml, warning about any note that names a
   screen or link that no longer exists.
3. Writes, into --out (default tools/screen-map/out):
     screen-map.json   everything, for tools and for Claude
     screen-map.md     the same, as text: one section per screen
     screen-map.mmd    a Mermaid flowchart (GitHub renders it)
     index.html        the map page, with screens/<id>.png beside it

--screens is a folder of <ScreenID>.png from snapshot-ios.sh. --check only
extracts and merges, writing nothing: what CI runs on a pull request.

Exits non-zero if the extractor meets something it doesn't understand.
Warnings (stale notes, unannotated screens, missing screenshots) are printed,
and as GitHub annotations when running in Actions.
"""

import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
from collections import OrderedDict, deque

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from extract_ios import ExtractionError, extract  # noqa: E402
import render  # noqa: E402

REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
IOS_SOURCE = os.path.join(REPO, "the-human-internet", "the-human-internet")
NOTES = os.path.join(HERE, "screen-map.notes.yml")
# The other platforms' maps, for "Same screen elsewhere" links: platform -> (label, URL).
OTHER_MAPS = {"web": ("Website", "https://marinaaaat.github.io/the-human-internet/")}
GITHUB_BLOB = "https://github.com/MarinaaaaT/the-human-internet-app/blob"
SOURCE_PREFIX = "the-human-internet/the-human-internet/"

LINK_NOTE_KEYS = {"kind", "condition", "trigger", "label", "flags", "note"}
SCREEN_NOTE_KEYS = {"name", "group", "container", "sequence", "order", "parent", "shot_note", "no_screenshot", "states", "flags", "same_as", "note", "virtual"}


def load_notes(path):
    try:
        import yaml
    except ImportError:
        sys.exit("screen-map: PyYAML is missing. pip install -r tools/screen-map/requirements.txt")
    with open(path, encoding="utf-8") as fh:
        return yaml.safe_load(fh) or {}


def humanize(type_name):
    base = re.sub(r"(View|Sheet|SheetView|Screen)$", "", type_name) or type_name
    words = re.sub(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", " ", base).split()
    return " ".join([words[0]] + [w.lower() if not w.isupper() else w for w in words[1:]]) if words else type_name


def merge(data, notes, warn):
    screens = OrderedDict((s["id"], s) for s in data["screens"])
    screen_notes = notes.get("screens") or {}

    for sid, n in screen_notes.items():
        n = n or {}
        unknown = set(n) - SCREEN_NOTE_KEYS
        if unknown:
            warn(f"notes: {sid} has unknown keys {sorted(unknown)}")
        if sid not in screens:
            if n.get("virtual"):
                screens[sid] = {"id": sid, "file": None, "line": None, "platform": "ios",
                                "previews": [], "dialogs": [], "virtual": True}
            else:
                warn(f"notes: screen {sid} no longer exists in the code (mark it `virtual: true` if it has no view of its own)")
                continue
        s = screens[sid]
        for k, v in n.items():
            if k in SCREEN_NOTE_KEYS:
                s[k] = v
        if n.get("parent") and n["parent"] not in screens and n["parent"] not in screen_notes:
            warn(f"notes: {sid}.parent names {n['parent']}, which no longer exists")
        for item in n.get("sequence") or []:
            if item not in screens and item not in screen_notes:
                warn(f"notes: {sid}.sequence names {item}, which no longer exists")

    for s in screens.values():
        s.setdefault("name", humanize(s["id"]))
        s.setdefault("container", False)
        s.setdefault("states", [])
        s.setdefault("flags", [])
        s.setdefault("same_as", {})
        s.setdefault("note", None)
        s.setdefault("virtual", False)
        s.setdefault("order", [])
        if "group" not in s:
            warn(f"notes: {s['id']} has no entry in screen-map.notes.yml (name, group); add one")
            s["group"] = "Other"
        if s.get("file"):
            s["source"] = SOURCE_PREFIX + s["file"]

    links = data["links"]
    for l in links:
        l.setdefault("trigger", None)
        l.setdefault("flags", [])
        l.setdefault("note", None)
        l["origin"] = "code"
        l["code_condition"] = l.get("condition")
        if l.get("file"):
            l["source"] = SOURCE_PREFIX + l["file"]

    for entry in notes.get("links") or []:
        if "match" in entry:
            m = entry["match"] or {}
            hits = [l for l in links if all(l.get(k) == v for k, v in m.items())]
            if not hits:
                warn(f"notes: link match {m} matches no link in the code")
            for l in hits:
                for k, v in entry.items():
                    if k == "match":
                        continue
                    if k not in LINK_NOTE_KEYS:
                        warn(f"notes: link {m} has unknown key {k}")
                        continue
                    l[k] = v
        elif "add" in entry:
            a = dict(entry["add"])
            for end in ("from", "to"):
                if a.get(end) not in screens:
                    warn(f"notes: added link names {a.get(end)}, which is not a screen")
            a.setdefault("kind", "link")
            for k in ("condition", "trigger", "label", "call", "file", "line", "via", "note"):
                a.setdefault(k, None)
            a.setdefault("flags", [])
            a["origin"] = "notes"
            links.append(a)
        else:
            warn(f"notes: link entry {entry} has neither match nor add")

    data["screens"] = list(screens.values())
    data["links"] = links
    return data


def layout(data):
    """Picks one parent per screen for drawing it as a tree, and orders
    children. Links not chosen are drawn as cross links."""
    screens = {s["id"]: s for s in data["screens"]}
    links = data["links"]

    # Containers with a sequence: draw their pushes as a chain.
    for s in screens.values():
        seq = s.get("sequence") or []
        for l in links:
            if l["from"] == s["id"] and l["to"] in seq:
                i = seq.index(l["to"])
                l["draw_from"] = seq[i - 1] if i > 0 else s["id"]
    for l in links:
        l.setdefault("draw_from", l["from"])

    def order_key(l):
        parent = screens.get(l["from"], {})
        wanted = (parent.get("sequence") or []) + (parent.get("order") or [])
        return (wanted.index(l["to"]) if l["to"] in wanted else 99,
                l.get("file") or "~", l.get("line") or 0)

    children = {}
    for l in sorted(links, key=order_key):
        children.setdefault(l["draw_from"], []).append(l)

    parent = {data["root"]: None}
    tree_links = set()
    # First pass: honour a screen's preferred `parent` note and skip deep
    # links, so a screen hangs under where people tap to it. Second pass:
    # anything still unplaced takes whatever reaches it.
    for strict in (True, False):
        queue = deque(sid for sid in parent)
        while queue:
            sid = queue.popleft()
            for l in children.get(sid, []):
                preferred = screens.get(l["to"], {}).get("parent")
                if strict and (l["kind"] == "deeplink" or (preferred and preferred != sid)):
                    continue
                if l["to"] not in parent:
                    parent[l["to"]] = sid
                    tree_links.add(id(l))
                    queue.append(l["to"])
    for l in links:
        l["tree"] = id(l) in tree_links
    data["links"] = sorted(links, key=order_key)
    for s in screens.values():
        s["parent"] = parent.get(s["id"])
        s["reachable"] = s["id"] in parent
    return data


def git(*args):
    try:
        return subprocess.check_output(["git", "-C", REPO] + list(args), text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--screens", help="folder of <ScreenID>.png")
    ap.add_argument("--out", default=os.path.join(HERE, "out"))
    ap.add_argument("--check", action="store_true", help="extract and merge only; write nothing")
    ap.add_argument("--strict", action="store_true", help="treat warnings as errors")
    args = ap.parse_args()

    in_actions = os.environ.get("GITHUB_ACTIONS") == "true"
    warnings = []

    def warn(msg):
        warnings.append(msg)
        print(("::warning title=screen map::" if in_actions else "warning: ") + msg, file=sys.stderr)

    try:
        data = extract(IOS_SOURCE)
    except ExtractionError as e:
        for line in str(e).splitlines():
            if in_actions:
                path, _, rest = line.partition(": ")
                file, _, lineno = path.partition(":")
                print(f"::error file={SOURCE_PREFIX}{file},line={lineno or 1},title=screen map::{rest}", file=sys.stderr)
            else:
                print("error: " + line, file=sys.stderr)
        print("\nThe screen-map extractor met code it doesn't understand. Teach tools/screen-map/extract_ios.py "
              "the new pattern rather than leaving the screen out of the map.", file=sys.stderr)
        return 1

    data = merge(data, load_notes(NOTES), warn)
    data = layout(data)
    for s in data["screens"]:
        if not s["reachable"]:
            warn(f"{s['id']} is not reachable from {data['root']} in the map")

    commit = os.environ.get("GITHUB_SHA") or git("rev-parse", "HEAD")
    data["generated"] = {
        "at": datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat(),
        "commit": commit,
        "commit_subject": git("log", "-1", "--format=%s", commit) if commit else None,
        "repo_blob_url": f"{GITHUB_BLOB}/{commit}" if commit else None,
        "other_maps": {k: {"label": v[0], "url": v[1]} for k, v in OTHER_MAPS.items()},
    }

    shots = {}
    if args.screens and os.path.isdir(args.screens):
        for fn in os.listdir(args.screens):
            if fn.endswith(".png"):
                shots[fn[:-4]] = os.path.join(args.screens, fn)
    for s in data["screens"]:
        s["screenshot"] = f"screens/{s['id']}.png" if s["id"] in shots else None
        if args.screens and not s["screenshot"] and not (s["container"] or s["virtual"] or s.get("no_screenshot")):
            warn(f"{s['id']} has no screenshot (add it to ScreenMapSnapshotTests' catalog)")
    for sid in sorted(set(shots) - {s["id"] for s in data["screens"]}):
        warn(f"screenshot {sid}.png is for a screen the map doesn't have")

    data["warnings"] = warnings
    n_links = len(data["links"])
    print(f"screen map: {len(data['screens'])} screens, {n_links} links, {len(warnings)} warnings")

    if args.check:
        return 1 if (args.strict and warnings) else 0

    os.makedirs(args.out, exist_ok=True)
    if os.path.isdir(os.path.join(args.out, "screens")):
        shutil.rmtree(os.path.join(args.out, "screens"))
    if shots:
        os.makedirs(os.path.join(args.out, "screens"))
        for sid, path in shots.items():
            if any(s["id"] == sid for s in data["screens"]):
                shutil.copyfile(path, os.path.join(args.out, "screens", f"{sid}.png"))

    with open(os.path.join(args.out, "screen-map.json"), "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, ensure_ascii=False)
        fh.write("\n")
    with open(os.path.join(args.out, "screen-map.mmd"), "w", encoding="utf-8") as fh:
        fh.write(render.mermaid(data))
    with open(os.path.join(args.out, "screen-map.md"), "w", encoding="utf-8") as fh:
        fh.write(render.markdown(data))
    with open(os.path.join(args.out, "index.html"), "w", encoding="utf-8") as fh:
        fh.write(render.html(data))
    print(f"wrote {args.out}")
    return 1 if (args.strict and warnings) else 0


if __name__ == "__main__":
    sys.exit(main())
