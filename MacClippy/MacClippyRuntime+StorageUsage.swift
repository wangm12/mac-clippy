import MacClippyCore

extension MacClippyRuntime {
    func storageUsage() throws -> MacClippyStorageUsage {
        let caps = retentionPolicyOverride ?? MacClippyRetentionPreferences.policy(from: preferencesDefaults)
        let payload: MacClippyLibraryPayloadUsage?
        do {
            payload = try RetentionPolicy.libraryPayloadUsage(store: clipboardStore, blobs: blobStore) {
                try PinboardStore.protectedIDs(from: self.pinboardStore)
            }
        } catch {
            MacClippyLog.record(
                category: .storage, code: .databaseHealthFailed, operation: "storage_budget_measurement",
                recoveryAction: "check_storage_health", impact: "budget_usage_unavailable"
            )
            payload = nil
        }
        let itemCount = try payload?.itemCount ?? withStoreLock { Int(try clipboardStore.databaseRowCount() ?? 0) }
        #if DEBUG
            MacClippyMaintenanceIOTestHooks.afterStorageSnapshot()
        #endif
        let totalBytes: Int64
        do {
            totalBytes = try MacClippyStorageDashboardPolicy.directoryAllocatedByteCount(at: paths.rootURL)
        } catch {
            MacClippyLog.record(
                category: .storage, code: .databaseHealthFailed, operation: "storage_disk_measurement",
                recoveryAction: "check_storage_health", impact: "disk_usage_unavailable"
            )
            totalBytes = MacClippyStorageUsage.unavailableDiskByteCount
        }
        return MacClippyStorageUsage(
            itemCount: itemCount,
            imageBytes: payload?.imageBytes ?? 0,
            totalBytes: totalBytes,
            maxItems: caps.maxItems ?? MacClippyStorageCapPolicy.defaultMaxItems,
            maxImageBytes: Int64(
                caps.maxImageBytes
                    ?? MacClippyStorageCapPolicy.defaultMaxImageMegabytes * 1_024 * 1_024
            ),
            maxTotalBytes: Int64(
                caps.maxTotalBytes
                    ?? MacClippyStorageCapPolicy.defaultMaxHistoryMegabytes * 1_024 * 1_024
            ),
            unprotectedHistory: payload?.unprotectedHistory
        )
    }
}
