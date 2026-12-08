//
//  PhotoEditControls.swift
//  the-human-internet
//

import SwiftUI

/// The edit area under the photo in edit mode, laid out as Photos' Adjust
/// tab: the selected adjustment's name, a row of dials to pick it (scroll or
/// tap; the one in the middle is selected), and a ruler to set it (scroll
/// under the fixed centre line, one tick per 1%).
struct PhotoEditControls: View {
    @Bindable var session: PhotoEditSession

    var body: some View {
        VStack(spacing: DesignTokens.Space.s4) {
            if session.loadFailed {
                VStack(spacing: DesignTokens.Space.s2) {
                    Text("Couldn't load this photo for editing.")
                        .textStyle(DesignTokens.TextStyles.label)
                        .foregroundStyle(Theme.mutedForeground)
                    TertiaryButton(title: "Try again") {
                        Task { await session.load() }
                    }
                }
            } else {
                Text(session.selectedKind.title)
                    .textStyle(DesignTokens.TextStyles.label)
                    .foregroundStyle(Theme.mutedForeground)

                AdjustmentPicker(selection: $session.selectedKind, adjustments: session.adjustments)

                AdjustmentRuler(
                    title: session.selectedKind.title,
                    value: Binding(
                        get: { session.value(for: session.selectedKind) },
                        set: { session.setValue($0, for: session.selectedKind) }
                    ),
                    onEditingChanged: { isEditing in
                        if isEditing { session.beginChange() } else { session.endChange() }
                    }
                )
                // A fresh ruler per adjustment, already resting on its value,
                // rather than one scrolling across from the last.
                .id(session.selectedKind)
            }
        }
        .disabled(!session.isReady || session.isSaving)
        .opacity(session.isReady || session.loadFailed ? 1 : 0)
        .overlay {
            if !session.isReady, !session.loadFailed {
                ProgressView().tint(Theme.foreground)
            }
        }
        .animation(.brandBase, value: session.isReady)
    }
}

/// The row of adjustment dials. Scrolls sideways and snaps; whichever dial
/// rests in the middle is the one being set, as in Photos. Tapping a dial
/// brings it to the middle.
struct AdjustmentPicker: View {
    @Binding var selection: PhotoAdjustments.Kind
    let adjustments: PhotoAdjustments

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                HStack(spacing: DesignTokens.Space.s4) {
                    ForEach(PhotoAdjustments.Kind.allCases) { kind in
                        Button {
                            withAnimation(.brandBase) { selection = kind }
                        } label: {
                            AdjustmentDial(kind: kind, value: adjustments[kind], isSelected: kind == selection)
                        }
                        .buttonStyle(.plain)
                        .id(kind)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: Binding(get: { selection }, set: { if let kind = $0 { selection = kind } }), anchor: .center)
            // Lets the first and last dials reach the middle.
            .safeAreaPadding(.horizontal, max(0, (geometry.size.width - DesignTokens.Size.iconButton) / 2))
        }
        .frame(height: DesignTokens.Size.iconButton)
    }
}

/// One adjustment: its symbol in a circle, ringed as far round as its value
/// goes — clockwise for more, anticlockwise for less. The selected one shows
/// its value in place of the symbol once it has one.
struct AdjustmentDial: View {
    let kind: PhotoAdjustments.Kind
    let value: Int
    let isSelected: Bool

    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0, to: CGFloat(abs(value)) / CGFloat(PhotoAdjustments.limit))
                .stroke(Theme.foreground, lineWidth: 2)
                .rotationEffect(.degrees(-90))
                .scaleEffect(x: value < 0 ? -1 : 1)
            if isSelected, value != 0 {
                Text(value, format: .number.sign(strategy: .always()))
                    .textStyle(DesignTokens.TextStyles.caption)
                    .monospacedDigit()
            } else {
                Image(systemName: kind.symbolName)
                    .symbolStyle(DesignTokens.TextStyles.label)
            }
        }
        .foregroundStyle(isSelected ? Theme.foreground : Theme.mutedForeground)
        .frame(width: DesignTokens.Size.iconButton, height: DesignTokens.Size.iconButton)
        .background(isSelected ? Theme.surfaceHover : Theme.surface, in: Circle())
        .contentShape(Circle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.title)
        .accessibilityValue(value == 0 ? "No change" : value.formatted(.number.sign(strategy: .always())))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A ruler of ticks from -100 to 100 that scrolls under a fixed centre line;
/// wherever it comes to rest is the value, to the tick. Long ticks every 10,
/// and zero marked in black.
///
/// Only a scroll the user makes writes the value — a ruler being laid out,
/// or moved to follow an undo, doesn't — and `onEditingChanged` brackets
/// each one, which is what makes one drag one undo.
struct AdjustmentRuler: View {
    let title: String
    @Binding var value: Int
    var range: ClosedRange<Int> = PhotoAdjustments.range
    let onEditingChanged: (Bool) -> Void

    @State private var position: Int?
    @State private var isInteracting = false

    /// Space between ticks.
    private static let tickSpacing = DesignTokens.Space.s2

    init(title: String, value: Binding<Int>, range: ClosedRange<Int> = PhotoAdjustments.range, onEditingChanged: @escaping (Bool) -> Void) {
        self.title = title
        _value = value
        self.range = range
        self.onEditingChanged = onEditingChanged
        _position = State(initialValue: value.wrappedValue)
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(range, id: \.self) { tick in
                        Rectangle()
                            .fill(color(for: tick))
                            .frame(width: 1, height: tick % 10 == 0 ? DesignTokens.Space.s6 : DesignTokens.Space.s4)
                            .frame(width: Self.tickSpacing, height: DesignTokens.Space.s8)
                            .id(tick)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $position, anchor: .center)
            .safeAreaPadding(.horizontal, max(0, (geometry.size.width - Self.tickSpacing) / 2))
            .onScrollPhaseChange { _, phase in
                // `.animating` is a scroll the code made; the rest are a finger.
                let isUser = phase == .tracking || phase == .interacting || phase == .decelerating
                guard isUser != isInteracting else { return }
                if !isUser, let position, position != value { value = position }
                isInteracting = isUser
                onEditingChanged(isUser)
            }
        }
        .frame(height: DesignTokens.Space.s8)
        .overlay {
            Capsule()
                .fill(Theme.foreground)
                .frame(width: 2, height: DesignTokens.Space.s8)
                .allowsHitTesting(false)
        }
        .onAppear { position = value }
        .onChange(of: position) { _, newValue in
            guard isInteracting, let newValue, newValue != value else { return }
            value = newValue
        }
        .onChange(of: value) { _, newValue in
            if position != newValue { position = newValue }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value == 0 ? "No change" : value.formatted(.number.sign(strategy: .always())))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 1 : -1
            onEditingChanged(true)
            value = min(max(value + step, range.lowerBound), range.upperBound)
            onEditingChanged(false)
        }
    }

    private func color(for tick: Int) -> Color {
        if tick == 0 { return Theme.foreground }
        return tick % 10 == 0 ? Theme.mutedForeground : Theme.border
    }
}

#Preview {
    struct RulerPreview: View {
        @State private var selection = PhotoAdjustments.Kind.contrast
        @State private var adjustments = PhotoAdjustments(exposure: 30, contrast: -20)

        var body: some View {
            VStack(spacing: DesignTokens.Space.s4) {
                AdjustmentPicker(selection: $selection, adjustments: adjustments)
                AdjustmentRuler(
                    title: selection.title,
                    value: Binding(get: { adjustments[selection] }, set: { adjustments[selection] = $0 }),
                    onEditingChanged: { _ in }
                )
                .id(selection)
            }
            .padding(.vertical, DesignTokens.Space.s6)
        }
    }
    return RulerPreview()
}
