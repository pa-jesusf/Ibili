import SwiftUI

/// Default content of the Search screen when no query is active:
/// shows the user's recent search history (if any) plus the static
/// `分区` grid. Tapping any item triggers a fresh search through the
/// shared view model.
struct SearchLandingView: View {
    @ObservedObject var history: SearchHistoryStore
    let scrollToTopSignal: Int
    let onSubmit: (String, SearchCategory?) -> Void
    @Namespace private var topAnchor
    @State private var isClearHistoryConfirmationPresented = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .body) private var categoryWidth: CGFloat = 136

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if !history.entries.isEmpty {
                        historySection
                    }
                    categoriesSection
                }
                .frame(maxWidth: 920, alignment: .leading)
                .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 18)
                .padding(.top, 16)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
                .id(topAnchor)
            }
            .onChange(of: scrollToTopSignal) { _ in
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    proxy.scrollTo(topAnchor, anchor: .top)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay(alignment: .top) {
            FeedNavigationBackgroundOverlay(collapseProgress: 0)
        }
    }

    // MARK: - History

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            IbiliSectionHeader(title: "最近搜索") {
                Button("清空") { isClearHistoryConfirmationPresented = true }
                    .font(.subheadline)
                    .foregroundStyle(IbiliTheme.accent)
            }
            FlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(history.entries, id: \.self) { entry in
                    Button {
                        onSubmit(entry, nil)
                    } label: {
                        IbiliPill(title: entry)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            history.remove(entry)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .alert("清空搜索历史？", isPresented: $isClearHistoryConfirmationPresented) {
            Button("清空", role: .destructive) { history.clear() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Categories

    private var categoriesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            IbiliSectionHeader(title: "浏览分区")
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: min(categoryWidth, 260)), spacing: 12)],
                spacing: 12
            ) {
                ForEach(SearchCategories.all) { cat in
                    Button {
                        onSubmit(cat.name, cat)
                    } label: {
                        categoryCell(cat)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func categoryCell(_ cat: SearchCategory) -> some View {
        HStack(spacing: 10) {
            Image(systemName: cat.systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(IbiliTheme.accent)
                .frame(width: 22)
            Text(cat.name)
                .font(.body.weight(.medium))
                .foregroundStyle(IbiliTheme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .background(IbiliTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }
}
