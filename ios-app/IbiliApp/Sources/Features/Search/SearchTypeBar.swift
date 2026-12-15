import SwiftUI

/// The native toolbar also hosts search on iPad. Keep the six categories in
/// one group below it, with the same button labels as the home toolbar.
struct SearchTypeBar: View {
    @ObservedObject var vm: SearchViewModel
    let onShowFilters: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var tabWidth: CGFloat = 48

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                categories.fixedSize(horizontal: true, vertical: false)
                scrollingCategories
            }
            .modifier(SearchToolbarBackground())
            .frame(maxWidth: .infinity, alignment: .leading)

            if vm.selectedType.hasFilters {
                filterButton
            } else if showsCount {
                resultCount
                    .padding(.horizontal, 14)
                    .modifier(SearchToolbarBackground())
            }
        }
        .padding(.horizontal, 12)
    }

    private var categories: some View {
        let width = max(44, tabWidth * (horizontalSizeClass == .regular ? 1.25 : 1))
        return HStack(spacing: 0) {
            ForEach(SearchResultType.allCases) { type in
                FeedToolbarTabButton(
                    title: type.label,
                    isSelected: type == vm.selectedType,
                    minimumSize: CGSize(width: width, height: 44)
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

    private var showsCount: Bool {
        horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize && vm.totalResults > 0
    }

    private var resultCount: some View {
        Text("约 \(BiliFormat.compactCount(vm.totalResults)) 个结果")
            .font(.footnote)
            .foregroundStyle(Color(uiColor: IbiliTheme.cardMetadataUIColor))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: 44)
    }

    private var filterButton: some View {
        let active = vm.filterSelection.isActive(for: vm.selectedType)
        return Button(action: onShowFilters) {
            HStack(spacing: 0) {
                if showsCount {
                    resultCount.padding(.leading, 14)
                }
                Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(active ? IbiliTheme.accent : IbiliTheme.textPrimary)
                    .frame(width: 44, height: 44)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(SearchToolbarBackground())
        .accessibilityLabel("筛选与排序")
        .accessibilityValue(active ? "已筛选" : "未筛选")
    }
}

private struct SearchToolbarBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(IbiliTheme.hairline, lineWidth: 0.5))
        }
    }
}
