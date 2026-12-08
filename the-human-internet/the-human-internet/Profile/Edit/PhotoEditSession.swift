//
//  PhotoEditSession.swift
//  the-human-internet
//

import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

/// One trip into photo detail's edit mode: the adjustments being made, their
/// undo history, the live preview, and saving.
///
/// **What's previewed is what will be signed.** Saving doesn't upload these
/// pixels: it sends the numbers to `sign-photo`, whose Lambda makes the photo
/// again from its signed capture in `photo-originals` (see
/// `PhotoAdjustments`). So the preview is built the same way, from the same
/// capture: downloaded, decoded to screen size, run through
/// `PhotoAdjustments.colorMatrix` with colour management off (the Lambda
/// adjusts the encoded values in the photo's own colour space), and the mark
/// drawn over it where and in the colour the Lambda will burn it in. Until the
/// capture arrives, the editor shows the photo as it is.
///
/// Only photos with a signed capture can be edited (`canEdit`): those taken
/// with Photo Fingerprint off, on the demo account, or before server-side
/// watermarking have nothing for the signer to start from.
@MainActor @Observable
final class PhotoEditSession {
    let photo: VerifiedPhoto
    /// What the photo was last saved with: where Cancel returns to, and what
    /// "unsaved changes" are measured from.
    let saved: PhotoAdjustments
    private(set) var adjustments: PhotoAdjustments
    var selectedKind: PhotoAdjustments.Kind = .exposure

    /// Each entry is the adjustments as they were before one change — one
    /// drag of the ruler, start to finish.
    private var undoStack: [PhotoAdjustments] = []

    /// The capture at screen size, colour management off, and the colour
    /// space its values are in.
    private var original: (image: CIImage, colorSpace: CGColorSpace)?
    private(set) var preview: RenderedPreview?
    /// The capture with nothing adjusted, for press-and-hold to compare.
    private(set) var unedited: RenderedPreview?
    private(set) var loadFailed = false
    private(set) var isSaving = false

    private var renderTask: Task<Void, Never>?
    private var needsRender = false

    struct RenderedPreview {
        let image: UIImage
        let markColor: PhotoWatermarker.MarkColor
    }

    init(photo: VerifiedPhoto) {
        self.photo = photo
        saved = photo.adjustments ?? PhotoAdjustments()
        adjustments = saved
    }

    var hasChanges: Bool { adjustments != saved }
    var canUndo: Bool { !undoStack.isEmpty }
    var isReady: Bool { original != nil }

    /// Whether photo detail offers Edit on `photo`: the flag is on, the photo
    /// has a signed capture to edit from, and it isn't still uploading.
    static func canEdit(_ photo: VerifiedPhoto, appState: AppState) -> Bool {
        appState.isEditModeEnabled
            && !appState.isDemoAccount
            && photo.originalStoragePath != nil
            && appState.uploadState(for: photo.id) == .idle
    }

    // MARK: Changing

    func value(for kind: PhotoAdjustments.Kind) -> Int { adjustments[kind] }

    func setValue(_ value: Int, for kind: PhotoAdjustments.Kind) {
        guard adjustments[kind] != value else { return }
        adjustments[kind] = value
        scheduleRender()
    }

    /// The ruler started moving: what's there now is what one undo restores.
    func beginChange() {
        undoStack.append(adjustments)
    }

    /// The ruler came to rest. A touch that changed nothing leaves nothing to
    /// undo.
    func endChange() {
        if undoStack.last == adjustments { undoStack.removeLast() }
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        adjustments = previous
        scheduleRender()
    }

    // MARK: Preview

    /// Downloads and decodes the capture, then renders it. Safe to call again
    /// after a failure.
    func load() async {
        guard original == nil else { return }
        loadFailed = false
        do {
            let data = try await PhotoRepository.downloadOriginal(of: photo)
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodeForPreview(data)
            }.value
            guard let decoded else {
                loadFailed = true
                return
            }
            original = (CIImage(cgImage: decoded, options: [.colorSpace: NSNull()]), decoded.colorSpace ?? Self.sRGB)
            if let original {
                unedited = await Self.rendered(original.image, colorSpace: original.colorSpace, matrix: PhotoAdjustments().colorMatrix)
            }
            scheduleRender()
        } catch {
            guard !Task.isCancelled else { return }
            loadFailed = true
            Log.photos.error("Couldn't load the original of \(self.photo.id, privacy: .public) to edit: \(error, privacy: .public)")
        }
    }

    /// Renders the latest adjustments, one at a time: a ruler moving faster
    /// than a render skips straight to wherever it is by the time the last one
    /// finishes.
    private func scheduleRender() {
        needsRender = true
        guard renderTask == nil, original != nil else { return }
        renderTask = Task { [weak self] in
            while let self, self.needsRender, let original = self.original {
                self.needsRender = false
                let matrix = self.adjustments.colorMatrix
                if let rendered = await Self.rendered(original.image, colorSpace: original.colorSpace, matrix: matrix) {
                    self.preview = rendered
                }
            }
            self?.renderTask = nil
        }
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// No working or output colour space: the matrix runs on the values as
    /// they are, as the Lambda's does.
    nonisolated private static let context = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .cacheIntermediates: false,
    ])

    nonisolated private static func rendered(
        _ image: CIImage,
        colorSpace: CGColorSpace,
        matrix m: PhotoAdjustments.ColorMatrix
    ) async -> RenderedPreview? {
        await Task.detached(priority: .userInitiated) {
            let filter = CIFilter.colorMatrix()
            filter.inputImage = image
            filter.rVector = CIVector(x: m[0][0], y: m[0][1], z: m[0][2], w: 0)
            filter.gVector = CIVector(x: m[1][0], y: m[1][1], z: m[1][2], w: 0)
            filter.bVector = CIVector(x: m[2][0], y: m[2][1], z: m[2][2], w: 0)
            filter.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            filter.biasVector = CIVector(x: m[0][3], y: m[1][3], z: m[2][3], w: 0)
            guard let output = filter.outputImage,
                  // 8-bit output clamps, as the Lambda does once at the end.
                  let cgImage = context.createCGImage(output, from: image.extent, format: .RGBA8, colorSpace: colorSpace)
            else { return nil }
            let uiImage = UIImage(cgImage: cgImage)
            return RenderedPreview(image: uiImage, markColor: markColor(for: uiImage))
        }.value
    }

    /// The colour the Lambda will draw the mark in on these pixels — it
    /// decides after adjusting, so an edit can turn the mark from white to
    /// black.
    nonisolated private static func markColor(for image: UIImage) -> PhotoWatermarker.MarkColor {
        guard let mark = UIImage(named: PhotoWatermarker.markAssetName), mark.size.width > 0 else { return .white }
        let rect = PhotoWatermarker.markRect(in: image.size, markAspectRatio: mark.size.height / mark.size.width)
        return PhotoWatermarker.markColor(for: image, in: rect)
    }

    /// Upright (EXIF orientation applied, as the Lambda applies it) and no
    /// bigger than a screen needs.
    nonisolated private static func decodeForPreview(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: RemotePhotoImage.screenMaxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: Saving

    /// Has the server make and sign the edit, publishes it in place of the
    /// photo, and keeps the bytes as this device's copy. Returns the photo as
    /// it now is; `appState.photos` is updated too.
    func save(appState: AppState) async throws -> VerifiedPhoto {
        isSaving = true
        defer { isSaving = false }
        let adjustments = adjustments
        let signed = try await RemotePhotoSigner.signEdit(photoID: photo.id, adjustments: adjustments)
        let edited = try await PhotoRepository.saveEdit(of: photo, imageData: signed, adjustments: adjustments)
        LocalPhotoStore.replaceAll(with: signed, photoID: edited.id, userID: edited.userID, version: edited.editVersion)
        if let index = appState.photos.firstIndex(where: { $0.id == edited.id }) {
            appState.photos[index] = edited
        }
        return edited
    }
}
