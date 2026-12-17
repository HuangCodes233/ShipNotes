import Foundation
import ImageIO
import UniformTypeIdentifiers

private struct ScreenshotVisionAssetPayload {
    let asset: ScreenshotAsset
    /// Anonymous ID sent to the provider instead of `asset.id`, which is the
    /// absolute file path (user name and folder layout).
    let promptID: String
    let mediaType: String
    let base64: String
}

private struct ScreenshotVisionAssignmentsResponse: Decodable {
    struct Assignment: Decodable {
        let assetID: String
        let locale: String
        let confidence: Double?
        let reason: String?

        enum CodingKeys: String, CodingKey {
            case assetID = "asset_id"
            case locale
            case confidence
            case reason
        }
    }

    let assignments: [Assignment]
}

/// What one classification batch produced, and how a run's outcomes merge.
enum ScreenshotVisionBatchOutcome: Sendable {
    case classified([ScreenshotLocaleAssignment])
    case failed(any Error)
    /// Not sent because another batch had already failed, or the run was
    /// cancelled.
    case skipped

    /// Concatenates the assignments in batch order, or throws.
    ///
    /// - Any failure: the first failed batch in input order is thrown, even
    ///   when an earlier batch was skipped. Batches start in order but run
    ///   concurrently, so a later batch can fail before an earlier one has
    ///   begun its work and the earlier one then skips; that skip is a
    ///   consequence of the failure, not a cancellation.
    /// - No failure but a skip, or fewer outcomes than batches (a cancelled
    ///   `mapConcurrently` returns only a prefix): `CancellationError`, never
    ///   the partial result as if it were complete.
    static func merge(
        _ outcomes: [ScreenshotVisionBatchOutcome], batchCount: Int
    ) throws -> [ScreenshotLocaleAssignment] {
        for outcome in outcomes {
            if case .failed(let error) = outcome { throw error }
        }
        guard outcomes.count == batchCount else { throw CancellationError() }
        var assignments: [ScreenshotLocaleAssignment] = []
        for outcome in outcomes {
            guard case .classified(let batch) = outcome else { throw CancellationError() }
            assignments += batch
        }
        return assignments
    }
}

private enum ScreenshotVisionPayloadBuilder {
    /// Images per request. Larger requests get slow and expensive; every
    /// candidate is still sent, in consecutive batches.
    static let batchSize = 12

    /// Batches sent at once. Two overlaps one request's network and model
    /// time with the next batch's thumbnail encoding and upload without
    /// bursting a provider's rate limit.
    static let maxConcurrentBatches = 2

    /// Classifies every asset in batches of `batchSize`, at most
    /// `maxConcurrentBatches` in flight, and maps the anonymous prompt IDs in
    /// the answers back to asset IDs. Results keep input (batch) order.
    ///
    /// Errors: once any batch has failed, batches whose work has not begun
    /// are skipped instead of sent, so a failure costs at most the one batch
    /// already in flight beside it (serially, later batches were never
    /// sent). See `ScreenshotVisionBatchOutcome.merge` for which error is
    /// thrown and how cancellation is reported.
    static func classifyInBatches(
        _ assets: [ScreenshotAsset],
        classify: @escaping @Sendable ([ScreenshotVisionAssetPayload]) async throws -> [ScreenshotLocaleAssignment]
    ) async throws -> [ScreenshotLocaleAssignment] {
        let batchStarts = Array(stride(from: 0, to: assets.count, by: batchSize))
        let failed = BatchFailureFlag()
        // Payload encoding runs inside each operation, i.e. in unstructured
        // tasks off the main actor, never on the caller's actor.
        let outcomes = await mapConcurrently(batchStarts, maxConcurrent: maxConcurrentBatches) {
            batchStart -> ScreenshotVisionBatchOutcome in
            if failed.isSet || Task.isCancelled { return .skipped }
            do {
                let batch = assets[batchStart..<min(batchStart + batchSize, assets.count)]
                let payloads = try payloads(from: batch, firstIndex: batchStart)
                let assetIDsByPromptID = Dictionary(
                    uniqueKeysWithValues: payloads.map { ($0.promptID, $0.asset.id) })
                // Ignore IDs the model invented or echoed from another batch.
                let assignments = try await classify(payloads).compactMap { answer in
                    assetIDsByPromptID[answer.assetID].map {
                        ScreenshotLocaleAssignment(
                            assetID: $0,
                            locale: answer.locale,
                            confidence: answer.confidence,
                            reason: answer.reason
                        )
                    }
                }
                return .classified(assignments)
            } catch {
                failed.set()
                return .failed(error)
            }
        }
        try Task.checkCancellation()
        return try ScreenshotVisionBatchOutcome.merge(outcomes, batchCount: batchStarts.count)
    }

    private final class BatchFailureFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    static func payloads(
        from assets: ArraySlice<ScreenshotAsset>, firstIndex: Int
    ) throws -> [ScreenshotVisionAssetPayload] {
        try assets.enumerated().map { offset, asset in
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let source = CGImageSourceCreateWithURL(asset.url as CFURL, nil),
                let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else {
                throw AIServiceError.invalidResponse("Cannot read image: \(asset.url.lastPathComponent)")
            }
            let destData = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(destData, UTType.jpeg.identifier as CFString, 1, nil)
            else {
                throw AIServiceError.invalidResponse("Cannot encode image")
            }
            CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw AIServiceError.invalidResponse("Cannot finalize image")
            }

            return ScreenshotVisionAssetPayload(
                asset: asset,
                promptID: "screenshot-\(firstIndex + offset + 1)",
                mediaType: "image/jpeg",
                base64: destData.base64EncodedString()
            )
        }
    }
}

private enum ScreenshotVisionPrompt {
    static func systemPrompt(knownLocales: [String], appName: String?) -> String {
        """
        You classify App Store screenshots by the language visible in the image.
        Return compact JSON only. Do not include markdown.
        Use only one of these App Store locale codes: \(knownLocales.joined(separator: ", ")).
        First inspect visible UI text in the screenshot and choose the locale that matches that written language.
        Do not require locale codes in folder names or filenames; many users put screenshots in generic folders like upload/iphone-6.5.
        Use folder hints, filenames, and app context only when visible text is missing or ambiguous.
        When several regional locales use the same visible language and the screenshot has no region-specific wording, prefer these shared defaults when available: en-US for English, es-ES for Spanish, fr-FR for French, pt-BR for Portuguese.
        Root-level screenshots are often shared language assets, not region-specific assets.
        App name: \(appName ?? "Unknown")
        JSON schema: {"assignments":[{"asset_id":"...","locale":"en-US","confidence":0.0,"reason":"short"}]}
        """
    }

    static func assetText(_ payload: ScreenshotVisionAssetPayload, index: Int) -> String {
        """
        Asset \(index):
        asset_id: \(payload.promptID)
        relative_path: \(payload.asset.relativePath)
        size: \(payload.asset.size.displayName)
        """
    }
}

struct OpenAIScreenshotVisionAIService: ScreenshotVisionAIService {
    let keychainStore: any AIKeychainStoring
    let urlSession: URLSession
    let baseURL: URL
    let model: String
    let apiFormat: OpenAIAPIFormat
    private let transport: AIHTTPTransport

    init(
        keychainStore: any AIKeychainStoring = AIKeychainStore(),
        urlSession: URLSession = AIRequestPolicy.ephemeralSession,
        baseURL: URL = AIProvider.openai.defaultBaseURL,
        model: String = AIProvider.openai.defaultModel(for: .vision),
        apiFormat: OpenAIAPIFormat = .chatCompletions,
        cachedKey: String? = nil
    ) {
        self.keychainStore = keychainStore
        self.urlSession = urlSession
        self.baseURL = baseURL
        self.model = model.isEmpty ? AIProvider.openai.defaultModel(for: .vision) : model
        self.apiFormat = apiFormat
        self.transport = AIHTTPTransport(
            session: urlSession, keychainStore: keychainStore, cachedKey: cachedKey)
    }

    var isConfigured: Bool {
        transport.isConfigured(provider: .openai, role: .vision)
    }

    func testConnection() async throws {
        let body: [String: Any] = [
            "model": model,
            // Responses budgets include reasoning tokens. A tiny cap can
            // reject a working reasoning model before it emits the short reply.
            "max_tokens": apiFormat == .responses ? 4096 : 256,
            "messages": [["role": "user", "content": "Reply with exactly OK."]],
        ]
        let response = try await post(body: body)
        _ = try OpenAIAPIAdapter.text(from: response, format: apiFormat)
    }

    func classifyScreenshotLocales(
        assets: [ScreenshotAsset],
        knownLocales: [String],
        appName: String?
    ) async throws -> [ScreenshotLocaleAssignment] {
        try await ScreenshotVisionPayloadBuilder.classifyInBatches(assets) { payloads in
            try await classifyBatch(payloads, knownLocales: knownLocales, appName: appName)
        }
    }

    private func classifyBatch(
        _ payloads: [ScreenshotVisionAssetPayload],
        knownLocales: [String],
        appName: String?
    ) async throws -> [ScreenshotLocaleAssignment] {
        var content: [[String: Any]] = [
            ["type": "text", "text": ScreenshotVisionPrompt.systemPrompt(knownLocales: knownLocales, appName: appName)]
        ]
        for (index, payload) in payloads.enumerated() {
            content.append(["type": "text", "text": ScreenshotVisionPrompt.assetText(payload, index: index + 1)])
            content.append([
                "type": "image_url",
                "image_url": [
                    "url": "data:\(payload.mediaType);base64,\(payload.base64)",
                    "detail": "low",
                ],
            ])
        }

        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            // Explicit cap so a truncated batch is detectable through
            // `finish_reason: "length"` instead of surfacing as a JSON parse
            // error. 12 compact assignments fit comfortably.
            "max_tokens": 4096,
            "response_format": ["type": "json_object"],
            "messages": [
                ["role": "user", "content": content]
            ],
        ]
        let json = try await post(body: body)
        let contentText = try OpenAIAPIAdapter.text(from: json, format: apiFormat)
        return try Self.parseAssignments(contentText)
    }

    private func post(body: [String: Any]) async throws -> [String: Any] {
        try await transport.postJSON(
            url: AIEndpointResolver.openAI(from: baseURL, format: apiFormat),
            body: OpenAIAPIAdapter.requestBody(fromChatBody: body, format: apiFormat),
            provider: .openai,
            role: .vision,
            headers: { ["Authorization": "Bearer \($0)"] })
    }

}

struct AnthropicScreenshotVisionAIService: ScreenshotVisionAIService {
    let keychainStore: any AIKeychainStoring
    let urlSession: URLSession
    let baseURL: URL
    let model: String
    private let transport: AIHTTPTransport

    init(
        keychainStore: any AIKeychainStoring = AIKeychainStore(),
        urlSession: URLSession = AIRequestPolicy.ephemeralSession,
        baseURL: URL = AIProvider.anthropic.defaultBaseURL,
        model: String = AIProvider.anthropic.defaultModel(for: .vision),
        cachedKey: String? = nil
    ) {
        self.keychainStore = keychainStore
        self.urlSession = urlSession
        self.baseURL = baseURL
        self.model = model.isEmpty ? AIProvider.anthropic.defaultModel(for: .vision) : model
        self.transport = AIHTTPTransport(
            session: urlSession, keychainStore: keychainStore, cachedKey: cachedKey)
    }

    var isConfigured: Bool {
        transport.isConfigured(provider: .anthropic, role: .vision)
    }

    func testConnection() async throws {
        let response = try await post(body: [
            "model": model,
            "max_tokens": 256,
            "messages": [["role": "user", "content": "Reply with exactly OK."]],
        ])
        let text = try Self.extractContent(response)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIServiceError.invalidResponse("Vision response has no text content")
        }
    }

    func classifyScreenshotLocales(
        assets: [ScreenshotAsset],
        knownLocales: [String],
        appName: String?
    ) async throws -> [ScreenshotLocaleAssignment] {
        try await ScreenshotVisionPayloadBuilder.classifyInBatches(assets) { payloads in
            try await classifyBatch(payloads, knownLocales: knownLocales, appName: appName)
        }
    }

    private func classifyBatch(
        _ payloads: [ScreenshotVisionAssetPayload],
        knownLocales: [String],
        appName: String?
    ) async throws -> [ScreenshotLocaleAssignment] {
        var content: [[String: Any]] = []
        for (index, payload) in payloads.enumerated() {
            content.append(["type": "text", "text": ScreenshotVisionPrompt.assetText(payload, index: index + 1)])
            content.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": payload.mediaType,
                    "data": payload.base64,
                ],
            ])
        }

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 4096,
            "temperature": 0,
            // No cache_control: this system prompt is a few hundred tokens,
            // below every model's minimum cacheable prefix, so a marker would
            // never take effect.
            "system": [
                [
                    "type": "text",
                    "text": ScreenshotVisionPrompt.systemPrompt(knownLocales: knownLocales, appName: appName),
                ]
            ],
            "messages": [
                ["role": "user", "content": content]
            ],
        ]
        let json = try await post(body: body)
        let contentText = try Self.extractContent(json)
        return try Self.parseAssignments(contentText)
    }

    private func post(body: [String: Any]) async throws -> [String: Any] {
        try await transport.postJSON(
            url: AIEndpointResolver.anthropicMessages(from: baseURL),
            body: body,
            provider: .anthropic,
            role: .vision,
            headers: { apiKey in
                [
                    "x-api-key": apiKey,
                    "anthropic-version": "2023-06-01",
                ]
            })
    }

    private static func extractContent(_ json: [String: Any]) throws -> String {
        guard let blocks = json["content"] as? [[String: Any]],
            let text = blocks.first(where: { $0["type"] as? String == "text" })?["text"] as? String
        else {
            throw AIServiceError.invalidResponse("Vision response has no text content")
        }
        return text
    }
}

private extension ScreenshotVisionAIService {
    static func parseAssignments(_ content: String) throws -> [ScreenshotLocaleAssignment] {
        let data = try Self.jsonData(from: content)
        // Wrap decoding failures in AIServiceError.invalidResponse so users
        // see a readable message instead of a raw DecodingError description.
        let decoded: ScreenshotVisionAssignmentsResponse
        do {
            decoded = try JSONDecoder().decode(ScreenshotVisionAssignmentsResponse.self, from: data)
        } catch {
            throw AIServiceError.invalidResponse("Vision response could not be parsed: \(error.localizedDescription)")
        }
        return decoded.assignments.map {
            ScreenshotLocaleAssignment(
                assetID: $0.assetID,
                locale: $0.locale,
                confidence: $0.confidence,
                reason: $0.reason
            )
        }
    }

    static func jsonData(from content: String) throws -> Data {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
            let end = trimmed.lastIndex(of: "}"),
            start <= end
        else {
            throw AIServiceError.invalidResponse("Vision response did not contain JSON")
        }
        let json = String(trimmed[start...end])
        guard let data = json.data(using: .utf8) else {
            throw AIServiceError.invalidResponse("Vision response is not UTF-8")
        }
        return data
    }
}
