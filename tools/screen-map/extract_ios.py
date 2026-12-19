"""Reads the iOS app's Swift source and lists its screens and the links
between them.

A *screen* is a view the app puts on screen in its own right: a branch of
the root view, a tab, or anything presented by `.sheet`, `.fullScreenCover`,
`.popover`, `.navigationDestination`, `NavigationLink`, or a UIKit
representable driven by `isPresented:` (the share sheet, the Messages
composer). Everything else a view constructs is a component of the screen it
sits in.

A *link* says which screen opens which, and how. When the code presenting a
screen lives in a component (a row, a banner), the link is attributed to
every screen that component is embedded in.

The extractor refuses to guess. A presentation whose content holds no view
it can name, a `NavigationLink(value:)` it can't resolve, or a UIKit
`present(_:)` from a view nobody drives with `isPresented:` all stop it with
an error naming the file and line, so a new pattern gets taught here rather
than silently dropped from the map.
"""

import os
import re
from collections import defaultdict
from dataclasses import dataclass, field, asdict
from typing import Dict, List, Optional, Set, Tuple

from swift_source import (
    SwiftFile, SwiftParseError, TypeDecl, declared_views, first_string_literal,
    match_bracket, skip_ws,
)

PRESENTERS = {
    "sheet": "sheet",
    "fullScreenCover": "fullScreenCover",
    "popover": "popover",
    "inspector": "inspector",
    "navigationDestination": "push",
}

# Ways of putting something on screen that this extractor does not model.
# Meeting one outside the places listed in `allowed_uikit_presenters` is an
# error, not a silent skip.
UIKIT_PRESENTATION = re.compile(r"\.present\s*\(|pushViewController\s*\(|\.show\s*\(\s*\w+\s*,\s*sender")


class ExtractionError(Exception):
    pass


@dataclass
class Screen:
    id: str
    file: str
    line: int
    platform: str = "ios"
    previews: List[str] = field(default_factory=list)
    dialogs: List[dict] = field(default_factory=list)


@dataclass
class Link:
    source: str        # the view type whose code holds the call site
    to: str
    kind: str
    file: str
    line: int
    condition: Optional[str] = None
    label: Optional[str] = None
    call: Optional[str] = None


@dataclass
class _Site:
    """A view constructed somewhere, with where and under what condition."""
    name: str
    start: int
    end: int
    condition: Optional[str]


class IOSExtractor:
    def __init__(self, source_root: str):
        self.source_root = source_root
        self.files: List[SwiftFile] = []
        for dirpath, _, filenames in os.walk(source_root):
            for fn in sorted(filenames):
                if fn.endswith(".swift"):
                    full = os.path.join(dirpath, fn)
                    with open(full, encoding="utf-8") as fh:
                        rel = os.path.relpath(full, source_root)
                        self.files.append(SwiftFile(rel, fh.read()))
        self.files.sort(key=lambda f: f.path)
        self.views = declared_views(self.files)
        if not self.views:
            raise ExtractionError(f"no SwiftUI views found under {source_root}")
        self._view_pattern = re.compile(
            r"(?<![\w.])(" + "|".join(sorted(self.views, key=len, reverse=True)) + r")\b(?=\s*[({])"
        )
        self.errors: List[str] = []
        self.links: List[Link] = []
        self.dialogs: Dict[str, List[dict]] = defaultdict(list)
        self.uikit_presented: Set[str] = set()

    # ---- helpers ---------------------------------------------------------

    def _owner(self, f: SwiftFile, offset: int, what: str) -> Optional[str]:
        t = f.enclosing_type(offset)
        # A view's own nested types (a row struct, an enum) still belong to it
        # unless they are views themselves.
        while t is not None and not (t.name in self.views):
            outer = f.enclosing_type(t.start)
            if outer is None:
                break
            t = outer
        if t is None or t.name not in self.views:
            self.errors.append(f"{f.path}:{f.line(offset)}: {what} outside any SwiftUI view")
            return None
        return t.name

    def _call_extent(self, m: str, start: int) -> int:
        """`start` is the first character of a view name. Returns the end of
        its call: the argument list plus any trailing closures."""
        i = start
        while i < len(m) and (m[i].isalnum() or m[i] == "_"):
            i += 1
        i = skip_ws(m, i)
        end = i
        if i < len(m) and m[i] == "(":
            end = match_bracket(m, i) + 1
            i = skip_ws(m, end)
        # Trailing closures: `{ … }`, then optionally `label: { … }` repeats.
        while i < len(m) and m[i] == "{":
            end = match_bracket(m, i) + 1
            j = skip_ws(m, end)
            lab = re.match(r"\w+\s*:\s*\{", m[j:])
            if lab:
                i = j + lab.end() - 1
            else:
                break
        return end

    def _view_sites(self, f: SwiftFile, a: int, b: int) -> List[_Site]:
        """Outermost app views constructed in `masked[a:b]`."""
        m = f.masked
        sites: List[_Site] = []
        pos = a
        while True:
            hit = self._view_pattern.search(m, pos, b)
            if not hit:
                break
            end = min(self._call_extent(m, hit.start()), b)
            sites.append(_Site(hit.group(1), hit.start(), end, self._condition(f, a, hit.start())))
            pos = end
        return sites

    def _condition(self, f: SwiftFile, a: int, p: int) -> Optional[str]:
        """The `case` or `if` that guards offset `p` within `[a, p)`, read
        from the closest enclosing brace outwards."""
        m, src = f.masked, f.src
        parts: List[str] = []
        # Nearest `case …:` that is at the same brace depth as p.
        depth = 0
        i = p - 1
        while i >= a:
            c = m[i]
            if c == "}":
                depth += 1
            elif c == "{":
                if depth == 0:
                    # An enclosing brace: what opens it?
                    head = m[max(a, i - 300):i]
                    cond = self._brace_condition(src[max(a, i - 300):i], head)
                    if cond:
                        parts.append(cond)
                    # Keep walking outwards from here.
                else:
                    depth -= 1
            elif depth == 0 and m.startswith("case ", i) and (i == 0 or not (m[i - 1].isalnum() or m[i - 1] in "_.")):
                colon = m.find(":", i)
                if colon != -1 and colon < p:
                    parts.append("case " + src[i + 5:colon].strip())
                    depth = 1_000_000  # stop collecting case labels further out
            i -= 1
        parts = [x for x in parts if x]
        return " && ".join(reversed(parts)) or None

    @staticmethod
    def _brace_condition(src_head: str, masked_head: str) -> Optional[str]:
        mh = masked_head.rstrip()
        sh = src_head[:len(mh)]
        if mh.endswith("else"):
            return "else"
        m = re.search(r"(?:^|[\s}])(if|else\s+if)\s+((?:(?!\bif\b)[^{])+)$", mh)
        if m:
            text = sh[m.start(2):].strip()
            text = re.sub(r"\s+", " ", text)
            lm = re.match(r"let\s+\w+\s*=\s*(.+)", text)
            if lm:
                text = lm.group(1) + " != nil"
            elif re.fullmatch(r"let\s+\w+", text):
                return None  # `if let x` – just an unwrap
            return text
        return None

    def _snippet(self, f: SwiftFile, a: int, b: int, limit: int = 140) -> str:
        text = re.sub(r"\s+", " ", f.src[a:b]).strip()
        return text if len(text) <= limit else text[: limit - 1] + "…"

    def _body_range(self, t: TypeDecl, f: SwiftFile) -> Optional[Tuple[int, int]]:
        m = f.masked
        hit = re.compile(r"\bvar\s+body\s*:\s*some\s+View\s*\{").search(m, t.body[0], t.body[1])
        if not hit:
            return None
        brace = hit.end() - 1
        return brace, match_bracket(m, brace)

    def _leading_expression(self, f: SwiftFile, a: int, b: int) -> Tuple[int, int]:
        """The first expression of a view builder body, before any top-level
        `.modifier`."""
        m = f.masked
        i = skip_ws(m, a + 1)
        depth = 0
        j = i
        while j < b:
            c = m[j]
            if c in "({[":
                depth += 1
            elif c in ")}]":
                depth -= 1
            elif c == "\n" and depth == 0:
                k = skip_ws(m, j)
                if k < b and m[k] == ".":
                    return i, j
            j += 1
        return i, b

    # ---- passes ----------------------------------------------------------

    def find_root(self) -> str:
        for f in self.files:
            for t in f.types:
                if re.search(r"\bApp\b", t.inherits):
                    wg = re.compile(r"\bWindowGroup\b[^{]*\{").search(f.masked, t.body[0], t.body[1])
                    if not wg:
                        continue
                    brace = wg.end() - 1
                    sites = self._view_sites(f, brace, match_bracket(f.masked, brace))
                    if not sites:
                        raise ExtractionError(f"{f.path}: WindowGroup shows no view this extractor knows")
                    name = sites[0].name
                    # Follow pass-through wrappers (ContentView { RootView() }).
                    seen = set()
                    while name not in seen:
                        seen.add(name)
                        vf, vt = self.views[name]
                        body = self._body_range(vt, vf)
                        if not body:
                            break
                        inner = self._view_sites(vf, *body)
                        lead_a, lead_b = self._leading_expression(vf, *body)
                        only = vf.masked[lead_a:lead_b].strip()
                        if len(inner) == 1 and re.fullmatch(re.escape(inner[0].name) + r"\s*\(\s*\)", only):
                            name = inner[0].name
                        else:
                            break
                    return name
        raise ExtractionError("no `App` with a WindowGroup found")

    def root_links(self, root: str) -> None:
        f, t = self.views[root]
        body = self._body_range(t, f)
        if not body:
            raise ExtractionError(f"{f.path}: root view {root} has no body")
        a, b = self._leading_expression(f, *body)
        # Only the views it chooses between (`if` / `switch` branches) are
        # screens of their own; anything else in its body is part of it.
        for s in self._view_sites(f, a - 1, b):
            if s.condition:
                self.links.append(Link(root, s.name, "root", f.path, f.line(s.start), s.condition,
                                       call=self._snippet(f, s.start, s.end)))

    def presentation_links(self) -> None:
        for f in self.files:
            m = f.masked
            for hit in re.finditer(r"\.(" + "|".join(PRESENTERS) + r")\s*\(", m):
                if f.in_preview(hit.start()):
                    continue
                kind = PRESENTERS[hit.group(1)]
                line = f.line(hit.start())
                owner = self._owner(f, hit.start(), f".{hit.group(1)}")
                if not owner:
                    continue
                paren = hit.end() - 1
                close = match_bracket(m, paren)
                content = self._content_closure(m, paren, close)
                if content is None:
                    self.errors.append(f"{f.path}:{line}: .{hit.group(1)} with no content closure")
                    continue
                sites = self._view_sites(f, content[0], content[1])
                if not sites:
                    self.errors.append(
                        f"{f.path}:{line}: .{hit.group(1)} presents no view the extractor knows "
                        f"({self._snippet(f, content[0], content[1] + 1, 80)})"
                    )
                    continue
                for s in sites:
                    self.links.append(Link(owner, s.name, kind, f.path, f.line(s.start), s.condition,
                                           call=self._snippet(f, s.start, s.end)))

    @staticmethod
    def _content_closure(m: str, paren: int, close: int) -> Optional[Tuple[int, int]]:
        j = skip_ws(m, close + 1)
        if j < len(m) and m[j] == "{":
            return j, match_bracket(m, j)
        # `content: { … }` inside the parentheses.
        c = re.compile(r"\bcontent\s*:\s*\{").search(m, paren, close)
        if c:
            brace = c.end() - 1
            return brace, match_bracket(m, brace)
        return None

    def navigation_links(self) -> None:
        """`NavigationLink`s. A value link is covered by the owner's own
        `.navigationDestination`, or names its case statically
        (`value: SettingsPage.account`); anything else is an error."""
        destinations = [l for l in self.links if l.kind == "push"]
        for f in self.files:
            m = f.masked
            for hit in re.finditer(r"(?<![\w.])NavigationLink\b\s*(?=[({])", m):
                if f.in_preview(hit.start()):
                    continue
                line = f.line(hit.start())
                owner = self._owner(f, hit.start(), "NavigationLink")
                if not owner:
                    continue
                i = skip_ws(m, hit.end())
                args = None
                if m[i] == "(":
                    close = match_bracket(m, i)
                    args = (i, close)
                    i = skip_ws(m, close + 1)
                label = first_string_literal(f.src, args[0], args[1]) if args else None
                value = re.search(r"\bvalue\s*:\s*([^,)]+)", m[args[0]:args[1]]) if args else None
                if value:
                    expr = f.src[args[0] + value.start(1):args[0] + value.end(1)].strip()
                    static = re.fullmatch(r"([A-Z]\w*)\.(\w+)", expr)
                    if static:
                        typ, case = static.groups()
                        matches = [d for d in destinations if d.condition and re.search(
                            r"\bcase \." + re.escape(case) + r"\b", d.condition)
                            and typ in self._destination_type(d)]
                        if not matches:
                            self.errors.append(f"{f.path}:{line}: NavigationLink(value: {expr}) matches no navigationDestination")
                        for d in matches:
                            self.links.append(Link(owner, d.to, "push", f.path, line, d.condition,
                                                   label=label, call=self._snippet(f, hit.start(), args[1] + 1)))
                        continue
                    if any(d.source == owner for d in destinations):
                        continue  # the owner's own .navigationDestination already maps it
                    self.errors.append(f"{f.path}:{line}: NavigationLink(value: {expr}) can't be resolved to a screen")
                    continue
                # Destination given inline: `destination: X()` or a trailing closure.
                dest_range = None
                if args:
                    d = re.compile(r"\bdestination\s*:").search(m, args[0], args[1])
                    if d:
                        dest_range = (d.end(), args[1])
                if dest_range is None and i < len(m) and m[i] == "{":
                    dest_range = (i, match_bracket(m, i))
                sites = self._view_sites(f, *dest_range) if dest_range else []
                if not sites:
                    self.errors.append(f"{f.path}:{line}: NavigationLink to no view the extractor knows")
                    continue
                s = sites[0]
                self.links.append(Link(owner, s.name, "push", f.path, line,
                                       label=label, call=self._snippet(f, s.start, s.end)))

    def _destination_type(self, link: Link) -> str:
        f = next(x for x in self.files if x.path == link.file)
        # The navigationDestination(for: T.self) nearest above the call site.
        upto = sum(len(l) + 1 for l in f.src.split("\n")[: link.line - 1])
        hits = list(re.finditer(r"navigationDestination\s*\(\s*for\s*:\s*([\w.]+)", f.masked[:upto]))
        return hits[-1].group(1) if hits else ""

    def tab_links(self) -> None:
        for f in self.files:
            m = f.masked
            for hit in re.finditer(r"(?<![\w.])TabView\b[^{]*\{", m):
                if f.in_preview(hit.start()):
                    continue
                brace = hit.end() - 1
                close = match_bracket(m, brace)
                block = m[brace:close]
                if ".tabItem" not in block and not re.search(r"(?<![\w.])Tab\s*\(", block):
                    continue  # a paging TabView, not tabs
                owner = self._owner(f, hit.start(), "TabView")
                if not owner:
                    continue
                for s in self._view_sites(f, brace, close):
                    after = m[s.end:close]
                    ti = re.search(r"\.tabItem\s*\{", after)
                    label = None
                    if ti:
                        tb = s.end + ti.end() - 1
                        tab_src = f.src[tb:match_bracket(m, tb)]
                        text = re.search(r'\bText\(\s*"([^"]*)"', tab_src)
                        label = text.group(1) if text else first_string_literal(f.src, tb, tb + len(tab_src))
                    self.links.append(Link(owner, s.name, "tab", f.path, f.line(s.start), label=label,
                                           call=self._snippet(f, s.start, s.end)))
                # Modern `Tab("Title", …) { View() }`.
                for th in re.finditer(r"(?<![\w.])Tab\s*\(", block):
                    p = brace + th.end() - 1
                    pc = match_bracket(m, p)
                    label = first_string_literal(f.src, p, pc)
                    j = skip_ws(m, pc + 1)
                    if m[j] == "{":
                        for s in self._view_sites(f, j, match_bracket(m, j))[:1]:
                            self.links.append(Link(owner, s.name, "tab", f.path, f.line(s.start), label=label))

    def stack_root_links(self) -> None:
        """A `NavigationStack { SomeView() … }` outside a TabView: SomeView is
        where that stack starts (OnboardingFlowView → WelcomeView)."""
        for f in self.files:
            m = f.masked
            tab_ranges = []
            for th in re.finditer(r"(?<![\w.])TabView\b[^{]*\{", m):
                tab_ranges.append((th.start(), match_bracket(m, th.end() - 1)))
            for hit in re.finditer(r"(?<![\w.])NavigationStack\b(\s*\([^{]*\))?\s*\{", m):
                if f.in_preview(hit.start()) or any(a < hit.start() < b for a, b in tab_ranges):
                    continue
                brace = hit.end() - 1
                a, b = self._leading_expression(f, brace, match_bracket(m, brace))
                hit2 = self._view_pattern.match(m, a)
                if not hit2:
                    continue
                owner = self._owner(f, hit.start(), "NavigationStack")
                if owner and hit2.group(1) != owner:
                    end = self._call_extent(m, a)
                    self.links.append(Link(owner, hit2.group(1), "root", f.path, f.line(a),
                                           call=self._snippet(f, a, end)))

    def uikit_links(self) -> None:
        """Representables that present UIKit controllers themselves, driven by
        an `isPresented:` binding (`ActivityView`, `MessageComposeView`)."""
        presenters: Dict[str, Tuple[SwiftFile, int]] = {}
        for f in self.files:
            for hit in UIKIT_PRESENTATION.finditer(f.masked):
                t = f.enclosing_type(hit.start())
                while t is not None and t.name not in self.views:
                    t = f.enclosing_type(t.start)
                if t is None:
                    self.errors.append(f"{f.path}:{f.line(hit.start())}: UIKit presentation outside any view")
                    continue
                presenters.setdefault(t.name, (f, hit.start()))
        driven: Set[str] = set()
        for f in self.files:
            m = f.masked
            for name in presenters:
                for hit in re.finditer(r"(?<![\w.])" + name + r"\s*\(", m):
                    if f.in_preview(hit.start()):
                        continue
                    close = match_bracket(m, hit.end() - 1)
                    if not re.search(r"\bisPresented\s*:", m[hit.end():close]):
                        continue
                    owner = self._owner(f, hit.start(), name)
                    if owner and owner != name:
                        driven.add(name)
                        self.uikit_presented.add(name)
                        self.links.append(Link(owner, name, "sheet", f.path, f.line(hit.start()),
                                               label="system sheet", call=self._snippet(f, hit.start(), close + 1)))
        for name, (f, off) in presenters.items():
            if name not in driven:
                self.errors.append(
                    f"{f.path}:{f.line(off)}: {name} presents a UIKit controller but nothing drives it "
                    f"with isPresented:, so the extractor can't tell who opens it"
                )

    def dialog_pass(self) -> None:
        for f in self.files:
            for hit in re.finditer(r"\.(alert|confirmationDialog)\s*\(", f.masked):
                if f.in_preview(hit.start()):
                    continue
                owner = self._owner(f, hit.start(), "." + hit.group(1))
                if not owner:
                    continue
                close = match_bracket(f.masked, hit.end() - 1)
                title = first_string_literal(f.src, hit.end(), close)
                self.dialogs[owner].append({
                    "kind": "alert" if hit.group(1) == "alert" else "confirmation",
                    "title": title, "file": f.path, "line": f.line(hit.start()),
                })

    # ---- assembly --------------------------------------------------------

    def embedders(self) -> Dict[str, Set[str]]:
        """view → views whose code constructs it (outside previews)."""
        out: Dict[str, Set[str]] = defaultdict(set)
        for f in self.files:
            for hit in self._view_pattern.finditer(f.masked):
                if f.in_preview(hit.start()):
                    continue
                t = f.enclosing_type(hit.start())
                while t is not None and t.name not in self.views:
                    t = f.enclosing_type(t.start)
                if t is not None and t.name != hit.group(1):
                    out[hit.group(1)].add(t.name)
        return out

    def run(self) -> dict:
        root = self.find_root()
        self.root_links(root)
        self.tab_links()
        self.stack_root_links()
        self.presentation_links()
        self.navigation_links()
        self.uikit_links()
        self.dialog_pass()

        embed = self.embedders()
        # Grow the screen set from the root: a link's target becomes a screen
        # once the view holding its call site is on screen itself.
        screens: Set[str] = {root}
        while True:
            grown = {l.to for l in self.links if self._screen_owners(l.source, screens, embed)}
            if grown <= screens:
                break
            screens |= grown
        resolved: List[Tuple[str, Link]] = []
        for l in self.links:
            owners = self._screen_owners(l.source, screens, embed)
            if not owners:
                self.errors.append(
                    f"{l.file}:{l.line}: {l.source} opens {l.to}, but {l.source} is never on screen "
                    f"(not presented, and not inside anything that is)"
                )
            for o in sorted(owners):
                resolved.append((o, l))
        if self.errors:
            raise ExtractionError("\n".join(self.errors))

        screen_objs = []
        for sid in sorted(screens):
            f, t = self.views[sid]
            previews = [name or "Default" for (a, b), name in zip(f.previews, f.preview_names())
                        if re.search(r"(?<![\w.])" + sid + r"\b", f.masked[a:b])]
            dialogs = []
            # A screen's dialogs include those raised by its components.
            for o in [sid] + sorted(c for c in self.dialogs if c not in screens and sid in self._screen_owners(c, screens, embed)):
                dialogs.extend(self.dialogs.get(o, []))
            screen_objs.append(Screen(sid, f.path, f.line(t.start), previews=previews, dialogs=dialogs))

        links = []
        seen = set()
        for frm, l in resolved:
            key = (frm, l.to, l.kind, l.file, l.line)
            if key in seen:
                continue
            seen.add(key)
            d = asdict(l)
            d["from"] = frm
            d["via"] = l.source if l.source != frm else None
            del d["source"]
            links.append(d)
        links.sort(key=lambda d: (d["from"], d["file"], d["line"], d["to"]))
        return {
            "platform": "ios",
            "root": root,
            "screens": [asdict(s) for s in screen_objs],
            "links": links,
        }

    def _screen_owners(self, view: str, screens: Set[str], embed: Dict[str, Set[str]],
                       seen: Optional[Set[str]] = None) -> Set[str]:
        if view in screens:
            return {view}
        seen = seen or set()
        if view in seen:
            return set()
        seen.add(view)
        out: Set[str] = set()
        for parent in embed.get(view, ()):
            out |= self._screen_owners(parent, screens, embed, seen)
        return out


def extract(source_root: str) -> dict:
    try:
        return IOSExtractor(source_root).run()
    except SwiftParseError as e:
        raise ExtractionError(str(e))
