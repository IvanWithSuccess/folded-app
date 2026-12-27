import CoreSpotlight
import FoldedCore
import Foundation
import UniformTypeIdentifiers

public actor SpotlightIndexer {
    private let domainIdentifier = "com.folded.cloud.items"

    public init() {}

    public func indexFile(_ file: FileRecord, extractedText: String? = nil) async {
        guard file.deletedAt == nil, file.isCurrentVersion else {
            await removeItem(id: "file:\(file.id)")
            return
        }

        let attributeSet = CSSearchableItemAttributeSet(contentType: file.resolvedUTType)
        attributeSet.title = file.name
        attributeSet.displayName = file.name
        attributeSet.fileSize = NSNumber(value: file.size)
        attributeSet.contentModificationDate = Date(timeIntervalSince1970: TimeInterval(file.updatedAt))
        attributeSet.contentCreationDate = Date(timeIntervalSince1970: TimeInterval(file.createdAt))
        if let extractedText, !extractedText.isEmpty {
            attributeSet.textContent = String(extractedText.prefix(20_000))
        }

        let item = CSSearchableItem(
            uniqueIdentifier: "file:\(file.id)",
            domainIdentifier: domainIdentifier,
            attributeSet: attributeSet
        )
        try? await CSSearchableIndex.default().indexSearchableItems([item])
    }

    public func removeItem(id: String) async {
        try? await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [id])
    }

    public func purgeAll() async {
        try? await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domainIdentifier])
    }
}

