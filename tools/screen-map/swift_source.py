"""Just enough Swift lexing for the screen-map extractor.

Nothing here understands Swift's grammar. It does three things reliably:
masks comments and string contents (so a brace or a `.sheet(` inside either
can't be mistaken for code), finds the bracket that closes a given one, and
tells you which type declaration an offset sits inside. Masking keeps every
offset where it was, so positions in the masked text are positions in the
file.
"""

import re
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

_PAIRS = {"(": ")", "{": "}", "[": "]"}


class SwiftParseError(Exception):
    pass


def _skip_string(src: str, i: int) -> int:
    """`src[i]` opens a string literal (optionally `#`-delimited). Returns the
    index just past its end, following `\\( ... )` interpolations, which may
    themselves hold strings."""
    hashes = 0
    while src[i] == "#":
        hashes += 1
        i += 1
    multiline = src.startswith('"""', i)
    quote = '"""' if multiline else '"'
    closer = quote + "#" * hashes
    j = i + len(quote)
    n = len(src)
    while j < n:
        if src.startswith("\\" + "#" * hashes + "(", j):
            # Interpolation: balanced parens, strings allowed inside.
            j += 2 + hashes
            depth = 1
            while j < n and depth:
                c = src[j]
                if c == '"' or (c == "#" and src.startswith('"', j + 1)):
                    j = _skip_string(src, j)
                    continue
                if c == "(":
                    depth += 1
                elif c == ")":
                    depth -= 1
                j += 1
            continue
        if hashes == 0 and src[j] == "\\":
            j += 2
            continue
        if src.startswith(closer, j):
            return j + len(closer)
        if not multiline and src[j] == "\n":
            raise SwiftParseError("unterminated string literal")
        j += 1
    raise SwiftParseError("unterminated string literal")


def mask(src: str) -> str:
    """Returns `src` with comments blanked and string contents blanked
    (quotes kept), newlines preserved, same length."""
    out = list(src)
    i, n = 0, len(src)

    def blank(a: int, b: int) -> None:
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif src.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if src.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif src.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            blank(i, j)
            i = j
        elif src[i] == '"' or (src[i] == "#" and re.match(r'#+"', src[i:i + 8])):
            j = _skip_string(src, i)
            # Keep the delimiters so a call like Text("…") still reads as one.
            start = src.index('"', i)
            blank(start + 1, j - 1)
            i = j
        else:
            i += 1
    return "".join(out)


def match_bracket(masked: str, i: int) -> int:
    """Index of the bracket closing the one at `masked[i]`."""
    opener = masked[i]
    closer = _PAIRS[opener]
    depth = 0
    for j in range(i, len(masked)):
        c = masked[j]
        if c == opener:
            depth += 1
        elif c == closer:
            depth -= 1
            if depth == 0:
                return j
    raise SwiftParseError(f"unbalanced {opener!r}")


def skip_ws(masked: str, i: int) -> int:
    while i < len(masked) and masked[i].isspace():
        i += 1
    return i


@dataclass
class TypeDecl:
    name: str          # for `extension X`, the extended type
    keyword: str       # struct / class / enum / extension
    inherits: str      # the text between the name and `{`
    start: int         # offset of the keyword
    body: Tuple[int, int]  # offsets of `{` and its `}`

    @property
    def is_view(self) -> bool:
        return bool(re.search(r"\bView\b|UIViewControllerRepresentable|UIViewRepresentable", self.inherits))


@dataclass
class SwiftFile:
    path: str          # relative to the app source root
    src: str
    masked: str = ""
    types: List[TypeDecl] = field(default_factory=list)
    previews: List[Tuple[int, int]] = field(default_factory=list)
    _line_starts: List[int] = field(default_factory=list)

    def __post_init__(self) -> None:
        try:
            self.masked = mask(self.src)
        except SwiftParseError as e:
            raise SwiftParseError(f"{self.path}: {e}")
        self._line_starts = [0] + [m.end() for m in re.finditer(r"\n", self.src)]
        self._find_types()
        self._find_previews()

    def line(self, offset: int) -> int:
        lo, hi = 0, len(self._line_starts) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if self._line_starts[mid] <= offset:
                lo = mid
            else:
                hi = mid - 1
        return lo + 1

    def _find_types(self) -> None:
        pattern = re.compile(r"\b(struct|class|enum|extension|actor)\s+([A-Za-z_][\w.]*)")
        for m in pattern.finditer(self.masked):
            brace = self.masked.find("{", m.end())
            if brace < 0:
                continue
            # A declaration's header never spans a `;` or a `}`.
            header = self.masked[m.end():brace]
            if ";" in header or "}" in header:
                continue
            try:
                end = match_bracket(self.masked, brace)
            except SwiftParseError as e:
                raise SwiftParseError(f"{self.path}:{self.line(brace)}: {e}")
            name = m.group(2).split(".")[-1]
            self.types.append(TypeDecl(name, m.group(1), header, m.start(), (brace, end)))

    def _find_previews(self) -> None:
        for m in re.finditer(r"#Preview\b", self.masked):
            brace = self.masked.find("{", m.end())
            self.previews.append((m.start(), match_bracket(self.masked, brace)))

    def in_preview(self, offset: int) -> bool:
        return any(a <= offset <= b for a, b in self.previews)

    def enclosing_type(self, offset: int) -> Optional[TypeDecl]:
        best = None
        for t in self.types:
            if t.body[0] < offset < t.body[1]:
                if best is None or t.body[0] > best.body[0]:
                    best = t
        return best

    def preview_names(self) -> List[str]:
        names = []
        for a, _ in self.previews:
            m = re.match(r'#Preview\s*\(\s*"([^"]*)"', self.src[a:a + 200])
            names.append(m.group(1) if m else "")
        return names


def first_string_literal(src: str, a: int, b: int) -> Optional[str]:
    m = re.search(r'"((?:[^"\\\n]|\\.)*)"', src[a:b])
    return m.group(1) if m else None


def declared_views(files: List[SwiftFile]) -> Dict[str, Tuple[SwiftFile, TypeDecl]]:
    """Every struct/class conforming to View or a UIKit representable."""
    views: Dict[str, Tuple[SwiftFile, TypeDecl]] = {}
    for f in files:
        for t in f.types:
            if t.keyword in ("struct", "class") and t.is_view:
                views[t.name] = (f, t)
    return views
