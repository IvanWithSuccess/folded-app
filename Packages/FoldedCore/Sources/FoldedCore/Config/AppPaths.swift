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

    public static func resolved(appGroupID: String? = nil) -> AppPaths {
        let resolvedGroupID = appGroupID
            ?? (Bundle.main.object(forInfoDictionaryKey: "FoldedAppGroupID") as? String)
            ?? ""

        if !resolvedGroupID.isEmpty,
           !resolvedGroupID.contains("$("),
           let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: resolvedGroupID),
           isDirectoryWritable(groupURL) {
            return AppPaths(rootDirectory: groupURL)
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

