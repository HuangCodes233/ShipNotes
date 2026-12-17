import Foundation
import Testing
@testable import ShipNotes

/// `L()` caches the stored UI language; every way of writing the key must
/// still take effect on the next read. These tests use private caches and
/// suites, never the process-wide `LanguageManager.activeDefaults`.
@Suite("Stored language cache")
@MainActor
struct StoredLanguageCacheTests {
    private let key = LanguageManager.appStorageKey

    @Test func directWriteBypassingLanguageManagerIsSeenOnTheNextRead() {
        let defaults = makeTestDefaults()
        let cache = StoredLanguageCache(key: key)
        #expect(cache.value(in: defaults) == "")
        // What the @AppStorage picker in General settings does.
        defaults.set("ja", forKey: key)
        #expect(cache.value(in: defaults) == "ja")
        defaults.removeObject(forKey: key)
        #expect(cache.value(in: defaults) == "")
    }

    @Test func writeFromAnotherThreadIsSeenOnTheNextRead() async {
        let defaults = makeTestDefaults()
        let cache = StoredLanguageCache(key: key)
        #expect(cache.value(in: defaults) == "")
        let key = key
        // UserDefaults is thread-safe but not `Sendable`. A box states that
        // explicitly; `nonisolated(unsafe) let` is not accepted for a
        // detached-task capture by the Swift compiler in Xcode 26.3.
        let store = UncheckedSendableDefaults(value: defaults)
        await Task.detached { store.value.set("zh-Hans", forKey: key) }.value
        #expect(cache.value(in: defaults) == "zh-Hans")
    }

    @Test func swappingTheDefaultsInstanceRereads() {
        let first = makeTestDefaults()
        let second = makeTestDefaults()
        first.set("ja", forKey: key)
        second.set("zh-Hans", forKey: key)
        let cache = StoredLanguageCache(key: key)
        #expect(cache.value(in: first) == "ja")
        #expect(cache.value(in: second) == "zh-Hans")
        #expect(cache.value(in: first) == "ja")
    }

    @Test func taskLocalOverrideStillWinsInL() {
        LanguageManager.$languageOverride.withValue("ja") {
            #expect(L("Apps") == "アプリ")
        }
        LanguageManager.$languageOverride.withValue("zh-Hans") {
            #expect(L("Apps") == "应用")
        }
    }
}

private struct UncheckedSendableDefaults: @unchecked Sendable {
    let value: UserDefaults
}
