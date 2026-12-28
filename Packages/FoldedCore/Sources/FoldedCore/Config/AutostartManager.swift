import Foundation
import ServiceManagement

/// Manages macOS login autostart with a seamless two-tier strategy:
/// 1. Primary: `SMAppService.mainApp` (for Developer ID / Xcode-signed builds).
/// 2. Fallback: User LaunchAgent (`~/Library/LaunchAgents/com.folded.cloud.autostart.plist`)
///    when `SMAppService` throws `Operation not permitted` on ad-hoc signed Direct Distribution builds.
public struct AutostartManager: Sendable {
    public static let shared = AutostartManager()
    public static let launchAgentLabel = "com.folded.cloud.autostart"

    public let launchAgentsDirectory: URL
    public let appBundlePathProvider: @Sendable () -> String

    public init(
        launchAgentsDirectory: URL = AppPaths.realHomeDirectoryURL()
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true),
        appBundlePathProvider: @escaping @Sendable () -> String = AutostartManager.defaultAppBundlePath
    ) {
        self.launchAgentsDirectory = launchAgentsDirectory
        self.appBundlePathProvider = appBundlePathProvider
    }

    public var launchAgentURL: URL {
        launchAgentsDirectory.appendingPathComponent("\(Self.launchAgentLabel).plist", isDirectory: false)
    }

    public static func defaultAppBundlePath() -> String {
        let current = Bundle.main.bundlePath
        if current.hasSuffix(".app") && !current.contains("/DerivedData/") && !current.hasPrefix("/Volumes/") {
            return current
        }
        let standard = "/Applications/Folded Cloud.app"
        if FileManager.default.fileExists(atPath: standard) {
            return standard
        }
        return current
    }

    public func currentState() -> (enabled: Bool, requiresApproval: Bool) {
        let smStatus = SMAppService.mainApp.status
        let hasAgent = FileManager.default.fileExists(atPath: launchAgentURL.path)
        let enabled = (smStatus == .enabled) || hasAgent
        let requiresApproval = !hasAgent && (smStatus == .requiresApproval)
        return (enabled, requiresApproval)
    }

    public func enable() throws {
        do {
            try SMAppService.mainApp.register()
            let status = SMAppService.mainApp.status
            if status == .enabled || status == .requiresApproval {
                // Clean up fallback plist so macOS never launches two login entries
                try? FileManager.default.removeItem(at: launchAgentURL)
                return
            }
        } catch {
            // Expected on ad-hoc signed Direct Distribution builds ("Operation not permitted").
            // Fall through cleanly to a standard user LaunchAgent plist.
        }
        try writeLaunchAgentPlist()
    }

    public func disable() throws {
        var firstError: Error?
        if FileManager.default.fileExists(atPath: launchAgentURL.path) {
            do {
                try FileManager.default.removeItem(at: launchAgentURL)
            } catch {
                firstError = error
            }
        }
        if SMAppService.mainApp.status != .notRegistered {
            do {
                try SMAppService.mainApp.unregister()
            } catch {
                // Ignore SMAppService unregister noise if ad-hoc build had no valid BTM entry
            }
        }
        if let firstError {
            throw firstError
        }
    }

    public func writeLaunchAgentPlist() throws {
        try FileManager.default.createDirectory(at: launchAgentsDirectory, withIntermediateDirectories: true)
        let appPath = appBundlePathProvider()
        let executablePath = Bundle(path: appPath)?.executablePath
            ?? URL(fileURLWithPath: appPath)
                .appendingPathComponent("Contents/MacOS/Folded Cloud", isDirectory: false)
                .path
        let plist: [String: Any] = [
            "Label": Self.launchAgentLabel,
            "AssociatedBundleIdentifiers": [AppPaths.defaultBundleID],
            "ProgramArguments": [executablePath, "--background"],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: launchAgentURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: launchAgentURL.path)
    }
}

