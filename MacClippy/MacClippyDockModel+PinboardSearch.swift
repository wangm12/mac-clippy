import Foundation

import MacClippyCore
import MacClippyPlatform

extension MacClippyDockModel {
    var isAwaitingPinboardSearch: Bool {
        guard case let .pinboard(boardID) = selectedTab,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return pinboardSearchBoardID != boardID || pinboardSearchQuery != query
            || (pinboardSearchIsLoading && pinboardSearchItems.isEmpty)
    }

    func resetPinboardSearchState() {
        pinboardSearchWorkItem?.cancel()
        pinboardSearchCancellationToken?.cancel()
        pinboardSearchWorkItem = nil
        pinboardSearchCancellationToken = nil
        pinboardSearchGeneration &+= 1
        pinboardSearchBoardID = nil
        pinboardSearchQuery = ""
        pinboardSearchPageToken = nil
        pinboardSearchHasMore = false
        pinboardSearchItems = []
        pinboardSearchIsLoading = false
        pinboardSearchError = nil
        clearPageError()
    }

    func schedulePinboardSearch() {
        guard case let .pinboard(boardID) = selectedTab else {
            resetPinboardSearchState()
            return
        }
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else {
            resetPinboardSearchState()
            loadFirstPinboardPageIfNeeded()
            return
        }
        pinboardSearchWorkItem?.cancel()
        pinboardSearchCancellationToken?.cancel()
        pinboardSearchWorkItem = nil
        pinboardSearchCancellationToken = nil
        pinboardSearchGeneration &+= 1
        if pinboardSearchBoardID != boardID || pinboardSearchQuery != query {
            pinboardSearchItems = []
            clearSelectionState()
            focusedIndex = 0
        }
        pinboardSearchBoardID = boardID
        pinboardSearchQuery = query
        pinboardSearchPageToken = nil
        pinboardSearchHasMore = true
        pinboardSearchError = nil
        clearPageError()
        loadPinboardSearchPage(reset: true)
    }

    func loadMorePinboardSearchIfNeeded(after itemID: RecordID) {
        guard case let .pinboard(boardID) = selectedTab,
              pinboardSearchBoardID == boardID,
              pinboardSearchQuery == query,
              pinboardSearchHasMore,
              !pinboardSearchIsLoading,
              let itemIndex = pinboardSearchItems.firstIndex(where: { $0.id == itemID }),
              itemIndex >= max(
                  0,
                  pinboardSearchItems.count - MacClippyDockHistoryPaginationPolicy.prefetchThreshold
              ) else {
            return
        }
        loadPinboardSearchPage(reset: false)
    }

    func retryPinboardSearchPage() {
        guard case let .pinboard(boardID) = selectedTab,
              pinboardSearchBoardID == boardID, pinboardSearchQuery == query,
              pinboardSearchHasMore,
              !pinboardSearchIsLoading else { return }
        clearPageError()
        loadPinboardSearchPage(reset: pinboardSearchPageToken == nil)
    }

    private func loadPinboardSearchPage(reset: Bool) {
        guard case let .pinboard(boardID) = selectedTab,
              pinboardSearchBoardID == boardID else { return }
        pinboardSearchWorkItem?.cancel()
        pinboardSearchCancellationToken?.cancel()
        let cancellationToken = MacClippyCancellationToken()
        pinboardSearchCancellationToken = cancellationToken
        pinboardSearchIsLoading = true
        pinboardSearchError = nil
        clearPageError()
        pinboardSearchGeneration &+= 1
        let generation = pinboardSearchGeneration
        let requestQuery = pinboardSearchQuery
        let requestPageToken = reset ? nil : pinboardSearchPageToken
        let runtimeReference = runtime
        let workItem = DispatchWorkItem { [weak self, runtimeReference, cancellationToken] in
            guard !cancellationToken.isCancelled else { return }
            let result = Result {
                try runtimeReference.pinboardSearchPage(
                    pinboardID: boardID,
                    query: requestQuery,
                    limit: MacClippyDockHistoryPaginationPolicy.pageSize,
                    pageToken: requestPageToken,
                    shouldCancel: { cancellationToken.isCancelled }
                )
            }
            guard !cancellationToken.isCancelled else { return }
            MacClippyMainHop.async { [weak self] in
                guard let self,
                      !cancellationToken.isCancelled,
                      self.pinboardSearchGeneration == generation,
                      self.pinboardSearchBoardID == boardID,
                      self.pinboardSearchQuery == requestQuery,
                      self.query == requestQuery,
                      self.selectedTab == .pinboard(boardID) else { return }
                self.pinboardSearchWorkItem = nil
                self.pinboardSearchCancellationToken = nil
                self.pinboardSearchIsLoading = false
                self.applyPinboardSearchResult(result, reset: reset)
            }
        }
        pinboardSearchWorkItem = MacClippyDispatchWorkItem(workItem)
        workQueue.async(execute: workItem)
    }

    private func applyPinboardSearchResult(
        _ result: Result<MacClippyPinboardSearchPage, Error>,
        reset: Bool
    ) {
        switch result {
        case let .success(page):
            clearPageError()
            if reset { pinboardSearchItems = [] }
            let existingIDs = Set(pinboardSearchItems.map(\.id))
            pinboardSearchItems.append(contentsOf: page.items.filter { !existingIDs.contains($0.id) })
            pinboardSearchPageToken = page.nextPageToken
            pinboardSearchHasMore = page.nextPageToken != nil
            rebindSelection()
            recomputeDedupRuns()
        case let .failure(error):
            if error is MacClippyPinboardSearchPageError {
                schedulePinboardSearch()
                return
            }
            // Keep the cursor and continuation so the same page can be
            // retried without losing the already visible matches.
            pinboardSearchHasMore = true
            let message = MacClippyUserFacingError.message(for: error, fallback: MacClippyUserFacingError.historyLoad)
            pinboardSearchError = message
            pageError = message
        }
    }
    func loadFirstPinboardPageIfNeeded() {
        guard case let .pinboard(id) = selectedTab,
              let board = pinboards.first(where: { $0.id == id }),
              board.items.isEmpty, board.itemCount > 0,
              pinboardLoadingIDs.insert(id).inserted else { return }
        loadPinboardItemsPage(pinboardID: id, pageToken: nil, reset: true)
    }

    func loadMorePinboardIfNeeded(after itemID: RecordID) {
        guard case let .pinboard(pinboardID) = selectedTab,
              let boardIndex = pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        let board = pinboards[boardIndex]
        guard board.items.last?.id == itemID,
              board.nextPageToken != nil,
              pinboardLoadingIDs.insert(pinboardID).inserted else { return }
        loadPinboardItemsPage(pinboardID: pinboardID, pageToken: board.nextPageToken)
    }

    func retryPinboardItemPage() {
        guard let token = pinboardItemPageRetryToken else {
            loadFirstPinboardPageIfNeeded()
            return
        }
        guard case let .pinboard(pinboardID) = selectedTab,
              pinboardLoadingIDs.insert(pinboardID).inserted else { return }
        clearPageError()
        loadPinboardItemsPage(pinboardID: pinboardID, pageToken: token)
    }

    func retryCurrentPage() {
        switch selectedTab {
        case .history:
            retryHistoryPage()
        case .snippets:
            clearPageError()
            loadSnippetsIfNeeded()
        case .pinboard:
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                retryPinboardItemPage()
            } else {
                retryPinboardSearchPage()
            }
        }
    }

    private func loadPinboardItemsPage(
        pinboardID: RecordID,
        pageToken: MacClippyPinboardSearchPageToken?,
        reset: Bool = false
    ) {
        pinboardItemPageRetryToken = reset ? nil : pageToken
        let session = sessionGeneration
        let loadGeneration = pinboardLoadGeneration
        let runtimeReference = runtime
        workQueue.async { [weak self, runtimeReference] in
            let result = Result {
                try runtimeReference.pinboardItemsPage(
                    pinboardID: pinboardID,
                    pageToken: pageToken
                )
            }
            MacClippyMainHop.async { [weak self] in
                guard let self else { return }
                guard self.sessionGeneration == session,
                      self.pinboardLoadGeneration == loadGeneration else { return }
                self.pinboardLoadingIDs.remove(pinboardID)
                guard
                    case .pinboard(pinboardID) = self.selectedTab,
                    self.pinboards.contains(where: { $0.id == pinboardID }),
                    self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                switch result {
                case let .success(page):
                    self.applyPinboardItemsPage(
                        page,
                        pinboardID: pinboardID,
                        pageToken: pageToken,
                        reset: reset
                    )
                case let .failure(error):
                    if error is MacClippyPinboardSearchPageError {
                        self.restartPinboardItemQuery(pinboardID: pinboardID)
                        return
                    }
                    self.pageError = MacClippyUserFacingError.message(
                        for: error,
                        fallback: MacClippyUserFacingError.historyLoad
                    )
                }
            }
        }
    }

    private func applyPinboardItemsPage(
        _ page: MacClippyPinboardSearchPage,
        pinboardID: RecordID,
        pageToken: MacClippyPinboardSearchPageToken?,
        reset: Bool = false
    ) {
        guard let currentIndex = pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        clearPageError()
        let current = pinboards[currentIndex]
        let sourceItems = reset ? [] : current.items
        let existingIDs = Set(sourceItems.map(\.id))
        let additions = page.items.filter { !existingIDs.contains($0.id) }
        pinboards[currentIndex] = MacClippyPinboardEntry(
            board: current.board,
            items: sourceItems + additions,
            itemCount: current.itemCount,
            nextPageToken: page.nextPageToken
        )
        if additions.isEmpty,
           let nextToken = page.nextPageToken,
           nextToken.memberOffset > (pageToken?.memberOffset ?? -1) {
            guard pinboardLoadingIDs.insert(pinboardID).inserted else { return }
            loadPinboardItemsPage(pinboardID: pinboardID, pageToken: nextToken)
            return
        }
        pinboardItemPageRetryToken = nil
        rebindSelection()
        recomputeDedupRuns()
    }

    private func restartPinboardItemQuery(pinboardID: RecordID) {
        pinboardItemPageRetryToken = nil
        clearPageError()
        guard pinboardLoadingIDs.insert(pinboardID).inserted else { return }
        loadPinboardItemsPage(pinboardID: pinboardID, pageToken: nil, reset: true)
    }
}
