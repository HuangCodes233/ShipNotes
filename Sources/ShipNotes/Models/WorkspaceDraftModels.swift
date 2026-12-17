import Foundation

/// A hash of the non-secret account identifiers scopes each workspace. No
/// credential payload, API key, or private-key reference belongs in a draft.
struct WorkspaceDraftKey: Hashable, Codable, Sendable {
    let accountID: String
    let appID: String
    let versionID: String
}

struct WorkspaceDraftText: Equatable, Codable, Sendable {
    var text: String
    var remoteBaseline: String?
    var sourceBaseline: String
    var wasEdited: Bool
}

struct WorkspaceDraft: Codable, Sendable {
    let key: WorkspaceDraftKey
    var savedAt: Date
    var releaseNotes: [String: WorkspaceDraftText] = [:]
    var storeCopy: [String: [String: WorkspaceDraftText]] = [:]
    var releaseSourceURL: URL?
    var storeCopySourceURL: URL?
    var screenshotFolder: URL?
    var selectedLocale: String?
    var selectedStoreCopyLocale: String?
    var selectedScreenshotLocale: String?
    var workspaceMode: String
    var screenshotAssetHashes: [String: String] = [:]
    var screenshotLocaleOverrides: [String: String] = [:]
    var screenshotSharedAssetIDs: Set<String> = []
    var screenshotOrderByGroup: [String: [String]] = [:]

    /// True when the draft holds anything a user could lose: edited text, a
    /// remembered import source, or a screenshot folder (with its
    /// classifications). Not encoded; derived from the stored fields.
    var carriesContent: Bool {
        !releaseNotes.isEmpty || !storeCopy.isEmpty || screenshotFolder != nil
            || releaseSourceURL != nil || storeCopySourceURL != nil
    }
}

struct WorkspaceDraftDocument: Codable, Sendable {
    var schemaVersion = 1
    var drafts: [WorkspaceDraft] = []
}

/// Asset-id → content-hash map for the scan it was built from. `assets`
/// compares in O(1) while the scan's asset array is the same buffer.
struct WorkspaceDraftScreenshotHashCache {
    let assets: [ScreenshotAsset]
    let hashes: [String: String]
}

/// A completed scan exactly as the scanner returned it (before any AI
/// locale assignment rewrote asset locales), for the scan request that
/// produced it.
struct ReusableScreenshotScan {
    let requestID: UUID
    let folder: URL
    let scan: ScreenshotScan
}
