//
//  RecentlyDeletedScriptsView.swift
//  Dante for Creators
//
//  macOS Recently Deleted scripts view with Restore, Permanent Delete,
//  Empty Recently Deleted, and 30-day retention countdown (`#146` D1).
//

import SwiftUI

struct RecentlyDeletedScriptsView: View {
    let items: [RecentlyDeletedScriptItem]
    let palette: DantePalette
    let onRestore: (UUID) -> Void
    let onRequestPermanentDelete: (RecentlyDeletedScriptItem) -> Void
    let onRequestEmptyAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Label("Recently Deleted", systemImage: "trash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Text("Scripts stay here for 30 days before permanent removal.")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if !items.isEmpty {
                    Button(role: .destructive) {
                        onRequestEmptyAll()
                    } label: {
                        Text("Empty Recently Deleted")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("macEmptyRecentlyDeletedButton")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(palette.surface.opacity(0.6))

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "trash.slash")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.textTertiary)
                    Text("No Recently Deleted Scripts")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Deleted scripts and their rehearsal history can be restored here for 30 days.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .padding(.horizontal, 24)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        deletedRow(item)
                        Rectangle()
                            .fill(palette.borderSubtle)
                            .frame(height: 1)
                            .padding(.leading, 18)
                    }
                }
            }
        }
        .accessibilityIdentifier("macRecentlyDeletedSection")
    }

    private func deletedRow(_ item: RecentlyDeletedScriptItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text")
                .font(.system(size: 13))
                .foregroundStyle(palette.textTertiary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.script.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text(item.daysRemaining == 1 ? "Deletes in 1 day" : "Deletes in \(item.daysRemaining) days")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)

                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textTertiary)

                    Text("\(item.script.metrics.spokenWordCount) words")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)

                    if let fileName = item.previouslyLinkedFileName {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                        Text("Previously linked to \(fileName)")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            Button {
                onRestore(item.id)
            } label: {
                Text("Restore")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityLabel("Restore \(item.script.displayTitle)")
            .accessibilityIdentifier("macRestoreScriptButton_\(item.id.uuidString)")

            Button(role: .destructive) {
                onRequestPermanentDelete(item)
            } label: {
                Text("Delete Permanently")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Delete \(item.script.displayTitle) permanently")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}
