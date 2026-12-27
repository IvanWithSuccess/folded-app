import Darwin
import Foundation

public struct AppPaths: Sendable {
    public static let defaultBundleID = "com.folded.cloud"
    public static let fileProviderDomainID = "com.folded.cloud.main"
    public static let fileProviderDisplayName = "Folded Cloud"
    public static var hostDisconnectedReason: String { L10n.tr("fp.disconnected.hostClosed") }
    public static var authRequiredDisconnectReason: String { L10n.tr("fp.disconnected.authRequired") }

    public let rootDirectory: URL
    public let databaseURL: URL
    public let cacheDirectory: URL
    public let thumbnailsDirectory: URL
    public let tdlibDirectory: URL
    public let tempDirectory: URL
    public let hostLockURL: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
        self.databaseURL = rootDirectory.appendingPathComponent("folded_metadata.sqlite", isDirectory: false)
        self.cacheDirectory = rootDirectory.appendingPathComponent("cache", isDirectory: true)
        self.thumbnailsDirectory = rootDirectory.appendingPathComponent("thumbnails", isDirectory: true)
        self.tdlibDirectory = rootDirectory.appendingPathComponent("tdlib", isDirectory: true)
        self.tempDirectory = rootDirectory.appendingPathComponent("tmp", isDirectory: true)
        self.hostLockURL = rootDirectory.appendingPathComponent("host_running.lock", isDirectory: false)
    }

    /// Verifies that `dir` can actually be created and written to (defeats macOS 15+ App Group
    /// container protection `EPERM` on ad-hoc signed builds where `containerURL(...)` returns a
    /// non-nil path that macOS denies write access to).
    public static func isDirectoryWritable(_ dir: URL) -> Bool {
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let probe = dir.appendingPathComponent(".folded_write_probe_\(UUID().uuidString)", isDirectory: false)
            try Data([0x46]).write(to: probe, options: .atomic)
            try? fm.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    /// Returns the real (unsandboxed) user home directory via `getpwuid(getuid())`, falling back to `NSHomeDirectory()`.
    /// Inside a sandboxed extension (`FoldedFileProvider.appex`), `FileManager.default.urls(for: .applicationSupportDirectory, ...)`
    /// resolves inside `~/Library/Containers/<bundle-id>/Data/...`, whereas `realHomeDirectoryURL()` resolves to `/Users/<user>`
    /// so ad-hoc builds can share `/Users/<user>/Library/Application Support/FoldedCloud` via the home-relative temporary exception.
    public static func realHomeDirectoryURL() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    /// True only when `groupID` carries a real Apple Team ID prefix (e.g. `<TEAM>.com.folded.cloud`)
    /// or a `group.` prefix — never a bare ad-hoc bundle ID (`com.folded.cloud`) that macOS 15+ blocks
    /// from being shared between the host app and its sandboxed File Provider extension.
    public static func hasValidAppGroupIdentifier(_ groupID: String) -> Bool {
        guard !groupID.isEmpty, !groupID.contains("$(") else { return false }
        if groupID.hasPrefix("group.") { return true }
        return groupID != defaultBundleID && groupID.hasSuffix(".\(defaultBundleID)")
    }

    public static func resolved(appGroupID: String? = nil) -> AppPaths {
        let resolvedGroupID = appGroupID
            ?? (Bundle.main.object(forInfoDictionaryKey: "FoldedAppGroupID") as? String)
            ?? ""

        if hasValidAppGroupIdentifier(resolvedGroupID),
           let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: resolvedGroupID),
           isDirectoryWritable(groupURL) {
            return AppPaths(rootDirectory: groupURL)
        }

        let sharedAppSupport = realHomeDirectoryURL()
            .appendingPathComponent("Library/Application Support/FoldedCloud", isDirectory: true)
        if isDirectoryWritable(sharedAppSupport) {
            return AppPaths(rootDirectory: sharedAppSupport)
        }

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return AppPaths(rootDirectory: appSupport.appendingPathComponent("FoldedCloud", isDirectory: true))
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        let privateAttrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for dir in [rootDirectory, cacheDirectory, thumbnailsDirectory, tdlibDirectory, tempDirectory] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: privateAttrs)
            } else {
                try? fm.setAttributes(privateAttrs, ofItemAtPath: dir.path)
            }
        }
        // Clean up any stale v0 Unix domain socket file from older builds
        let legacySocket = rootDirectory.appendingPathComponent("fc.sock", isDirectory: false)
        if fm.fileExists(atPath: legacySocket.path) {
            try? fm.removeItem(at: legacySocket)
        }
    }
}

