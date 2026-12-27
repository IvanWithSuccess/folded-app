import AppKit
import FoldedCore
import Foundation
@preconcurrency import UserNotifications

public enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(lastChecked: Date)
    case available(AvailableAppUpdate)
    case downloading(update: AvailableAppUpdate, progress: Double)
    case verifying(update: AvailableAppUpdate)
    case installing(update: AvailableAppUpdate)
    case failed(String)

    public var availableUpdate: AvailableAppUpdate? {
        switch self {
        case .available(let u), .downloading(let u, _), .verifying(let u), .installing(let u):
            return u
        default:
            return nil
        }
    }

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }
}

public enum AppUpdaterError: Error, LocalizedError, Sendable {
    case missingAutoInstallAssets
    case untrustedDownloadURL
    case checksumMissingForAsset(String)
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed
    case invalidAppBundle
    case runningFromDevBuild
    case nonWritableInstallLocation(String)
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .missingAutoInstallAssets:
            return L10n.tr("updater.err.missingAsset")
        case .untrustedDownloadURL:
            return L10n.tr("updater.err.untrustedURL")
        case .checksumMissingForAsset(let name):
            return L10n.tr("updater.err.missingChecksum", name)
        case .checksumMismatch:
            return L10n.tr("updater.err.checksumMismatch")
        case .extractionFailed:
            return L10n.tr("updater.err.extractFailed")
        case .invalidAppBundle:
            return L10n.tr("updater.err.invalidBundle")
        case .runningFromDevBuild:
            return L10n.tr("updater.err.runningFromXcode")
        case .nonWritableInstallLocation(let path):
            return L10n.tr("updater.err.notWritable", path)
        case .httpStatus(let code):
            return L10n.tr("updater.err.httpStatus", Int64(code))
        }
    }
}

/// Native macOS GitHub Releases updater with:
/// - ETag-cached background & manual checks
/// - Native macOS Notification Center alerts (`UNUserNotificationCenter`)
/// - Cryptographic SHA-256 verification against `SHA256SUMS.txt`
/// - Bundle identifier verification & rollback-safe atomic `.app` swap + auto-relaunch
public actor AppUpdaterService {
    private let repoSlug: String
    private let currentVersion: SemanticVersion
    private let bundleURL: URL
    private let expectedBundleID: String
    private let paths: AppPaths

    private var cachedETag: String?
    private var lastNotifiedTag: String?
    private var periodicTask: Task<Void, Never>?

    public init(
        repoSlug: String,
        currentVersionString: String,
        bundleURL: URL = Bundle.main.bundleURL,
        expectedBundleID: String = AppPaths.defaultBundleID,
        paths: AppPaths
    ) {
        self.repoSlug = repoSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentVersion = SemanticVersion(currentVersionString) ?? SemanticVersion(major: 2, minor: 0, patch: 0)
        self.bundleURL = bundleURL
        self.expectedBundleID = expectedBundleID
        self.paths = paths
    }

    public var currentVersionDisplay: String {
        currentVersion.description
    }

    public var releasesWebURL: URL {
        URL(string: "https://github.com/\(repoSlug)/releases")!
    }

    /// True when the app is running from an installed `.app` bundle (e.g. `/Applications/Folded Cloud.app`)
    /// rather than Xcode `DerivedData` or a read-only mounted DMG volume.
    public var canReplaceCurrentBundle: Bool {
        let path = bundleURL.path
        guard path.hasSuffix(".app") else { return false }
        if path.contains("/DerivedData/") || path.hasPrefix("/Volumes/") {
            return false
        }
        let parent = bundleURL.deletingLastPathComponent().path
        return FileManager.default.isWritableFile(atPath: parent)
    }

    // MARK: - Periodic Background Check

    public func startPeriodicChecks(
        intervalSeconds: UInt64 = 6 * 3600,
        onCheck: @escaping @Sendable () async -> Void
    ) {
        stopPeriodicChecks()
        periodicTask = Task(priority: .background) {
            // Brief startup delay so login/Finder mounting stays instantaneous
            try? await Task.sleep(for: .seconds(6))
            if Task.isCancelled { return }
            await onCheck()

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                if Task.isCancelled { break }
                await onCheck()
            }
        }
    }

    public func stopPeriodicChecks() {
        periodicTask?.cancel()
        periodicTask = nil
    }

    // MARK: - GitHub Latest Release Check

    public func checkForUpdate(skippedVersion: String?, ignoreCache: Bool = false) async throws -> AvailableAppUpdate? {
        guard !repoSlug.isEmpty,
              let apiURL = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest") else {
            return nil
        }

        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("FoldedCloud/\(currentVersion.description) (macOS)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        if !ignoreCache, let etag = cachedETag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdaterError.httpStatus(0)
        }
        if http.statusCode == 304 {
            // Unchanged since last check
            return nil
        }
        if http.statusCode == 404 {
            // No published releases yet on GitHub
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppUpdaterError.httpStatus(http.statusCode)
        }

        if let etag = http.value(forHTTPHeaderField: "ETag") {
            cachedETag = etag
        }

        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        return ReleaseUpdatePolicy.evaluateUpdate(
            release: payload,
            currentVersion: currentVersion,
            skippedVersion: skippedVersion
        )
    }

    // MARK: - Native macOS Notification

    public func postUpdateNotificationIfNeeded(for update: AvailableAppUpdate) async {
        guard lastNotifiedTag != update.tagName else { return }
        lastNotifiedTag = update.tagName

        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else { return }

        let content = UNMutableNotificationContent()
        content.title = L10n.tr("updater.notif.title", update.version.description)
        content.body = L10n.tr("updater.notif.body")
        content.sound = .default
        content.userInfo = ["action": "show_update", "tag": update.tagName]

        let req = UNNotificationRequest(
            identifier: "com.folded.cloud.update.\(update.tagName)",
            content: content,
            trigger: nil
        )
        try? await center.add(req)
    }

    // MARK: - Download, SHA-256 Verification & Atomic Self-Replacement

    public func downloadVerifyAndStageUpdate(
        _ update: AvailableAppUpdate,
        onProgress: @escaping @Sendable (Double) -> Void,
        onStage: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        guard let zipAsset = update.zipAsset,
              let sumsAsset = update.checksumsAsset,
              ReleaseUpdatePolicy.isTrustedReleaseURL(zipAsset.browserDownloadURL),
              ReleaseUpdatePolicy.isTrustedReleaseURL(sumsAsset.browserDownloadURL),
              let zipURL = URL(string: zipAsset.browserDownloadURL),
              let sumsURL = URL(string: sumsAsset.browserDownloadURL) else {
            throw AppUpdaterError.missingAutoInstallAssets
        }

        let path = bundleURL.path
        if path.contains("/DerivedData/") {
            throw AppUpdaterError.runningFromDevBuild
        }
        guard canReplaceCurrentBundle else {
            throw AppUpdaterError.nonWritableInstallLocation(bundleURL.deletingLastPathComponent().path)
        }

        let stagingRoot = paths.tempDirectory.appendingPathComponent("update-\(update.version.description)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let downloadedZip = stagingRoot.appendingPathComponent(SafePathValidator.sanitizeFileName(zipAsset.name, fallback: "update.zip"))
        let extractDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)

        do {
            // 1. Download SHA256SUMS.txt first
            onStage("downloading")
            let (sumsData, sumsResp) = try await URLSession.shared.data(from: sumsURL)
            if let http = sumsResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw AppUpdaterError.httpStatus(http.statusCode)
            }
            let sumsText = String(data: sumsData, encoding: .utf8) ?? ""
            let checksums = ReleaseUpdatePolicy.parseSHA256Sums(sumsText)
            guard let expectedSHA = checksums[zipAsset.name] else {
                throw AppUpdaterError.checksumMissingForAsset(zipAsset.name)
            }

            // 2. Stream-download the release ZIP with live progress
            try await downloadFileWithProgress(from: zipURL, to: downloadedZip, expectedBytes: zipAsset.size, onProgress: onProgress)

            // 3. Cryptographically verify SHA-256 BEFORE extracting a single byte!
            onStage("verifying")
            let actualSHA = try StreamChunker.computeSHA256(of: downloadedZip)
            guard actualSHA.lowercased() == expectedSHA.lowercased() else {
                throw AppUpdaterError.checksumMismatch(expected: expectedSHA, actual: actualSHA)
            }

            // 4. Extract using native macOS `ditto` (preserves code signatures, symlinks, xattrs)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
            let extractOK = try await runProcess("/usr/bin/ditto", arguments: ["-xk", downloadedZip.path, extractDir.path])
            guard extractOK else {
                throw AppUpdaterError.extractionFailed
            }

            // 5. Locate & validate extracted `.app` bundle (must match com.folded.cloud)
            let children = (try? FileManager.default.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)) ?? []
            guard let appBundle = children.first(where: { $0.pathExtension == "app" }),
                  let bundle = Bundle(url: appBundle),
                  bundle.bundleIdentifier == expectedBundleID else {
                throw AppUpdaterError.invalidAppBundle
            }

            return appBundle
        } catch {
            try? FileManager.default.removeItem(at: stagingRoot)
            throw error
        }
    }

    /// Launches a detached atomic swap-and-relaunch script, then signals the host app to quit cleanly.
    public func launchSwapHelperAndPrepareQuit(stagedAppURL: URL) throws {
        let stagingRoot = stagedAppURL.deletingLastPathComponent().deletingLastPathComponent()
        let scriptURL = stagingRoot.appendingPathComponent("apply_update.sh")
        let pid = ProcessInfo.processInfo.processIdentifier
        let targetAppPath = bundleURL.path
        let stagedAppPath = stagedAppURL.path
        let backupAppPath = targetAppPath + ".folded-backup-\(pid)"

        let script = """
        #!/bin/zsh
        set -euo pipefail
        trap '' HUP
        OLD_PID="\(pid)"
        STAGED="\(Self.shellEscape(stagedAppPath))"
        TARGET="\(Self.shellEscape(targetAppPath))"
        BACKUP="\(Self.shellEscape(backupAppPath))"
        STAGING_ROOT="\(Self.shellEscape(stagingRoot.path))"

        # Wait up to 8s for Folded Cloud to exit cleanly
        for _ in {1..80}; do
          if ! kill -0 "$OLD_PID" 2>/dev/null; then
            break
          fi
          sleep 0.1
        done

        # Escalate if the old process is still lingering so we NEVER swap under a live process
        if kill -0 "$OLD_PID" 2>/dev/null; then
          kill -TERM "$OLD_PID" 2>/dev/null || true
          for _ in {1..20}; do
            if ! kill -0 "$OLD_PID" 2>/dev/null; then
              break
            fi
            sleep 0.1
          done
        fi
        if kill -0 "$OLD_PID" 2>/dev/null; then
          kill -KILL "$OLD_PID" 2>/dev/null || true
          sleep 0.3
        fi

        # Atomic rollback-safe swap
        rm -rf "$BACKUP"
        if [ -d "$TARGET" ]; then
          mv "$TARGET" "$BACKUP"
        fi
        if mv "$STAGED" "$TARGET"; then
          rm -rf "$BACKUP"
          /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
          /usr/bin/open "$TARGET"
        else
          # Roll back on failure so user is NEVER left without the app
          if [ -d "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET"
          fi
        fi
        rm -rf "$STAGING_ROOT"
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [scriptURL.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    // MARK: - Helpers

    private func downloadFileWithProgress(
        from url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var req = URLRequest(url: url)
        req.setValue("FoldedCloud/\(currentVersion.description) (macOS)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AppUpdaterError.httpStatus(http.statusCode)
        }
        let total = max(expectedBytes, response.expectedContentLength)
        FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(262_144)
        var downloaded: Int64 = 0
        var lastReported = -1.0

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 262_144 {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if total > 0 {
                    let frac = min(1.0, Double(downloaded) / Double(total))
                    if frac - lastReported >= 0.02 {
                        lastReported = frac
                        onProgress(frac)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            downloaded += Int64(buffer.count)
        }
        try handle.synchronize()
        onProgress(1.0)
    }

    private func runProcess(_ executable: String, arguments: [String]) async throws -> Bool {
        try await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = arguments
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        }.value
    }

    private static func shellEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }
}

