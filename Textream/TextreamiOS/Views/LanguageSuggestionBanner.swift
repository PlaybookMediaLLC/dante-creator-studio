import SwiftUI

struct LanguageSuggestionBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let suggestion: SpeechLanguageSuggestion
    let currentLocaleIdentifier: String
    var actionLabel: String? = nil
    var actionHint: String? = nil
    let onUse: () -> Void
    let onDismiss: () -> Void

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var currentLocaleName: String {
        Locale.current.localizedString(forIdentifier: currentLocaleIdentifier)
            ?? currentLocaleIdentifier
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        suggestionIcon
                        Spacer()
                        dismissButton
                    }
                    suggestionText
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    suggestionIcon
                    suggestionText
                    Spacer(minLength: 4)
                    dismissButton
                }
            }

            Button(actionLabel ?? "Use \(suggestion.languageName)", action: onUse)
                .buttonStyle(.glassProminent)
                .tint(palette.accent)
                .controlSize(.small)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityHint(actionHint ?? "Changes Word Tracking to \(suggestion.localeName)")
        }
        .padding(12)
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.accent.opacity(0.4), lineWidth: 1)
        }
        .accessibilityIdentifier("languageSuggestionBanner")
    }

    private var suggestionIcon: some View {
        Image(systemName: "character.bubble.fill")
            .foregroundStyle(palette.accent)
            .accessibilityHidden(true)
    }

    private var suggestionText: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("This script looks like \(suggestion.languageName).")
                .font(.subheadline.weight(.semibold))
            Text("Word Tracking is currently set to \(currentLocaleName).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
    }

    private var dismissButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.caption.weight(.bold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Dismiss language suggestion")
    }
}
