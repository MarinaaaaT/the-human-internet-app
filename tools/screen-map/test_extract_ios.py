"""Tests for the iOS screen-map extractor.

    python3 -m unittest discover tools/screen-map

`CurrentAppTests` pins what the extractor finds in the real app against a
list checked by hand against every `.sheet` / `.fullScreenCover` /
`.navigationDestination` / `NavigationLink` / `TabView` call site (Dec 2026).
It runs locally and on pull requests that change the extractor, not on
ones that only change the app (CI sets SCREEN_MAP_SKIP_PIN): a new sheet
must reach the map with no hand edit. When it fails because the app has
moved on, check the new links are right, then update EXPECTED_LINKS.

The fixture tests feed the extractor small made-up apps to check it
attributes links correctly and refuses what it can't place.
"""

import os
import shutil
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from extract_ios import ExtractionError, extract  # noqa: E402
from swift_source import mask  # noqa: E402

APP_SOURCE = os.path.join(HERE, "..", "..", "the-human-internet", "the-human-internet")

# (from, kind, to)
EXPECTED_LINKS = {
    ("RootView", "root", "FaceIDGateView"),
    ("RootView", "root", "MainTabView"),
    ("RootView", "root", "OnboardingFlowView"),
    ("RootView", "sheet", "DeveloperMenuView"),
    ("RootView", "fullScreenCover", "PhotoVerificationView"),
    ("MainTabView", "tab", "CameraCaptureView"),
    ("MainTabView", "tab", "ProfileView"),
    ("OnboardingFlowView", "root", "WelcomeView"),
    ("OnboardingFlowView", "push", "ProfileSetupView"),
    ("OnboardingFlowView", "push", "IdentityVerificationView"),
    ("OnboardingFlowView", "push", "WelcomeHumanView"),
    ("IdentityVerificationView", "fullScreenCover", "StripeIdentityWebView"),
    ("CameraCaptureView", "push", "PhotoDetailView"),
    ("CameraCaptureView", "sheet", "CongratsSheetView"),
    ("ProfileView", "push", "PhotoDetailView"),
    ("ProfileView", "sheet", "SettingsView"),
    ("PhotoDetailView", "sheet", "ShareSheetView"),
    ("PhotoDetailView", "sheet", "PreviewAsSheetView"),
    ("PhotoDetailView", "fullScreenCover", "PhotoVerificationView"),
    ("PhotoDetailView", "sheet", "WebPreviewView"),
    ("PhotoVerificationView", "sheet", "PhotoVerificationInfoSheet"),
    ("PhotoVerificationView", "sheet", "ReportPhotoSheet"),
    ("ShareSheetView", "sheet", "ShareInstructionsSheetView"),
    ("ShareSheetView", "sheet", "ActivityView"),
    ("ShareSheetView", "sheet", "MessageComposeView"),
    ("SettingsView", "push", "ProfileSettingsView"),
    ("SettingsView", "push", "PhotoSettingsView"),
    ("SettingsView", "push", "AccountSettingsView"),
    ("SettingsView", "sheet", "WebPreviewView"),
    ("ProfileSettingsView", "sheet", "EditUsernameSheet"),
    ("ProfileSettingsView", "sheet", "VerificationStatusSheet"),
    ("ProfileSettingsView", "sheet", "VerifiedNameSheet"),
    ("ProfileSettingsView", "sheet", "IdentityVerificationView"),
    ("PhotoSettingsView", "push", "AccountSettingsView"),
    ("PhotoSettingsView", "push", "ProfileSettingsView"),
    ("AccountSettingsView", "sheet", "PrivacyEditSheet"),
    ("AccountSettingsView", "sheet", "DeleteAccountConfirmationSheet"),
    ("DeveloperMenuView", "push", "DeveloperToolsView"),
    ("DeveloperMenuView", "push", "FeatureFlagsView"),
    ("DeveloperMenuView", "push", "FlowTriggersView"),
    ("DeveloperMenuView", "push", "DesignSystemStyleguide"),
    ("FlowTriggersView", "fullScreenCover", "StripeIdentityWebView"),
}


@unittest.skipIf(os.environ.get("SCREEN_MAP_SKIP_PIN"), "pinned app links are checked only when the extractor changes")
class CurrentAppTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = extract(APP_SOURCE)

    def test_root_is_root_view(self):
        self.assertEqual(self.data["root"], "RootView")

    def test_links_match_hand_checked_list(self):
        found = {(l["from"], l["kind"], l["to"]) for l in self.data["links"]}
        self.assertEqual(found - EXPECTED_LINKS, set(), "new links: check them, then add to EXPECTED_LINKS")
        self.assertEqual(EXPECTED_LINKS - found, set(), "links gone: check they really went, then remove them")

    def test_every_presented_view_is_a_screen_with_a_parent(self):
        ids = {s["id"] for s in self.data["screens"]}
        targets = {to for _, _, to in EXPECTED_LINKS}
        self.assertEqual(ids, targets | {"RootView"})

    def test_conditions_are_read_from_the_code(self):
        by = {(l["from"], l["to"]): l for l in self.data["links"]}
        self.assertEqual(by[("RootView", "MainTabView")]["condition"], "appState.isOnboarded")
        self.assertEqual(by[("RootView", "FaceIDGateView")]["condition"], "appState.faceIDGate != nil")
        self.assertIn("case .verify", by[("OnboardingFlowView", "IdentityVerificationView")]["condition"])
        self.assertIn("isIdentityVerificationInOnboardingEnabled",
                      by[("OnboardingFlowView", "IdentityVerificationView")]["condition"])

    def test_tab_labels(self):
        tabs = {l["to"]: l["label"] for l in self.data["links"] if l["kind"] == "tab"}
        self.assertEqual(tabs, {"CameraCaptureView": "Camera", "ProfileView": "Gallery"})

    def test_preview_presentations_are_ignored(self):
        # Every sheet file's #Preview wraps it in Color.clear.sheet { }.
        self.assertFalse(any(l["file"].endswith("VerifiedNameSheet.swift") for l in self.data["links"]))

    def test_dialogs_are_attributed(self):
        settings = next(s for s in self.data["screens"] if s["id"] == "SettingsView")
        self.assertIn("Log out of the human internet?", [d["title"] for d in settings["dialogs"]])


class FixtureApp:
    def __init__(self, files):
        self.dir = tempfile.mkdtemp()
        base = {
            "App.swift": """
                import SwiftUI
                @main struct DemoApp: App {
                    var body: some Scene { WindowGroup { RootView() } }
                }
            """,
        }
        base.update(files)
        for name, src in base.items():
            path = os.path.join(self.dir, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as fh:
                fh.write(textwrap.dedent(src))

    def __enter__(self):
        return self.dir

    def __exit__(self, *exc):
        shutil.rmtree(self.dir)


class FixtureTests(unittest.TestCase):
    def links(self, files):
        with FixtureApp(files) as d:
            return {(l["from"], l["kind"], l["to"]) for l in extract(d)["links"]}

    def test_sheet_in_component_is_attributed_to_its_screen(self):
        links = self.links({"Root.swift": """
            struct RootView: View {
                var body: some View { HomeView() }
            }
            struct HomeView: View {
                var body: some View { VStack { Row() } }
            }
            struct Row: View {
                @State var show = false
                var body: some View {
                    Button("Open") { show = true }
                        .sheet(isPresented: $show) { DetailSheet() }
                }
            }
            struct DetailSheet: View { var body: some View { Text("Hi") } }
        """})
        # RootView only wraps HomeView, so HomeView is the root; Row is part
        # of it, so the sheet Row presents belongs to HomeView.
        self.assertEqual(links, {("HomeView", "sheet", "DetailSheet")})

    def test_strings_and_comments_cannot_fake_a_presentation(self):
        links = self.links({"Root.swift": """
            struct RootView: View {
                // .sheet(isPresented: $x) { Ghost() }
                var body: some View {
                    Text(".fullScreenCover(isPresented: $y) { Ghost() }")
                        .sheet(isPresented: .constant(false)) { RealSheet() }
                }
            }
            struct Ghost: View { var body: some View { EmptyView() } }
            struct RealSheet: View { var body: some View { EmptyView() } }
        """})
        self.assertEqual(links, {("RootView", "sheet", "RealSheet")})

    def test_unknown_presented_content_fails_loudly(self):
        with FixtureApp({"Root.swift": """
            struct RootView: View {
                var body: some View {
                    Text("x").sheet(isPresented: .constant(true)) { makeSomething() }
                }
            }
        """}) as d:
            with self.assertRaises(ExtractionError) as ctx:
                extract(d)
            self.assertIn("Root.swift", str(ctx.exception))
            self.assertIn("presents no view", str(ctx.exception))

    def test_unresolvable_navigation_link_fails_loudly(self):
        with FixtureApp({"Root.swift": """
            struct RootView: View {
                var body: some View { NavigationStack { List { NavigationLink(value: item) { Text("x") } } } }
            }
        """}) as d:
            with self.assertRaises(ExtractionError) as ctx:
                extract(d)
            self.assertIn("can't be resolved", str(ctx.exception))

    def test_uikit_presentation_nobody_drives_fails_loudly(self):
        with FixtureApp({"Root.swift": """
            struct RootView: View { var body: some View { Text("x").background(Presenter()) } }
            struct Presenter: UIViewControllerRepresentable {
                func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
                func updateUIViewController(_ vc: UIViewController, context: Context) {
                    vc.present(UIViewController(), animated: true)
                }
            }
        """}) as d:
            with self.assertRaises(ExtractionError) as ctx:
                extract(d)
            self.assertIn("nothing drives it", str(ctx.exception))

    def test_presenter_never_on_screen_fails_loudly(self):
        with FixtureApp({"Root.swift": """
            struct RootView: View { var body: some View { Text("x") } }
            struct Orphan: View {
                var body: some View { Text("y").sheet(isPresented: .constant(true)) { Leaf() } }
            }
            struct Leaf: View { var body: some View { Text("z") } }
        """}) as d:
            with self.assertRaises(ExtractionError) as ctx:
                extract(d)
            self.assertIn("never on screen", str(ctx.exception))

    def test_static_value_link_resolves_through_destination(self):
        links = self.links({"Root.swift": """
            enum Page: Hashable { case a, b }
            struct RootView: View {
                var body: some View {
                    NavigationStack {
                        List { OtherRow() }
                            .navigationDestination(for: Page.self) { page in
                                switch page {
                                case .a: PageA()
                                case .b: PageB()
                                }
                            }
                    }
                }
            }
            struct OtherRow: View { var body: some View { Text("row") } }
            struct PageA: View { var body: some View { NavigationLink(value: Page.b) { Text("to b") } } }
            struct PageB: View { var body: some View { Text("b") } }
        """})
        self.assertIn(("RootView", "push", "PageA"), links)
        self.assertIn(("PageA", "push", "PageB"), links)

    def test_masking_keeps_offsets_and_handles_interpolation(self):
        src = 'let s = "a \\(n == 1 ? "" : "s") }"; let t = 1 // }\n'
        m = mask(src)
        self.assertEqual(len(m), len(src))
        self.assertNotIn("}", m)
        self.assertIn("let t = 1", m)


if __name__ == "__main__":
    unittest.main()
