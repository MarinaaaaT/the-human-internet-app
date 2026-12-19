//
//  ScreenMapSnapshotTests.swift
//  the-human-internetTests
//
//  Screenshots for the screen map (tools/screen-map). Renders each screen
//  the map knows about with fixture data and writes `<ScreenID>.png`.
//
//  Skipped unless `SCREEN_MAP_SNAPSHOT_DIR` names a folder, so an ordinary
//  test run never pays for it. tools/screen-map/snapshot-ios.sh sets it
//  (xcodebuild passes `TEST_RUNNER_`-prefixed variables to the runner).
//
//  The keys are the screen ids in screen-map.json — the views' type names.
//  A screen the map lists with no entry here gets a "no screenshot yet"
//  placeholder and a warning from build.py, so adding one is a matter of
//  adding a line below.
//

import SwiftUI
import UIKit
import XCTest
@testable import the_human_internet

@MainActor
final class ScreenMapSnapshotTests: XCTestCase {

    private enum Presentation {
        /// Fills the screen: a root, a tab, a push or a full-screen cover.
        case screen
        /// Fills the screen inside a NavigationStack, so its title bar shows.
        case pushed
        /// Presented as a sheet over a blank screen, as its #Preview does.
        case sheet
    }

    private struct Entry {
        let id: String
        let presentation: Presentation
        /// Seconds to let it settle (layout, a first `.task`, local images).
        var settle: Double = 1.2
        let view: @MainActor (AppState) -> AnyView
    }

    // MARK: - Fixture

    private static let userID = UUID(uuidString: "5C6D2E1A-0000-4000-8000-000000000001")!

    private static func photoID(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "5C6D2E1A-0000-4000-8000-%012d", 100 + n))!
    }

    private static func makeAppState() -> AppState {
        let state = AppState()
        var user = HumanUser()
        user.id = userID
        user.username = "demo account"
        user.privacy = .public_
        user.verificationStatus = .verified
        user.onboardingStep = .completed
        user.showIdentity = true
        user.socialLinks = [SocialLink(platform: .instagram, handle: "thehumaninternet")]
        state.user = user
        state.isOnboarded = true
        state.photos = (0..<9).map { n in
            VerifiedPhoto(
                id: photoID(n),
                userID: userID,
                capturedAt: Date(timeIntervalSince1970: 1_797_000_000 - Double(n) * 86_400),
                shortCode: "fixture\(n)"
            )
        }
        for key in ["identity_verification_onboarding", "identity_verification_settings", "edit_mode"] {
            state.featureFlags[key] = .all
        }
        return state
    }

    /// Puts a picture on disk for every fixture photo, where `LocalPhotoStore`
    /// looks before downloading, so grids and detail show photos rather than
    /// loading placeholders. Generated, so no real photo ships in the repo.
    private static func seedPhotos(_ photos: [VerifiedPhoto]) {
        let hues: [CGFloat] = [0.58, 0.08, 0.33, 0.95, 0.12, 0.5, 0.75, 0.02, 0.42]
        for (n, photo) in photos.enumerated() {
            let size = CGSize(width: 900, height: 1200)
            let image = UIGraphicsImageRenderer(size: size).image { ctx in
                let hue = hues[n % hues.count]
                let top = UIColor(hue: hue, saturation: 0.45, brightness: 0.95, alpha: 1).cgColor
                let bottom = UIColor(hue: hue + 0.06, saturation: 0.7, brightness: 0.55, alpha: 1).cgColor
                let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [top, bottom] as CFArray, locations: [0, 1])!
                ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width * 0.3, y: size.height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                UIColor.white.withAlphaComponent(0.25).setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: size.width * 0.55, y: size.height * 0.12, width: 220, height: 220))
            }
            // Written directly rather than through `store`, which writes on a
            // background queue: the view must find it on its first look.
            let url = LocalPhotoStore.fileURL(photoID: photo.id, userID: photo.userID)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? image.jpegData(compressionQuality: 0.8)?.write(to: url, options: .atomic)
        }
    }

    // MARK: - Catalog

    private static var catalog: [Entry] {
        let samplePhoto = { (s: AppState) in s.photos[0] }
        return [
            // Root
            Entry(id: "FaceIDGateView", presentation: .screen) { _ in
                AnyView(FaceIDGateView(gate: FaceIDGate(moment: .relaunch), onPass: {}, onLogOut: {}))
            },
            // Onboarding
            Entry(id: "WelcomeView", presentation: .screen) { _ in
                AnyView(WelcomeView(onConfigureRequest: { _ in }, onCompletion: { _ in }))
            },
            Entry(id: "ProfileSetupView", presentation: .pushed) { _ in
                AnyView(ProfileSetupView(onNext: {}))
            },
            Entry(id: "IdentityVerificationView", presentation: .pushed) { _ in
                AnyView(IdentityVerificationView(onSkip: {}, onFinish: {}))
            },
            Entry(id: "WelcomeHumanView", presentation: .screen) { _ in
                AnyView(WelcomeHumanView(onTakePhoto: {}))
            },
            // Camera
            Entry(id: "CameraCaptureView", presentation: .pushed) { _ in
                AnyView(CameraCaptureView())
            },
            Entry(id: "CongratsSheetView", presentation: .sheet) { _ in
                AnyView(CongratsSheetView())
            },
            // Gallery
            Entry(id: "ProfileView", presentation: .pushed, settle: 2) { _ in
                AnyView(ProfileView())
            },
            Entry(id: "PhotoDetailView", presentation: .pushed, settle: 2) { s in
                AnyView(PhotoDetailView(photo: samplePhoto(s)))
            },
            // Sharing
            Entry(id: "PreviewAsSheetView", presentation: .sheet) { _ in
                AnyView(PreviewAsSheetView(onContinue: { _ in }))
            },
            Entry(id: "PhotoVerificationView", presentation: .screen, settle: 2) { s in
                AnyView(PhotoVerificationView(photoID: samplePhoto(s).id))
            },
            Entry(id: "PhotoVerificationInfoSheet", presentation: .sheet) { _ in
                AnyView(PhotoVerificationInfoSheet())
            },
            Entry(id: "ReportPhotoSheet", presentation: .sheet) { s in
                AnyView(ReportPhotoSheet(photoID: samplePhoto(s).id))
            },
            Entry(id: "ShareSheetView", presentation: .sheet, settle: 2) { s in
                AnyView(ShareSheetView(photo: samplePhoto(s)))
            },
            Entry(id: "ShareInstructionsSheetView", presentation: .sheet) { _ in
                AnyView(ShareInstructionsSheetView(onContinue: {}))
            },
            // Settings
            Entry(id: "SettingsView", presentation: .screen) { _ in
                AnyView(SettingsView())
            },
            Entry(id: "ProfileSettingsView", presentation: .pushed) { _ in
                AnyView(ProfileSettingsView())
            },
            Entry(id: "PhotoSettingsView", presentation: .pushed) { _ in
                AnyView(PhotoSettingsView())
            },
            Entry(id: "AccountSettingsView", presentation: .pushed) { _ in
                AnyView(AccountSettingsView(onAccountDeleted: {}))
            },
            Entry(id: "EditUsernameSheet", presentation: .sheet) { _ in
                AnyView(EditUsernameSheet())
            },
            Entry(id: "VerificationStatusSheet", presentation: .sheet) { s in
                AnyView(VerificationStatusSheet(status: s.user.verificationStatus))
            },
            Entry(id: "VerifiedNameSheet", presentation: .sheet) { _ in
                AnyView(VerifiedNameSheet(identity: VerifiedIdentity(rawName: "DEMO ACCOUNT", verifiedAt: Date(timeIntervalSince1970: 1_797_000_000))))
            },
            Entry(id: "PrivacyEditSheet", presentation: .sheet) { _ in
                AnyView(PrivacyEditSheet())
            },
            // Developer
            Entry(id: "DeveloperMenuView", presentation: .screen) { _ in
                AnyView(DeveloperMenuView())
            },
            Entry(id: "DeveloperToolsView", presentation: .pushed) { _ in
                AnyView(DeveloperToolsView())
            },
            Entry(id: "FeatureFlagsView", presentation: .pushed) { _ in
                AnyView(FeatureFlagsView())
            },
            Entry(id: "FlowTriggersView", presentation: .pushed) { _ in
                AnyView(FlowTriggersView())
            },
            Entry(id: "DesignSystemStyleguide", presentation: .pushed) { _ in
                AnyView(DesignSystemStyleguide())
            },
        ]
    }

    // MARK: - Test

    func testRenderScreenMapSnapshots() async throws {
        guard let dir = ProcessInfo.processInfo.environment["SCREEN_MAP_SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("Set SCREEN_MAP_SNAPSHOT_DIR to render screen-map screenshots.")
        }
        let output = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return XCTFail("No window scene to render into")
        }
        let only = ProcessInfo.processInfo.environment["SCREEN_MAP_ONLY"]
            .flatMap { $0.isEmpty ? nil : Set($0.split(separator: ",").map(String.init)) }

        var failures: [String] = []
        for entry in Self.catalog where only?.contains(entry.id) ?? true {
            let state = Self.makeAppState()
            Self.seedPhotos(state.photos)
            let image = await render(entry, state: state, in: scene)
            guard let data = image.pngData() else {
                failures.append(entry.id)
                continue
            }
            try data.write(to: output.appendingPathComponent("\(entry.id).png"))
        }
        LocalPhotoStore.removeAll()
        XCTAssertTrue(failures.isEmpty, "Couldn't encode: \(failures)")
    }

    private func render(_ entry: Entry, state: AppState, in scene: UIWindowScene) async -> UIImage {
        let content = entry.view(state)
        let root: AnyView
        switch entry.presentation {
        case .screen:
            root = content
        case .pushed:
            root = AnyView(NavigationStack { content })
        case .sheet:
            root = AnyView(
                Theme.background.ignoresSafeArea()
                    .sheet(isPresented: .constant(true)) { content.environment(state) }
            )
        }
        let host = UIHostingController(rootView: AnyView(
            root
                .environment(state)
                .textStyle(DesignTokens.TextStyles.body)
                .tint(Theme.foreground)
                .preferredColorScheme(.light)
        ))
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = host
        window.makeKeyAndVisible()
        try? await Task.sleep(for: .seconds(entry.settle))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        host.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
        try? await Task.sleep(for: .seconds(0.3))
        return image
    }
}
