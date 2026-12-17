import CryptoKit
import Foundation
import Testing
@testable import ShipNotes

/// Launch and connect latency: no redundant credential check, icons decoupled
/// from the app list, the attached build loaded alongside localizations, and
/// no sample data for returning users. Every service here is an in-memory
/// fake (the launch path gets one through `makeAppStoreConnectService`), so
/// nothing reaches the network or the user's Keychain.
@Suite("Launch and connection latency")
@MainActor
struct LaunchConnectionTests {
    private static let credentials = AppStoreConnectCredentials(
        name: "Fixture", issuerId: "fixture-issuer", keyId: "fixture-key", privateKeyPEM: "in-memory fixture")
    private static let otherCredentials = AppStoreConnectCredentials(
        name: "Other", issuerId: "other-issuer", keyId: "other-key", privateKeyPEM: "in-memory other fixture")
    private static let iconURL = URL(string: "https://example.com/icon.png")!

    private func makeState(
        store: LaunchCredentialStore = LaunchCredentialStore(),
        service: (any AppStoreConnectServicing)? = nil,
        defaults: UserDefaults = makeTestDefaults()
    ) -> AppState {
        AppState(
            credentialStore: store,
            aiKeychainStore: InMemoryAIKeychainStore(),
            appStoreService: service,
            appleAdsCredentialStore: InMemoryAppleAdsCredentialStore(),
            defaults: defaults,
            workspaceDraftStore: InMemoryWorkspaceDraftStore()
        )
    }

    private static func app(_ id: String, iconURL: URL? = nil) -> AppRecord {
        AppRecord(
            id: id, name: "App \(id)", bundleId: "example.\(id)", platform: "iOS", iconSystemName: "app",
            iconURL: iconURL)
    }

    private static func liveService(appIds: [String] = ["app-1"]) -> LaunchRecordingService {
        let service = LaunchRecordingService()
        service.base.fetchedApps = appIds.map { app($0) }
        service.base.fetchedVersions = [
            ReleaseVersion(
                id: "v-1", appId: appIds.first ?? "app-1", versionString: "1.0", platform: "iOS",
                appStoreState: .prepareForSubmission)
        ]
        service.base.fetchedLocalizations = [
            RemoteLocaleNote(localizationId: "loc-1", locale: "en-US", text: "Remote notes")
        ]
        return service
    }

    // MARK: - Connect chain

    @Test func connectingFetchesTheAppListWithoutASeparateCredentialCheck() async {
        let state = makeState()
        let service = Self.liveService()

        #expect(await state.connectCandidateCredentials(Self.credentials, persist: false, service: service))

        #expect(service.calls.contains("fetchApps"))
        #expect(!service.calls.contains("validateCredentials"))
        #expect(state.apps.map(\.id) == ["app-1"])
        #expect(state.selectedVersionId == "v-1")
    }

    @Test func aRejectedKeyStillSurfacesAnAppStoreConnectError() async {
        let state = makeState()
        state.bootstrapWithMockData()
        let service = Self.liveService()
        service.fetchAppsError = AppStoreConnectClientError.requestFailed(
            statusCode: 401, message: "Authentication credentials are missing or invalid.")

        #expect(await state.connectCandidateCredentials(Self.credentials, persist: false, service: service) == false)

        #expect(!service.calls.contains("validateCredentials"))
        #expect(state.lastError?.category == .appStoreConnect)
        #expect(state.isUsingMockData)
        #expect(state.isLoadingRemote == false)
    }

    @Test func theAppListIsInstalledBeforeIconsResolveAndIconsMergeInLater() async {
        let state = makeState()
        let service = Self.liveService(appIds: ["app-1", "app-2"])
        let gate = LaunchGate()
        service.iconGate = gate
        service.iconURLs = ["app-1": Self.iconURL, "gone": Self.iconURL]

        #expect(await state.connectCandidateCredentials(Self.credentials, persist: false, service: service))
        await gate.waitUntilEntered()

        // Connected, selected and loaded while the icon lookup is still held.
        #expect(state.apps.map(\.id) == ["app-1", "app-2"])
        #expect(state.apps.allSatisfy { $0.iconURL == nil })
        #expect(state.localeNotes.first?.localText == "Remote notes")

        await gate.release()
        #expect(await waitUntil { state.apps.first?.iconURL == Self.iconURL })
        #expect(state.apps.map(\.id) == ["app-1", "app-2"])
        #expect(state.apps.last?.iconURL == nil)
    }

    @Test func aLateIconResultIsIgnoredAfterTheConnectionChanges() async {
        let state = makeState()
        let first = Self.liveService()
        let gate = LaunchGate()
        first.iconGate = gate
        first.iconURLs = ["app-1": Self.iconURL]
        #expect(await state.connectCandidateCredentials(Self.credentials, persist: false, service: first))
        await gate.waitUntilEntered()

        // Another account that happens to list the same app id.
        let second = Self.liveService()
        #expect(await state.connectCandidateCredentials(Self.otherCredentials, persist: false, service: second))
        await gate.release()
        // Let the first lookup finish and try to merge.
        #expect(await waitUntil { first.iconLookupFinished })
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(state.credentialSummary?.keyId == "other-key")
        #expect(state.apps.map(\.id) == ["app-1"])
        #expect(state.apps.first?.iconURL == nil)
    }

    @Test func theIconMergeChecksConnectionAccountAndListMembership() {
        let state = makeState(service: MockASCService())
        state.credentialSummary = Self.credentials.summary
        state.appStoreConnectionRequestID = UUID()
        state.apps = [Self.app("app-1"), Self.app("app-2")]
        let requestID = state.appStoreConnectionRequestID
        let accountID = state.workspaceDraftAccountID

        state.mergeAppIconURLs(["app-1": Self.iconURL], connectionRequestID: UUID(), accountID: accountID)
        #expect(state.apps.allSatisfy { $0.iconURL == nil })

        state.mergeAppIconURLs(["app-1": Self.iconURL], connectionRequestID: requestID, accountID: "another account")
        #expect(state.apps.allSatisfy { $0.iconURL == nil })

        state.mergeAppIconURLs(
            ["app-1": Self.iconURL, "removed-app": Self.iconURL], connectionRequestID: requestID, accountID: accountID)
        #expect(state.apps.map(\.id) == ["app-1", "app-2"])
        #expect(state.apps.first?.iconURL == Self.iconURL)
        #expect(state.apps.last?.iconURL == nil)
    }

    @Test func refreshingTheListKeepsKnownIconsUntilTheNewLookupLands() async {
        let service = Self.liveService(appIds: ["app-1", "app-3"])
        let gate = LaunchGate()
        service.iconGate = gate
        service.iconURLs = ["app-3": Self.iconURL]
        let state = makeState(service: service)
        state.credentialSummary = Self.credentials.summary
        state.apps = [Self.app("app-1", iconURL: Self.iconURL), Self.app("app-2", iconURL: Self.iconURL)]

        #expect(await state.refreshApps())
        await gate.waitUntilEntered()
        #expect(state.apps.map(\.id) == ["app-1", "app-3"])
        #expect(state.apps.first?.iconURL == Self.iconURL)
        #expect(state.apps.last?.iconURL == nil)

        await gate.release()
        #expect(await waitUntil { state.apps.last?.iconURL == Self.iconURL })
        #expect(state.apps.first?.iconURL == Self.iconURL)
    }

    // MARK: - Version load

    @Test func theAttachedBuildLoadsWhileLocalizationsAreStillPending() async {
        let service = Self.liveService()
        let localizationsGate = LaunchGate()
        service.localizationsGate = localizationsGate
        service.base.attachedBuild = Build(
            id: "b-7", buildNumber: "7", marketingVersion: "1.0", uploadedDate: nil, expirationDate: nil,
            processingState: .valid)
        let state = makeState(service: service)
        state.credentialSummary = Self.credentials.summary
        state.apps = [Self.app("app-1")]
        state.versionsByApp["app-1"] = service.base.fetchedVersions
        state.selectedAppId = "app-1"

        let loading = Task { await state.selectLiveVersion("v-1", resetSource: true) }
        await localizationsGate.waitUntilEntered()
        #expect(await waitUntil { state.attachedBuildByVersion["v-1"]?.id == "b-7" })
        #expect(state.localeNotes.isEmpty)

        await localizationsGate.release()
        await loading.value
        #expect(state.localeNotes.first?.localText == "Remote notes")
        #expect(state.attachedBuildForSelectedVersion?.buildNumber == "7")
        #expect(state.isLoadingBuilds == false)
        #expect(state.lastError == nil)
    }

    @Test func aFailedLocalizationsFetchKeepsItsErrorOverTheBuildResult() async {
        let service = Self.liveService()
        service.fetchLocalizationsError = AppStoreConnectClientError.requestFailed(
            statusCode: 500, message: "Localizations unavailable")
        service.fetchAttachedBuildError = AppStoreConnectClientError.requestFailed(
            statusCode: 404, message: "Build lookup failed")
        let state = makeState(service: service)
        state.credentialSummary = Self.credentials.summary
        state.apps = [Self.app("app-1")]
        state.versionsByApp["app-1"] = service.base.fetchedVersions
        state.selectedAppId = "app-1"

        await state.selectLiveVersion("v-1", resetSource: true)
        // The build task may finish after the localizations error; give it
        // the chance to (wrongly) overwrite the banner.
        #expect(await waitUntil { state.isLoadingBuilds == false })
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(state.lastError?.message.contains("Localizations unavailable") == true)
    }

    @Test func aFailedBuildLookupIsSurfacedAfterLocalizationsSucceed() async {
        let service = Self.liveService()
        service.fetchAttachedBuildError = AppStoreConnectClientError.requestFailed(
            statusCode: 404, message: "Build lookup failed")
        let state = makeState(service: service)
        state.credentialSummary = Self.credentials.summary
        state.apps = [Self.app("app-1")]
        state.versionsByApp["app-1"] = service.base.fetchedVersions
        state.selectedAppId = "app-1"

        await state.selectLiveVersion("v-1", resetSource: true)
        #expect(state.localeNotes.first?.localText == "Remote notes")
        #expect(state.lastError?.message.contains("Build lookup failed") == true)
        #expect(state.isLoadingBuilds == false)
    }

    // MARK: - Launch without sample data

    @Test func launchWithoutTheHintStillShowsSampleData() async {
        let state = makeState()
        await state.bootstrapForLaunch()
        #expect(state.isUsingMockData)
        #expect(state.isRestoringSavedConnection == false)
        #expect(!state.apps.isEmpty)
        #expect(state.connectionStatus == "Using mock sample data")
    }

    @Test func launchWithSavedCredentialsShowsConnectingThenTheLiveAccountWithoutSampleData() async {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: SettingsKey.hasSavedAppStoreConnectCredentials)
        let state = makeState(store: LaunchCredentialStore(credentials: Self.credentials), defaults: defaults)
        let service = Self.liveService()
        let gate = LaunchGate()
        service.appsGate = gate
        state.makeAppStoreConnectService = { _ in service }

        await state.bootstrapForLaunch()
        #expect(state.isRestoringSavedConnection)
        #expect(state.apps.isEmpty)
        #expect(state.accounts.isEmpty)
        #expect(state.selectedAppId == nil)
        #expect(state.connectionStatus == "Connecting to App Store Connect…")
        #expect(state.workspaceDraftAccountID == "sample")
        #expect(state.currentWorkspaceDraftKey == nil)

        await gate.waitUntilEntered()
        #expect(state.isRestoringSavedConnection)
        #expect(state.isLoadingRemote)
        #expect(state.apps.isEmpty)
        await gate.release()

        #expect(await waitUntil { state.selectedVersionId == "v-1" })
        #expect(state.isRestoringSavedConnection == false)
        #expect(state.isUsingMockData == false)
        #expect(state.apps.map(\.id) == ["app-1"])
        #expect(state.apps.map(\.name) == ["App app-1"])
        #expect(state.accounts.map(\.keyId) == ["fixture-key"])
        #expect(state.connectionStatus == "Connected to App Store Connect")
        #expect(state.lastError == nil)
        #expect(state.hasSavedAppStoreConnectCredentials)
    }

    @Test func launchFallsBackToSampleDataWhenTheKeychainIsEmpty() async {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: SettingsKey.hasSavedAppStoreConnectCredentials)
        let state = makeState(store: LaunchCredentialStore(), defaults: defaults)
        state.makeAppStoreConnectService = { _ in
            Issue.record("An empty Keychain must not start a connection")
            return MockASCService()
        }

        await state.bootstrapForLaunch()
        #expect(state.isRestoringSavedConnection)

        #expect(await waitUntil { !state.isRestoringSavedConnection })
        #expect(state.isUsingMockData)
        #expect(state.apps.map(\.id) == MockAppStoreConnect.sampleApps().map(\.id))
        #expect(state.connectionStatus == "Using mock sample data")
        #expect(state.lastError == nil)
        #expect(state.hasSavedAppStoreConnectCredentials == false)
        #expect(defaults.object(forKey: SettingsKey.hasSavedAppStoreConnectCredentials) == nil)
    }

    @Test func launchFallsBackToSampleDataAndKeepsTheErrorWhenTheConnectionFails() async {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: SettingsKey.hasSavedAppStoreConnectCredentials)
        let state = makeState(store: LaunchCredentialStore(credentials: Self.credentials), defaults: defaults)
        let service = Self.liveService()
        service.fetchAppsError = AppStoreConnectClientError.connectionTimedOut
        state.makeAppStoreConnectService = { _ in service }

        await state.bootstrapForLaunch()
        #expect(await waitUntil { !state.isRestoringSavedConnection })

        #expect(state.isUsingMockData)
        #expect(state.apps.map(\.id) == MockAppStoreConnect.sampleApps().map(\.id))
        #expect(state.lastError?.category == .network)
        #expect(state.isLoadingRemote == false)
        // The credentials are still saved; a network failure is no reason to
        // show sample data first on the next launch.
        #expect(state.hasSavedAppStoreConnectCredentials)
    }

    @Test func launchFallsBackToSampleDataAndKeepsTheErrorWhenTheKeychainCannotBeRead() async {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: SettingsKey.hasSavedAppStoreConnectCredentials)
        let store = LaunchCredentialStore()
        store.loadError = AppStoreConnectCredentialError.keychainReadFailed(-25308)
        let state = makeState(store: store, defaults: defaults)

        await state.bootstrapForLaunch()
        #expect(await waitUntil { !state.isRestoringSavedConnection })

        #expect(state.isUsingMockData)
        #expect(!state.apps.isEmpty)
        #expect(state.lastError?.category == .auth)
        #expect(state.hasSavedAppStoreConnectCredentials)
    }

    @Test func savingAndRemovingCredentialsMaintainTheLaunchHint() async {
        let defaults = makeTestDefaults()
        let store = LaunchCredentialStore()
        let state = makeState(store: store, defaults: defaults)
        state.bootstrapWithMockData()
        #expect(state.hasSavedAppStoreConnectCredentials == false)

        let key = P256.Signing.PrivateKey().pemRepresentation
        #expect(
            await state.saveCredentials(
                name: "Fixture", issuerId: "fixture-issuer", keyId: "fixture-key", privateKeyPEM: key,
                candidateService: Self.liveService()))
        #expect(defaults.bool(forKey: SettingsKey.hasSavedAppStoreConnectCredentials))

        state.removeCredentials()
        #expect(defaults.object(forKey: SettingsKey.hasSavedAppStoreConnectCredentials) == nil)
        #expect(state.isUsingMockData)
    }
}

// MARK: - Fakes

private final class LaunchCredentialStore: AppStoreConnectCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: AppStoreConnectCredentials?
    var loadError: Error?
    init(credentials: AppStoreConnectCredentials? = nil) { self.credentials = credentials }
    func load() throws -> AppStoreConnectCredentials? {
        try lock.withLock {
            if let loadError { throw loadError }
            return credentials
        }
    }
    func save(_ credentials: AppStoreConnectCredentials) throws { lock.withLock { self.credentials = credentials } }
    func delete() throws { lock.withLock { credentials = nil } }
}

/// Forwards to `MockASCService`, records which requests were made, and can
/// hold or fail individual requests.
private final class LaunchRecordingService: AppStoreConnectServicing, @unchecked Sendable {
    let base = MockASCService()
    private let lock = NSLock()
    private var recorded: [String] = []
    private var iconLookupDone = false
    var appsGate: LaunchGate?
    var iconGate: LaunchGate?
    var localizationsGate: LaunchGate?
    var iconURLs: [String: URL] = [:]
    var fetchAppsError: Error?
    var fetchLocalizationsError: Error?
    var fetchAttachedBuildError: Error?

    var calls: [String] { lock.withLock { recorded } }
    var iconLookupFinished: Bool { lock.withLock { iconLookupDone } }
    private func record(_ call: String) { lock.withLock { recorded.append(call) } }

    func validateCredentials() async throws { record("validateCredentials") }
    func fetchApps() async throws -> [AppRecord] {
        record("fetchApps")
        if let appsGate { await appsGate.hold() }
        if let fetchAppsError { throw fetchAppsError }
        return try await base.fetchApps()
    }
    func fetchAppIconURLs(forAppIds appIds: [String]) async -> [String: URL] {
        record("fetchAppIconURLs")
        if let iconGate { await iconGate.hold() }
        lock.withLock { iconLookupDone = true }
        return iconURLs
    }
    func fetchVersions(appId: String) async throws -> [ReleaseVersion] { try await base.fetchVersions(appId: appId) }
    func fetchLocalizations(versionId: String) async throws -> [RemoteLocaleNote] {
        record("fetchLocalizations")
        if let localizationsGate { await localizationsGate.hold() }
        if let fetchLocalizationsError { throw fetchLocalizationsError }
        return try await base.fetchLocalizations(versionId: versionId)
    }
    func updateWhatsNew(localizationId: String, text: String) async throws -> RemoteLocaleNote {
        try await base.updateWhatsNew(localizationId: localizationId, text: text)
    }
    func updateStoreMetadata(localizationId: String, metadata: StoreMetadataFields) async throws -> RemoteLocaleNote {
        try await base.updateStoreMetadata(localizationId: localizationId, metadata: metadata)
    }
    func updateStoreMetadataField(
        localizationId: String, field: StoreCopyField, value: String
    ) async throws -> RemoteLocaleNote {
        try await base.updateStoreMetadataField(localizationId: localizationId, field: field, value: value)
    }
    func createLocalization(versionId: String, locale: String, text: String) async throws -> RemoteLocaleNote {
        try await base.createLocalization(versionId: versionId, locale: locale, text: text)
    }
    func createVersion(appId: String, versionString: String, platform: String) async throws -> ReleaseVersion {
        try await base.createVersion(appId: appId, versionString: versionString, platform: platform)
    }
    func fetchBuilds(appId: String, marketingVersion: String) async throws -> [Build] {
        try await base.fetchBuilds(appId: appId, marketingVersion: marketingVersion)
    }
    func fetchAllBuilds(appId: String) async throws -> [Build] { try await base.fetchAllBuilds(appId: appId) }
    func fetchAttachedBuild(versionId: String) async throws -> Build? {
        record("fetchAttachedBuild")
        if let fetchAttachedBuildError { throw fetchAttachedBuildError }
        return try await base.fetchAttachedBuild(versionId: versionId)
    }
    func setBuild(_ buildId: String?, forVersion versionId: String) async throws {
        try await base.setBuild(buildId, forVersion: versionId)
    }
    func updateVersion(versionId: String, releaseType: String?) async throws {
        try await base.updateVersion(versionId: versionId, releaseType: releaseType)
    }
    func replaceScreenshots(
        localizationId: String, displayType: String, files: [URL], onProgress: (@Sendable (Int, Int, String) -> Void)?
    ) async throws -> Int {
        try await base.replaceScreenshots(
            localizationId: localizationId, displayType: displayType, files: files, onProgress: onProgress)
    }
    func fetchScreenshotSets(localizationId: String) async throws -> [RemoteScreenshotSet] {
        try await base.fetchScreenshotSets(localizationId: localizationId)
    }
    func submitForReview(appId: String, versionId: String, platform: String) async throws -> String {
        try await base.submitForReview(appId: appId, versionId: versionId, platform: platform)
    }
}

private actor LaunchGate {
    private var entered = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var workWaiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true
        startWaiters.forEach { $0.resume() }
        startWaiters = []
        if released { return }
        await withCheckedContinuation { workWaiters.append($0) }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
    func release() {
        released = true
        workWaiters.forEach { $0.resume() }
        workWaiters = []
    }
}
