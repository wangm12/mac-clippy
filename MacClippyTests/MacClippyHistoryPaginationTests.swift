import XCTest

@testable import MacClippy
import MacClippyCore
import MacClippyPlatform

final class MacClippyHistoryPaginationTests: XCTestCase {
    private var tempRoot: URL!
    private var runtime: MacClippyRuntime!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MacClippyHistoryPaginationTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        runtime = try MacClippyRuntime(paths: try MacClippyPaths(rootURL: tempRoot))
    }

    override func tearDownWithError() throws {
        runtime?.closeForTesting()
        runtime = nil
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testHistoryPagesContinueInOrderWithoutRepeatingRecords() throws {
        for index in 0..<20 {
            _ = try runtime.appendTestRecord(.text("history page " + String(index)))
        }

        let firstPage = try runtime.historyPage(limit: 16, query: "")
        XCTAssertEqual(firstPage.items.count, 16)
        guard let nextPageToken = firstPage.nextPageToken else {
            XCTFail("expected a continuation token for a second page")
            return
        }

        let secondPage = try runtime.historyPage(
            limit: 16,
            query: "",
            pageToken: nextPageToken
        )
        XCTAssertEqual(secondPage.items.count, 4)
        XCTAssertNil(secondPage.nextPageToken)

        let allIDs = firstPage.items.map(\.id) + secondPage.items.map(\.id)
        XCTAssertEqual(allIDs.count, 20)
        XCTAssertEqual(Set(allIDs).count, 20)
    }

    func testBareSearchPagePreservesRemoteClipboardFlag() throws {
        let remote = try runtime.appendTestRecord(
            .text("remote search body"),
            representations: [
                MacClippyClipboardRepresentation(
                    uti: "public.utf8-plain-text",
                    payloadBytes: Data("remote search body".utf8)
                ),
                MacClippyClipboardRepresentation(
                    uti: CaptureExclusionRules.remoteClipboardPasteboardType,
                    payloadBytes: Data()
                )
            ]
        )
        _ = try runtime.setCustomLabel(id: remote.id, label: "remotehit")

        let page = try runtime.historyPage(limit: 16, query: "remotehit")
        XCTAssertEqual(page.items.first?.id, remote.id)
        XCTAssertEqual(page.items.first?.isRemoteClipboard, true)
    }

    func testEqualScoreSearchReturnsNewestSixteenThenRemainingSixteenInOrder() throws {
        var captured: [RecordID] = []
        for index in 0..<32 {
            let text = String(format: "equality fixture %02d", index)
            let date = Date(timeIntervalSince1970: Double(index))
            let item = try runtime.appendTestRecord(.text(text), sourceAppBundleID: nil, now: date)
            try runtime.searchStore.upsert(id: item.id, text: text)
            captured.append(item.id)
        }

        for query in ["equality", "equality type:text"] {
            let ordered = Array(captured.reversed())
            let first = try runtime.historyPage(limit: 16, query: query)
            XCTAssertEqual(first.items.map(\.id), Array(ordered.prefix(16)))
            let second = try runtime.historyPage(limit: 16, query: query, pageToken: XCTUnwrap(first.nextPageToken))
            XCTAssertEqual(second.items.map(\.id), Array(ordered.suffix(16)))
            XCTAssertNil(second.nextPageToken)
            XCTAssertEqual(try runtime.historyRecordIDs(query: query), ordered)
        }
    }

    func testBareSearchPageInvalidatesWhenSearchIndexChanges() throws {
        for index in 0..<20 {
            let record = try runtime.appendTestRecord(.text("revision page " + String(index)))
            _ = try runtime.setCustomLabel(id: record.id, label: "revision")
        }

        let firstPage = try runtime.historyPage(limit: 16, query: "revision page")
        guard let nextPageToken = firstPage.nextPageToken else {
            XCTFail("expected a continuation token for a bare search")
            return
        }
        let changed = try XCTUnwrap(firstPage.items.first)
        _ = try runtime.setCustomLabel(id: changed.id, label: "changed index")

        XCTAssertThrowsError(
            try runtime.historyPage(
                limit: 16,
                query: "revision page",
                pageToken: nextPageToken
            )
        ) { error in
            XCTAssertEqual(error as? MacClippyHistoryPageError, .searchIndexChanged)
        }
    }

    func testPinboardSearchPagesUseMemberCursorWithoutRepeatingMatches() throws {
        let board = try runtime.createPinboard(name: "Searchable", color: nil)
        var records: [ClipboardItemMeta] = []
        for index in 0 ..< 40 {
            let record = try runtime.appendTestRecord(.text("pinboard cursor \(index)"))
            records.append(record)
            try runtime.pin(recordID: record.id, to: board.id)
        }

        let firstPage = try runtime.pinboardSearchPage(
            pinboardID: board.id,
            query: "pinboard cursor",
            limit: 16
        )
        XCTAssertEqual(firstPage.items.map(\.id), Array(records.prefix(16)).map(\.id))
        let token = try XCTUnwrap(firstPage.nextPageToken)
        XCTAssertEqual(token.memberOffset, 16)

        let secondPage = try runtime.pinboardSearchPage(
            pinboardID: board.id,
            query: "pinboard cursor",
            limit: 16,
            pageToken: token
        )
        XCTAssertEqual(secondPage.items.map(\.id), Array(records[16 ..< 32]).map(\.id))
        XCTAssertEqual(Set(firstPage.items.map(\.id)).intersection(Set(secondPage.items.map(\.id))).count, 0)
    }

    func testPinboardSearchPageInvalidatesWhenBoardMembershipChanges() throws {
        let board = try runtime.createPinboard(name: "Mutable", color: nil)
        for index in 0 ..< 20 {
            let record = try runtime.appendTestRecord(.text("mutable cursor \(index)"))
            try runtime.pin(recordID: record.id, to: board.id)
        }

        let firstPage = try runtime.pinboardSearchPage(
            pinboardID: board.id,
            query: "mutable cursor",
            limit: 16
        )
        let token = try XCTUnwrap(firstPage.nextPageToken)
        let newRecord = try runtime.appendTestRecord(.text("mutable cursor new"))
        try runtime.pin(recordID: newRecord.id, to: board.id)

        XCTAssertThrowsError(
            try runtime.pinboardSearchPage(
                pinboardID: board.id,
                query: "mutable cursor",
                limit: 16,
                pageToken: token
            )
        ) { error in
            XCTAssertEqual(error as? MacClippyPinboardSearchPageError, .boardChanged)
        }
    }

    func testPinboardEmptySearchCursorAdvancesPastMissingMembers() throws {
        let board = try runtime.createPinboard(name: "Sparse", color: nil)
        let first = try runtime.appendTestRecord(.text("sparse first"))
        let second = try runtime.appendTestRecord(.text("sparse second"))
        try runtime.pin(recordID: first.id, to: board.id)
        try runtime.pin(recordID: second.id, to: board.id)

        let missingID = RecordID.generate()
        _ = try runtime.pinboardStore.mutate(id: board.id) { board in
            board.itemIDs.insert(missingID, at: 0)
        }

        let firstPage = try runtime.pinboardSearchPage(
            pinboardID: board.id,
            query: "",
            limit: 1
        )
        XCTAssertEqual(firstPage.items.map(\.id), [first.id])
        XCTAssertEqual(firstPage.nextPageToken?.memberOffset, 2)

        let secondPage = try runtime.pinboardSearchPage(
            pinboardID: board.id,
            query: "",
            limit: 1,
            pageToken: try XCTUnwrap(firstPage.nextPageToken)
        )
        XCTAssertEqual(secondPage.items.map(\.id), [second.id])
        XCTAssertNil(secondPage.nextPageToken)
    }

    func testStructuredSearchPagesUseMetadataCursor() throws {
        for index in 0..<20 {
            _ = try runtime.appendTestRecord(.text("structured page " + String(index)))
        }

        let firstPage = try runtime.historyPage(limit: 16, query: "type:text")
        guard let nextPageToken = firstPage.nextPageToken else {
            XCTFail("expected a continuation token for a structured search")
            return
        }
        let secondPage = try runtime.historyPage(
            limit: 16,
            query: "type:text",
            pageToken: nextPageToken
        )

        let allIDs = firstPage.items.map(\.id) + secondPage.items.map(\.id)
        XCTAssertEqual(allIDs.count, 20)
        XCTAssertEqual(Set(allIDs).count, 20)
    }

}

extension MacClippyHistoryPaginationTests {
    @MainActor
    func testDockPrefetchesHistoryBeforeTheLastCardAndPreservesLoadedOrder() throws {
        for index in 0..<20 {
            _ = try runtime.appendTestRecord(.text("dock history " + String(index)))
        }

        let model = MacClippyDockModel(runtime: runtime)
        model.reload()
        wait { model.historyItems.count == MacClippyDockModel.historyPageSize }
        XCTAssertTrue(model.historyHasMore)

        let firstPageIDs = model.historyItems.map(\.id)
        model.loadMoreHistoryIfNeeded(after: model.historyItems[12].id)
        // A second trigger while the first request is outstanding must not
        // submit a duplicate page request.
        model.loadMoreHistoryIfNeeded(after: model.historyItems[15].id)

        wait { model.historyItems.count == 20 }
        XCTAssertEqual(Array(model.historyItems.map(\.id).prefix(16)), firstPageIDs)
        XCTAssertEqual(Set(model.historyItems.map(\.id)).count, 20)
        XCTAssertFalse(model.historyHasMore)
    }

    @MainActor
    func testCommandASelectsAllHistoryIDsWithoutMaterializingEveryCard() throws {
        for index in 0..<40 {
            _ = try runtime.appendTestRecord(.text("select all history " + String(index)))
        }

        let model = MacClippyDockModel(runtime: runtime)
        model.reload()
        wait { model.historyItems.count == MacClippyDockModel.historyPageSize }
        XCTAssertEqual(model.historyItems.count, MacClippyDockModel.historyPageSize)

        model.selectAllVisible()

        wait { model.selectionCount == 40 }
        XCTAssertEqual(model.selectionCount, 40)
        XCTAssertTrue(model.hasMultipleSelection)
        XCTAssertEqual(model.orderedSelectedRecordIDs.count, 40)
        XCTAssertEqual(model.historyItems.count, MacClippyDockModel.historyPageSize)
    }

    @MainActor
    func testCommandARespectsCurrentHistorySearchQuery() throws {
        for index in 0..<12 {
            let record = try runtime.appendTestRecord(.text("matching select all " + String(index)))
            _ = try runtime.setCustomLabel(id: record.id, label: "matching")
        }
        for index in 0..<8 {
            let record = try runtime.appendTestRecord(.text("other history " + String(index)))
            _ = try runtime.setCustomLabel(id: record.id, label: "other")
        }

        let model = MacClippyDockModel(runtime: runtime)
        model.query = "matching"
        model.reload()
        wait { model.historyItems.count == 12 }

        model.selectAllVisible()

        wait { model.selectionCount == 12 }
        XCTAssertEqual(model.orderedSelectedRecordIDs.count, 12)
        XCTAssertTrue(model.orderedSelectedRecordIDs.allSatisfy { id in
            model.historyItems.contains { $0.id == id }
        })
    }

    @MainActor
    func testHistoryQueryStaysOnLastSuccessUntilReloadCompletes() throws {
        let record = try runtime.appendTestRecord(.text("hello clipboard"))
        _ = try runtime.setCustomLabel(id: record.id, label: "hello")

        let model = MacClippyDockModel(runtime: runtime)
        model.reload()
        wait { !model.isLoading && model.historyQuery == "" }

        model.query = "hello"
        model.reload()
        XCTAssertEqual(model.historyQuery, "")
        wait { !model.isLoading && model.historyQuery == "hello" }
        XCTAssertEqual(model.historyItems.map(\.id), [record.id])
    }

    @MainActor
    func testSwitchingToHistoryWithAQueryReloadsSearch() throws {
        let matching = try runtime.appendTestRecord(.text("matching tab switch"))
        _ = try runtime.setCustomLabel(id: matching.id, label: "matching")
        let other = try runtime.appendTestRecord(.text("other tab switch"))
        _ = try runtime.setCustomLabel(id: other.id, label: "other")

        let model = MacClippyDockModel(runtime: runtime)
        model.reload()
        wait { model.historyItems.count == 2 }

        model.selectTab(.snippets)
        model.query = "matching"
        model.selectTab(.history)
        wait { !model.isLoading && model.historyQuery == "matching" }
        XCTAssertEqual(model.historyItems.map(\.id), [matching.id])
    }

    func testHistoryPageProjectsEveryKindFromMetadataWithoutDecryptingPayloads() throws {
        let text = try runtime.appendTestRecord(
            .text("visible page text"),
            representations: [
                MacClippyClipboardRepresentation(
                    uti: "public.utf8-plain-text",
                    payloadBytes: Data("visible page text".utf8)
                ),
                MacClippyClipboardRepresentation(
                    uti: "com.example.custom",
                    payloadBytes: Data(repeating: 7, count: 2_048)
                )
            ]
        )
        let image = try runtime.appendTestRecord(.image(blobID: "unused", width: 12, height: 34))
        let files = try runtime.appendTestRecord(.files([URL(fileURLWithPath: "/tmp/clip.pdf")]))

        let representationDecrypts = runtime.clipboardStore.representationPayloadDecryptCount
        let envelopeDecrypts = runtime.clipboardStore.recordEnvelopeDecryptCount

        let page = try runtime.historyPage(limit: 16, query: "")
        let textEntry = try XCTUnwrap(page.items.first { $0.id == text.id })
        let imageEntry = try XCTUnwrap(page.items.first { $0.id == image.id })
        let fileEntry = try XCTUnwrap(page.items.first { $0.id == files.id })

        XCTAssertEqual(textEntry.preview, String(text.preview.prefix(2_000)))
        XCTAssertEqual(imageEntry.contentKind, .image)
        XCTAssertEqual(imageEntry.imageDimensions, CGSize(width: 12, height: 34))
        XCTAssertEqual(fileEntry.contentKind, .files)
        XCTAssertEqual(fileEntry.preview, "clip.pdf")
        XCTAssertEqual(fileEntry.fileURLs, [URL(fileURLWithPath: "/tmp/clip.pdf")])
        XCTAssertEqual(fileEntry.typeMetadataSubtitle, "1 file")
        XCTAssertEqual(
            runtime.clipboardStore.representationPayloadDecryptCount,
            representationDecrypts,
            "visible pages must not decrypt clipboard_representations"
        )
        XCTAssertEqual(
            runtime.clipboardStore.recordEnvelopeDecryptCount,
            envelopeDecrypts,
            "visible pages must stay on meta+preview when contentKind is stored"
        )
    }

    func testHTMLHistoryPageUsesPersistedPreviewInsteadOfDecodingTheBody() throws {
        let html = "<p>" + String(repeating: "Hello ", count: 400) + "</p>"
        let meta = try runtime.appendTestRecord(.html(html))

        let page = try runtime.historyPage(limit: 16, query: "")
        let entry = try XCTUnwrap(page.items.first { $0.id == meta.id })

        XCTAssertEqual(entry.contentKind, .html)
        XCTAssertEqual(entry.preview, String(meta.preview.prefix(2_000)))
        XCTAssertLessThan(entry.preview.count, 200)
        XCTAssertFalse(entry.preview.contains("<p>"))
    }

    private func wait(until condition: () -> Bool, timeout: TimeInterval = 2.0) {
        MacClippyTestWait.until(condition, timeout: timeout)
    }
}
