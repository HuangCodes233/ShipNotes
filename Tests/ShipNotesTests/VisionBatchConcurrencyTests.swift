import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ShipNotes

/// Screenshot classification sends its batches of 12 with at most two
/// requests in flight; mapping, ordering, and failure handling must match
/// the old one-batch-at-a-time loop.
@Suite("Vision batch concurrency")
struct VisionBatchConcurrencyTests {
    @Test func batchesOverlapAtMostTwoAndResultsKeepBatchOrder() async throws {
        let assets = try ConcurrencyImageFixture(count: 30)
        defer { assets.remove() }
        let server = BatchServer { request, _ in
            // Later batches echo an ID from batch 1 and invent one; both
            // must be ignored.
            let extra = request.promptIDs.contains("screenshot-1") ? [] : ["screenshot-1", "screenshot-9999"]
            return BatchServer.answer(ids: request.promptIDs + extra)
        }
        defer { server.close() }
        let service = server.service()

        let assignments = try await service.classifyScreenshotLocales(
            assets: assets.assets, knownLocales: ["en-US"], appName: nil)

        #expect(server.imageCounts.sorted() == [6, 12, 12])
        #expect(server.maxInFlight == 2)
        // Batch order, then answer order within a batch; the echoed
        // `screenshot-1` in later batches does not map onto batch 1's asset.
        #expect(assignments.map(\.assetID) == assets.assets.map(\.id))
    }

    @Test func failureThrowsTheFirstErrorAndStopsUnstartedBatches() async throws {
        let assets = try ConcurrencyImageFixture(count: 40)
        defer { assets.remove() }
        let server = BatchServer { request, _ in
            if request.promptIDs.contains("screenshot-1") { return nil }  // first batch fails
            return BatchServer.answer(ids: request.promptIDs)
        }
        defer { server.close() }
        let service = server.service()

        await #expect(throws: (any Error).self) {
            _ = try await service.classifyScreenshotLocales(
                assets: assets.assets, knownLocales: ["en-US"], appName: nil)
        }
        // Batch 1 failed; batch 2 was already in flight beside it; batches 3
        // and 4 start only after batch 1 is reaped and are skipped.
        #expect(server.imageCounts.count == 2)
    }

    @Test func cancellationThrowsInsteadOfReturningAPrefix() async throws {
        let assets = try ConcurrencyImageFixture(count: 30)
        defer { assets.remove() }
        let server = BatchServer(delay: 0.5) { request, _ in BatchServer.answer(ids: request.promptIDs) }
        defer { server.close() }
        let service = server.service()
        let fixtureAssets = assets.assets

        let task = Task {
            try await service.classifyScreenshotLocales(assets: fixtureAssets, knownLocales: ["en-US"], appName: nil)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
    }
}

/// Outcome merging, driven directly so the orderings concurrency can
/// produce are tested deterministically.
@Suite("Vision batch outcome merge")
struct VisionBatchOutcomeMergeTests {
    private struct BatchError: Error, Equatable { let batch: Int }

    private static func assignment(_ id: String) -> ScreenshotLocaleAssignment {
        ScreenshotLocaleAssignment(assetID: id, locale: "ja", confidence: 0.9, reason: nil)
    }

    @Test func earlierSkippedBatchStillReportsTheLaterRealFailure() {
        // Batch 2 failed before batch 1 began its work, so batch 1 skipped.
        let outcomes: [ScreenshotVisionBatchOutcome] = [
            .skipped, .failed(BatchError(batch: 2)), .skipped,
        ]
        #expect(throws: BatchError(batch: 2)) {
            try ScreenshotVisionBatchOutcome.merge(outcomes, batchCount: 3)
        }
    }

    @Test func firstFailureInInputOrderWins() {
        let outcomes: [ScreenshotVisionBatchOutcome] = [
            .classified([Self.assignment("a")]), .failed(BatchError(batch: 2)), .failed(BatchError(batch: 3)),
        ]
        #expect(throws: BatchError(batch: 2)) {
            try ScreenshotVisionBatchOutcome.merge(outcomes, batchCount: 3)
        }
    }

    @Test func skipsWithoutAFailureAndShortResultsAreCancellation() {
        #expect(throws: CancellationError.self) {
            try ScreenshotVisionBatchOutcome.merge([.classified([]), .skipped], batchCount: 2)
        }
        #expect(throws: CancellationError.self) {
            try ScreenshotVisionBatchOutcome.merge([.classified([Self.assignment("a")])], batchCount: 2)
        }
    }

    @Test func successConcatenatesInBatchOrder() throws {
        let merged = try ScreenshotVisionBatchOutcome.merge(
            [.classified([Self.assignment("a"), Self.assignment("b")]), .classified([Self.assignment("c")])],
            batchCount: 2)
        #expect(merged.map(\.assetID) == ["a", "b", "c"])
    }
}

private struct ConcurrencyImageFixture {
    let folder: URL
    let assets: [ScreenshotAsset]

    init(count: Int) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vision-batches-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let context = try #require(
            CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let imageFolder = folder
        assets = try (1...count).map { index in
            let url = imageFolder.appendingPathComponent("shot-\(index).png")
            try (data as Data).write(to: url)
            return ScreenshotAsset(
                url: url, relativePath: "upload/shot-\(index).png", size: .init(width: 16, height: 16),
                locale: nil, deviceSlot: .iPhone65, status: .ready, contentHash: "fixture-\(index)")
        }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// Answers chat-completions vision requests after `delay`, asynchronously,
/// so overlapping requests are really in flight together. A handler result
/// of `nil` answers with HTTP 500.
private final class BatchServer: @unchecked Sendable {
    struct Request {
        let promptIDs: [String]
        let imageCount: Int
    }

    typealias Handler = @Sendable (Request, Int) -> Data?

    private let lock = NSLock()
    private var inFlight = 0
    private var peak = 0
    private var counts: [Int] = []
    let host = "vision-batches-\(UUID().uuidString.lowercased()).invalid"
    let delay: TimeInterval
    let handler: Handler
    let session: URLSession

    var maxInFlight: Int { lock.withLock { peak } }
    var imageCounts: [Int] { lock.withLock { counts } }

    init(delay: TimeInterval = 0.15, handler: @escaping Handler) {
        self.delay = delay
        self.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BatchServerURLProtocol.self]
        session = URLSession(configuration: configuration)
        BatchServerURLProtocol.register(self, host: host)
    }

    func service() -> OpenAIScreenshotVisionAIService {
        OpenAIScreenshotVisionAIService(
            urlSession: session, baseURL: URL(string: "https://\(host)/v1")!, model: "fixture-model",
            cachedKey: "fixture-key")
    }

    func close() {
        session.invalidateAndCancel()
        BatchServerURLProtocol.unregister(host: host)
    }

    static func answer(ids: [String]) -> Data {
        let assignments = ids.map { ["asset_id": $0, "locale": "en-US", "confidence": 0.9] as [String: Any] }
        let content = String(
            decoding: try! JSONSerialization.data(withJSONObject: ["assignments": assignments]), as: UTF8.self)
        return try! JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": "stop", "message": ["content": content]]]
        ])
    }

    /// Records the request and returns the response body plus its delay.
    fileprivate func begin(_ body: Data) -> (Data?, TimeInterval) {
        let text = String(decoding: body, as: UTF8.self)
        let ids = text.components(separatedBy: "asset_id: ").dropFirst().compactMap {
            $0.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-") }).first.map(String.init)
        }
        let request = Request(promptIDs: ids, imageCount: text.components(separatedBy: "base64,").count - 1)
        let batchIndex = lock.withLock {
            inFlight += 1
            peak = max(peak, inFlight)
            counts.append(request.imageCount)
            return counts.count - 1
        }
        return (handler(request, batchIndex), delay)
    }

    fileprivate func end() {
        lock.withLock { inFlight -= 1 }
    }
}

private final class BatchServerURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: BatchServer] = [:]

    static func register(_ server: BatchServer, host: String) { lock.withLock { servers[host] = server } }
    static func unregister(host: String) { _ = lock.withLock { servers.removeValue(forKey: host) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host, let server = Self.lock.withLock({ Self.servers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (body, delay) = server.begin(Self.body(of: request))
        let url = request.url!
        let protocolInstance = self
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            server.end()
            let status = body == nil ? 500 : 200
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            let client = protocolInstance.client
            client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(protocolInstance, didLoad: body ?? Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(protocolInstance)
        }
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
