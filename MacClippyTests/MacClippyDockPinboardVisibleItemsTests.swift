import XCTest

@testable import MacClippy
import MacClippyCore

final class MacClippyDockPinboardVisibleItemsTests: XCTestCase {
    func testHidesUnfilteredAndStaleResultsWhileSearchHasNotSettled() throws {
        let boardID = RecordID.generate()
        let source = [try historyEntry(preview: "board")]
        let stale = [try historyEntry(preview: "stale")]

        XCTAssertEqual(
            MacClippyDockPinboardVisibleItems.resolve(
                MacClippyDockPinboardVisibleItemsState(
                    query: "hello",
                    boardID: boardID,
                    source: source,
                    searchBoardID: nil,
                    searchQuery: "",
                    searchItems: []
                )
            ).map(\.preview),
            []
        )
        XCTAssertEqual(
            MacClippyDockPinboardVisibleItems.resolve(
                MacClippyDockPinboardVisibleItemsState(
                    query: "hello",
                    boardID: boardID,
                    source: source,
                    searchBoardID: boardID,
                    searchQuery: "hello",
                    searchItems: []
                )
            ).map(\.preview),
            []
        )
        XCTAssertEqual(
            MacClippyDockPinboardVisibleItems.resolve(
                MacClippyDockPinboardVisibleItemsState(
                    query: "hellos",
                    boardID: boardID,
                    source: source,
                    searchBoardID: boardID,
                    searchQuery: "hello",
                    searchItems: stale
                )
            ).map(\.preview),
            []
        )
    }

    func testShowsNoMatchesOnlyAfterSettledEmptySearch() throws {
        let boardID = RecordID.generate()
        let source = [try historyEntry(preview: "board")]
        XCTAssertTrue(
            MacClippyDockPinboardVisibleItems.resolve(
                MacClippyDockPinboardVisibleItemsState(
                    query: "zzz",
                    boardID: boardID,
                    source: source,
                    searchBoardID: boardID,
                    searchQuery: "zzz",
                    searchItems: []
                )
            ).isEmpty
        )
    }

    func testEmptyQueryAlwaysUsesBoardSource() throws {
        let boardID = RecordID.generate()
        let source = [try historyEntry(preview: "board")]
        XCTAssertEqual(
            MacClippyDockPinboardVisibleItems.resolve(
                MacClippyDockPinboardVisibleItemsState(
                    query: "",
                    boardID: boardID,
                    source: source,
                    searchBoardID: boardID,
                    searchQuery: "hello",
                    searchItems: []
                )
            ).map(\.preview),
            ["board"]
        )
    }

    private func historyEntry(preview: String) throws -> MacClippyHistoryEntry {
        MacClippyHistoryEntry(
            meta: ClipboardItemMeta(
                id: .generate(),
                created: Date(timeIntervalSince1970: 1),
                modified: Date(timeIntervalSince1970: 1),
                deviceID: try XCTUnwrap(DeviceID(rawValue: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")),
                lamport: 1,
                preview: preview
            ),
            contentKind: .text,
            preview: preview
        )
    }
}
