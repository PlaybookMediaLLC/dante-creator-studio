//
//  DictationWaveformPill.swift
//  Dante for Creators
//
//  Leaf SwiftUI view isolating 20 Hz `DictationManager.audioLevels` updates so live
//  dictation never invalidates the parent `ContentView` or editor tree (`PERF-2`).
//

import SwiftUI

struct DictationWaveformPill: View {
    let dictation: DictationManager
    let palette: DantePalette
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(Array(dictation.audioLevels.suffix(16).enumerated()), id: \.offset) { _, level in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(palette.statusDanger)
                        .frame(width: 2, height: max(3, min(14, CGFloat(level) * 14)))
                }
            }
            .frame(height: 14)
            .accessibilityHidden(true)

            Text(dictation.isFinalizing ? "Finishing…" : "Listening…")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            Button("Stop") {
                onStop()
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.statusDanger)
            .accessibilityLabel("Stop dictation")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(palette.surface, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(palette.statusDanger.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("macDictationWaveformPill")
    }
}
