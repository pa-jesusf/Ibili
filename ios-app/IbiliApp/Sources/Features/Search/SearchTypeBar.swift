import SwiftUI

/// Keep the filter target fixed while the type labels scroll on narrow windows.
struct SearchTypeBar: View {
    @ObservedObject var vm: SearchViewModel
    let onShowFilters: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: horizontalSizeClass == .regular ? 12 : 2) {
                        ForEach(SearchResultType.allCases) { type in
                            typeButton(type).id(type)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .onChange(of: vm.selectedType) { type in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        proxy.scrollTo(type, anchor: .center)
                    }
                }
            }
            if horizontalSizeClass == .regular, !dynamicTypeSize.isAccessibilitySize, vm.totalResults > 0 {
                Text("约 \(BiliFormat.compactCount(vm.totalResults)) 个结果")
                    .font(.footnote)
                    .foregroundStyle(IbiliTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.trailing, vm.selectedType.hasFilters ? 0 : 16)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if vm.selectedType.hasFilters {
                let active = vm.filterSelection.isActive(for: vm.selectedType)
                Button(action: onShowFilters) {
                    Image(systemName: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .font(.title2)
                        .foregroundStyle(active ? IbiliTheme.accent : IbiliTheme.textPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
                .accessibilityLabel("筛选与排序")
                .accessibilityValue(active ? "已筛选" : "未筛选")
            }
        }
    }

    private func typeButton(_ type: SearchResultType) -> some View {
        let selected = type == vm.selectedType
        return Button {
            vm.selectedType = type
        } label: {
            Text(type.label)
                .font(.callout.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? IbiliTheme.accent : IbiliTheme.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    if selected {
                        Capsule()
                            .fill(IbiliTheme.accent)
                            .frame(width: 20, height: 3)
                            .matchedGeometryEffect(id: "type", in: selection)
                            .padding(.bottom, 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: vm.selectedType)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
