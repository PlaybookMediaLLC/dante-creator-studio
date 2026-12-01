//
//  InlineScriptEditSheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Focused mid-take quick-edit sheet for fixing the current line or Talking Point
//  card inline without exiting the prompter or losing reading position.
//

import Foundation
import SwiftUI

struct InlineScriptEditSheet: View {
    let context: PromptInlineEditContext
    let errorMessage: String?
    let showsResumeAction: Bool
    let onSavePaused: (String) -> Void
    let onSaveAndResume: (String) -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var draft: String
    @FocusState private var isEditorFocused: Bool

    init(
        context: PromptInlineEditContext,
        errorMessage: String?,
        showsResumeAction: Bool = true,
        onSavePaused: @escaping (String) -> Void,
        onSaveAndResume: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.context = context
        self.errorMessage = errorMessage
        self.showsResumeAction = showsResumeAction
        self.onSavePaused = onSavePaused
        self.onSaveAndResume = onSaveAndResume
        self.onCancel = onCancel
        _draft = State(initialValue: context.segmentText)
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var hasUnsavedChanges: Bool {
        draft != context.segmentText
    }

    private var isValidDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sheetTitle: String {
        switch context.scope {
        case .sentence:
            return "Edit Current Line"
        case .talkingPointCard(let index):
            return "Edit Card \(index + 1)"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if !context.leadingContextPreview.isEmpty {
                    Text(context.leadingContextPreview)
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                TextEditor(text: $draft)
                    .font(.body)
                    .focused($isEditorFocused)
                    .scrollContentBackground(.hidden)
                    .padding(12)
                    .frame(minHeight: 132, maxHeight: 240)
                    .background(
                        palette.surface,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                isEditorFocused ? palette.accent : palette.borderSubtle,
                                lineWidth: 1.25
                            )
                    )
                    .accessibilityIdentifier("inlineEditTextEditor")

                if !context.trailingContextPreview.isEmpty {
                    Text(context.trailingContextPreview)
                        .font(.footnote)
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(palette.statusDanger)
                        .accessibilityIdentifier("inlineEditErrorLabel")
                }

                Spacer(minLength: 4)

                HStack(spacing: 10) {
                    if showsResumeAction {
                        Button {
                            onSavePaused(draft)
                        } label: {
                            Text("Save (Paused)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .background(
                                    palette.surface,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(palette.borderStrong, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!isValidDraft)
                        .opacity(isValidDraft ? 1 : 0.45)
                        .accessibilityIdentifier("inlineEditSavePausedButton")

                        Button {
                            onSaveAndResume(draft)
                        } label: {
                            Label("Save & Resume", systemImage: "play.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .background(
                                    palette.accent,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!isValidDraft)
                        .opacity(isValidDraft ? 1 : 0.45)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("inlineEditSaveResumeButton")
                    } else {
                        Button {
                            onSavePaused(draft)
                        } label: {
                            Text("Save (Paused)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .background(
                                    palette.accent,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!isValidDraft)
                        .opacity(isValidDraft ? 1 : 0.45)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("inlineEditSavePausedButton")
                    }
                }
            }
            .padding(18)
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                    .accessibilityIdentifier("inlineEditCancelButton")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(hasUnsavedChanges)
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                isEditorFocused = true
            }
        }
    }
}
