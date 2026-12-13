import Foundation
import SwiftUI
import Photos
import QuickLook
import UIKit


private struct PendingOfflineDownload {
    let request: OfflineDownloadRequest
    let metadata: OfflineDownloadMetadata
    let directory: URL
}

@MainActor
final class OfflineDownloadService: ObservableObject {
    static let shared = OfflineDownloadService()

    @Published private(set) var entries: [OfflineDownloadMetadata] = []
    @Published private(set) var isIndexLoading = false
    private var library: [String: OfflineLibraryRecord] = [:]
    private var libraryRevision: UInt64 = 0
    private var entryRevisions: [String: UUID] = [:]
    private var reloadTask: Task<Void, Never>?

    // One owner for the connection budget. Its audio/video blocks run concurrently.
    private let maxConcurrentDownloads = 1
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var pendingDownloads: [PendingOfflineDownload] = []
    private let fileManager = FileManager.default
    private let metadataFileName = "metadata.json"
    private let indexFileName = "index.json"
    private let danmakuFileName = "danmaku.json"
    private let nativeDashVideoFileName = "video.m4s"
    private let nativeDashAudioFileName = "audio.m4s"

    private init() {
        beginReload()
    }

    var rootDirectory: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Ibili", isDirectory: true)
            .appendingPathComponent("OfflineCache", isDirectory: true)
    }

    private var workRootDirectory: URL {
        let caches = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("IbiliOfflineWork", isDirectory: true)
    }

    func reloadFromDisk() async {
        beginReload()
        await reloadTask?.value
    }

    private func beginReload() {
        guard reloadTask == nil else { return }
        let revision = libraryRevision
        let root = rootDirectory
        isIndexLoading = true
        reloadTask = Task {
            defer { reloadTask = nil; isIndexLoading = false }
            do {
                let scanned = try await BlockingWorkQueue.files.run(priority: .utility) { try OfflineLibraryIndex.scan(root) }
                // Download commits/deletions made during the scan remain authoritative.
                guard revision == libraryRevision else { return }
                library = scanned
                let previous = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { latest, _ in latest })
                let running = Set(activeTasks.keys).union(pendingDownloads.map { $0.metadata.id })
                entries = scanned.values.map { record in
                    var metadata = previous[record.metadata.id] ?? record.metadata
                    if !running.contains(metadata.id) {
                        metadata = record.metadata
                        if ![.completed, .paused, .failed].contains(metadata.status) {
                            metadata.status = .paused
                            metadata.downloadSpeedBytesPerSecond = 0
                            metadata.downloadProgressNote = "可继续下载"
                        }
                    }
                    return metadata
                }.sorted { $0.updatedAt > $1.updatedAt }
            } catch {
                AppLog.error("offline", "读取离线索引失败", error: error)
            }
        }
    }

    func start(_ request: OfflineDownloadRequest) {
        Task {
            await reloadTask?.value
            startIndexed(request)
        }
    }

    private func startIndexed(_ request: OfflineDownloadRequest, existingID: String? = nil) {
        libraryRevision &+= 1
        ensureDirectory(rootDirectory)
        ensureDirectory(workRootDirectory)
        var root = workRootDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        let id = existingID ?? stableID(for: request.item, qn: request.qn, audioQn: request.audioQn)
        if let existing = entries.first(where: { $0.id == id }),
           existing.status != .paused && existing.status != .failed { return }
        pendingDownloads.removeAll { $0.metadata.id == id }
        let dir = entryDirectory(id: id, title: request.item.title)
        ensureDirectory(dir)
        var metadata = OfflineDownloadMetadata(
            id: id,
            sourceType: request.item.isPGC ? "pgc" : "ugc",
            aid: request.item.aid,
            bvid: request.item.bvid,
            cid: request.item.cid,
            epID: request.item.epID,
            seasonID: request.item.seasonID,
            title: request.item.title,
            author: request.item.author,
            cover: request.item.cover,
            durationSec: request.item.durationSec,
            qn: request.qn,
            qnLabel: request.qnLabel,
            audioQn: request.audioQn,
            audioQnLabel: request.audioQnLabel,
            videoFileName: "video.mp4",
            danmakuFileName: danmakuFileName,
            createdAt: Date(),
            updatedAt: Date(),
            status: .queued,
            progress: 0,
            errorMessage: nil,
            danmakuStatus: .queued
        )
        metadata.downloadedBytes = 0
        metadata.totalBytes = nil
        metadata.downloadSpeedBytesPerSecond = 0
        metadata.downloadProgressNote = nil
        metadata.indexFileName = indexFileName
        metadata.storageMode = "pending"
        if let prior = entries.first(where: { $0.id == id }) {
            metadata = prior
            metadata.status = .queued
            metadata.updatedAt = Date()
            metadata.downloadSpeedBytesPerSecond = 0
            metadata.errorMessage = nil
        }
        upsert(metadata)
        writeMetadata(metadata, to: dir)

        pendingDownloads.append(PendingOfflineDownload(request: request, metadata: metadata, directory: dir))
        scheduleDownloads()
    }

    func pause(_ id: String) {
        pendingDownloads.removeAll { $0.metadata.id == id }
        activeTasks[id]?.cancel()
        update(id: id) {
            $0.downloadSpeedBytesPerSecond = 0
            $0.status = .paused
            $0.updatedAt = Date()
        }
    }

    func retry(_ metadata: OfflineDownloadMetadata) {
        let item = FeedItemDTO(
            aid: metadata.aid,
            bvid: metadata.bvid,
            cid: metadata.cid,
            title: metadata.title,
            cover: metadata.cover,
            author: metadata.author,
            durationSec: metadata.durationSec,
            play: 0,
            danmaku: 0,
            epID: metadata.epID,
            seasonID: metadata.seasonID,
            isPGC: metadata.sourceType == "pgc"
        )
        guard entries.contains(where: { $0.id == metadata.id }) else { return }
        startIndexed(OfflineDownloadRequest(
            item: item,
            qn: metadata.qn,
            qnLabel: metadata.qnLabel,
            audioQn: metadata.audioQn,
            audioQnLabel: metadata.audioQnLabel,
            cdn: AppSettings.shared.cdnService.rawValue
        ), existingID: metadata.id)
    }

    func delete(_ metadata: OfflineDownloadMetadata) {
        libraryRevision &+= 1
        entryRevisions[metadata.id] = UUID()
        pendingDownloads.removeAll { $0.metadata.id == metadata.id }
        activeTasks[metadata.id]?.cancel()
        let dirs = matchingEntryDirectories(for: metadata.id)
        dirs.forEach { try? fileManager.removeItem(at: $0) }
        let work = workDirectory(for: metadata.id)
        // Remove a whole generation at once. Late writers cannot recreate
        // the directory after deletion or reach the next generation.
        try? fileManager.removeItem(at: work)
        entries.removeAll { $0.id == metadata.id }
        library[metadata.id] = nil
    }

    func videoURL(for metadata: OfflineDownloadMetadata) -> URL? {
        guard metadata.storageMode != "bilibili_dash",
              metadata.audioFileName?.isEmpty != false else {
            return nil
        }
        return library[metadata.id]?.videoURL
    }

    func coverURL(for metadata: OfflineDownloadMetadata) -> URL? {
        library[metadata.id]?.coverURL
    }

    func directoryURL(for metadata: OfflineDownloadMetadata) -> URL? {
        library[metadata.id]?.directory
    }

    func sponsorDirectories(for key: SponsorVideoKey) async -> [URL] {
        await reloadTask?.value
        return entries.filter { $0.status == .completed && $0.bvid == key.bvid && $0.cid == key.cid }
            .compactMap { library[$0.id]?.directory }
    }

    func hasCachedMedia(_ item: FeedItemDTO) -> Bool {
        entries.contains { $0.matches(item) && library[$0.id]?.index != nil }
    }

    func cachedItem(_ item: FeedItemDTO) -> FeedItemDTO? {
        entries.first { $0.matches(item) && library[$0.id]?.index != nil }?.feedItem
    }

    func resolveLocalLink(_ item: FeedItemDTO) async -> FeedItemDTO? {
        await reloadTask?.value
        let directories = entries.filter {
            $0.status == .completed && $0.sourceType == "ugc" &&
                (item.aid > 0 && item.aid == $0.aid || !item.bvid.isEmpty && item.bvid == $0.bvid)
        }.compactMap { library[$0.id]?.directory }
        for directory in directories {
            guard let video = await OfflineDetailStore.load(directory)?.video,
                  let resolved = try? VideoLinkRequest.resolve(item, using: video),
                  hasCachedMedia(resolved) else { continue }
            return resolved
        }
        return nil
    }

    func availableVersions(for item: FeedItemDTO) -> [OfflineDownloadMetadata] {
        entries.filter { $0.matches(item) && library[$0.id]?.index != nil }
    }

    func playbackSource(for item: FeedItemDTO, preferredQn: Int64 = 0, audioQn: Int64 = 0,
                        excluding: Set<String> = [], exactEntry: Bool = false) async -> OfflinePlaybackSource? {
        await reloadTask?.value
        var matches = availableVersions(for: item).filter { !excluding.contains($0.id) }
        while !matches.isEmpty && !Task.isCancelled {
            let requested = exactEntry ? matches.first { $0.id == item.offlineEntryID } : nil
            guard let metadata = requested ?? bestPlaybackMetadata(from: matches, preferredQn: preferredQn, audioQn: audioQn)
            else { return nil }
            matches.removeAll { $0.id == metadata.id }
            guard let record = library[metadata.id], let index = record.index else { continue }
            let revision = entryRevisions[metadata.id]
            let valid = try? await BlockingWorkQueue.files.run { record.validFiles() }
            guard valid == true, revision == entryRevisions[metadata.id], !Task.isCancelled else { continue }
            let directory = record.directory
            let play = index.play.replacingLocalMediaURLs(
                videoURL: directory.appendingPathComponent(index.videoFileName),
                audioURL: index.audioFileName.map { directory.appendingPathComponent($0) }
            )
            return OfflinePlaybackSource(metadata: metadata, directory: directory, play: play)
        }
        return nil
    }

    func danmakuItems(for item: FeedItemDTO) async -> [DanmakuItemDTO]? {
        guard let source = await playbackSource(for: item),
              !source.metadata.danmakuFileName.isEmpty else {
            return nil
        }
        let url = source.directory.appendingPathComponent(source.metadata.danmakuFileName)
        return try? await BlockingWorkQueue.files.run {
            let data = try Data(contentsOf: url)
            let archive = try JSONDecoder.offline.decode(OfflineDanmakuArchive.self, from: data)
            return archive.items.sorted { $0.timeSec < $1.timeSec }
        }
    }

    func saveCoverToPhotos(urlString: String) async throws {
        guard let url = URL(string: urlString) else {
            throw OfflineDownloadError.message("封面地址无效")
        }
        let data: Data
        if url.isFileURL { data = try await BlockingWorkQueue.files.run { try Data(contentsOf: url) } }
        else { data = try await URLSession.shared.data(from: url).0 }
        guard let image = UIImage(data: data) else {
            throw OfflineDownloadError.message("封面解码失败")
        }
        let status = await requestPhotoAddOnly()
        guard status == .authorized || status == .limited else {
            throw OfflineDownloadError.message("无相册权限")
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    private func performDownload(
        request: OfflineDownloadRequest,
        metadata initialMetadata: OfflineDownloadMetadata,
        directory: URL
    ) async {
        defer {
            activeTasks[initialMetadata.id] = nil
            scheduleDownloads()
        }
        guard !Task.isCancelled else { return }
        var metadata = initialMetadata
        let workDir = workDirectory(for: metadata.id)
        do {
            metadata.status = .resolving
            metadata.updatedAt = Date()
            upsert(metadata)
            writeMetadata(metadata, to: directory)
            func resolve() async throws -> OfflinePlayUrlDTO {
                return try await CoreClient.shared.perform(priority: .userInitiated) { core in
                    if request.item.isPGC {
                        return try core.pgcOfflinePlayUrl(
                            aid: request.item.aid,
                            cid: request.item.cid,
                            epID: request.item.epID,
                            seasonID: request.item.seasonID,
                            qn: request.qn,
                            audioQn: request.audioQn,
                            cdn: request.cdn
                        )
                    }
                    return try core.offlinePlayUrl(
                        aid: request.item.aid,
                        bvid: request.item.bvid,
                        cid: request.item.cid,
                        qn: request.qn,
                        audioQn: request.audioQn,
                        cdn: request.cdn
                    )
                }
            }
            var offline = try await resolve()
            try Task.checkCancellation()
            let trimmedAudioURL = offline.play.audioUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSeparateAudio = trimmedAudioURL?.isEmpty == false
            let storageMode = hasSeparateAudio ? "bilibili_dash" : "bilibili_single"
            let videoFileName = hasSeparateAudio
                ? nativeDashVideoFileName
                : Self.singleStreamFileName(for: offline.play)
            let audioFileName = hasSeparateAudio ? nativeDashAudioFileName : nil

            metadata.qn = offline.play.quality
            metadata.audioQn = offline.play.audioQuality
            metadata.qnLabel = qualityLabel(for: offline.play)
            metadata.audioQnLabel = offline.play.audioQualityLabel
            metadata.videoFileName = videoFileName
            metadata.audioFileName = audioFileName
            metadata.indexFileName = indexFileName
            metadata.storageMode = storageMode
            metadata.streamType = offline.play.streamType
            metadata.videoCodec = offline.play.videoCodec
            metadata.audioCodec = offline.play.audioCodec
            metadata.videoWidth = offline.play.videoWidth
            metadata.videoHeight = offline.play.videoHeight
            metadata.videoFrameRate = offline.play.videoFrameRate
            metadata.videoRange = offline.play.videoRange
            metadata.status = .downloading
            metadata.downloadSpeedBytesPerSecond = 0
            metadata.downloadProgressNote = nil
            metadata.updatedAt = Date()
            upsert(metadata)
            writeMetadata(metadata, to: directory)

            let subtitles = offline.play.subtitles
            async let snapshot = OfflineDetailStore.capture(item: request.item, directory: directory, subtitles: subtitles)
            let danmakuMetadata = metadata
            async let danmakuResult: Void = saveDanmaku(metadata: danmakuMetadata, directory: directory)
            let id = metadata.id
            let downloader = OfflineMediaDownloader(automatic: request.cdn == MediaCDNService.auto.rawValue)
            var files: [URL] = []
            for attempt in 0...1 {
                try Task.checkCancellation()
                let play = offline.play
                var inputs = [OfflineMediaDownloader.Input(name: videoFileName,
                    urls: ([play.url] + play.backupUrls).compactMap(URL.init(string:)),
                    encoding: "\(metadata.cid)/\(play.quality)/\(play.videoCodec)")]
                if let audio = play.audioUrl, let audioFileName {
                    inputs.append(.init(name: audioFileName,
                        urls: ([audio] + play.audioBackupUrls).compactMap(URL.init(string:)),
                        encoding: "\(metadata.cid)/\(play.audioQuality)/\(play.audioCodec)"))
                }
                do {
                    files = try await downloader.download(inputs, directory: workDir, destination: directory) { [weak self] progress in
                        await self?.applyDownloadProgress(id: id, progress: progress)
                    }
                    break
                } catch {
                    try Task.checkCancellation()
                    guard attempt == 0, error is ProxyLoaderError || error is URLError else { throw error }
                    if let network = error as? URLError, [.notConnectedToInternet, .networkConnectionLost].contains(network.code) {
                        updateMemoryOnly(id: id) { $0.downloadProgressNote = "等待网络恢复"; $0.downloadSpeedBytesPerSecond = 0 }
                        try await MediaNetwork.shared.waitForConnection()
                    }
                    let refreshed = try await resolve()
                    guard refreshed.play.quality == play.quality, refreshed.play.audioQuality == play.audioQuality,
                          refreshed.play.videoCodec == play.videoCodec, refreshed.play.audioCodec == play.audioCodec,
                          (refreshed.play.audioUrl?.isEmpty == false) == hasSeparateAudio else {
                        throw OfflineDownloadError.message("可用画质或编码已变化，请重新选择")
                    }
                    offline = refreshed
                }
            }
            try Task.checkCancellation()
            guard files.count == (hasSeparateAudio ? 2 : 1) else { throw ProxyLoaderError.invalidRange }
            if let latest = entries.first(where: { $0.id == id }) { metadata = latest }
            metadata.status = .remuxing
            metadata.downloadSpeedBytesPerSecond = 0
            metadata.updatedAt = Date()
            upsert(metadata)
            writeMetadata(metadata, to: directory)
            metadata.videoBytes = try files[0].resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            metadata.audioBytes = try files.dropFirst().first?.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
            try replaceDownloadedFile(at: files[0], to: directory.appendingPathComponent(videoFileName))
            if let audioFileName {
                try replaceDownloadedFile(at: files[1], to: directory.appendingPathComponent(audioFileName))
            }
            let index = OfflineMediaIndex(
                schemaVersion: 1,
                storageMode: storageMode,
                sourceType: metadata.sourceType,
                aid: metadata.aid,
                bvid: metadata.bvid,
                cid: metadata.cid,
                epID: metadata.epID,
                seasonID: metadata.seasonID,
                title: metadata.title,
                author: metadata.author,
                generatedAt: Date(),
                play: offline.play,
                videoFileName: videoFileName,
                audioFileName: audioFileName,
                danmakuFileName: danmakuFileName
            )
            try writeIndex(index, to: directory)

            _ = await snapshot
            _ = try? await danmakuResult
            try Task.checkCancellation()
            if let latest = entries.first(where: { $0.id == metadata.id }) {
                metadata.danmakuStatus = latest.danmakuStatus
                metadata.downloadedBytes = latest.downloadedBytes
                metadata.totalBytes = latest.totalBytes
            }
            metadata.status = .completed
            metadata.progress = 1
            metadata.downloadSpeedBytesPerSecond = 0
            metadata.downloadProgressNote = nil
            metadata.errorMessage = nil
            metadata.updatedAt = Date()
            upsert(metadata)
            writeMetadata(metadata, to: directory)
            if AppSettings.shared.sponsorBlockEnabled {
                let key = SponsorVideoKey(bvid: metadata.bvid, cid: metadata.cid)
                let server = AppSettings.shared.sponsorServer
                let repository = SponsorBlockRepository.forServer(server)
                // Community annotations are optional; their service must not
                // hold up completion or turn a successful download into failure.
                Task {
                    guard key.isValid else { return }
                    if let cached = await repository.cached(key), cached.isFresh(at: Date()) {
                        guard AppSettings.shared.sponsorServer == server else { return }
                        await repository.pin(cached, to: directory)
                    } else if let snapshot = try? await repository.refresh(key) {
                        guard AppSettings.shared.sponsorServer == server else { return }
                        await repository.pin(snapshot, to: directory)
                    }
                }
            }
            try? fileManager.removeItem(at: workDir)
            AppLog.info("offline", "离线缓存完成", metadata: ["id": metadata.id, "storageMode": storageMode])
        } catch {
            // Pause and delete own the visible state. A replacement cannot
            // start until the cancelled generation has drained all writers.
            guard !Task.isCancelled else { return }
            if let latest = entries.first(where: { $0.id == metadata.id }) { metadata = latest }
            metadata.status = .failed
            metadata.errorMessage = error.localizedDescription
            metadata.downloadSpeedBytesPerSecond = 0
            metadata.updatedAt = Date()
            upsert(metadata)
            writeMetadata(metadata, to: directory)
            AppLog.error("offline", "离线缓存失败", error: error, metadata: ["id": metadata.id])
        }
    }

    private func scheduleDownloads() {
        while activeTasks.count < maxConcurrentDownloads, !pendingDownloads.isEmpty {
            let pending = pendingDownloads.removeFirst()
            activeTasks[pending.metadata.id] = Task { [weak self] in
                await self?.performDownload(
                    request: pending.request,
                    metadata: pending.metadata,
                    directory: pending.directory
                )
            }
            AppLog.info("offline", "离线任务开始", metadata: [
                "id": pending.metadata.id,
                "active": "\(activeTasks.count)",
                "pending": "\(pendingDownloads.count)",
            ])
        }
    }

    private func saveDanmaku(metadata: OfflineDownloadMetadata, directory: URL) async throws {
        guard metadata.cid > 0 else { return }
        do {
            ensureDirectory(directory)
            let duration = metadata.durationSec
            let track = try await CoreClient.shared.perform(priority: .utility) { core in
                try core.danmakuList(cid: metadata.cid, durationSec: duration)
            }
            try Task.checkCancellation()
            let archive = OfflineDanmakuArchive(
                schemaVersion: 1,
                cid: metadata.cid,
                durationSec: metadata.durationSec,
                generatedAt: Date(),
                items: track.items
            )
            let data = try JSONEncoder.offline.encode(archive)
            try data.write(to: directory.appendingPathComponent(danmakuFileName), options: [.atomic])
            update(id: metadata.id) {
                $0.danmakuStatus = .completed
                $0.updatedAt = Date()
            }
        } catch {
            try Task.checkCancellation()
            update(id: metadata.id) {
                $0.danmakuStatus = .failed
                $0.updatedAt = Date()
            }
            throw error
        }
    }

    private func update(id: String, mutate: (inout OfflineDownloadMetadata) -> Void) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        var item = entries[idx]
        mutate(&item)
        entries[idx] = item
        if let dir = library[id]?.directory {
            writeMetadata(item, to: dir)
        }
    }

    private func updateMemoryOnly(id: String, mutate: (inout OfflineDownloadMetadata) -> Void) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        var item = entries[idx]
        mutate(&item)
        entries[idx] = item
    }

    private func upsert(_ metadata: OfflineDownloadMetadata) {
        if let idx = entries.firstIndex(where: { $0.id == metadata.id }) {
            entries[idx] = metadata
        } else {
            entries.insert(metadata, at: 0)
        }
        entries.sort { $0.updatedAt > $1.updatedAt }
    }

    private func writeMetadata(_ metadata: OfflineDownloadMetadata, to directory: URL) {
        libraryRevision &+= 1
        entryRevisions[metadata.id] = UUID()
        do {
            ensureDirectory(directory)
            let data = try JSONEncoder.offline.encode(metadata)
            try data.write(to: directory.appendingPathComponent(metadataFileName), options: [.atomic])
            let standalone = metadata.storageMode != "bilibili_dash" && metadata.audioFileName?.isEmpty != false
            let video = directory.appendingPathComponent(metadata.videoFileName)
            let cover = directory.appendingPathComponent("cover.image")
            library[metadata.id] = OfflineLibraryRecord(metadata: metadata, directory: directory,
                index: library[metadata.id]?.index,
                videoURL: standalone && metadata.status == .completed ? video : nil,
                coverURL: metadata.status == .completed && fileManager.fileExists(atPath: cover.path) ? cover : nil,
                allDirectories: library[metadata.id]?.allDirectories ?? [directory])
        } catch {
            AppLog.error("offline", "写入离线 metadata 失败", error: error, metadata: ["id": metadata.id])
        }
    }

    private func applyDownloadProgress(id: String, progress: OfflineMediaDownloader.Progress) {
        guard !Task.isCancelled, progress.total > 0 else { return }
        updateMemoryOnly(id: id) {
            $0.progress = Double(progress.bytes) / Double(progress.total)
            $0.downloadedBytes = progress.bytes
            $0.totalBytes = progress.total
            $0.downloadSpeedBytesPerSecond = progress.speed
            $0.downloadProgressNote = "\(progress.concurrency) 路"
            $0.updatedAt = Date()
        }
    }

    private func ensureDirectory(_ url: URL) {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if !isDirectory.boolValue {
                try? fileManager.removeItem(at: url)
                try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            }
        } else {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    private func replaceDownloadedFile(at source: URL, to destination: URL) throws {
        ensureDirectory(destination.deletingLastPathComponent())
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: source)
        } else {
            try fileManager.moveItem(at: source, to: destination)
        }
    }

    private func writeIndex(_ index: OfflineMediaIndex, to directory: URL) throws {
        ensureDirectory(directory)
        let data = try JSONEncoder.offline.encode(index)
        try data.write(to: directory.appendingPathComponent(indexFileName), options: [.atomic])
        libraryRevision &+= 1
        if let id = library.first(where: { $0.value.directory == directory })?.key {
            entryRevisions[id] = UUID()
            library[id]?.index = index
        }
    }

    private func bestPlaybackMetadata(
        from matches: [OfflineDownloadMetadata],
        preferredQn: Int64,
        audioQn: Int64
    ) -> OfflineDownloadMetadata? {
        guard !matches.isEmpty else { return nil }
        return matches.sorted { lhs, rhs in
            let lhsExactVideo = preferredQn > 0 && lhs.qn == preferredQn
            let rhsExactVideo = preferredQn > 0 && rhs.qn == preferredQn
            if lhsExactVideo != rhsExactVideo { return lhsExactVideo }
            let lhsExactAudio = audioQn > 0 && lhs.audioQn == audioQn
            let rhsExactAudio = audioQn > 0 && rhs.audioQn == audioQn
            if lhsExactAudio != rhsExactAudio { return lhsExactAudio }
            if lhs.qn != rhs.qn { return lhs.qn > rhs.qn }
            if lhs.audioQn != rhs.audioQn { return lhs.audioQn > rhs.audioQn }
            return lhs.updatedAt > rhs.updatedAt
        }.first
    }

    private func entryDirectory(id: String, title: String) -> URL {
        library[id]?.directory ?? rootDirectory.appendingPathComponent("\(safeFileName(title))-\(id)", isDirectory: true)
    }

    private func matchingEntryDirectories(for id: String) -> [URL] {
        library[id]?.allDirectories ?? []
    }

    private func workDirectory(for id: String) -> URL {
        workRootDirectory.appendingPathComponent(id, isDirectory: true)
    }

    private func stableID(for item: FeedItemDTO, qn: Int64, audioQn: Int64) -> String {
        let media = item.isPGC ? "pgc-\(item.seasonID)-\(item.epID)" : "ugc-\(item.aid)-\(item.cid)"
        return "\(media)-q\(qn)-a\(audioQn)"
    }

    private func qualityLabel(for play: PlayUrlDTO) -> String {
        if let idx = play.acceptQuality.firstIndex(of: play.quality),
           play.acceptDescription.indices.contains(idx) {
            return play.acceptDescription[idx]
        }
        return play.quality > 0 ? "\(play.quality)P" : "自动"
    }

    private static func singleStreamFileName(for play: PlayUrlDTO) -> String {
        let ext = originalFileExtension(from: play.url, format: play.format)
        return "video.\(ext)"
    }

    private static func originalFileExtension(from rawURL: String, format: String) -> String {
        let allowed = Set(["mp4", "m4v", "mov", "flv", "m4s"])
        if let ext = URL(string: rawURL)?.pathExtension.lowercased(),
           allowed.contains(ext) {
            return ext
        }
        let lowerFormat = format.lowercased()
        if lowerFormat.contains("flv") { return "flv" }
        if lowerFormat.contains("m4s") { return "m4s" }
        if lowerFormat.contains("m4v") { return "m4v" }
        if lowerFormat.contains("mov") { return "mov" }
        return "mp4"
    }

    private func safeFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\?%*|\"<>:\n\r\t")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "未命名" : cleaned).prefix(60))
    }

    private func requestPhotoAddOnly() async -> PHAuthorizationStatus {
        await withCheckedContinuation { (cc: CheckedContinuation<PHAuthorizationStatus, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                cc.resume(returning: status)
            }
        }
    }

}

enum OfflineDownloadError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}

private extension JSONEncoder {
    static var offline: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var offline: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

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

private extension OfflineDownloadMetadata {
    var feedItem: FeedItemDTO {
        var item = FeedItemDTO(
            aid: aid,
            bvid: bvid,
            cid: cid,
            title: title,
            cover: cover,
            author: author,
            durationSec: durationSec,
            play: 0,
            danmaku: 0,
            epID: epID,
            seasonID: seasonID,
            isPGC: sourceType == "pgc"
        )
        item.offlineEntryID = id
        return item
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
