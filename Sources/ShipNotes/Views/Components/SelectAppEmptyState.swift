import SwiftUI

struct SelectAppEmptyState: View {
    @Environment(AppState.self) private var state
    var description: String

    var body: some View {
        // While launch restores a saved connection, nothing can be selected
        // yet; "Select an App" next to an empty sidebar would read as broken.
        if state.isRestoringSavedConnection {
            ConnectingEmptyState()
        } else {
            ContentUnavailableView {
                Label(L("Select an App"), systemImage: "hand.point.up.left")
            } description: {
                Text(description)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Neutral placeholder shown while launch reconnects saved App Store Connect
/// credentials, instead of sample data.
struct ConnectingEmptyState: View {
    var body: some View {
        ContentUnavailableView {
            Label {
                Text(L("Connecting to App Store Connect…"))
            } icon: {
                ProgressView()
                    .controlSize(.large)
            }
        } description: {
            Text(L("Loading your apps. This usually takes a few seconds."))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
