//
//  PhotoDetailView.swift
//  the-human-internet
//

import SwiftUI

struct PhotoDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    /// The photo on screen. Seeded with the one that was tapped, then moved
    /// by swiping — the buttons and the toolbar always act on this one.
    @State private var currentPhotoID: UUID

    @State private var showShareSheet = false
    @State private var showPreviewSheet = false
    /// Captured when "Continue" is tapped in `PreviewAsSheetView`, then acted
    /// on once that sheet has actually finished dismissing — presenting a
    /// new sheet/cover in the same beat as dismissing this one is unreliable.
    @State private var pendingPreviewAudience: PreviewAudience?
    @State private var showAppPreview = false
    @State private var showWebPreview = false

    /// The open photo is zoomed in, and everything else on screen has faded
    /// out to let it take the whole screen.
    @State private var isZoomed = false

    @State private var showDeleteConfirmation = false
    @State private var isDeleting = false
    @State private var deleteError: String?

    /// Edit mode, as Photos' editor: set while the open photo is being
    /// edited. The pager, Preview, Share and delete step aside for the
    /// preview and the edit controls; back becomes cancel, delete becomes
    /// save, and Edit becomes undo. Behind the `edit_mode` flag.
    @State private var editSession: PhotoEditSession?
    @State private var showDiscardConfirmation = false
    @State private var editSaveError: String?
    /// Press and hold the photo while editing to see it unedited.
    @State private var isShowingUnedited = false

    private var isEditing: Bool { editSession != nil }

    init(photo: VerifiedPhoto) {
        _currentPhotoID = State(initialValue: photo.id)
    }

    /// The same list, in the same order, as the Profile grid — so swiping
    /// left walks the grid forwards, newest to oldest.
    private var photos: [VerifiedPhoto] { appState.photos }

    private var currentPhoto: VerifiedPhoto? {
        photos.first { $0.id == currentPhotoID }
    }

    var body: some View {
        let currentIndex = photos.firstIndex { $0.id == currentPhotoID }
        ZStack {
            Theme.background.ignoresSafeArea()
            // The photo tracks the finger, like the grid does when it
            // scrolls — that's the user moving it, not an animation, so it
            // sits outside the opacity-only motion rule. Zooming is the
            // same: a pinch or a double-tap on the open photo.
            //
            // The pager runs full screen, under the nav bar and the buttons,
            // so a zoomed photo can take over all of it. Each page lays its
            // photo out clear of both itself, from the insets read here — by
            // a reader that keeps to the safe area, since one that ignores
            // it reads them all as zero.
            GeometryReader { proxy in
                // Kept underneath while editing, rather than torn down, so
                // the pager is exactly where it was when editing ends.
                TabView(selection: $currentPhotoID) {
                    ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                        page(
                            for: photo,
                            isLoaded: currentIndex.map { Self.isWithinPreloadWindow(index, of: $0) } ?? false,
                            isOpen: photo.id == currentPhotoID,
                            clearOf: proxy.safeAreaInsets
                        )
                        .tag(photo.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
                .opacity(isEditing ? 0 : 1)
                .allowsHitTesting(!isEditing)
            }
            .overlay {
                if let editSession {
                    editCanvas(editSession)
                        .transition(.opacity)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // No big CTA while editing: the space under the photo is the
                // edit area.
                ZStack {
                    if let editSession {
                        PhotoEditControls(session: editSession)
                            .padding(.bottom, DesignTokens.Space.s6)
                            .transition(.opacity)
                    } else {
                        HStack(spacing: DesignTokens.Space.s3) {
                            SecondaryButton(title: "Preview") { showPreviewSheet = true }
                            PrimaryButton(title: "Share") { showShareSheet = true }
                        }
                        .disabled(currentPhoto == nil)
                        .padding(.horizontal, DesignTokens.Space.s6)
                        .padding(.bottom, DesignTokens.Space.s6)
                        .fadesWhilePhotoZoomed(isZoomed)
                        .transition(.opacity)
                    }
                }
            }
        }
        .animation(.brandBase, value: isEditing)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // Like Photos' one-up view: no tab bar for a zoomed photo to stop at.
        .toolbar(.hidden, for: .tabBar)
        // Nothing to draw over the photo once it zooms up under the bar.
        .toolbarBackground(.hidden, for: .navigationBar)
        // Hiding it also stops the swipe back, which while editing would
        // leave without asking about unsaved changes.
        .navigationBarBackButtonHidden(isZoomed || isEditing)
        .toolbar {
            if let editSession {
                editToolbar(editSession)
            } else {
                // Edit sits where undo will, delete where save will.
                if let currentPhoto, PhotoEditSession.canEdit(currentPhoto, appState: appState) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            editSession = PhotoEditSession(photo: currentPhoto)
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .foregroundStyle(Theme.foreground)
                        }
                        .accessibilityLabel("Edit photo")
                        .disabled(isDeleting)
                        .fadesWhilePhotoZoomed(isZoomed)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showDeleteConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(Theme.foreground)
                    }
                    .accessibilityLabel("Delete photo")
                    .disabled(isDeleting || currentPhoto == nil)
                    .fadesWhilePhotoZoomed(isZoomed)
                }
            }
        }
        .confirmationDialog(
            "Discard your changes?",
            isPresented: $showDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard changes", role: .destructive) { editSession = nil }
            Button("Keep editing", role: .cancel) {}
        }
        .alert(
            "Couldn't save your edits",
            isPresented: Binding(get: { editSaveError != nil }, set: { if !$0 { editSaveError = nil } })
        ) {
            Button("OK") { editSaveError = nil }
        } message: {
            Text(editSaveError ?? "Please try again.")
        }
        .confirmationDialog(
            "Delete this photo?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let currentPhoto { deletePhoto(currentPhoto) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes the photo and its verification link. It'll stay in your device's photo library.")
        }
        .alert(
            "Couldn't delete photo",
            isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
        ) {
            Button("OK") { deleteError = nil }
        } message: {
            Text(deleteError ?? "Please try again.")
        }
        .sheet(isPresented: $showShareSheet) {
            if let currentPhoto {
                ShareSheetView(photo: currentPhoto)
            }
        }
        .sheet(isPresented: $showPreviewSheet, onDismiss: {
            switch pendingPreviewAudience {
            case .fellowHuman:
                showAppPreview = true
            case .unknownLurker:
                showWebPreview = true
            case nil:
                break
            }
            pendingPreviewAudience = nil
        }) {
            PreviewAsSheetView { audience in
                pendingPreviewAudience = audience
                showPreviewSheet = false
            }
        }
        // The exact same view a `thehumaninternet://photo/{id}` link opens —
        // what any other signed-in app user would see.
        .fullScreenCover(isPresented: $showAppPreview) {
            PhotoVerificationView(photoID: currentPhotoID)
        }
        // The real, live public page — the website's own server-side privacy
        // check (Public vs. Humans Only) applies exactly as it would for any
        // other signed-out visitor.
        .sheet(isPresented: $showWebPreview) {
            if let currentPhoto {
                WebPreviewView(url: currentPhoto.verificationURL)
            }
        }
    }

    // MARK: Edit mode

    /// Back (really cancel), then undo and save where Edit and delete were.
    @ToolbarContentBuilder
    private func editToolbar(_ session: PhotoEditSession) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                cancelEditing(session)
            } label: {
                Image(systemName: "chevron.left")
                    .foregroundStyle(Theme.foreground)
            }
            .accessibilityLabel("Cancel editing")
            .disabled(session.isSaving)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                session.undo()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .foregroundStyle(session.canUndo ? Theme.foreground : Theme.mutedForeground)
            }
            .accessibilityLabel("Undo")
            .disabled(!session.canUndo || session.isSaving)
        }
        ToolbarItem(placement: .topBarTrailing) {
            if session.isSaving {
                ProgressView()
                    .tint(Theme.foreground)
                    .accessibilityLabel("Saving")
            } else {
                Button {
                    saveEdits(session)
                } label: {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Theme.foreground)
                }
                .accessibilityLabel("Save edits")
                .disabled(!session.isReady && session.hasChanges)
            }
        }
    }

    /// The photo being edited: the live preview once its capture has loaded,
    /// with the mark drawn where the signer will burn it in, and until then
    /// the photo as it is. Press and hold to see it unedited.
    private func editCanvas(_ session: PhotoEditSession) -> some View {
        let rendered = isShowingUnedited ? (session.unedited ?? session.preview) : session.preview
        return Group {
            if let rendered {
                LoadedPhoto(image: rendered.image, isProvisional: true, markColor: rendered.markColor)
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
                    .onLongPressGesture(minimumDuration: 0, perform: {}, onPressingChanged: { isShowingUnedited = $0 })
                    .accessibilityLabel("Photo")
                    .accessibilityHint("Touch and hold to compare with the unedited photo.")
            } else {
                RemotePhotoImage(photo: session.photo, contentMode: .fit, usesLocalCopy: true)
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
            }
        }
        .padding(.horizontal, DesignTokens.Space.s6)
        .padding(.vertical, DesignTokens.Space.s3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.background)
        .task { await session.load() }
    }

    private func cancelEditing(_ session: PhotoEditSession) {
        if session.hasChanges {
            showDiscardConfirmation = true
        } else {
            editSession = nil
        }
    }

    /// Nothing changed: just leave. Otherwise the signer makes the edit, and
    /// edit mode ends once it's published; on failure it stays, edits intact.
    private func saveEdits(_ session: PhotoEditSession) {
        guard session.hasChanges else {
            editSession = nil
            return
        }
        Task {
            do {
                _ = try await session.save(appState: appState)
                if editSession === session { editSession = nil }
            } catch {
                editSaveError = "Please try again."
                Log.photos.error("Saving an edit to \(session.photo.id, privacy: .public) failed: \(error, privacy: .public)")
            }
        }
    }

    // MARK: Pager

    /// Only pages inside the preload window get a `RemotePhotoImage`; the
    /// rest are empty until a swipe brings them close. That bounds memory at
    /// three decodes however far someone swipes, rather than relying on how
    /// many pages the `TabView` happens to keep alive. Only the open page,
    /// the zoomable one, is decoded at full resolution (~50MB for a 12MP
    /// capture); its neighbours are screen-sized, so they're cheap to slide
    /// on screen mid-swipe — see `RemotePhotoImage.Resolution`.
    ///
    /// The page runs under the nav bar and the buttons; `chrome` is how far
    /// they reach in, so the photo rests where it would if it didn't.
    @ViewBuilder
    private func page(for photo: VerifiedPhoto, isLoaded: Bool, isOpen: Bool, clearOf chrome: EdgeInsets) -> some View {
        Group {
            if isLoaded {
                // No separate brand-mark overlay: the photo carries its own,
                // burned in — or, until it does, `RemotePhotoImage` draws a
                // provisional one in the same place.
                RemotePhotoImage(
                    photo: photo,
                    contentMode: .fit,
                    isProvisional: appState.provisionalPhotoIDs.contains(photo.id),
                    provisionalMarks: appState.provisionalMarks,
                    isZoomable: isOpen,
                    usesLocalCopy: true
                )
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
            } else {
                Color.clear
            }
        }
        .padding(EdgeInsets(
            top: chrome.top + DesignTokens.Space.s3,
            leading: chrome.leading + DesignTokens.Space.s6,
            bottom: chrome.bottom + DesignTokens.Space.s3,
            trailing: chrome.trailing + DesignTokens.Space.s6
        ))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .photoZoomLayer(isZoomed: $isZoomed, cornerRadius: DesignTokens.Radius.lg)
        .ignoresSafeArea()
    }

    /// The open photo and one either side, so a swipe lands on a photo that
    /// has already loaded.
    static func isWithinPreloadWindow(_ index: Int, of currentIndex: Int) -> Bool {
        abs(index - currentIndex) <= 1
    }

    /// Where the pager lands after `photoID` is deleted: the photo a swipe
    /// left would have reached, or the one before it if that was the last.
    /// `nil` when nothing else is left.
    static func photoToShow(afterDeleting photoID: UUID, from photos: [VerifiedPhoto]) -> VerifiedPhoto? {
        guard let index = photos.firstIndex(where: { $0.id == photoID }) else { return nil }
        if photos.indices.contains(index + 1) { return photos[index + 1] }
        return index > 0 ? photos[index - 1] : nil
    }

    private func deletePhoto(_ photo: VerifiedPhoto) {
        isDeleting = true
        Task {
            defer { isDeleting = false }
            do {
                try await PhotoRepository.delete(photo: photo)
                PhotoUploadQueue.cancelPendingUpload(photoID: photo.id, appState: appState)
                // Stays in the pager on a neighbouring photo, the way Photos
                // does, instead of dropping back to the grid. Moves before
                // the removal so the selection never names a missing page,
                // and only if this photo is still the one on screen — someone
                // who swiped away while the delete was in flight keeps their
                // place.
                let next = Self.photoToShow(afterDeleting: photo.id, from: photos)
                if currentPhotoID == photo.id, let next {
                    currentPhotoID = next.id
                }
                appState.photos.removeAll { $0.id == photo.id }
                if next == nil { dismiss() }
            } catch {
                deleteError = "Please try again."
                Log.photos.error("Delete failed for \(photo.id, privacy: .public): \(error, privacy: .public)")
            }
        }
    }
}

#Preview {
    let appState = AppState()
    appState.photos = (1...3).map { n in
        VerifiedPhoto(id: UUID(), userID: UUID(), storagePath: "preview/example-\(n).jpg", capturedAt: .now, verificationDeepLink: "thehumaninternet://photo/preview", shortCode: "preview\(n)")
    }
    return NavigationStack {
        PhotoDetailView(photo: appState.photos[0])
    }
    .environment(appState)
}
