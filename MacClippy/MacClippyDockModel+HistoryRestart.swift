import Foundation

import MacClippyCore

extension MacClippyDockModel {
    /// Restarts only the current History query. Pinboard pages and search
    /// state stay in place so an FTS revision change cannot wipe categories.
    func restartHistoryQuery() {
        reloadTask?.cancel()
        reloadTask = nil
        reloadWorkItem?.cancel()
        reloadCancellationToken?.cancel()
        resetHistoryPaginationForReload()
        let cancellationToken = MacClippyCancellationToken()
        reloadCancellationToken = cancellationToken
        requestID += 1
        let currentRequestID = requestID
        let currentHistoryGeneration = historyLoadGeneration
        let query = query
        let runtimeReference = runtime
        isLoading = MacClippyDockSessionOpenPolicy.shouldPublishLoading(
            hasVisibleSnapshot: !historyItems.isEmpty
        )
        clearHistoryError()
        if selectedTab == .history { clearPageError() }

        let workItem = DispatchWorkItem { [weak self, runtimeReference, cancellationToken] in
            guard !cancellationToken.isCancelled else { return }
            let result = Result {
                try runtimeReference.historyPage(
                    limit: MacClippyDockHistoryPaginationPolicy.pageSize,
                    query: query,
                    shouldCancel: { cancellationToken.isCancelled }
                )
            }
            guard !cancellationToken.isCancelled else { return }
            MacClippyMainHop.async { [weak self] in
                self?.applyRestartedHistoryPage(
                    result,
                    query: query,
                    requestID: currentRequestID,
                    historyGeneration: currentHistoryGeneration,
                    cancellationToken: cancellationToken
                )
            }
        }
        reloadWorkItem = MacClippyDispatchWorkItem(workItem)
        reloadQueue.async(execute: workItem)
    }

    private func applyRestartedHistoryPage(
        _ result: Result<MacClippyHistoryPage, Error>,
        query: String,
        requestID: Int,
        historyGeneration: UInt,
        cancellationToken: MacClippyCancellationToken
    ) {
        guard !cancellationToken.isCancelled,
              self.requestID == requestID,
              historyLoadGeneration == historyGeneration else { return }
        if case let .failure(error) = result, error is MacClippyHistoryPageError, selectedTab == .history {
            // Capture or OCR committed while this first page was being read. Coalesce the new revision
            // with any pending keystroke instead of publishing a transient failure on the panel.
            scheduleReload()
            return
        }
        isLoading = false
        switch result {
        case let .success(page):
            clearHistoryError()
            if selectedTab == .history { clearPageError() }
            historyItems = page.items
            historyPageToken = page.nextPageToken
            historyHasMore = page.nextPageToken != nil
            historyQuery = query
            if selectedTab == .history {
                focusedIndex = min(focusedIndex, max(0, currentCount - 1))
                rebindSelection()
                if selection.isEmpty, currentCount > 0 { focusSelection(at: focusedIndex) }
                recomputeDedupRuns()
            }
        case let .failure(error):
            let message = MacClippyUserFacingError.message(
                for: error,
                fallback: MacClippyUserFacingError.historyLoad
            )
            if historyItems.isEmpty {
                historyLoadError = message
            } else if selectedTab == .history {
                pageError = message
            }
        }
    }
}
