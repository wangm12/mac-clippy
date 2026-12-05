import AppKit
import Foundation
import MacClippyCore
import MacClippyPlatform
import SwiftUI

final class MacClippyCancellationToken: @unchecked Sendable {
    let lock = NSLock()
    var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

final class MacClippyDispatchWorkItem: @unchecked Sendable {
    let item: DispatchWorkItem

    init(_ item: DispatchWorkItem) {
        self.item = item
    }

    func cancel() {
        item.cancel()
    }
}

final class MacClippyNotificationToken: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    func remove() {
        NotificationCenter.default.removeObserver(token)
    }
}

@MainActor
final class MacClippyDockModel: ObservableObject {
    // Native edits keep the filters which were already hidden when typing began.
    var searchFieldPreservedTokens: Set<String>?
    @Published var query = "" {
        didSet {
            searchFieldPreservedTokens = nil
            guard oldValue != query else { return }
            if selectedTab == .history { reloadCancellationToken?.cancel() }
            applySearchQuery(query)
            if !selection.isEmpty || allSelectedRecordIDs != nil || !selectionIsReady {
                invalidateAllSelectionScope()
            }
            scheduleSnippetFilter()
            // Pinboard search is local to the selected board. History reload
            // stays gated so beginSession() can clear `query` before the
            // session is marked active without issuing a second history load.
            if case .pinboard = selectedTab {
                scheduleReload()
            } else if MacClippyDockSessionOpenPolicy.shouldScheduleReloadForQueryChange(
                isSessionActive: isSessionActive
            ) {
                scheduleReload()
            }
        }
    }
    // Parsed once per query change so card highlight does not re-parse the
    // grammar on every carousel refresh.
    var highlightTerms: [String] = []
    @Published var searchFilterChips: [MacClippySearchFilterChip] = []
    @Published var searchFilterSuggestions: [MacClippySearchFilterChip] = MacClippySearchFilterChipPolicy.suggestions(
        for: MacClippySearchGrammar.Query()
    )

    @Published var historyItems: [MacClippyHistoryEntry] = []
    @Published var snippets: [MacClippySnippetEntry] = []
    @Published var isLoadingSnippets = false
    var snippetsNeedReload = true
    var snippetLoadRequestID: UInt = 0
    var snippetUpdateHandler: (@MainActor (RecordID) -> Void)?
    @Published var filteredSnippets: [MacClippySnippetEntry] = []
    @Published var selectedSnippetFolder: String?
    @Published var pinboards: [MacClippyPinboardEntry] = [] {
        didSet {
            rebuildCategoryMembershipIndex()
        }
    }
    var categoryMembershipsByItemID: [RecordID: [MacClippyDockCategoryPresentation]] = [:]
    // Pre-computed consecutive-duplicate run counts keyed by record ID, so the
    // card view reads an O(1) lookup instead of an O(n²) scan on every focus
    // change. Recomputed only when the visible list changes (reload/tab switch).
    @Published var dedupRunCounts: [RecordID: Int] = [:]
    @Published var selectedTab: MacClippyDockTab = .history
    var historySearchClauses: [MacClippySearchGrammar.Clause] = []
    @Published var hiddenSmartListIDs: Set<String> = []
    @Published var isLoading = false
    @Published var hasCompletedInitialPaint = false
    // Keep failures scoped to the surface that can recover them. A copy or
    // preview failure must never replace an otherwise healthy history list.
    @Published var historyLoadError: String?
    @Published var pageError: String?
    @Published var previewError: String?
    @Published var actionError: String? {
        didSet { actionErrorHandler?(actionError) }
    }
    var actionErrorHandler: (@MainActor (String?) -> Void)?
    @Published var isDetailsSaving = false

    /// Compatibility/readout surface used for accessibility announcements and
    /// diagnostics. Views should render the scoped error instead of this
    /// aggregate value.
    var errorMessage: String? {
        actionError ?? previewError ?? pageError ?? historyLoadError
    }

    func clearHistoryError() {
        historyLoadError = nil
    }

    func clearPageError() {
        pageError = nil
    }

    func clearPreviewError() {
        previewError = nil
    }

    func clearActionError() {
        actionError = nil
    }

    func clearAllErrors() {
        historyLoadError = nil
        pageError = nil
        previewError = nil
        actionError = nil
    }

    func setActionError(_ message: String) {
        actionError = message
    }

    func setPreviewError(_ message: String) {
        previewError = message
    }
    @Published var focusedIndex = 0
    /// Keyboard and preview navigation use this token to request a scroll into
    /// view. Pointer selection intentionally leaves it unchanged so clicking a
    /// card never recenters the carousel.
    @Published var focusFollowRequestID: UInt = 0
    /// Capture the item that caused the request. The view may receive the
    /// published token after another pointer selection has already changed
    /// focusedIndex, so resolving the target from the latest index could scroll
    /// the clicked card even though the click itself did not request a scroll.
    @Published var focusFollowTargetID: RecordID?
    // Mirrors the controller's Space-preview visibility so the card view can
    // render an active accent border on the focused card while previewing.
    // Toggled by the controller when the preview shows/hides.
    @Published var isPreviewVisible = false
    @Published var actionFeedback: MacClippyDockActionFeedback?
    var actionToastHandler: (@MainActor (MacClippyDockActionFeedback) -> Void)?
    var finishHiddenQueueSession: (@MainActor () -> Void)?
    @Published var captureStatus = MacClippyCaptureStatus()
    var captureStatusObserver: MacClippyNotificationToken?
    @Published var queuePasteProgress: (done: Int, total: Int)?
    @Published var modal: MacClippyDockModal?
    var pinboardCreation: (session: UInt, modalToken: UInt)?
    var isCreatingPinboard: Bool {
        guard case let .createCategory(token)? = modal else { return false }
        return pinboardCreation?.session == sessionGeneration && pinboardCreation?.modalToken == token
    }
    @Published var isFilterPopoverPresented = false
    @Published var searchFocusRequest = 0
    @Published var searchFocusIsRequested = false
    @Published var searchQueryProgrammaticWriteToken = 0 {
        didSet { searchFieldPreservedTokens = nil }
    }
    // Picker-mode typing writes `query` before the search field becomes first
    // responder. Stay false until a real key / non-empty field edit or an
    // explicit clear so a remounted AppKit field cannot wipe that character.
    var allowsEmptySearchFieldOverwrite = false
    @Published var searchFocusReset = 0
    /// P1 multi-select state. The selection is active only on the history and
    /// pinboard tabs (clipboard records); the snippets tab keeps the existing
    /// single-focus path because snippet multi-select has no real ordered
    /// multi-paste semantic in P1. The state is rebinding-cleaned on every
    /// reload and tab switch so it can never reference a deleted or filtered-
    /// out record.
    @Published var selection = MacClippyDockSelectionState()

    let runtime: MacClippyRuntime
    let defaults: UserDefaults

    var visibleSmartLists: [MacClippySmartList] {
        MacClippySmartListPolicy.visibleCatalog(hiddenIDs: hiddenSmartListIDs)
    }

    var isAllFilterSelected: Bool {
        MacClippySmartListPolicy.isAllSelected(
            isHistoryTab: selectedTab == .history,
            query: query
        )
    }

    var visibleSmartListTokens: Set<String> {
        MacClippySmartListPolicy.visibleListTokens(hiddenIDs: hiddenSmartListIDs)
    }

    var filterSurfaceID: String {
        MacClippyDockFilterSurfacePolicy.id(tab: selectedTab, query: query)
    }

    var displayedSearchText: String {
        MacClippyDockSearchQueryWritePolicy.displayedSearchText(
            committedQuery: query,
            excludingTokens: hiddenSearchFilterTokens
        )
    }
    let workQueue = DispatchQueue(label: "com.macallyouneed.macclippy.dock", qos: .userInitiated)
    let reloadQueue = DispatchQueue(label: "com.macallyouneed.macclippy.reload", qos: .userInitiated)
    let previewQueue = DispatchQueue(label: "com.macallyouneed.macclippy.preview", qos: .userInitiated)
    let snippetFilterQueue = DispatchQueue(label: "com.macallyouneed.macclippy.snippet-filter", qos: .userInitiated)
    let thumbnailLoader: MacClippyCardThumbnailLoader
    var requestID = 0
    var reloadWorkItem: MacClippyDispatchWorkItem?
    var previewWorkItem: MacClippyDispatchWorkItem?
    var reloadCancellationToken: MacClippyCancellationToken?
    var previewCancellationToken: MacClippyCancellationToken?
    var detailsCancellationToken: MacClippyCancellationToken?
    var isSelecting = false
    var actionFeedbackTask: Task<Void, Never>?
    var reloadTask: Task<Void, Never>?
    var snippetFilterWorkItem: MacClippyDispatchWorkItem?
    var snippetFilterRequestID: UInt = 0
    var historyPageToken: MacClippyHistoryPageToken?
    var historyQuery = ""
    var historyHasMore = true
    var historyIsLoadingMore = false
    var historyLoadGeneration: UInt = 0
    var historyLoadWorkItem: MacClippyDispatchWorkItem?
    var historyLoadCancellationToken: MacClippyCancellationToken?
    var historyChangeObserver: MacClippyNotificationToken?
    var isSessionActive = false
    #if DEBUG
    var visibleItemsFilterCount = 0
    #endif
    var visibleItemsFilterCache: VisibleItemsFilterCache?
    @Published var pinboardSearchItems: [MacClippyHistoryEntry] = []
    @Published var pinboardSearchIsLoading = false
    @Published var pinboardSearchError: String?
    var pinboardSearchBoardID: RecordID?
    var pinboardSearchQuery = ""
    var pinboardSearchPageToken: MacClippyPinboardSearchPageToken?
    var pinboardSearchHasMore = false
    var pinboardSearchGeneration: UInt = 0
    var pinboardSearchWorkItem: MacClippyDispatchWorkItem?
    var pinboardSearchCancellationToken: MacClippyCancellationToken?
    // Cmd+A can select records that are not loaded into the carousel yet. The
    // ordered ID list is kept separately from the visible selection state so
    // focus/navigation remain bounded to rendered cards while batch actions
    // still receive the complete selection.
    var allSelectedRecordIDs: [RecordID]?
    var pasteTargetProcessIdentifier: Int32?
    var beforePasteHook: (@Sendable () -> Bool)?
    @Published var isSelectingAllMatches = false
    @Published var allSelectionFailed = false
    var allSelectionCanMerge = false
    var allSelectedRecordIDSet: Set<RecordID>?
    var selectAllWorkItem: MacClippyDispatchWorkItem?
    var selectAllCancellationToken: MacClippyCancellationToken?
    var selectAllGeneration: UInt = 0
    // P1 stale-operation guard across dock hide/show and async batches.
    var sessionGeneration: UInt = 0
    var operationGeneration: UInt = 0
    // Rename operations have their own generation because the inline editor can
    // save more than once without starting a batch operation. Only the newest
    // save in the current dock session may publish feedback or trigger a reload.
    var nameOperationGeneration: UInt = 0
    var modalPresentationToken: UInt = 0
    @Published var pinboardLoadingIDs: Set<RecordID> = []
    var pinboardLoadGeneration: UInt = 0
    var pinboardItemPageRetryToken: MacClippyPinboardSearchPageToken?
    var queuePasteCancellationToken: MacClippyCancellationToken?
    var sideEffectGate: MacClippyPasteInjectionGate?

    struct VisibleItemsFilterCache {
        var query: String
        var historyQuery: String
        var isLoading: Bool
        var itemIDs: [RecordID]
        var result: [MacClippyHistoryEntry]
    }

    init(runtime: MacClippyRuntime, defaults: UserDefaults = .standard) {
        self.runtime = runtime
        self.defaults = defaults
        hiddenSmartListIDs = MacClippySmartListPolicy.hiddenIDs(from: defaults)
        thumbnailLoader = MacClippyDockModel.makeThumbnailLoader(runtime: runtime)
        let observer = NotificationCenter.default.addObserver(
            forName: .macClippyHistoryDidChange,
            object: runtime,
            queue: .main
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleExternalHistoryChange()
                }
            } else {
                MacClippyMainHop.async {
                    MainActor.assumeIsolated {
                        self?.handleExternalHistoryChange()
                    }
                }
            }
        }
        historyChangeObserver = MacClippyNotificationToken(observer)
        let captureObserver = NotificationCenter.default.addObserver(
            forName: .macClippyCaptureStatusDidChange, object: runtime.observer, queue: .main
        ) { [weak self] notification in
            guard let status = notification.userInfo?["status"] as? MacClippyCaptureStatus else { return }
            MainActor.assumeIsolated { self?.captureStatus = status }
        }
        captureStatusObserver = MacClippyNotificationToken(captureObserver)
        runtime.observer.readCaptureStatus { [weak self] status in
            MacClippyMainHop.async {
                MainActor.assumeIsolated { self?.captureStatus = status }
            }
        }
    }

    deinit {
        historyChangeObserver?.remove()
        captureStatusObserver?.remove()
        actionFeedbackTask?.cancel()
        reloadTask?.cancel()
        reloadWorkItem?.cancel()
        reloadCancellationToken?.cancel()
        previewWorkItem?.cancel()
        previewCancellationToken?.cancel()
        detailsCancellationToken?.cancel()
        queuePasteCancellationToken?.cancel()
        snippetFilterWorkItem?.cancel()
        historyLoadWorkItem?.cancel()
        historyLoadCancellationToken?.cancel()
        pinboardSearchWorkItem?.cancel()
        pinboardSearchCancellationToken?.cancel()
        selectAllWorkItem?.cancel()
        selectAllCancellationToken?.cancel()
        thumbnailLoader.queue.cancelAllOperations()
    }
}

private extension MacClippyDockModel {
    func applySearchQuery(_ query: String) {
        let parsed = MacClippySearchGrammar.parse(query)
        highlightTerms = MacClippySearchFilterChipPolicy.ocrHighlightTerms(from: parsed)
        searchFilterChips = MacClippySearchFilterChipPolicy.chips(from: parsed)
        searchFilterSuggestions = MacClippySearchFilterChipPolicy.suggestions(for: parsed)
    }
}
