import AppKit
import Foundation
import MacClippyCore
import MacClippyPlatform
import SwiftUI

// Defaults to the production main hop; injectable so lifecycle tests can delay
// and reorder the real queue callbacks deterministically.
typealias MacClippyQueuePasteMainHop = @Sendable (@escaping @MainActor () -> Void) -> Void

extension MacClippyDockModel {
    /// Mixed-content sequential queue paste for the current ordered multi-
    /// selection. Processes the selected IDs one at a time in visual order,
    /// injecting a separate Cmd+V per record so mixed selections (text + image
    /// + files) can each be consumed by the target app. Session/operation
    /// generation guards match pasteSelectedAll so a stale completion from a
    /// previous dock session cannot mutate state or close a newly reopened dock.
    /// A single-selection fallback routes through the existing pasteFocused
    /// path, matching pasteSelectedAll's fallback. Full success (every record
    /// injected, no unavailable and no manual stop) closes the dock through the
    /// existing completion. A screen-level toast reports partial and interrupted
    /// queues after the panel has yielded to the receiving application.
    func pasteQueued(
        completion: @escaping @MainActor @Sendable () -> Void,
        enqueueMainHop: @escaping MacClippyQueuePasteMainHop = { work in
            MacClippyMainHop.async(work)
        }
    ) {
        guard selectionIsReady else { return }
        guard selectedTab != .snippets, hasMultipleSelection else {
            pasteFocused(completion: completion)
            return
        }
        let orderedIDs = orderedSelectedRecordIDs
        guard !orderedIDs.isEmpty else { return }

        beginUserOperation()
        let cancellationToken = MacClippyCancellationToken()
        queuePasteCancellationToken = cancellationToken
        let opGeneration = operationGeneration
        let session = sessionGeneration
        let runtime = runtime
        let targetPID = pasteTargetProcessIdentifier
        let beforePaste = beforePasteHook
        let sideEffectGate = MacClippyPasteInjectionGate()
        self.sideEffectGate = sideEffectGate
        clearActionError()

        workQueue.async { [weak self, runtime, cancellationToken, sideEffectGate] in
            let result = Result {
                try runtime.pasteQueued(
                    ids: orderedIDs,
                    shouldCancel: { cancellationToken.isCancelled },
                    beforePaste: beforePaste,
                    sideEffectGate: sideEffectGate,
                    targetProcessIdentifier: targetPID,
                    onProgress: { [weak self] done, total in
                        enqueueMainHop { [weak self] in
                            guard let self,
                                  self.sessionGeneration == session,
                                  self.operationGeneration == opGeneration,
                                  self.queuePasteCancellationToken === cancellationToken else { return }
                            self.queuePasteProgress = (done, total)
                        }
                    }
                )
            }
            enqueueMainHop { [weak self] in
                self?.finishQueuedPaste(
                    result: result,
                    selectedCount: orderedIDs.count,
                    generation: (session, opGeneration),
                    cancellationToken: cancellationToken,
                    completion: completion
                )
            }
        }
    }

    private func finishQueuedPaste(
        result: Result<MacClippyQueuePasteResult, Error>,
        selectedCount: Int,
        generation: (session: UInt, operation: UInt),
        cancellationToken: MacClippyCancellationToken,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        let isCurrent = sessionGeneration == generation.session && operationGeneration == generation.operation
            && queuePasteCancellationToken === cancellationToken
        let feedback = queueFeedback(for: result, selectedCount: selectedCount, isCurrent: isCurrent)
        guard isCurrent else {
            if feedback.isIncompleteQueueFeedback { actionToastHandler?(feedback) }
            return
        }
        queuePasteCancellationToken = nil
        queuePasteProgress = nil
        if case let .queuePasteFailed(_, _, _, reason) = feedback { setActionError(reason) }
        showActionFeedback(feedback)
        if feedback.isIncompleteQueueFeedback {
            finishHiddenQueueSession?()
        } else {
            completion()
        }
    }

    private func queueFeedback(
        for result: Result<MacClippyQueuePasteResult, Error>, selectedCount: Int, isCurrent: Bool
    ) -> MacClippyDockActionFeedback {
        switch result {
        case let .success(.completed(pasted, unavailable, kinds)):
            if unavailable.isEmpty { return .queuePasteCompleted(injectedCount: pasted.count, unavailableCount: 0) }
            return .queuePastePartial(injectedCount: pasted.count, unavailableCount: unavailable.count,
                                      unavailableKinds: kinds)
        case let .success(.preparedForManualPaste(pasted, unavailable, _, _, remaining)) where isCurrent:
            return .queuePasteManualStop(injectedCount: pasted.count, remainingCount: remaining.count,
                                         unavailableCount: unavailable.count)
        case let .success(.cancelled(pasted, unavailable, _, remaining)),
             let .success(.preparedForManualPaste(pasted, unavailable, _, _, remaining)):
            return .queuePasteCancelled(injectedCount: pasted.count, remainingCount: remaining.count,
                                        unavailableCount: unavailable.count)
        case let .success(.failed(pasted, unavailable, _, _, failure, remaining)):
            return .queuePasteFailed(injectedCount: pasted.count, remainingCount: remaining.count,
                                     unavailableCount: unavailable.count, reason: failure.localizedDescription)
        case let .failure(error):
            let failure = error as? MacClippyQueuedPasteReadFailure
            let reason = MacClippyUserFacingError.message(for: failure?.cause ?? error)
            return .queuePasteFailed(injectedCount: failure?.injectedCount ?? 0,
                                     remainingCount: failure?.remainingCount ?? selectedCount,
                                     unavailableCount: failure?.unavailableCount ?? 0, reason: reason)
        }
    }

    func deleteSelected(confirmedIDs: [RecordID]? = nil) {
        guard confirmedIDs != nil || selectionIsReady else { return }
        guard confirmedIDs != nil || (selectedTab != .snippets && hasAnySelectedRecords) else {
            deleteFocused()
            return
        }
        let orderedIDs = confirmedIDs ?? orderedSelectedRecordIDs
        guard !orderedIDs.isEmpty else { return }

        beginUserOperation()
        let opGeneration = operationGeneration
        let session = sessionGeneration
        let runtime = runtime
        clearActionError()

        workQueue.async { [weak self, runtime] in
            let result = Result { try runtime.delete(ids: orderedIDs) }
            MacClippyMainHop.async { [weak self] in
                guard let self,
                      self.sessionGeneration == session,
                      self.operationGeneration == opGeneration else { return }
                switch result {
                case let .success(batchResult):
                    // A complete success requires both no missing IDs and no
                    // per-item failures; otherwise report a partial result so
                    // a failing item can never silently make the UI report a
                    // complete batch. Reload always so the list reflects the
                    // partial deletion instead of going stale.
                    if batchResult.missingIDs.isEmpty, batchResult.failedIDs.isEmpty {
                        self.showActionFeedback(.deleted)
                    } else {
                        let succeeded = batchResult.deletedIDs.count
                        let unsupported = batchResult.missingIDs.count + batchResult.failedIDs.count
                        self.showActionFeedback(.batchPartial(
                            succeeded: succeeded,
                            unsupported: unsupported
                        ))
                    }
                    self.clearSelectionState()
                    self.reload()
                case .failure:
                    self.setActionError(MacClippyUserFacingError.genericAction)
                }
            }
        }
    }

    func pinSelected(to boardID: RecordID? = nil, ids: [RecordID]? = nil) {
        guard ids != nil || selectionIsReady else { return }
        let chosenBoard = boardID.flatMap { id in pinboards.first { $0.id == id } }
        guard ids != nil || (selectedTab != .snippets && hasAnySelectedRecords),
              let target = boardID == nil ? batchPinTarget : chosenBoard
        else {
            return
        }
        let orderedIDs = ids ?? orderedSelectedRecordIDs
        guard !orderedIDs.isEmpty else { return }

        beginUserOperation()
        let opGeneration = operationGeneration
        let session = sessionGeneration
        let runtime = runtime
        clearActionError()

        workQueue.async { [weak self, runtime] in
            let result = Result { try runtime.pin(recordIDs: orderedIDs, to: target.id) }
            MacClippyMainHop.async { [weak self] in
                guard let self,
                      self.sessionGeneration == session,
                      self.operationGeneration == opGeneration else { return }
                switch result {
                case let .success(batchResult):
                    // A complete success requires both no missing IDs and no
                    // per-item failures; otherwise report a partial result so
                    // a failing item can never silently make the UI report a
                    // complete batch. Clear selection and reload always so the
                    // board reflects the partial pin instead of going stale.
                    if batchResult.missingIDs.isEmpty, batchResult.failedIDs.isEmpty {
                        self.showActionFeedback(.pinnedTo(boardName: batchResult.boardName))
                    } else {
                        let succeeded = batchResult.pinnedIDs.count
                        let unsupported = batchResult.missingIDs.count + batchResult.failedIDs.count
                        self.showActionFeedback(.batchPartial(
                            succeeded: succeeded,
                            unsupported: unsupported
                        ))
                    }
                    self.clearSelection()
                    self.reload()
                case .failure:
                    self.setActionError(MacClippyUserFacingError.genericAction)
                }
            }
        }
    }
}
