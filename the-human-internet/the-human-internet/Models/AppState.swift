//
//  AppState.swift
//  the-human-internet
//

import SwiftUI
import Observation
import Supabase

@Observable
final class AppState {
    var isOnboarded = false

    /// Assigned from every path that can change who is signed in or what
    /// they're called — `hydrate`, `handleSessionInvalidated`, the onboarding
    /// profile step, and the Settings username sheet — which is why the
    /// New Relic association hangs off `didSet` here rather than being
    /// repeated at all four call sites. Four copies of that call is exactly
    /// the shape that let the old duplicated sign-in logic drift apart.
    ///
    /// `Analytics.setUser` no-ops when the username hasn't actually changed,
    /// so the frequent whole-row writes (`refreshVerificationStatus`) cost
    /// nothing.
    var user = HumanUser() {
        didSet { Analytics.setUser(username: user.username) }
    }

    var photos: [VerifiedPhoto] = []

    /// Never sourced from `user`/`HumanUser` — see
    /// `UserProfileRepository.fetchIsAdmin` for why admin status is kept out
    /// of the model that round-trips through `upsert`.
    var isAdmin = false {
        didSet { syncTypography() }
    }

    /// Remote feature flags, keyed by `FeatureFlagKey`. Populated on every
    /// hydrate so a flag changed by an admin takes effect for other users on
    /// their next launch/sign-in without an app update.
    ///
    /// An audience rather than a bool, so a flag can be switched on for admin
    /// accounts only — see `FeatureFlagAudience`. A key absent here means the
    /// server had nothing this build could use for it, and
    /// `FeatureFlagKey.fallbackAudience(for:)` decides what that means.
    var featureFlags: [String: FeatureFlagAudience] = [:] {
        didSet { syncTypography() }
    }

    /// The audience a flag currently carries — the *unresolved* server value,
    /// which is what the developer menu's picker shows and edits. Use the
    /// `is…Enabled` properties below to ask whether a flag is on for the
    /// person actually using the app.
    func audience(for key: String) -> FeatureFlagAudience {
        featureFlags[key] ?? FeatureFlagKey.fallbackAudience(for: key)
    }

    /// Writes a flag's audience from the developer menu. Optimistic,
    /// revert-on-failure — same pattern as `OnboardingFlowView.advance(to:)`.
    /// `FeatureFlagRepository` is restricted to admins by RLS, so a failure
    /// here most likely means `isAdmin` is stale.
    ///
    /// Reverting assigns the previous `FeatureFlagAudience?` back, so a flag
    /// that was never in the dictionary returns to being absent rather than
    /// getting pinned to whatever fallback the UI happened to display.
    func setAudience(_ audience: FeatureFlagAudience, for key: String) async throws {
        let previous = featureFlags[key]
        featureFlags[key] = audience
        do {
            try await FeatureFlagRepository.setAudience(key: key, audience: audience)
        } catch {
            featureFlags[key] = previous
            throw error
        }
    }

    /// Resolves a flag against this user. `.admin` reads `isAdmin`, which
    /// `hydrate` fetches *before* the flags, so the two are never out of step.
    private func isEnabled(_ key: String) -> Bool {
        audience(for: key).includes(isAdmin: isAdmin)
    }

    /// Whether onboarding shows the Stripe Identity step at all. Off ⇒
    /// `OnboardingFlowView` skips it and leaves the user `unverified`,
    /// identically to their tapping Skip — see
    /// `OnboardingFlowView.skipVerification()`.
    var isIdentityVerificationInOnboardingEnabled: Bool {
        isEnabled(FeatureFlagKey.identityVerificationOnboarding)
    }

    /// Whether Profile settings offers identity verification: the Verify
    /// identity button, the line about what verifying unlocks, and — for an
    /// `unverified` user — the Identity verification row itself. See
    /// `ProfileSettingsView`.
    var isIdentityVerificationInSettingsEnabled: Bool {
        isEnabled(FeatureFlagKey.identityVerificationSettings)
    }

    /// Whether this user's verification sessions run against Stripe's test
    /// environment instead of live.
    ///
    /// Admin-gated twice over, deliberately. A sandbox verification proves
    /// nothing about a real person, so it must never be what a real user
    /// gets: the developer tools' switch only ever writes `.admin` or `.off`
    /// (`DeveloperToolsView`), and the `isAdmin` conjunct here means a value
    /// written around that UI — direct SQL, some future build — still can't
    /// reach a non-admin. Neither is load-bearing on its own: the check that
    /// binds is the identical one `stripe-identity-session` makes server-side
    /// before it picks a Stripe key. This property only decides what the app
    /// *shows*.
    var isStripeIdentityTestModeEnabled: Bool {
        isAdmin && isEnabled(FeatureFlagKey.stripeIdentityTestMode)
    }

    /// Whether photo detail offers Edit. See `PhotoEditSession.canEdit` for
    /// which photos it's offered on.
    var isEditModeEnabled: Bool {
        isEnabled(FeatureFlagKey.editMode)
    }

    /// The developer tools' "Skip C2PA verification" switch, as stored on
    /// *this device* — unlike the feature flags above it's never written to
    /// the server, so one admin testing with it can't change what another
    /// admin's uploads carry. Read `isC2PASigningSkipped`, never this, to
    /// decide whether to sign.
    var skipC2PASigningPreference = UserDefaults.standard.bool(forKey: AppState.skipC2PASigningDefaultsKey) {
        didSet { UserDefaults.standard.set(skipC2PASigningPreference, forKey: Self.skipC2PASigningDefaultsKey) }
    }
    private static let skipC2PASigningDefaultsKey = "devTools.skipC2PASigning"

    /// Whether `PhotoUploadQueue` uploads photos watermarked but unsigned,
    /// with no C2PA manifest. The `isAdmin` conjunct is what keeps the
    /// preference from outliving the admin who set it: it's per-device, so a
    /// non-admin signing in on the same phone would otherwise inherit it and
    /// publish photos that make no provenance claim at all.
    var isC2PASigningSkipped: Bool {
        isAdmin && skipC2PASigningPreference
    }

    /// The reward for being verified: deciding what else goes on your public
    /// verification page beyond the photo — your verified name, your social
    /// handles. Profile settings shows the name and edits the handles, Photo
    /// settings chooses what's published; both ask this, so they can't
    /// disagree about who gets them.
    ///
    /// Presentation only. `get_verification_photo()` re-checks
    /// `verification_status` before it hands any of these fields to the
    /// website, so this can't be what decides whether an unverified account
    /// publishes a name.
    var canCustomizeVerificationPage: Bool {
        user.verificationStatus == .verified
    }

    /// The user's **Photo Fingerprint** setting (Settings → Photo settings →
    /// Visible fingerprint): whether new captures get the brand mark burned into their
    /// pixels. On by default, matching the column default. Off ⇒
    /// `PhotoUploadQueue` signs the raw capture as-is — still a full C2PA
    /// `digitalCapture` claim, just with no visible pointer to it.
    ///
    /// Per account (`users.watermark_enabled`), not per device. Read at
    /// processing time like the other switches, so a pending upload follows
    /// whatever this says when it's actually processed.
    var isWatermarkEnabled = true

    /// Writes `isWatermarkEnabled` back. Optimistic, revert-on-failure —
    /// same pattern as `setAudience(_:for:)`.
    func setWatermarkEnabled(_ enabled: Bool) async throws {
        guard let userID = user.id else { return }
        let previous = isWatermarkEnabled
        isWatermarkEnabled = enabled
        do {
            try await UserProfileRepository.setWatermarkEnabled(enabled, userID: userID)
        } catch {
            isWatermarkEnabled = previous
            throw error
        }
    }

    /// Whether this is the shared demo account (`thehumaninternet://demo` —
    /// see `DemoAccount`). Read from `users.is_demo`, which only the service
    /// role can write; like `isAdmin`, never sourced from `HumanUser`.
    ///
    /// Decides one thing on device: every photo gets "DEMO" burned in along
    /// with the fingerprint (`PhotoUploadQueue`), and drawn over it until
    /// then (`provisionalMarks`). What the verification pages say comes from
    /// the server, not from this.
    var isDemoAccount = false

    /// While the demo link is resetting and signing into the demo account.
    /// `RootView` shows its spinner in place of everything, which also
    /// rebuilds onboarding from scratch once it's done.
    var isEnteringDemoAccount = false

    /// Up while Face ID still has to pass for this session: `RootView`
    /// shows `FaceIDGateView` in place of everything. Set on a cold launch
    /// into a stored session, and when the check after Sign in with Apple
    /// doesn't pass (`checkFaceIDAfterSignIn`).
    var faceIDGate: FaceIDGate?

    /// While the Face ID prompt after Sign in with Apple is up, over the
    /// screen sign-in led to. The camera waits for it before asking for
    /// access: two system prompts at once can cancel the Face ID one.
    var isCheckingFaceIDAfterSignIn = false

    /// What a provisional photo has drawn over it until its own marks are
    /// burned in: the fingerprint unless Photo Fingerprint is off, and
    /// "DEMO" on the demo account whatever that switch says.
    var provisionalMarks: ProvisionalWatermark.Marks {
        var marks: ProvisionalWatermark.Marks = []
        if isWatermarkEnabled { marks.insert(.fingerprint) }
        if isDemoAccount { marks.insert(.demo) }
        return marks
    }

    /// Whether text is set in PP Neue Montreal rather than Inter Display.
    /// See `FeatureFlagKey.neueFont` — the storage policy on the font files
    /// resolves the same flag, so this can't fetch them when it says no.
    var isNeueFontEnabled: Bool {
        isEnabled(FeatureFlagKey.neueFont)
    }

    /// Hung off `didSet` on both inputs, for the same reason the New Relic
    /// call hangs off `user`: every path that changes them (hydrate, the dev
    /// menu, sign-out) restyles the app without having to remember to.
    private func syncTypography() {
        Typography.shared.setNeueMontrealEnabled(isNeueFontEnabled)
    }

    /// IDs of photos in `photos` that are still being signed and/or
    /// uploaded to Supabase (optimistically inserted, not yet confirmed) or
    /// have failed and are waiting on a retry. Driven by `PhotoUploadQueue`;
    /// views read these to show a spinner/retry badge without blocking
    /// capture on signing or the network.
    var processingPhotoIDs: Set<UUID> = []
    var failedPhotoIDs: Set<UUID> = []

    /// Photos whose only copy is still the raw capture — nothing has burned
    /// the brand mark in yet. `RemotePhotoImage` draws a matching mark over
    /// these (`ProvisionalWatermark`) so every photo looks watermarked from
    /// the moment it's taken, and swaps to the real watermarked bytes the
    /// instant `PhotoUploadQueue` has them. A strict subset of
    /// `processingPhotoIDs ∪ failedPhotoIDs`.
    var provisionalPhotoIDs: Set<UUID> = []

    /// Collapses the two ID sets above into the single state a photo tile
    /// renders, so views receive a value instead of reaching into `AppState`
    /// and re-deriving the same precedence themselves.
    func uploadState(for photoID: UUID) -> PhotoUploadState {
        if processingPhotoIDs.contains(photoID) { return .processing }
        if failedPhotoIDs.contains(photoID) { return .failed }
        return .idle
    }

    /// Set from a `thehumaninternet://photo/{id}` link. Drives a root-level
    /// fullScreenCover so it can present over whatever's currently on screen —
    /// dismissing it clears this, so the link has to be tapped again to reopen it.
    var deepLinkedPhoto: DeepLinkedPhoto?

    /// Clears local state after Supabase signs out, so RootView's isOnboarded
    /// check naturally falls back to OnboardingFlowView's Welcome screen.
    ///
    /// Prunes this user's un-uploaded photos from disk first — before the
    /// network call, so the local cleanup still happens even if signing out
    /// of Supabase fails — so the next person on a shared device can't
    /// recover them.
    ///
    /// Except from the Face ID gate (`keepingPendingUploads`), where logging
    /// out is how someone who can't pass Face ID right now gets back to
    /// Welcome — most likely the owner without Face ID to hand, so their
    /// captures wait on disk for them like after an involuntary sign-out.
    func signOut(keepingPendingUploads: Bool = false) async throws {
        if !keepingPendingUploads, let userID = user.id {
            await PhotoUploadQueue.pruneOnSignOut(userID: userID)
        }
        try await supabase.auth.signOut()
        handleSessionInvalidated()
    }

    /// Called when a previously-restored session goes invalid on its own —
    /// revoked from another device, or a background token refresh failing —
    /// rather than through an explicit user-initiated `signOut()`. Resets
    /// the same local state `signOut()` does so RootView's `isOnboarded`
    /// check falls back to the Welcome screen, but deliberately does
    /// *not* call `PhotoUploadQueue.pruneOnSignOut`: this is still the same
    /// person on the same device, just needing to re-authenticate, and the
    /// pending-upload manifest already knows how to resume once they do.
    ///
    /// Decoded grid thumbnails *are* dropped, though — those are the previous
    /// user's photo contents sitting in memory, and leaving them for whoever
    /// signs in next would undo what `pruneOnSignOut` does for disk.
    func handleSessionInvalidated() {
        PhotoThumbnailCache.removeAll()
        isOnboarded = false
        user = HumanUser()
        photos = []
        processingPhotoIDs = []
        failedPhotoIDs = []
        provisionalPhotoIDs = []
        deepLinkedPhoto = nil
        isAdmin = false
        isDemoAccount = false
        featureFlags = [:]
        isWatermarkEnabled = true
        faceIDGate = nil
        isCheckingFaceIDAfterSignIn = false
    }

    /// The Face ID check after Sign in with Apple. No screen of its own:
    /// the system prompt appears over wherever sign-in led — the profile
    /// step, or the app for a returning user — so passing it shows nothing
    /// at all. Only when it doesn't pass does the gate go up, saying why.
    ///
    /// The demo account never gets here: it doesn't sign in with Apple.
    @MainActor
    func checkFaceIDAfterSignIn(_ moment: FaceIDGate.Moment) async {
        defer { isCheckingFaceIDAfterSignIn = false }
        let outcome = await FaceIDCheck.run()
        guard outcome != .passed else { return }
        Log.auth.info("Face ID after sign-in didn't pass: \(String(describing: outcome), privacy: .public)")
        faceIDGate = FaceIDGate(moment: moment, outcome: outcome)
    }

    /// The demo link: resets the demo account server-side (everything but
    /// its photos) and signs into it, skipping Sign in with Apple, then
    /// hydrates it like any sign-in. The reset puts it back at the profile
    /// step, so it goes through onboarding with the username prefilled.
    ///
    /// Opening it while signed in as someone else switches accounts the way
    /// an involuntary sign-out does (`handleSessionInvalidated`): their
    /// pending uploads stay on disk for when they sign back in, rather than
    /// being pruned as an explicit Log Out would. Reopening it as the demo
    /// account skips that, so uploads already in flight carry on.
    ///
    /// Nothing about the signed-in account changes until `demo-session` has
    /// answered, so a failure leaves whoever was signed in still signed in,
    /// with their state intact (back at the start of the screen they were
    /// on, since `RootView` swapped it for a spinner meanwhile).
    func enterDemoAccount() async throws {
        isEnteringDemoAccount = true
        defer { isEnteringDemoAccount = false }

        let tokens = try await DemoAccount.startSession()
        // Replaces the stored session outright. Not a sign-out first: that
        // emits `.signedOut`, which `RootView` would handle by clearing
        // state — possibly after this has hydrated the demo account.
        let session = try await supabase.auth.setSession(
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken
        )
        let userID = session.user.id
        if user.id != userID {
            handleSessionInvalidated()
        } else {
            deepLinkedPhoto = nil
        }
        do {
            try await hydrate(userID: userID)
        } catch {
            // Signed in but unreadable: the same fallback as `RootView`'s,
            // which leaves onboarding to write the row back.
            user = HumanUser(id: userID)
            isOnboarded = false
            throw error
        }
    }

    /// Permanently deletes this account server-side — after revoking its
    /// Sign in with Apple link, using `appleAuthorizationCode` from the user
    /// re-confirming with Apple — then clears every local
    /// trace of it, exactly as `signOut()` does — pending uploads included,
    /// since there's no longer an account for them to upload to.
    ///
    /// The local sign-out is `.local` and best-effort: the identity is
    /// already gone server-side, so a global sign-out has nothing to revoke
    /// and may well fail — that mustn't strand the user on a dead session.
    func deleteAccount(appleAuthorizationCode: String) async throws {
        try await UserProfileRepository.deleteAccount(appleAuthorizationCode: appleAuthorizationCode)
        if let userID = user.id {
            await PhotoUploadQueue.pruneOnSignOut(userID: userID)
        }
        try? await supabase.auth.signOut(scope: .local)
        handleSessionInvalidated()
    }

    /// The developer menu's Restart Onboarding: sends this account back to
    /// the first screen after Sign in with Apple, as though it had just
    /// signed up. Only `onboarding_step` changes. Photos, pending uploads,
    /// the username and the icon all stay, so the profile step opens
    /// prefilled and finishing lands back on the same account with nothing
    /// missing. `verification_status` couldn't be reset even if this tried
    /// (`prevent_self_verification_escalation` reverts it), which is why
    /// `OnboardingFlowView` re-reads it on the way out.
    ///
    /// Persisted rather than local-only, so a force-quit midway resumes at
    /// the right screen exactly as a real onboarding would. Optimistic,
    /// revert-on-failure, like `setAudience(_:for:)`.
    func restartOnboarding() async throws {
        let previousStep = user.onboardingStep
        user.onboardingStep = .profile
        do {
            try await UserProfileRepository.upsert(user)
        } catch {
            user.onboardingStep = previousStep
            throw error
        }
        isOnboarded = false
    }

    /// Pulls the current `verification_status` down onto `user`, leaving the
    /// rest of the row alone. Best-effort by design: this runs on foregrounding
    /// and on a timer, where a failed read should cost nothing and simply be
    /// retried on the next tick rather than surfacing an alert.
    ///
    /// Deliberately not a `hydrate`. That refetches photos and resumes uploads,
    /// and its `photos = fetchAll(...)` would briefly drop optimistically
    /// inserted pending captures — fine at launch, wrong on every return to
    /// the foreground.
    func refreshVerificationStatus() async {
        guard let userID = user.id else { return }
        do {
            let status = try await UserProfileRepository.fetchVerificationStatus(userID: userID)
            if status != user.verificationStatus {
                Log.onboarding.info(
                    "Verification status changed to \(status.rawValue, privacy: .public)"
                )
                user.verificationStatus = status
            }
        } catch {
            Log.onboarding.error("Refreshing verification status failed: \(error, privacy: .public)")
        }
    }

    /// The single place that turns "this identity is authenticated" into
    /// "here's their profile, their photos, and whether onboarding is done."
    /// Called from both RootView (restoring a session at cold launch) and
    /// OnboardingFlowView (right after a fresh sign-in) — previously each had
    /// its own copy of this and they drifted: only RootView's version fetched
    /// photos, and neither correctly short-circuited a returning, already-
    /// onboarded user straight past the onboarding screens.
    func hydrate(userID: UUID) async throws {
        let profile = try await UserProfileRepository.resolveOrCreate(userID: userID)
        user = profile
        isOnboarded = profile.onboardingStep == .completed
        isAdmin = try await UserProfileRepository.fetchIsAdmin(userID: userID)
        // Fail-soft for the same reason as the fingerprint below: a project
        // without the column must not cost every user their sign-in. Only
        // the demo account has anything to lose from reading `false`.
        do {
            isDemoAccount = try await UserProfileRepository.fetchIsDemo(userID: userID)
        } catch {
            isDemoAccount = false
            Log.auth.error("Reading demo account flag failed: \(error, privacy: .public)")
        }
        featureFlags = try await FeatureFlagRepository.fetchAll()
        // Fail-soft on purpose: a failed read (or a project where the column
        // doesn't exist yet) must not cost the user their sign-in. Falls
        // back to the column's own default.
        do {
            isWatermarkEnabled = try await UserProfileRepository.fetchWatermarkEnabled(userID: userID)
        } catch {
            isWatermarkEnabled = true
            Log.settings.error("Reading Photo Fingerprint setting failed: \(error, privacy: .public)")
        }
        photos = try await PhotoRepository.fetchAll(userID: userID)
        // Picks back up anything left mid-upload by a force-quit or crash —
        // safe to call on every hydrate, since PhotoUploadQueue no-ops for
        // an id it's already driving.
        await PhotoUploadQueue.resumePendingUploads(userID: userID, appState: self)
    }
}

struct DeepLinkedPhoto: Identifiable, Equatable {
    let id: UUID
}
