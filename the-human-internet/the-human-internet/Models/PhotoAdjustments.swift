//
//  PhotoAdjustments.swift
//  the-human-internet
//

import Foundation

/// The colour adjustments made to a photo in the editor (photo detail → Edit,
/// behind the `edit_mode` flag), relative to its signed capture.
///
/// **The signer applies these, not this app.** Saving sends only the numbers
/// to `sign-photo`, whose Lambda makes the photo again from the capture in
/// `photo-originals`, adjusts it, burns the mark in, and signs it with a
/// `c2pa.color_adjustments` action naming every value — the same reason the
/// mark is drawn server-side: the manifest records edits the signer actually
/// made. What the app does with these is the *live preview*, and that has to
/// look like what gets signed.
///
/// So the definition is shared, and kept to one shape on both sides: every
/// adjustment is an affine map of a pixel's encoded RGB values (0–1, in the
/// photo's own colour space, never linearised), composed in a fixed order
/// into one 3×4 matrix (`colorMatrix`), applied once and clamped once. The
/// preview hands that matrix to Core Image; the Lambda's `adjustments.rs`
/// builds the identical matrix and applies it to the capture.
/// `PhotoAdjustmentsTests` pins the same input → output vector the Lambda's
/// test does. **Change a constant here and change it there too**, along with
/// `_shared/editRequest.ts` and the `photos_adjustments_check` constraint
/// for a new key.
///
/// Every value is a whole number from -100 to 100 — the ruler's ticks, 1%
/// each. 0 is no change.
struct PhotoAdjustments: Hashable, Codable {
    var exposure = 0
    var brightness = 0
    var contrast = 0
    var saturation = 0
    var warmth = 0
    var tint = 0

    static let limit = 100
    static let range = -limit...limit

    /// The adjustments the editor offers, in the order it lists them — which
    /// is also the order they're applied in, here and in the Lambda.
    enum Kind: String, CaseIterable, Identifiable {
        case exposure, brightness, contrast, saturation, warmth, tint

        var id: String { rawValue }

        var title: String {
            switch self {
            case .exposure: return "Exposure"
            case .brightness: return "Brightness"
            case .contrast: return "Contrast"
            case .saturation: return "Saturation"
            case .warmth: return "Warmth"
            case .tint: return "Tint"
            }
        }

        /// Outline SF Symbols, as Photos' own editor uses for the same
        /// adjustments where it has one.
        var symbolName: String {
            switch self {
            case .exposure: return "plusminus.circle"
            case .brightness: return "sun.max"
            case .contrast: return "circle.lefthalf.filled"
            case .saturation: return "drop"
            case .warmth: return "thermometer.medium"
            case .tint: return "eyedropper"
            }
        }

        var keyPath: WritableKeyPath<PhotoAdjustments, Int> {
            switch self {
            case .exposure: return \.exposure
            case .brightness: return \.brightness
            case .contrast: return \.contrast
            case .saturation: return \.saturation
            case .warmth: return \.warmth
            case .tint: return \.tint
            }
        }
    }

    subscript(kind: Kind) -> Int {
        get { self[keyPath: kind.keyPath] }
        set { self[keyPath: kind.keyPath] = min(max(newValue, Self.limit * -1), Self.limit) }
    }

    var isIdentity: Bool { self == PhotoAdjustments() }

    // MARK: The shared math — mirrored by the Lambda's `adjustments.rs`.

    /// Exposure at ±100 is ±1 stop: a gain of 2^(v/100).
    static let exposureStops = 1.0
    /// Brightness at ±100 adds ±0.2 to every channel.
    static let brightnessOffset = 0.2
    /// Contrast at ±100 scales around mid-grey by 1 ± 0.5.
    static let contrastScale = 0.5
    /// Warmth at ±100 scales red up and blue down (or the reverse) by 15%.
    static let warmthScale = 0.15
    /// Tint at ±100 scales green down (towards magenta) or up by 15%.
    static let tintScale = 0.15
    /// Rec. 709 luma, as the mark's colour check uses.
    static let luma = [0.2126, 0.7152, 0.0722]

    /// A 3×4 affine colour matrix: `out[c] = Σ m[c][k]·in[k] + m[c][3]`.
    typealias ColorMatrix = [[Double]]

    private static let identityMatrix: ColorMatrix = [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0]]

    /// Every adjustment composed into one matrix, in `Kind`'s order.
    var colorMatrix: ColorMatrix {
        func v(_ x: Int) -> Double { Double(x) / Double(Self.limit) }
        var m = Self.identityMatrix

        let gain = pow(2, Self.exposureStops * v(exposure))
        m = Self.then(m, Self.scale([gain, gain, gain], offset: 0))

        m = Self.then(m, Self.scale([1, 1, 1], offset: Self.brightnessOffset * v(brightness)))

        let k = 1 + Self.contrastScale * v(contrast)
        m = Self.then(m, Self.scale([k, k, k], offset: 0.5 * (1 - k)))

        let s = 1 + v(saturation)
        var saturationMatrix = Self.identityMatrix
        for c in 0..<3 {
            for k in 0..<3 {
                saturationMatrix[c][k] = (1 - s) * Self.luma[k] + (c == k ? s : 0)
            }
        }
        m = Self.then(m, saturationMatrix)

        let w = Self.warmthScale * v(warmth)
        m = Self.then(m, Self.scale([1 + w, 1, 1 - w], offset: 0))

        let t = Self.tintScale * v(tint)
        m = Self.then(m, Self.scale([1, 1 - t, 1], offset: 0))

        return m
    }

    /// One 8-bit pixel through `matrix`, clamped and rounded — what the
    /// Lambda does to every pixel. The preview runs the same matrix on the
    /// GPU instead; this is for tests.
    static func apply(_ matrix: ColorMatrix, to rgb: [UInt8]) -> [UInt8] {
        let input = rgb.map { Double($0) / 255 }
        return matrix.map { row in
            let value = row[0] * input[0] + row[1] * input[1] + row[2] * input[2] + row[3]
            return UInt8((min(max(value, 0), 1) * 255).rounded())
        }
    }

    private static func scale(_ gains: [Double], offset: Double) -> ColorMatrix {
        var m = identityMatrix
        for c in 0..<3 {
            m[c][c] = gains[c]
            m[c][3] = offset
        }
        return m
    }

    /// `first`, then `next`: `next ∘ first`.
    private static func then(_ first: ColorMatrix, _ next: ColorMatrix) -> ColorMatrix {
        (0..<3).map { r in
            (0..<4).map { c in
                (0..<3).reduce(c == 3 ? next[r][3] : 0) { $0 + next[r][$1] * first[$1][c] }
            }
        }
    }

    // MARK: Coding

    /// Only the adjustments actually made — the shape `photos.adjustments`
    /// stores and `sign-photo` expects.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        for kind in Kind.allCases where self[kind] != 0 {
            try container.encode(self[kind], forKey: Key(kind.rawValue))
        }
    }

    /// Lenient, because `photos` rows are decoded during sign-in (`hydrate`),
    /// where a throw costs the session: an unknown key is skipped, an
    /// unreadable or out-of-range value reads as the nearest valid one or 0.
    /// The column's CHECK constraint should keep any of that from happening.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        for kind in Kind.allCases {
            if let value = try? container.decodeIfPresent(Double.self, forKey: Key(kind.rawValue)), value.isFinite {
                self[kind] = Int(value.rounded())
            }
        }
    }

    init(exposure: Int = 0, brightness: Int = 0, contrast: Int = 0, saturation: Int = 0, warmth: Int = 0, tint: Int = 0) {
        self.exposure = exposure
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.warmth = warmth
        self.tint = tint
    }

    private struct Key: CodingKey {
        let stringValue: String
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }
}
