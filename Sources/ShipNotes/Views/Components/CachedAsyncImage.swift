import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

/// Drop-in replacement for `AsyncImage(url:content:)` backed by
/// `RemoteImageCache`, so app icons and App Store Connect thumbnails are not
/// downloaded and decoded again every time a row scrolls back into view or a
/// sheet reopens. The content closure receives the same `AsyncImagePhase`
/// values `AsyncImage` would: `.empty` for a nil URL or while loading,
/// `.success` with the image, `.failure` when the load fails.
///
/// `maxPixelSize` downsamples the decoded image so its longer side is at
/// most that many pixels (nil keeps full size). Pass it when the source is
/// much larger than the view will ever draw.
struct CachedAsyncImage<Content: View>: View {
    let url: URL?
    let maxPixelSize: Int?
    private let cache: RemoteImageCache
    private let content: (AsyncImagePhase) -> Content

    /// The outcome for `loadedRequest`. A different request never shows a
    /// stale image: `displayedPhase` falls back to the cache or `.empty`.
    @State private var loadedRequest: RemoteImageRequest?
    @State private var loadedPhase: AsyncImagePhase = .empty

    /// `cache` is injectable for tests; production uses the shared cache.
    init(
        url: URL?,
        maxPixelSize: Int? = nil,
        cache: RemoteImageCache = .shared,
        @ViewBuilder content: @escaping (AsyncImagePhase) -> Content
    ) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.cache = cache
        self.content = content
    }

    private var request: RemoteImageRequest? {
        url.map { RemoteImageRequest(url: $0, maxPixelSize: maxPixelSize) }
    }

    var body: some View {
        ZStack {
            // The load is owned by an always-present carrier, not by the
            // caller's content: content that renders nothing for `.empty`
            // (AppIconView) is not in the hierarchy, so a `.task` attached to
            // it never runs and the phase would never leave `.empty`. A
            // zero-size clear view adds no size to the ZStack (which reports
            // the size of its largest child, the content), draws nothing,
            // takes no clicks and is hidden from accessibility.
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: request) {
                    guard let request else { return }
                    if loadedRequest == request, case .success = loadedPhase { return }
                    if let cached = cache.cachedImage(for: request) {
                        // Keep the Image in state so later body evaluations reuse
                        // it instead of wrapping the CGImage again.
                        loadedRequest = request
                        loadedPhase = .success(Self.makeImage(cached))
                        return
                    }
                    // Like AsyncImage, a reload (for example after an earlier
                    // failure) shows the loading phase, not the old outcome.
                    if loadedRequest == request { loadedRequest = nil }
                    let image = await cache.image(for: request)
                    // A cancelled load (view gone, URL changed) must not show
                    // as a failure; the next appearance simply loads again.
                    guard !Task.isCancelled else { return }
                    loadedRequest = request
                    loadedPhase = image.map { .success(Self.makeImage($0)) } ?? .failure(RemoteImageLoadError())
                }
            content(displayedPhase)
        }
    }

    private var displayedPhase: AsyncImagePhase {
        guard let request else { return .empty }
        if loadedRequest == request { return loadedPhase }
        // Nothing in state for this request yet: a synchronous cache hit
        // still shows on the first frame, without a loading flash.
        if let cached = cache.cachedImage(for: request) {
            return .success(Self.makeImage(cached))
        }
        return .empty
    }

    private static func makeImage(_ cgImage: CGImage) -> Image {
        // Same geometry as AsyncImage at its default scale of 1: one point
        // per pixel. Every call site makes the image resizable anyway.
        Image(nsImage: NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)))
    }
}

struct RemoteImageLoadError: Error {}

/// One cacheable decode: the same URL at a different `maxPixelSize` is a
/// different image, cached and de-duplicated separately.
struct RemoteImageRequest: Hashable, Sendable {
    let url: URL
    let maxPixelSize: Int?

    fileprivate var cacheKey: NSString {
        "\(maxPixelSize.map(String.init) ?? "full")|\(url.absoluteString)" as NSString
    }
}

/// In-memory cache of decoded remote images (public CDN artwork and App
/// Store Connect thumbnail URLs), with in-flight de-duplication.
///
/// - Stores `CGImage` (immutable, safe to hand across threads) rather than
///   `NSImage`; views wrap it on the main actor.
/// - Concurrent requests for one URL and size share a single download.
/// - Download and decode run in a detached task, off the main actor.
/// - A waiter that is cancelled returns `nil` immediately; the shared
///   download is cancelled only when its last waiter leaves, and a failed or
///   cancelled download is never cached, so it cannot poison later requests.
final class RemoteImageCache: @unchecked Sendable {
    static let shared = RemoteImageCache()

    /// Memory bound on decoded pixels, costed at bytesPerRow × height. 64 MB
    /// holds about a thousand 128 px sidebar icons (64 KB each), or about a
    /// hundred 240 × 519 screenshot preview thumbnails (about 500 KB each)
    /// alongside the icons: more than one screen of either, without letting
    /// a large account pin hundreds of megabytes.
    static let defaultTotalCostLimit = 64 * 1024 * 1024

    /// A plain HTTP session with the shared URL cache, so CDN cache headers
    /// still apply across launches. Deliberately not the App Store Connect
    /// or AI sessions: these URLs are public and must never carry an
    /// Authorization header or credentials.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = .shared
        configuration.requestCachePolicy = .useProtocolCachePolicy
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    /// Mutable state is only touched under `lock`.
    private final class Load: @unchecked Sendable {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
    }

    private let cache = NSCache<NSString, CGImage>()
    private let lock = NSLock()
    private var loads: [RemoteImageRequest: Load] = [:]
    private let fetch: @Sendable (URL) async -> Data?

    /// `fetch` returns the encoded bytes and is injectable for tests;
    /// production downloads with `session`.
    init(
        countLimit: Int = 300,
        totalCostLimit: Int = RemoteImageCache.defaultTotalCostLimit,
        fetch: (@Sendable (URL) async -> Data?)? = nil
    ) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
        self.fetch = fetch ?? { url in await Self.download(url, session: Self.session) }
    }

    func cachedImage(for request: RemoteImageRequest) -> CGImage? {
        cache.object(forKey: request.cacheKey)
    }

    /// The decoded-pixel budget the underlying cache was configured with (tests).
    var totalCostLimit: Int { cache.totalCostLimit }

    /// Cost charged against `totalCostLimit` when an image is stored.
    static func cost(of image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }

    /// Callers currently waiting on the in-flight load for `request` (tests).
    func waiterCount(for request: RemoteImageRequest) -> Int {
        lock.withLock { loads[request]?.waiters.count ?? 0 }
    }

    /// Returns the decoded image, or `nil` when the load fails or the
    /// calling task is cancelled.
    func image(for request: RemoteImageRequest) async -> CGImage? {
        if let cached = cachedImage(for: request) { return cached }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                register(waiterID, continuation, for: request)
            }
        } onCancel: {
            leave(waiterID, request: request)
        }
    }

    private func register(
        _ waiterID: UUID, _ continuation: CheckedContinuation<CGImage?, Never>, for request: RemoteImageRequest
    ) {
        lock.lock()
        if let cached = cachedImage(for: request) {
            lock.unlock()
            continuation.resume(returning: cached)
            return
        }
        // The cancellation handler may already have run (and found no
        // waiter to remove); checking under the same lock closes that gap.
        if Task.isCancelled {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        if let load = loads[request] {
            load.waiters[waiterID] = continuation
            lock.unlock()
            return
        }
        let load = Load()
        load.waiters[waiterID] = continuation
        loads[request] = load
        let fetch = fetch
        load.task = Task.detached(priority: .utility) {
            let data = await fetch(request.url)
            let image = data.flatMap { Self.decode($0, maxPixelSize: request.maxPixelSize) }
            self.finish(load, request: request, image: Task.isCancelled ? nil : image)
        }
        lock.unlock()
    }

    private func leave(_ waiterID: UUID, request: RemoteImageRequest) {
        lock.lock()
        guard let load = loads[request], let continuation = load.waiters.removeValue(forKey: waiterID) else {
            lock.unlock()
            return
        }
        var abandoned: Task<Void, Never>?
        if load.waiters.isEmpty {
            // Nobody is waiting any more: stop the download and forget it so
            // the next request starts fresh instead of joining a dead load.
            loads[request] = nil
            abandoned = load.task
        }
        lock.unlock()
        abandoned?.cancel()
        continuation.resume(returning: nil)
    }

    private func finish(_ load: Load, request: RemoteImageRequest, image: CGImage?) {
        lock.lock()
        // A newer load may have replaced an abandoned one; only the current
        // load owns the map entry.
        if loads[request] === load { loads[request] = nil }
        if let image {
            cache.setObject(image, forKey: request.cacheKey, cost: Self.cost(of: image))
        }
        let waiters = load.waiters
        load.waiters = [:]
        lock.unlock()
        for continuation in waiters.values { continuation.resume(returning: image) }
    }

    private static func download(_ url: URL, session: URLSession) async -> Data? {
        guard let (data, response) = try? await session.data(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return data
    }

    /// Decodes fully here (`ShouldCacheImmediately`) so the first draw on the
    /// main thread does not pay for decompression. With `maxPixelSize`, the
    /// image is downsampled by ImageIO (never upscaled), as
    /// `ScreenshotThumbnailCache` does for local files.
    static func decode(_ data: Data, maxPixelSize: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        guard let maxPixelSize else {
            let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
