import AppKit
@preconcurrency import FileProvider
import FoldedCore
import Foundation

public enum FileProviderStatus: Equatable, Sendable {
    case enabled
    case needsUserApproval
    case notRegistered
}

public actor FileProviderRegistrar {
    public let domain: NSFileProviderDomain
    private var coalescedSignalTask: Task<Void, Never>?

    public init() {
        self.domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(AppPaths.fileProviderDomainID),
            displayName: AppPaths.fileProviderDisplayName
        )
    }

    public func registerDomain() async throws {
        try await NSFileProviderManager.add(domain)
        if let manager = NSFileProviderManager(for: domain) {
            try? await manager.reconnect()
            try? await manager.signalEnumerator(for: .workingSet)
            try? await manager.signalEnumerator(for: .rootContainer)
        }
    }

    /// Cleanly resets the File Provider domain so any stuck FPFS disk-import / throttling state is wiped.
    public func resetAndRegisterDomain() async throws {
        try? await NSFileProviderManager.remove(domain)
        try? await Task.sleep(for: .milliseconds(350))
        try await NSFileProviderManager.add(domain)
        if let manager = NSFileProviderManager(for: domain) {
            try? await manager.reconnect()
            try? await manager.signalEnumerator(for: .workingSet)
            try? await manager.signalEnumerator(for: .rootContainer)
        }
    }

    /// Temporarily disconnects the Finder domain with a native banner (Google Drive style)
    /// when the host app is closed or logged out, preventing futile download attempts in Finder.
    public func disconnectDomain(
        reason: String = AppPaths.hostDisconnectedReason,
        temporary: Bool = true
    ) async {
        coalescedSignalTask?.cancel()
        coalescedSignalTask = nil
        guard let manager = NSFileProviderManager(for: domain) else { return }
        let options: NSFileProviderManager.DisconnectionOptions = temporary ? .temporary : []
        try? await manager.disconnect(reason: reason, options: options)
    }

    /// Reconnects the Finder domain when the host app is running and authenticated,
    /// immediately clearing the disconnected banner in Finder.
    public func reconnectDomain() async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.reconnect()
        try? await manager.signalEnumerator(for: .workingSet)
        try? await manager.signalEnumerator(for: .rootContainer)
    }

    /// Reconnects the Finder domain if it is currently marked disconnected.
    public func ensureConnected() async {
        guard let domains = try? await NSFileProviderManager.domains(),
              let found = domains.first(where: { $0.identifier == domain.identifier }),
              found.userEnabled,
              found.isDisconnected else {
            return
        }
        await reconnectDomain()
    }

    public func unregisterDomain() async {
        coalescedSignalTask?.cancel()
        coalescedSignalTask = nil
        try? await NSFileProviderManager.remove(domain)
    }

    public func signalChanges(in container: NSFileProviderItemIdentifier = .workingSet) async {
        coalescedSignalTask?.cancel()
        coalescedSignalTask = nil
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.signalEnumerator(for: container)
        if container != .rootContainer {
            try? await manager.signalEnumerator(for: .rootContainer)
        }
    }

    /// Coalesced Finder signal for high-volume background / mirror batches so `fileproviderd`
    /// wakes up once per burst instead of hundreds of times in a row.
    public func scheduleSignalChanges(debounceMilliseconds: Int = 450) {
        coalescedSignalTask?.cancel()
        coalescedSignalTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
            guard !Task.isCancelled, let self else { return }
            await self.signalChanges()
        }
    }

    /// Signals Finder to refresh working set & root without triggering a destructive FPFS disk reimport.
    public func reimportRoot() async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.signalEnumerator(for: .workingSet)
        try? await manager.signalEnumerator(for: .rootContainer)
    }

    public func checkStatus() async -> FileProviderStatus {
        guard let domains = try? await NSFileProviderManager.domains(),
              let found = domains.first(where: { $0.identifier == domain.identifier }) else {
            return .notRegistered
        }
        return found.userEnabled ? .enabled : .needsUserApproval
    }

    public func revealInFinder() async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        if let url = try? await manager.getUserVisibleURL(for: .rootContainer) {
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                NSWorkspace.shared.open(url)
            }
        }
    }

    public func revealFolderInFinder(folderID: String) async {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        let identifier = NSFileProviderItemIdentifier("folder:\(folderID)")
        if let url = try? await manager.getUserVisibleURL(for: identifier) {
            await MainActor.run {
                NSWorkspace.shared.open(url)
            }
        } else {
            await revealInFinder()
        }
    }

    public func openSystemSettingsForExtensions() async {
        await MainActor.run {
            let candidates = [
                "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
                "x-apple.systempreferences:com.apple.ExtensionsPreferences"
            ]
            for str in candidates {
                if let url = URL(string: str), NSWorkspace.shared.open(url) {
                    return
                }
            }
        }
    }
}
