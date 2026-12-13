import SwiftUI
import QuickLook

struct OfflineCacheListView: View {
    @StateObject private var service = OfflineDownloadService.shared
    @State private var previewURL: URL?
    @State private var searchText = ""
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.prefersSplitRootSelection) private var prefersSplitRootSelection

    private var filteredEntries: [OfflineDownloadMetadata] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return service.entries }
        return service.entries.filter { entry in
            [
                entry.title,
                entry.author,
                entry.bvid,
                entry.qnLabel,
                entry.audioQnLabel,
            ].contains { $0.localizedCaseInsensitiveContains(keyword) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !service.entries.isEmpty {
                OfflineCacheSearchBar(text: $searchText)
            }
            Group {
                if service.entries.isEmpty, service.isIndexLoading {
                    InitialLoadingView()
                } else if service.entries.isEmpty {
                    emptyState(title: "暂无离线缓存", symbol: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredEntries.isEmpty {
                    emptyState(title: "没有搜索结果", symbol: "magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(filteredEntries) { entry in
                            OfflineCacheRow(
                                entry: entry,
                                videoURL: service.videoURL(for: entry),
                                directoryURL: service.directoryURL(for: entry),
                                coverURL: service.coverURL(for: entry),
                                onOpen: { url in previewURL = url },
                                onPlay: {
                                    if prefersSplitRootSelection {
                                        router.selectOffline(entry.feedItem)
                                    } else {
                                        router.openOffline(entry.feedItem)
                                    }
                                },
                                onPause: { service.pause(entry.id) },
                                onRetry: { service.retry(entry) },
                                onDelete: { service.delete(entry) }
                            )
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
        }
        .background(IbiliTheme.background)
        .navigationTitle("离线缓存")
        .navigationBarTitleDisplayMode(.inline)
        .task { await service.reloadFromDisk() }
        .sheet(item: Binding(
            get: { previewURL.map(PreviewURL.init(url:)) },
            set: { previewURL = $0?.url }
        )) { item in
            QuickLookPreview(url: item.url)
        }
    }
}

private struct OfflineCacheSearchBar: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(IbiliTheme.textSecondary)
            TextField("搜索离线缓存", text: $text)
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

private struct OfflineCacheRow: View {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    let entry: OfflineDownloadMetadata
    let videoURL: URL?
    let directoryURL: URL?
    let coverURL: URL?
    let onOpen: (URL) -> Void
    let onPlay: () -> Void
    let onPause: () -> Void
    let onRetry: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: {
                if entry.status == .completed { onPlay() }
            }) {
                HStack(alignment: .top, spacing: 12) {
                    RemoteImage(url: entry.cover,
                                contentMode: .fill,
                                targetPointSize: CGSize(width: 240, height: 150),
                                quality: 75)
                        .environment(\.offlineDetailImages, coverURL.map { [entry.cover: $0] })
                        .frame(width: 110, height: 68)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(IbiliTheme.textPrimary)
                            .lineLimit(2)
                        if entry.status == .completed {
                            if !entry.author.isEmpty {
                                Label(entry.author, systemImage: "person.crop.circle")
                                    .font(.caption2)
                                    .foregroundStyle(IbiliTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        } else {
                            Text(statusLine)
                                .font(.caption2)
                                .foregroundStyle(entry.status == .failed ? .red : IbiliTheme.textSecondary)
                                .lineLimit(2)
                            ProgressView(value: entry.progress)
                                .tint(entry.status == .failed ? .red : IbiliTheme.accent)
                        }
                        if let progressDetail {
                            Text(progressDetail)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(IbiliTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(entry.status != .completed)
            Spacer(minLength: 0)
            Menu {
                if entry.status == .completed, let videoURL {
                    Button("预览播放", systemImage: "play.rectangle") {
                        onOpen(videoURL)
                    }
                    ShareLink(item: videoURL) {
                        Label("分享文件", systemImage: "square.and.arrow.up")
                    }
                }
                if entry.status == .completed, let directoryURL {
                    ShareLink(item: directoryURL) {
                        Label("分享原始文件夹", systemImage: "folder")
                    }
                }
                if entry.status == .downloading || entry.status == .resolving || entry.status == .remuxing || entry.status == .queued {
                    Button("暂停", systemImage: "pause") { onPause() }
                }
                if entry.status == .paused {
                    Button("继续", systemImage: "play") { onRetry() }
                }
                if entry.status == .failed {
                    Button("重试", systemImage: "arrow.clockwise") { onRetry() }
                }
                Button("删除", systemImage: "trash", role: .destructive) { onDelete() }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(IbiliTheme.textSecondary)
            }
        }
        .padding(.vertical, 6)
    }

    private var statusLine: String {
        if let error = entry.errorMessage, entry.status == .failed {
            return "\(entry.status.label) · \(error)"
        }
        let quality = [entry.qnLabel, entry.audioQnLabel].filter { !$0.isEmpty }.joined(separator: " / ")
        let storage = storageLabel
        let danmaku = entry.danmakuStatus == .failed ? " · 弹幕失败" : ""
        return "\(entry.status.label) · \(storage) · \(quality)\(danmaku)"
    }

    private var progressDetail: String? {
        guard entry.status == .downloading || entry.status == .resolving || entry.status == .remuxing || entry.status == .paused else {
            return nil
        }
        let percent = "\(Int((entry.progress * 100).rounded()))%"
        let rate = entry.downloadSpeedBytesPerSecond ?? 0
        var speed = formatSpeed(rate)
        if rate > 1, let size = entry.totalBytes, let done = entry.downloadedBytes, size > done {
            let seconds = Int(ceil(Double(size - done) / rate))
            speed += " · 剩余 \(seconds / 60)分\(seconds % 60)秒"
        }
        let bytes = bytesProgressText
        let note = entry.downloadProgressNote?.isEmpty == false ? "\(entry.downloadProgressNote!) · " : ""
        return "\(note)\(percent) · \(speed)\(bytes.map { " · \($0)" } ?? "")"
    }

    private var bytesProgressText: String? {
        guard let downloaded = entry.downloadedBytes, downloaded > 0 else { return nil }
        if let total = entry.totalBytes, total > 0 {
            return "\(formatBytes(downloaded)) / \(formatBytes(total))"
        }
        return formatBytes(downloaded)
    }

    private var storageLabel: String {
        switch entry.storageMode {
        case "bilibili_dash":
            return "B站原始 DASH"
        case "bilibili_single":
            return "原始单流"
        case "pending":
            return "原始结构"
        default:
            if entry.audioFileName?.isEmpty == false {
                return "B站原始 DASH"
            }
            return "原始文件"
        }
    }

    private func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 1 else { return "0 KB/s" }
        return "\(formatBytes(Int64(bytesPerSecond)))/s"
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = Self.byteFormatter
        formatter.allowedUnits = bytes >= 1024 * 1024 ? [.useMB, .useGB] : [.useKB]
        return formatter.string(fromByteCount: bytes)
    }
}

private struct PreviewURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
