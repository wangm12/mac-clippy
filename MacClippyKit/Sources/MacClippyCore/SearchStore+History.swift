import Foundation
import GRDB
import SQLite3

public struct MacClippyHistoryMatchCursor: Equatable, Sendable {
    let modifiedMilliseconds: Int64
    let lamport: Int64
    public let id: RecordID
}

public struct MacClippyHistoryMatch: Sendable {
    public let cursor: MacClippyHistoryMatchCursor
    public let snippet: String
}

public struct MacClippyHistoryMatchRequest: Sendable {
    let terms: [String]
    let eligible: MacClippySearchRecordScope?
    let before: MacClippyHistoryMatchCursor?
    let limit: Int

    public init(
        terms: [String], eligible: MacClippySearchRecordScope? = nil,
        before: MacClippyHistoryMatchCursor? = nil, limit: Int
    ) {
        self.terms = terms
        self.eligible = eligible
        self.before = before
        self.limit = limit
    }
}

private final class HistorySearchCancellation {
    let cancelled: () -> Bool

    init(_ cancelled: @escaping () -> Bool) {
        self.cancelled = cancelled
    }
}

extension MacClippySearchStore {
    /// The history keyset lives in the clipboard database. Read both WAL files on a private
    /// connection so even a substring miss can neither occupy the writer nor block capture.
    public func historyMatches(
        _ request: MacClippyHistoryMatchRequest, in clipboard: ClipboardStore, shouldCancel: () -> Bool
    ) throws -> [MacClippyHistoryMatch] {
        guard !request.terms.isEmpty, request.limit > 0,
              request.eligible?.recordIDs.isEmpty != true, !shouldCancel() else { return [] }
        let lease = try clipboard.database.beginIndependentReader()
        defer { lease.release() }
        let memoryHistory = try memoryHistorySource(in: clipboard)
        return try database.withIndependentReadOnlyConnection { connection in
            let history: SQL
            if let memoryHistory {
                history = memoryHistory
            } else {
                try connection.execute(sql: "ATTACH DATABASE ? AS history", arguments: [clipboard.database.url.path])
                history = "history.clipboard_records"
            }
            return try withoutActuallyEscaping(shouldCancel) { cancelled in
                let cancellation = HistorySearchCancellation(cancelled)
                return try withExtendedLifetime(cancellation) {
                    let context = Unmanaged.passUnretained(cancellation).toOpaque()
                    sqlite3_progress_handler(connection.sqliteConnection, 1_000, { pointer in
                        guard let pointer else { return 1 }
                        let cancellation = Unmanaged<HistorySearchCancellation>.fromOpaque(pointer)
                        return cancellation.takeUnretainedValue().cancelled() ? 1 : 0
                    }, context)
                    defer { sqlite3_progress_handler(connection.sqliteConnection, 0, nil, nil) }
                    do {
                        return try orderedHistoryMatches(request, history: history, on: connection)
                    } catch let error as DatabaseError where error.resultCode == .SQLITE_INTERRUPT && cancelled() {
                        return []
                    }
                }
            }
        }
    }

    private func memoryHistorySource(in clipboard: ClipboardStore) throws -> SQL? {
        guard database.isInMemoryDatabase || clipboard.database.isInMemoryDatabase else { return nil }
        // A private memory database cannot be attached by path. Finish this read before
        // entering the search connection, including when both stores share one queue.
        return try clipboard.database.queue.read { connection -> SQL in
            guard let metadata = try String.fetchOne(connection, sql: """
                SELECT json_group_array(json_array(id, modified, lamport)) FROM clipboard_records
                """) else { throw MacClippyStoreError.invalidStoredRecord }
            return """
                (SELECT value ->> 0 AS id, value ->> 1 AS modified, value ->> 2 AS lamport
                 FROM json_each(\(metadata)))
                """
        }
    }

    private func orderedHistoryMatches(
        _ request: MacClippyHistoryMatchRequest, history: SQL, on connection: Database
    ) throws -> [MacClippyHistoryMatch] {
        let ftsTerms = MacClippySearchQuery.ftsTerms(in: request.terms)
        let prefix = MacClippySearchQuery.ftsMatchQuery(from: ftsTerms)
        let infixTerms = MacClippySearchQuery.infixTerms(in: request.terms)
        let rows = try historyRows(
            for: request, history: history, on: connection,
            terms: historyTermPredicates(ftsTerms: ftsTerms, infixTerms: infixTerms, prefix: prefix),
            substringOnly: ftsTerms.isEmpty
        )
        guard !rows.isEmpty else { return [] }
        let rowIDs = rows.map { $0["search_rowid"] as Int64 }
        let snippets = try historySnippets(on: connection, rowIDs: rowIDs, prefix: prefix, infixTerms: infixTerms)
        return try rows.map { row in
            guard let id = RecordID(rawValue: row["id"]), let snippet = snippets[row["search_rowid"]] else {
                throw MacClippyStoreError.invalidStoredRecord
            }
            return MacClippyHistoryMatch(
                cursor: .init(modifiedMilliseconds: row["modified"], lamport: row["lamport"], id: id),
                snippet: snippet
            )
        }
    }

    private func historyRows(
        for request: MacClippyHistoryMatchRequest, history: SQL, on connection: Database,
        terms: [SQL], substringOnly: Bool
    ) throws -> [Row] {
        var filters: [SQL] = []
        if let cursor = request.before {
            filters.append("""
                (h.modified, h.lamport, h.id)
                    < (\(cursor.modifiedMilliseconds), \(cursor.lamport), \(cursor.id.rawValue))
                """)
        }
        if let scope = request.eligible {
            let json = try JSONEncoder().encode(scope.recordIDs.map(\.rawValue))
            filters.append("h.id IN (SELECT value FROM json_each(CAST(\(json) AS TEXT)))")
        }
        let recency: SQL = "h.modified DESC, h.lamport DESC, h.id DESC"
        let indexedLookup: SQL = """
            CROSS JOIN macclippy_search_keys k ON k.record_id = h.id
            CROSS JOIN macclippy_search_index f ON f.rowid = k.rowid
            """
        let clipboardKind: SQL = "k.kind = \(RecordKind.clipboardItem.rawValue)"
        let content = [clipboardKind] + terms
        func fetch(_ source: SQL, where conditions: [SQL]) throws -> [Row] {
            let selection: SQLRequest<Row> = """
                SELECT h.id, h.modified, h.lamport, k.rowid AS search_rowid
                FROM \(literal: source) WHERE \(literal: conditions.joined(separator: " AND "))
                ORDER BY \(literal: recency) LIMIT \(request.limit)
                """
            return try selection.fetchAll(connection)
        }
        if substringOnly, request.eligible == nil, request.limit <= 256 {
            // Frequent substrings fill a page near the head. Bound those random lookups
            // before switching a sparse or missing substring to a sequential FTS scan.
            let cursorFilter: SQL = filters.isEmpty ? "" : "WHERE \(literal: filters.joined(separator: " AND "))"
            let recent: SQL = """
                (SELECT h.id, h.modified, h.lamport FROM \(literal: history) h \(literal: cursorFilter)
                 ORDER BY \(literal: recency) LIMIT \(request.limit * 4)) h \(literal: indexedLookup)
                """
            let head = try fetch(recent, where: content)
            if head.count == request.limit { return head }
            let contentScan: SQL = """
                macclippy_search_index f
                CROSS JOIN macclippy_search_keys k ON k.rowid = f.rowid
                CROSS JOIN \(literal: history) h ON h.id = k.record_id
                """
            return try fetch(contentScan, where: content + filters)
        }
        return try fetch("\(literal: history) h \(literal: indexedLookup)", where: content + filters)
    }

    private func historyTermPredicates(ftsTerms: [String], infixTerms: [String], prefix: String) -> [SQL] {
        func indexedMatch(_ terms: String) -> SQL {
            "k.rowid IN (SELECT rowid FROM macclippy_search_index WHERE macclippy_search_index MATCH \(terms))"
        }
        func substrings(_ terms: [String]) -> [SQL] {
            MacClippySearchQuery.likePatterns(for: terms).map { "f.content LIKE \($0) ESCAPE '\\'" }
        }

        var predicates = substrings(MacClippySearchQuery.cjkTerms(in: infixTerms))
        guard !prefix.isEmpty else { return predicates }
        let asciiInfix = Set(infixTerms.filter { !MacClippySearchQuery.containsCJK($0) })
        guard !asciiInfix.isEmpty else { return predicates + [indexedMatch(prefix)] }
        var fallback = substrings(ftsTerms.filter(asciiInfix.contains))
        let required = MacClippySearchQuery.ftsMatchQuery(from: ftsTerms.filter { !asciiInfix.contains($0) })
        if !required.isEmpty { fallback.append(indexedMatch(required)) }
        predicates.append("(\(literal: indexedMatch(prefix)) OR (\(literal: fallback.joined(separator: " AND "))))")
        return predicates
    }

    private func historySnippets(
        on connection: Database, rowIDs: [Int64], prefix: String, infixTerms: [String]
    ) throws -> [Int64: String] {
        var snippets: [Int64: String] = [:]
        if !prefix.isEmpty {
            let request: SQLRequest<Row> = """
                SELECT rowid, snippet(macclippy_search_index, 2, char(30), char(31), '...', 12) AS excerpt
                FROM macclippy_search_index WHERE macclippy_search_index MATCH \(prefix) AND rowid IN \(rowIDs)
                """
            for row in try request.fetchAll(connection) { snippets[row["rowid"]] = row["excerpt"] as String }
        }
        let missing = rowIDs.filter { snippets[$0] == nil }
        if !missing.isEmpty {
            let request: SQLRequest<Row> = """
                SELECT rowid, content FROM macclippy_search_index WHERE rowid IN \(missing)
                """
            for row in try request.fetchAll(connection) {
                snippets[row["rowid"]] = Self.substringSnippet(row["content"], terms: infixTerms)
            }
        }
        return snippets
    }
}
