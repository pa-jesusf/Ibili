import SwiftUI

@MainActor
final class TabReselectSignals: ObservableObject {
    @Published private(set) var home = 0
    @Published private(set) var dynamic = 0
    @Published private(set) var search = 0
    @Published private(set) var profile = 0

    func triggerHome() {
        home &+= 1
    }

    func triggerDynamic() {
        dynamic &+= 1
    }

    func triggerSearch() {
        search &+= 1
    }

    func triggerProfile() {
        profile &+= 1
    }
}

extension Binding where Value: Equatable {
    /// Observe writes from the tab control only. Keep the original binding for
    /// deep links and restoration, which must never reset a feed's position.
    func onReselect(_ action: @escaping () -> Void) -> Self {
        Binding(
            get: { wrappedValue },
            set: { value, transaction in
                if value == wrappedValue {
                    action()
                } else {
                    self.transaction(transaction).wrappedValue = value
                }
            }
        )
    }
}
