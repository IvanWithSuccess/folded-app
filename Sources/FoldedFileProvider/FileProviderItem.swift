@preconcurrency import FileProvider
import FoldedCore
import Foundation
import UniformTypeIdentifiers

enum FPItemID {
    static func folder(_ id: String) -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier("folder:\(id)")
    }

    static func file(_ id: String) -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier("file:\(id)")
    }

    enum Parsed {
        case root
        case trash
        case workingSet
        case folder(String)
        case file(String)
        case unknown(String)
    }

    static func parse(_ identifier: NSFileProviderItemIdentifier) -> Parsed {
        if identifier == .rootContainer { return .root }
        if identifier == .trashContainer { return .trash }
        if identifier == .workingSet { return .workingSet }
        let raw = identifier.rawValue
        if raw.hasPrefix("folder:") {
            return .folder(String(raw.dropFirst(7)))
        }
        if raw.hasPrefix("file:") {
            return .file(String(raw.dropFirst(5)))
        }
        return .unknown(raw)
    }
}

final class FileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let creationDate: Date?
    let contentModificationDate: Date?
    let capabilities: NSFileProviderItemCapabilities
    let itemVersion: NSFileProviderItemVersion
    var contentPolicy: NSFileProviderContentPolicy {
        contentType == .folder ? .inherited : .downloadLazilyAndEvictOnRemoteUpdate
    }

    init(folder: FolderRecord) {
        self.itemIdentifier = FPItemID.folder(folder.id)
        if folder.deletedAt != nil {
            self.parentItemIdentifier = .trashContainer
        } else if let parentID = folder.parentID {
            self.parentItemIdentifier = FPItemID.folder(parentID)
        } else {
            self.parentItemIdentifier = .rootContainer
        }
        self.filename = SafePathValidator.sanitizeFileName(folder.name, fallback: "Folder")
        self.contentType = .folder
        self.documentSize = nil
        self.creationDate = Date(timeIntervalSince1970: TimeInterval(folder.createdAt))
        self.contentModificationDate = Date(timeIntervalSince1970: TimeInterval(folder.updatedAt))
        self.capabilities = [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting, .allowsEvicting]
        let metaVer = Data("v:\(folder.updatedAt):\(folder.changeSeq)".utf8)
        self.itemVersion = NSFileProviderItemVersion(contentVersion: metaVer, metadataVersion: metaVer)
        super.init()
    }

    init(file: FileRecord) {
        // Always expose the canonical version-family root ID (`versionOf ?? id`) so editing/versioning
        // a file in Finder or via a Mirror keeps the EXACT same NSFileProviderItemIdentifier.
        self.itemIdentifier = FPItemID.file(file.canonicalRootID)
        if file.deletedAt != nil {
            self.parentItemIdentifier = .trashContainer
        } else if let folderID = file.folderID {
            self.parentItemIdentifier = FPItemID.folder(folderID)
        } else {
            self.parentItemIdentifier = .rootContainer
        }
        self.filename = SafePathValidator.sanitizeFileName(file.name, fallback: "File")
        self.contentType = file.resolvedUTType
        self.documentSize = NSNumber(value: file.size)
        self.creationDate = Date(timeIntervalSince1970: TimeInterval(file.createdAt))
        self.contentModificationDate = Date(timeIntervalSince1970: TimeInterval(file.updatedAt))
        self.capabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting, .allowsEvicting]
        let contentVer = Data("c:\(file.versionNumber):\(file.sha256 ?? String(file.updatedAt))".utf8)
        let metaVer = Data("m:\(file.updatedAt):\(file.changeSeq)".utf8)
        self.itemVersion = NSFileProviderItemVersion(contentVersion: contentVer, metadataVersion: metaVer)
        super.init()
    }

    static func rootItem() -> FileProviderItem {
        FileProviderItem(specialIdentifier: .rootContainer, name: AppPaths.fileProviderDisplayName)
    }

    static func trashItem() -> FileProviderItem {
        FileProviderItem(specialIdentifier: .trashContainer, name: "Trash")
    }

    private init(specialIdentifier: NSFileProviderItemIdentifier, name: String) {
        self.itemIdentifier = specialIdentifier
        self.parentItemIdentifier = specialIdentifier
        self.filename = name
        self.contentType = .folder
        self.documentSize = nil
        self.creationDate = nil
        self.contentModificationDate = nil
        self.capabilities = [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating]
        let v = Data("root".utf8)
        self.itemVersion = NSFileProviderItemVersion(contentVersion: v, metadataVersion: v)
        super.init()
    }
}

