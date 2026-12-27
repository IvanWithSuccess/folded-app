import Foundation

public struct AppPaths: Sendable {
    public static let defaultBundleID = "com.folded.cloud"
    public static let fileProviderDomainID = "com.folded.cloud.main"
    public static let fileProviderDisplayName = "Folded Cloud"
    public static let hostDisconnectedReason = "Синхронизацию этих файлов можно выполнять, только если запущен Folded Cloud."
    public static let authRequiredDisconnectReason = "Войдите в аккаунт Telegram в приложении Folded Cloud, чтобы синхронизировать файлы."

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

    public static func resolved(appGroupID: String? = nil) -> AppPaths {
        let resolvedGroupID = appGroupID
            ?? (Bundle.main.object(forInfoDictionaryKey: "FoldedAppGroupID") as? String)
            ?? ""

        if !resolvedGroupID.isEmpty,
           !resolvedGroupID.contains("$("),
           let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: resolvedGroupID) {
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

