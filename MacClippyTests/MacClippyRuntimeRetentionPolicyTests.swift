import Foundation
import XCTest

@testable import MacClippy
import MacClippyCore

final class MacClippyRuntimeRetentionPolicyTests: XCTestCase {
    func testExplicitRetentionOverrideTakesPrecedenceOverPreferences() throws {
        let fixture = try RetentionRuntimeFixture(maxItemsPreference: 1, override: RetentionPolicy(maxItems: 10))
        defer { fixture.close() }

        let records = try (0..<11).map { index in
            try fixture.runtime.appendTestRecord(.text("record \(index)"))
        }

        fixture.enforceRetention()

        let retainedIDs = try fixture.runtime.clipboardStore.list(limit: 10).map(\.id)
        XCTAssertEqual(retainedIDs.count, 10)
        XCTAssertEqual(Set(retainedIDs), Set(records.dropFirst().map(\.id)))
        XCTAssertEqual(try fixture.runtime.storageUsage().maxItems, 10)
    }

    func testNilRetentionOverrideKeepsShippingDefaultCapacity() throws {
        let fixture = try RetentionRuntimeFixture(maxItemsPreference: 1, override: nil)
        defer { fixture.close() }

        _ = try fixture.runtime.appendTestRecord(.text("first"))
        _ = try fixture.runtime.appendTestRecord(.text("second"))

        fixture.enforceRetention()

        XCTAssertEqual(try fixture.runtime.clipboardStore.list(limit: 10).count, 2)
        XCTAssertEqual(
            try fixture.runtime.storageUsage().maxItems,
            MacClippyRetentionPreferences.defaultMaxItems
        )
    }

    @MainActor
    func testDockPinSuccessPreservesImageAfterSearchDeleteFailure() throws {
        let fixture = try RetentionRuntimeFixture(maxItemsPreference: 10, override: RetentionPolicy(maxImageBytes: 0))
        defer { fixture.close() }
        let runtime = fixture.runtime
        let discarded = try fixture.appendIndexedImage(Data([1]), timestamp: 1, marker: "discarded")
        let originalBytes = try MacClippyMaintenanceImageFixture.makeNoisyPNG(width: 1, height: 1)
        let attachmentBytes = Data("separate clipboard attachment".utf8)
        let attachmentID = try runtime.blobStore.write(attachmentBytes)
        let attachment = MacClippyClipboardRepresentation(
            uti: "public.data", payloadBytes: nil, blobID: attachmentID, payloadState: .spilled
        )
        let saved = try fixture.appendIndexedImage(
            originalBytes, timestamp: 2, marker: "saved", representations: [attachment]
        )
        let board = try runtime.createPinboard(name: "Keep", color: nil)
        try runtime.databases[1].queue.write { connection in
            try connection.execute(sql: """
                CREATE TRIGGER fail_saved_image_search_delete BEFORE DELETE ON macclippy_search_keys
                WHEN OLD.record_id = '\(saved.id.rawValue)' BEGIN
                    SELECT RAISE(ABORT, 'simulated search index write failure');
                END
                """)
        }

        let token = try XCTUnwrap(runtime.beginLifecycle())
        runtime.enforceRetention(for: token)
        XCTAssertTrue(runtime.storageDegradedReasons.contains("deletion-recovery-pending"))
        let pending = try XCTUnwrap(runtime.clipboardStore.pendingDeletions().first { $0.recordIDs.contains(saved.id) })
        XCTAssertTrue(pending.blobIDs.isSuperset(of: [saved.blobID, attachmentID]))
        XCTAssertEqual(try runtime.clipboardStore.list(limit: 2).map(\.id), [saved.id])

        try pinFromDock(saved.id, to: board, runtime: runtime)
        XCTAssertEqual(try runtime.pinboardStore.fetch(id: board.id).itemIDs, [saved.id])
        try runtime.databases[1].queue.write { connection in
            try connection.execute(sql: "DROP TRIGGER fail_saved_image_search_delete")
        }
        runtime.enforceRetention(for: token)

        XCTAssertEqual(try runtime.clipboardStore.list(limit: 2).map(\.id), [saved.id])
        XCTAssertEqual(
            try runtime.clipboardStore.body(for: saved.id), .image(blobID: saved.blobID, width: 1, height: 1)
        )
        XCTAssertEqual(try runtime.blobStore.read(id: saved.blobID), originalBytes)
        XCTAssertEqual(try runtime.clipboardStore.representations(for: saved.id), [attachment])
        XCTAssertEqual(try runtime.blobStore.read(id: attachmentID), attachmentBytes)
        XCTAssertEqual(try runtime.pinboardStore.fetch(id: board.id).itemIDs, [saved.id])
        XCTAssertEqual(try runtime.searchStore.search(query: "saved", limit: 2).map(\.id), [saved.id])
        XCTAssertFalse(try runtime.blobStore.contains(id: discarded.blobID))
        XCTAssertTrue(try runtime.searchStore.search(query: "discarded", limit: 2).isEmpty)
        XCTAssertTrue(try runtime.clipboardStore.pendingDeletions().isEmpty)
    }

    @MainActor
    private func pinFromDock(_ id: RecordID, to board: Pinboard, runtime: MacClippyRuntime) throws {
        let model = MacClippyDockModel(runtime: runtime, defaults: runtime.preferencesDefaults)
        model.pinboards = try runtime.pinboardSummaries()
        let previouslyCapturing = MacClippyMainHop.isCapturingForTesting
        MacClippyMainHop.setCaptureForTesting(true)
        defer { MacClippyMainHop.setCaptureForTesting(previouslyCapturing) }
        model.pinSelected(to: board.id, ids: [id])
        model.workQueue.sync {}
        MacClippyMainHop.flushCapturedWork()
        XCTAssertEqual(model.actionFeedback, .pinnedTo(boardName: board.name))
        model.reloadQueue.sync {}
        model.workQueue.sync {}
        MacClippyMainHop.flushCapturedWork()
    }

    func testUnreadableDirectoryPreservesAllMeasuredHistoryBudgets() throws {
        let fixture = try RetentionRuntimeFixture(maxItemsPreference: 10, override: nil)
        defer { fixture.close() }
        let runtime = fixture.runtime
        _ = try runtime.appendTestRecord(.text("history budget"))
        let before = try runtime.storageUsage()
        let directory = runtime.paths.rootURL.appendingPathComponent("unreadable")
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data([37]).write(to: directory.appendingPathComponent("allocated"))
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        XCTAssertThrowsError(try MacClippyStorageDashboardPolicy.directoryAllocatedByteCount(at: runtime.paths.rootURL))
        let unavailable = try runtime.storageUsage()
        let rows = MacClippyStorageDashboardPolicy.rows(from: unavailable)
        XCTAssertEqual(rows.map(\.kind), [.items, .images, .total])
        XCTAssertEqual(rows, MacClippyStorageDashboardPolicy.rows(from: before))
        XCTAssertEqual(unavailable.itemCount, 1)
        XCTAssertEqual(unavailable.diskUsageLabel, "Unavailable")
        XCTAssertEqual(before.diskUsageLabel, MacClippyStorageDashboardPolicy.formattedByteCount(before.totalBytes))
        var empty = before
        empty.totalBytes = 0
        XCTAssertEqual(empty.diskUsageLabel, "0 B")
    }

    func testStorageUsageSeparatesUnpinnedPayloadsFromDiskAllocation() throws {
        let fixture = try RetentionRuntimeFixture(maxItemsPreference: 10, override: nil)
        defer { fixture.close() }
        let runtime = fixture.runtime
        let text = try runtime.appendTestRecord(.text("hello"))
        let image = try runtime.appendTestRecord(.image(blobID: "unused", width: 1, height: 1))
        let board = try runtime.createPinboard(name: "Pinned", color: nil)
        try runtime.pin(recordID: image.id, to: board.id)
        let textBytes = try runtime.clipboardStore.storageFootprint(for: text.id).inlineBytes

        let usage = try runtime.storageUsage()
        let unprotected = try XCTUnwrap(usage.unprotectedHistory)
        XCTAssertEqual(usage.itemCount, 2)
        XCTAssertGreaterThan(usage.imageBytes, 0)
        XCTAssertEqual(unprotected.itemCount, 1)
        XCTAssertEqual(unprotected.payloadBytes, Int64(textBytes))
        XCTAssertGreaterThan(usage.totalBytes, unprotected.payloadBytes)

        let thumbnail = runtime.paths.thumbnailsURL.appendingPathComponent("disk-accounting-fixture")
        try Data(repeating: 0xA5, count: 262_144).write(to: thumbnail)
        let withThumbnail = try runtime.storageUsage()
        XCTAssertGreaterThan(withThumbnail.totalBytes, usage.totalBytes)
        XCTAssertEqual(withThumbnail.unprotectedHistory, unprotected)

        guard case let .image(blobID, _, _) = try runtime.clipboardStore.body(for: image.id) else {
            return XCTFail("Expected the pinned image fixture")
        }
        try runtime.blobStore.delete(id: blobID)
        let withMissingPayload = try runtime.storageUsage()
        XCTAssertGreaterThan(withMissingPayload.totalBytes, 0)
        XCTAssertTrue(MacClippyStorageDashboardPolicy.rows(from: withMissingPayload).isEmpty)
    }
}

private final class RetentionRuntimeFixture {
    private let rootURL: URL
    private let defaults: UserDefaults
    private let defaultsSuiteName: String
    private let pasteboardEnvironment: MacClippyAppTestPasteboardEnvironment
    let runtime: MacClippyRuntime

    init(maxItemsPreference: Int, override: RetentionPolicy?) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MacClippyRetentionPolicy-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defaultsSuiteName = "MacClippyRetentionPolicy.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.set(maxItemsPreference, forKey: MacClippyRetentionPreferences.maxItemsKey)
        pasteboardEnvironment = MacClippyAppTestPasteboardEnvironment(
            label: "MacClippyRetentionPolicy",
            sourceAppBundleID: { "com.example.macclippy-retention-test" }
        )
        runtime = try MacClippyRuntime(
            paths: MacClippyPaths(rootURL: rootURL),
            observer: pasteboardEnvironment.observer,
            pasteInjector: pasteboardEnvironment.injector,
            retentionPolicyOverride: override,
            enableSnippetExpansion: false,
            preferencesDefaults: defaults
        )
    }

    func enforceRetention() {
        guard let lifecycleToken = runtime.beginLifecycle() else {
            XCTFail("expected a lifecycle token")
            return
        }
        runtime.enforceRetention(for: lifecycleToken)
    }

    func appendIndexedImage(
        _ bytes: Data, timestamp: TimeInterval, marker: String, representations: [MacClippyClipboardRepresentation] = []
    ) throws -> (id: RecordID, blobID: String) {
        let blobID = try runtime.blobStore.write(bytes)
        let image = try runtime.clipboardStore.append(
            .image(blobID: blobID, width: 1, height: 1),
            representations: representations,
            now: Date(timeIntervalSince1970: timestamp)
        )
        try runtime.searchStore.upsert(id: image.id, text: marker)
        return (image.id, blobID)
    }

    func close() {
        runtime.closeForTesting()
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: rootURL)
    }
}
