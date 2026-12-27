import Foundation

/// Deterministic non-destructive 3-way reconciliation decision for a single relative path
/// in a Folder Mirror (`Mac ↔ Cloud` or `Mac → Cloud`).
///
/// Key invariants (formally verified in `FormalVerification/FoldedProofs/TwoWayMirror.lean`):
/// 1. **Additive / Non-destructive sync**: NEVER deletes local or cloud files!
/// 2. **Upload-only safety**: `.uploadOnly` NEVER writes to or modifies the local disk.
/// 3. **Zero-copy reconnect**: Identical SHA-256 on both sides always yields `.inSync`.
/// 4. **Zero-loss conflict resolution**: Concurrent edits on two independent Macs preserve
///    BOTH versions (saving a conflict copy alongside the synced file).
public enum MirrorReconcileAction: Sendable, Equatable {
    /// Both sides match (or no action required under the selected sync mode).
    case inSync
    /// Upload local file to cloud (creating a new version if `keepHistory` is enabled).
    case uploadLocal
    /// Download cloud file to local disk (updating fingerprint & suppressing echo FSEvents).
    case downloadCloud
    /// Both local and cloud diverged concurrently: save local copy under a conflict filename,
    /// then download the cloud file (or upload local if local is newer and cloud SHA is unknown).
    case conflictKeepBothDownloadCloud
}

public enum MirrorReconciler {
    /// Computes the exact reconciliation action for a relative file path given:
    /// - `syncMode`: `.twoWay` or `.uploadOnly`
    /// - `localSHA`: SHA-256 of the local file (`nil` if absent on local disk)
    /// - `cloudSHA`: SHA-256 of the current cloud file (`nil` if absent in cloud or legacy/unknown)
    /// - `cloudExists`: whether an active file exists in cloud at this relative path
    /// - `lastSyncedSHA`: last SHA-256 recorded when this Mac synced this path (`nil` if never synced)
    public static func decide(
        syncMode: MirrorSyncMode,
        localSHA: String?,
        cloudExists: Bool,
        cloudSHA: String?,
        lastSyncedSHA: String?
    ) -> MirrorReconcileAction {
        switch (localSHA, cloudExists) {
        case (nil, false):
            return .inSync

        case (nil, true):
            // File exists only in cloud:
            // - In `.uploadOnly`, never write to local disk.
            // - In `.twoWay`, preserve non-destructive policy (NEVER delete cloud copy), AND do NOT
            //   resurrect a file that this Mac already synced and the user intentionally deleted locally!
            //   Only download if the file is genuinely new to this Mac (`lastSyncedSHA == nil`)
            //   or was updated to a newer version in the cloud (`cloudSHA != lastSyncedSHA`).
            guard syncMode == .twoWay else { return .inSync }
            if let base = lastSyncedSHA?.lowercased(), !base.isEmpty {
                if let cSHA = cloudSHA?.lowercased(), !cSHA.isEmpty {
                    return cSHA == base ? .inSync : .downloadCloud
                }
                return .inSync
            }
            return .downloadCloud

        case (.some, false):
            // File exists only locally: upload to cloud.
            return .uploadLocal

        case (.some(let lSHA), true):
            // Both sides exist!
            if let cSHA = cloudSHA, !cSHA.isEmpty {
                // Exact content match -> already synchronized (instant reconnect!)
                if lSHA.lowercased() == cSHA.lowercased() {
                    return .inSync
                }
                if syncMode == .uploadOnly {
                    return .uploadLocal
                }
                // 3-way check against last synced SHA-256:
                if let base = lastSyncedSHA?.lowercased(), !base.isEmpty {
                    let localChanged = (lSHA.lowercased() != base)
                    let cloudChanged = (cSHA.lowercased() != base)
                    if !localChanged && cloudChanged {
                        // Only cloud changed (e.g. edited on another Mac) -> clean fast-forward download
                        return .downloadCloud
                    }
                    if localChanged && !cloudChanged {
                        // Only local changed -> clean fast-forward upload
                        return .uploadLocal
                    }
                }
                // Both diverged concurrently (or first-time linking of two different files with same name)
                // -> NEVER lose data: preserve local copy as conflict file and pull cloud version.
                return .conflictKeepBothDownloadCloud
            } else {
                // Legacy/external cloud file without stored SHA-256
                if let base = lastSyncedSHA?.lowercased(), !base.isEmpty, lSHA.lowercased() == base {
                    return .inSync
                }
                return syncMode == .uploadOnly ? .uploadLocal : .conflictKeepBothDownloadCloud
            }
        }
    }

    /// Generates a Finder-friendly conflict copy filename preserving the original extension,
    /// e.g. `report.pdf` -> `report (конфликт 26.12 23-40).pdf`.
    public static func makeConflictFileName(originalName: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH-mm-ss"
        let stamp = formatter.string(from: date)

        let ns = originalName as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        let conflictWord = L10n.tr("filename.conflictWord")
        if ext.isEmpty {
            return "\(originalName) (\(conflictWord) \(stamp))"
        }
        return "\(stem) (\(conflictWord) \(stamp)).\(ext)"
    }
}

