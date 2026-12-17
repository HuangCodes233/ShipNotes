import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import ShipNotes

@Suite("Remote image cache")
@MainActor
struct RemoteImageCacheTests {
    private let url = RemoteImageRequest(url: URL(string: "https://cdn.example.test/icon.png")!, maxPixelSize: nil)

    @Test func concurrentRequestsShareOneDownloadAndLaterOnesHitTheCache() async throws {
        let fetcher = GatedFetcher()
        let cache = RemoteImageCache(fetch: fetcher.fetch)
        let url = url
        let first = Task { await cache.image(for: url) }
        let second = Task { await cache.image(for: url) }
        #expect(await waitUntil { fetcher.started == 1 && cache.waiterCount(for: url) == 2 })
        fetcher.release(with: try Self.pngData())
        #expect(await first.value != nil)
        #expect(await second.value != nil)
        #expect(await cache.image(for: url) != nil)
        #expect(cache.cachedImage(for: url) != nil)
        #expect(fetcher.started == 1)
    }

    @Test func cancellingOneWaiterLeavesTheSharedDownloadForTheOther() async throws {
        let fetcher = GatedFetcher()
        let cache = RemoteImageCache(fetch: fetcher.fetch)
        let url = url
        let cancelled = Task { await cache.image(for: url) }
        let kept = Task { await cache.image(for: url) }
        #expect(await waitUntil { fetcher.started == 1 && cache.waiterCount(for: url) == 2 })
        cancelled.cancel()
        #expect(await cancelled.value == nil)
        #expect(!fetcher.sawCancellation)
        fetcher.release(with: try Self.pngData())
        #expect(await kept.value != nil)
        #expect(cache.cachedImage(for: url) != nil)
        #expect(fetcher.started == 1)
    }

    @Test func abandonedDownloadIsCancelledAndDoesNotPoisonTheNextRequest() async throws {
        let fetcher = GatedFetcher()
        let cache = RemoteImageCache(fetch: fetcher.fetch)
        let url = url
        let abandoned = Task { await cache.image(for: url) }
        #expect(await waitUntil { fetcher.started == 1 })
        abandoned.cancel()
        #expect(await abandoned.value == nil)
        #expect(await waitUntil { fetcher.sawCancellation })
        #expect(cache.cachedImage(for: url) == nil)

        let retry = Task { await cache.image(for: url) }
        #expect(await waitUntil { fetcher.started == 2 })
        fetcher.release(with: try Self.pngData())
        #expect(await retry.value != nil)
        #expect(cache.cachedImage(for: url) != nil)
    }

    @Test func failuresAreNotCached() async throws {
        let fetcher = GatedFetcher()
        let cache = RemoteImageCache(fetch: fetcher.fetch)
        let url = url
        let failing = Task { await cache.image(for: url) }
        #expect(await waitUntil { fetcher.started == 1 })
        fetcher.release(with: nil)
        #expect(await failing.value == nil)
        #expect(cache.cachedImage(for: url) == nil)

        let retry = Task { await cache.image(for: url) }
        #expect(await waitUntil { fetcher.started == 2 })
        fetcher.release(with: try Self.pngData())
        #expect(await retry.value != nil)
    }

    @Test func decodesEncodedImageData() throws {
        let data = try Self.pngData()
        let decoded = try #require(RemoteImageCache.decode(data))
        #expect(decoded.width == 8)
        #expect(RemoteImageCache.decode(Data("not an image".utf8)) == nil)
    }

    @Test func maxPixelSizeDownsamplesButNeverUpscales() throws {
        let large = try Self.pngData(side: 512)
        let icon = try #require(RemoteImageCache.decode(large, maxPixelSize: 128))
        #expect(icon.width == 128)
        #expect(icon.height == 128)
        let small = try #require(RemoteImageCache.decode(try Self.pngData(side: 8), maxPixelSize: 128))
        #expect(small.width == 8)
    }

    @Test func differentPixelSizesAreSeparateEntriesAndLoads() async throws {
        let fetcher = GatedFetcher()
        let cache = RemoteImageCache(fetch: fetcher.fetch)
        let full = url
        let icon = RemoteImageRequest(url: full.url, maxPixelSize: 4)
        let fullTask = Task { await cache.image(for: full) }
        let iconTask = Task { await cache.image(for: icon) }
        #expect(
            await waitUntil {
                fetcher.started == 2 && cache.waiterCount(for: full) == 1 && cache.waiterCount(for: icon) == 1
            })
        fetcher.release(with: try Self.pngData())
        #expect(await fullTask.value?.width == 8)
        #expect(await iconTask.value?.width == 4)
        #expect(cache.cachedImage(for: full)?.width == 8)
        #expect(cache.cachedImage(for: icon)?.width == 4)
    }

    @Test func costLimitIsConfiguredAndImagesAreCostedByDecodedBytes() throws {
        // NSCache's limit is advisory and its eviction timing unspecified, so
        // this checks the configuration and the cost charged, not eviction.
        #expect(RemoteImageCache().totalCostLimit == RemoteImageCache.defaultTotalCostLimit)
        #expect(RemoteImageCache.defaultTotalCostLimit == 64 * 1024 * 1024)
        #expect(RemoteImageCache(totalCostLimit: 300, fetch: { _ in nil }).totalCostLimit == 300)

        let image = try #require(RemoteImageCache.decode(try Self.pngData(side: 8)))
        let cost = RemoteImageCache.cost(of: image)
        #expect(cost == image.bytesPerRow * image.height)
        #expect(cost >= 8 * 8 * 4)  // at least the RGBA pixels
    }

    /// Regression: `AppIconView` renders nothing in the `.empty` phase. The
    /// load must not depend on the caller's content, or it never starts and
    /// the phase never leaves `.empty` (no request was ever issued).
    @Test func viewLoadsEvenWhenContentIsEmptyWhileLoading() async throws {
        let fetcher = CountingFetcher(data: try Self.pngData())
        let cache = RemoteImageCache(fetch: fetcher.fetch)
        let recorder = PhaseRecorder()
        let view = ZStack {
            Color.blue
            CachedAsyncImage(url: url.url, maxPixelSize: 128, cache: cache) { phase in
                let _ = recorder.record(phase)
                if let image = phase.image {
                    image
                        .resizable()
                        .scaledToFill()
                }
            }
        }
        .frame(width: 32, height: 32)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 64, height: 64),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: view)
        window.contentView = hostingView
        window.orderFrontRegardless()
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        let loaded = await waitUntil(timeout: 5_000_000_000) {
            hostingView.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            return recorder.sawSuccess
        }
        #expect(fetcher.requested >= 1)
        #expect(loaded)
        #expect(recorder.sawEmpty)
    }

    private static func pngData(side: Int = 8) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

/// A fetch stand-in whose downloads finish only when the test releases them,
/// and which records whether a download saw cancellation.
private final class GatedFetcher: @unchecked Sendable {
    private let lock = NSLock()
    private var startedCount = 0
    private var cancelled = false
    private var pending: [UUID: CheckedContinuation<Data?, Never>] = [:]

    var started: Int { lock.withLock { startedCount } }
    var sawCancellation: Bool { lock.withLock { cancelled } }

    var fetch: @Sendable (URL) async -> Data? {
        { [self] _ in
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let cancelledAlready = lock.withLock {
                        startedCount += 1
                        if Task.isCancelled { return true }
                        pending[id] = continuation
                        return false
                    }
                    if cancelledAlready { continuation.resume(returning: nil) }
                }
            } onCancel: {
                let waiting = self.lock.withLock {
                    self.cancelled = true
                    return self.pending.removeValue(forKey: id)
                }
                waiting?.resume(returning: nil)
            }
        }
    }

    func release(with image: Data?) {
        let waiting = lock.withLock {
            defer { pending = [:] }
            return pending
        }
        for continuation in waiting.values { continuation.resume(returning: image) }
    }
}

/// Records which phases a `CachedAsyncImage` content closure was asked to render.
@MainActor
private final class PhaseRecorder {
    private(set) var sawEmpty = false
    private(set) var sawSuccess = false

    func record(_ phase: AsyncImagePhase) {
        switch phase {
        case .empty: sawEmpty = true
        case .success: sawSuccess = true
        default: break
        }
    }
}

/// A fetch stand-in that answers at once with fixed bytes and counts requests.
private final class CountingFetcher: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let data: Data

    init(data: Data) { self.data = data }

    var requested: Int { lock.withLock { count } }

    var fetch: @Sendable (URL) async -> Data? {
        { [self] _ in
            lock.withLock { count += 1 }
            return data
        }
    }
}
