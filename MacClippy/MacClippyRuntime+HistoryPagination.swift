import Foundation

import MacClippyCore
import MacClippyPlatform

extension MacClippyRuntime {
    /// Loads one bounded page of History and returns only the continuation
    /// needed for the next page. The existing `history(limit:query:)` API is
    /// intentionally left unchanged for callers that need a single bounded
    /// result; the Dock uses this page API to extend its carousel lazily.
    func historyPage(
        limit: Int,
        query: String,
        pageToken: MacClippyHistoryPageToken? = nil,
        shouldCancel: () -> Bool = { false }
    ) throws -> MacClippyHistoryPage {
        let pageLimit = min(max(limit, 0), 128)
        guard pageLimit > 0 else {
            return MacClippyHistoryPage(items: [], nextPageToken: nil)
        }

        return try measureDiagnosticMetric("search_history_page") {
            try historyPageLocked(
                limit: pageLimit,
                query: query,
                pageToken: pageToken,
                shouldCancel: shouldCancel
            )
        }
    }

    private func historyPageLocked(
        limit: Int,
        query: String,
        pageToken: MacClippyHistoryPageToken?,
        shouldCancel: () -> Bool
    ) throws -> MacClippyHistoryPage {
        guard !shouldCancel() else {
            return MacClippyHistoryPage(items: [], nextPageToken: nil)
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            return try historyPageForEmptyQuery(
                limit: limit,
                before: pageToken?.historyCursor,
                shouldCancel: shouldCancel
            )
        }

        let parsed = MacClippySearchGrammar.parse(trimmedQuery)
        guard parsed.hasStructuredClauses else {
            return try historyPageForSearch(
                query: parsed, context: nil,
                limit: limit,
                pageToken: pageToken,
                shouldCancel: shouldCancel
            )
        }
        return try historyPageForStructuredQuery(
            parsed,
            limit: limit,
            pageToken: pageToken,
            shouldCancel: shouldCancel
        )
    }

    private func historyPageForStructuredQuery(
        _ parsed: MacClippySearchGrammar.Query,
        limit: Int,
        pageToken: MacClippyHistoryPageToken?,
        shouldCancel: () -> Bool
    ) throws -> MacClippyHistoryPage {
        let needsKind = parsed.clauses.contains {
            if case .type = $0 { return true }
            return false
        }
        let requestedKinds = parsed.clauses.compactMap { clause -> MacClippyContentKind? in
            if case let .type(kind) = clause { return kind }
            return nil
        }
        if Set(requestedKinds).count > 1 {
            return MacClippyHistoryPage(items: [], nextPageToken: nil)
        }
        let context = MacClippyHistoryStructuredPageContext(
            query: parsed,
            limit: limit,
            needsKind: needsKind,
            requestedKind: requestedKinds.first
        )
        if parsed.isStructuredOnly {
            return try historyPageForStructuredOnlyQuery(
                context,
                before: pageToken?.historyCursor,
                shouldCancel: shouldCancel
            )
        }
        return try historyPageForSearch(
            query: parsed, context: context, limit: limit,
            pageToken: pageToken,
            shouldCancel: shouldCancel
        )
    }

    private func historyPageForEmptyQuery(
        limit: Int,
        before: MacClippyClipboardHistoryCursor?,
        shouldCancel: () -> Bool
    ) throws -> MacClippyHistoryPage {
        var cursor = before
        var items: [MacClippyHistoryEntry] = []
        items.reserveCapacity(limit)

        while items.count < limit {
            guard !shouldCancel() else {
                return MacClippyHistoryPage(items: [], nextPageToken: nil)
            }
            let batchLimit = max(1, limit - items.count + 1)
            let metas = try withStoreLock {
                try clipboardStore.list(limit: batchLimit, before: cursor)
            }
            guard !metas.isEmpty else { break }

            // Decode the bounded page after releasing the global store lock.
            // A concurrent capture can remove or replace one record; entries()
            // already treats missing/corrupt envelopes as an isolated card
            // failure and infrastructure errors remain throwable.
            let entriesByID = try entries(for: metas, validateContentKind: true)
            for (index, meta) in metas.enumerated() {
                guard !shouldCancel() else {
                    return MacClippyHistoryPage(items: [], nextPageToken: nil)
                }
                guard let entry = entriesByID[meta.id] else { continue }
                items.append(entry)
                guard items.count == limit else { continue }

                let hasMoreInBatch = index + 1 < metas.count || metas.count == batchLimit
                return MacClippyHistoryPage(
                    items: items,
                    nextPageToken: hasMoreInBatch
                        ? .historyCursor(historyCursor(for: meta))
                        : nil
                )
            }

            guard metas.count == batchLimit, let last = metas.last else { break }
            cursor = historyCursor(for: last)
        }

        return MacClippyHistoryPage(items: items, nextPageToken: nil)
    }

    private func historyPageForStructuredOnlyQuery(
        _ context: MacClippyHistoryStructuredPageContext,
        before: MacClippyClipboardHistoryCursor?,
        shouldCancel: () -> Bool
    ) throws -> MacClippyHistoryPage {
        var cursor = before
        var items: [MacClippyHistoryEntry] = []
        items.reserveCapacity(context.limit)
        let filter = metadataFilter(for: context.query, contentKind: context.requestedKind)

        while items.count < context.limit {
            guard !shouldCancel() else {
                return MacClippyHistoryPage(items: [], nextPageToken: nil)
            }
            let batchLimit = max(1, context.limit - items.count + 1)
            let metas = try withStoreLock {
                try clipboardStore.list(
                    limit: batchLimit,
                    filter: filter,
                    requiresURL: listRequiresURL(for: context.query),
                    before: cursor
                )
            }
            guard !metas.isEmpty else { break }

            let matchingMetas = try matchingStructuredMetasForPage(
                metas,
                context: context,
                shouldCancel: shouldCancel
            )
            let entriesByID = try entries(for: matchingMetas, validateContentKind: true)

            for meta in matchingMetas {
                guard !shouldCancel() else {
                    return MacClippyHistoryPage(items: [], nextPageToken: nil)
                }
                guard let entry = entriesByID[meta.id],
                      context.requestedKind == nil || entry.contentKind == context.requestedKind else { continue }
                items.append(entry)
                guard items.count == context.limit else { continue }

                let hasMoreInBatch = hasMoreInStructuredBatch(
                    matchingMeta: meta,
                    metas: metas,
                    batchLimit: batchLimit
                )
                return MacClippyHistoryPage(
                    items: items,
                    nextPageToken: hasMoreInBatch
                        ? .historyCursor(historyCursor(for: meta))
                        : nil
                )
            }

            guard metas.count == batchLimit, let last = metas.last else { break }
            cursor = historyCursor(for: last)
        }

        return MacClippyHistoryPage(items: items, nextPageToken: nil)
    }

    private func historyPageForSearch(
        query: MacClippySearchGrammar.Query,
        context: MacClippyHistoryStructuredPageContext?,
        limit: Int,
        pageToken: MacClippyHistoryPageToken?,
        shouldCancel: () -> Bool
    ) throws -> MacClippyHistoryPage {
        let revision = try searchRevisions()
        let previous = pageToken?.searchCursor
        if pageToken != nil {
            guard let previous, previous.query == query, previous.indexRevision == revision.index,
                  previous.clipboardRevision == revision.clipboard else {
                throw MacClippyHistoryPageError.searchIndexChanged
            }
        }
        let scope = try context.map {
            try historySearchScope($0, reusing: previous?.structuredScope, shouldCancel: shouldCancel)
        }
        var cursor = previous?.before
        var projected: [(entry: MacClippyHistoryEntry, cursor: MacClippyHistoryMatchCursor)] = []
        while projected.count <= limit {
            guard !shouldCancel() else { return .init(items: [], nextPageToken: nil) }
            let count = limit + 1 - projected.count
            let request = MacClippyHistoryMatchRequest(
                terms: query.bareTerms, eligible: scope?.recordScope, before: cursor, limit: count
            )
            let matches = try searchStore.historyMatches(request, in: clipboardStore, shouldCancel: shouldCancel)
            let entries = try projectedSearchEntries(matches, context: context, shouldCancel: shouldCancel)
            projected += matches.compactMap { match in entries[match.cursor.id].map { ($0, match.cursor) } }
            guard matches.count == count, let last = matches.last else { break }
            cursor = last.cursor
        }
        guard !shouldCancel() else { return .init(items: [], nextPageToken: nil) }
        #if DEBUG
        afterHistorySearchReadForTesting?()
        #endif
        guard try searchRevisions() == revision else { throw MacClippyHistoryPageError.searchIndexChanged }
        let continuation: MacClippyHistoryPageToken? = projected.count > limit
            ? .searchCursor(.init(
                indexRevision: revision.index, clipboardRevision: revision.clipboard,
                query: query, before: projected[limit - 1].cursor, structuredScope: scope
            ))
            : nil
        return .init(items: projected.prefix(limit).map(\.entry), nextPageToken: continuation)
    }

    private func searchRevisions() throws -> (index: Int64, clipboard: Int64) {
        try withStoreLock { (try searchStore.indexRevision(), try clipboardStore.recordsRevision()) }
    }
}
