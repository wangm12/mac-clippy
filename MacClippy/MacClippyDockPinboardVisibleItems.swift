import Foundation

import MacClippyCore

struct MacClippyDockPinboardVisibleItemsState {
    let query: String
    let boardID: RecordID
    let source: [MacClippyHistoryEntry]
    let searchBoardID: RecordID?
    let searchQuery: String
    let searchItems: [MacClippyHistoryEntry]
}

enum MacClippyDockPinboardVisibleItems {
    static func resolve(
        _ state: MacClippyDockPinboardVisibleItemsState
    ) -> [MacClippyHistoryEntry] {
        if state.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return state.source
        }
        guard state.searchBoardID == state.boardID, state.searchQuery == state.query else { return [] }
        return state.searchItems
    }
}
