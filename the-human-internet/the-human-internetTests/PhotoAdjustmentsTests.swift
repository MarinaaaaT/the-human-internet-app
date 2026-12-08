//
//  PhotoAdjustmentsTests.swift
//  the-human-internetTests
//

import Foundation
import Testing

@testable import the_human_internet

/// The editor previews an edit on device, but the signer makes it: the
/// signing Lambda applies the same adjustments to the photo's capture. These
/// pin the app's half of that shared definition, and the shapes the edit
/// travels in.
struct PhotoAdjustmentsTests {
    private let sample = PhotoAdjustments(exposure: 50, brightness: -20, contrast: 30, saturation: -40, warmth: 25, tint: -10)

    /// The same vector as `a_shared_vector_matches_the_app` in the Lambda's
    /// `adjustments.rs`. If this fails, the preview no longer shows what gets
    /// signed.
    @Test func aSharedVectorMatchesTheLambda() {
        let m = sample.colorMatrix
        #expect(PhotoAdjustments.apply(m, to: [200, 100, 50]) == [250, 145, 91])
        #expect(PhotoAdjustments.apply(m, to: [10, 20, 30]) == [0, 1, 10])
        #expect(PhotoAdjustments.apply(m, to: [255, 255, 255]) == [255, 255, 255])
    }

    @Test func noAdjustmentsChangeNothing() {
        let none = PhotoAdjustments()
        #expect(none.isIdentity)
        #expect(PhotoAdjustments.apply(none.colorMatrix, to: [200, 100, 50]) == [200, 100, 50])
    }

    @Test func valuesStayOnTheRuler() {
        var adjustments = PhotoAdjustments()
        adjustments[.contrast] = 250
        adjustments[.tint] = -250
        #expect(adjustments.contrast == 100)
        #expect(adjustments.tint == -100)
    }

    /// Only what changed is stored and sent — the shape the
    /// `photos_adjustments_check` constraint and `sign-photo` accept.
    @Test func encodesOnlyWhatChanged() throws {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PhotoAdjustments(contrast: 12, tint: -3))) as? [String: Int]
        #expect(json == ["contrast": 12, "tint": -3])
    }

    /// `photos` rows are decoded during sign-in, so nothing in this column
    /// may throw: unknown keys are skipped, out-of-range values clamped.
    @Test func decodesLeniently() throws {
        let decoded = try JSONDecoder().decode(
            PhotoAdjustments.self,
            from: Data(#"{"contrast": 12, "sharpness": 4, "tint": 400, "warmth": "hot"}"#.utf8)
        )
        #expect(decoded == PhotoAdjustments(contrast: 12, tint: 100))
    }

    @Test func aPhotoRowWithBadAdjustmentsStillDecodes() throws {
        let row = #"""
        {"id": "0b4c6f4e-2f53-4a8e-9a1c-7d1e2f3a4b5c", "user_id": "1b4c6f4e-2f53-4a8e-9a1c-7d1e2f3a4b5c",
         "storage_path": "a/b.jpg", "captured_at": "2026-12-08T10:00:00Z",
         "verification_deep_link": "thehumaninternet://photo/x", "short_code": "abcdefgh",
         "adjustments": "not an object"}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let photo = try decoder.decode(VerifiedPhoto.self, from: Data(row.utf8))
        #expect(photo.adjustments == nil)

        let edited = row.replacingOccurrences(of: #""not an object""#, with: #"{"exposure": -7}"#)
        #expect(try decoder.decode(VerifiedPhoto.self, from: Data(edited.utf8)).adjustments == PhotoAdjustments(exposure: -7))
    }

    /// A photo that was never edited is upserted exactly as before: no
    /// `adjustments` key, so a project without the column is unaffected.
    @Test func anUneditedPhotoSendsNoAdjustmentsKey() throws {
        let photo = VerifiedPhoto(id: UUID(), userID: UUID(), capturedAt: .now, shortCode: "abcdefgh")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(photo)) as? [String: Any]
        #expect(json?["adjustments"] == nil)
    }

    /// `_shared/editRequest.ts` refuses anything but these two keys and a
    /// lowercase UUID.
    @Test func theEditRequestIsWhatSignPhotoParses() throws {
        let photoID = UUID()
        let body = try RemotePhotoSigner.editRequestBody(photoID: photoID, adjustments: PhotoAdjustments(warmth: 8))
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect(Set(json.map { Array($0.keys) } ?? []) == ["photo_id", "adjustments"])
        #expect(json?["photo_id"] as? String == photoID.uuidString.lowercased())
        #expect(json?["adjustments"] as? [String: Int] == ["warmth": 8])
    }

    /// Each save is a new object in the owner's folder, and only this
    /// photo's id and a number can be read back out of a path.
    @Test func editedPathsCarryAVersion() {
        let userID = UUID()
        let photoID = UUID()
        let path = VerifiedPhoto.editedStoragePath(userID: userID, photoID: photoID, version: 1765190000123)
        #expect(path == "\(userID.uuidString.lowercased())/\(photoID.uuidString.lowercased())-e1765190000123.jpg")
        #expect(VerifiedPhoto.editVersion(storagePath: path, photoID: photoID) == 1765190000123)

        #expect(VerifiedPhoto.editVersion(storagePath: VerifiedPhoto.storagePath(userID: userID, photoID: photoID), photoID: photoID) == nil)
        #expect(VerifiedPhoto.editVersion(storagePath: path, photoID: UUID()) == nil)
        #expect(VerifiedPhoto.editVersion(storagePath: "\(photoID.uuidString.lowercased())-e../x.jpg", photoID: photoID) == nil)
        #expect(VerifiedPhoto.editVersion(storagePath: "\(photoID.uuidString.lowercased())-e.jpg", photoID: photoID) == nil)
    }

    /// The device's copy of an edit is its own file, so another device's
    /// copy of the photo as it was isn't mistaken for it.
    @Test func eachVersionIsItsOwnLocalFile() throws {
        let photoID = UUID()
        let userID = UUID()
        defer { try? FileManager.default.removeItem(at: LocalPhotoStore.fileURL(photoID: photoID, userID: userID).deletingLastPathComponent()) }

        let original = LocalPhotoStore.fileURL(photoID: photoID, userID: userID)
        let edit = LocalPhotoStore.fileURL(photoID: photoID, userID: userID, version: 42)
        #expect(original != edit)
        #expect(edit.lastPathComponent == "\(photoID.uuidString.lowercased())-e42.jpg")
        #expect(LocalPhotoStore.isVersion(original.lastPathComponent, of: photoID))
        #expect(LocalPhotoStore.isVersion(edit.lastPathComponent, of: photoID))
        #expect(!LocalPhotoStore.isVersion(edit.lastPathComponent, of: UUID()))

        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("before".utf8).write(to: original)
        #expect(LocalPhotoStore.data(photoID: photoID, userID: userID, version: 42) == nil)
    }
}
