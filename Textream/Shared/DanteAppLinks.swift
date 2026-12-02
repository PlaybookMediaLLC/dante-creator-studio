//
//  DanteAppLinks.swift
//  Dante for Creators
//

import Foundation

enum DanteAppLinks {
    static let appName = "Dante for Creators"
    static let shortName = "Dante"
    static let companyName = "Playbook Interactive Media LLC"
    static let copyrightNotice = "Copyright © 2026 Playbook Interactive Media LLC"
    static let bundleIdentifier = "com.playbookinteractivemediallc.app"
    static let fileExtension = "dante"
    static let urlScheme = "dante"

    static let websiteURL = URL(string: "https://creators.usedante.app/")!
    static let changelogURL = URL(string: "https://creators.usedante.app/changelog")!
    static let privacyURL = URL(string: "https://creators.usedante.app/privacy")!
    static let supportURL = URL(string: "https://creators.usedante.app/support")!
    static let appStoreURL = URL(string: "https://apps.apple.com/developer/playbook-interactive-media-llc")!

    /// Builds a deep link to the specific release section on the web changelog
    /// (e.g., `https://creators.usedante.app/changelog#v1-14-0`), falling back to
    /// the top of `/changelog` when the version string is not a clean semver.
    static func changelogURL(forVersion version: String) -> URL {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutPrefix = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed
        let coreVersion = withoutPrefix.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutPrefix
        let components = coreVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 2,
              components.count <= 4,
              components.allSatisfy({ !$0.isEmpty && $0.count <= 8 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else {
            return changelogURL
        }
        let anchor = "v" + components.joined(separator: "-")
        return URL(string: "\(changelogURL.absoluteString)#\(anchor)") ?? changelogURL
    }
}
