import Foundation

/// Strict Semantic Version parser & comparator (`major.minor.patch[-prerelease]`).
public struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease?.isEmpty == false ? prerelease : nil
    }

    /// Parses strings like `"2.0.0"`, `"v2.1.3"`, `"v2.2.0-beta.1"`, `"2.1"`.
    public init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        // Strip build metadata (+build.123)
        if let plusIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIdx])
        }
        guard !trimmed.isEmpty else { return nil }

        let coreAndPre = trimmed.split(separator: "-", maxSplits: 1).map(String.init)
        let coreParts = coreAndPre[0].split(separator: ".").map(String.init)
        guard (2...3).contains(coreParts.count),
              let maj = Int(coreParts[0]), maj >= 0,
              let min = Int(coreParts[1]), min >= 0 else {
            return nil
        }
        let pat: Int
        if coreParts.count == 3 {
            guard let p = Int(coreParts[2]), p >= 0 else { return nil }
            pat = p
        } else {
            pat = 0
        }
        let pre = coreAndPre.count == 2 && !coreAndPre[1].isEmpty ? coreAndPre[1] : nil
        self.init(major: maj, minor: min, patch: pat, prerelease: pre)
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (.some, nil):
            // Pre-release has lower precedence than final release (2.1.0-beta.1 < 2.1.0)
            return true
        case (nil, .some):
            return false
        case (.some(let l), .some(let r)):
            return l.compare(r, options: .numeric) == .orderedAscending
        }
    }
}

/// Asset attached to a GitHub Release.
public struct GitHubReleaseAsset: Codable, Sendable, Equatable {
    public let name: String
    public let size: Int64
    public let browserDownloadURL: String

    public enum CodingKeys: String, CodingKey {
        case name, size
        case browserDownloadURL = "browser_download_url"
    }

    public init(name: String, size: Int64, browserDownloadURL: String) {
        self.name = name
        self.size = size
        self.browserDownloadURL = browserDownloadURL
    }
}

/// Parsed payload from `GET /repos/{owner}/{repo}/releases/latest`.
public struct GitHubReleasePayload: Codable, Sendable, Equatable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlURL: String
    public let draft: Bool
    public let prerelease: Bool
    public let publishedAt: String?
    public let assets: [GitHubReleaseAsset]

    public enum CodingKeys: String, CodingKey {
        case name, body, draft, prerelease, assets
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case publishedAt = "published_at"
    }

    public init(
        tagName: String,
        name: String? = nil,
        body: String? = nil,
        htmlURL: String,
        draft: Bool = false,
        prerelease: Bool = false,
        publishedAt: String? = nil,
        assets: [GitHubReleaseAsset] = []
    ) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
        self.publishedAt = publishedAt
        self.assets = assets
    }
}

/// Verified update descriptor ready to present in UI or install automatically.
public struct AvailableAppUpdate: Sendable, Equatable, Identifiable {
    public var id: String { version.description }
    public let version: SemanticVersion
    public let tagName: String
    public let title: String
    public let releaseNotes: String
    public let releasePageURL: URL
    public let zipAsset: GitHubReleaseAsset?
    public let dmgAsset: GitHubReleaseAsset?
    public let checksumsAsset: GitHubReleaseAsset?
    public let publishedAt: String?

    public var canAutoInstall: Bool {
        zipAsset != nil && checksumsAsset != nil
    }
}

/// Pure, security-hardened GitHub Release evaluator & SHA-256 checksum parser.
public enum ReleaseUpdatePolicy {
    private static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    ]

    /// Rejects non-HTTPS or untrusted host download URLs to prevent MITM / redirect hijacking.
    public static func isTrustedReleaseURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return allowedDownloadHosts.contains(host) || host.hasSuffix(".githubusercontent.com")
    }

    /// Evaluates whether `release` is a valid, newer stable release than `currentVersion`.
    public static func evaluateUpdate(
        release: GitHubReleasePayload,
        currentVersion: SemanticVersion,
        skippedVersion: String? = nil
    ) -> AvailableAppUpdate? {
        guard !release.draft, !release.prerelease else { return nil }
        guard let remoteVersion = SemanticVersion(release.tagName) else { return nil }
        guard remoteVersion > currentVersion else { return nil }
        if let skipped = skippedVersion, let skippedVer = SemanticVersion(skipped), skippedVer == remoteVersion {
            return nil
        }
        guard isTrustedReleaseURL(release.htmlURL), let pageURL = URL(string: release.htmlURL) else {
            return nil
        }

        let trustedAssets = release.assets.filter { isTrustedReleaseURL($0.browserDownloadURL) }
        let zipAsset = trustedAssets.first {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".zip") && (lower.contains("folded") || lower.contains("macos"))
        } ?? trustedAssets.first { $0.name.lowercased().hasSuffix(".zip") }

        let dmgAsset = trustedAssets.first { $0.name.lowercased().hasSuffix(".dmg") }
        let checksumsAsset = trustedAssets.first {
            let lower = $0.name.lowercased()
            return lower == "sha256sums.txt" || lower.hasSuffix("sha256sums.txt") || lower.hasSuffix(".sha256")
        }

        let cleanTitle = (release.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Folded Cloud \(remoteVersion.description)"
        let cleanNotes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return AvailableAppUpdate(
            version: remoteVersion,
            tagName: release.tagName,
            title: cleanTitle,
            releaseNotes: cleanNotes.isEmpty ? "Улучшения стабильности, безопасности и производительности." : cleanNotes,
            releasePageURL: pageURL,
            zipAsset: zipAsset,
            dmgAsset: dmgAsset,
            checksumsAsset: checksumsAsset,
            publishedAt: release.publishedAt
        )
    }

    /// Parses standard `shasum -a 256` output (`<64-hex>  <filename>`) into `[filename: lowercaseHex]`.
    public static func parseSHA256Sums(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard hash.count == 64, hash.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else { continue }
            var name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            // Normalize basename in case checksums were generated with a relative subdir prefix
            let baseName = URL(fileURLWithPath: name).lastPathComponent
            if !baseName.isEmpty {
                result[baseName] = hash
            }
        }
        return result
    }
}

