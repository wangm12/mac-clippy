import Foundation
import MacClippyCore

extension MacClippyRuntime {
    func projectedSearchEntries(
        _ matches: [MacClippyHistoryMatch], context: MacClippyHistoryStructuredPageContext?,
        shouldCancel: () -> Bool
    ) throws -> [RecordID: MacClippyHistoryEntry] {
        let hits = matches.map { SearchHit(kind: .clipboardItem, id: $0.cursor.id, snippet: $0.snippet) }
        let ids = hits.map(\.id)
        guard !ids.isEmpty else { return [:] }
        let (metas, knownKinds) = try withStoreLock {
            let kinds = context?.needsKind == true ? try clipboardStore.contentKinds(for: ids) : [:]
            return (try clipboardStore.metas(for: ids), kinds)
        }
        let metasByID = Dictionary(uniqueKeysWithValues: metas.map { ($0.id, $0) })
        let matched: [(SearchHit, ClipboardItemMeta)]
        if let context {
            matched = try matchingStructuredHits(
                hits, metasByID: metasByID, limit: hits.count, query: context.query,
                needsKind: context.needsKind, knownKinds: knownKinds, shouldCancel: shouldCancel
            )
        } else {
            matched = hits.compactMap { hit in metasByID[hit.id].map { (hit, $0) } }
        }
        let entriesByID = try entries(for: matched.map(\.1), validateContentKind: true)
        var projected: [RecordID: MacClippyHistoryEntry] = [:]
        for (hit, meta) in matched {
            guard !shouldCancel() else { return [:] }
            guard let entry = entriesByID[hit.id],
                  context?.requestedKind == nil || entry.contentKind == context?.requestedKind else { continue }
            projected[hit.id] = historySearchEntry(hit, meta: meta, entry: entry)
        }
        return projected
    }

    func historySearchEntry(
        _ hit: SearchHit, meta: ClipboardItemMeta, entry: MacClippyHistoryEntry
    ) -> MacClippyHistoryEntry {
        MacClippyHistoryEntry(
            meta: meta, contentKind: entry.contentKind,
            preview: MacClippySearchQuery.displayText(fromFTSSnippet: hit.snippet),
            fileURLs: entry.fileURLs, imageDimensions: entry.imageDimensions,
            isRemoteClipboard: entry.isRemoteClipboard
        )
    }

    func historySearchScope(
        _ context: MacClippyHistoryStructuredPageContext,
        reusing cached: MacClippyHistorySearchScope?,
        shouldCancel: () -> Bool
    ) throws -> MacClippyHistorySearchScope {
        if let cached {
            try withStoreLock { try ensureHistorySearchScopeLocked(cached, query: context.query) }
            // Legacy app-name resolution can change without a database write.
            // Re-evaluate app clauses on a continuation. A changed candidate
            // set invalidates the cursor, including newly eligible records ahead of it.
            let resolvesAppName = context.query.clauses.contains { clause in
                if case .app = clause { return true }
                return false
            }
            if resolvesAppName {
                let ids = try matchingSearchRecordIDs(context, shouldCancel: shouldCancel)
                guard !shouldCancel() else { return cached }
                guard ids == cached.recordScope.recordIDs else { throw MacClippyHistoryPageError.searchIndexChanged }
                try withStoreLock { try ensureHistorySearchScopeLocked(cached, query: context.query) }
            }
            return cached
        }
        let revision = try withStoreLock { try clipboardStore.recordsRevision() }
        let ids = try matchingSearchRecordIDs(context, shouldCancel: shouldCancel)
        let scope = MacClippyHistorySearchScope(
            ownerID: searchScopeOwnerID, query: context.query, clipboardRevision: revision, recordIDs: ids
        )
        guard !shouldCancel() else { return scope }
        try withStoreLock { try ensureHistorySearchScopeLocked(scope, query: context.query) }
        return scope
    }

    func ensureHistorySearchScopeLocked(
        _ scope: MacClippyHistorySearchScope,
        query: MacClippySearchGrammar.Query
    ) throws {
        guard scope.ownerID == searchScopeOwnerID, scope.query == query,
              try clipboardStore.recordsRevision() == scope.clipboardRevision else {
            throw MacClippyHistoryPageError.searchIndexChanged
        }
    }

    func matchingSearchRecordIDs(
        _ context: MacClippyHistoryStructuredPageContext,
        shouldCancel: () -> Bool
    ) throws -> [RecordID] {
        let filter = metadataFilter(for: context.query, contentKind: context.requestedKind)
        let requiresURL = listRequiresURL(for: context.query)
        var ids: [RecordID] = []
        var afterID: RecordID?
        let pageSize = 512
        while !shouldCancel() {
            let page = try withStoreLock {
                try clipboardStore.matchingRecordIDs(
                    filter: filter, requiresURL: requiresURL, afterID: afterID, limit: pageSize,
                    sourceAppDisplayNameResolver: { MacClippySourceAppResolver.displayName(for: $0) }
                )
            }
            ids.append(contentsOf: page)
            guard page.count == pageSize, let lastID = page.last else { break }
            afterID = lastID
        }
        return shouldCancel() ? [] : ids
    }
}
