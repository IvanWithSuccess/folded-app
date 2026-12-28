import CoreFoundation
import Darwin
import Foundation

private enum DarwinNotifyNames {
    static let requestPosted = "com.folded.cloud.ipc.request"
    static let jobUpdated = "com.folded.cloud.ipc.updated"
}

// Disambiguate BSD flock(2) syscall from C `struct flock` in Darwin module
@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// 100% macOS App-Sandbox-compatible IPC client using the shared App Group SQLite WAL DB
/// + Darwin notifications for instant cross-process wakeup between `FoldedFileProvider.appex` and `FoldedCloud.app`.
public final class AppGroupIPCClient: Sendable {
    private let database: DatabaseManager
    private let hostLockURL: URL?

    public init(database: DatabaseManager, hostLockURL: URL? = nil) {
        self.database = database
        self.hostLockURL = hostLockURL
    }

    /// Instant (<0.1ms) kernel-verified check whether `FoldedCloud.app` is currently running.
    /// The Host holds `LOCK_EX` on `host_running.lock`; clients probe with non-blocking `LOCK_SH`
    /// so concurrent probes never contend with each other and macOS automatically releases the lock
    /// even if the Host crashes or is killed (`kill -9` / Xcode Stop).
    public var isHostRunning: Bool {
        guard let hostLockURL else { return true }
        let fd = Darwin.open(hostLockURL.path, O_RDONLY)
        if fd < 0 {
            return false
        }
        defer { Darwin.close(fd) }
        if posixFlock(fd, LOCK_SH | LOCK_NB) == 0 {
            _ = posixFlock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    public func send(
        _ request: IPCRequest,
        timeoutSeconds: Double = 600,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> IPCMessage {
        guard isHostRunning else {
            throw IPCError.hostNotRunning
        }

        let jobID = UUID().uuidString
        let data = try JSONEncoder().encode(request)
        guard let requestJSON = String(data: data, encoding: .utf8) else {
            throw IPCError.invalidResponse
        }

        try database.enqueueIPCJob(id: jobID, requestJSON: requestJSON)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(DarwinNotifyNames.requestPosted as CFString),
            nil,
            nil,
            true
        )

        defer {
            try? database.deleteIPCJob(id: jobID)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastReportedDone: Int64 = -1

        while Date() < deadline {
            try Task.checkCancellation()

            if !isHostRunning {
                throw IPCError.hostNotRunning
            }

            if let row = try database.fetchIPCJob(id: jobID) {
                if row.progressDone != lastReportedDone && row.progressTotal > 0 {
                    lastReportedDone = row.progressDone
                    onProgress?(row.progressDone, row.progressTotal)
                }

                switch row.status {
                case "done":
                    guard let respJSON = row.responseJSON,
                          let respData = respJSON.data(using: .utf8) else {
                        throw IPCError.invalidResponse
                    }
                    return try JSONDecoder().decode(IPCMessage.self, from: respData)
                case "failed":
                    throw IPCError.remoteError(row.errorMessage ?? L10n.tr("error.ipc.generic"))
                default:
                    break
                }
            }

            try await Task.sleep(for: .milliseconds(80))
        }

        throw IPCError.remoteError(L10n.tr("error.ipc.timeout"))
    }
}

/// 100% App-Sandbox-compatible IPC server hosted inside `FoldedCloud.app`.
public final class AppGroupIPCServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (IPCRequest, @escaping @Sendable (Int64, Int64) -> Void) async throws -> IPCMessage

    private let database: DatabaseManager
    private let hostLockURL: URL?
    private let handler: RequestHandler
    private let fdLock = NSLock()
    private var lockFD: Int32 = -1
    private var pollTask: Task<Void, Never>?
    private var isRegistered = false

    public init(database: DatabaseManager, hostLockURL: URL? = nil, handler: @escaping RequestHandler) {
        self.database = database
        self.hostLockURL = hostLockURL
        self.handler = handler
    }

    public func start() {
        stop()
        acquireHostLock()
        try? database.cleanupStaleIPCJobs(olderThanSeconds: 60)

        let observerPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: CFNotificationCallback = { _, observer, _, _, _ in
            guard let observer else { return }
            let server = Unmanaged<AppGroupIPCServer>.fromOpaque(observer).takeUnretainedValue()
            server.drainPendingJobs()
        }

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observerPtr,
            callback,
            DarwinNotifyNames.requestPosted as CFString,
            nil,
            .deliverImmediately
        )
        isRegistered = true

        // Lightweight safety poll (500ms) in case a Darwin notification was coalesced during launch
        // and to self-heal `host_running.lock` if a brief contention occurred at startup.
        pollTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                self?.ensureHostLock()
                self?.drainPendingJobs()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Re-acquires `host_running.lock` if not currently held (e.g. after a transient launch contention).
    public func ensureHostLock() {
        acquireHostLock(maxAttempts: 3)
    }

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        if isRegistered {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(DarwinNotifyNames.requestPosted as CFString),
                nil
            )
            isRegistered = false
        }
        releaseHostLock()
    }

    private func acquireHostLock(maxAttempts: Int = 20) {
        guard let hostLockURL else { return }
        fdLock.lock()
        if lockFD >= 0 {
            fdLock.unlock()
            return
        }
        fdLock.unlock()

        for attempt in 0..<max(1, maxAttempts) {
            let fd = Darwin.open(hostLockURL.path, O_CREAT | O_RDWR, 0o644)
            guard fd >= 0 else { return }

            if posixFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                fdLock.lock()
                if lockFD < 0 {
                    lockFD = fd
                    fdLock.unlock()
                } else {
                    fdLock.unlock()
                    _ = posixFlock(fd, LOCK_UN)
                    Darwin.close(fd)
                }
                return
            }

            let err = errno
            Darwin.close(fd)
            if (err == EWOULDBLOCK || err == EAGAIN) && attempt + 1 < maxAttempts {
                usleep(20_000) // 20ms retry so a microsecond LOCK_SH probe from Finder never defeats startup lock
                continue
            }
            return
        }
    }

    private func releaseHostLock() {
        fdLock.lock()
        defer { fdLock.unlock() }
        if lockFD >= 0 {
            _ = posixFlock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
            lockFD = -1
        }
    }

    private func drainPendingJobs() {
        guard let jobs = try? database.claimPendingIPCJobs(), !jobs.isEmpty else { return }
        for job in jobs {
            let db = self.database
            let reqHandler = self.handler
            Task.detached(priority: .userInitiated) {
                // Throttle SQLite IPC progress writes (~200ms) so fast downloads don't hammer SQLite write lock
                final class ProgressWriteGate: @unchecked Sendable {
                    private let lock = NSLock()
                    private var lastWriteAt: CFAbsoluteTime = 0
                    func shouldWrite(done: Int64, total: Int64) -> Bool {
                        lock.lock()
                        defer { lock.unlock() }
                        let now = CFAbsoluteTimeGetCurrent()
                        if (total > 0 && done >= total) || (now - lastWriteAt) >= 0.2 {
                            lastWriteAt = now
                            return true
                        }
                        return false
                    }
                }
                let progressGate = ProgressWriteGate()

                do {
                    guard let reqData = job.requestJSON.data(using: .utf8) else {
                        throw IPCError.invalidResponse
                    }
                    let request = try JSONDecoder().decode(IPCRequest.self, from: reqData)
                    let response = try await reqHandler(request) { done, total in
                        if progressGate.shouldWrite(done: done, total: total) {
                            try? db.updateIPCJobProgress(id: job.id, done: done, total: total)
                        }
                    }
                    let respData = try JSONEncoder().encode(response)
                    guard let respStr = String(data: respData, encoding: .utf8) else {
                        throw IPCError.invalidResponse
                    }
                    try db.completeIPCJob(id: job.id, responseJSON: respStr)
                } catch is CancellationError {
                    try? db.failIPCJob(id: job.id, errorMessage: L10n.tr("error.cancelled"))
                } catch {
                    try? db.failIPCJob(id: job.id, errorMessage: error.localizedDescription)
                }
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(DarwinNotifyNames.jobUpdated as CFString),
                    nil,
                    nil,
                    true
                )
            }
        }
    }

    deinit {
        stop()
    }
}
