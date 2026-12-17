enum SettingsKey {
    static let stripMarkdownOnSync = "shipnotes.stripMarkdownOnSync"
    static let aiVisionProvider = "shipnotes.ai.vision.provider"
    static let aiCallCount = "shipnotes.ai.callCount"
    static let screenshotIPadSupportOverrides = "shipnotes.screenshot.iPadSupportOverrides"
    static let hasSeenOnboarding = "shipnotes.hasSeenOnboarding"
    /// Non-secret hint that this install has App Store Connect credentials in
    /// the Keychain, so launch can show "connecting" instead of sample data.
    static let hasSavedAppStoreConnectCredentials = "shipnotes.appStoreConnect.hasSavedCredentials"
}
