import CryptoKit
import Foundation
import Testing
@testable import ShipNotes

/// Skipping sets that already match App Store Connect, and bounded
/// concurrency inside one screenshot set.
@Suite("Screenshot upload optimizations", .serialized)
@MainActor
struct ScreenshotUploadOptimizationTests {
    // MARK: - Identical-set detection (preview)

    @Test func identicalRemoteSetIsSkippedAndLocaleRecordedAsSkipped() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.cleanUp() }
        let service = MockASCService()
        service.remoteScreenshotSets["loc-en"] = [fixture.remoteSet(localizationId: "loc-en", files: fixture.enFiles)]
        // ja's remote set holds other files, so it is still replaced.
        service.remoteScreenshotSets["loc-ja"] = [
            fixture.remoteSet(localizationId: "loc-ja", files: fixture.enFiles, checksums: ["0", "1"])
        ]
        let state = fixture.state(service: service)

        await state.prepareScreenshotReplacementPreview(locales: ["en-US", "ja"])

        let plan = try #require(state.pendingScreenshotReplacement)
        #expect(plan.slotCount == 1)
        #expect(plan.upToDateSlotCount == 1)
        #expect(plan.localeCount == 1)
        #expect(plan.remoteDeleteCount == 2)
        #expect(plan.localUploadCount == 2)
        #expect(plan.locales.first { $0.locale == "en-US" }?.replacingSlots.isEmpty == true)

        await state.uploadScreenshotReplacementPlan(plan)

        // No replace (DELETE/POST) for the identical set.
        #expect(service.replacedScreenshots.map(\.localizationId) == ["loc-ja"])
        let run = try #require(state.syncHistory.first)
        #expect(run.localeResults["en-US"] == .skipped)
        #expect(run.localeResults["ja"] == .succeeded)
    }

    @Test func setDifferingOnlyInOrderIsReplaced() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.cleanUp() }
        let service = MockASCService()
        service.remoteScreenshotSets["loc-en"] = [
            fixture.remoteSet(localizationId: "loc-en", files: Array(fixture.enFiles.reversed()))
        ]
        let state = fixture.state(service: service)

        await state.prepareScreenshotReplacementPreview(locales: ["en-US"])

        let plan = try #require(state.pendingScreenshotReplacement)
        #expect(plan.slotCount == 1)
        #expect(plan.upToDateSlotCount == 0)
    }

    @Test(arguments: [MissingMetadata.checksum, .processing])
    func incompleteRemoteMetadataForcesReplacement(_ missing: MissingMetadata) async throws {
        let fixture = try PreviewFixture()
        defer { fixture.cleanUp() }
        let service = MockASCService()
        var set = fixture.remoteSet(localizationId: "loc-en", files: fixture.enFiles)
        switch missing {
        case .checksum: set.screenshots[1].sourceFileChecksum = nil
        case .processing: set.screenshots[1].isDeliveryComplete = false
        }
        service.remoteScreenshotSets["loc-en"] = [set]
        let state = fixture.state(service: service)

        await state.prepareScreenshotReplacementPreview(locales: ["en-US"])

        let plan = try #require(state.pendingScreenshotReplacement)
        #expect(plan.slotCount == 1)
        #expect(plan.upToDateSlotCount == 0)
    }

    @Test func allIdenticalSetsReportUpToDateInsteadOfAnError() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.cleanUp() }
        let service = MockASCService()
        service.remoteScreenshotSets["loc-en"] = [fixture.remoteSet(localizationId: "loc-en", files: fixture.enFiles)]
        service.remoteScreenshotSets["loc-ja"] = [fixture.remoteSet(localizationId: "loc-ja", files: fixture.enFiles)]
        let state = fixture.state(service: service)

        await state.prepareScreenshotReplacementPreview(locales: ["en-US", "ja"])

        #expect(state.pendingScreenshotReplacement == nil)
        #expect(state.lastError == nil)
        #expect(
            state.screenshotUploadSummary
                == L("All selected screenshot sets already match App Store Connect. Nothing to upload."))
        #expect(service.replacedScreenshots.isEmpty)
    }

    @Test func sizeMismatchSkipsHashingAndReplaces() throws {
        let fixture = try PreviewFixture()
        defer { fixture.cleanUp() }
        var set = fixture.remoteSet(localizationId: "loc-en", files: fixture.enFiles)
        set.screenshots[0].fileSize = 999_999
        let comparison = ScreenshotSetComparison(remote: set.screenshots, localFiles: fixture.enFiles)
        #expect(!comparison.localFilesMatchRemote())
        let exact = ScreenshotSetComparison(
            remote: fixture.remoteSet(localizationId: "loc-en", files: fixture.enFiles).screenshots,
            localFiles: fixture.enFiles)
        #expect(exact.localFilesMatchRemote())
    }

    // MARK: - Client: fetch fields

    @Test func fetchedSetsCarryChecksumAndDeliveryState() async throws {
        OptimizationURLProtocol.store.reset { request in
            let query = request.url?.query ?? ""
            #expect(query.contains("sourceFileChecksum"))
            #expect(query.contains("assetDeliveryState"))
            return (
                200,
                #"""
                {"data":[{"id":"set-1","type":"appScreenshotSets","attributes":{"screenshotDisplayType":"APP_IPHONE_65"},
                  "relationships":{"appScreenshots":{"data":[{"type":"appScreenshots","id":"a"},{"type":"appScreenshots","id":"b"}]}}}],
                 "included":[
                  {"id":"a","type":"appScreenshots","attributes":{"fileName":"a.png","sourceFileChecksum":"abc","assetDeliveryState":{"state":"COMPLETE"}}},
                  {"id":"b","type":"appScreenshots","attributes":{"fileName":"b.png","assetDeliveryState":{"state":"UPLOAD_COMPLETE"}}}]}
                """#
            )
        }
        let sets = try await makeClient().fetchScreenshotSets(localizationId: "loc-1")
        let shots = try #require(sets.first?.screenshots)
        #expect(shots.map(\.sourceFileChecksum) == ["abc", nil])
        #expect(shots.map(\.isDeliveryComplete) == [true, false])
    }

    @Test func nonStringChecksumStillDecodesAndPlansReplacement() async throws {
        let fixture = try PreviewFixture()
        defer { fixture.cleanUp() }
        let sizes = try fixture.enFiles.map { try Data(contentsOf: $0).count }
        OptimizationURLProtocol.store.reset { request in
            (
                200,
                #"""
                {"data":[{"id":"set-1","type":"appScreenshotSets","attributes":{"screenshotDisplayType":"APP_IPHONE_65"},
                  "relationships":{"appScreenshots":{"data":[{"type":"appScreenshots","id":"a"},{"type":"appScreenshots","id":"b"}]}}}],
                 "included":[
                  {"id":"a","type":"appScreenshots","attributes":{"fileName":"a.png","fileSize":\#(sizes[0]),
                    "sourceFileChecksum":{"algorithm":"MD5","value":"x"},"assetDeliveryState":{"state":"COMPLETE"}}},
                  {"id":"b","type":"appScreenshots","attributes":{"fileName":"b.png","fileSize":\#(sizes[1]),
                    "sourceFileChecksum":42,"assetDeliveryState":{"state":"COMPLETE"}}}]}
                """#
            )
        }
        let sets = try await makeClient().fetchScreenshotSets(localizationId: "loc-en")
        let set = try #require(sets.first)
        #expect(set.screenshots.map(\.fileName) == ["a.png", "b.png"])
        #expect(set.screenshots.allSatisfy { $0.sourceFileChecksum == nil && $0.isDeliveryComplete })

        let service = MockASCService()
        service.remoteScreenshotSets["loc-en"] = sets
        let state = fixture.state(service: service)
        await state.prepareScreenshotReplacementPreview(locales: ["en-US"])
        let plan = try #require(state.pendingScreenshotReplacement)
        #expect(plan.slotCount == 1)
        #expect(plan.upToDateSlotCount == 0)
        #expect(plan.remoteDeleteCount == 2)
    }

    // MARK: - Client: concurrency inside one set

    @Test func concurrentUploadsKeepInputOrderInFinalOrderPatch() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try (0..<3).map { index in
            let url = folder.appending(path: "file-\(index).png")
            try Data("image-\(index)".utf8).write(to: url)
            return url
        }
        let orderPatch = RecordedBody()
        OptimizationURLProtocol.store.reset { request in
            Self.uploadRoute(request, failingPut: nil, orderPatch: orderPatch, completeIDs: 3)
        }
        // The first file finishes last.
        OptimizationURLProtocol.store.delay(0.3, forPath: "/shot-0")
        let progress = ProgressRecorder()

        let count = try await makeClient().replaceScreenshots(
            localizationId: "loc-1", displayType: "APP_IPHONE_65", files: files,
            onProgress: { index, total, _ in progress.record(index, total) })

        #expect(count == 3)
        // shot-1 committed before shot-0, yet the final order is the input order.
        let commits = OptimizationURLProtocol.store.requests
            .filter { $0.httpMethod == "PATCH" && $0.url?.path.hasPrefix("/v1/appScreenshots/") == true }
            .compactMap { $0.url?.lastPathComponent }
        #expect(commits.prefix(2) == ["shot-1", "shot-0"])
        #expect(orderPatch.ids == ["shot-0", "shot-1", "shot-2"])
        // Progress is a monotonically increasing completed count.
        #expect(progress.values == [0, 1, 2])
        #expect(progress.totals == [3, 3, 3])
    }

    @Test func failedFileDiscardsReservationsAndThrows() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try (0..<3).map { index in
            let url = folder.appending(path: "file-\(index).png")
            try Data("image-\(index)".utf8).write(to: url)
            return url
        }
        let orderPatch = RecordedBody()
        OptimizationURLProtocol.store.reset { request in
            Self.uploadRoute(request, failingPut: "shot-1", orderPatch: orderPatch, completeIDs: 3)
        }
        // shot-1 fails while shot-0 is still uploading.
        OptimizationURLProtocol.store.delay(0.3, forPath: "/shot-0")

        await #expect(throws: AppStoreConnectClientError.self) {
            _ = try await makeClient().replaceScreenshots(
                localizationId: "loc-1", displayType: "APP_IPHONE_65", files: files)
        }

        let requests = OptimizationURLProtocol.store.requests
        let deletes = Set(requests.filter { $0.httpMethod == "DELETE" }.compactMap { $0.url?.lastPathComponent })
        // The failed file's own reservation and the in-flight sibling that
        // committed are both removed; no file starts after the failure.
        #expect(deletes == ["shot-0", "shot-1"])
        #expect(requests.filter { $0.httpMethod == "POST" }.count == 2)
        #expect(orderPatch.ids == nil)
    }

    @Test func cancelledUploadThrowsAndNeverReachesProcessing() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = try (0..<3).map { index in
            let url = folder.appending(path: "file-\(index).png")
            try Data("image-\(index)".utf8).write(to: url)
            return url
        }
        let orderPatch = RecordedBody()
        OptimizationURLProtocol.store.reset { request in
            Self.uploadRoute(request, failingPut: nil, orderPatch: orderPatch, completeIDs: 3)
        }
        OptimizationURLProtocol.store.delay(1.0, forPath: "/shot-0")
        let client = makeClient()
        let upload = Task {
            try await client.replaceScreenshots(localizationId: "loc-1", displayType: "APP_IPHONE_65", files: files)
        }
        try await Task.sleep(for: .milliseconds(200))
        upload.cancel()

        await #expect(throws: CancellationError.self) { _ = try await upload.value }
        let requests = OptimizationURLProtocol.store.requests
        // No processing poll and no order PATCH with a partial list.
        let polls = requests.filter {
            $0.httpMethod == "GET" && $0.url?.query?.contains("assetDeliveryState") == true
                && $0.url?.query?.contains("fileName") == false
        }
        #expect(polls.isEmpty)
        #expect(orderPatch.ids == nil)
        // shot-1 committed before the cancellation and is discarded with it.
        let deletes = Set(requests.filter { $0.httpMethod == "DELETE" }.compactMap { $0.url?.lastPathComponent })
        #expect(deletes.contains("shot-1"))
    }

    @Test func oneFailedDeleteStopsBeforeAnyReservation() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "file.png")
        try Data("image".utf8).write(to: file)
        OptimizationURLProtocol.store.reset { request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod ?? "GET", path) {
            case ("GET", "/v1/appStoreVersionLocalizations/loc-1/appScreenshotSets"):
                return (200, Self.setJSON)
            case ("GET", "/v1/appScreenshotSets/set-1/appScreenshots"):
                let items = (0..<5).map { #"{"id":"old-\#($0)","type":"appScreenshots"}"# }.joined(separator: ",")
                return (200, #"{"data":[\#(items)]}"#)
            case ("DELETE", "/v1/appScreenshots/old-1"):
                return (403, #"{"errors":[{"detail":"Forbidden"}]}"#)
            case ("DELETE", _):
                return (204, "")
            default:
                Issue.record("Unexpected \(request.httpMethod ?? "") \(path)")
                return (500, "")
            }
        }

        await #expect(throws: AppStoreConnectClientError.self) {
            _ = try await makeClient().replaceScreenshots(
                localizationId: "loc-1", displayType: "APP_IPHONE_65", files: [file])
        }
        let methods = OptimizationURLProtocol.store.requests.compactMap(\.httpMethod)
        #expect(!methods.contains("POST"))
        // Bounded: at most the first window plus no further deletes once one failed.
        #expect(methods.filter { $0 == "DELETE" }.count <= AppStoreConnectClient.screenshotDeleteConcurrency + 1)
    }

    // MARK: - Helpers

    enum MissingMetadata: Sendable, CustomTestStringConvertible {
        case checksum, processing
        var testDescription: String { self == .checksum ? "checksum" : "processing" }
    }

    nonisolated private static let setJSON =
        #"{"data":[{"id":"set-1","type":"appScreenshotSets","attributes":{"screenshotDisplayType":"APP_IPHONE_65"}}]}"#

    /// Routes an empty-set replacement of `completeIDs` files. Reservation IDs
    /// follow the file name (`file-N.png` -> `shot-N`).
    nonisolated private static func uploadRoute(
        _ request: URLRequest, failingPut: String?, orderPatch: RecordedBody, completeIDs: Int
    ) -> (Int, String) {
        let path = request.url?.path ?? ""
        switch request.httpMethod ?? "GET" {
        case "GET" where path.hasSuffix("/appScreenshotSets"):
            return (200, setJSON)
        case "GET" where path == "/v1/appScreenshotSets/set-1/appScreenshots":
            // The existing-screenshot read (before deletes) sees an empty set;
            // the processing poll asks for delivery state only.
            let fields = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
                .queryItems?.first { $0.name == "fields[appScreenshots]" }?.value
            guard fields == "assetDeliveryState" else { return (200, #"{"data":[]}"#) }
            let items = (0..<completeIDs).map {
                #"{"id":"shot-\#($0)","type":"appScreenshots","attributes":{"assetDeliveryState":{"state":"COMPLETE"}}}"#
            }.joined(separator: ",")
            return (200, #"{"data":[\#(items)]}"#)
        case "POST":
            let body = String(decoding: bodyData(request), as: UTF8.self)
            let index = (0..<10).first { body.contains("file-\($0).png") } ?? -1
            return (
                201,
                #"{"data":{"id":"shot-\#(index)","type":"appScreenshots","attributes":{"uploadOperations":[{"method":"PUT","url":"https://upload.example.test/shot-\#(index)","offset":0,"length":7,"requestHeaders":[]}]}}}"#
            )
        case "PUT":
            return request.url?.lastPathComponent == failingPut ? (403, "rejected") : (200, "")
        case "PATCH" where path.hasPrefix("/v1/appScreenshots/"):
            return (204, "")
        case "PATCH":
            orderPatch.record(bodyData(request))
            return (204, "")
        case "DELETE":
            return (204, "")
        default:
            return (500, "")
        }
    }

    nonisolated private static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "shipnotes-opt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeClient() -> AppStoreConnectClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OptimizationURLProtocol.self]
        let credentials = AppStoreConnectCredentials(
            name: "Fixture", issuerId: "issuer-fixture", keyId: "KEYFIXTURE",
            privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation)
        return .init(credentials: credentials, session: URLSession(configuration: configuration))
    }
}

/// Two real local files per locale (en-US and ja share content), plus an
/// AppState wired to a mock service.
@MainActor
private struct PreviewFixture {
    let root: URL
    let enFiles: [URL]
    let jaFiles: [URL]

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "shipnotes-skip-\(UUID().uuidString)")
        var en: [URL] = []
        var ja: [URL] = []
        for locale in ["en-US", "ja"] {
            let folder = root.appending(path: locale)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (index, name) in ["a.png", "b.png"].enumerated() {
                let url = folder.appending(path: name)
                try Data("screenshot-\(index)-content".utf8).write(to: url)
                if locale == "en-US" { en.append(url) } else { ja.append(url) }
            }
        }
        enFiles = en
        jaFiles = ja
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// A complete remote set whose checksums and sizes match `files`, in order,
    /// unless `checksums` overrides them.
    func remoteSet(localizationId: String, files: [URL], checksums: [String]? = nil) -> RemoteScreenshotSet {
        let screenshots = files.enumerated().map { index, url in
            let data = (try? Data(contentsOf: url)) ?? Data()
            return RemoteScreenshot(
                id: "\(localizationId)-shot-\(index)", fileName: url.lastPathComponent, fileSize: data.count,
                imageURL: nil, width: nil, height: nil,
                sourceFileChecksum: checksums?[index] ?? AppStoreConnectClient.md5Hex(data),
                isDeliveryComplete: true)
        }
        return RemoteScreenshotSet(
            id: "\(localizationId)-set", localizationId: localizationId,
            displayType: ScreenshotDeviceSlot.iPhone65.appStoreConnectDisplayType, slot: .iPhone65,
            screenshots: screenshots)
    }

    func state(service: MockASCService) -> AppState {
        let state = AppState(
            aiKeychainStore: InMemoryAIKeychainStore(), appStoreService: service, defaults: makeTestDefaults())
        state.apps = [AppRecord(id: "app-1", name: "Demo", bundleId: "x", platform: "iOS", iconSystemName: "app")]
        state.versionsByApp["app-1"] = [
            ReleaseVersion(
                id: "v-1", appId: "app-1", versionString: "1.0", platform: "iOS", appStoreState: .prepareForSubmission)
        ]
        state.selectedAppId = "app-1"
        state.selectedVersionId = "v-1"
        state.screenshotIPadSupportOverrides["app-1"] = .ignored
        state.localeNotes = [
            LocaleNote(
                locale: "en-US", remoteLocalizationId: "loc-en", localText: "Notes", remoteText: "Notes",
                status: .noChange, diffSummary: nil),
            LocaleNote(
                locale: "ja", remoteLocalizationId: "loc-ja", localText: "Notes", remoteText: "Notes",
                status: .noChange, diffSummary: nil),
        ]
        let assets = (enFiles.map { ("en-US", $0) } + jaFiles.map { ("ja", $0) }).map { locale, url in
            ScreenshotAsset(
                url: url, relativePath: "\(locale)/\(url.lastPathComponent)",
                size: ScreenshotPixelSize(width: 1242, height: 2688), locale: locale, deviceSlot: .iPhone65,
                status: .ready, contentHash: nil)
        }
        state.screenshotScan = ScreenshotScan(
            inputRoot: root, root: root, sourceKind: .directFolder, assets: assets, skippedCount: 0)
        return state
    }
}

private final class RecordedBody: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String]?
    var ids: [String]? { lock.withLock { recorded } }
    func record(_ data: Data) {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let ids = (object?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        lock.withLock { recorded = ids }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var indices: [Int] = []
    private var totalValues: [Int] = []
    var values: [Int] { lock.withLock { indices } }
    var totals: [Int] { lock.withLock { totalValues } }
    func record(_ index: Int, _ total: Int) {
        lock.withLock {
            indices.append(index)
            totalValues.append(total)
        }
    }
}

private final class OptimizationURLProtocol: URLProtocol, @unchecked Sendable {
    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: @Sendable (URLRequest) -> (Int, String) = { _ in (500, "") }
        private var received: [URLRequest] = []
        private var delays: [String: TimeInterval] = [:]
        var requests: [URLRequest] { lock.withLock { received } }
        func reset(_ handler: @escaping @Sendable (URLRequest) -> (Int, String)) {
            lock.withLock {
                self.handler = handler
                received = []
                delays = [:]
            }
        }
        /// Delays the response without blocking the loading thread, so other
        /// requests still complete meanwhile.
        func delay(_ seconds: TimeInterval, forPath path: String) {
            lock.withLock { delays[path] = seconds }
        }
        func delay(for request: URLRequest) -> TimeInterval {
            lock.withLock { delays[request.url?.path ?? ""] ?? 0 }
        }
        func respond(to request: URLRequest) -> (Int, String) {
            let callback = lock.withLock {
                received.append(request)
                return handler
            }
            return callback(request)
        }
    }
    static let store = Store()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, body) = Self.store.respond(to: request)
        let delay = Self.store.delay(for: request)
        guard delay > 0 else { return finish(status: status, body: body) }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.finish(status: status, body: body) }
    }
    private func finish(status: Int, body: String) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
