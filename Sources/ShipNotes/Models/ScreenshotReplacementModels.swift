import Foundation

struct RemoteScreenshot: Identifiable, Hashable, Sendable {
    let id: String
    var fileName: String
    var fileSize: Int?
    var imageURL: URL?
    var width: Int?
    var height: Int?
    /// MD5 hex App Store Connect stored when the file was committed. Web UI
    /// uploads may have none.
    var sourceFileChecksum: String? = nil
    /// Apple finished processing the asset (`assetDeliveryState` COMPLETE).
    var isDeliveryComplete: Bool = false
}

struct RemoteScreenshotSet: Identifiable, Hashable, Sendable {
    let id: String
    var localizationId: String
    var displayType: String
    var slot: ScreenshotDeviceSlot?
    var screenshots: [RemoteScreenshot]
}

struct ScreenshotReplacementSlotPlan: Identifiable, Hashable, Sendable {
    var id: String { slot.id }
    var slot: ScreenshotDeviceSlot
    var remoteScreenshots: [RemoteScreenshot]
    var localAssets: [ScreenshotAsset]
    /// The remote set already holds exactly these files in this order, so the
    /// slot is neither deleted nor uploaded. Only set after the checksums of
    /// every local file matched; see `mayAlreadyMatchRemote`.
    var isAlreadyUpToDate: Bool = false

    var replacesRemote: Bool { !localAssets.isEmpty && !isAlreadyUpToDate }

    /// Cheap metadata-only precondition for the checksum comparison: same
    /// count, and every remote screenshot is fully processed and carries a
    /// checksum. Anything else is replaced, as before.
    var mayAlreadyMatchRemote: Bool {
        !localAssets.isEmpty
            && localAssets.count == remoteScreenshots.count
            && remoteScreenshots.allSatisfy { $0.isDeliveryComplete && !($0.sourceFileChecksum ?? "").isEmpty }
    }
}

struct ScreenshotReplacementLocalePlan: Identifiable, Hashable, Sendable {
    var id: String { locale }
    var locale: String
    var localizationId: String?
    var slots: [ScreenshotReplacementSlotPlan]

    var replacingSlots: [ScreenshotReplacementSlotPlan] {
        slots.filter(\.replacesRemote)
    }

    var upToDateSlotCount: Int {
        slots.filter(\.isAlreadyUpToDate).count
    }
}

struct ScreenshotReplacementPlan: Identifiable, Hashable, Sendable {
    let id = UUID()
    /// Includes locales whose every slot is already up to date; they upload
    /// nothing and are recorded as skipped in the sync history.
    var locales: [ScreenshotReplacementLocalePlan]
    /// Selection the preview was built for. The upload targets these IDs, not
    /// whatever is selected when a long multi-locale upload reaches a locale.
    var appId: String? = nil
    var versionId: String? = nil

    /// Locales that will actually be changed.
    var localeCount: Int { locales.filter { !$0.replacingSlots.isEmpty }.count }
    var slotCount: Int { locales.reduce(0) { $0 + $1.replacingSlots.count } }
    var upToDateSlotCount: Int { locales.reduce(0) { $0 + $1.upToDateSlotCount } }
    var remoteDeleteCount: Int {
        locales.reduce(0) { total, locale in
            total + locale.replacingSlots.reduce(0) { $0 + $1.remoteScreenshots.count }
        }
    }
    var localUploadCount: Int {
        locales.reduce(0) { total, locale in
            total + locale.replacingSlots.reduce(0) { $0 + $1.localAssets.count }
        }
    }
}

struct ScreenshotPreviewControlsState: Equatable, Sendable {
    let selectedDisabledReason: String?
    let allDisabledReason: String?
}
