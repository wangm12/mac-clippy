import AppKit
import Foundation
import SwiftUI

import MacClippyCore
import MacClippyPlatform

extension MacClippyDockModel {
    func handleExternalHistoryChange() {
        guard MacClippyDockHistoryRefreshPolicy.shouldReloadForExternalHistoryChange(
            isSessionActive: isSessionActive,
            isHistoryTab: selectedTab == .history
        ) else { return }
        scheduleReload()
    }

    var visibleItems: [MacClippyHistoryEntry] {
        switch selectedTab {
        case .history:
            if historyQuery == query, !isLoading {
                return historyItems
            }
            let itemIDs = historyItems.map(\.id)
            if let cache = visibleItemsFilterCache,
               cache.query == query,
               cache.historyQuery == historyQuery,
               cache.isLoading == isLoading,
               cache.itemIDs == itemIDs {
                return cache.result
            }
            let result = filter(historyItems, by: query)
            visibleItemsFilterCache = VisibleItemsFilterCache(
                query: query,
                historyQuery: historyQuery,
                isLoading: isLoading,
                itemIDs: itemIDs,
                result: result
            )
            return result
        case .snippets: return []
        case let .pinboard(id):
            return MacClippyDockPinboardVisibleItems.resolve(
                MacClippyDockPinboardVisibleItemsState(
                    query: query,
                    boardID: id,
                    source: pinboards.first(where: { $0.id == id })?.items ?? [],
                    searchBoardID: pinboardSearchBoardID,
                    searchQuery: pinboardSearchQuery,
                    searchItems: pinboardSearchItems
                )
            )
        }
    }

    var availableSnippetFolders: [String] {
        var seen: Set<String> = []
        var folders: [String] = []
        for snippet in snippets {
            guard let folder = snippet.folder?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !folder.isEmpty,
                  seen.insert(folder).inserted else { continue }
            folders.append(folder)
        }
        return folders.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var visibleSnippets: [MacClippySnippetEntry] {
        selectedTab == .snippets ? filteredSnippets : []
    }

    func selectSnippetFolder(_ folder: String?) {
        guard selectedSnippetFolder != folder else { return }
        selectedSnippetFolder = folder
        scheduleSnippetFilter()
    }

    func scheduleSnippetFilter() {
        snippetFilterWorkItem?.cancel()
        snippetFilterRequestID &+= 1
        let requestID = snippetFilterRequestID
        guard selectedTab == .snippets else {
            if !filteredSnippets.isEmpty {
                filteredSnippets = []
            }
            return
        }

        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFolder = selectedSnippetFolder
        let source = snippets.filter { snippet in
            guard let activeFolder else { return true }
            return snippet.folder?.trimmingCharacters(in: .whitespacesAndNewlines) == activeFolder
        }
        guard !normalizedQuery.isEmpty else {
            filteredSnippets = source
            return
        }

        let parsed = MacClippySearchGrammar.parse(normalizedQuery)
        let workItem = DispatchWorkItem { [weak self, source, parsed] in
            let filtered: [MacClippySnippetEntry]
            if parsed.bareTerms.isEmpty {
                filtered = source
            } else {
                filtered = source.filter { snippet in
                    MacClippySearchQuery.allTerms(parsed.bareTerms, appearIn: [snippet.normalizedSearchText])
                }
            }
            MacClippyMainHop.async { [weak self] in
                guard let self, self.snippetFilterRequestID == requestID else { return }
                self.filteredSnippets = filtered
            }
        }
        snippetFilterWorkItem = MacClippyDispatchWorkItem(workItem)
        snippetFilterQueue.async(execute: workItem)
    }

    var selectedPinboardName: String? {
        guard case let .pinboard(id) = selectedTab else { return nil }
        return pinboards.first(where: { $0.id == id })?.name
    }

    var focusedItem: MacClippyHistoryEntry? {
        guard selectedTab != .snippets else { return nil }
        let items = visibleItems
        return items.indices.contains(focusedIndex) ? items[focusedIndex] : nil
    }

    var focusedSnippet: MacClippySnippetEntry? {
        guard selectedTab == .snippets else { return nil }
        return visibleSnippets.indices.contains(focusedIndex) ? visibleSnippets[focusedIndex] : nil
    }

    var focusedPreviewTarget: MacClippyDockPreviewTarget? {
        if let focusedSnippet { return .snippet(focusedSnippet.id) }
        if let focusedItem { return .item(focusedItem.id) }
        return nil
    }

    var focusedPinAction: MacClippyDockPinAction? {
        guard let focusedItem else { return nil }
        return MacClippyDockPinResolver.action(
            for: focusedItem.id,
            selectedTab: selectedTab,
            pinboards: pinboards
        )
    }

    // Whether the multi-select action surface should be shown. The bar shows
    // only when MORE THAN ONE card is selected (count > 1): a single focused
    // card is not a "selection group" and should not show the multi-action bar.
    // A plain click collapses a multi-selection to one focused card, which
    // correctly dismisses the bar (intentional macOS semantic). Cmd-click
    // toggles keep the bar mounted while count > 1. The bar uses the same short
    // ease-out family as the rest of the dock, so dismissal stays smooth
    // without overshoot.
    var hasMultipleSelection: Bool {
        selectedTab != .snippets && selectionCount > 1
    }

    var selectionCount: Int {
        selectedTab == .snippets ? 0 : (allSelectedRecordIDs?.count ?? selection.count)
    }

    // The target pinboard for a batch pin: the currently-viewed pinboard tab
    // if the user is looking at one, otherwise the first pinboard. nil when no
    // pinboard exists. Used by Cmd+P and the Pin all action.
    var batchPinTarget: MacClippyPinboardEntry? {
        if case let .pinboard(id) = selectedTab,
           let board = pinboards.first(where: { $0.id == id }) {
            return board
        }
        return pinboards.first
    }

    var currentSessionGeneration: UInt { sessionGeneration }

    func reload(includeStaticData: Bool = true) {
        restartHistoryQuery()
        guard includeStaticData else { return }
        pinboardLoadGeneration &+= 1
        pinboardLoadingIDs.removeAll()
        pinboardItemPageRetryToken = nil
        snippetsNeedReload = true
        snippetLoadRequestID &+= 1
        isLoadingSnippets = false
        if selectedTab == .snippets { loadSnippetsIfNeeded() }

        let generation = pinboardLoadGeneration
        let session = sessionGeneration
        let runtime = runtime
        let catalogQueue = workQueue
        // Start reading board headers after the first history page has been handed to the UI.
        // Subsequent typing can cancel the history request independently of the catalog.
        reloadQueue.async { [weak self] in
            catalogQueue.async { [weak self] in
                let result = Result { try runtime.pinboardSummaries() }
                MacClippyMainHop.async { [weak self] in
                    guard let self, self.sessionGeneration == session,
                          self.pinboardLoadGeneration == generation else { return }
                    switch result {
                    case let .success(boards):
                        self.pinboards = boards
                        self.reconcileSelectedTab()
                        if case .pinboard = self.selectedTab { self.schedulePinboardSearch() }
                    case let .failure(error):
                        self.setActionError(MacClippyUserFacingError.message(
                            for: error, fallback: MacClippyUserFacingError.historyLoad
                        ))
                    }
                }
            }
        }
    }

    func loadSnippetsIfNeeded() {
        guard selectedTab == .snippets, snippetsNeedReload, !isLoadingSnippets else { return }
        isLoadingSnippets = true
        let request = snippetLoadRequestID
        let session = sessionGeneration
        let runtime = runtime
        workQueue.async { [weak self] in
            let result = Result { try runtime.snippets() }
            MacClippyMainHop.async { [weak self] in
                guard let self, self.sessionGeneration == session, self.snippetLoadRequestID == request else { return }
                self.isLoadingSnippets = false
                switch result {
                case let .success(entries):
                    self.snippetsNeedReload = false
                    self.snippets = entries
                    self.scheduleSnippetFilter()
                case let .failure(error):
                    guard self.selectedTab == .snippets else { return }
                    self.pageError = MacClippyUserFacingError.message(
                        for: error, fallback: MacClippyUserFacingError.historyLoad
                    )
                }
            }
        }
    }

    var isLoadingVisibleTab: Bool {
        switch selectedTab {
        case .history: return isLoading
        case .snippets: return isLoadingSnippets
        case let .pinboard(id): return isAwaitingPinboardSearch || pinboardLoadingIDs.contains(id)
        }
    }

    func noteCardListAppeared() {
        hasCompletedInitialPaint = true
    }

    func prepareForSurfaceRebuild() {
        hasCompletedInitialPaint = false
    }

    func scheduleReload() {
        reloadTask?.cancel()
        guard selectedTab == .history || isPinboardTab else { return }
        let signpostID = MacClippyPerformance.begin("search_keystroke")
        let runReload: () -> Void = { [weak self] in
            defer { MacClippyPerformance.end("search_keystroke", id: signpostID) }
            guard let self else { return }
            if self.isPinboardTab {
                self.schedulePinboardSearch()
            } else {
                self.reload(includeStaticData: false)
            }
        }
        // XCTest captures main hops and must not start a MainActor Task —
        // that task never runs while tests avoid the AppKit run loop.
        if MacClippyMainHop.isCapturingForTesting {
            runReload()
            return
        }
        reloadTask = Task { @MainActor [weak self] in
            defer { MacClippyPerformance.end("search_keystroke", id: signpostID) }
            do {
                try await Task.sleep(
                    nanoseconds: MacClippyDockHistoryRefreshPolicy.externalChangeDebounceNanoseconds
                )
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.isPinboardTab {
                self.schedulePinboardSearch()
            } else {
                self.reload(includeStaticData: false)
            }
        }
    }

    private var isPinboardTab: Bool {
        if case .pinboard = selectedTab { return true }
        return false
    }

    func loadPreview(
        for target: MacClippyDockPreviewTarget,
        completion: @escaping @MainActor @Sendable (Result<MacClippyRuntimePreviewPayload, Error>) -> Void
    ) {
        previewWorkItem?.cancel()
        previewCancellationToken?.cancel()
        let cancellationToken = MacClippyCancellationToken()
        previewCancellationToken = cancellationToken
        let runtimeReference = runtime
        let workItem = DispatchWorkItem { [runtimeReference, cancellationToken] in
            guard !cancellationToken.isCancelled else { return }
            let result = Result {
                switch target {
                case let .item(id):
                    try runtimeReference.preview(id: id)
                case let .snippet(id):
                    try runtimeReference.preview(snippetID: id)
                }
            }
            guard !cancellationToken.isCancelled else { return }
            MacClippyMainHop.async {
                guard !cancellationToken.isCancelled else { return }
                completion(result)
            }
        }
        previewWorkItem = MacClippyDispatchWorkItem(workItem)
        previewQueue.async(execute: workItem)
    }

}
