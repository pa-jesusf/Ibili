import SwiftUI

/// Keep the categories together when the system collapses trailing items.
struct SearchTypeBar: ToolbarContent {
    @ObservedObject var vm: SearchViewModel
    let availableWidth: CGFloat
    let onShowFilters: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var tabWidth: CGFloat = 48

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            ViewThatFits(in: .horizontal) {
                categories.fixedSize(horizontal: true, vertical: false)
                scrollingCategories
            }
            .frame(width: visibleWidth, height: 44)
            // Keep the category strip as its own toolbar surface. The
            // system may place neighbouring toolbar items in one glass group,
            // so the surface is applied at the item boundary instead of to
            // the whole toolbar content.
            .modifier(SearchToolbarBackground())
            .padding(.trailing, 4)
        }
        if vm.selectedType.hasFilters {
            ToolbarItem(placement: .topBarTrailing) { filterButton }
        }
    }

    private var visibleWidth: CGFloat {
        let count = CGFloat(SearchResultType.allCases.count)
        let width = max(44, availableWidth - 8)
        let slot = categoryWidth
        return min(count, max(1, (width / slot).rounded(.down))) * min(slot, width) + 8
    }

    private var categoryWidth: CGFloat {
        max(44, tabWidth * (horizontalSizeClass == .regular ? 1.25 : 1))
    }

    private var categories: some View {
        HStack(spacing: 0) {
            ForEach(SearchResultType.allCases) { type in
                FeedToolbarTabButton(
                    title: type.label,
                    isSelected: type == vm.selectedType,
                    minimumSize: CGSize(width: categoryWidth, height: 44)
                ) {
                    guard vm.selectedType != type else { return }
                    vm.selectedType = type
                }
                .id(type)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
    }

    private var scrollingCategories: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                categories
            }
            .clipShape(Capsule())
            .onAppear { proxy.scrollTo(vm.selectedType, anchor: .center) }
            .onChange(of: vm.selectedType) { type in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo(type, anchor: .center)
                }
            }
        }
    }

    private var filterButton: some View {
        let active = vm.filterSelection.isActive(for: vm.selectedType)
        return Button(action: onShowFilters) {
            HStack(spacing: 0) {
                Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(active ? IbiliTheme.accent : IbiliTheme.textPrimary)
                    .frame(width: 44, height: 44)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(SearchToolbarBackground())
        .padding(.leading, 4)
        .accessibilityHint("约 \(BiliFormat.compactCount(vm.totalResults)) 个结果")
        .accessibilityLabel("筛选与排序")
        .accessibilityValue(active ? "已筛选" : "未筛选")
    }
}

private struct SearchToolbarBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(IbiliTheme.hairline, lineWidth: 0.5))
        }
    }
}
