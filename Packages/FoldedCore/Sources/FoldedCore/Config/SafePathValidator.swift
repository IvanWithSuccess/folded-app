import Foundation

public enum MirrorPathValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyPath
    case symbolicLinkNotAllowed
    case protectedSystemLocation(String)
    case overlapsAppInternalData
    case overlapsCloudStorage
    case overlapsExistingMirror(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "Не выбран путь к локальной папке."
        case .symbolicLinkNotAllowed:
            return "Нельзя использовать символическую ссылку в качестве папки зеркала."
        case .protectedSystemLocation(let path):
            return "Нельзя зеркалировать системную или корневую папку «\(path)». Выберите конкретную рабочую папку (например, внутри «Документы» или «Рабочий стол»)."
        case .overlapsAppInternalData:
            return "Нельзя зеркалировать служебный каталог Folded Cloud — это вызовет бесконечный цикл синхронизации."
        case .overlapsCloudStorage:
            return "Нельзя зеркалировать папку виртуальных облачных дисков (CloudStorage / Folded Cloud / iCloud Drive) — это вызовет бесконечный цикл синхронизации."
        case .overlapsExistingMirror(let existing):
            return "Выбранная папка пересекается с уже настроенным зеркалом «\(URL(fileURLWithPath: existing).lastPathComponent)»."
        }
    }
}

/// Centralized filesystem path sanitization, symlink protection, IPC confinement, and mirror-root policy.
public enum SafePathValidator {
    public static let maxFileNameUTF8Bytes = 240

    /// Sanitizes an arbitrary filename (from Telegram, manifests, or Finder) so it can NEVER represent
    /// `.` or `..`, contain path separators (`/`, `\`), macOS HFS colon (`:`), NUL (`\0`), or control chars,
    /// nor exceed APFS/HFS+ filename byte limits.
    public static func sanitizeFileName(_ raw: String, fallback: String = "File") -> String {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for s in raw.unicodeScalars {
            // Strip NUL and ASCII C0/DEL control characters
            if s.value < 0x20 || s.value == 0x7F {
                continue
            }
            if s == "/" || s == "\\" || s == ":" {
                scalars.append("_")
            } else {
                scalars.append(s)
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallback
        }

        // Prevent dot-only names like "..." that can confuse tools/shells
        if cleaned.allSatisfy({ $0 == "." }) {
            return fallback
        }

        // Cap UTF-8 byte length while preserving file extension
        if cleaned.utf8.count <= maxFileNameUTF8Bytes {
            return cleaned
        }

        let ns = cleaned as NSString
        let ext = ns.pathExtension
        let extWithDot = (!ext.isEmpty && ext.utf8.count <= 24) ? ".\(ext)" : ""
        let stem = extWithDot.isEmpty ? cleaned : ns.deletingPathExtension
        let budget = max(16, maxFileNameUTF8Bytes - extWithDot.utf8.count)
        var result = ""
        var usedBytes = 0
        for ch in stem {
            let len = String(ch).utf8.count
            if usedBytes + len > budget { break }
            result.append(ch)
            usedBytes += len
        }
        let final = result.trimmingCharacters(in: .whitespacesAndNewlines) + extWithDot
        return final.isEmpty ? fallback : final
    }

    /// Produces a guaranteed path-safe single filename component from an arbitrary record identifier
    /// (blocking `../../etc/passwd` injection via tampered manifests).
    public static func safeIdentifierComponent(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        if !raw.isEmpty,
           raw.count <= 96,
           raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return raw
        }
        // Deterministically map any unsafe/arbitrary ID into a safe hex digest
        var hash: UInt64 = 14695981039346656037
        for b in raw.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        return String(format: "id-%016llx", hash)
    }

    /// Returns true if `path` itself is a symbolic link (without following it).
    public static func isSymbolicLink(atPath path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileType = attrs[.type] as? FileAttributeType else {
            return false
        }
        return fileType == .typeSymbolicLink
    }

    /// Resolves `relativePath` strictly inside `root`, rejecting:
    /// - absolute paths, empty paths, NUL bytes, control chars
    /// - `.` or `..` traversal segments
    /// - any existing symlink along the path (either intermediate directories or target file)
    /// - any canonical path escaping `root`
    public static func safeChildURL(root: URL, relativePath: String) -> URL? {
        guard !relativePath.isEmpty else { return nil }
        guard !relativePath.hasPrefix("/") else { return nil }
        if relativePath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return nil
        }

        let rawComponents = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawComponents.isEmpty else { return nil }

        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"

        var currentURL = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
        for (idx, comp) in rawComponents.enumerated() {
            guard !comp.isEmpty, comp != ".", comp != "..", !comp.contains("\\") else {
                return nil
            }
            let isLast = (idx == rawComponents.count - 1)
            currentURL = currentURL.appendingPathComponent(comp, isDirectory: !isLast)

            // Reject symlinks at ANY segment (prevents symlink planting attacks inside mirrored folders)
            if isSymbolicLink(atPath: currentURL.path) {
                return nil
            }
            if FileManager.default.fileExists(atPath: currentURL.path) {
                let resolved = currentURL.standardizedFileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(rootPrefix) else {
                    return nil
                }
            }
        }

        let finalPath = currentURL.standardizedFileURL.path
        guard finalPath.hasPrefix(rootPrefix) else {
            return nil
        }
        return currentURL
    }

    /// Verifies that `candidatePath` resides strictly inside `directory` (confines sandboxed IPC paths to `tempDirectory`).
    public static func isPathInside(directory: URL, candidatePath: String) -> Bool {
        guard !candidatePath.isEmpty else { return false }
        if candidatePath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return false
        }
        if isSymbolicLink(atPath: candidatePath) {
            return false
        }

        let canonicalDir = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = canonicalDir.hasSuffix("/") ? canonicalDir : canonicalDir + "/"

        let candidateURL = URL(fileURLWithPath: candidatePath)
        let resolvedParent = candidateURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        let normalizedParent = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"
        let fileName = candidateURL.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else { return false }

        let finalResolved = normalizedParent + fileName
        guard finalResolved.hasPrefix(prefix) else { return false }

        if FileManager.default.fileExists(atPath: candidatePath) {
            let fullResolved = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
            return fullResolved.hasPrefix(prefix)
        }
        return true
    }
}

/// Prevents dangerous or recursive mirror configurations (system roots, Home dir, CloudStorage, App Group, overlapping mirrors).
public enum MirrorPathGuard {
    private static let forbiddenSystemRoots: Set<String> = [
        "/", "/System", "/Library", "/Applications", "/Users", "/Volumes",
        "/usr", "/bin", "/sbin", "/etc", "/var", "/private", "/dev", "/tmp",
        "/private/etc", "/private/var", "/private/tmp", "/cores", "/opt"
    ]

    public static func validateMirrorLocalURL(
        _ localURL: URL,
        appRootDirectory: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        existingMirrorPaths: [String] = []
    ) -> MirrorPathValidationError? {
        let rawPath = localURL.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty else { return .emptyPath }

        if SafePathValidator.isSymbolicLink(atPath: rawPath) {
            return .symbolicLinkNotAllowed
        }

        let canonical = canonicalize(localURL)
        let homeCanonical = canonicalize(homeDirectory)
        let appRootCanonical = canonicalize(appRootDirectory)
        let userLibraryCanonical = homeCanonical + "/Library"
        let cloudStorageCanonical = userLibraryCanonical + "/CloudStorage"

        if forbiddenSystemRoots.contains(canonical) || canonical == homeCanonical || canonical == userLibraryCanonical {
            return .protectedSystemLocation(canonical)
        }
        // Block anything inside /System, /usr, /bin, /sbin, /dev, /private/etc
        for restrictedPrefix in ["/System/", "/usr/", "/bin/", "/sbin/", "/dev/", "/private/etc/"] {
            if canonical.hasPrefix(restrictedPrefix) {
                return .protectedSystemLocation(canonical)
            }
        }

        // Block CloudStorage (Folded Cloud / iCloud Drive / Google Drive File Provider mounts)
        if pathsOverlap(canonical, cloudStorageCanonical) {
            return .overlapsCloudStorage
        }

        // Block Folded Cloud's own App Group / database / TDLib / cache directory
        if pathsOverlap(canonical, appRootCanonical) {
            return .overlapsAppInternalData
        }

        // Block nesting inside or enclosing an already-configured mirror
        for existing in existingMirrorPaths {
            let existingCanonical = canonicalize(URL(fileURLWithPath: existing))
            if pathsOverlap(canonical, existingCanonical) {
                return .overlapsExistingMirror(existing)
            }
        }

        return nil
    }

    private static func canonicalize(_ url: URL) -> String {
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        return (p.count > 1 && p.hasSuffix("/")) ? String(p.dropLast()) : p
    }

    private static func pathsOverlap(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let aPrefix = a.hasSuffix("/") ? a : a + "/"
        let bPrefix = b.hasSuffix("/") ? b : b + "/"
        return a.hasPrefix(bPrefix) || b.hasPrefix(aPrefix)
    }
}

