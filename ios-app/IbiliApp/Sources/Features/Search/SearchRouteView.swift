import SwiftUI

/// Tags and rich replies keep their originating navigation stack and back button.
struct SearchRouteView: View {
    let keyword: String
    @StateObject private var vm = SearchViewModel()

    var body: some View {
        SearchResultsView(vm: vm, isPushed: true)
            .navigationTitle(keyword)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .task(id: keyword) {
                vm.submit(query: keyword)
            }
    }
}
