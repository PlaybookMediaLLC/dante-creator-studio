//
//  StudioInlineEditOverlay.swift
//  Dante for Creators
//
//  AppKit-backed mid-take inline editor for macOS Notch, Floating, and Fullscreen
//  prompter overlays. Uses a dedicated NSTextView subclass so focus, ⌘↩ (Save & Resume),
//  and Esc (Cancel while staying paused) work deterministically inside `.borderless` +
//  `.nonactivatingPanel` overlays and `.accessory` URL sessions.
//

import AppKit
import Foundation
import SwiftUI

struct StudioInlineEditOverlay: View {
    let context: PromptInlineEditContext
    let errorMessage: String?
    let compact: Bool
    let onSavePaused: (String) -> Void
    let onSaveAndResume: (String) -> Void
    let onCancel: () -> Void

    @State private var draftText: String
    private let palette = DantePalette(colorScheme: .dark)

    init(
        context: PromptInlineEditContext,
        errorMessage: String? = nil,
        compact: Bool = false,
        onSavePaused: @escaping (String) -> Void,
        onSaveAndResume: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.context = context
        self.errorMessage = errorMessage
        self.compact = compact
        self.onSavePaused = onSavePaused
        self.onSaveAndResume = onSaveAndResume
        self.onCancel = onCancel
        _draftText = State(initialValue: context.segmentText)
    }

    private var scopeTitle: String {
        switch context.scope {
        case .sentence:
            return "Edit Current Line"
        case .talkingPointCard(let index):
            return "Edit Card \(index + 1)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: "pencil.line")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text(scopeTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("Paused")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.statusWarning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(palette.statusWarning.opacity(0.16))
                    )
            }

            if !context.leadingContextPreview.isEmpty {
                Text(context.leadingContextPreview)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .truncationMode(.head)
            }

            InlineEditAppKitTextView(
                text: $draftText,
                fontSize: compact ? 13 : 14,
                onCommitAndResume: { latestText in
                    draftText = latestText
                    onSaveAndResume(latestText)
                },
                onCancel: onCancel
            )
            .frame(minHeight: compact ? 68 : 88, maxHeight: .infinity)
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.accent.opacity(0.55), lineWidth: 1)
            )

            if !context.trailingContextPreview.isEmpty && !compact {
                Text(context.trailingContextPreview)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text(errorMessage)
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(2)
                }
                .foregroundStyle(palette.statusDanger)
            }

            // Action bar
            HStack(spacing: 6) {
                Button("Cancel") {
                    onCancel()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                )
                .accessibilityHint("Cancels inline edit and keeps the prompter paused")

                Spacer(minLength: 4)

                Button("Save") {
                    onSavePaused(draftText)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.14))
                )
                .accessibilityHint("Saves edits and stays paused")

                Button {
                    onSaveAndResume(draftText)
                } label: {
                    HStack(spacing: 4) {
                        Text(compact ? "Resume" : "Save & Resume")
                        Text("⌘↩")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .opacity(0.85)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.accent)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Save and Resume")
            }
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 8 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.black.opacity(0.92))
        .onChange(of: context) { _, newContext in
            draftText = newContext.segmentText
        }
    }
}

// MARK: - AppKit NSTextView Bridge

private final class StudioInlineEditNSTextView: NSTextView {
    var onCommitAndResume: ((String) -> Void)?
    var onCancelEdit: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // ⌘↩ (Return keyCode 36 or Numpad Enter keyCode 76) commits & resumes directly in AppKit.
        if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
            onCommitAndResume?(self.string)
            return true
        }
        // Esc (keyCode 53) cancels inline edit without dismissing the prompter.
        if flags.isEmpty && event.keyCode == 53 {
            onCancelEdit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancelEdit?()
    }
}

private struct InlineEditAppKitTextView: NSViewRepresentable {
    @Binding var text: String
    let fontSize: CGFloat
    let onCommitAndResume: (String) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onCommitAndResume: onCommitAndResume, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = StudioInlineEditNSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.font = .systemFont(ofSize: fontSize, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        textView.onCommitAndResume = onCommitAndResume
        textView.onCancelEdit = onCancel

        scrollView.documentView = textView

        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            window.makeFirstResponder(textView)
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        }

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.onCommitAndResume = onCommitAndResume
        context.coordinator.onCancel = onCancel
        guard let textView = nsView.documentView as? StudioInlineEditNSTextView else { return }
        textView.onCommitAndResume = onCommitAndResume
        textView.onCancelEdit = onCancel
        if textView.string != text {
            textView.string = text
        }
        let targetFont = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        if textView.font != targetFont {
            textView.font = targetFont
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: String
        var onCommitAndResume: (String) -> Void
        var onCancel: () -> Void

        init(
            text: Binding<String>,
            onCommitAndResume: @escaping (String) -> Void,
            onCancel: @escaping () -> Void
        ) {
            _text = text
            self.onCommitAndResume = onCommitAndResume
            self.onCancel = onCancel
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if text != textView.string {
                text = textView.string
            }
        }
    }
}
