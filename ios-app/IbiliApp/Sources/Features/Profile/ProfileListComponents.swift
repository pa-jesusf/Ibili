import SwiftUI

// MARK: - Shared video-tap helper
//
// Cross-content entries use the shared session router so AVKit fullscreen
// dismissal cannot strand detail pages behind a tab-local NavigationStack.
// Split root still selects into the secondary column.
@MainActor
func openProfileVideo(
    _ router: DeepLinkRouter,
    rootNavigation: RootContentNavigationActions,
    isInPlayerHostNavigation: Bool = false,
    aid: Int64, bvid: String, cid: Int64,
    title: String, cover: String, author: String,
    durationSec: Int64, play: Int64 = 0, danmaku: Int64 = 0,
    resumePositionMs: Int64? = nil,
    prefersSplitRootSelection: Bool = false
) {
    let item = FeedItemDTO(
        aid: aid, bvid: bvid, cid: cid,
        title: title, cover: cover, author: author,
        durationSec: durationSec, play: play, danmaku: danmaku,
        resumePositionMs: resumePositionMs
    )
    if prefersSplitRootSelection && !isInPlayerHostNavigation {
        router.select(item)
    } else if isInPlayerHostNavigation {
        router.open(item)
    } else {
        rootNavigation.openPlayer(item)
    }
}

func normalizedProfileSearchQuery(_ query: String) -> String {
    query.trimmingCharacters(in: .whitespacesAndNewlines)
}

func profileFields(_ fields: [String], match query: String) -> Bool {
    let trimmed = normalizedProfileSearchQuery(query)
    guard !trimmed.isEmpty else { return true }
    return fields.contains { $0.localizedCaseInsensitiveContains(trimmed) }
}

struct ProfileVideoListSurface<Item: Identifiable & Hashable, RowContent: View>: View where Item.ID: Hashable {
    let items: [Item]
    let isLoading: Bool
    let isEnd: Bool
    var showsEndText: Bool = true
    var onReachEnd: () -> Void
    var onRefresh: (() -> Void)? = nil
    let splitTransitionIdentity: (Item) -> FeedStableIdentity?
    @ViewBuilder let rowContent: (Item) -> RowContent

    var body: some View {
        VirtualizedCollectionSurface(
            items: items,
            layout: .list(
                horizontalInset: 12,
                bottomInset: 20,
                spacing: 0,
                estimatedHeight: 112
            ),
            roundedContentEdges: .all,
            footer: footer,
            showsRefresh: onRefresh != nil,
            isRefreshing: isLoading,
            prefetchThreshold: 3,
            onRefresh: { onRefresh?() },
            onLoadMore: onReachEnd,
            splitTransitionIdentity: splitTransitionIdentity
        ) { item, _ in
            AnyView(
                rowContent(item)
                    .overlay(alignment: .bottom) {
                        if item.id != items.last?.id {
                            Divider().padding(.leading, 132)
                        }
                    }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .modifier(ProMotionScrollHint())
    }

    private var footer: (() -> AnyView)? {
        if isEnd, !items.isEmpty, showsEndText {
            return {
                AnyView(
                    Text("已经到底了")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                )
            }
        }
        return nil
    }
}

struct ProfileInlineSearchBar: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(IbiliTheme.textSecondary)
            TextField(placeholder, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(IbiliTheme.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
        )
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}
