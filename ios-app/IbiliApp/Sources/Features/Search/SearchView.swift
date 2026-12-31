import SwiftUI
import UIKit

/// The tab's navigation stack owns the native search field and its presentation.
struct SearchView: View {
    @EnvironmentObject private var tabReselect: TabReselectSignals
    @ObservedObject var vm: SearchViewModel
    @ObservedObject var history: SearchHistoryStore
    let onSubmit: (String, SearchCategory?) -> Void

    var body: some View {
        Group {
            if vm.hasActiveSubmittedQuery {
                SearchResultsView(vm: vm, tabReselectSignal: tabReselect.search)
            } else {
                SearchLandingView(history: history, scrollToTopSignal: tabReselect.search, onSubmit: onSubmit)
            }
        }
        .background(IbiliTheme.background)
        .modifier(SearchBarVisibility(showsResults: vm.hasActiveSubmittedQuery))
        .navigationHistoryTitle(vm.hasActiveSubmittedQuery ? "搜索 · \(vm.submittedQuery)" : "搜索", fallback: "搜索")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationTracePage("SearchRoot", metadata: [
            "transitionWorld": "root-content-child",
        ])
    }
}

private struct SearchBarVisibility: ViewModifier {
    let showsResults: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .phone {
            content.searchPresentationToolbarBehavior(.avoidHidingContent)
                .toolbar(showsResults ? .visible : .hidden, for: .navigationBar)
        } else if #available(iOS 17.1, *) {
            content.searchPresentationToolbarBehavior(.avoidHidingContent)
        } else {
            content
        }
    }
}

enum SearchKeyboard {
    static func dismiss() {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .endEditing(true)
    }
}
