import Foundation

public struct MacClippyUnprotectedHistoryUsage: Equatable, Sendable {
    public let itemCount: Int
    public let payloadBytes: Int64

    public init(itemCount: Int, payloadBytes: Int64) {
        self.itemCount = itemCount
        self.payloadBytes = payloadBytes
    }
}

public struct MacClippyLibraryPayloadUsage: Equatable, Sendable {
    public let itemCount: Int
    public let imageBytes: Int64
    public let unprotectedHistory: MacClippyUnprotectedHistoryUsage
}

public struct MacClippyStorageUsage: Equatable, Sendable {
    /// Allocated sizes are nonnegative. Keep the existing integer interface and
    /// distinguish a failed measurement from a measured empty directory.
    public static let unavailableDiskByteCount: Int64 = -1

    public var diskUsageLabel: String {
        guard totalBytes != Self.unavailableDiskByteCount else { return "Unavailable" }
        return MacClippyStorageDashboardPolicy.formattedByteCount(totalBytes)
    }

    public var itemCount: Int
    public var unprotectedHistory: MacClippyUnprotectedHistoryUsage?
    public var imageBytes: Int64
    public var totalBytes: Int64
    public var maxItems: Int
    public var maxImageBytes: Int64
    public var maxTotalBytes: Int64

    public init(
        itemCount: Int,
        imageBytes: Int64,
        totalBytes: Int64,
        maxItems: Int,
        maxImageBytes: Int64,
        maxTotalBytes: Int64,
        unprotectedHistory: MacClippyUnprotectedHistoryUsage? = nil
    ) {
        self.itemCount = itemCount
        self.unprotectedHistory = unprotectedHistory
        self.imageBytes = imageBytes
        self.totalBytes = totalBytes
        self.maxItems = maxItems
        self.maxImageBytes = maxImageBytes
        self.maxTotalBytes = maxTotalBytes
    }
}

public struct MacClippyImageCompressReport: Equatable, Sendable {
    public var compressedCount: Int
    public var bytesSaved: Int64

    public init(compressedCount: Int = 0, bytesSaved: Int64 = 0) {
        self.compressedCount = compressedCount
        self.bytesSaved = bytesSaved
    }
}

public struct MacClippyStorageDashboardRow: Equatable, Sendable {
    public var kind: MacClippyStorageCapKind
    public var title: String
    public var usedLabel: String
    public var capLabel: String
    public var fraction: Double

    public init(
        kind: MacClippyStorageCapKind,
        title: String,
        usedLabel: String,
        capLabel: String,
        fraction: Double
    ) {
        self.kind = kind
        self.title = title
        self.usedLabel = usedLabel
        self.capLabel = capLabel
        self.fraction = fraction
    }
}

/// Settings dashboard over existing retention caps, plus eligibility for
/// one-click compression of old unpinned images. Does not rewrite storage.
public enum MacClippyStorageDashboardPolicy {
    public static let compressMinimumAge: TimeInterval = 7 * 24 * 60 * 60
    public static let compressMinimumBytes = 256 * 1_024
    public static let compressTargetMaxPixelSize = 2_048
    public static let compressMinimumSavingsFraction = 0.10

    public static func rows(from usage: MacClippyStorageUsage) -> [MacClippyStorageDashboardRow] {
        guard let history = usage.unprotectedHistory else { return [] }
        let items = MacClippyStorageDashboardRow(
            kind: .items,
            title: "Unpinned items",
            usedLabel: MacClippyStorageCapPolicy.formattedCount(history.itemCount),
            capLabel: "\(MacClippyStorageCapPolicy.formattedCount(usage.maxItems)) items",
            fraction: fraction(used: Int64(history.itemCount), cap: Int64(usage.maxItems))
        )
        let images = MacClippyStorageDashboardRow(
            kind: .images,
            title: "Image payloads (including pinned)",
            usedLabel: formattedByteCount(usage.imageBytes),
            capLabel: formattedByteCount(usage.maxImageBytes),
            fraction: fraction(used: usage.imageBytes, cap: usage.maxImageBytes)
        )
        let payload = MacClippyStorageDashboardRow(
            kind: .total,
            title: "Unpinned history payloads",
            usedLabel: formattedByteCount(history.payloadBytes),
            capLabel: formattedByteCount(usage.maxTotalBytes),
            fraction: fraction(used: history.payloadBytes, cap: usage.maxTotalBytes)
        )
        return [items, images, payload]
    }

    public static func shouldCompress(
        isProtected: Bool,
        modified: Date,
        now: Date,
        byteCount: Int,
        longestEdge: Int
    ) -> Bool {
        !isProtected
            && now.timeIntervalSince(modified) >= compressMinimumAge
            && byteCount >= compressMinimumBytes
            && longestEdge > compressTargetMaxPixelSize
    }

    public static func isWorthReplacing(originalBytes: Int, compressedBytes: Int) -> Bool {
        guard compressedBytes > 0, compressedBytes < originalBytes else { return false }
        let saved = originalBytes - compressedBytes
        return Double(saved) >= Double(originalBytes) * compressMinimumSavingsFraction
    }

    public static func compressMessage(compressedCount: Int, bytesSaved: Int64) -> String {
        guard compressedCount > 0, bytesSaved > 0 else {
            return "No old images needed compression."
        }
        return "Compressed \(compressedCount) old image(s) and freed \(formattedByteCount(bytesSaved))."
    }

    public static func formattedByteCount(_ bytes: Int64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1_024, unit < units.count - 1 {
            value /= 1_024
            unit += 1
        }
        let number = value.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US")))
        return "\(number) \(units[unit])"
    }

    public static func directoryByteCount(at url: URL, fileManager: FileManager = .default) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }

    public static func directoryAllocatedByteCount(at url: URL, fileManager: FileManager = .default) throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        var enumerationError: Error?
        guard let files = fileManager.enumerator(
            at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                if (error as? CocoaError)?.code == .fileReadNoSuchFile { return true }
                enumerationError = error
                return false
            }
        ) else { throw CocoaError(.fileReadUnknown) }
        var total: Int64 = 0
        for case let file as URL in files {
            do {
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true else { continue }
                guard let bytes = values.totalFileAllocatedSize else { throw CocoaError(.fileReadUnknown) }
                total += Int64(bytes)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                continue // A WAL or temporary file can disappear during enumeration.
            }
        }
        if let enumerationError { throw enumerationError }
        return total
    }

    private static func fraction(used: Int64, cap: Int64) -> Double {
        guard cap > 0 else { return 0 }
        return Double(used) / Double(cap)
    }
}
