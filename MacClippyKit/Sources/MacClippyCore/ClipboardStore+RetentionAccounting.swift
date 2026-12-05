import Foundation
import GRDB

extension MacClippyClipboardStore {
    func unprotectedRecordCount(excluding protectedIDs: Set<RecordID>) throws -> Int {
        try database.queue.read { connection in
            guard var count = try Int.fetchOne(connection, sql: "SELECT COUNT(*) FROM clipboard_records") else {
                throw MacClippyStoreError.invalidStoredRecord
            }
            for batch in Self.idBatches(Array(protectedIDs)) {
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                guard let pinned = try Int.fetchOne(
                    connection, sql: "SELECT COUNT(*) FROM clipboard_records WHERE id IN (\(placeholders))",
                    arguments: StatementArguments(batch.map(\.rawValue))
                ) else { throw MacClippyStoreError.invalidStoredRecord }
                count -= pinned
            }
            return count
        }
    }

    public func verifiedRetentionFootprint(for id: RecordID) throws -> MacClippyStoredPayloadFootprint {
        guard let footprint = try retentionFootprints(for: [id], shouldContinue: { true }).first else {
            throw MacClippyStoreError.recordNotFound
        }
        return footprint
    }

    // Each bounded read snapshots the record and its representations together. Only legacy,
    // unverified rows need the authenticated body read to recover the primary blob ID.
    func retentionFootprints(
        for ids: [RecordID], shouldContinue: () -> Bool
    ) throws -> [MacClippyStoredPayloadFootprint] {
        var footprints: [MacClippyStoredPayloadFootprint] = []
        footprints.reserveCapacity(ids.count)
        for batch in Self.idBatches(ids) {
            guard shouldContinue() else { throw CancellationError() }
            let verified = try database.queue.read { connection in
                try verifiedFootprints(for: batch, on: connection)
            }
            for id in batch {
                guard shouldContinue() else { throw CancellationError() }
                try footprints.append(verified[id] ?? storageFootprint(for: id))
            }
        }
        return footprints
    }

    private func verifiedFootprints(
        for ids: [RecordID], on connection: Database
    ) throws -> [RecordID: MacClippyStoredPayloadFootprint] {
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let arguments = StatementArguments(ids.map(\.rawValue))
        let rows = try Row.fetchAll(connection, sql: """
            SELECT c.id, c.content_kind, c.primary_blob_id, OCTET_LENGTH(c.envelope) + (
                SELECT COALESCE(SUM(OCTET_LENGTH(r.payload)), 0)
                FROM clipboard_representations r WHERE r.record_id = c.id
            ) AS inline_bytes
            FROM clipboard_records c
            WHERE c.blob_references_verified = 1 AND c.id IN (\(placeholders))
            """, arguments: arguments)
        let references = try Row.fetchCursor(connection, sql: """
            SELECT DISTINCT record_id, blob_id FROM clipboard_representations
            WHERE blob_id IS NOT NULL AND record_id IN (\(placeholders))
            """, arguments: arguments)
        var blobIDsByRecord: [String: Set<String>] = [:]
        while let row = try references.next() {
            blobIDsByRecord[row["record_id"], default: []].insert(row["blob_id"])
        }
        var footprints: [RecordID: MacClippyStoredPayloadFootprint] = [:]
        for row in rows {
            guard let id = RecordID(rawValue: row["id"]),
                  let kind: String = row["content_kind"], MacClippyContentKind(rawValue: kind) != nil,
                  let bytes: Int = row["inline_bytes"] else { throw MacClippyStoreError.invalidStoredRecord }
            var blobIDs = blobIDsByRecord[id.rawValue] ?? []
            if let primaryBlobID: String = row["primary_blob_id"] { blobIDs.insert(primaryBlobID) }
            footprints[id] = MacClippyStoredPayloadFootprint(inlineBytes: bytes, blobIDs: blobIDs)
        }
        return footprints
    }
}
