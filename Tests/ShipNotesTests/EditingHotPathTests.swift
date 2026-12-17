import Foundation
import Testing
@testable import ShipNotes

#if canImport(AppKit)
import AppKit
#endif

/// Behaviour that the per-keystroke optimizations must preserve: content
/// revision tracking, cached text lengths, deferred draft capture, ordered
/// background draft writes, draft pruning and screenshot scan reuse.
@Suite("Editing hot path")
@MainActor
struct EditingHotPathTests {
    private func makeState(
        store: any WorkspaceDraftStoring, account: String = "account-a", app: String = "fixture-app",
        version: String = "version-a", remoteText: String = "Original remote"
    ) -> AppState {
        let state = AppState(
            aiKeychainStore: InMemoryAIKeychainStore(), appStoreService: MockASCService(),
            appleAdsCredentialStore: InMemoryAppleAdsCredentialStore(), defaults: makeTestDefaults(),
            workspaceDraftStore: store)
        state.credentialSummary = AppStoreConnectCredentialSummary(
            name: "Fixture", issuerId: account, keyId: "fixture-key")
        state.selectedAppId = app
        state.selectedVersionId = version
        state.remoteNotesByLocale = [
            "en-US": RemoteLocaleNote(
                localizationId: "en-localization", locale: "en-US", text: remoteText,
                storeMetadata: StoreMetadataFields(description: "Original description")),
            "fr-FR": RemoteLocaleNote(
                localizationId: "fr-localization", locale: "fr-FR", text: "Texte distant",
                storeMetadata: StoreMetadataFields(description: "Description")),
        ]
        state.localeNotes = ["en-US", "fr-FR"].map {
            state.makeNote(
                locale: $0, localText: state.remoteNotesByLocale[$0]!.text,
                remoteNote: state.remoteNotesByLocale[$0], path: nil)
        }
        state.rebuildStoreCopyLocales()
        state.restoreCurrentWorkspaceDraft()
        return state
    }

    // MARK: - Content revision (task 5)

    @Test func eachEditBumpsTheContentRevisionExactlyOnce() {
        let state = makeState(store: InMemoryWorkspaceDraftStore())
        var revision = state.workspaceContentRevision
        state.updateLocalText(for: "en-US", text: "New text")
        #expect(state.workspaceContentRevision == revision &+ 1)
        #expect(state.localeNotes[0].localText == "New text")
        #expect(state.localeNotes[0].status == .ready)

        revision = state.workspaceContentRevision
        state.updateStoreCopyField(for: "en-US", field: .description, text: "New description")
        #expect(state.workspaceContentRevision == revision &+ 1)
        #expect(state.storeCopyLocales[0].changedFieldCount == 1)

        revision = state.workspaceContentRevision
        state.revertToRemote("en-US")
        state.revertStoreCopyToRemote("en-US")
        #expect(state.workspaceContentRevision == revision &+ 2)
        #expect(state.localeNotes[0].status == .noChange)
    }

    @Test func revisionTracksLocaleSetAndTextButNotDerivedState() {
        let state = makeState(store: InMemoryWorkspaceDraftStore())
        var revision = state.workspaceContentRevision

        // Derived fields alone never count as content.
        state.localeNotes[0].status = .synced
        state.recalculate(at: 0)
        state.storeCopyLocales[0].status = .syncing
        state.recalculateStoreCopy(at: 0)
        state.applyRemoteIdentity(
            RemoteLocaleNote(localizationId: "renamed", locale: "en-US", text: "Original remote"))
        #expect(state.workspaceContentRevision == revision)

        state.localeNotes.reverse()
        #expect(state.workspaceContentRevision == revision &+ 1)
        revision = state.workspaceContentRevision
        state.localeNotes.append(
            LocaleNote(locale: "de-DE", localText: "Neu", status: .ready))
        #expect(state.workspaceContentRevision == revision &+ 1)
        revision = state.workspaceContentRevision
        state.localeNotes.removeLast()
        #expect(state.workspaceContentRevision == revision &+ 1)
        revision = state.workspaceContentRevision
        state.localeNotes[1].localText += "!"
        #expect(state.workspaceContentRevision == revision &+ 1)

        revision = state.workspaceContentRevision
        state.storeCopyLocales.reverse()
        #expect(state.workspaceContentRevision == revision &+ 1)
        revision = state.workspaceContentRevision
        state.storeCopyLocales.removeLast()
        #expect(state.workspaceContentRevision == revision &+ 1)
        revision = state.workspaceContentRevision
        state.storeCopyLocales[0].localMetadata.keywords = "new"
        #expect(state.workspaceContentRevision == revision &+ 1)
        revision = state.workspaceContentRevision
        state.localeNotes = []
        state.storeCopyLocales = []
        #expect(state.workspaceContentRevision == revision &+ 2)
        state.localeNotes = []
        #expect(state.workspaceContentRevision == revision &+ 2)
    }

    // MARK: - Cached length (task 7)

    @Test func cachedLengthTracksEveryTextChange() {
        var note = LocaleNote(locale: "en-US", localText: "abc", status: .ready)
        #expect(note.length == 3)
        note.localText = "👍🏽 é"
        #expect(note.length == "👍🏽 é".count)
        #expect(note.length == 3)
        note.localText.append(" more")
        #expect(note.length == note.localText.count)
        note.localText.removeAll()
        #expect(note.length == 0)

        let state = makeState(store: InMemoryWorkspaceDraftStore())
        let long = String(repeating: "x", count: ValidationEngine.whatsNewCharacterLimit + 1)
        state.updateLocalText(for: "en-US", text: long)
        #expect(state.localeNotes[0].length == long.count)
        #expect(state.localeNotes[0].status == .overLimit)
        #expect(state.localeNotes[0].validationIssues.contains { $0.severity == .error })
        state.updateLocalText(for: "en-US", text: "Short")
        #expect(state.localeNotes[0].length == 5)
        #expect(state.localeNotes[0].status == .ready)
        #expect(state.makeNote(locale: "x", localText: "four", remoteNote: nil, path: nil).length == 4)
    }

    // MARK: - Draft capture and persistence (task 6)

    @Test func aBurstOfEditsIsCapturedOnceAndPersistsTheFinalText() async {
        let store = RecordingDraftStore()
        let state = makeState(store: store)
        let key = try! #require(state.currentWorkspaceDraftKey)
        for index in 0..<20 {
            state.updateLocalText(for: "en-US", text: "Edit \(index)")
        }
        // Capture is deferred together with the write.
        #expect(state.workspaceDrafts[key]?.releaseNotes["en-US"] == nil)
        #expect(store.saveCount == 0)
        #expect(await waitUntil { store.saveCount >= 1 })
        withExtendedLifetime(state) {}
        #expect(store.saveCount == 1)
        #expect(store.drafts.first { $0.key == key }?.releaseNotes["en-US"]?.text == "Edit 19")
        #expect(state.workspaceDrafts[key]?.releaseNotes["en-US"]?.text == "Edit 19")
    }

    @Test func aBurstOfEditsReachesTheDraftFileInTheBackground() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileWorkspaceDraftStore(directory: directory)
        let state = makeState(store: store)
        for index in 0..<30 {
            state.updateLocalText(for: "en-US", text: "File edit \(index)")
            state.updateStoreCopyField(for: "fr-FR", field: .keywords, text: "k\(index)")
        }
        let reader = FileWorkspaceDraftStore(directory: directory)
        #expect(
            await waitUntil {
                (try? reader.load())?.first?.releaseNotes["en-US"]?.text == "File edit 29"
            })
        withExtendedLifetime(state) {}
        let saved = try #require(try reader.load().first)
        #expect(saved.storeCopy["fr-FR"]?["keywords"]?.text == "k29")
        #expect(state.workspaceDraftSaveError == nil)
    }

    @Test func anEditImmediatelyFollowedByAVersionSwitchIsCaptured() throws {
        let state = AppState.preview(aiKeychainStore: InMemoryAIKeychainStore(), defaults: makeTestDefaults())
        let appID = try #require(state.selectedAppId)
        let firstVersion = try #require(state.selectedVersionId)
        let otherVersion = try #require(state.versionsByApp[appID]?.first { $0.id != firstVersion }?.id)
        let firstKey = try #require(state.currentWorkspaceDraftKey)
        let locale = try #require(state.localeNotes.first?.locale)

        state.updateLocalText(for: locale, text: "Typed right before switching")
        state.updateStoreCopyField(for: locale, field: .keywords, text: "typed,before,switch")
        state.selectMockVersion(otherVersion)

        #expect(state.selectedVersionId == otherVersion)
        let saved = try #require(state.workspaceDrafts[firstKey])
        #expect(saved.releaseNotes[locale]?.text == "Typed right before switching")
        #expect(saved.storeCopy[locale]?["keywords"]?.text == "typed,before,switch")

        state.selectMockVersion(firstVersion)
        #expect(state.localeNotes.first { $0.locale == locale }?.localText == "Typed right before switching")
        #expect(
            state.storeCopyLocales.first { $0.locale == locale }?.localMetadata.keywords == "typed,before,switch")
    }

    @Test func anEditImmediatelyFollowedByARefreshThatDropsTheVersionIsCaptured() async throws {
        let service = MockASCService()
        // The refreshed list no longer contains `version-a` and offers nothing
        // else, so the refresh clears the selection.
        service.fetchedVersionsByApp["fixture-app"] = []
        let state = makeState(store: InMemoryWorkspaceDraftStore())
        state.appStoreService = service
        let key = try #require(state.currentWorkspaceDraftKey)

        state.updateLocalText(for: "en-US", text: "Typed right before the refresh")
        await state.refreshLiveVersionsForSelectedApp()

        #expect(state.selectedVersionId == nil)
        // Captured synchronously by the refresh, not by the 350 ms debounce.
        #expect(state.workspaceDrafts[key]?.releaseNotes["en-US"]?.text == "Typed right before the refresh")
    }

    @Test func aDeferredCaptureNeverWritesIntoAnotherWorkspace() async {
        let store = RecordingDraftStore()
        let state = makeState(store: store)
        state.updateLocalText(for: "en-US", text: "Version A edit")
        // Selection moved without an explicit save point: the screen no
        // longer shows version A, so nothing may be captured under either key.
        state.selectedVersionId = "version-b"
        state.localeNotes = [
            state.makeNote(locale: "en-US", localText: "Loading B", remoteNote: nil, path: nil)
        ]
        #expect(await waitUntil { store.saveCount >= 1 })
        withExtendedLifetime(state) {}
        #expect(store.drafts.allSatisfy { $0.releaseNotes["en-US"]?.text != "Loading B" })
        #expect(store.drafts.allSatisfy { $0.key.versionID != "version-b" })
    }

    @Test func backgroundWritesLandInIssueOrderAndAFlushWaitsForThem() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileWorkspaceDraftStore(directory: directory)
        let key = WorkspaceDraftKey(accountID: "account", appID: "app", versionID: "version")
        func drafts(_ text: String) -> [WorkspaceDraft] {
            var draft = WorkspaceDraft(key: key, savedAt: Date(), workspaceMode: "releaseNotes")
            draft.releaseNotes["en-US"] = WorkspaceDraftText(
                text: text, remoteBaseline: nil, sourceBaseline: "", wasEdited: true)
            return [draft]
        }
        for index in 0..<40 {
            #expect(store.enqueueSave(drafts("Background \(index)")) { _ in })
        }
        // Loads queue behind every earlier write.
        #expect(try store.load().first?.releaseNotes["en-US"]?.text == "Background 39")
        for index in 40..<80 {
            #expect(store.enqueueSave(drafts("Background \(index)")) { _ in })
        }
        try store.save(drafts("Synchronous flush"))
        #expect(try store.load().first?.releaseNotes["en-US"]?.text == "Synchronous flush")
    }

    @Test func lateResultsOfOlderWritesCannotOverrideNewerOutcomes() async {
        let store = ManualBackgroundDraftStore()
        let state = makeState(store: store)
        state.updateLocalText(for: "en-US", text: "First")
        #expect(await waitUntil { store.pending.count == 1 })
        state.updateLocalText(for: "en-US", text: "Second")
        #expect(await waitUntil { store.pending.count == 2 })
        withExtendedLifetime(state) {}
        #expect(store.pending[1].drafts.first?.releaseNotes["en-US"]?.text == "Second")

        // The newer write succeeds first; the older one's failure arrives late.
        store.pending[1].completion(nil)
        #expect(await waitUntil { state.workspaceDraftAppliedWriteSequence == 2 })
        store.pending[0].completion(CocoaError(.fileWriteNoPermission))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(state.workspaceDraftSaveError == nil)

        // A current failure is reported, and the next success clears it.
        state.updateLocalText(for: "en-US", text: "Third")
        #expect(await waitUntil { store.pending.count == 3 })
        store.pending[2].completion(CocoaError(.fileWriteNoPermission))
        #expect(await waitUntil { state.workspaceDraftSaveError != nil })
        #expect(state.lastError?.category == .fileIO)
        state.persistWorkspaceDraftsNow()
        #expect(store.syncSaves.last?.first?.releaseNotes["en-US"]?.text == "Third")
        #expect(state.workspaceDraftSaveError == nil)
        #expect(state.lastError == nil)
    }

    @Test func pruningKeepsContentAndLastSelectionMemory() {
        let store = InMemoryWorkspaceDraftStore()
        let state = makeState(store: store, account: "pruning-account")
        let accountID = state.workspaceDraftAccountID!
        let old = Date(timeIntervalSinceNow: -86_400 * 400)
        func draft(
            _ version: String, app: String = "fixture-app", account: String? = nil, age: TimeInterval,
            text: String? = nil, folder: URL? = nil, source: URL? = nil
        ) -> WorkspaceDraft {
            var draft = WorkspaceDraft(
                key: WorkspaceDraftKey(accountID: account ?? accountID, appID: app, versionID: version),
                savedAt: old.addingTimeInterval(age), workspaceMode: "releaseNotes")
            if let text {
                draft.releaseNotes["en-US"] = WorkspaceDraftText(
                    text: text, remoteBaseline: nil, sourceBaseline: "", wasEdited: true)
            }
            draft.screenshotFolder = folder
            draft.releaseSourceURL = source
            return draft
        }
        let fixtures = [
            draft("empty-old", age: 0),
            draft("ancient-text", age: -86_400 * 1000, text: "Never delete me"),
            draft("ancient-folder", age: -86_400 * 1000, folder: URL(fileURLWithPath: "/fixture/shots")),
            draft("ancient-source", age: -86_400 * 1000, source: URL(fileURLWithPath: "/fixture/notes.md")),
            draft("other-app-only", app: "other-app", age: 5),
            draft("other-app-older", app: "other-app", age: 1),
            draft("other-account-newest", account: "other-account", age: 10),
            draft("other-account-older", account: "other-account", age: 2),
        ]
        for fixture in fixtures { state.workspaceDrafts[fixture.key] = fixture }
        state.persistWorkspaceDraftsNow()

        let kept = Set(store.drafts.map(\.key.versionID))
        #expect(
            kept == [
                "version-a", "ancient-text", "ancient-folder", "ancient-source", "other-app-only",
                "other-account-newest",
            ])
        #expect(Set(state.workspaceDrafts.keys.map(\.versionID)) == kept)
        #expect(state.preferredWorkspaceDraftAppID == "fixture-app")
        #expect(state.preferredWorkspaceDraftVersionID(for: "other-app") == "other-app-only")
        #expect(
            store.drafts.first { $0.key.versionID == "ancient-text" }?.releaseNotes["en-US"]?.text
                == "Never delete me")
    }

    // MARK: - Screenshot scan reuse (task 8)

    @Test func switchingVersionsWithTheSameScreenshotFolderReusesTheScan() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShipNotesScanReuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let english = folder.appending(path: "en-US/iphone-1.png")
        let french = folder.appending(path: "fr-FR/iphone-1.png")
        try writePNG(width: 1320, height: 2868, to: english)
        try writePNG(width: 1320, height: 2868, to: french)

        let state = AppState.preview(aiKeychainStore: InMemoryAIKeychainStore(), defaults: makeTestDefaults())
        let appID = try #require(state.selectedAppId)
        let versionA = try #require(state.selectedVersionId)
        let versionB = try #require(state.versionsByApp[appID]?.first { $0.id != versionA }?.id)

        state.loadScreenshotsFolder(folder)
        #expect(await waitUntil { !state.isScanningScreenshots && state.screenshotScan != nil })
        let scanA = try #require(state.screenshotScan)
        let englishID = try #require(scanA.assets.first { $0.relativePath.hasPrefix("en-US") }?.id)
        let frenchID = try #require(scanA.assets.first { $0.relativePath.hasPrefix("fr-FR") }?.id)
        state.screenshotAILocaleOverrides = [englishID: "fr-FR"]
        state.screenshotOrderByGroup = ["fixture|a": [frenchID, englishID]]

        // Version B starts without screenshots; import the same folder there.
        state.selectMockVersion(versionB)
        #expect(state.screenshotFolder == nil)
        state.loadScreenshotsFolder(folder)
        #expect(await waitUntil { !state.isScanningScreenshots && state.screenshotScan != nil })
        state.screenshotAILocaleOverrides = [frenchID: "en-US"]
        state.screenshotAISharedAssetIDs = [frenchID]
        state.screenshotOrderByGroup = ["fixture|b": [englishID, frenchID]]
        state.selectedScreenshotAssetId = englishID
        state.screenshotUploadSummary = "Version B summary"
        // Simulate AI matching having rewritten asset locales in memory.
        let originalLocales = scanA.assets.map(\.locale)
        let current = try #require(state.screenshotScan)
        state.screenshotScan = ScreenshotScan(
            inputRoot: current.inputRoot, root: current.root, sourceKind: current.sourceKind,
            assets: current.assets.map {
                ScreenshotAsset(
                    url: $0.url, relativePath: $0.relativePath, size: $0.size, locale: "ja",
                    deviceSlot: $0.deviceSlot, status: $0.status, contentHash: $0.contentHash)
            }, skippedCount: current.skippedCount)
        let requestBeforeSwitch = state.screenshotScanRequestID

        // Change a file on disk: a rescan would see a new hash and drop the
        // English override restored for version A.
        try writePNG(width: 1290, height: 2796, to: english)

        state.selectMockVersion(versionA)
        #expect(!state.isScanningScreenshots)
        #expect(state.screenshotFolder == folder)
        let reused = try #require(state.screenshotScan)
        #expect(reused.assets.map(\.contentHash) == scanA.assets.map(\.contentHash))
        #expect(reused.assets.map(\.locale) == originalLocales)
        #expect(state.screenshotScanRequestID != requestBeforeSwitch)
        #expect(state.screenshotAILocaleOverrides == [englishID: "fr-FR"])
        #expect(state.screenshotAISharedAssetIDs.isEmpty)
        #expect(state.screenshotOrderByGroup["fixture|a"] == [frenchID, englishID])
        #expect(state.screenshotOrderByGroup["fixture|b"] == nil)
        #expect(state.selectedScreenshotAssetId == nil)
        #expect(state.screenshotUploadSummary == nil)
        #expect(state.workspaceDraftScreenshotRestoreKey == nil)

        state.selectMockVersion(versionB)
        #expect(!state.isScanningScreenshots)
        #expect(state.screenshotAILocaleOverrides == [frenchID: "en-US"])
        #expect(state.screenshotAISharedAssetIDs == [frenchID])

        // Refresh still rescans and picks up the changed file.
        state.loadScreenshotsFolder(folder)
        #expect(state.isScanningScreenshots)
        #expect(await waitUntil { !state.isScanningScreenshots })
        let refreshed = try #require(state.screenshotScan)
        #expect(
            refreshed.assets.first { $0.id == englishID }?.contentHash
                != scanA.assets.first { $0.id == englishID }?.contentHash)
        #expect(state.screenshotAILocaleOverrides == [frenchID: "en-US"])
    }

    @Test func aDifferentFolderOrAScanInFlightStillRescans() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShipNotesScanRescan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first")
        let second = root.appending(path: "second")
        try writePNG(width: 1320, height: 2868, to: first.appending(path: "en-US/a.png"))
        try writePNG(width: 1320, height: 2868, to: second.appending(path: "en-US/b.png"))

        let state = AppState.preview(aiKeychainStore: InMemoryAIKeychainStore(), defaults: makeTestDefaults())
        let appID = try #require(state.selectedAppId)
        let versionA = try #require(state.selectedVersionId)
        let versionB = try #require(state.versionsByApp[appID]?.first { $0.id != versionA }?.id)
        state.loadScreenshotsFolder(first)
        #expect(await waitUntil { !state.isScanningScreenshots && state.screenshotScan != nil })
        state.selectMockVersion(versionB)
        state.loadScreenshotsFolder(second)
        #expect(await waitUntil { !state.isScanningScreenshots && state.screenshotScan != nil })

        state.selectMockVersion(versionA)
        #expect(state.isScanningScreenshots)
        #expect(state.screenshotScan == nil)
        #expect(await waitUntil { !state.isScanningScreenshots && state.screenshotFolder == first })
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if canImport(AppKit)
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0),
            let data = rep.representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url)
        #else
        throw CocoaError(.fileWriteUnknown)
        #endif
    }
}

@MainActor
private final class RecordingDraftStore: WorkspaceDraftStoring {
    var drafts: [WorkspaceDraft] = []
    var saveCount = 0

    func load() throws -> [WorkspaceDraft] { drafts }
    func save(_ drafts: [WorkspaceDraft]) throws {
        saveCount += 1
        self.drafts = drafts
    }
}

/// Holds background writes so a test can complete them in any order.
@MainActor
private final class ManualBackgroundDraftStore: WorkspaceDraftStoring {
    struct Pending {
        let drafts: [WorkspaceDraft]
        let completion: @Sendable (Error?) -> Void
    }
    var pending: [Pending] = []
    var syncSaves: [[WorkspaceDraft]] = []

    func load() throws -> [WorkspaceDraft] { [] }
    func save(_ drafts: [WorkspaceDraft]) throws { syncSaves.append(drafts) }
    func enqueueSave(_ drafts: [WorkspaceDraft], completion: @escaping @Sendable (Error?) -> Void) -> Bool {
        pending.append(Pending(drafts: drafts, completion: completion))
        return true
    }
}
