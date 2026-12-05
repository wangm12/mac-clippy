import Foundation
import XCTest

@MainActor
final class MacClippyUITests: XCTestCase {
    func testApplicationLaunches() throws {
        let application = try launchIsolatedApplication()
        application.terminate()
    }

    func testTypingFindsARecordBeyondTheInitialHistoryPage() throws {
        continueAfterFailure = false
        let application = try launchIsolatedApplication()
        defer { application.terminate() }
        let prefix = "input" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        // Digits commit directly under both Latin and Pinyin input sources.
        let query = String(UInt64.random(in: 1_000_000_000...9_999_999_999))
        let capture = try runFixtureDriver("capture", arguments: ["--token", query, "--text", query])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(capture.utf8)) as? [String: Any])
        let response = try XCTUnwrap(json["capture"] as? [String: Any])
        let recordID = try XCTUnwrap(response["recordID"] as? String)
        for index in 0..<17 {
            let token = prefix + String(index)
            _ = try runFixtureDriver("capture", arguments: ["--token", token, "--text", token])
        }
        try showPanel(in: application)
        let result = application.descendants(matching: .any)
            .matching(identifier: "clipboard-card-\(recordID)").firstMatch
        XCTAssertFalse(result.exists)
        let field = application.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText(query)
        XCTAssertTrue(result.waitForExistence(timeout: 5), failureContext(application))
        XCTAssertTrue(result.isHittable)
    }

    func testGeneralSettingsShowsDiskAndCleanupUsage() throws {
        continueAfterFailure = false
        let application = try launchIsolatedApplication()
        defer { application.terminate() }
        try showPanel(in: application)
        clickOnce("macClippy.settingsButton", offset: .zero, in: application)
        let settings = application.windows.containing(.any, identifier: "macClippy.settings.sidebar.general").firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let labels = [
            "Library on disk", "Unpinned items", "Image payloads (including pinned)", "Unpinned history payloads"
        ]
        for label in labels {
            let title = settings.staticTexts.matching(identifier: label).firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: 5), "\(label)\n\(settings.debugDescription)")
        }
    }

    func testNativeInputCanary() throws {
        try exerciseInputCanary(panel: false)
    }

    func testDockPanelInputCanary() throws {
        try exerciseInputCanary(panel: true)
    }

    func testBareDockPanelInputCanary() throws {
        try exerciseInputCanary(panel: true, bare: true)
    }

    func testStyledNativeInputCanary() throws {
        try exerciseInputCanary(panel: false, styled: true)
    }

    private func exerciseInputCanary(panel: Bool, bare: Bool = false, styled: Bool = false) throws {
        let application = try launchIsolatedApplication(
            inputCanary: true, inputPanel: panel, inputBare: bare, inputStyled: styled)
        defer { application.terminate() }
        application.activate()
        _ = try controlRequest("native-host-show")
        for (title, expected) in [("Plain SwiftUI", "Plain count: 1"),
                                  ("Bordered SwiftUI", "Bordered count: 1"),
                                  ("AppKit count: 0", "AppKit count: 1")] {
            let button = application.buttons[title]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            let coordinate = button.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
            coordinate.hover()
            coordinate.click()
            let result = application.descendants(matching: .any).matching(identifier: expected).firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 5),
                          "\(title) did not respond\n\(failureContext(application))")
        }
    }

    func testChromeRespondsToOneClickAtCenterAndEdges() throws {
        continueAfterFailure = false
        let application = try launchIsolatedApplication()
        defer { application.terminate() }
        let offsets: [CGVector] = [.zero, .init(dx: -14, dy: 0), .init(dx: 14, dy: 0),
                                   .init(dx: 0, dy: -14), .init(dx: 0, dy: 14)]
        for offset in offsets {
            try showPanel(in: application)
            clickOnce("macClippy.searchFiltersButton", offset: offset, in: application)
            let filters = application.staticTexts["Filters"]
            XCTAssertTrue(filters.waitForExistence(timeout: 5),
                          "One filter click at \(offset) must open filters\n\(failureContext(application))")
            application.typeKey(.escape, modifierFlags: [])
            waitForDismissal(filters)

            try showPanel(in: application)
            clickOnce("macClippy.moreActionsButton", offset: offset, in: application)
            let menuItem = application.menuItems["New Pinboard…"]
            XCTAssertTrue(menuItem.waitForExistence(timeout: 5),
                          "One More click at \(offset) must open its menu\n\(failureContext(application))")
            application.typeKey(.escape, modifierFlags: [])
            waitForDismissal(menuItem)

            try showPanel(in: application)
            clickOnce("macClippy.settingsButton", offset: offset, in: application)
            let settings = application.windows.containing(
                .any, identifier: "macClippy.settings.sidebar.general").firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 5),
                          "One Settings click at \(offset) must open settings\n\(failureContext(application))")
            settings.buttons[XCUIIdentifierCloseWindow].click()
            waitForDismissal(settings)
        }
    }

    func testNativeNavigationRespondsToOneClick() throws {
        try exerciseNativeNavigation(held: false)
    }

    func testNativeNavigationWithHeldClick() throws {
        try exerciseNativeNavigation(held: true)
    }

    func testNativeNavigationWithSolidBackdrop() throws {
        try exerciseNativeNavigation(held: false, solidBackdrop: true)
    }

    func testNativeNavigationAtCompactWidth() throws {
        try exerciseNativeNavigation(held: false, panelWidth: 1_024)
    }

    func testNativeNavigationWithReducedMotion() throws {
        try exerciseNativeNavigation(held: false, reduceMotion: true)
    }

    func testNativeNavigationWithHostingResponder() throws {
        try exerciseNativeNavigation(held: false, hostResponder: true)
    }

}

extension MacClippyUITests {
    private func exerciseNativeNavigation(
        held: Bool, solidBackdrop: Bool = false, panelWidth: Int? = nil,
        reduceMotion: Bool = false, hostResponder: Bool = false
    ) throws {
        continueAfterFailure = false
        let application = try launchIsolatedApplication(
            solidBackdrop: solidBackdrop, panelWidth: panelWidth,
            reduceMotion: reduceMotion, hostResponder: hostResponder)
        defer { application.terminate() }
        try showPanel(in: application)
        if solidBackdrop {
            let data = Data(try controlRequest("metrics").utf8)
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let response = try XCTUnwrap(result["response"] as? [String: Any])
            let readiness = try XCTUnwrap(response["panelReadiness"] as? [String: Bool])
            XCTAssertEqual(readiness["glassBackdrop"], false)
        }
        let snippets = application.buttons["Snippets"]
        XCTAssertTrue(snippets.waitForExistence(timeout: 5))
        XCTAssertTrue(snippets.isEnabled)
        let coordinate = snippets.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
        coordinate.hover()
        if held {
            coordinate.click(forDuration: 0.15, thenDragTo: coordinate)
        } else {
            coordinate.click()
        }
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: snippets)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed,
                       "One native navigation click must select Snippets\n\(failureContext(application))")
    }

    private func clickOnce(_ identifier: String, offset: CGVector, in application: XCUIApplication) {
        let control = application.descendants(matching: .any).matching(identifier: identifier).firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 5), "Missing chrome control: \(identifier)")
        XCTAssertTrue(control.isHittable, "Chrome control is not hittable: \(identifier)")
        XCTAssertTrue(control.isEnabled, "Chrome control is disabled: \(identifier)")
        XCTAssertEqual(control.frame.width, 36, accuracy: 1)
        XCTAssertEqual(control.frame.height, 36, accuracy: 1)
        // A coordinate click must hit the circle, including unpainted pixels;
        // accessibility performPress would not detect the original dead area.
        let coordinate = control.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).withOffset(offset)
        coordinate.hover()
        if control.elementType == .menuButton {
            coordinate.click()
        } else {
            coordinate.click(forDuration: 0.15, thenDragTo: coordinate)
        }
    }

    private func waitForDismissal(_ element: XCUIElement) {
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
    }

    private func showPanel(in application: XCUIApplication) throws {
        // Coordinate clicks do not establish application activation. Make the
        // fixture's foreground state explicit before testing its hit regions.
        application.activate()
        _ = try controlRequest("panel-show")
    }

    private func failureContext(_ application: XCUIApplication) -> String {
        let metrics = (try? controlRequest("metrics")) ?? "Metrics unavailable"
        return "\(application.debugDescription)\n\(metrics)"
    }

    private func controlRequest(_ command: String) throws -> String {
        try runFixtureDriver("request", arguments: ["--control-command", command, "--socket-timeout", "30"])
    }

    private func runFixtureDriver(_ command: String, arguments: [String]) throws -> String {
        let environment = ProcessInfo.processInfo.environment
        let root = try XCTUnwrap(environment["MACCLIPPY_E2E_ROOT"])
        let runID = try XCTUnwrap(environment["MACCLIPPY_E2E_RUN_ID"])
        let driver = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/e2e/macclippy-phase5.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [driver.path, command, "--root", root, "--run-id", runID] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let response = String(data: data, encoding: .utf8) ?? "Invalid control response"
        XCTAssertEqual(process.terminationStatus, 0, response)
        return response
    }

    private func launchIsolatedApplication(
        solidBackdrop: Bool = false, inputCanary: Bool = false, inputPanel: Bool = false,
        inputBare: Bool = false, inputStyled: Bool = false, panelWidth: Int? = nil,
        reduceMotion: Bool = false, hostResponder: Bool = false
    ) throws -> XCUIApplication {
        let environment = ProcessInfo.processInfo.environment
        guard let root = environment["MACCLIPPY_E2E_ROOT"],
              let runID = environment["MACCLIPPY_E2E_RUN_ID"],
              UUID(uuidString: runID) != nil,
              FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: root)
                    .appendingPathComponent(".macclippy-e2e-root.json")
                    .path
              ) else {
            throw XCTSkip("Set up a marked E2E root before launching the isolated UI target.")
        }

        let application = XCUIApplication()
        application.launchEnvironment["MACCLIPPY_E2E_ROOT"] = root
        application.launchEnvironment["MACCLIPPY_E2E_RUN_ID"] = runID
        if solidBackdrop { application.launchEnvironment["MACCLIPPY_E2E_SOLID_BACKDROP"] = "1" }
        if inputCanary { application.launchEnvironment["MACCLIPPY_E2E_INPUT_CANARY"] = "1" }
        if inputPanel { application.launchEnvironment["MACCLIPPY_E2E_INPUT_PANEL"] = "1" }
        if inputBare { application.launchEnvironment["MACCLIPPY_E2E_INPUT_BARE"] = "1" }
        if inputStyled { application.launchEnvironment["MACCLIPPY_E2E_INPUT_STYLED"] = "1" }
        if let panelWidth { application.launchEnvironment["MACCLIPPY_E2E_PANEL_WIDTH"] = String(panelWidth) }
        if reduceMotion { application.launchEnvironment["MACCLIPPY_E2E_REDUCE_MOTION"] = "1" }
        if hostResponder { application.launchEnvironment["MACCLIPPY_E2E_HOST_RESPONDER"] = "1" }
        application.launch()

        // The isolated app starts as a background accessory. Foreground state
        // is optional until a test explicitly asks to show a native surface.
        let running = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                format: "state == %d OR state == %d",
                XCUIApplication.State.runningForeground.rawValue,
                XCUIApplication.State.runningBackground.rawValue),
            object: application
        )
        let paths = ["control.sock", "databases/clipboard.sqlite", "databases/search.sqlite",
                     "databases/pinboards.sqlite", "databases/snippets.sqlite"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                paths.allSatisfy {
                    FileManager.default.fileExists(atPath: URL(fileURLWithPath: root).appendingPathComponent($0).path)
                }
            }, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [running, ready], timeout: 10), .completed,
            "Mac Clippy did not finish isolated startup (state: \(application.state.rawValue))")
        return application
    }
}
