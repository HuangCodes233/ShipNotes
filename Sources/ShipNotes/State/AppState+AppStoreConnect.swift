import Foundation
import Observation
#if canImport(AppKit)
import AppKit
#endif

private func captureAsyncResult<Value: Sendable>(
    _ operation: @Sendable () async throws -> Value
) async -> Result<Value, Error> {
    do {
        return .success(try await operation())
    } catch {
        return .failure(error)
    }
}

@MainActor
extension AppState {
    /// A successful network operation does not repair failed local persistence.
    /// Keep that actionable warning until the draft store succeeds or the user
    /// explicitly dismisses it.
    func clearLastErrorPreservingWorkspaceDraftError() {
        guard let lastError else { return }
        guard lastError.message != workspaceDraftSaveError else { return }
        if lastError.message == workspaceDraftConflictError {
            let hasReleaseChanges = localeNotes.contains { $0.localText != ($0.remoteText ?? "") }
            let hasStoreCopyChanges = storeCopyLocales.contains { row in
                StoreCopyField.allCases.contains {
                    row.localMetadata.value(for: $0) != (row.remoteMetadata?.value(for: $0) ?? "")
                }
            }
            guard !hasReleaseChanges, !hasStoreCopyChanges else { return }
            workspaceDraftConflictError = nil
        }
        self.lastError = nil
    }

    /// Returns whether the version was created. Sheets use the result instead
    /// of `lastError`, which can hold an unrelated message from earlier.
    @discardableResult
    func createVersion(versionString: String, platform: String? = nil) async -> Bool {
        guard let appId = selectedAppId else {
            setError(L("Select an app first."))
            return false
        }
        let trimmedVersion = versionString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVersion.isEmpty else {
            setError(L("Version string cannot be empty."))
            return false
        }

        // Default platform: same as the currently-selected version's platform,
        // or the first existing version's platform, or IOS as a last resort.
        let resolvedPlatform: String =
            platform
            ?? selectedVersion.flatMap { Self.apiPlatformValue(from: $0.platform) }
            ?? (versionsByApp[appId]?.first.flatMap { Self.apiPlatformValue(from: $0.platform) })
            ?? "IOS"

        guard let service = appStoreService else {
            setError(L("Connect App Store Connect before creating a version."))
            return false
        }
        isLoadingRemote = true
        defer { isLoadingRemote = false }

        do {
            let newVersion = try await service.createVersion(
                appId: appId,
                versionString: trimmedVersion,
                platform: resolvedPlatform
            )
            let versions = try await service.fetchVersions(appId: appId)
            versionsByApp[appId] = versions
            let chosenId =
                versions.first { $0.id == newVersion.id }?.id
                ?? versions.first { $0.versionString == newVersion.versionString }?.id
                ?? newVersion.id
            // Sample data still uses the mock note loader so first-run drafts
            // stay visible; live accounts fetch remote localizations.
            clearLastErrorPreservingWorkspaceDraftError()
            if isUsingMockData {
                selectMockVersion(chosenId)
            } else {
                await selectLiveVersion(chosenId, resetSource: true)
            }
            return true
        } catch {
            handleError(error)
            return false
        }
    }

    internal static func apiPlatformValue(from display: String) -> String? {
        switch display.lowercased() {
        case "ios", "ipados": return "IOS"
        case "macos": return "MAC_OS"
        case "tvos": return "TV_OS"
        case "visionos", "xros": return "VISION_OS"
        default: return nil
        }
    }

    /// Returns whether the version is now submitted. The sheet dismisses on
    /// this result — `lastError` alone can't tell "submitted" apart from
    /// "stopped before submitting without setting an error".
    @discardableResult
    func submitSelectedVersionForReview(releaseType: ReleaseType?) async -> Bool {
        guard !isSubmittingForReview, !isSyncing, !isUploadingScreenshots, !isLoadingRemote else { return false }
        guard !isAIRunning, workspaceImportRequestsInFlight == 0, pendingImport == nil else {
            setError(
                L(
                    "Wait for AI or source imports to finish and confirm any pending import before submitting for review."
                ))
            return false
        }
        guard let service = appStoreService,
            let appId = selectedAppId,
            let version = selectedVersion
        else {
            // Mock mode (or nothing selected): silently doing nothing would
            // look like a broken button, so surface why the no-op happened.
            if selectedVersion != nil {
                setError(
                    L("Submitting for review requires a live App Store Connect connection. Mock data is read-only."),
                    category: .validation)
            }
            return false
        }

        let reviewConnectionRequestID = appStoreConnectionRequestID
        let reviewAccountID = workspaceDraftAccountID
        let reviewSyncGeneration = syncGeneration
        func isCurrentReviewTarget() -> Bool {
            !Task.isCancelled && selectedAppId == appId && selectedVersionId == version.id
                && appStoreConnectionRequestID == reviewConnectionRequestID
                && workspaceDraftAccountID == reviewAccountID && syncGeneration == reviewSyncGeneration
        }
        reviewBlockedWorkspaceChange = false
        isSubmittingForReview = true
        defer {
            isSubmittingForReview = false
            isFinalizingReviewSubmission = false
            if reviewBlockedWorkspaceChange {
                setError(
                    L(
                        "An edit or import arrived while review submission was in progress and was not applied. Review the version state before trying again."
                    ))
                reviewBlockedWorkspaceChange = false
            }
        }
        // Any message now in `lastError` predates this attempt.
        clearLastErrorPreservingWorkspaceDraftError()

        // A previous attempt can leave failed rows with unsent edits. Recover
        // their current validation state before collecting changes; filtering
        // by the old status alone silently submitted the previous remote copy.
        recoverSyncingStates()
        recoverStaleStoreCopyStates()

        // Step 0: Auto-sync any locale that's edited locally but not yet
        // pushed to App Store Connect. Without this, "edit then directly hit
        // Submit" would send the OLD release notes to Apple - easy footgun.
        let pendingLocales =
            localeNotes
            .filter { transformedTextForSync($0.localText) != ($0.remoteText ?? "") }
            .map(\.locale)
        if localeNotes.contains(where: { pendingLocales.contains($0.locale) && $0.status == .missing }) {
            setError(
                L(
                    "Some release notes could not be synced to App Store Connect. Fix the failed locales, then submit again."
                ),
                category: .validation)
            return false
        }
        if !pendingLocales.isEmpty {
            let ok = await syncLiveLocales(pendingLocales, generation: reviewSyncGeneration)
            guard isCurrentReviewTarget() else { return false }
            // Release-note sync marks failed rows but leaves the banner alone.
            guard ok else {
                if lastError == nil {
                    setError(
                        L(
                            "Some release notes could not be synced to App Store Connect. Fix the failed locales, then submit again."
                        ),
                        category: .appStoreConnect,
                        isRetryable: true
                    )
                }
                return false
            }
        }

        // Step 0b: Same for store copy (description/keywords/etc). It syncs
        // separately from release notes, so an edited-but-unsynced store copy
        // would otherwise be submitted with its old values.
        let pendingStoreCopy =
            storeCopyLocales
            .filter { $0.changedFieldCount > 0 || $0.status == .invalid || $0.status == .overLimit }
            .map(\.locale)
        if !pendingStoreCopy.isEmpty {
            let ok = await syncLiveStoreCopyLocales(pendingStoreCopy, generation: reviewSyncGeneration)
            guard isCurrentReviewTarget() else { return false }
            guard ok else {
                if lastError == nil {
                    setError(
                        L(
                            "Some store copy could not be synced to App Store Connect. Fix the failed locales, then submit again."
                        ),
                        category: .appStoreConnect,
                        isRetryable: true
                    )
                }
                return false
            }
        }

        // Edits made during either awaited sync remain drafts. Require another
        // review attempt instead of locking the version with those edits unsent.
        guard isCurrentReviewTarget() else { return false }
        guard !localeNotes.contains(where: { transformedTextForSync($0.localText) != ($0.remoteText ?? "") }) else {
            setError(
                L(
                    "Some release notes could not be synced to App Store Connect. Fix the failed locales, then submit again."
                ),
                category: .validation)
            return false
        }
        guard
            !storeCopyLocales.contains(where: {
                $0.changedFieldCount > 0 || $0.status == .invalid || $0.status == .overLimit
            })
        else {
            setError(
                L(
                    "Some store copy could not be synced to App Store Connect. Fix the failed locales, then submit again."
                ),
                category: .validation)
            return false
        }

        let reviewedRevision = workspaceContentRevision
        do {
            if let releaseType {
                try await service.updateVersion(versionId: version.id, releaseType: releaseType.rawValue)
            }
            // Release-type updates suspend too. Reconfirm exactly the workspace
            // the user reviewed before entering the irreversible API phase.
            guard isCurrentReviewTarget() else { return false }
            guard !isAIRunning, workspaceImportRequestsInFlight == 0, pendingImport == nil else {
                setError(
                    L(
                        "Wait for AI or source imports to finish and confirm any pending import before submitting for review."
                    ))
                return false
            }
            guard workspaceContentRevision == reviewedRevision, !isLoadingRemote, !isSyncing, !isUploadingScreenshots,
                !localeNotes.contains(where: { transformedTextForSync($0.localText) != ($0.remoteText ?? "") }),
                !storeCopyLocales.contains(where: {
                    $0.changedFieldCount > 0 || $0.status == .invalid || $0.status == .overLimit
                })
            else {
                setError(
                    L(
                        "The workspace changed while preparing review submission. Review the latest draft and submit again."
                    ))
                return false
            }
            isFinalizingReviewSubmission = true
            let platform = Self.apiPlatformValue(from: version.platform) ?? "IOS"
            _ = try await service.submitForReview(appId: appId, versionId: version.id, platform: platform)
            // The request may already have succeeded if navigation or a
            // connection replacement happened outside normal UI entry points.
            // Do not install this account's response into the new workspace.
            guard isCurrentReviewTarget() else { return true }
            // Refresh versions so the picker shows the new state ("WAITING_FOR_REVIEW").
            let refreshed = try await service.fetchVersions(appId: appId)
            guard isCurrentReviewTarget() else { return true }
            versionsByApp[appId] = refreshed
            clearLastErrorPreservingWorkspaceDraftError()
            if isAppleAdsConfigured {
                offerPromoteAfterSubmit = true
            }
            return true
        } catch {
            guard isCurrentReviewTarget() else { return false }
            if await recoverSubmittedVersionState(service: service, appId: appId, versionId: version.id) {
                guard isCurrentReviewTarget() else { return true }
                clearLastErrorPreservingWorkspaceDraftError()
                if isAppleAdsConfigured {
                    offerPromoteAfterSubmit = true
                }
                return true
            }
            guard isCurrentReviewTarget() else { return false }
            handleError(error)
            return false
        }
    }

    func recoverSubmittedVersionState(
        service: AppStoreConnectServicing,
        appId: String,
        versionId: String
    ) async -> Bool {
        let connectionRequestID = appStoreConnectionRequestID
        let accountID = workspaceDraftAccountID
        let generation = syncGeneration
        do {
            let refreshed = try await service.fetchVersions(appId: appId)
            guard appStoreConnectionRequestID == connectionRequestID, workspaceDraftAccountID == accountID,
                syncGeneration == generation, selectedAppId == appId, selectedVersionId == versionId
            else { return false }
            versionsByApp[appId] = refreshed
            return refreshed.first { $0.id == versionId }?.appStoreState.isSubmittedForReview == true
        } catch {
            return false
        }
    }

    func loadBuildsForSelectedVersion() async {
        guard let service = appStoreService,
            let appId = selectedAppId,
            let version = selectedVersion
        else { return }
        let versionId = version.id

        isLoadingBuilds = true
        defer { isLoadingBuilds = false }

        // Two unstructured tasks, not `async let`: async-let children belong
        // to an implicit TaskGroup, and the macOS 27.2 beta runtime crashed
        // in TaskGroup::offer when such a group tore down mid-flight (see
        // mapConcurrently). Each task captures its own error; results are
        // applied only when both finish.
        let buildsTask = Task {
            await captureAsyncResult {
                try await service.fetchBuilds(appId: appId, marketingVersion: version.versionString)
            }
        }
        let attachedTask = Task {
            await captureAsyncResult {
                try await service.fetchAttachedBuild(versionId: versionId)
            }
        }
        let (builds, attached) = (await buildsTask.value, await attachedTask.value)

        switch (builds, attached) {
        case let (.success(fetchedBuilds), .success(attachedBuild)):
            buildsByVersion[versionId] = fetchedBuilds
            if let attachedBuild {
                attachedBuildByVersion[versionId] = attachedBuild
            } else {
                attachedBuildByVersion.removeValue(forKey: versionId)
            }
            clearLastErrorPreservingWorkspaceDraftError()
        case let (.failure(error), _):
            handleError(error)
        case let (_, .failure(error)):
            handleError(error)
        }
    }

    /// Refreshes the two independent sources needed by the new-version sheet:
    /// App Store version records and uploaded prerelease builds. This does not
    /// change the currently selected version or reload the workspace.
    func refreshVersionCreationContext() async {
        guard let service = appStoreService, let appId = selectedAppId else { return }

        let requestID = UUID()
        versionCreationContextRequestID = requestID
        isLoadingVersionCreationContext = true
        versionCreationContextError = nil
        defer {
            if versionCreationContextRequestID == requestID {
                versionCreationContextRequestID = nil
                isLoadingVersionCreationContext = false
            }
        }

        // Unstructured tasks instead of `async let` — same TaskGroup::offer
        // reason as loadBuildsForSelectedVersion above.
        let buildsTask = Task {
            await captureAsyncResult {
                try await service.fetchAllBuilds(appId: appId)
            }
        }
        let versionsTask = Task {
            await captureAsyncResult {
                try await service.fetchVersions(appId: appId)
            }
        }
        let (builds, versions) = (await buildsTask.value, await versionsTask.value)

        guard versionCreationContextRequestID == requestID, selectedAppId == appId else { return }

        var errors: [String] = []
        switch builds {
        case .success(let builds): uploadedBuildsByApp[appId] = builds
        case .failure(let error): errors.append(error.localizedDescription)
        }
        switch versions {
        case .success(let versions): versionsByApp[appId] = versions
        case .failure(let error): errors.append(error.localizedDescription)
        }

        versionCreationContextError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    /// Returns whether the build change was accepted by App Store Connect.
    @discardableResult
    func setBuildForSelectedVersion(_ buildId: String?) async -> Bool {
        guard allowWorkspaceMutation() else { return false }
        guard let service = appStoreService, let versionId = selectedVersionId else {
            setError(L("Connect App Store Connect before choosing a build."))
            return false
        }
        isLoadingBuilds = true
        defer { isLoadingBuilds = false }
        do {
            try await service.setBuild(buildId, forVersion: versionId)
            let updated = try? await service.fetchAttachedBuild(versionId: versionId)
            if let updated {
                attachedBuildByVersion[versionId] = updated
            } else {
                attachedBuildByVersion.removeValue(forKey: versionId)
            }
            clearLastErrorPreservingWorkspaceDraftError()
            return true
        } catch {
            handleError(error)
            return false
        }
    }

    func refreshAttachedBuild(versionId: String, surfaceErrors: Bool) async {
        guard let service = appStoreService else { return }
        isLoadingBuilds = true
        defer { isLoadingBuilds = false }

        do {
            if let attached = try await service.fetchAttachedBuild(versionId: versionId) {
                attachedBuildByVersion[versionId] = attached
            } else {
                attachedBuildByVersion.removeValue(forKey: versionId)
            }
            if surfaceErrors {
                clearLastErrorPreservingWorkspaceDraftError()
            }
        } catch {
            if surfaceErrors {
                handleError(error)
            }
        }
    }

    @discardableResult
    func refreshApps() async -> Bool {
        guard let service = appStoreService else {
            bootstrapWithMockData()
            return false
        }

        let connectionRequestID = appStoreConnectionRequestID
        let accountID = workspaceDraftAccountID
        func isCurrentConnection() -> Bool {
            appStoreConnectionRequestID == connectionRequestID && workspaceDraftAccountID == accountID
        }
        isLoadingRemote = true
        defer {
            if isCurrentConnection() { isLoadingRemote = false }
        }

        do {
            let fetchedApps = try await service.fetchApps()
            guard isCurrentConnection() else { return false }
            let previouslySelected = selectedAppId
            // Same account, so icons already resolved for it stay valid; carry
            // them over until the new lookup lands instead of blinking off.
            apps = isUsingMockData ? fetchedApps : Self.carryingOverIconURLs(from: apps, to: fetchedApps)
            // Leaving sample data changes the draft account key.
            if isUsingMockData { saveCurrentWorkspaceDraft() }
            isUsingMockData = false
            connectionStatus = "Connected to App Store Connect"
            clearLastErrorPreservingWorkspaceDraftError()
            startAppIconLookup(service: service)

            // Keep the user on whatever app they had selected if it still
            // exists after the refresh; only fall back to the first app (or
            // clear) when the selection is gone or nothing was selected.
            if let previouslySelected, apps.contains(where: { $0.id == previouslySelected }) {
                await refreshLiveVersionsForSelectedApp()
                return isCurrentConnection()  // Preserve the current connection after a suspended refresh.
            }

            saveCurrentWorkspaceDraft()
            versionsByApp = [:]
            resetWorkspaceSelection()
            if let nextApp = apps.first(where: { $0.id == preferredWorkspaceDraftAppID }) ?? apps.first {
                await selectLiveApp(nextApp.id)
            } else {
                selectedAppId = nil
                selectedVersionId = nil
            }
            return isCurrentConnection()
        } catch {
            guard isCurrentConnection() else { return false }
            handleError(error)
            return false
        }
    }

    /// Resolve icons for the installed app list in the background. The list
    /// is usable without them; they merge in by app id when they arrive.
    func startAppIconLookup(service: any AppStoreConnectServicing) {
        appIconLookupTask?.cancel()
        let appIds = apps.map(\.id)
        guard !appIds.isEmpty else {
            appIconLookupTask = nil
            return
        }
        let connectionRequestID = appStoreConnectionRequestID
        let accountID = workspaceDraftAccountID
        appIconLookupTask = Task {
            let iconURLs = await service.fetchAppIconURLs(forAppIds: appIds)
            guard !Task.isCancelled else { return }
            mergeAppIconURLs(iconURLs, connectionRequestID: connectionRequestID, accountID: accountID)
        }
    }

    /// Apply looked-up icons only to the connection that asked for them, and
    /// only to apps that are still listed. A late result after an account
    /// switch, a sample-data fallback or a refresh that dropped apps must not
    /// decorate the wrong list.
    func mergeAppIconURLs(_ iconURLs: [String: URL], connectionRequestID: UUID?, accountID: String?) {
        guard !iconURLs.isEmpty, !isUsingMockData,
            appStoreConnectionRequestID == connectionRequestID, workspaceDraftAccountID == accountID
        else { return }
        var updated = apps
        var changed = false
        for index in updated.indices {
            guard let url = iconURLs[updated[index].id], updated[index].iconURL != url else { continue }
            updated[index].iconURL = url
            changed = true
        }
        // One assignment, so observers see one list change, not one per icon.
        if changed { apps = updated }
    }

    static func carryingOverIconURLs(from previous: [AppRecord], to fetched: [AppRecord]) -> [AppRecord] {
        let knownIcons = Dictionary(
            previous.compactMap { app in app.iconURL.map { (app.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        guard !knownIcons.isEmpty else { return fetched }
        return fetched.map { app in
            var app = app
            if app.iconURL == nil { app.iconURL = knownIcons[app.id] }
            return app
        }
    }

    func existingLocalizationId(for locale: String) -> String? {
        localeNotes.first(where: { $0.locale == locale })?.remoteLocalizationId
            ?? storeCopyLocales.first(where: { $0.locale == locale })?.remoteLocalizationId
            ?? remoteNotesByLocale[locale]?.localizationId
    }

    /// Resolve (or create) the localization for `locale` on `versionId`.
    ///
    /// Loaded localization IDs belong to the selected version only, so they are
    /// consulted — and newly learned IDs written back — only while `versionId`
    /// is still selected. Long operations that outlive a version switch pass the
    /// ID they captured up front via `knownLocalizationId`.
    func ensureLocalizationId(
        for locale: String,
        versionId: String,
        service: AppStoreConnectServicing,
        text: String = "",
        knownLocalizationId: String? = nil
    ) async throws -> String {
        if let knownLocalizationId {
            return knownLocalizationId
        }
        let isSelectedVersion = selectedVersionId == versionId
        if isSelectedVersion, let id = existingLocalizationId(for: locale) {
            return id
        }

        let noteText =
            text.isEmpty && isSelectedVersion
            ? (localeNotes.first { $0.locale == locale }?.localText ?? "")
            : text
        let created: RemoteLocaleNote
        do {
            created = try await service.createLocalization(
                versionId: versionId,
                locale: locale,
                text: transformedTextForSync(noteText)
            )
        } catch {
            guard isDuplicateLocalizationError(error),
                let existing = try await refreshExistingLocalization(
                    locale: locale,
                    versionId: versionId,
                    service: service
                )
            else {
                throw error
            }
            return existing.localizationId
        }

        if selectedVersionId == versionId {
            applyRemoteLocalizationIdentity(created)
        }
        return created.localizationId
    }

    func isDuplicateLocalizationError(_ error: Error) -> Bool {
        guard case AppStoreConnectClientError.requestFailed(let statusCode, let message) = error,
            statusCode == 409
        else {
            return false
        }
        let normalized = message.lowercased()
        return normalized.contains("already exists")
            || normalized.contains("duplicate")
            || normalized.contains("attribute.invalid.duplicate")
    }

    func refreshExistingLocalization(
        locale: String,
        versionId: String,
        service: AppStoreConnectServicing
    ) async throws -> RemoteLocaleNote? {
        let remoteNotes = try await service.fetchLocalizations(versionId: versionId)
        if selectedVersionId == versionId {
            remoteNotes.forEach(applyRemoteLocalizationIdentity)
        }
        return remoteNotes.first { $0.locale.caseInsensitiveCompare(locale) == .orderedSame }
    }

    func applyRemoteLocalizationIdentity(_ remote: RemoteLocaleNote) {
        let locale = remote.locale
        var merged = remote
        if let existing = remoteNotesByLocale[locale] {
            merged.storeMetadata = remote.storeMetadata == .empty ? existing.storeMetadata : remote.storeMetadata
        }
        remoteNotesByLocale[locale] = merged

        applyRemoteIdentity(merged)
        if let copyIndex = storeCopyLocales.firstIndex(where: { $0.locale == locale }) {
            storeCopyLocales[copyIndex].remoteLocalizationId = merged.localizationId
        }
    }

    func configureLiveClient(_ credentials: AppStoreConnectCredentials, service: (any AppStoreConnectServicing)? = nil)
    {
        let credentials = (try? credentials.validated()) ?? credentials.trimmed
        appStoreService = service ?? AppStoreConnectClient(credentials: credentials)
        credentialSummary = credentials.summary
        isUsingMockData = false
        isRestoringSavedConnection = false
        accounts = [account(from: credentials)]
    }

    func account(from credentials: AppStoreConnectCredentials) -> Account {
        Account(
            id: "app-store-connect-\(credentials.keyId)",
            name: credentials.accountName,
            issuerId: credentials.issuerId,
            keyId: credentials.keyId,
            privateKeyReference: "keychain:org.shipnotes.app.appstoreconnect",
            createdAt: Date(),
            lastUsedAt: Date()
        )
    }

    func selectMockApp(_ id: String) {
        guard allowWorkspaceMutation() else { return }
        guard selectedAppId != id else { return }
        saveCurrentWorkspaceDraft()
        resetScreenshotWorkspace()
        selectedAppId = id
        selectedVersionId = nil
        resetWorkspaceSelection()
        let versions = versionsByApp[id] ?? []
        let preferredVersionID = preferredWorkspaceDraftVersionID(for: id)
        if let preferred = versions.first(where: { $0.id == preferredVersionID })
            ?? versions.first(where: { $0.canEditMetadata }) ?? versions.first
        {
            selectMockVersion(preferred.id)
        } else {
            selectedVersionId = nil
        }
    }

    func selectMockVersion(_ id: String) {
        guard allowWorkspaceMutation() else { return }
        guard selectedVersionId != id else { return }
        saveCurrentWorkspaceDraft()
        selectedVersionId = id
        storeCopyLocales = []
        selectedStoreCopyLocale = nil
        storeCopySourceURL = nil
        storeCopySourceDescription = nil
        pendingScreenshotReplacement = nil
        resetRemoteScreenshotCounts()
        sourceFolder = nil
        sourceDescription = "Mock sample data"
        watching = false
        loadMockNotesForCurrentVersion()
        restoreCurrentWorkspaceDraft()
    }

    func selectLiveApp(_ id: String) async {
        guard allowWorkspaceMutation() else { return }
        guard selectedAppId != id else { return }
        guard let service = appStoreService else { return }
        saveCurrentWorkspaceDraft()
        let requestedAppId = id
        resetScreenshotWorkspace()
        selectedAppId = id
        selectedVersionId = nil
        resetWorkspaceSelection()

        do {
            let versions = try await service.fetchVersions(appId: id)
            guard selectedAppId == requestedAppId else { return }
            versionsByApp[id] = versions
            let preferredVersionID = preferredWorkspaceDraftVersionID(for: id)
            if let preferred = versions.first(where: { $0.id == preferredVersionID })
                ?? versions.first(where: { $0.canEditMetadata }) ?? versions.first
            {
                await selectLiveVersion(preferred.id, resetSource: true)
            } else {
                clearLastErrorPreservingWorkspaceDraftError()
            }
        } catch {
            guard selectedAppId == requestedAppId else { return }
            handleError(error)
        }
    }

    func refreshLiveVersionsForSelectedApp() async {
        guard let service = appStoreService, let appId = selectedAppId else { return }
        let requestedAppId = appId

        isLoadingRemote = true
        defer { isLoadingRemote = false }

        do {
            let versions = try await service.fetchVersions(appId: appId)
            guard selectedAppId == requestedAppId else { return }
            versionsByApp[appId] = versions
            // A user may select a different version while refresh is waiting.
            // Preserve the selection visible now instead of restoring the one
            // captured before the request.
            let currentVersionId = selectedVersionId
            let previous = versions.first { $0.id == currentVersionId }
            let preferred =
                previous?.canEditMetadata == true
                ? previous
                : (versions.first { $0.canEditMetadata } ?? previous ?? versions.first)

            clearLastErrorPreservingWorkspaceDraftError()
            if let preferred, preferred.id != currentVersionId {
                await selectLiveVersion(preferred.id, resetSource: true)
            } else {
                // Only reached with no preferred version, or the current one:
                // clearing a vanished selection must capture pending edits first.
                if preferred?.id != currentVersionId { saveCurrentWorkspaceDraft() }
                selectedVersionId = preferred?.id
                if let versionId = selectedVersionId {
                    await refreshAttachedBuild(versionId: versionId, surfaceErrors: true)
                }
            }
        } catch {
            guard selectedAppId == requestedAppId else { return }
            handleError(error)
        }
    }

    func selectLiveVersion(_ id: String, resetSource: Bool) async {
        guard allowWorkspaceMutation() else { return }
        guard selectedVersionId != id else { return }
        guard let service = appStoreService else { return }
        saveCurrentWorkspaceDraft()
        let requestedAppId = selectedAppId
        let requestedVersionId = id
        // Switching versions invalidates any sync in flight: cancel it and bump
        // the generation so a late response can't write the old version's text
        // into the state we are about to load.
        cancelSync()
        selectedVersionId = id
        pendingScreenshotReplacement = nil
        resetRemoteScreenshotCounts()
        remoteNotesByLocale = [:]
        storeCopyLocales = []
        selectedStoreCopyLocale = nil
        storeCopySourceURL = nil
        storeCopySourceDescription = nil
        if resetSource {
            sourceFolder = nil
            sourceDescription = nil
            watching = false
            retargetFileWatcher()
            localeNotes = []
            selectedLocale = nil
        }

        // The attached-build lookup runs alongside the localizations fetch
        // (an unstructured task, not `async let`: see
        // loadBuildsForSelectedVersion). Its success is cached right away,
        // keyed by version id, so a result for a version that is no longer
        // selected is harmless. Its error is surfaced only below, after the
        // localizations succeeded and the version is still selected, so the
        // two requests cannot overwrite each other's banner.
        let attachedBuildTask = startAttachedBuildLookup(service: service, versionId: id)

        do {
            let remoteNotes = try await service.fetchLocalizations(versionId: id)
            guard selectedAppId == requestedAppId, selectedVersionId == requestedVersionId else { return }
            // ASC can briefly return the same localization twice mid-update;
            // crashing on duplicates would take the whole workspace down.
            remoteNotesByLocale = Dictionary(
                remoteNotes.map { ($0.locale, $0) }, uniquingKeysWith: { first, _ in first })
            clearLastErrorPreservingWorkspaceDraftError()
            applyLocalAndRemote(locales: [:], sourceFiles: [:], useRemoteAsLocalWhenMissing: true)
            // Establish this version's draft and baseline before exposing an
            // awaited build lookup to edits from any shared window.
            restoreCurrentWorkspaceDraft()
            refreshRemoteScreenshotCountsIfNeeded()
            let attachedBuildResult = await attachedBuildTask.value
            guard selectedAppId == requestedAppId, selectedVersionId == requestedVersionId else { return }
            switch attachedBuildResult {
            case .success: clearLastErrorPreservingWorkspaceDraftError()
            case .failure(let error): handleError(error)
            }
        } catch {
            guard selectedAppId == requestedAppId, selectedVersionId == requestedVersionId else { return }
            handleError(error)
        }
    }

    /// Fetches the build attached to `versionId` and caches it. Errors are
    /// returned, not surfaced, so the caller decides whether they still apply.
    private func startAttachedBuildLookup(
        service: any AppStoreConnectServicing,
        versionId: String
    ) -> Task<Result<Build?, Error>, Never> {
        isLoadingBuilds = true
        return Task {
            let result = await captureAsyncResult {
                try await service.fetchAttachedBuild(versionId: versionId)
            }
            isLoadingBuilds = false
            if case .success(let attached) = result {
                if let attached {
                    attachedBuildByVersion[versionId] = attached
                } else {
                    attachedBuildByVersion.removeValue(forKey: versionId)
                }
            }
            return result
        }
    }

    func bootstrapForLaunch() async {
        guard !hasBootstrappedForLaunch else { return }
        hasBootstrappedForLaunch = true
        // A returning user would otherwise watch sample apps and a MOCK badge
        // for the first seconds of every launch before their account swaps
        // in. With the saved-credentials hint, show a neutral connecting state
        // instead; any path that ends without a live account falls back to
        // sample data exactly as before.
        if hasSavedAppStoreConnectCredentials {
            beginRestoringSavedConnection()
        } else {
            bootstrapWithMockData()
        }
        Task {
            await reloadAIServiceFromKeychainInBackground(allowsAuthenticationUI: false)
        }
        Task {
            await reloadVisionAIServiceFromKeychainInBackground(allowsAuthenticationUI: false)
        }
        Task {
            await bootstrapLiveClientFromKeychainInBackground()
        }
        Task {
            await bootstrapAppleAdsFromKeychainInBackground()
        }
    }

    func bootstrapLiveClientFromKeychainInBackground() async {
        let requestID = UUID()
        appStoreConnectionRequestID = requestID
        // Every exit below that did not install a live account ends the
        // connecting state with today's fallback: sample data, keeping any
        // error the attempt surfaced. A no-op when launch already showed
        // sample data, or when a newer connection installed an account.
        defer { finishRestoringSavedConnectionWithSampleData() }
        let store = credentialStore
        let loadResult = await Task.detached(priority: .userInitiated) { () -> CredentialLoadResult in
            do {
                return .success(try store.load())
            } catch let error as AppStoreConnectCredentialError {
                return .failure(error)
            } catch {
                return .failure(.invalidStoredData)
            }
        }.value

        guard appStoreConnectionRequestID == requestID else { return }

        do {
            guard case let .success(credentials) = loadResult else {
                if case let .failure(error) = loadResult {
                    handleError(error)
                }
                return
            }
            guard let credentials else {
                // The Keychain item is gone (deleted outside the app, or a
                // fresh Keychain): stop promising a connection next launch.
                hasSavedAppStoreConnectCredentials = false
                return
            }
            _ = await connectCandidateCredentials(credentials, persist: false, requestID: requestID)
        }
    }

    /// Non-secret hint, stored in `defaults`, that the Keychain holds App
    /// Store Connect credentials. Only decides what launch shows first; the
    /// Keychain stays the source of truth.
    var hasSavedAppStoreConnectCredentials: Bool {
        get { defaults.bool(forKey: SettingsKey.hasSavedAppStoreConnectCredentials) }
        set {
            if newValue {
                defaults.set(true, forKey: SettingsKey.hasSavedAppStoreConnectCredentials)
            } else {
                defaults.removeObject(forKey: SettingsKey.hasSavedAppStoreConnectCredentials)
            }
        }
    }

    /// Launch state for a returning user: no sample data, no account, an
    /// empty app list and a neutral status until the saved connection either
    /// installs or falls back to sample data.
    func beginRestoringSavedConnection() {
        guard allowWorkspaceMutation() else { return }
        // Normally runs before any workspace loads; if one is open, its
        // pending edits are captured before the account and selection clear.
        saveCurrentWorkspaceDraft()
        appIconLookupTask?.cancel()
        appIconLookupTask = nil
        // No live service and no sample service: nothing can sync or load
        // while connecting, and every mutating entry point needs a selection,
        // which stays nil. `isUsingMockData` keeps its "no live account"
        // value, so the draft account is "sample" with no key to capture.
        appStoreService = nil
        isUsingMockData = true
        isRestoringSavedConnection = true
        connectionStatus = "Connecting to App Store Connect…"
        credentialSummary = nil
        accounts = []
        apps = []
        versionsByApp = [:]
        selectedAppId = nil
        selectedVersionId = nil
        resetWorkspaceSelection()
        resetScreenshotWorkspace()
    }

    func finishRestoringSavedConnectionWithSampleData() {
        guard isRestoringSavedConnection else { return }
        // Sample setup does not touch the banner today, but keep the failed
        // connection's message explicitly: it is why the user sees samples.
        let error = lastError
        bootstrapWithMockData()
        if lastError == nil { lastError = error }
    }

    func bootstrapWithMockData() {
        guard allowWorkspaceMutation() else { return }
        saveCurrentWorkspaceDraft()
        // Inject the in-memory service so sync/create/submit share the live
        // code path. `isUsingMockData` still gates UI that must not hit Apple.
        appStoreService = SampleAppStoreConnectService()
        isUsingMockData = true
        isRestoringSavedConnection = false
        appIconLookupTask?.cancel()
        appIconLookupTask = nil
        isLoadingRemote = false
        isSyncing = false
        syncActivityToken = nil
        connectionStatus = "Using mock sample data"
        credentialSummary = nil
        selectedAppId = nil
        selectedVersionId = nil
        resetWorkspaceSelection()
        resetScreenshotWorkspace()
        accounts = [MockAppStoreConnect.sampleAccount()]
        apps = MockAppStoreConnect.sampleApps()
        versionsByApp = [:]
        for app in apps {
            versionsByApp[app.id] = MockAppStoreConnect.sampleVersions(for: app.id)
        }
        if let nextApp = apps.first(where: { $0.id == preferredWorkspaceDraftAppID }) ?? apps.first {
            selectMockApp(nextApp.id)
        }
    }

    @discardableResult
    func saveCredentials(
        name: String, issuerId: String, keyId: String, privateKeyPEM: String,
        candidateService: (any AppStoreConnectServicing)? = nil
    ) async -> Bool {
        guard allowWorkspaceMutation() else { return false }
        do {
            let store = credentialStore
            let existingPrivateKey = try await Task.detached(priority: .userInitiated) { () throws -> String in
                try store.load()?.privateKeyPEM ?? ""
            }.value
            let trimmedPrivateKey = privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines)
            let credentials = try AppStoreConnectCredentials(
                name: name,
                issuerId: issuerId,
                keyId: keyId,
                privateKeyPEM: trimmedPrivateKey.isEmpty ? existingPrivateKey : privateKeyPEM
            )
            .validated()

            return await connectCandidateCredentials(credentials, persist: true, service: candidateService)
        } catch {
            handleError(error)
            return false
        }
    }

    @discardableResult
    func testConnection(candidateService: (any AppStoreConnectServicing)? = nil) async -> Bool {
        guard allowWorkspaceMutation() else { return false }
        do {
            let store = credentialStore
            let stored = try await Task.detached(priority: .userInitiated) { () throws -> AppStoreConnectCredentials? in
                try store.load()
            }.value
            let credentials: AppStoreConnectCredentials
            if let stored {
                credentials = stored
            } else {
                throw AppStoreConnectCredentialError.missingPrivateKey
            }
            return await connectCandidateCredentials(credentials, persist: false, service: candidateService)
        } catch {
            handleError(error)
            return false
        }
    }

    /// Validate a replacement connection without disturbing the installed
    /// account. In particular, failed validation, app-list loading or Keychain
    /// storage must leave the previous credentials and workspace usable.
    @discardableResult
    func connectCandidateCredentials(
        _ credentials: AppStoreConnectCredentials,
        persist: Bool,
        service suppliedService: (any AppStoreConnectServicing)? = nil,
        requestID suppliedRequestID: UUID? = nil
    ) async -> Bool {
        guard allowWorkspaceMutation() else { return false }
        let requestID = suppliedRequestID ?? UUID()
        appStoreConnectionRequestID = requestID
        let candidate = suppliedService ?? makeAppStoreConnectService(credentials)
        isLoadingRemote = true
        defer {
            if appStoreConnectionRequestID == requestID { isLoadingRemote = false }
        }
        do {
            // No separate `validateCredentials()` round trip: the app list is
            // the first authenticated request, and a bad key, issuer or
            // private key fails it with the same App Store Connect error.
            let candidateApps = try await candidate.fetchApps()
            guard !Task.isCancelled, appStoreConnectionRequestID == requestID else { return false }
            guard allowWorkspaceMutation() else { return false }
            if persist {
                let store = credentialStore
                try await Task.detached(priority: .userInitiated) { try store.save(credentials) }.value
                hasSavedAppStoreConnectCredentials = true
            }

            guard !Task.isCancelled, appStoreConnectionRequestID == requestID else { return false }
            guard allowWorkspaceMutation() else { return false }

            saveCurrentWorkspaceDraft()
            // Reconnecting the installed account (Test Connection, launch)
            // keeps its resolved icons until the new lookup lands.
            let previousLiveAccountID = isUsingMockData ? nil : workspaceDraftAccountID
            let previousApps = apps
            configureLiveClient(credentials, service: candidate)
            // Credentials reaching here are in the Keychain: just saved, or
            // loaded from it by launch and Test Connection.
            hasSavedAppStoreConnectCredentials = true
            selectedAppId = nil
            selectedVersionId = nil
            resetWorkspaceSelection()
            resetScreenshotWorkspace()
            versionsByApp = [:]
            apps =
                previousLiveAccountID != nil && previousLiveAccountID == workspaceDraftAccountID
                ? Self.carryingOverIconURLs(from: previousApps, to: candidateApps)
                : candidateApps
            connectionStatus = "Connected to App Store Connect"
            clearLastErrorPreservingWorkspaceDraftError()
            startAppIconLookup(service: candidate)
            if let app = candidateApps.first(where: { $0.id == preferredWorkspaceDraftAppID }) ?? candidateApps.first {
                await selectLiveApp(app.id)
            }
            return true
        } catch {
            guard appStoreConnectionRequestID == requestID else { return false }
            if !Self.isCancellation(error) { handleError(error) }
            return false
        }
    }

    func removeCredentials() {
        guard allowWorkspaceMutation() else { return }
        do {
            try credentialStore.delete()
            hasSavedAppStoreConnectCredentials = false
            appStoreConnectionRequestID = UUID()
            bootstrapWithMockData()
            clearLastErrorPreservingWorkspaceDraftError()
        } catch {
            handleError(error)
        }
    }

    func selectApp(_ id: String) {
        guard allowWorkspaceMutation() else { return }
        // Branch on `isUsingMockData`, not `appStoreService == nil`. Sample
        // mode now has a service, but selection must still load local drafts
        // that differ from remote so the first-run diff is visible.
        if isUsingMockData {
            selectMockApp(id)
        } else {
            Task { await selectLiveApp(id) }
        }
    }

    func selectVersion(_ id: String) {
        guard allowWorkspaceMutation() else { return }
        if isUsingMockData {
            selectMockVersion(id)
        } else {
            Task { await selectLiveVersion(id, resetSource: true) }
        }
    }

    func refreshSelectedAppVersions() {
        guard let appId = selectedAppId else { return }
        if isUsingMockData {
            Task {
                do {
                    guard let versions = try await appStoreService?.fetchVersions(appId: appId) else { return }
                    guard selectedAppId == appId else { return }
                    versionsByApp[appId] = versions
                } catch {
                    handleError(error)
                }
            }
        } else {
            Task { await refreshLiveVersionsForSelectedApp() }
        }
    }

}
