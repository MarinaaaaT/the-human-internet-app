# Screen map

A map of every screen in the iOS app and which screen opens which, read from
the Swift source and rebuilt on every push to `main`
(`.github/workflows/screen-map.yml`). It's the base for wireframes: what's
there today, how you reach it, and its states.

```
tools/screen-map/
  extract_ios.py            reads the Swift source → screens + links
  swift_source.py           the little Swift lexing it needs
  screen-map.notes.yml      what the code can't say: names, groups, states, flags, conditions in words
  build.py                  extract + merge notes + render
  render.py, page.html      the outputs: JSON, Markdown, Mermaid, the HTML map
  snapshot-ios.sh           renders the screenshots (runs ScreenMapSnapshotTests)
  test_extract_ios.py       extractor tests
```

## Run it

```bash
python3 -m venv /tmp/screen-map-venv && /tmp/screen-map-venv/bin/pip install -r tools/screen-map/requirements.txt
tools/screen-map/snapshot-ios.sh                                   # ~3 min after the first build
/tmp/screen-map-venv/bin/python tools/screen-map/build.py --screens tools/screen-map/out/ios-screens
open tools/screen-map/out/index.html                               # or serve the folder
```

`build.py` writes into `tools/screen-map/out/` (git-ignored):

| File | For |
|---|---|
| `index.html` + `screens/*.png` | The map: a tree of screenshots, a panel per screen, every screen by group below. `#ScreenID` in the URL opens one. |
| `screen-map.json` | Everything, for tools and for Claude. |
| `screen-map.md` | The same as text, one section per screen. The best thing to hand Claude as context for a redesign. |
| `screen-map.mmd` | A Mermaid flowchart. |

## What counts as a screen

The extractor starts at the view in `WindowGroup` (through pass-through
wrappers like `ContentView`) and follows:

- the root view's `if` / `switch` branches (`root`)
- `TabView` children with `.tabItem` or `Tab(…)` (`tab`); a paging `TabView` is ignored
- `NavigationStack { SomeView() }` outside a tab (`root`)
- `.sheet`, `.fullScreenCover`, `.popover`, `.inspector`, `.navigationDestination`
- `NavigationLink { … }` / `NavigationLink(destination:)`, and `NavigationLink(value: Type.case)` through the matching `.navigationDestination(for: Type.self)`
- UIKit representables that call `present(_:)`, driven by an `isPresented:` binding (the share sheet, the Messages composer)

A presentation inside a component (a row, a banner) is attributed to every
screen that component sits in. `#Preview` blocks are ignored. Alerts and
confirmation dialogs are listed on their screen, not drawn as screens.

**It fails rather than guessing.** A presentation whose content it can't
name, a `NavigationLink(value:)` it can't resolve, a UIKit `present` nobody
drives, or a presenter that's never on screen stops the build with the file
and line. Teach `extract_ios.py` the new pattern (and add a fixture test)
rather than leaving the screen out.

## When you add a screen

Nothing is required: merge, and the map picks it up. Two optional follow-ups
make it better, and `build.py` warns until they're done:

- an entry in `screen-map.notes.yml` (its name, group, states, flags)
- a line in `ScreenMapSnapshotTests.catalog` so it gets a screenshot

## Tests

```bash
python3 -m unittest discover tools/screen-map
```

`CurrentAppTests` pins every link in today's app against a hand-checked
list. CI runs it only when a pull request changes the extractor, so an
app-only change never needs a test edit.
