"""Turns merged screen-map data into Mermaid, Markdown and the HTML page."""

import html as _html
import json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))

KIND_WORDS = {
    "root": "shows",
    "tab": "tab",
    "push": "push",
    "sheet": "sheet",
    "fullScreenCover": "full-screen cover",
    "popover": "popover",
    "inspector": "inspector",
    "deeplink": "deep link",
    "link": "link",
}


def _tree_order(data):
    """Screens in the order the map draws them, depth first from the root;
    anything unreachable last."""
    by_id = {s["id"]: s for s in data["screens"]}
    kids = {}
    for l in data["links"]:
        if l.get("tree"):
            kids.setdefault(l["draw_from"], []).append(l["to"])
    out = []
    def walk(sid):
        out.append(by_id[sid])
        for c in kids.get(sid, []):
            walk(c)
    walk(data["root"])
    return out + [s for s in data["screens"] if s not in out]


def _groups(data):
    """(group, screens) in tree order."""
    groups = {}
    for s in _tree_order(data):
        groups.setdefault(s["group"], []).append(s)
    return list(groups.items())


def mermaid(data):
    out = ["flowchart TD"]
    for s in data["screens"]:
        label = s["name"].replace('"', "'")
        out.append(f'    {s["id"]}(["{label}"])' if s["container"] else f'    {s["id"]}["{label}"]')
    for l in data["links"]:
        word = KIND_WORDS.get(l["kind"], l["kind"])
        extra = l.get("label") if l["kind"] == "tab" else None
        text = f"{word}: {extra}" if extra else word
        arrow = "-.->" if l["kind"] == "deeplink" else "-->"
        out.append(f'    {l["draw_from"]} {arrow}|"{text}"| {l["to"]}')
    containers = [s["id"] for s in data["screens"] if s["container"]]
    if containers:
        out.append("    classDef container fill:#fff,stroke:#999,stroke-dasharray:4 3,color:#555")
        out.append("    class " + ",".join(containers) + " container")
    return "\n".join(out) + "\n"


def _link_line(l, other_name, direction):
    word = KIND_WORDS.get(l["kind"], l["kind"])
    bits = [f"{direction} **{other_name}** ({word}"
            + (f": {l['label']}" if l.get("label") and l["kind"] == "tab" else "") + ")"]
    if l.get("trigger"):
        bits.append(f"tap: {l['trigger']}")
    if l.get("condition"):
        bits.append(f"when: {l['condition']}")
    return " — ".join(bits)


def markdown(data):
    by_id = {s["id"]: s for s in data["screens"]}
    g = data["generated"]
    lines = [
        "# Screen map: the human internet (iOS)",
        "",
        f"Generated from the app's source at commit `{(g.get('commit') or '')[:7]}`"
        + (f" ({g['commit_subject']})" if g.get("commit_subject") else "")
        + f", {g['at']}. Do not edit: run `tools/screen-map/build.py`.",
        "",
        f"{len(data['screens'])} screens, {len(data['links'])} links. Each screen lists what opens it, what it opens, "
        "its distinct states, and its screenshot (`screens/<id>.png`, rendered with demo data on an iPhone 16 Pro).",
        "",
    ]
    for group, members in _groups(data):
        lines += [f"## {group}", ""]
        for s in members:
            lines.append(f"### {s['name']} (`{s['id']}`)")
            lines.append("")
            if s.get("source"):
                lines.append(f"Source: `{s['source']}:{s['line']}`" + ("  · container (no UI of its own)" if s["container"] else ""))
            elif s["virtual"]:
                lines.append("No view type of its own.")
            if s.get("note"):
                lines += ["", s["note"]]
            if s.get("screenshot"):
                lines += ["", f"Screenshot: `{s['screenshot']}`" + (f" ({s['shot_note']})" if s.get("shot_note") else "")]
            if s["states"]:
                lines += ["", "States: " + "; ".join(s["states"]) + "."]
            if s["flags"]:
                lines += ["", "Flags: " + ", ".join(f"`{f}`" for f in s["flags"])]
            if s["same_as"]:
                lines += ["", "Same screen elsewhere: " + ", ".join(f"{k} `{v}`" for k, v in s["same_as"].items())]
            ins = [l for l in data["links"] if l["to"] == s["id"]]
            outs = [l for l in data["links"] if l["from"] == s["id"]]
            if ins or outs:
                lines.append("")
            for l in ins:
                lines.append("- " + _link_line(l, by_id[l["from"]]["name"], "Opened from"))
            for l in outs:
                lines.append("- " + _link_line(l, by_id[l["to"]]["name"], "Opens"))
            if s["dialogs"]:
                lines += ["", "Dialogs: " + "; ".join(f"{d['kind']} \"{d['title']}\"" for d in s["dialogs"] if d.get("title"))]
            lines.append("")
    return "\n".join(lines)


def html(data):
    with open(os.path.join(HERE, "page.html"), encoding="utf-8") as fh:
        template = fh.read()
    payload = json.dumps(data, ensure_ascii=False).replace("</", "<\\/")
    g = data["generated"]
    return (template
            .replace("/*SCREEN_MAP_DATA*/null", payload)
            .replace("{{COMMIT}}", _html.escape((g.get("commit") or "")[:7])))
