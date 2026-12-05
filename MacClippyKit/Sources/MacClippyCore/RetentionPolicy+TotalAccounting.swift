import Foundation

struct MacClippyTotalStorageAccounting {
    var totalBytes = 0
    var itemCount = 0
    var unprotectedItemCount = 0
    var imageBytes = 0
    var imageBlobIDs: Set<String> = []
    var unprotectedBlobReferences: [String: Int] = [:]
    var blobByteCounts: [String: Int] = [:]
    let protectedIDs: Set<RecordID>
    var revision: Int64

    mutating func add(
        _ footprint: MacClippyStoredPayloadFootprint, for id: RecordID, isImage: Bool, blobs: BlobStore
    ) throws {
        let unprotected = !protectedIDs.contains(id)
        if unprotected {
            unprotectedItemCount += 1
            Self.addTotalBytes(footprint.inlineBytes, to: &totalBytes)
        }
        for blobID in footprint.blobIDs {
            let bytes: Int
            if let cached = blobByteCounts[blobID] {
                bytes = cached
            } else {
                bytes = try blobs.byteSizeChecked(id: blobID)
                blobByteCounts[blobID] = bytes
            }
            if isImage, imageBlobIDs.insert(blobID).inserted {
                Self.addTotalBytes(bytes, to: &imageBytes)
            }
            if unprotected {
                let owners = unprotectedBlobReferences[blobID, default: 0]
                unprotectedBlobReferences[blobID] = owners + 1
                if owners == 0 { Self.addTotalBytes(bytes, to: &totalBytes) }
            }
        }
    }

    private static func addTotalBytes(_ bytes: Int, to total: inout Int) {
        let (sum, overflow) = total.addingReportingOverflow(bytes)
        total = overflow ? Int.max : sum
    }

    mutating func remove(_ footprint: MacClippyStoredPayloadFootprint) {
        unprotectedItemCount -= 1
        totalBytes = max(0, totalBytes - footprint.inlineBytes)
        for blobID in footprint.blobIDs {
            let owners = max(0, (unprotectedBlobReferences[blobID] ?? 0) - 1)
            unprotectedBlobReferences[blobID] = owners
            if owners == 0 {
                // A protected owner or read lease may still retain the file.
                // This budget counts only payload reachable from unprotected history.
                totalBytes = max(0, totalBytes - (blobByteCounts[blobID] ?? 0))
            }
        }
    }
}

extension MacClippyRetentionPolicy {
    /// Uses the same footprint and shared-blob ownership rules as automatic retention.
    public static func libraryPayloadUsage(
        store: ClipboardStore, blobs: BlobStore, protectedIDsProvider: @escaping () throws -> Set<RecordID>
    ) throws -> MacClippyLibraryPayloadUsage? {
        let accounting = try totalStorageAccounting(
            store: store, blobs: blobs, protectedIDs: [], protectedIDsProvider: protectedIDsProvider,
            includeLibraryUsage: true, shouldContinue: { true }
        )
        return accounting.map {
            MacClippyLibraryPayloadUsage(
                itemCount: $0.itemCount, imageBytes: Int64($0.imageBytes),
                unprotectedHistory: .init(itemCount: $0.unprotectedItemCount, payloadBytes: Int64($0.totalBytes))
            )
        }
    }

    static func totalStorageAccounting(
        store: ClipboardStore,
        blobs: BlobStore,
        protectedIDs: Set<RecordID>,
        protectedIDsProvider: (() throws -> Set<RecordID>)?,
        includeLibraryUsage: Bool = false,
        shouldContinue: @escaping () -> Bool
    ) throws -> MacClippyTotalStorageAccounting? {
        // Writers must not turn an inconsistent scan into a destructive budget.
        // Defer to the next maintenance run if a stable snapshot cannot be obtained.
        for _ in 0..<3 {
            guard shouldContinue() else { return nil }
            let currentProtected = try protectedIDsProvider?() ?? protectedIDs
            let revision = try store.recordsRevision()
            var accounting = MacClippyTotalStorageAccounting(protectedIDs: currentProtected, revision: revision)
            do {
                try scanTotalStorageAccounting(
                    store: store, blobs: blobs, accounting: &accounting, includeLibraryUsage: includeLibraryUsage,
                    shouldContinue: shouldContinue
                )
            } catch MacClippyStoreError.recordNotFound {
                guard try store.recordsRevision() != revision else { throw MacClippyStoreError.recordNotFound }
                continue
            } catch MacClippyBlobError.missingBlob {
                guard try store.recordsRevision() != revision else { throw MacClippyBlobError.missingBlob }
                continue
            } catch is CancellationError {
                return nil
            }
            guard shouldContinue() else { return nil }
            let latestProtected = try protectedIDsProvider?() ?? protectedIDs
            if try store.recordsRevision() == revision, latestProtected == currentProtected {
                return accounting
            }
        }
        return nil
    }

    private static func scanTotalStorageAccounting(
        store: ClipboardStore,
        blobs: BlobStore,
        accounting: inout MacClippyTotalStorageAccounting,
        includeLibraryUsage: Bool,
        shouldContinue: @escaping () -> Bool
    ) throws {
        var cursor: RecordID?
        while shouldContinue() {
            let page = try store.matchingRecordIDs(filter: .init(), afterID: cursor, limit: metadataPageSize)
            let imageIDs = includeLibraryUsage
                ? try Set(store.contentKinds(for: page).compactMap { $0.value == .image ? $0.key : nil })
                : []
            let ids = page.filter { !accounting.protectedIDs.contains($0) || imageIDs.contains($0) }
            let footprints = try store.retentionFootprints(for: ids, shouldContinue: shouldContinue)
            accounting.itemCount += page.count
            for (id, footprint) in zip(ids, footprints) {
                guard shouldContinue() else { return }
                try accounting.add(footprint, for: id, isImage: imageIDs.contains(id), blobs: blobs)
            }
            guard page.count == metadataPageSize, let last = page.last else { return }
            cursor = last
        }
    }
}
