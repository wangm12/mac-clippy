#if MACCLIPPY_E2E
import AppKit
import Foundation
import QuartzCore
import MacClippyCore
import MacClippyPlatform

@MainActor
extension AppDelegate {
    func showE2EPanel(acceptedAt: UInt64, activateApplication: Bool = true) async -> MacClippyE2EControlResponse {
        guard let controller = dockController else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "dock-unavailable")
        }
        MacClippyE2EUIInteractionProbe.shared.start()
        if activateApplication { activateE2EForVisibleUI(controller) }
        if ProcessInfo.processInfo.environment["MACCLIPPY_E2E_REDUCE_MOTION"] == "1" {
            controller.reduceMotionOverride = true
        }
        controller.show()
        if let width = ProcessInfo.processInfo.environment["MACCLIPPY_E2E_PANEL_WIDTH"].flatMap(Double.init),
           width >= 800, width <= 1_440, let panel = controller.panel {
            var frame = panel.frame
            frame.size.width = width
            panel.setFrame(frame, display: true)
        }
        guard await waitForE2EPanel(controller) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "panel-interactive-timeout")
        }
        if ProcessInfo.processInfo.environment["MACCLIPPY_E2E_SOLID_BACKDROP"] == "1" {
            controller.panelContentView?.backdropView.applyTransparencyPolicy(reduceTransparency: true)
            await flushE2EPanelRendering(controller)
        }
        if ProcessInfo.processInfo.environment["MACCLIPPY_E2E_HOST_RESPONDER"] == "1" {
            controller.panel?.makeFirstResponder(controller.hostingView)
            await flushE2EPanelRendering(controller)
        }
        let completed = DispatchTime.now().uptimeNanoseconds
        return MacClippyE2EControlResponse(
            isOK: true,
            visibleCount: controller.model.visibleItems.count,
            uiLatencyMilliseconds: Double(completed - acceptedAt) / 1_000_000,
            panelVisible: controller.panel?.isVisible == true
        )
    }

    func hideE2EPanel(acceptedAt: UInt64) async -> MacClippyE2EControlResponse {
        guard let controller = dockController else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "dock-unavailable")
        }
        controller.hide()
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while controller.panel?.isVisible == true,
              DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let completed = DispatchTime.now().uptimeNanoseconds
        return MacClippyE2EControlResponse(
            isOK: controller.panel?.isVisible != true,
            errorCode: controller.panel?.isVisible == true ? "panel-hide-timeout" : nil,
            uiLatencyMilliseconds: Double(completed - acceptedAt) / 1_000_000,
            panelVisible: controller.panel?.isVisible == true
        )
    }

    func searchE2EUI(
        _ request: MacClippyE2EControlRequest,
        acceptedAt _: UInt64
    ) async -> MacClippyE2EControlResponse {
        guard let controller = dockController,
              let query = request.query,
              !query.isEmpty else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "search-query-required")
        }
        guard let panel = await prepareNativeSearchPanel(controller) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "panel-interactive-timeout")
        }
        if let requiredID = request.recordID,
           controller.model.visibleItems.contains(where: { $0.id.rawValue == requiredID }) {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "search-target-already-on-initial-page")
        }
        controller.enterSearchMode()
        guard let editor = await waitForNativeSearchEditor(controller), editor.string.isEmpty else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "search-field-not-ready")
        }
        guard let (firstKeyAt, finalKeyAt) = typeSearchQuery(query, in: panel, editor: editor) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "search-key-not-delivered")
        }
        let deadline = finalKeyAt + UInt64(max(1, min(request.timeoutSeconds ?? 30, 120)) * 1_000_000_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if !controller.model.isLoading, controller.model.historyQuery == query, controller.model.query == query,
               panel.isVisible, panel.isKeyWindow, let contentView = panel.contentView {
                await flushE2EPanelRendering(controller)
                let visibleItems = controller.model.visibleItems
                let firstID = visibleItems.first?.id.rawValue
                if let requiredID = request.recordID, firstID != requiredID { continue }
                if renderedSearchResult(in: contentView, firstID: firstID, panelFrame: panel.frame) {
                    let completed = DispatchTime.now().uptimeNanoseconds
                    return MacClippyE2EControlResponse(
                        isOK: true, message: "native-field-editor",
                        matchedRecordIDs: visibleItems.map { $0.id.rawValue },
                        hitCount: visibleItems.count, visibleCount: visibleItems.count,
                        elapsedMilliseconds: Double(completed - firstKeyAt) / 1_000_000,
                        uiLatencyMilliseconds: Double(completed - finalKeyAt) / 1_000_000,
                        panelVisible: true, searchCompleted: true
                    )
                }
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let detail = "field=\(editor.string) query=\(controller.model.query) applied=\(controller.model.historyQuery)"
        return MacClippyE2EControlResponse(isOK: false, errorCode: "ui-search-timeout", message: detail)
    }

    private func prepareNativeSearchPanel(_ controller: MacClippyDockController) async -> NSPanel? {
        activateE2EForVisibleUI(controller)
        if controller.panel?.isVisible != true { controller.show() }
        if !controller.model.query.isEmpty { controller.model.clearSearchQuery() }
        guard await waitForE2EPanel(controller), await waitForE2ESearch(controller, query: "") else { return nil }
        return controller.panel
    }

    private func typeSearchQuery(_ query: String, in panel: NSPanel, editor: NSTextView) -> (UInt64, UInt64)? {
        let firstKeyAt = DispatchTime.now().uptimeNanoseconds
        var finalKeyAt = firstKeyAt
        for character in query {
            let text = String(character)
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: 0
            ), panel.isKeyWindow, panel.firstResponder === editor else {
                return nil
            }
            finalKeyAt = DispatchTime.now().uptimeNanoseconds
            panel.sendEvent(event)
        }
        return (firstKeyAt, finalKeyAt)
    }

    private func waitForNativeSearchEditor(_ controller: MacClippyDockController) async -> NSTextView? {
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let panel = controller.panel, panel.isKeyWindow, let view = panel.contentView,
               let field = controller.firstTextField(in: view) as? MacClippyIMESearchField,
               let editor = field.currentEditor() as? NSTextView, panel.firstResponder === editor {
                return editor
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return nil
    }

    private func renderedSearchResult(in view: NSView, firstID: String?, panelFrame: NSRect) -> Bool {
        var pending: [Any] = view.accessibilityChildren() ?? []
        while let child = pending.popLast() {
            // SwiftUI exposes dynamic AX nodes that implement these selectors
            // without declaring conformance to AppKit's entire accessibility protocol.
            let element = child as AnyObject
            let matches: Bool
            if let firstID {
                matches = element.accessibilityIdentifier?() == "clipboard-card-\(firstID)"
            } else {
                let value: Any? = element.accessibilityValue?()
                matches = element.accessibilityLabel?() == "No matches" || value as? String == "No matches"
            }
            if matches, element.accessibilityFrame?().intersects(panelFrame) == true { return true }
            pending.append(contentsOf: element.accessibilityChildren?() ?? [])
        }
        return false
    }

    func runE2EPreviewLoop(
        _ request: MacClippyE2EControlRequest
    ) async -> MacClippyE2EControlResponse {
        guard let controller = dockController,
              let query = request.query,
              !query.isEmpty else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "preview-query-required")
        }
        activateE2EForVisibleUI(controller)
        if controller.panel?.isVisible != true {
            controller.show()
        }
        guard await waitForE2EPanel(controller) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "panel-interactive-timeout")
        }
        controller.enterSearchMode()
        guard await prepareE2EModelSearch(controller, query: query) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "preview-item-search-timeout")
        }
        controller.setSearchMode(false)
        controller.model.ensureFocusedSelection()
        let cycleCount = min(max(request.cycles ?? 10, 1), 1_000)
        let started = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<cycleCount {
            controller.showPreview()
            guard await waitForE2EPreview(controller) else {
                return MacClippyE2EControlResponse(isOK: false, errorCode: "preview-render-timeout")
            }
            controller.hidePreview()
            guard await waitForE2EPreviewHidden(controller) else {
                return MacClippyE2EControlResponse(isOK: false, errorCode: "preview-close-timeout")
            }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        return MacClippyE2EControlResponse(
            isOK: true,
            recordCount: cycleCount,
            elapsedMilliseconds: Double(elapsed) / 1_000_000,
            previewVisible: false,
            previewContentReady: true
        )
    }
    func activateE2EForVisibleUI(_ controller: MacClippyDockController) {
        controller.e2eFocusDiagnostic = { [weak e2eIsolation] detail in
            e2eIsolation?.recordDiagnostic(
                category: "native-focus", error: NSError(domain: detail, code: 0)
            )
        }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.pasteTargetApplication = NSRunningApplication.current
    }

    func waitForE2EPanel(_ controller: MacClippyDockController) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let panel = controller.panel,
               panel.isVisible,
               panel.isKeyWindow,
               !controller.model.isLoading,
               panel.contentView?.window != nil {
                // Reused mounted carousels need not emit another onAppear.
                // Measure the flushed visible surface, not its animation hint.
                await flushE2EPanelRendering(controller)
                let foregroundLayer = controller.panelContentView?.foregroundView.layer
                let visibleOpacity = foregroundLayer?.presentation()?.opacity
                    ?? foregroundLayer?.opacity
                    ?? 0
                if visibleOpacity >= 0.5 {
                    return true
                }
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    func waitForE2ESearch(
        _ controller: MacClippyDockController,
        query: String
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if controller.model.query == query,
               controller.model.historyQuery == query,
               !controller.model.isLoading,
               controller.panel?.isVisible == true,
               controller.panel?.isKeyWindow == true {
                await flushE2EPanelRendering(controller)
                return controller.panel?.isVisible == true
                    && controller.panel?.isKeyWindow == true
                    && controller.panel?.contentView?.window != nil
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    func prepareE2EModelSearch(
        _ controller: MacClippyDockController,
        query: String
    ) async -> Bool {
        if controller.model.historyQuery == query,
           !controller.model.isLoading {
            let transitionQuery = query == "mce5oldneedle" ? "mce5commonneedle" : "mce5oldneedle"
            controller.model.replaceSearchQuery(transitionQuery)
            controller.model.reload()
            guard await waitForE2ESearch(controller, query: transitionQuery) else { return false }
        }
        controller.model.replaceSearchQuery(query)
        controller.model.reload()
        return await waitForE2ESearch(controller, query: query)
    }

    func waitForE2EPreview(_ controller: MacClippyDockController) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if controller.interactionMode == .preview,
               controller.previewPanel?.isVisible == true,
               (controller.previewPanel?.alphaValue ?? 0) >= 0.99,
               controller.previewPerformanceSignpostID == nil,
               controller.model.previewError == nil,
               isE2EPreviewContentReady(controller) {
                controller.previewPanel?.contentView?.layoutSubtreeIfNeeded()
                controller.previewPanel?.contentView?.displayIfNeeded()
                CATransaction.flush()
                await Task.yield()
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    private func isE2EPreviewContentReady(_ controller: MacClippyDockController) -> Bool {
        guard let content = controller.previewHostingView?.rootView.content else { return false }
        switch content {
        case .loading, .error:
            return false
        default:
            return true
        }
    }

    func waitForE2EPreviewHidden(_ controller: MacClippyDockController) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if controller.previewPanel?.isVisible != true,
               controller.interactionMode != .preview {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    func flushE2EPanelRendering(_ controller: MacClippyDockController) async {
        controller.panel?.contentView?.layoutSubtreeIfNeeded()
        controller.panel?.contentView?.displayIfNeeded()
        CATransaction.flush()
        await Task.yield()
    }

    func setE2EReviewAppearance(_ appearance: String?) -> MacClippyE2EControlResponse {
        switch appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "system": NSApp.appearance = nil
        default: return MacClippyE2EControlResponse(isOK: false, errorCode: "invalid-appearance")
        }
        return MacClippyE2EControlResponse(isOK: true, message: NSApp.effectiveAppearance.name.rawValue)
    }

    /// Render production surfaces using only the isolated run's records.
    /// This does not claim coverage of the keyboard or menu activation path.
    func showE2EReviewSurface(_ surface: String?) -> MacClippyE2EControlResponse {
        guard let controller = dockController else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "dock-unavailable")
        }
        guard let surface, ["preview", "details", "edit", "pinboard", "settings"].contains(surface) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "invalid-review-surface")
        }
        if surface == "settings" {
            controller.openSettingsAfterHide()
            return MacClippyE2EControlResponse(isOK: true)
        }
        guard controller.panel?.isVisible == true else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "panel-hidden")
        }
        if surface == "pinboard" {
            controller.model.presentCreateCategory()
            return MacClippyE2EControlResponse(isOK: true)
        }
        guard let item = controller.model.visibleItems.first(where: { $0.supportsPlainCopy }) else {
            return MacClippyE2EControlResponse(isOK: false, errorCode: "text-fixture-required")
        }
        if surface == "preview" {
            controller.showPreview(for: .item(item.id))
        } else {
            controller.showDetails(editing: surface == "edit" ? .content : .none, targetID: item.id)
        }
        return MacClippyE2EControlResponse(isOK: true, recordID: item.id.rawValue)
    }
}
#endif
