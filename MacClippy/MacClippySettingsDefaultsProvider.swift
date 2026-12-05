import SwiftUI

@MainActor
final class MacClippySettingsDefaultsProvider: ObservableObject {
    @Published private(set) var defaults: UserDefaults?

    func install(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

@MainActor
struct MacClippySettingsDefaultsHost: View {
    let delegate: AppDelegate
    @ObservedObject private var provider: MacClippySettingsDefaultsProvider

    init(delegate: AppDelegate) {
        self.delegate = delegate
        self.provider = delegate.settingsDefaultsProvider
    }

    var body: some View {
        if let defaults = provider.defaults {
            MacClippySettingsView(delegate: delegate, defaults: defaults)
                .defaultAppStorage(defaults)
        } else {
            ProgressView()
                .frame(
                    minWidth: MacClippySettingsMetrics.minWidth,
                    minHeight: MacClippySettingsMetrics.minHeight
                )
        }
    }
}
