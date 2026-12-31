import SwiftUI
import Combine
import AVKit
import AVFoundation
import UIKit

func resolvePlayableItemIfNeeded(_ item: FeedItemDTO) async throws -> FeedItemDTO {
    guard !item.isPGC else { return item }
    guard item.cid <= 0 || item.aid <= 0 || item.linkSelection != nil else { return item }
    if let local = await OfflineDownloadService.shared.resolveLocalLink(item) { return local }
    let view = try await VideoDetailRepository.shared.overview(aid: item.aid, bvid: item.bvid)
    return try VideoLinkRequest.resolve(item, using: view)
}

@MainActor
final class PlayerViewModel: ObservableObject, PlayerSystemMediaSessionOwner {
    @Published var isLoading = true
    @Published var errorText: String?
    @Published private(set) var player: AVPlayer?
    /// Transport readiness. AVKit reports display readiness separately.
    @Published private(set) var isVideoReady = false
    @Published private(set) var playbackDuration: TimeInterval?
    @Published private(set) var isOverlayPresentationActive = false
    @Published private(set) var availableQualities: [(qn: Int64, label: String)] = []
    @Published var currentQn: Int64 = 0
    @Published private(set) var availableAudioQualities: [(qn: Int64, label: String)] = []
    @Published var currentAudioQn: Int64 = 0
    @Published private(set) var availableSubtitles: [VideoSubtitleDTO] = []
    @Published private(set) var hasSponsorSegments = false
    @Published private(set) var viewPoints: [VideoViewPointDTO] = []
    @Published private(set) var currentVideoSizeHint: CGSize?
    @Published private(set) var isTemporarySpeedBoostActive = false
    @Published private(set) var isPausedForDetailCollapse = false
    @Published private(set) var playbackCompletionSignal = 0
    @Published private(set) var isInteractiveVideo = false
    @Published private(set) var interactiveMediaRevision = 0
    private let holdSpeedRate: Float = 2.0
    private let transferMeter = PlayerTransferMeter()
    let loadingPresentation = PlayerLoadingPresentation()
    let frameDisplayState = PlayerFrameDisplayState()
    private var temporaryPlaybackRateOverride: Float?
    private var temporaryPlaybackRateRestore: Float?
    /// Resolved native player volume after combining the user's base
    /// attenuation with Bilibili's per-video loudness analysis.
    private var audioVolumeLinear: Float = 1.0
    private var baseAudioGainDb: Double = 0
    private var loudnessNormalizationEnabled = true
    private var activeLoudnessVolume: PlayUrlVolumeDTO?
    private var aid: Int64 = 0
    private var cid: Int64 = 0
    /// Public read-only accessors so views (e.g. the danmaku-send sheet)
    /// can grab the currently-playing identifiers without having to
    /// thread `(aid, cid)` through every state binding.
    var currentAid: Int64 { aid }
    var currentCid: Int64 { cid }
    private var loadGeneration: UInt64 = 0
    private let discoveryQn: Int64 = 120
    private let engine: PlaybackEngine = HLSProxyEngine.shared
    let pageCache = PlayerPageSessionCache()
    lazy var sponsorBlock = SponsorBlockPlaybackCoordinator(sessionID: sessionID)
    let interactiveVideo = InteractiveVideoCoordinator()
    let pictureInPicture = PlayerPictureInPictureCoordinator()
    private var activeInteractiveInfo: InteractiveVideoInfoDTO?
    private var sponsorAvailabilitySubscription: AnyCancellable?
    private var sponsorBindingTask: Task<Void, Never>?
    private var offlineRoute = false
    /// Server-recorded resume position for the *current* (aid,cid).
    /// Captured from `playurl.last_play_time_ms` and consumed once when
    /// the AVPlayerItem first reaches `.readyToPlay` so we don't fight
    /// AVPlayer's own initial seek behaviour.
    private var pendingResumeMs: Int64?
    private var pendingResumeIsLocal = false
    /// Snapshot of the current bvid so the heartbeat call carries the
    /// same identifier upstream PiliPlus uses (`bvid` for ugc).
    private var bvid: String = ""
    /// Periodic time observer token driving heartbeat reports.
    private var heartbeatObserverToken: Any?
    /// End-of-item observer token that sends the terminal heartbeat.
    private var heartbeatEndObserverToken: NSObjectProtocol?
    private var heartbeatPlayer: AVPlayer?
    private var heartbeatSession: PlayerHeartbeatSession?
    /// End-of-item observer token driving local completion behavior.
    private var playbackCompletionObserverToken: NSObjectProtocol?
    private var stalledPlaybackSubscription: AnyCancellable?
    private var networkPathSubscription: AnyCancellable?
    private var systemTimelineSubscription: AnyCancellable?
    private var itemStatusObservation: NSKeyValueObservation?
    private var durationObservation: NSKeyValueObservation?
    private var pendingArtwork: (itemID: ObjectIdentifier, metadata: [AVMetadataItem])?
    /// Snapshot of the most recent `load(...)` arguments, used by
    /// `reload()` to recover after the local proxy has been killed by
    /// iOS in the background.
    private var lastLoadedItem: FeedItemDTO?
    var presentationMediaLoadKey: String?
    private var lastPreferredQn: Int64 = 0
    private var lastPreferredAudioQn: Int64 = 0
    private var cdnSelection: String = MediaCDNService.auto.rawValue
    private var playbackCacheVariant: String = AppSettings.shared.playbackCacheVariantKey()
    private var playbackCodecPreference: String = "auto"
    private var currentVideoCodec: String = ""
    @Published private(set) var isCurrentSourceOffline = false
    @Published private(set) var localDirectory: URL?
    private var activeEntryID: String?
    private var rejectedEntries: Set<String> = []
    private var localProgressObserver: Any?
    private weak var localProgressPlayer: AVPlayer?
    private var localProgressKey: String?
    private var progressKey: String { "ibili.offline.resume.\(aid).\(cid)" }
    private var didAttemptAVCRecovery = false
    /// Number of automatic recovery attempts the view-model has issued
    /// for the current `(aid, cid)`. Reset to zero in `load(...)`.
    /// Cap of 1 keeps us from looping when the upstream playurl itself
    /// is genuinely broken.
    private var autoReloadAttempts: Int = 0
    /// qns that AVPlayer has refused for the current `(aid, cid)` since
    /// the last fresh `load(...)`. When an item fails playback we drop
    /// its qn into this set and reload at the next-highest available
    /// qn instead of looping on the same broken variant. Reset on a
    /// fresh load so a future video starts with a clean slate.
    private var blockedQns: Set<Int64> = []
    /// Preparation backing the currently visible player. Stored so a
    /// later low->high upgrade can release the old proxy token without
    /// tearing down the newly-promoted stream.
    private var castSelection: Task<Void, Never>?
    private var activePreparation: EnginePreparation? {
        didSet { castSelection?.cancel() }
    }
    private let sessionID: PlayerSessionID
    private var behaviorState = PlayerSessionBehaviorState()
    private var playbackIntentRevision = UUID()
    private var playerTimeControlObservation: PlayerTimeControlObservation?
    private var isPlaybackCompleted = false
    private var settlingCompletion = false
    private var loadStart: TimeInterval?
    private var waitStart: TimeInterval?

    func firstFrameReady(_ item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        frameDisplayState.didRenderFrame()
        if player?.timeControlStatus != .waitingToPlayAtSpecifiedRate {
            loadingPresentation.stop()
        }
        guard let loadStart else { return }
        self.loadStart = nil
        AppLog.info("player", "首帧可显示", metadata: [
            "firstFrameMs": String(Int((CACurrentMediaTime() - loadStart) * 1000)),
            "source": isCurrentSourceOffline ? "local" : "remote",
            "qn": String(currentQn), "cid": String(cid)
        ])
    }
    private var isRecoveringPlaybackFromPageCache = false
    private var transientPauseSuppressionDeadline = Date.distantPast
    private var transientPauseSuppressionContext: PlayerTransientPauseSuppressionContext?
    private var pausedForDetailCollapseConfirmationWork: DispatchWorkItem?
    private var isClosing = false
    private var dismissedIntoPictureInPicture = false
    private var transferringCast = false
    // Keep a new AVKit surface away from a player while the media service
    // inspects its initial item. In-place quality changes keep the surface.
    private weak var pendingStartItem: AVPlayerItem?
    var isPreparingInitialItem: Bool { pendingStartItem != nil }
    // Replacing the source on a healthy transport must not remove the
    // existing AVKit controller while the new item is being inspected.
    private weak var recoveryItem: AVPlayerItem?
    private var recoveryReadinessTimeout: Task<Void, Never>?
    var canMountPlayer: Bool { pendingStartItem == nil || pendingStartItem === recoveryItem }
    private weak var verifyOnResumeItem: AVPlayerItem?
    private weak var queuedDisplayCheck: AVPlayerItem?
    private var dismissalFadeTask: Task<Void, Never>?
    private var audioVolumeRampTask: Task<Void, Never>?
    private var foregroundRecoveryTask: Task<Void, Never>?
    private var playbackStallTask: Task<Void, Never>?
    private var networkRecoveryPending = false
    private var lastAutomaticRecoveryAt: TimeInterval = 0

    init(sessionID: PlayerSessionID = PlayerSessionID(), initialPlayer: AVPlayer? = nil) {
        self.sessionID = sessionID
        pictureInPicture.onCastingChanged = { [weak self] in self?.refreshCastDanmaku() }
        pictureInPicture.castTitle = { [weak self] in self?.lastLoadedItem?.title ?? "" }
        pictureInPicture.onCastPlayback = { [weak self] playing in
            self?.handleRemotePlaybackIntent(playing ? .play : .pause)
        }
        pictureInPicture.onCastSeek = { [weak self] interval in
            guard let self, let current = self.player?.currentTime().seconds, current.isFinite else { return }
            _ = self.handleRemoteSeek(to: max(0, current + interval.seconds))
        }
        networkPathSubscription = NotificationCenter.default.publisher(
            for: MediaNetwork.pathDidChangeNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.requestNetworkPathRecovery(trigger: "network-path-restored")
            }
        }
        if let initialPlayer {
            configureExternalPlayback(for: initialPlayer)
            setPlayer(initialPlayer)
        }
        // Only content availability belongs to the page's toolbar. Skip
        // notices and their countdown remain observed inside the AVKit badge.
        sponsorAvailabilitySubscription = sponsorBlock.$segments
            .map { !$0.isEmpty }
            .removeDuplicates()
            .sink { [weak self] in self?.hasSponsorSegments = $0 }
        interactiveVideo.transition = { [weak self] cid, resumeMs in
            guard let self else { return false }
            return try await self.switchInteractiveSegment(cid: cid, resumePositionMs: resumeMs)
        }
        interactiveVideo.seek = { [weak self] seconds in
            guard let self, let player = self.player, let item = player.currentItem,
                  seconds <= (self.playbackDuration ?? item.duration.seconds) else { return false }
            let finished = await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                                             toleranceBefore: .zero, toleranceAfter: .zero)
            return finished && self.player === player && player.currentItem === item && !self.isClosing
        }
        interactiveVideo.gateChanged = { [weak self] in self?.applyPlaybackIntent() }
        interactiveVideo.refreshInfo = { [weak self] in
            guard let self, !self.isClosing else { throw CancellationError() }
            let generation = self.loadGeneration, aid = self.aid, bvid = self.bvid, cid = self.cid
            let info = try await CoreClient.shared.perform {
                try $0.interactiveVideoInfo(aid: aid, bvid: bvid, cid: cid)
            }
            guard self.isCurrentLoad(generation, aid: aid, cid: cid), !Task.isCancelled else { throw CancellationError() }
            guard let info else { throw InteractiveVideoCoordinator.StoryError("未能获取互动剧情信息，请重试") }
            self.activeInteractiveInfo = info
            return info
        }
    }

    deinit {
        MainActor.assumeIsolated {
            PlayerPlaybackCoordinator.shared.unregister(self)
            PlayerNowPlayingCoordinator.shared.unregister(self)
            PlayerAudioSessionCoordinator.shared.setSessionNeeded(false, by: self)
            clearTransientPauseSuppression()
            clearPausedForDetailCollapse()
            dismissalFadeTask?.cancel()
            audioVolumeRampTask?.cancel()
            foregroundRecoveryTask?.cancel()
            recoveryReadinessTimeout?.cancel()
            playbackStallTask?.cancel()
            loadingPresentation.stop()
            networkPathSubscription = nil
            stalledPlaybackSubscription = nil
            stopHeartbeat()
            sponsorBindingTask?.cancel()
            sponsorBlock.detach()
            interactiveVideo.reset()
            clearPlaybackCompletionObserver()
            itemStatusObservation = nil
            MediaNetwork.shared.waiting(sessionID, false)
            playerTimeControlObservation?.invalidate()
            playerTimeControlObservation = nil
            if let player {
                if player.rate != 0 || player.timeControlStatus != .paused { player.pause() }
                player.replaceCurrentItem(with: nil)
            }
            activePreparation?.release()
            activePreparation = nil
        }
    }

    private func playbackDebugMetadata(for targetPlayer: AVPlayer? = nil,
                                      extra: [String: String] = [:]) -> [String: String] {
        let player = targetPlayer ?? self.player
        let suppressionRemainingMs = max(0, Int(transientPauseSuppressionDeadline.timeIntervalSinceNow * 1000))
        var metadata = behaviorState.debugMetadata
        metadata["aid"] = String(aid)
        metadata["cid"] = String(cid)
        metadata["sessionID"] = sessionID.uuidString
        metadata["timeControlStatus"] = player.map { timeControlStatusDescription($0.timeControlStatus) } ?? "nil"
        metadata["externalPlayback"] = String(pictureInPicture.isCasting)
        metadata["playerRate"] = player.map { String($0.rate) } ?? "nil"
        metadata["playerDefaultRate"] = player.map { String($0.defaultRate) } ?? "nil"
        metadata["desiredPlaybackRate"] = String(desiredPlaybackRate)
        metadata["transientPauseSuppressionContext"] = transientPauseSuppressionContext?.rawValue ?? "nil"
        metadata["transientPauseSuppressionActive"] = String(Date() < transientPauseSuppressionDeadline)
        metadata["transientPauseSuppressionRemainingMs"] = String(suppressionRemainingMs)
        for (key, value) in extra {
            metadata[key] = value
        }
        return metadata
    }

    private func playerSessionEventDescription(_ event: PlayerSessionEvent) -> String {
        switch event {
        case .interfaceActivated:
            return "interfaceActivated"
        case .interfaceDeactivated:
            return "interfaceDeactivated"
        case .interfaceDidAppear:
            return "interfaceDidAppear"
        case .pictureInPictureWillStop:
            return "pictureInPictureWillStop"
        case .pictureInPictureTransition(let transition):
            switch transition {
            case .started:
                return "pictureInPictureStarted"
            case .stopped(let reason):
                return "pictureInPictureStopped(\(reason.rawValue))"
            }
        case .systemTransitionChanged(let isActive):
            return "systemTransitionChanged(\(isActive))"
        case .playbackIntentChanged(let intent):
            return "playbackIntentChanged(\(intent.rawValue))"
        case .prepareAutoplayForMediaReplacement:
            return "prepareAutoplayForMediaReplacement"
        case .suppressNextObservedIntent(let intent):
            return "suppressNextObservedIntent(\(intent.rawValue))"
        case .observedTimeControlStatus(let status):
            return "observedTimeControlStatus(\(timeControlStatusDescription(status)))"
        }
    }

    func load(
        item: FeedItemDTO,
        preferredQn: Int64,
        preferredAudioQn: Int64 = 0,
        cdnSelection: String = MediaCDNService.auto.rawValue,
        cacheVariant: String = MediaCDNService.auto.rawValue,
        offlineOnly: Bool = false
    ) async {
        guard !isClosing, !Task.isCancelled else { return }
        let requestTime = CACurrentMediaTime()
        // Some entry points (notably the search results grid) hand us
        // a `FeedItemDTO` with `cid == 0` because the upstream
        // search-by-type endpoint omits cids. Resolve it via the view
        // API before doing anything player-related — otherwise both
        // the web and TV playurl calls hit "请求错误 / 啥都木有".
        var item = item
        if !offlineOnly {
            do {
                item = try await resolvePlayableItemIfNeeded(item)
            } catch {
                guard !isClosing, !Task.isCancelled else { return }
                isLoading = false
                errorText = "无法解析视频信息: \((error as NSError).localizedDescription)"
                return
            }
        }
        guard !isClosing, !Task.isCancelled else { return }
        if let player, aid == item.aid, cid == item.cid, offlineRoute == offlineOnly,
           lastLoadedItem?.offlineEntryID == item.offlineEntryID {
            if let resume = item.resumePositionMs, resume != lastLoadedItem?.resumePositionMs {
                lastLoadedItem = item
                pendingResumeMs = max(0, resume)
                pendingResumeIsLocal = false
                if isVideoReady, let playerItem = player.currentItem {
                    _ = await applyPendingResume(to: player, item: playerItem, generation: loadGeneration)
                }
            }
            AppLog.debug("player", "跳过重复播放器加载", metadata: [
                "aid": String(item.aid),
                "cid": String(item.cid),
            ])
            return
        }
        loadStart = requestTime
        waitStart = nil
        let startedAt = CFAbsoluteTimeGetCurrent()
        loadGeneration &+= 1
        let generation = loadGeneration
        // Treat a `reload()` of the same video (which zeroes aid/cid)
        // as the same load context so we keep the blocked-qn set; only
        // a fresh navigation to a different (aid,cid) wipes it.
        let previousItem = lastLoadedItem
        let isSameVideo = previousItem?.aid == item.aid && previousItem?.cid == item.cid
            && previousItem?.offlineEntryID == item.offlineEntryID && offlineRoute == offlineOnly
        let isPartSwitch = PlayerResumePolicy.isPartSwitch(from: previousItem, to: item)
        // Flush the outgoing playhead before publishing the next media identity.
        stopHeartbeat()
        aid = item.aid
        cid = item.cid
        bvid = item.bvid
        lastLoadedItem = item
        offlineRoute = offlineOnly
        lastPreferredQn = preferredQn
        let requestedAudioQn = max(0, preferredAudioQn)
        lastPreferredAudioQn = requestedAudioQn
        self.cdnSelection = cdnSelection
        playbackCacheVariant = cacheVariant
        autoReloadAttempts = 0
        if !isSameVideo {
            resetMedia(for: item, isPartSwitch: isPartSwitch)
        }
        isPlaybackCompleted = false
        currentAudioQn = requestedAudioQn
        isLoading = true
        errorText = nil
        isVideoReady = false
        beginLoadingPresentation()
        isPausedForDetailCollapse = false
        availableSubtitles = []
        viewPoints = []
        itemStatusObservation = nil
        AppLog.info("player", "开始加载播放器", metadata: [
            "aid": String(item.aid),
            "cid": String(item.cid),
            "preferredQn": String(preferredQn),
            "preferredAudioQn": String(requestedAudioQn),
            "cdn": cdnSelection,
            "offlineOnly": String(offlineOnly),
        ])
        let context = LoadContext(item: item, generation: generation, startedAt: startedAt,
                                  previous: previousItem, isSameVideo: isSameVideo,
                                  preferredQn: preferredQn, audioQn: requestedAudioQn)
        do {
            if try await loadCachedVersion(context, exactEntry: offlineOnly) { return }
            guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
            if offlineOnly { throw OfflineDownloadError.message("离线文件不可用或已损坏") }
            try await loadOnline(context)
        } catch {
            guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
            loadingPresentation.stop()
            errorText = error.localizedDescription
            AppLog.error("player", "播放器加载失败", error: error, metadata: [
                "aid": String(item.aid),
                "cid": String(item.cid),
            ])
        }
        if isCurrentLoad(generation, aid: item.aid, cid: item.cid) {
            isLoading = false
        }
    }

    /// Immutable across awaits. The page may be reused for a new part while
    /// an earlier version or a network request is still being prepared.
    private struct LoadContext {
        let item: FeedItemDTO
        let generation: UInt64
        let startedAt: CFTimeInterval
        let previous: FeedItemDTO?
        let isSameVideo: Bool
        let preferredQn: Int64
        let audioQn: Int64
    }

    private func resetMedia(for item: FeedItemDTO, isPartSwitch: Bool) {
        rejectedEntries.removeAll()
        activeEntryID = nil
        localDirectory = nil
        blockedQns.removeAll()
        playbackCodecPreference = "auto"
        currentVideoCodec = ""
        isCurrentSourceOffline = false
        didAttemptAVCRecovery = false
        pageCache.clearMediaData()
        // Switching to a different video/part inside the same
        // route should always auto-play the replacement source.
        // Do this before we tear the old player down so the audio
        // session stays claimed across the hand-off and stale
        // `.paused` callbacks from the outgoing player cannot
        // permanently flip the new source into a non-playing
        // intent.
        handle(.prepareAutoplayForMediaReplacement)
        PlayerAudioSessionCoordinator.shared.setSessionNeeded(shouldHoldAudioSession, by: self)
        // Replacing the media inside the same player route (分 P /
        // 合集切换 uses `replaceCurrent`) must tear the outgoing
        // source down immediately. Otherwise the old AVPlayerItem
        // keeps its audio/render pipeline alive while we fetch and
        // prepare the next source, producing overlapping audio.
        // Keep the logical playback intent as `.play` so the audio
        // session stays claimed throughout the hand-off.
        resetCurrentPlaybackForMediaSwitch()
        interactiveVideo.reset()
        activeInteractiveInfo = nil
        isInteractiveVideo = false
        pendingResumeMs = item.resumePositionMs.map { max(0, $0) }
        pendingResumeIsLocal = false
        if isPartSwitch, pendingResumeMs == nil {
            pendingResumeMs = 0
        }
        currentVideoSizeHint = videoSizeHint(from: item.dimension)
    }

    private func loadCachedVersion(_ context: LoadContext, exactEntry: Bool) async throws -> Bool {
        let item = context.item
        let generation = context.generation
        while let offline = await OfflineDownloadService.shared.playbackSource(
            for: item, preferredQn: context.preferredQn, audioQn: context.audioQn,
            excluding: rejectedEntries, exactEntry: exactEntry
        ) {
            guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { throw CancellationError() }
            do {
                activeEntryID = offline.metadata.id
                localDirectory = offline.directory
                if pendingResumeMs == nil {
                    pendingResumeMs = (UserDefaults.standard.object(forKey: progressKey) as? NSNumber)?.int64Value
                }
                try await loadOfflineSource(offline, item: item, generation: generation, startedAt: context.startedAt)
                if isCurrentLoad(generation, aid: item.aid, cid: item.cid) { isLoading = false }
                return true
            } catch {
                guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { throw CancellationError() }
                rejectLocalSource()
                AppLog.warning("player", "本地媒体无法解析，尝试其他可用版本")
            }
        }
        return false
    }

    private func loadOnline(_ context: LoadContext) async throws {
        let item = context.item
        let generation = context.generation
        let preferredQn = context.preferredQn
        let requestedAudioQn = context.audioQn
        let discoveryQnTarget = max(preferredQn, discoveryQn)
        let initial = try await fetchPlayUrl(for: item, qn: discoveryQnTarget, audioQn: requestedAudioQn)
        guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
        let qualities = normalizedQualities(from: initial)
        let targetQn = resolveTargetQn(preferredQn: preferredQn, qualities: qualities, fallback: initial.quality)
        let info: PlayUrlDTO
        if let selected = initial.selecting(targetQn) {
            // The narrowed track carries only its own URLs.
            if selected.quality != initial.quality {
                pageCache.storePlayURL(initial, variant: playURLCacheVariant())
            }
            info = selected
        } else {
            info = try await fetchPlayUrl(for: item, qn: targetQn, audioQn: requestedAudioQn)
        }
        guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
        let selectedQualities = normalizedQualities(from: info)
        let finalQualities = selectedQualities.isEmpty ? qualities : selectedQualities
        self.availableQualities = finalQualities
        rememberPlayURL(info)
        self.availableAudioQualities = normalizedAudioQualities(from: info)
        self.currentAudioQn = info.audioQuality
        // Capture server-recorded resume position. Treated as a
        // single-shot — `observeItemStatus` consumes it on the
        // first `.readyToPlay`, then clears the field so future
        // quality switches don't re-seek backward.
        //
        // `lastPlayTimeMs` is aid-level: the server reports the most
        // recent position across ALL parts, with `lastPlayCid`
        // identifying which part it belongs to. Only honor it when
        // it belongs to the part we are loading, otherwise switching
        // 分P would inherit another part's progress.
        if !context.isSameVideo {
            self.pendingResumeMs = PlayerResumePolicy.initialResumeMilliseconds(
                previous: context.previous,
                next: item,
                explicitMilliseconds: item.resumePositionMs,
                serverMilliseconds: info.lastPlayTimeMs,
                serverCid: info.lastPlayCid
            )
        }

        let prep = try await prepareMedia(info, start: nil)
        guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else {
            prep.release()
            AppLog.debug("player", "丢弃过期播放器加载结果", metadata: [
                "aid": String(item.aid),
                "cid": String(item.cid),
            ])
            return
        }
        applyPresentationMetadata(to: prep.item, for: item)
        rememberActivePlayURL(info)
        self.currentQn = info.quality
        installPreparedPlayback(prep)
        let startupMs = Int((CFAbsoluteTimeGetCurrent() - context.startedAt) * 1000)
        var meta = prep.logSummary
        meta["aid"] = String(item.aid)
        meta["cid"] = String(item.cid)
        meta["quality"] = String(info.quality)
        meta["available"] = finalQualities.map { String($0.qn) }.joined(separator: ",")
        meta["streamType"] = info.streamType
        meta["videoCodec"] = info.videoCodec.isEmpty ? "-" : info.videoCodec
        meta["audioCodec"] = info.audioCodec.isEmpty ? "-" : info.audioCodec
        meta["audioQuality"] = String(info.audioQuality)
        meta["audioQualityLabel"] = info.audioQualityLabel.isEmpty ? "-" : info.audioQualityLabel
        meta["availableAudio"] = availableAudioQualities.map { String($0.qn) }.joined(separator: ",")
        meta["separateAudio"] = info.audioUrl == nil ? "false" : "true"
        meta["prepMs"] = String(prep.totalElapsedMs)
        meta["startupMs"] = String(startupMs)
        AppLog.info("player", "播放器已就绪", metadata: meta)
        if let msg = info.debugMessage {
            AppLog.warning("player", "core 返回调试信息", metadata: ["detail": msg])
        }
    }

    /// Re-runs `load(...)` for the most recently loaded item after an
    /// automatic playback recovery decides the current source is unusable.
    func reload(trigger: String = "automatic-recovery") async {
        guard !isClosing, let item = lastLoadedItem else { return }
        // Item failures can arrive after AVPlayer has stopped advancing. Save
        // the last known playhead before retiring the failed item.
        let resumeAt = currentPlaybackTimeForRecovery().seconds
        if !isPlaybackCompleted, resumeAt.isFinite, resumeAt >= 0 {
            pendingResumeMs = Int64(resumeAt * 1000)
            pendingResumeIsLocal = true
        }
        AppLog.info("player", "重新加载播放源", metadata: [
            "aid": String(item.aid),
            "cid": String(item.cid),
            "trigger": trigger,
        ])
        // Force `load` past its idempotency check by clearing the
        // currently-loaded coordinates and tearing down the player.
        let priorAttempts = autoReloadAttempts
        let playbackRate = temporaryPlaybackRateRestore ?? basePlaybackRate
        stopHeartbeat()
        clearPlaybackCompletionObserver()
        suppressNextObservedPlaybackIntent(.pause)
        itemStatusObservation = nil
        if let player {
            player.pause()
            endTemporarySpeedBoost(on: player)
            clearPlaybackCompletionObserver()
            frameDisplayState.prepareForReplacement()
            player.replaceCurrentItem(with: nil)
        }
        setPlayer(nil)
        activePreparation?.release()
        activePreparation = nil
        aid = 0; cid = 0
        await load(item: item,
               preferredQn: lastPreferredQn,
               preferredAudioQn: lastPreferredAudioQn,
               cdnSelection: cdnSelection,
               cacheVariant: playbackCacheVariant,
               offlineOnly: offlineRoute)
        guard !isClosing else { return }
        if lastLoadedItem?.aid == item.aid, lastLoadedItem?.cid == item.cid {
            player?.setUserPlaybackRate(playbackRate)
        }
        // `load(...)` zeroes the counter; preserve our caller's tally
        // so a chain of failed reloads cannot loop indefinitely.
        autoReloadAttempts = max(autoReloadAttempts, priorAttempts)
    }

    /// Whether the engine still owns a live proxy stream. False after
    /// iOS suspends the app long enough to kill the listener.
    private func isEngineAlive() async -> Bool {
        guard let item = player?.currentItem else { return false }
        return await HLSProxyEngine.shared.isAlive(for: item)
    }

    func handle(_ event: PlayerSessionEvent) {
        guard !isClosing || event == .interfaceDeactivated || event.isPictureInPictureStop else { return }
        defer {
            sponsorBlock.playbackStateChanged(allowed: canUseSponsorTimeline)
            interactiveVideo.playbackStateChanged(allowed: canUseInteractiveTimeline, presentationAllowed: canShowInteractivePrompt)
        }
        switch event {
        case .interfaceActivated:
            dismissedIntoPictureInPicture = false
            PlayerPlaybackCoordinator.shared.activate(self)
            PlayerNowPlayingCoordinator.shared.activate(self)
        case .pictureInPictureTransition(let transition):
            if transition.isActive {
                endTemporarySpeedBoost()
                PlayerPlaybackCoordinator.shared.activate(self)
                PlayerNowPlayingCoordinator.shared.activate(self)
            }
        case .systemTransitionChanged, .interfaceDidAppear, .pictureInPictureWillStop:
            break
        case .playbackIntentChanged(.pause):
            playbackIntentRevision = UUID()
            endTemporarySpeedBoost()
        case .observedTimeControlStatus(.paused):
            endTemporarySpeedBoost()
        case .playbackIntentChanged(.play):
            playbackIntentRevision = UUID()
        case .interfaceDeactivated,
             .prepareAutoplayForMediaReplacement,
             .suppressNextObservedIntent,
             .observedTimeControlStatus:
            break
        }

        let eventDescription = playerSessionEventDescription(event)
        let previousIntent = behaviorState.intent
        let applied = behaviorState.apply(event)
        if behaviorState.intent != previousIntent { playbackIntentRevision = UUID() }
        if applied || AppDiagnostics.verbosePlayerStateLoggingEnabled {
            AppLog.debug("player", applied ? "播放器会话事件已应用" : "播放器会话事件被忽略", metadata: playbackDebugMetadata(extra: [
                "event": eventDescription,
                "applied": String(applied),
            ]))
        }
        guard applied else { return }
        let overlaysActive = behaviorState.interfaceIsActive && !behaviorState.pictureInPictureIsActive
        if isOverlayPresentationActive != overlaysActive { isOverlayPresentationActive = overlaysActive }

        switch event {
        case .interfaceActivated, .interfaceDeactivated, .interfaceDidAppear,
             .pictureInPictureTransition, .playbackIntentChanged:
            // Pause the outgoing item before withdrawing AirPlay. On return
            // restore eligibility before applying the preserved play intent.
            let ownsRoute = shouldOwnExternalPlayback
            if ownsRoute { setExternalPlaybackAllowed(true) }
            applyPlaybackIntent()
            if !ownsRoute { setExternalPlaybackAllowed(false) }
            if case .interfaceActivated = event { applyPendingArtworkIfNeeded() }
            PlayerNowPlayingCoordinator.shared.refresh(for: self)
        case .systemTransitionChanged(let isActive):
            if !isActive {
                applyPlaybackIntent()
                PlayerNowPlayingCoordinator.shared.refresh(for: self)
            }
        case .observedTimeControlStatus:
            PlayerAudioSessionCoordinator.shared.setSessionNeeded(shouldHoldAudioSession, by: self)
            PlayerNowPlayingCoordinator.shared.refresh(for: self)
        case .prepareAutoplayForMediaReplacement, .suppressNextObservedIntent, .pictureInPictureWillStop:
            break
        }
    }

    private func artwork(for item: FeedItemDTO) -> String {
        if offlineRoute { return localDirectory?.appendingPathComponent("cover.image").absoluteString ?? "" }
        return BiliImageURL.resized(item.cover, pointSize: CGSize(width: 320, height: 320), quality: 90)
    }

    var nowPlayingMetadata: PlayerNowPlayingMetadata? {
        guard let item = lastLoadedItem else { return nil }
        // The archive duration may include other parts. System scrubbing
        // must use the timeline of the actual player item once it is ready.
        return PlayerNowPlayingMetadata(
            title: item.title,
            artist: item.author,
            artworkURL: artwork(for: item),
            duration: playbackDuration ?? (item.durationSec > 0 ? TimeInterval(item.durationSec) : nil)
        )
    }

    var currentFeedItem: FeedItemDTO? {
        lastLoadedItem
    }

    var currentSeasonID: Int64 {
        lastLoadedItem?.seasonID ?? 0
    }

    var currentEpisodeID: Int64 {
        lastLoadedItem?.epID ?? 0
    }

    var currentSessionID: PlayerSessionID {
        sessionID
    }

    func configureSponsorBlock() {
        // A sponsor seek can cross a required story decision. Interactive
        // playback owns this timeline, so ordinary skip automation stays off.
        guard !isInteractiveVideo else {
            sponsorBindingTask?.cancel(); sponsorBlock.detach(); return
        }
        sponsorBlock.configure(AppSettings.shared.sponsorConfiguration)
        guard !isClosing, isVideoReady, let player, let playerItem = player.currentItem else { return }
        sponsorBindingTask?.cancel()
        let key = SponsorVideoKey(bvid: bvid, cid: cid)
        sponsorBindingTask = Task { [weak self, weak player, weak playerItem] in
            let directories = await OfflineDownloadService.shared.sponsorDirectories(for: key)
            guard !Task.isCancelled, let self, let player, let playerItem,
                  !self.isClosing, self.player === player, player.currentItem === playerItem,
                  self.bvid == key.bvid, self.cid == key.cid else { return }
            self.sponsorBlock.bind(player: player, item: playerItem, key: key,
                                   offlineOnly: self.offlineRoute, offlineDirectories: directories,
                                   configuration: AppSettings.shared.sponsorConfiguration,
                                   playbackAllowed: self.canUseSponsorTimeline)
        }
    }

    private var canUseSponsorTimeline: Bool {
        !isClosing && behaviorState.hasPlaybackFocus && behaviorState.isInterfacePresentingPlayer
    }

    private var canUseInteractiveTimeline: Bool {
        canUseSponsorTimeline && !behaviorState.systemTransitionIsActive
    }

    private var canShowInteractivePrompt: Bool {
        !isClosing && behaviorState.canPresentFloatingPlayerUI
    }

    func activateInterfaceIfForeground() {
        guard PlayerRuntimeCoordinator.shared.isForeground(routeID: sessionID) else {
            handle(.interfaceDeactivated)
            return
        }
        guard !behaviorState.interfaceIsActive else { return }
        handle(.interfaceActivated)
        if isVideoReady, player?.currentItem != nil {
            // A page retained below another route may have missed the unlock.
            requestSystemTransitionRecovery(inactiveDuration: 0, presentationNeedsRecovery: false)
        }
    }

    var shouldExposeSystemMediaSession: Bool {
        guard player != nil, lastLoadedItem != nil else { return false }
        if behaviorState.isInterfacePresentingPlayer {
            return true
        }
        return !isPlaybackCompleted
    }

    var systemMediaSessionDebugMetadata: [String: String] {
        [
            "aid": String(currentAid),
            "cid": String(currentCid),
            "hasPlayer": String(player != nil),
            "isPresentationActive": String(behaviorState.isInterfacePresentingPlayer),
            "isPlaybackCompleted": String(isPlaybackCompleted),
            "playbackRate": String(systemMediaPlaybackRate),
        ]
    }

    var currentElapsedPlaybackTime: TimeInterval? {
        guard !isClosing else { return nil }
        guard let seconds = player?.currentTime().seconds,
              seconds.isFinite,
              seconds >= 0 else {
            return nil
        }
        return seconds
    }

    var systemMediaPlaybackRate: Float {
        guard !isClosing else { return 0 }
        guard let player else { return 0 }
        return player.timeControlStatus == .playing ? max(0, player.rate) : 0
    }

    var systemMediaDefaultRate: Float {
        player?.preferredPlaybackRate ?? 1
    }

    var shouldResumePlaybackAfterNativeFullscreenExit: Bool {
        shouldHoldAudioSession
    }

    func refreshSystemMediaSession() {
        guard !isClosing else { return }
        PlayerNowPlayingCoordinator.shared.refresh(for: self)
    }

    private var canChangeSystemTimeline: Bool {
        !isClosing && !settlingCompletion && behaviorState.hasPlaybackFocus && isVideoReady
            && !interactiveVideo.isBlocking && player?.currentItem?.status == .readyToPlay
    }

    func handleRemoteSeek(to seconds: TimeInterval) -> Bool {
        guard canChangeSystemTimeline, let player, let item = player.currentItem,
              let playbackDuration, seconds.isFinite, seconds >= 0, seconds <= playbackDuration else { return false }
        sponsorBlock.userWillSeek(to: seconds)
        if pictureInPicture.isCasting, reanchorCastPlayback(to: seconds, player: player, item: item) {
            return true
        }
        // Leave playback intent untouched, including a paused seek away from EOF.
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player, weak item] finished in
            Task { @MainActor in
                guard finished, let self, !self.isClosing, let player, let item,
                      self.player === player, player.currentItem === item else { return }
                if player.currentTime().seconds < playbackDuration { self.isPlaybackCompleted = false }
                self.refreshSystemMediaSession()
            }
        }
        return true
    }

    /// Some AirPlay receivers accept the play command but ignore a later
    /// AVPlayer seek. Replacing the proxy item with an HLS `EXT-X-START`
    /// anchor makes the receiver tune in at the requested position using the
    /// standard VOD playlist mechanism. Apple receivers still use the same
    /// AVPlayer route and receive the identical item replacement.
    private func reanchorCastPlayback(to seconds: TimeInterval, player: AVPlayer, item: AVPlayerItem) -> Bool {
        guard let asset = item.asset as? AVURLAsset else { return false }
        var components = URLComponents(url: asset.url, resolvingAgainstBaseURL: false)
        guard components?.path.hasSuffix("/master.m3u8") == true else { return false }
        var queryItems = (components?.queryItems ?? []).filter { $0.name != "start" }
        queryItems.append(URLQueryItem(name: "start", value: String(format: "%.3f", seconds)))
        components?.queryItems = queryItems
        guard let url = components?.url else { return false }

        let replacement = AVPlayerItem(url: url)
        replacement.audioTimePitchAlgorithm = item.audioTimePitchAlgorithm
        replacement.preferredForwardBufferDuration = item.preferredForwardBufferDuration
        if let loaded = lastLoadedItem { applyPresentationMetadata(to: replacement, for: loaded) }
        itemStatusObservation = nil
        pendingStartItem = replacement
        isVideoReady = false
        frameDisplayState.prepareForReplacement()
        beginLoadingPresentation()
        player.replaceCurrentItem(with: replacement)
        observePlaybackCompletion(for: player)
        observeItemStatus(replacement, generation: loadGeneration)
        AppLog.debug("player", "投屏以 HLS 起播点重新定位", metadata: [
            "seconds": String(format: "%.3f", seconds),
            "receiverCompatible": "EXT-X-START",
        ])
        return true
    }

    func handleRemoteRate(_ rate: Float) -> Bool {
        guard canChangeSystemTimeline, let player, rate.isFinite, rate > 0 else { return false }
        if isTemporarySpeedBoostActive {
            // Releasing a held boost should restore the newly selected speed.
            temporaryPlaybackRateRestore = rate
        } else {
            player.setUserPlaybackRate(rate)
            refreshSystemMediaSession()
        }
        return true
    }

    func handleRemotePlaybackIntent(_ intent: PlayerIntent) {
        guard !isClosing else { return }
        switch intent {
        case .pause:
            handle(.playbackIntentChanged(.pause))
        case .play:
            Task { @MainActor in
                guard !self.isClosing else { return }
                if self.isPlaybackCompleted { self.restartCurrentItem(); return }
                self.handle(.playbackIntentChanged(.play))
                let generation = self.loadGeneration
                let alive = await self.isEngineAlive()
                guard !Task.isCancelled, !self.isClosing, self.loadGeneration == generation, !alive else { return }
                if await self.recoverPlaybackFromPageCacheIfPossible(trigger: "system-remote-play") {
                    return
                }
                await self.reload()
            }
        }
    }

    func pauseForPlaybackCompletion() {
        guard !isClosing else { return }
        guard !isPlaybackCompleted else { return }
        settlingCompletion = true
        defer {
            settlingCompletion = false
            // Completion is a definitive pause. The native pause callback is
            // intentionally ignored while `settlingCompletion` is true, so it
            // cannot arm the normal debounced pause observer. Mark the state
            // explicitly after the settling window to keep the detail scroll
            // collapse behavior consistent with a manual pause.
            markPausedForDetailCollapseAfterCompletion()
        }
        isPlaybackCompleted = true
        MediaNetwork.shared.waiting(sessionID, false)
        waitStart = nil
        // Stop transport before restoring the default rate. A live rate write
        // here can synchronously re-enter KVO as an apparent native replay.
        player?.pause()
        handle(.playbackIntentChanged(.pause))
        refreshSystemMediaSession()
    }

    private func markPausedForDetailCollapseAfterCompletion() {
        pausedForDetailCollapseConfirmationWork?.cancel()
        pausedForDetailCollapseConfirmationWork = nil
        if !isPausedForDetailCollapse {
            isPausedForDetailCollapse = true
        }
    }

    func restartCurrentItem() {
        guard !isClosing, let player, let item = player.currentItem else { return }
        let generation = loadGeneration
        isPlaybackCompleted = false
        Task { @MainActor in
            guard !self.isClosing, self.loadGeneration == generation,
                  self.player === player, player.currentItem === item else { return }
            self.armTransientPauseSuppression(for: .playbackLoopRestart)
            self.suppressNextObservedPlaybackIntent(.pause)
            let intentRevision = self.playbackIntentRevision
            let restartID = self.sponsorBlock.playbackWillRestart(player: player, item: item)
            let completed = await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !self.isClosing, self.loadGeneration == generation,
                  self.player === player, player.currentItem === item else { return }
            if let restartID { self.sponsorBlock.playbackDidRestart(restartID, completed: completed) }
            guard completed else { return }
            // A pause/play request made during the native seek is newer than
            // replay. Complete positioning without overwriting that intent.
            if self.playbackIntentRevision == intentRevision {
                self.handle(.playbackIntentChanged(.play))
            }
            self.applyPlaybackIntent(to: player)
            self.refreshSystemMediaSession()
        }
    }

    func beginSystemTransition() {
        guard !isClosing, !behaviorState.isSystemTransitionActive else { return }
        endTemporarySpeedBoost()
        handle(.systemTransitionChanged(true))
    }

    func completeSystemTransition() {
        guard !isClosing, behaviorState.isSystemTransitionActive else { return }
        // The state already preserves intent across transient system pauses.
        // Do not restore a snapshot: the user may have paused in PiP or via
        // the lock-screen controls since the scene left the foreground.
        handle(.systemTransitionChanged(false))
    }

    func requestSystemTransitionRecovery(inactiveDuration: TimeInterval, presentationNeedsRecovery: Bool) {
        if behaviorState.canPresentFloatingPlayerUI, !pictureInPicture.isCasting {
            if let item = pendingStartItem, recoveryItem === item, item.status != .failed {
                // A previous deadline may have expired while the scene was hidden.
                trackRecovery(of: item)
            }
            if behaviorState.intent == .pause { verifyOnResumeItem = player?.currentItem }
            if foregroundRecoveryTask != nil {
                queuedDisplayCheck = player?.currentItem
                return
            }
        }
        schedulePlaybackRecovery(trigger: "foreground-active", inactiveDuration: inactiveDuration,
                                 presentationNeedsRecovery: presentationNeedsRecovery, networkPathChanged: false)
    }

    func requestSceneActivationRecovery(inactiveDuration: TimeInterval, presentationNeedsRecovery: Bool) {
        requestSystemTransitionRecovery(inactiveDuration: inactiveDuration,
                                        presentationNeedsRecovery: presentationNeedsRecovery)
    }

    private func requestDisplayCheck(for item: AVPlayerItem) {
        guard player?.currentItem === item, behaviorState.canPresentFloatingPlayerUI,
              !pictureInPicture.isCasting, !isPlaybackCompleted else { return }
        if foregroundRecoveryTask != nil {
            queuedDisplayCheck = item
            return
        }
        schedulePlaybackRecovery(trigger: "resume-display", inactiveDuration: 0,
                                 presentationNeedsRecovery: true, networkPathChanged: false)
    }

    private func requestNetworkPathRecovery(trigger: String) {
        let itemFailed = player?.currentItem?.status == .failed
        guard !isCurrentSourceOffline, itemFailed || (isVideoReady && behaviorState.intent == .play) else { return }
        if foregroundRecoveryTask != nil {
            networkRecoveryPending = true
            return
        }
        schedulePlaybackRecovery(trigger: trigger, inactiveDuration: 0,
                                 presentationNeedsRecovery: false, networkPathChanged: true)
    }

    private func schedulePlaybackRecovery(trigger: String, inactiveDuration: TimeInterval,
                                          presentationNeedsRecovery: Bool, networkPathChanged: Bool) {
        guard !isClosing, foregroundRecoveryTask == nil, let trackedPlayer = player else { return }
        let generation = loadGeneration
        let trackedItem = trackedPlayer.currentItem
        // Once recovery starts replacing a source it belongs to this session,
        // not to the scene's active/inactive cycle or a SwiftUI view instance.
        foregroundRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.foregroundRecoveryTask = nil
                if let item = self.queuedDisplayCheck {
                    self.queuedDisplayCheck = nil
                    self.requestDisplayCheck(for: item)
                }
                if self.networkRecoveryPending {
                    self.networkRecoveryPending = false
                    self.requestNetworkPathRecovery(trigger: "coalesced-network-path-change")
                }
            }
            guard !Task.isCancelled, !self.isClosing, self.loadGeneration == generation,
                  self.player === trackedPlayer, trackedPlayer.currentItem === trackedItem else { return }
            await self.recoverAfterSystemTransitionIfNeeded(
                trigger: trigger, inactiveDuration: inactiveDuration,
                presentationNeedsRecovery: presentationNeedsRecovery, networkPathChanged: networkPathChanged
            )
        }
    }

    private func recoverAfterSystemTransitionIfNeeded(trigger: String,
                                               inactiveDuration: TimeInterval,
                                               presentationNeedsRecovery: Bool = false,
                                               networkPathChanged: Bool = false) async {
        guard !isClosing else { return }
        guard behaviorState.isInterfacePresentingPlayer else { return }
        guard let trackedPlayer = player else { return }

        let generation = loadGeneration
        let expectedRecoveryAid = aid
        let expectedRecoveryCid = cid
        let trackedItem = trackedPlayer.currentItem
        let engineAlive = await isEngineAlive()
        guard !Task.isCancelled, !isClosing, loadGeneration == generation,
              player === trackedPlayer, trackedPlayer.currentItem === trackedItem,
              behaviorState.isInterfacePresentingPlayer,
              !behaviorState.isSystemTransitionActive || behaviorState.pictureInPictureIsActive,
              let trackedItem, !isPreparingInitialItem || trackedItem.status == .failed else { return }

        let checkDisplay = behaviorState.canPresentFloatingPlayerUI && !pictureInPicture.isCasting
        if checkDisplay, recoveryItem === trackedItem, isPreparingInitialItem, trackedItem.status == .failed {
            presentRecoveryFailure("播放源恢复失败，请检查网络后重试")
            return
        }
        let recoveryAction = behaviorState.systemTransitionRecoveryAction(
            inactiveDuration: inactiveDuration,
            engineIsAlive: engineAlive,
            sourceIsOffline: isCurrentSourceOffline,
            itemHasFailed: trackedItem.status == .failed,
            presentationNeedsRecovery: checkDisplay && (presentationNeedsRecovery || frameDisplayState.needsFrame(for: trackedPlayer)),
            networkPathChanged: networkPathChanged
        )
        switch recoveryAction {
        case .none:
            return
        case .rebuildSource:
            let reason = engineAlive ? "item-failed" : "engine-dead"
            await rebuildPlaybackSourcePreservingPosition(trigger: "\(trigger)-\(reason)")
            return
        case .verifyPlaybackProgress:
            break
        }

        let revision = playbackIntentRevision
        func isCurrent() -> Bool {
            !Task.isCancelled && !isClosing && generation == loadGeneration
                && playbackIntentRevision == revision && player === trackedPlayer
                && trackedPlayer.currentItem === trackedItem && behaviorState.isInterfacePresentingPlayer
                && (!behaviorState.isSystemTransitionActive || behaviorState.pictureInPictureIsActive)
                && (!checkDisplay || (behaviorState.canPresentFloatingPlayerUI && !pictureInPicture.isCasting))
        }
        let checkingReplacement = recoveryItem === trackedItem
        let baseline = trackedPlayer.currentTime().seconds
        // Let the existing item refill on its own. An available decode
        // buffer is a stronger signal than audio-driven playhead movement.
        let videoProbe = checkDisplay && behaviorState.intent == .play
            ? PlayerVideoFrameProbe(item: trackedItem) : nil
        defer {
            videoProbe?.detach()
            if checkingReplacement, isCurrent() { recoveryItem = nil }
            if checkDisplay {
                AppLog.debug("player", "恢复画面检查结束", metadata: [
                    "trigger": trigger, "cid": String(expectedRecoveryCid),
                    "itemStillCurrent": String(isCurrent()),
                    "displayReady": String(frameDisplayState.isDisplaying(trackedPlayer)),
                    "frameAdvances": videoProbe.map { String($0.advancingFrameCount) } ?? "paused",
                    "replacement": String(checkingReplacement)
                ])
            }
        }
        let samples = networkPathChanged ? 5 : (videoProbe == nil ? 3 : 4)
        for _ in 0..<samples {
            do { try await Task.sleep(for: .milliseconds(650)) }
            catch { return }
            guard isCurrent() else { return }
            videoProbe?.sample()
            if checkDisplay, !frameDisplayState.hasRenderedFrame, frameDisplayState.isDisplaying(trackedPlayer) {
                firstFrameReady(trackedItem)
            }
            if behaviorState.intent == .pause {
                if !frameDisplayState.needsFrame(for: trackedPlayer) { return }
            } else if trackedPlayer.timeControlStatus == .playing,
                      trackedPlayer.currentTime().seconds - baseline >= 0.2,
                      (!checkDisplay || !frameDisplayState.needsFrame(for: trackedPlayer)),
                      videoProbe == nil || (videoProbe?.advancingFrameCount ?? 0) >= 2 {
                return
            }
        }
        videoProbe?.detach()
        guard isCurrent() else { return }
        let playheadAdvanced = trackedPlayer.currentTime().seconds - baseline >= 0.2
        let displayMissing = checkDisplay && frameDisplayState.needsFrame(for: trackedPlayer)
        // Missing frames alone can occur when a format does not support a
        // second video output. Never replace a healthy item on that alone.
        let videoStalled = videoProbe?.hasStalledFrames == true
        if trackedItem.status != .failed, playheadAdvanced, !displayMissing, !videoStalled { return }

        if displayMissing || videoStalled {
            frameDisplayState.retainLastFrame(videoProbe?.lastPixelBuffer)
            beginLoadingPresentation()
            let position = trackedPlayer.currentTime()
            if trackedItem.status == .readyToPlay, position.seconds.isFinite {
                // Keep the item, buffered ranges, and play/pause intent while
                // asking AVFoundation to refresh the decoder at this frame.
                endTemporarySpeedBoost(on: trackedPlayer)
                if behaviorState.intent == .play { suppressNextObservedPlaybackIntent(.pause) }
                if displayMissing {
                    frameDisplayState.reconnectIfNeeded(trackedPlayer)
                }
                let finished = await seekForPresentationRecovery(player: trackedPlayer, to: position)
                guard isCurrent() else { return }
                if finished {
                    applyPlaybackIntent(to: trackedPlayer)
                    let refreshProbe = videoStalled && behaviorState.intent == .play ? PlayerVideoFrameProbe(item: trackedItem) : nil
                    defer { refreshProbe?.detach() }
                    for _ in 0..<3 {
                        do { try await Task.sleep(for: .milliseconds(400)) }
                        catch { return }
                        guard isCurrent() else { return }
                        refreshProbe?.sample()
                        if frameDisplayState.isDisplaying(trackedPlayer),
                           refreshProbe == nil || refreshProbe?.hasAdvancingFrames == true {
                            firstFrameReady(trackedItem)
                            updateLoadingPresentation(for: trackedPlayer)
                            return
                        }
                    }
                }
            }
        }

        if checkingReplacement, displayMissing || videoStalled {
            // Stop after one source replacement, even on a slow connection.
            AppLog.warning("player", "更换播放源后仍未恢复画面", metadata: [
                "cid": String(cid), "trigger": trigger, "displayMissing": String(displayMissing)
            ])
            presentRecoveryFailure("画面恢复失败，请点击重试")
            return
        }
        AppLog.warning("player", "现有播放项未恢复，刷新播放源", metadata: playbackDebugMetadata(for: trackedPlayer, extra: [
            "trigger": trigger,
            "playheadAdvanced": String(playheadAdvanced),
            "displayMissing": String(displayMissing),
            "videoFramesStalled": String(videoStalled),
        ]))
        await rebuildPlaybackSourcePreservingPosition(trigger: "\(trigger)-stalled")
        guard networkPathChanged else { return }
        if isVideoReady && player?.currentItem?.status != .failed { return }
        let mediaChanged = player !== trackedPlayer || trackedPlayer.currentItem !== trackedItem
        if mediaChanged, await waitForPlaybackReadiness(aid: expectedRecoveryAid, cid: expectedRecoveryCid,
                                                        timeout: .seconds(12)) {
            return
        }
        for attempt in 1...2 {
            guard !Task.isCancelled, !isClosing, behaviorState.intent == .play,
                  lastLoadedItem?.aid == expectedRecoveryAid,
                  lastLoadedItem?.cid == expectedRecoveryCid else { return }
            try? await Task.sleep(nanoseconds: UInt64(attempt * 6) * 1_000_000_000)
            guard !Task.isCancelled, !isClosing, behaviorState.intent == .play,
                  lastLoadedItem?.aid == expectedRecoveryAid,
                  lastLoadedItem?.cid == expectedRecoveryCid,
                  await MediaNetwork.shared.waitUntilSatisfied(timeout: .seconds(2)) else { return }
            if isVideoReady && player?.currentItem?.status != .failed { return }
            AppLog.warning("player", "网络恢复后重试获取播放源", metadata: [
                "trigger": trigger, "attempt": String(attempt)
            ])
            await reload(trigger: "\(trigger)-retry-\(attempt)")
            if await waitForPlaybackReadiness(aid: expectedRecoveryAid, cid: expectedRecoveryCid,
                                              timeout: .seconds(12)) { return }
        }
    }

    private func seekForPresentationRecovery(player: AVPlayer, to time: CMTime) async -> Bool {
        let (result, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
            continuation.yield(finished)
            continuation.finish()
        }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            continuation.finish()
        }
        defer { timeout.cancel() }
        for await finished in result { return finished }
        return false
    }

    private func waitForPlaybackReadiness(aid expectedAid: Int64, cid expectedCid: Int64,
                                          timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard !Task.isCancelled, !isClosing,
                  lastLoadedItem?.aid == expectedAid, lastLoadedItem?.cid == expectedCid else { return false }
            if player?.currentItem?.status == .failed { return false }
            if isVideoReady { return true }
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return false }
        }
        return isVideoReady && lastLoadedItem?.aid == expectedAid && lastLoadedItem?.cid == expectedCid
    }

    private func rebuildPlaybackSourcePreservingPosition(trigger: String) async {
        let generation = loadGeneration
        let expectedAid = aid
        let expectedCid = cid
        let trackedPlayer = player
        let trackedItem = trackedPlayer?.currentItem
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAutomaticRecoveryAt >= 5 else { return }
        if !isCurrentSourceOffline, !(await MediaNetwork.shared.waitUntilSatisfied(timeout: .seconds(5))) {
            if isCurrentLoad(generation, aid: expectedAid, cid: expectedCid),
               player === trackedPlayer, trackedPlayer?.currentItem === trackedItem,
               behaviorState.canPresentFloatingPlayerUI, !pictureInPicture.isCasting,
               trackedItem?.status == .failed {
                presentRecoveryFailure("网络暂不可用，请连接后重试")
            }
            return
        }
        guard isCurrentLoad(generation, aid: expectedAid, cid: expectedCid),
              player === trackedPlayer, trackedPlayer?.currentItem === trackedItem,
              behaviorState.isInterfacePresentingPlayer else { return }
        lastAutomaticRecoveryAt = ProcessInfo.processInfo.systemUptime
        let resumeAt = currentPlaybackTimeForRecovery()
        if await recoverPlaybackFromPageCacheIfPossible(trigger: trigger) {
            return
        }

        guard isCurrentLoad(generation, aid: expectedAid, cid: expectedCid),
              player === trackedPlayer, trackedPlayer?.currentItem === trackedItem else { return }
        // The ready-to-play handler consumes this after the fresh item is
        // loaded. Seeking immediately after load can race its initial seek
        // or silently fail before the replacement is ready.
        if resumeAt.seconds.isFinite, resumeAt.seconds >= 0 {
            pendingResumeMs = Int64(resumeAt.seconds * 1000)
            pendingResumeIsLocal = true
        }
        await reload(trigger: trigger)
        guard !Task.isCancelled, !isClosing, aid == expectedAid, cid == expectedCid,
              let replacement = player?.currentItem, replacement !== trackedItem else { return }
        trackRecovery(of: replacement)
    }

    private func trackRecovery(of item: AVPlayerItem) {
        recoveryReadinessTimeout?.cancel()
        recoveryItem = item
        if isVideoReady {
            verifyRecoveredDisplay(for: item)
            return
        }
        let generation = loadGeneration
        recoveryReadinessTimeout = Task { @MainActor [weak self, weak item] in
            do { try await Task.sleep(for: .seconds(12)) }
            catch { return }
            guard let self, let item, !self.isClosing, self.loadGeneration == generation,
                  self.player?.currentItem === item, self.pendingStartItem === item,
                  self.behaviorState.canPresentFloatingPlayerUI, !self.pictureInPicture.isCasting,
                  self.errorText == nil else { return }
            AppLog.warning("player", "恢复播放项等待就绪超时", metadata: ["cid": String(self.cid)])
            self.presentRecoveryFailure("恢复播放超时，请点击重试")
        }
    }

    private func presentRecoveryFailure(_ message: String) {
        recoveryReadinessTimeout?.cancel()
        queuedDisplayCheck = nil
        networkRecoveryPending = false
        handle(.playbackIntentChanged(.pause))
        loadingPresentation.stop()
        errorText = message
    }

    private func verifyRecoveredDisplay(for item: AVPlayerItem) {
        recoveryReadinessTimeout?.cancel()
        recoveryReadinessTimeout = nil
        if behaviorState.intent == .pause { verifyOnResumeItem = item }
        requestDisplayCheck(for: item)
    }

    func retryPlayback() async {
        guard !isClosing, !isLoading else { return }
        let position = currentPlaybackTimeForRecovery().seconds
        if position.isFinite, position >= 0 {
            pendingResumeMs = Int64(position * 1000)
            pendingResumeIsLocal = true
        }
        errorText = nil
        // A failed quality/audio switch can leave an empty player item.
        // Explicit retry starts a fresh load instead of treating that empty
        // item as an in-flight source replacement owned by someone else.
        rejectedEntries.removeAll()
        await reload(trigger: "user-retry")
    }

    /// Native AVKit owns PiP presentation; foreground recovery must not
    /// disable PiP to force its window closed.
    var isPictureInPictureActive: Bool { behaviorState.pictureInPictureIsActive }

    func refreshCastDanmaku() {
        castSelection?.cancel()
        guard !isClosing, isVideoReady, let prep = activePreparation, prep.hasCastDanmaku else { return }
        let settings = AppSettings.shared
        let enabled = pictureInPicture.isCasting && settings.castDanmaku && settings.danmakuEnabled
        castSelection = Task { [weak self, item = prep.item] in
            do {
                guard let group = try await item.asset.loadMediaSelectionGroup(for: .legible),
                      !Task.isCancelled, let self, !self.isClosing,
                      self.activePreparation?.item === item, self.player?.currentItem === item,
                      let option = group.options.first else { return }
                // The proxy authors exactly one legible rendition. Do not
                // touch other subtitle selections when the receiver leaves.
                if enabled {
                    item.select(option, in: group)
                } else if item.currentMediaSelection.selectedMediaOption(in: group) == option {
                    item.select(nil, in: group)
                }
                AppLog.debug("player", "投屏弹幕轨道", metadata: ["enabled": String(enabled)])
            } catch {
                if !Task.isCancelled { AppLog.warning("player", "无法加载投屏字幕", metadata: ["error": error.localizedDescription]) }
            }
        }
    }

    private func makeCastDanmaku(cid: Int64) -> CastDanmakuTrack? {
        guard cid > 0, AppSettings.shared.castDanmaku else { return nil }
        return CastDanmakuTrack(blockLevel: AppSettings.shared.resolvedDanmakuBlockLevel()) { [weak pageCache] index in
            let cached = await MainActor.run { [weak pageCache] in
                pageCache?.danmaku(for: cid) ?? pageCache?.danmakuSegment(cid: cid, segmentIndex: index)
            }
            if let cached { return cached }
            do {
                return try await CoreClient.shared.perform(priority: .utility) { core in
                    try core.danmakuSegment(cid: cid, segmentIndex: index).items
                }
            } catch {
                AppLog.warning("player", "投屏弹幕分段加载失败", metadata: ["segment": String(index)])
                return []
            }
        }
    }

    private func prepareMedia(_ info: PlayUrlDTO, start: Double?, nextCID: Int64? = nil) async throws -> EnginePreparation {
        let position = start ?? PlayerResumePolicy.targetSeconds(milliseconds: pendingResumeMs ?? 0,
            duration: Double(info.durationMs) / 1000, isExplicit: pendingResumeIsLocal || lastLoadedItem?.resumePositionMs != nil)
        let meter = transferMeter
        return try await engine.makeItem(for: info, startSeconds: position.isFinite ? max(0, position) : 0,
                                         automatic: cdnSelection == MediaCDNService.auto.rawValue,
                                         danmaku: makeCastDanmaku(cid: nextCID ?? cid),
                                         onReceive: { count in meter.record(count) })
    }

    private var shouldOwnExternalPlayback: Bool {
        !isClosing && behaviorState.hasPlaybackFocus && behaviorState.isInterfacePresentingPlayer
            && PlayerPlaybackCoordinator.shared.ownsPlayback(self)
    }

    private func setExternalPlaybackAllowed(_ allowed: Bool) {
        guard !transferringCast, let player, !allowed || pendingStartItem == nil,
              player.allowsExternalPlayback != allowed else { return }
        AppLog.debug("player", "更新播放器外部播放权限", metadata: [
            "sessionID": sessionID.uuidString, "allowed": String(allowed),
            "casting": String(pictureInPicture.isCasting)
        ])
        player.allowsExternalPlayback = allowed
    }

    private func configureExternalPlayback(for player: AVPlayer) {
        // Honor the route the user chose. Keep native video AirPlay available,
        // but do not turn Control Center screen mirroring into remote decoding.
        if player.usesExternalPlaybackWhileExternalScreenIsActive {
            player.usesExternalPlaybackWhileExternalScreenIsActive = false
        }
        // iOS 15+ supports continuing audiovisual playback without removing
        // the player's display binding. The app already has background audio
        // capability and owns its playback audio session.
        if player.audiovisualBackgroundPlaybackPolicy != .continuesIfPossible {
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
    }

    func reapplyPlaybackBehavior(to targetPlayer: AVPlayer? = nil) {
        applyPlaybackIntent(to: targetPlayer)
    }

    var canBeginTemporarySpeedBoost: Bool {
        guard !isClosing else { return false }
        guard let player else { return false }
        return player.timeControlStatus == .playing
    }

    @discardableResult
    func beginTemporarySpeedBoost() -> Bool {
        guard canBeginTemporarySpeedBoost else { return false }
        guard temporaryPlaybackRateOverride != holdSpeedRate else { return true }
        temporaryPlaybackRateRestore = player?.preferredPlaybackRate
        temporaryPlaybackRateOverride = holdSpeedRate
        isTemporarySpeedBoostActive = true
        player?.setUserPlaybackRate(holdSpeedRate)
        refreshSystemMediaSession()
        return true
    }

    func endTemporarySpeedBoost(on targetPlayer: AVPlayer? = nil) {
        guard temporaryPlaybackRateOverride != nil || isTemporarySpeedBoostActive else { return }
        let restoreRate = temporaryPlaybackRateRestore
        temporaryPlaybackRateOverride = nil
        temporaryPlaybackRateRestore = nil
        isTemporarySpeedBoostActive = false
        if let restoreRate, let transport = targetPlayer ?? player {
            if isPlaybackCompleted || transport.timeControlStatus == .paused {
                if transport.defaultRate != restoreRate { transport.defaultRate = restoreRate }
            } else if transport.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                // The pending rate can be nonzero even when transport.rate
                // reads zero. Reissue play through AVPlayer's buffering path.
                transport.defaultRate = restoreRate
                transport.play()
            } else {
                transport.setUserPlaybackRate(restoreRate)
            }
        }
        refreshSystemMediaSession()
    }

    /// Applies user playback preferences to the current AVPlayer. A
    /// short ramp avoids an audible step when the setting changes while
    /// a video is already playing.
    func setAudioConfiguration(
        baseGainDb: Double,
        normalizationEnabled: Bool,
        animated: Bool = true
    ) {
        self.baseAudioGainDb = min(max(baseGainDb, -20), 0)
        loudnessNormalizationEnabled = normalizationEnabled
        applyResolvedAudioVolume(animated: animated)
    }

    private func applyResolvedAudioVolume(animated: Bool) {
        let resolution = PlaybackLoudnessNormalizer.resolve(
            baseGainDb: baseAudioGainDb,
            normalizationEnabled: loudnessNormalizationEnabled,
            volume: activeLoudnessVolume
        )
        let targetVolume = resolution.linearVolume
        audioVolumeLinear = targetVolume
        audioVolumeRampTask?.cancel()
        audioVolumeRampTask = nil

        guard !isClosing, let player else { return }
        let startVolume = player.volume
        guard startVolume != targetVolume else { return }
        guard animated, !pictureInPicture.isCasting, abs(startVolume - targetVolume) >= 0.002 else {
            player.volume = targetVolume
            return
        }

        audioVolumeRampTask = Task { @MainActor [weak self, weak player] in
            guard let self, let player else { return }
            let steps = 8
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard !Task.isCancelled, !self.isClosing, self.player === player else { return }
                let progress = Float(step) / Float(steps)
                player.volume = startVolume + (targetVolume - startVolume) * progress
            }
            self.audioVolumeRampTask = nil
        }
    }

    func switchQuality(to qn: Int64) async {
        await switchTrack(video: qn, audio: currentAudioQn, changingAudio: false)
    }

    func switchAudioQuality(to audioQn: Int64) async {
        await switchTrack(video: currentQn, audio: audioQn, changingAudio: true)
    }

    private func switchTrack(video qn: Int64, audio audioQn: Int64, changingAudio: Bool) async {
        guard !isClosing, !interactiveVideo.isTransitioning, let player else { return }
        let generation = loadGeneration
        let replacingInitialItem = isPreparingInitialItem
        let resumeAt = replacingInitialItem ? currentPlaybackTimeForRecovery() : player.currentTime()
        let label = changingAudio ? "音质" : "清晰度"
        let log = ["aid": String(aid), "cid": String(cid), "qn": String(qn), "audioQn": String(audioQn)]
        beginLoadingPresentation()
        AppLog.info("player", "开始切换\(label)", metadata: log)

        // Detach KVO and the item before releasing the proxy. Otherwise a 404
        // on the outgoing item can start a competing automatic recovery.
        stopHeartbeat()
        isVideoReady = false
        itemStatusObservation = nil
        suppressNextObservedPlaybackIntent(.pause)
        player.pause()
        endTemporarySpeedBoost(on: player)
        clearPlaybackCompletionObserver()
        frameDisplayState.prepareForReplacement()
        player.replaceCurrentItem(with: nil)
        activePreparation?.release()
        activePreparation = nil

        do {
            let info: PlayUrlDTO
            if let item = lastLoadedItem {
                let offline = await OfflineDownloadService.shared.playbackSource(
                    for: item, preferredQn: qn, audioQn: audioQn, excluding: rejectedEntries
                )
                guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
                // Video changes accept the best audio on that local version.
                // An explicit audio change must match both tracks.
                if let offline, offline.metadata.qn == qn, !changingAudio || offline.metadata.audioQn == audioQn {
                    info = offline.play
                    activeEntryID = offline.metadata.id
                    localDirectory = offline.directory
                    AppLog.info("player", "\(label)切换命中离线缓存", metadata: log)
                } else {
                    guard !offlineRoute else { throw OfflineDownloadError.message("没有可用的离线版本") }
                    info = try await fetchPlayUrl(for: item, qn: qn, audioQn: audioQn)
                }
            } else {
                info = try await fetchPlayUrl(aid: aid, bvid: bvid, cid: cid, qn: qn, audioQn: audioQn)
            }
            guard isCurrentLoad(generation, aid: aid, cid: cid) else { return }
            rememberPlayURL(info)
            let prep = try await prepareMedia(info, start: resumeAt.seconds)
            guard isCurrentLoad(generation, aid: aid, cid: cid) else {
                prep.release()
                return
            }
            if let item = lastLoadedItem {
                applyPresentationMetadata(to: prep.item, for: item)
            }
            // Another source switch may have completed while this request awaited.
            // Retire its observers at the actual replacement boundary as well.
            stopHeartbeat()
            activePreparation = prep
            rememberActivePlayURL(info)
            if replacingInitialItem { pendingStartItem = prep.item }
            observeItemStatus(prep.item, generation: generation)
            player.replaceCurrentItem(with: prep.item)
            beginLoadingPresentation()
            observePlaybackCompletion(for: player)
            if !replacingInitialItem {
                await player.seek(to: resumeAt, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            guard isCurrentLoad(generation, aid: aid, cid: cid),
                  self.player === player, player.currentItem === prep.item else { return }
            applyPlaybackIntent(to: player)
            if !changingAudio {
                availableQualities = normalizedQualities(from: info)
                currentQn = info.quality
            }
            currentAudioQn = info.audioQuality
            availableAudioQualities = normalizedAudioQualities(from: info)
            var summary = prep.logSummary.merging(log) { current, _ in current }
            summary["quality"] = String(info.quality)
            summary["audioQuality"] = String(info.audioQuality)
            summary["resumeSec"] = String(format: "%.3f", resumeAt.seconds)
            summary["prepMs"] = String(prep.totalElapsedMs)
            summary["streamType"] = info.streamType
            summary["videoCodec"] = info.videoCodec
            summary["audioCodec"] = info.audioCodec
            summary["audioQualityLabel"] = info.audioQualityLabel
            summary["availableAudio"] = availableAudioQualities.map { String($0.qn) }.joined(separator: ",")
            summary["separateAudio"] = String(info.audioUrl != nil)
            AppLog.info("player", "\(label)切换成功", metadata: summary)
            if let msg = info.debugMessage {
                AppLog.warning("player", "core 返回调试信息", metadata: ["detail": msg])
            }
        } catch {
            guard isCurrentLoad(generation, aid: aid, cid: cid) else { return }
            loadingPresentation.stop()
            errorText = error.localizedDescription
            AppLog.error("player", "\(label)切换失败", error: error, metadata: log)
        }
    }

    func teardown() {
        pictureInPicture.reset()
        isClosing = true
        interactiveVideo.reset()
        sponsorBindingTask?.cancel()
        sponsorBlock.detach()
        foregroundRecoveryTask?.cancel()
        recoveryReadinessTimeout?.cancel()
        isOverlayPresentationActive = false
        dismissalFadeTask?.cancel()
        dismissalFadeTask = nil
        audioVolumeRampTask?.cancel()
        audioVolumeRampTask = nil
        PlayerPlaybackCoordinator.shared.unregister(self)
        PlayerNowPlayingCoordinator.shared.unregister(self)
        loadGeneration &+= 1
        clearTransientPauseSuppression()
        clearPausedForDetailCollapse()
        AppLog.debug("player", "销毁播放器", metadata: [
            "aid": String(aid),
            "cid": String(cid),
        ])
        stopHeartbeat()
        clearPlaybackCompletionObserver()
        suppressNextObservedPlaybackIntent(.pause)
        itemStatusObservation = nil
        if let player {
            if player.rate != 0 || player.timeControlStatus != .paused { player.pause() }
            endTemporarySpeedBoost(on: player)
            player.replaceCurrentItem(with: nil)
        }
        setPlayer(nil)
        activePreparation?.release()
        activePreparation = nil
        pageCache.clearMediaData()
        behaviorState = PlayerSessionBehaviorState()
        isPlaybackCompleted = false
        isVideoReady = false
        currentVideoSizeHint = nil
        pendingResumeMs = nil
        pendingResumeIsLocal = false
    }

    func startAutomaticMiniPlayerIfNeeded() {
        guard !isClosing, !isPlaybackCompleted, isVideoReady, behaviorState.interfaceIsActive,
              shouldHoldAudioSession, !interactiveVideo.isBlocking, player?.rate ?? 0 > 0 else { return }
        pictureInPicture.startFloatingIfEnabled()
    }

    func prepareForDismissal() {
        if behaviorState.pictureInPictureIsActive {
            dismissedIntoPictureInPicture = true
            handle(.interfaceDeactivated)
            return
        }
        guard !isClosing else { return }
        isClosing = true
        interactiveVideo.reset()
        sponsorBindingTask?.cancel()
        sponsorBlock.detach()
        foregroundRecoveryTask?.cancel()
        recoveryReadinessTimeout?.cancel()
        loadingPresentation.stop()
        loadGeneration &+= 1
        clearTransientPauseSuppression()
        clearPausedForDetailCollapse()
        itemStatusObservation = nil
        stopHeartbeat()
        clearPlaybackCompletionObserver()
        PlayerPlaybackCoordinator.shared.unregister(self)
        PlayerNowPlayingCoordinator.shared.unregister(self)
        if !transferringCast {
            fadeOutAndPauseForDismissal()
            setExternalPlaybackAllowed(false)
        }
        PlayerNowPlayingCoordinator.shared.refresh(for: self)
    }

    func prepareForStackBackground() {
        guard !isClosing else { return }
        pictureInPicture.inlineDidDisappear()
        if behaviorState.pictureInPictureIsActive && !behaviorState.interfaceIsActive { return }
        let status = player?.timeControlStatus
        let playerNeedsPause = (player?.rate ?? 0) > 0 || (status != nil && status != .paused)
        guard behaviorState.interfaceIsActive || playerNeedsPause || isTemporarySpeedBoostActive else { return }
        AppLog.debug("player", "播放器进入导航栈后台", metadata: playbackDebugMetadata(extra: [
            "reason": "route-not-foreground",
        ]))
        handle(.interfaceDeactivated)
    }

    private var shouldHoldAudioSession: Bool {
        behaviorState.shouldHoldAudioSession
    }

    private func resetCurrentPlaybackForMediaSwitch() {
        sponsorBindingTask?.cancel()
        sponsorBlock.detach()
        itemStatusObservation = nil
        pendingStartItem = nil
        guard let player else { return }
        MediaNetwork.shared.waiting(sessionID, false)
        playerTimeControlObservation?.invalidate()
        playerTimeControlObservation = nil
        suppressNextObservedPlaybackIntent(.pause)
        player.pause()
        endTemporarySpeedBoost(on: player)
        clearPlaybackCompletionObserver()
        // Match the proven-safe quality-switch ordering: detach the
        // old AVPlayerItem before releasing the proxy/source behind
        // it, otherwise the still-bound item can observe a torn-down
        // backing stream during same-route media replacement.
        frameDisplayState.prepareForReplacement()
        player.replaceCurrentItem(with: nil)
        activePreparation?.release()
        activePreparation = nil
    }

    var canHandOffCastPlayer: Bool {
        !isClosing && dismissedIntoPictureInPicture && !behaviorState.interfaceIsActive
            && behaviorState.pictureInPictureIsActive && pictureInPicture.canHandOffCastPlayer && player != nil
    }

    func handOffCastPlayer(to destination: PlayerViewModel, replacingWith item: AVPlayerItem) -> AVPlayer? {
        guard canHandOffCastPlayer, let player else { return nil }
        transferringCast = true
        defer { transferringCast = false }
        AppLog.debug("player", "交接已退出页面的投屏播放器", metadata: ["sessionID": sessionID.uuidString])
        pictureInPicture.stopForReplacement()
        // Retire progress, time observers, rate changes and pending callbacks
        // before changing the item. Late teardown must see no transport.
        prepareForDismissal()
        setPlayer(nil)
        // Install the successor's observer before replacement. This carries
        // over the known route without a synchronous query and catches a
        // disconnect during replacement. Never pause the outgoing receiver.
        destination.pictureInPicture.observePlaybackRoute(of: player, continuingCast: true)
        player.replaceCurrentItem(with: item)
        activePreparation?.release()
        activePreparation = nil
        return player
    }

    // AVPlayer(playerItem:) starts inspecting an AirPlay-eligible item before
    // we can apply our route policy. Attach only after opting out. The new
    // session can claim the receiver once its item is ready and still focused.
    private func makePreparingPlayer(for item: AVPlayerItem) -> AVPlayer {
        let transport = AVPlayer()
        transport.allowsExternalPlayback = false
        configureExternalPlayback(for: transport)
        transport.replaceCurrentItem(with: item)
        return transport
    }

    /// Both local cache hits and online playback go through the same handoff.
    func installPreparedPlayback(_ prep: EnginePreparation) {
        AppLog.debug("player", "开始挂载播放源", metadata: ["sessionID": sessionID.uuidString])
        let transport: AVPlayer
        if behaviorState.interfaceIsActive,
           let receiver = PlayerPlaybackCoordinator.shared.takeDetachedCastPlayer(for: self, replacingWith: prep.item) {
            transport = receiver
            transport.setUserPlaybackRate(1)
            AppLog.debug("player", "新视频接管投屏播放器", metadata: ["sessionID": sessionID.uuidString])
        } else {
            transport = makePreparingPlayer(for: prep.item)
        }
        if isVideoReady { isVideoReady = false }
        pendingStartItem = prep.item
        activePreparation = prep
        observeItemStatus(prep.item, generation: loadGeneration)
        setPlayer(transport)
        applyPlaybackIntent(to: transport)
    }

    private func setPlayer(_ newPlayer: AVPlayer?) {
        if newPlayer == nil {
            if isClosing { frameDisplayState.clear() }
            pendingArtwork = nil
            pendingStartItem = nil
            pictureInPicture.reset()
        }
        sponsorBindingTask?.cancel()
        sponsorBlock.detach()
        audioVolumeRampTask?.cancel()
        audioVolumeRampTask = nil
        MediaNetwork.shared.waiting(sessionID, false)
        playerTimeControlObservation?.invalidate()
        playerTimeControlObservation = nil
        clearPlaybackCompletionObserver()
        clearTransientPauseSuppression()
        clearPausedForDetailCollapse()
        if newPlayer == nil {
            temporaryPlaybackRateOverride = nil
            temporaryPlaybackRateRestore = nil
            isTemporarySpeedBoostActive = false
        } else {
            isPlaybackCompleted = false
        }
        if let newPlayer { pictureInPicture.observePlaybackRoute(of: newPlayer) }
        player = newPlayer
        if newPlayer == nil { loadingPresentation.stop() }
        else if isPreparingInitialItem { beginLoadingPresentation() }
        updatePausedForDetailCollapse(from: newPlayer)
        if let newPlayer {
            if behaviorState.interfaceIsActive,
               PlayerRuntimeCoordinator.shared.isForeground(routeID: sessionID) {
                PlayerPlaybackCoordinator.shared.activate(self)
            }
            if newPlayer.volume != audioVolumeLinear { newPlayer.volume = audioVolumeLinear }
            observePlayerTimeControl(newPlayer)
            observePlaybackCompletion(for: newPlayer)
            PlayerNowPlayingCoordinator.shared.refresh(for: self)
        } else {
            PlayerAudioSessionCoordinator.shared.setSessionNeeded(false, by: self)
            PlayerNowPlayingCoordinator.shared.refresh(for: self)
        }
    }

    private func observePlaybackCompletion(for player: AVPlayer) {
        clearPlaybackCompletionObserver()
        guard let item = player.currentItem else { return }
        // Native AVKit can seek while paused or change speed while playing
        // without a timeControlStatus transition. Publish the final position
        // after a burst of jumps without a periodic observer or rate writes.
        let notifications = NotificationCenter.default
        systemTimelineSubscription = notifications.publisher(for: AVPlayerItem.timeJumpedNotification, object: item)
            .merge(with: notifications.publisher(for: AVPlayer.rateDidChangeNotification, object: player))
            .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
            .sink { [weak self, weak player, weak item] _ in
                guard let self, let player, let item, self.player === player, player.currentItem === item else { return }
                self.refreshSystemMediaSession()
            }
        playbackCompletionObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak player, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let player, let item, player.currentItem === item,
                      !self.isClosing, self.player === player else { return }
                self.handlePlaybackCompleted()
            }
        }
    }

    private func clearPlaybackCompletionObserver() {
        durationObservation = nil
        if playbackDuration != nil { playbackDuration = nil }
        systemTimelineSubscription = nil
        if let token = playbackCompletionObserverToken {
            NotificationCenter.default.removeObserver(token)
            playbackCompletionObserverToken = nil
        }
    }

    private func handlePlaybackCompleted() {
        if interactiveVideo.handleCompletion() {
            suppressNextObservedPlaybackIntent(.pause)
            player?.pause()
            refreshSystemMediaSession()
            return
        }
        guard !isPlaybackCompleted else { return }
        pauseForPlaybackCompletion()
        if let localProgressKey { UserDefaults.standard.removeObject(forKey: localProgressKey) }
        playbackCompletionSignal &+= 1
    }

    private func fadeOutAndPauseForDismissal() {
        audioVolumeRampTask?.cancel()
        audioVolumeRampTask = nil
        dismissalFadeTask?.cancel()
        guard let player else {
            PlayerAudioSessionCoordinator.shared.setSessionNeeded(false, by: self)
            return
        }
        let needsPause = player.rate != 0 || player.timeControlStatus != .paused
        if pictureInPicture.isCasting || !needsPause {
            if needsPause { player.pause() }
            endTemporarySpeedBoost(on: player)
            PlayerAudioSessionCoordinator.shared.setSessionNeeded(false, by: self)
            return
        }
        endTemporarySpeedBoost(on: player)
        dismissalFadeTask = Task { @MainActor [weak self, weak player] in
            guard let self, let player else { return }
            let startVolume = player.volume
            let steps = 4
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 18_000_000)
                guard !Task.isCancelled, self.player === player else { return }
                player.volume = startVolume * Float(steps - step) / Float(steps)
            }
            guard !Task.isCancelled, self.player === player else { return }
            player.pause()
            player.volume = 0
            PlayerAudioSessionCoordinator.shared.setSessionNeeded(false, by: self)
        }
    }

    private func observePlayerTimeControl(_ player: AVPlayer) {
        playerTimeControlObservation = PlayerTimeControlObservation(player: player) { [weak self] observedPlayer, status in
            guard let self, !self.isClosing, self.player === observedPlayer else { return }
            self.handleObservedPlaybackState(status, observedPlayer: observedPlayer)
        }
    }

    private func handleObservedPlaybackState(_ status: AVPlayer.TimeControlStatus,
                                            observedPlayer: AVPlayer? = nil) {
        guard !isClosing, !settlingCompletion else { return }
        // Route changes can deliver several transient pauses during inspection.
        // Only explicit user commands can change intent before the first start.
        if isPreparingInitialItem { return }
        MediaNetwork.shared.waiting(sessionID, !isCurrentSourceOffline && status == .waitingToPlayAtSpecifiedRate)
        if let observedPlayer { updateLoadingPresentation(for: observedPlayer) }
        if status == .waitingToPlayAtSpecifiedRate {
            if waitStart == nil { waitStart = CACurrentMediaTime() }
        } else if let start = waitStart {
            waitStart = nil
            if status == .playing {
                AppLog.info("player", "缓冲结束", metadata: [
                    "waitMs": String(Int((CACurrentMediaTime() - start) * 1000)), "cid": String(cid)
                ])
            }
        }
        if status == .paused, interactiveVideo.isEnabled, let player,
           let playbackDuration, player.currentTime().seconds >= playbackDuration - 0.05 {
            // AVPlayer's terminal pause can precede its end notification.
            // It must not turn an automatic story handoff into user pause.
            return
        }
        if interactiveVideo.isBlocking {
            if status != .paused { applyPlaybackIntent() }
            return
        }
        let suppressionActive = Date() < transientPauseSuppressionDeadline
        if AppDiagnostics.verbosePlayerStateLoggingEnabled {
            AppLog.debug("player", "观察到 AVPlayer.timeControlStatus 变化", metadata: playbackDebugMetadata(for: observedPlayer, extra: [
                "observedStatus": timeControlStatusDescription(status),
            ]))
        }
        if status == .paused,
           suppressionActive {
            AppLog.debug("player", "忽略短暂播放切换中的瞬时暂停回调", metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "observedStatus": timeControlStatusDescription(status),
            ])
            return
        }
        updatePausedForDetailCollapse(from: observedPlayer)
        if status == .playing || status == .waitingToPlayAtSpecifiedRate {
            clearTransientPauseSuppression()
            if isPlaybackCompleted {
                // AVKit can leave the item at its terminal time while its
                // native control still reports a play command. Treat that
                // command as "play from beginning" instead of exposing a
                // pause icon with no advancing playhead.
                restartCurrentItem()
                return
            }
            if status == .playing, let observedPlayer {
                // Accept AVKit's actual speed, including changes on fullscreen
                // exit. Only synchronize its displayed/default speed; never
                // write rate from this observer.
                observedPlayer.synchronizeDefaultRateWithPlayback()
            }
        }
        handle(.observedTimeControlStatus(status))
        if status != .paused, behaviorState.intent == .play, let item = verifyOnResumeItem,
           observedPlayer?.currentItem === item {
            verifyOnResumeItem = nil
            requestDisplayCheck(for: item)
        }
        if status == .waitingToPlayAtSpecifiedRate, !isCurrentSourceOffline, !pictureInPicture.isCasting,
           isTemporarySpeedBoostActive, let observedPlayer, let item = observedPlayer.currentItem {
            // Rate writes can synchronously re-enter the time-control
            // observer. Defer this one until the waiting event is applied.
            Task { @MainActor [weak self, weak observedPlayer, weak item] in
                guard let self, let observedPlayer, let item, !self.isClosing,
                      self.player === observedPlayer, observedPlayer.currentItem === item else { return }
                if observedPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    self.endTemporarySpeedBoost(on: observedPlayer)
                }
                self.requestNetworkPathRecovery(trigger: "temporary-speed-buffering")
            }
        }
    }

    private func beginLoadingPresentation() {
        let itemKey = player?.currentItem.map { String(ObjectIdentifier($0).hashValue) } ?? "none"
        loadingPresentation.begin(
            meter: transferMeter,
            isOffline: isCurrentSourceOffline || offlineRoute,
            sourceKey: "\(loadGeneration)-\(itemKey)"
        )
    }

    private func updateLoadingPresentation(for player: AVPlayer) {
        if player.timeControlStatus == .waitingToPlayAtSpecifiedRate ||
            (isVideoReady && !pictureInPicture.isCasting && !isPictureInPictureActive && frameDisplayState.needsFrame(for: player)) {
            beginLoadingPresentation()
        } else {
            loadingPresentation.stop()
        }
    }

    private func updatePausedForDetailCollapse(from observedPlayer: AVPlayer? = nil) {
        guard !isClosing,
              isVideoReady,
              let targetPlayer = observedPlayer ?? player,
              targetPlayer === player else {
            clearPausedForDetailCollapse()
            return
        }
        if targetPlayer.timeControlStatus == .paused && targetPlayer.rate == 0 {
            schedulePausedForDetailCollapseConfirmation(for: targetPlayer)
        } else {
            clearPausedForDetailCollapse()
        }
    }

    private func schedulePausedForDetailCollapseConfirmation(for targetPlayer: AVPlayer) {
        guard !isPausedForDetailCollapse else { return }
        pausedForDetailCollapseConfirmationWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak targetPlayer] in
            guard let self, let targetPlayer else { return }
            self.confirmPausedForDetailCollapse(for: targetPlayer)
        }
        pausedForDetailCollapseConfirmationWork = work
        // Native AVKit briefly reports `.paused` while scrubbing the
        // progress bar. Only arm the scroll-collapse path after the
        // pause stays stable for a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func confirmPausedForDetailCollapse(for targetPlayer: AVPlayer) {
        pausedForDetailCollapseConfirmationWork = nil
        guard !isClosing,
              isVideoReady,
              targetPlayer === player,
              targetPlayer.timeControlStatus == .paused,
              targetPlayer.rate == 0 else { return }
        // Guard against same-value re-publishing: `@Published` fires
        // `objectWillChange` on EVERY assignment, and this runs on the
        // timeControlStatus KVO path which fires in bursts while
        // buffering. Each spurious publish rebuilds the page body and
        // tears down the open toolbar `Menu` (flicker + dead taps).
        if !isPausedForDetailCollapse {
            isPausedForDetailCollapse = true
        }
    }

    private func clearPausedForDetailCollapse() {
        pausedForDetailCollapseConfirmationWork?.cancel()
        pausedForDetailCollapseConfirmationWork = nil
        // Same-value guard: see `confirmPausedForDetailCollapse`.
        if isPausedForDetailCollapse {
            isPausedForDetailCollapse = false
        }
    }

    func armTransientPauseSuppression(for context: PlayerTransientPauseSuppressionContext) {
        transientPauseSuppressionContext = context
        transientPauseSuppressionDeadline = Date().addingTimeInterval(context.window)
        AppLog.debug("player", "启用短暂暂停抑制窗口", metadata: playbackDebugMetadata(extra: [
            "windowMs": String(Int(context.window * 1000)),
        ]))
    }

    func prepareForNativeFullscreenExit(shouldResumePlayback: Bool) {
        guard !isClosing, !isPlaybackCompleted, shouldResumePlayback else { return }
        armTransientPauseSuppression(for: .nativeFullscreenExit)
        suppressNextObservedPlaybackIntent(.pause)
    }

    func completeNativeFullscreenExit(shouldResumePlayback: Bool) {
        guard !isClosing, !isPlaybackCompleted, shouldResumePlayback else { return }
        handle(.playbackIntentChanged(.play))
        armTransientPauseSuppression(for: .nativeFullscreenExit)
        suppressNextObservedPlaybackIntent(.pause)
        guard let player else { return }
        applyPlaybackIntent(to: player)
    }

    private func clearTransientPauseSuppression() {
        transientPauseSuppressionContext = nil
        transientPauseSuppressionDeadline = .distantPast
    }

    private func applyPlaybackIntent(to targetPlayer: AVPlayer? = nil) {
        guard !isClosing, !transferringCast else { return }
        PlayerAudioSessionCoordinator.shared.setSessionNeeded(shouldHoldAudioSession, by: self)
        guard let targetPlayer = targetPlayer ?? player else { return }
        if interactiveVideo.isBlocking {
            if targetPlayer.rate != 0 || targetPlayer.timeControlStatus != .paused {
                suppressNextObservedPlaybackIntent(.pause)
                targetPlayer.pause()
                endTemporarySpeedBoost(on: targetPlayer)
            }
            return
        }
        switch behaviorState.desiredPlaybackCommand(rate: desiredPlaybackRate) {
        case .play(let rate):
            guard !isPreparingInitialItem else { return }
            guard targetPlayer.timeControlStatus == .paused else { return }
            AppLog.debug("player", "向 AVPlayer 下发播放命令", metadata: playbackDebugMetadata(for: targetPlayer, extra: [
                "command": "play",
                "commandRate": String(rate),
            ]))
            suppressNextObservedPlaybackIntent(.play)
            if pictureInPicture.isCasting {
                targetPlayer.playImmediately(atRate: rate)
            } else {
                if targetPlayer.defaultRate != rate { targetPlayer.defaultRate = rate }
                targetPlayer.play()
            }
        case .pause:
            guard targetPlayer.timeControlStatus != .paused || targetPlayer.rate != 0 else { return }
            AppLog.debug("player", "向 AVPlayer 下发暂停命令", metadata: playbackDebugMetadata(for: targetPlayer, extra: [
                "command": "pause",
            ]))
            suppressNextObservedPlaybackIntent(.pause)
            targetPlayer.pause()
            endTemporarySpeedBoost(on: targetPlayer)
        }
    }

    private func suppressNextObservedPlaybackIntent(_ intent: PlayerIntent) {
        handle(.suppressNextObservedIntent(intent))
    }

    private var basePlaybackRate: Float {
        player?.preferredPlaybackRate ?? 1
    }

    private var desiredPlaybackRate: Float {
        temporaryPlaybackRateOverride ?? basePlaybackRate
    }

    /// Install a periodic time observer that reports the playhead to
    /// Bilibili every ~15 seconds plus on natural completion. Mirrors
    /// PiliPlus' `makeHeartBeat(type: .status / .completed)` cadence
    /// — that's how the cloud "history / 继续观看" works.
    private func startHeartbeatIfNeeded() {
        guard let player, let item = player.currentItem, heartbeatSession == nil else { return }
        if isCurrentSourceOffline {
            guard localProgressObserver == nil else { return }
            let key = progressKey
            localProgressKey = key
            localProgressPlayer = player
            localProgressObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main
            ) { [weak player, weak item] time in
                guard let player, let item, player.currentItem === item, time.seconds.isFinite,
                      time.seconds > 0, player.rate > 0 else { return }
                UserDefaults.standard.set(Int64(time.seconds * 1000), forKey: key)
            }
            return
        }
        guard aid > 0, cid > 0, lastLoadedItem?.isPGC != true else { return }
        let interval = CMTime(seconds: 15, preferredTimescale: 1)
        let session = PlayerHeartbeatSession(
            aid: aid, bvid: bvid, cid: cid,
            currentPosition: { [weak player, weak item] in
                guard let player, let item, player.currentItem === item else { return nil }
                return CMTimeGetSeconds(player.currentTime())
            },
            send: { report in
                Task {
                    try? await CoreClient.shared.perform(priority: .background) { core in
                        try core.archiveHeartbeat(
                        aid: report.aid, bvid: report.bvid, cid: report.cid,
                        playedSeconds: report.playedSeconds
                        )
                    }
                }
            }
        )
        heartbeatSession = session
        heartbeatPlayer = player
        heartbeatObserverToken = player.addPeriodicTimeObserver(
            forInterval: interval, queue: .main
        ) { [weak player, weak item] time in
            MainActor.assumeIsolated {
                guard let player, let item, player.currentItem === item,
                      player.timeControlStatus == .playing else { return }
                session.report(seconds: CMTimeGetSeconds(time))
            }
        }
        // Also send a final heartbeat when the item finishes naturally
        // — keeps the cloud history in sync with "watched to end" so
        // the user doesn't get re-prompted to resume next time.
        heartbeatEndObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak player, weak item] _ in
            MainActor.assumeIsolated {
                guard let self, let player, let item, self.player === player, player.currentItem === item else { return }
                session.report(seconds: self.playbackDuration ?? item.duration.seconds)
            }
        }
    }

    /// Tear down the periodic heartbeat observer. Called on load swap
    /// and `deinit` so a stale closure can't keep firing on the next
    /// video.
    private func stopHeartbeat() {
        if let transport = localProgressPlayer, let observer = localProgressObserver {
            transport.removeTimeObserver(observer)
            let seconds = transport.currentTime().seconds
            if let key = localProgressKey, !isPlaybackCompleted, seconds.isFinite, seconds > 0 {
                UserDefaults.standard.set(Int64(seconds * 1000), forKey: key)
            }
        }
        localProgressObserver = nil
        localProgressPlayer = nil
        localProgressKey = nil
        // The final sample and tokens belong to the source that installed them,
        // never to whichever video the route currently selects.
        heartbeatSession?.finish()
        heartbeatSession = nil
        if let token = heartbeatObserverToken {
            heartbeatPlayer?.removeTimeObserver(token)
            heartbeatObserverToken = nil
        }
        if let token = heartbeatEndObserverToken {
            NotificationCenter.default.removeObserver(token)
            heartbeatEndObserverToken = nil
        }
        heartbeatPlayer = nil
    }

    private func rejectLocalSource() {
        if let activeEntryID { rejectedEntries.insert(activeEntryID) }
        activeEntryID = nil
        localDirectory = nil
        isCurrentSourceOffline = false
        pageCache.clearPlaybackData()
    }

    private func loadOfflineSource(
        _ offline: OfflinePlaybackSource,
        item: FeedItemDTO,
        generation: UInt64,
        startedAt: CFTimeInterval
    ) async throws {
        let info = offline.play
        AppLog.info("player", "命中离线缓存，优先使用本地播放源", metadata: [
            "aid": String(item.aid),
            "cid": String(item.cid),
            "qn": String(info.quality),
            "audioQn": String(info.audioQuality),
            "storageMode": offline.metadata.storageMode ?? "-",
            "directory": offline.directory.path,
        ])

        let qualities = normalizedQualities(from: info)
        availableQualities = qualities.isEmpty
            ? [(info.quality, qualityLabel(for: info.quality))]
            : qualities
        availableAudioQualities = normalizedAudioQualities(from: info)
        currentAudioQn = info.audioQuality
        rememberPlayURL(info)

        let prep = try await prepareMedia(info, start: nil)
        guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else {
            prep.release()
            AppLog.debug("player", "丢弃过期离线播放器加载结果", metadata: [
                "aid": String(item.aid),
                "cid": String(item.cid),
            ])
            return
        }
        applyPresentationMetadata(to: prep.item, for: item)
        rememberActivePlayURL(info)
        currentQn = info.quality
        installPreparedPlayback(prep)

        let startupMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        var meta = prep.logSummary
        meta["aid"] = String(item.aid)
        meta["cid"] = String(item.cid)
        meta["quality"] = String(info.quality)
        meta["available"] = availableQualities.map { String($0.qn) }.joined(separator: ",")
        meta["streamType"] = info.streamType
        meta["videoCodec"] = info.videoCodec.isEmpty ? "-" : info.videoCodec
        meta["audioCodec"] = info.audioCodec.isEmpty ? "-" : info.audioCodec
        meta["separateAudio"] = info.audioUrl == nil ? "false" : "true"
        meta["prepMs"] = String(prep.totalElapsedMs)
        meta["startupMs"] = String(startupMs)
        meta["source"] = "offline"
        AppLog.info("player", "离线播放器已就绪", metadata: meta)
    }

    // A single VOD item can publish its precise duration after readiness.
    // Route changes, SwiftUI updates and lock-screen refreshes must not
    // query the remote player synchronously for each snapshot.
    private func observeDuration(of item: AVPlayerItem) {
        durationObservation = item.observe(\.duration, options: [.new]) { [weak self] item, change in
            guard let seconds = change.newValue?.seconds else { return }
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, !self.isClosing, self.durationObservation != nil,
                      self.player?.currentItem === item else { return }
                self.updateDuration(seconds)
            }
        }
        updateDuration(item.duration.seconds)
    }

    private func updateDuration(_ seconds: TimeInterval) {
        let duration = seconds.isFinite && seconds > 0 ? seconds : nil
        guard playbackDuration != duration else { return }
        playbackDuration = duration
        if isVideoReady { refreshSystemMediaSession() }
    }

    /// The item has buffered enough to render its first frame. The earlier
    /// generation guard ensures stale loads (rapid quality switches /
    /// dismissals) cannot resurrect a closed player.
    private func observeItemStatus(_ item: AVPlayerItem, generation: UInt64) {
        playbackStallTask?.cancel()
        playbackStallTask = nil
        stalledPlaybackSubscription = NotificationCenter.default.publisher(
            for: AVPlayerItem.playbackStalledNotification, object: item
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player?.currentItem === item,
                      self.isVideoReady, !self.isClosing else { return }
                MediaNetwork.shared.notePlaybackStall()
                self.scheduleStallRecovery(for: item, generation: generation)
            }
        }
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, change in
            // Keep this event's status: a queued .unknown event must not become
            // a second .readyToPlay handler while the first one is seeking.
            let status = change.newValue ?? item.status
            Task { @MainActor in
                guard let self, !self.isClosing, self.loadGeneration == generation,
                      let player = self.player, player.currentItem === item else { return }
                switch status {
                case .readyToPlay:
                    self.observeDuration(of: item)
                    self.isPlaybackCompleted = false
                    guard await self.applyPendingResume(to: player, item: item, generation: generation) else { return }
                    let starting = self.pendingStartItem === item
                    if starting {
                        self.pendingStartItem = nil
                        self.setExternalPlaybackAllowed(self.shouldOwnExternalPlayback)
                    }
                    self.isVideoReady = true
                    if starting, self.recoveryItem === item {
                        // AVFoundation may still finish a slow preparation after
                        // the timeout. Retain the pause and show the recovered video.
                        self.errorText = nil
                        self.verifyRecoveredDisplay(for: item)
                    }
                    self.refreshCastDanmaku()
                    self.configureInteractiveVideo()
                    if starting {
                        self.applyPlaybackIntent(to: player)
                        AppLog.debug("player", "初始播放源就绪", metadata: [
                            "sessionID": self.sessionID.uuidString, "foreground": String(self.shouldOwnExternalPlayback)
                        ])
                    }
                    if self.frameDisplayState.hasRenderedFrame || self.pictureInPicture.isCasting {
                        self.updateLoadingPresentation(for: player)
                    }
                    self.applyPendingArtworkIfNeeded()
                    self.configureSponsorBlock()
                    self.updatePausedForDetailCollapse()
                    self.startHeartbeatIfNeeded()
                    self.refreshSystemMediaSession()
                case .failed:
                    let detail = item.error?.localizedDescription ?? "unknown"
                    if !self.isCurrentSourceOffline, PlayerResumePolicy.isTransientNetworkError(item.error) {
                        AppLog.warning("player", "播放源报告网络错误，保留清晰度并尝试恢复", metadata: [
                            "detail": detail, "trigger": "item-network-failure"
                        ])
                        self.requestNetworkPathRecovery(trigger: "item-network-failure")
                        return
                    }
                    let failedCacheVariant = self.playURLCacheVariant()
                    self.pageCache.removePlayURL(
                        qn: self.currentQn,
                        audioQn: self.currentAudioQn,
                        variant: failedCacheVariant
                    )
                    AppLog.error("player", "AVPlayerItem 失败", error: item.error, metadata: [
                        "detail": detail,
                        "videoCodec": self.currentVideoCodec.isEmpty ? "-" : self.currentVideoCodec,
                        "codecPreference": self.playbackCodecPreference,
                    ])
                    guard !self.isClosing, self.loadGeneration == generation else { return }
                    if self.isCurrentSourceOffline {
                        self.rejectLocalSource()
                        await self.reload(trigger: "local-item-failed")
                        return
                    }
                    await self.exportActiveDiagnostics(reason: "AVPlayerItem failed: \(detail)", generation: generation)
                    guard !self.isClosing, self.loadGeneration == generation else { return }
                    if self.shouldAttemptAVCRecovery() {
                        self.didAttemptAVCRecovery = true
                        self.playbackCodecPreference = "avc"
                        self.pageCache.removePlayURL(
                            qn: self.currentQn,
                            audioQn: self.currentAudioQn,
                            variant: self.playURLCacheVariant(codecPreference: "avc")
                        )
                        AppLog.warning("player", "尝试自动恢复播放(切换 H.264)", metadata: [
                            "detail": detail,
                            "failedCodec": self.currentVideoCodec.isEmpty ? "-" : self.currentVideoCodec,
                            "qn": String(self.currentQn),
                            "nextCodecPreference": self.playbackCodecPreference,
                        ])
                        Task { await self.reload() }
                        self.refreshSystemMediaSession()
                        return
                    }
                    let failingQn = self.currentQn
                    let alreadyBlocked = failingQn > 0 && self.blockedQns.contains(failingQn)
                    if failingQn > 0, !alreadyBlocked {
                        self.blockedQns.insert(failingQn)
                        AppLog.warning("player", "尝试自动恢复播放(降档)", metadata: [
                            "detail": detail,
                            "blockedQn": String(failingQn),
                        ])
                        Task { await self.reload() }
                    } else if self.autoReloadAttempts < 1 {
                        self.autoReloadAttempts += 1
                        AppLog.warning("player", "尝试自动恢复播放", metadata: [
                            "detail": detail,
                            "attempt": String(self.autoReloadAttempts),
                        ])
                        Task { await self.reload() }
                    } else {
                        self.loadingPresentation.stop()
                        self.errorText = detail
                    }
                    self.refreshSystemMediaSession()
                default:
                    break
                }
            }
        }
    }

    /// AVPlayer can report a short stall while an in-flight range is still
    /// making progress. Reissuing the play command on the same item gives the
    /// native renderer a chance to consume that buffer without discarding the
    /// decoder and proxy. A source rebuild is reserved for a sustained wait.
    private func scheduleStallRecovery(for item: AVPlayerItem, generation: UInt64) {
        guard behaviorState.intent == .play, let player, player.currentItem === item else { return }
        playbackStallTask?.cancel()
        playbackStallTask = Task { @MainActor [weak self, weak player, weak item] in
            guard let self, let player, let item else { return }
            defer { if self.playbackStallTask != nil { self.playbackStallTask = nil } }
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
            guard !Task.isCancelled, !self.isClosing, self.loadGeneration == generation,
                  self.player === player, player.currentItem === item,
                  self.behaviorState.shouldHoldAudioSession, self.isVideoReady else { return }
            guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
            self.endTemporarySpeedBoost(on: player)
            player.playImmediately(atRate: max(0.1, self.desiredPlaybackRate))
            for delay in [500, 900, 1_300] {
                do { try await Task.sleep(for: .milliseconds(delay)) }
                catch { return }
                guard !Task.isCancelled, !self.isClosing, self.loadGeneration == generation,
                      self.player === player, player.currentItem === item,
                      self.behaviorState.intent == .play else { return }
                if player.timeControlStatus == .playing { return }
            }
            self.requestNetworkPathRecovery(trigger: "playback-stalled")
        }
    }

    private func shouldAttemptAVCRecovery() -> Bool {
        guard playbackCodecPreference != "avc", !didAttemptAVCRecovery else { return false }
        let codec = currentVideoCodec.lowercased()
        return codec.hasPrefix("hev1")
            || codec.hasPrefix("hvc1")
            || codec.hasPrefix("dvh1")
            || codec.hasPrefix("dvhe")
            || codec.hasPrefix("av01")
    }

    private func exportActiveDiagnostics(reason: String, generation: UInt64) async {
        guard !isClosing, loadGeneration == generation, let preparation = activePreparation else { return }
        if let url = await preparation.exportDiagnostics(reason) {
            AppLog.info("player", "播放器失败诊断文件已导出", metadata: [
                "path": url.path,
                "qn": String(currentQn),
            ])
        }
    }

    private func fetchPlayUrl(for item: FeedItemDTO, qn: Int64, audioQn: Int64) async throws -> PlayUrlDTO {
        if item.isPGC {
            return try await fetchPgcPlayUrl(item: item, qn: qn, audioQn: audioQn)
        }
        return try await fetchPlayUrl(aid: item.aid, bvid: item.bvid, cid: item.cid, qn: qn, audioQn: audioQn)
    }

    private func fetchPlayUrl(aid: Int64, bvid: String, cid: Int64, qn: Int64, audioQn: Int64) async throws -> PlayUrlDTO {
        let cacheVariant = playURLCacheVariant()
        if self.aid == aid,
           self.cid == cid,
           let cached = pageCache.playURL(qn: qn, audioQn: audioQn, variant: cacheVariant), !cached.url.hasPrefix("file://") {
            AppLog.debug("player", "命中播放页缓存的播放地址", metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "qn": String(qn),
                "audioQn": String(audioQn),
                "codecPreference": playbackCodecPreference,
            ])
            return cached
        }
        let cdnSelection = self.cdnSelection
        let codecPreference = self.playbackCodecPreference
        return try await PlayUrlPrefetcher.shared.value(
            aid: aid, bvid: bvid, cid: cid, qn: qn, audioQn: audioQn,
            cdn: cdnSelection, codecPreference: codecPreference
        )
    }

    private func fetchPgcPlayUrl(item: FeedItemDTO, qn: Int64, audioQn: Int64) async throws -> PlayUrlDTO {
        let cacheVariant = playURLCacheVariant()
        if self.aid == item.aid,
           self.cid == item.cid,
           let cached = pageCache.playURL(qn: qn, audioQn: audioQn, variant: cacheVariant), !cached.url.hasPrefix("file://") {
            AppLog.debug("player", "命中播放页缓存的 PGC 播放地址", metadata: [
                "aid": String(item.aid),
                "cid": String(item.cid),
                "epID": String(item.epID),
                "qn": String(qn),
                "audioQn": String(audioQn),
                "codecPreference": playbackCodecPreference,
            ])
            return cached
        }
        let cdnSelection = self.cdnSelection
        let codecPreference = self.playbackCodecPreference
        let info = try await CoreClient.shared.perform { core in
            try core.pgcPlayUrl(
                aid: item.aid,
                cid: item.cid,
                epID: item.epID,
                seasonID: item.seasonID,
                qn: qn,
                audioQn: audioQn,
                cdn: cdnSelection,
                codecPreference: codecPreference
            )
        }
        return info
    }

    private func rememberPlayURL(_ info: PlayUrlDTO) {
        currentVideoCodec = info.videoCodec
        pageCache.storePlayURL(info, variant: playURLCacheVariant())
    }

    private func rememberActivePlayURL(_ info: PlayUrlDTO) {
        if !offlineRoute, let interaction = info.interaction, interaction.graphVersion > 0 {
            activeInteractiveInfo = interaction
            isInteractiveVideo = true
        }
        currentVideoCodec = info.videoCodec
        activeLoudnessVolume = info.volume
        applyResolvedAudioVolume(animated: player != nil)
        if let width = info.videoWidth, let height = info.videoHeight, width > 0, height > 0 {
            currentVideoSizeHint = CGSize(width: width, height: height)
        }
        isCurrentSourceOffline = info.url.hasPrefix("file://")
        if !isCurrentSourceOffline { localDirectory = nil; activeEntryID = nil }
        availableSubtitles = info.subtitles
        viewPoints = info.viewPoints
    }

    private func configureInteractiveVideo() {
        guard !offlineRoute, let player, let item = player.currentItem else { return }
        if interactiveVideo.isTransitioning {
            interactiveVideo.replaceItemBinding(player: player, item: item)
            return
        }
        guard activeInteractiveInfo != nil else {
            let detail = pageCache.detailViewModel.view
            if isInteractiveVideo || (detail?.isInteractive == true && detail?.aid == aid) {
                isInteractiveVideo = true
                interactiveVideo.requireMetadata(player: player, item: item, bvid: bvid, cid: cid,
                                                 allowed: canUseInteractiveTimeline, presentationAllowed: canShowInteractivePrompt)
            }
            return
        }
        interactiveVideo.bind(player: player, item: item, bvid: bvid, cid: cid,
                              info: activeInteractiveInfo, allowed: canUseInteractiveTimeline, presentationAllowed: canShowInteractivePrompt)
    }

    func requireInteractiveVideo() {
        guard !offlineRoute, !isClosing else { return }
        isInteractiveVideo = true
        sponsorBindingTask?.cancel(); sponsorBlock.detach()
        configureInteractiveVideo()
    }

    /// Only the verified current story choice can call this path. Ordinary
    /// links keep their strict page/CID validation in VideoLinkRequest.
    private func switchInteractiveSegment(cid nextCID: Int64, resumePositionMs: Int64) async throws -> Bool {
        guard !isClosing, nextCID > 0, let current = lastLoadedItem,
              let player, let outgoing = player.currentItem, isInteractiveVideo else { return false }
        loadGeneration &+= 1
        let generation = loadGeneration
        let next = FeedItemDTO(aid: current.aid, bvid: current.bvid, cid: nextCID,
                               title: current.title, cover: current.cover, author: current.author,
                               durationSec: 0, play: current.play, danmaku: current.danmaku,
                               pubdate: current.pubdate, ownerMID: current.ownerMID, resumePositionMs: max(0, resumePositionMs))
        isLoading = true
        defer { if loadGeneration == generation { isLoading = false } }
        let qn = currentQn, audioQn = currentAudioQn
        let cdn = cdnSelection, codec = playbackCodecPreference
        // Restarting a story may reuse the CID after its graph has changed.
        // Fetch current metadata instead of the previous node's cached URL.
        let info = try await CoreClient.shared.perform {
            try $0.playUrl(aid: next.aid, bvid: next.bvid, cid: next.cid,
                          qn: qn, audioQn: audioQn, cdn: cdn, codecPreference: codec)
        }
        guard !isClosing, !Task.isCancelled, loadGeneration == generation,
              self.player === player, player.currentItem === outgoing else { return false }
        if let graph = info.interaction?.graphVersion, graph != activeInteractiveInfo?.graphVersion {
            throw InteractiveVideoCoordinator.StoryError("剧情图已更新，请重新打开视频")
        }
        let prep = try await prepareMedia(info, start: nil, nextCID: nextCID)
        guard !isClosing, !Task.isCancelled, loadGeneration == generation,
              self.player === player, player.currentItem === outgoing else { prep.release(); return false }
        stopHeartbeat()
        sponsorBindingTask?.cancel(); sponsorBlock.detach()
        itemStatusObservation = nil
        clearPlaybackCompletionObserver()
        suppressNextObservedPlaybackIntent(.pause)
        player.pause()
        endTemporarySpeedBoost(on: player)
        let previousPreparation = activePreparation
        // The old source must be unbound before its proxy lease is released.
        frameDisplayState.prepareForReplacement()
        player.replaceCurrentItem(with: nil)
        previousPreparation?.release()
        pageCache.clearPlaybackData()
        self.cid = nextCID; lastLoadedItem = next
        isVideoReady = false; isPlaybackCompleted = false; errorText = nil
        pendingResumeMs = max(0, resumePositionMs); pendingResumeIsLocal = true
        activePreparation = prep
        rememberPlayURL(info); rememberActivePlayURL(info)
        availableQualities = normalizedQualities(from: info)
        availableAudioQualities = normalizedAudioQualities(from: info)
        currentQn = info.quality; currentAudioQn = info.audioQuality
        applyPresentationMetadata(to: prep.item, for: next)
        player.replaceCurrentItem(with: prep.item)
        beginLoadingPresentation()
        observePlaybackCompletion(for: player)
        interactiveVideo.replaceItemBinding(player: player, item: prep.item)
        interactiveMediaRevision &+= 1
        // Do not expose choices or commit a checkpoint while the replacement
        // is still at time zero. Story state follows the completed native seek.
        try await PlayerItemReadiness.waitUntilReady(prep.item, player: player)
        guard !isClosing, !Task.isCancelled, loadGeneration == generation,
              self.player === player, player.currentItem === prep.item else { return false }
        guard await applyPendingResume(to: player, item: prep.item, generation: generation) else {
            throw InteractiveVideoCoordinator.StoryError(errorText ?? "剧情进度定位失败，请重试")
        }
        observeItemStatus(prep.item, generation: generation)
        isVideoReady = true
        refreshCastDanmaku()
        errorText = nil
        return true
    }

    private func videoSizeHint(from dimension: VideoDimensionDTO?) -> CGSize? {
        guard let dimension, dimension.isValid else { return nil }
        return CGSize(width: CGFloat(dimension.width), height: CGFloat(dimension.height))
    }

    private func playURLCacheVariant(codecPreference: String? = nil) -> String {
        "\(playbackCacheVariant)|codec=\(codecPreference ?? playbackCodecPreference)"
    }

    /// Both first load and a new timestamp for the same video consume this
    /// one-shot instruction. Quality changes retain their existing playhead.
    private func applyPendingResume(to player: AVPlayer, item: AVPlayerItem, generation: UInt64) async -> Bool {
        guard !isClosing, loadGeneration == generation,
              self.player === player, player.currentItem === item else { return false }
        guard let ms = pendingResumeMs else { return true }
        pendingResumeMs = nil
        let isLocal = pendingResumeIsLocal
        pendingResumeIsLocal = false
        let isExplicit = isLocal || lastLoadedItem?.resumePositionMs != nil
        let seconds = isLocal ? Double(max(0, ms)) / 1000 : PlayerResumePolicy.targetSeconds(
            milliseconds: ms, duration: playbackDuration ?? item.duration.seconds, isExplicit: isExplicit
        )
        let currentSeconds = player.currentTime().seconds
        if !PlayerResumePolicy.shouldSeek(to: seconds, current: currentSeconds) {
            if isLocal { applyPlaybackIntent(to: player) }
            AppLog.debug("player", "恢复位置已匹配，跳过重复定位", metadata: [
                "cid": String(cid), "targetSeconds": String(seconds)
            ])
            return true
        }
        let finished = await player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: isExplicit || seconds == 0 ? .zero : .init(seconds: 1, preferredTimescale: 600)
        )
        guard !isClosing, loadGeneration == generation,
              self.player === player, player.currentItem === item else { return false }
        if isLocal {
            guard finished else {
                pendingResumeMs = ms
                pendingResumeIsLocal = true
                errorText = "播放进度恢复失败，请重试"
                isLoading = false
                return false
            }
            applyPlaybackIntent(to: player)
        }
        AppLog.info("player", "播放进度定位完成", metadata: [
            "aid": String(aid), "cid": String(cid),
            "requestedResumeMs": String(ms), "targetSeconds": String(seconds),
            "actualSeconds": String(player.currentTime().seconds), "finished": String(finished),
        ])
        return true
    }

    private func currentPlaybackTimeForRecovery() -> CMTime {
        if pendingResumeIsLocal, let pendingResumeMs {
            return CMTime(seconds: Double(pendingResumeMs) / 1000, preferredTimescale: 600)
        }
        guard let player else {
            if let pendingResumeMs, pendingResumeMs > 0 {
                return CMTime(seconds: Double(pendingResumeMs) / 1000.0, preferredTimescale: 600)
            }
            return .zero
        }
        let current = player.currentTime()
        if current.isValid, !current.isIndefinite {
            return current
        }
        if let pendingResumeMs, pendingResumeMs > 0 {
            return CMTime(seconds: Double(pendingResumeMs) / 1000.0, preferredTimescale: 600)
        }
        return .zero
    }

    private func recoverPlaybackFromPageCacheIfPossible(trigger: String) async -> Bool {
        guard !isClosing else { return true }
        guard !isRecoveringPlaybackFromPageCache else { return true }
        // An empty item belongs to an in-flight load/quality/audio switch.
        // That operation owns the next source; recovery must not compete.
        guard let previousPlayer = player else { return false }
        guard let previousItem = previousPlayer.currentItem else { return true }
        let cacheVariant = playURLCacheVariant()
        guard currentQn > 0,
              let info = pageCache.playURL(qn: currentQn, audioQn: currentAudioQn, variant: cacheVariant) else {
            AppLog.debug("player", "播放页缓存未命中，无法直接恢复播放源", metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "trigger": trigger,
                "qn": String(currentQn),
                "audioQn": String(currentAudioQn),
                "codecPreference": playbackCodecPreference,
            ])
            return false
        }

        guard !isClosing else { return true }
        isRecoveringPlaybackFromPageCache = true
        defer { isRecoveringPlaybackFromPageCache = false }

        let generation = loadGeneration
        let expectedAid = aid
        let expectedCid = cid
        let expectedQn = currentQn
        let expectedAudioQn = currentAudioQn
        let resumeAt = currentPlaybackTimeForRecovery()

        AppLog.info("player", "尝试使用播放页缓存恢复播放源", metadata: [
            "aid": String(aid),
            "cid": String(cid),
            "trigger": trigger,
            "qn": String(info.quality),
            "audioQn": String(info.audioQuality),
            "codecPreference": playbackCodecPreference,
            "resumeSec": String(format: "%.3f", CMTimeGetSeconds(resumeAt)),
        ])

        do {
            let prep = try await prepareMedia(info, start: resumeAt.seconds)
            guard isCurrentLoad(generation, aid: expectedAid, cid: expectedCid),
                  player === previousPlayer, previousPlayer.currentItem === previousItem,
                  currentQn == expectedQn, currentAudioQn == expectedAudioQn else {
                prep.release()
                return true
            }

            if let item = lastLoadedItem {
                applyPresentationMetadata(to: prep.item, for: item)
            }

            isVideoReady = false
            errorText = nil
            stopHeartbeat()
            itemStatusObservation = nil

            let previousPreparation = activePreparation
            // Retire old KVO before pausing so it cannot change the new intent.
            MediaNetwork.shared.waiting(sessionID, false)
            playerTimeControlObservation?.invalidate()
            playerTimeControlObservation = nil
            let playbackRate = temporaryPlaybackRateRestore ?? previousPlayer.preferredPlaybackRate
            previousPlayer.pause()
            endTemporarySpeedBoost(on: previousPlayer)
            clearPlaybackCompletionObserver()
            frameDisplayState.prepareForReplacement()
            loadStart = CACurrentMediaTime()
            pendingStartItem = prep.item
            trackRecovery(of: prep.item)
            let targetPlayer: AVPlayer
            if previousPlayer.status == .failed {
                previousPlayer.replaceCurrentItem(with: nil)
                targetPlayer = makePreparingPlayer(for: prep.item)
            } else {
                targetPlayer = previousPlayer
                targetPlayer.replaceCurrentItem(with: prep.item)
            }
            targetPlayer.defaultRate = playbackRate

            activePreparation = prep
            rememberActivePlayURL(info)
            if resumeAt.seconds.isFinite, resumeAt.seconds >= 0 {
                pendingResumeMs = Int64(resumeAt.seconds * 1000)
                pendingResumeIsLocal = true
            }
            observeItemStatus(prep.item, generation: generation)
            setPlayer(targetPlayer)
            previousPreparation?.release()
            applyPlaybackIntent(to: targetPlayer)
            refreshSystemMediaSession()

            AppLog.info("player", "恢复播放源已安装，等待就绪并定位进度", metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "trigger": trigger,
                "reusedPlayer": String(targetPlayer === previousPlayer),
                "qn": String(info.quality),
                "audioQn": String(info.audioQuality),
                "codecPreference": playbackCodecPreference,
            ])
            return true
        } catch {
            guard isCurrentLoad(generation, aid: expectedAid, cid: expectedCid),
                  player === previousPlayer, previousPlayer.currentItem === previousItem,
                  currentQn == expectedQn, currentAudioQn == expectedAudioQn else { return true }
            pageCache.removePlayURL(qn: info.quality, audioQn: info.audioQuality, variant: cacheVariant)
            AppLog.warning("player", "播放页缓存恢复失败，已回退到常规重载路径", metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "trigger": trigger,
                "qn": String(info.quality),
                "audioQn": String(info.audioQuality),
                "codecPreference": playbackCodecPreference,
                "error": error.localizedDescription,
            ])
            return false
        }
    }

    private func isCurrentLoad(_ generation: UInt64, aid: Int64, cid: Int64) -> Bool {
        !isClosing && !Task.isCancelled && generation == loadGeneration && self.aid == aid && self.cid == cid
    }

    private func normalizedQualities(from info: PlayUrlDTO) -> [(qn: Int64, label: String)] {
        if offlineRoute, let item = lastLoadedItem {
            let versions = OfflineDownloadService.shared.availableVersions(for: item).filter { !rejectedEntries.contains($0.id) }
            return Set(versions.map(\.qn)).sorted(by: >).map { ($0, qualityLabel(for: $0)) }
        }
        let pairs = zip(info.acceptQuality, info.acceptDescription)
            .map { (qn: $0.0, label: $0.1) }
        let merged = Dictionary(uniqueKeysWithValues: pairs.map { ($0.qn, $0.label) })
        return merged.keys.sorted(by: >).map { ($0, merged[$0] ?? qualityLabel(for: $0)) }
    }

    private func resolveTargetQn(preferredQn: Int64,
                                 qualities: [(qn: Int64, label: String)],
                                 fallback: Int64) -> Int64 {
        let codes = Set(qualities.map(\.qn)).union([fallback])
        let sorted = codes.sorted(by: >)
        guard let absoluteHighest = sorted.first else { return fallback }
        // Filter against (a) what the device's decoder + display chain
        // can actually play and (b) qns that AVPlayer has already
        // refused this session (typically HDR/DV/8K variants the
        // device claims to support but actually chokes on for this
        // particular asset). Keeping unsupported qns out of the auto
        // pick is what saves us from CoreMedia -12927.
        let playable = sorted.filter { Self.deviceSupports(qn: $0) && !blockedQns.contains($0) }
        let highest = playable.first ?? absoluteHighest
        guard preferredQn > 0 else { return highest }
        return playable.first(where: { $0 <= preferredQn })
            ?? sorted.first(where: { $0 <= preferredQn })
            ?? highest
    }

    /// Static device capability map. We only block qns that the device
    /// can never play; codec-level surprises (e.g. an asset that
    /// advertises HDR but actually fails) are caught dynamically by
    /// `blockedQns` once AVPlayer reports the failure.
    ///
    /// qn → required capability:
    /// * 125 = HDR10/HLG  → `AVPlayer.availableHDRModes` includes hdr10/hlg
    /// * 126 = Dolby Vision → availableHDRModes includes dolbyVision
    /// * 127 = 8K — no clean public API to detect 8K HEVC decode; we
    ///   trust upstream and rely on the dynamic blocklist if it fails.
    private static func deviceSupports(qn: Int64) -> Bool {
        switch qn {
        case 125: return hdrCapability.allowsHDR
        case 126: return hdrCapability.allowsDolbyVision
        default:  return true
        }
    }

    private struct HDRCapability {
        let allowsHDR: Bool
        let allowsDolbyVision: Bool
    }

    private static let hdrCapability: HDRCapability = {
        let modes = AVPlayer.availableHDRModes
        return HDRCapability(
            allowsHDR: modes.contains(.hdr10) || modes.contains(.hlg) || modes.contains(.dolbyVision),
            allowsDolbyVision: modes.contains(.dolbyVision)
        )
    }()

    private func qualityLabel(for qn: Int64) -> String {
        switch qn {
        case 127: return "8K"
        case 126: return "杜比"
        case 125: return "HDR"
        case 120: return "4K"
        case 116: return "1080P60"
        case 112: return "1080P+"
        case 80: return "1080P"
        case 74: return "720P60"
        case 64: return "720P"
        case 32: return "480P"
        case 16: return "360P"
        case 6: return "240P"
        default: return "画质 \(qn)"
        }
    }

    private func normalizedAudioQualities(from info: PlayUrlDTO) -> [(qn: Int64, label: String)] {
        if offlineRoute, let item = lastLoadedItem {
            let versions = OfflineDownloadService.shared.availableVersions(for: item).filter {
                $0.qn == info.quality && $0.audioQn > 0 && !rejectedEntries.contains($0.id)
            }
            return Set(versions.map(\.audioQn)).sorted { audioQualityRank($0) > audioQualityRank($1) }
                .map { ($0, audioQualityLabel(for: $0)) }
        }
        var merged: [Int64: String] = [:]
        for (index, qn) in info.acceptAudioQuality.enumerated() {
            let explicitLabel = index < info.acceptAudioDescription.count ? info.acceptAudioDescription[index] : ""
            merged[qn] = explicitLabel.isEmpty ? audioQualityLabel(for: qn) : explicitLabel
        }
        if info.audioQuality > 0 {
            merged[info.audioQuality] = info.audioQualityLabel.isEmpty
                ? audioQualityLabel(for: info.audioQuality)
                : info.audioQualityLabel
        }
        return merged.keys
            .sorted { audioQualityRank($0) > audioQualityRank($1) }
            .map { ($0, merged[$0] ?? audioQualityLabel(for: $0)) }
    }

    private func audioQualityRank(_ qn: Int64) -> Int {
        switch qn {
        case 100010: return 800
        case 100009: return 700
        case 100008: return 600
        case 30251: return 500
        case 30250, 30255: return 400
        case 30280: return 300
        case 30232: return 200
        case 30216: return 100
        default: return 0
        }
    }

    private func audioQualityLabel(for qn: Int64) -> String {
        switch qn {
        case 100010: return "100010"
        case 100009: return "100009"
        case 100008: return "100008"
        case 30251: return "Hi-Res无损"
        case 30250, 30255: return "杜比全景声"
        case 30280: return "192K"
        case 30232: return "132K"
        case 30216: return "64K"
        default: return "音质 \(qn)"
        }
    }

    @discardableResult
    func applyPresentationMetadata(to playerItem: AVPlayerItem, for item: FeedItemDTO) -> Task<Void, Never> {
        pendingArtwork = nil
        let title = item.title
        let author = item.author
        let coverURL = artwork(for: item)
        playerItem.externalMetadata = Self.makeExternalMetadata(title: title,
                                                                author: author,
                                                                artworkData: nil)
        return Task { [weak self, weak playerItem] in
            guard let artworkData = await PlayerArtworkStore.shared.load(from: coverURL),
                  let self, !self.isClosing, let playerItem, self.activePreparation?.item === playerItem else { return }
            self.pendingArtwork = (ObjectIdentifier(playerItem),
                                   Self.makeExternalMetadata(title: title, author: author, artworkData: artworkData))
            self.applyPendingArtworkIfNeeded()
        }
    }

    // Title and artist are installed before the player sees the item. Even
    // cached artwork can arrive during inspection or after navigation. Defer
    // that second property write until this item owns a ready presentation.
    private func applyPendingArtworkIfNeeded() {
        guard let pendingArtwork, isVideoReady, shouldOwnExternalPlayback,
              let item = activePreparation?.item, pendingArtwork.itemID == ObjectIdentifier(item),
              player?.currentItem === item else { return }
        self.pendingArtwork = nil
        item.externalMetadata = pendingArtwork.metadata
    }

    private static func makeExternalMetadata(title: String,
                                             author: String,
                                             artworkData: Data?) -> [AVMetadataItem] {
        var metadata: [AVMetadataItem] = [
            makeTextMetadata(identifier: .commonIdentifierTitle, value: title),
        ]
        if !author.isEmpty {
            metadata.append(makeTextMetadata(identifier: .commonIdentifierArtist, value: author))
        }
        if let artworkData {
            metadata.append(makeBinaryMetadata(identifier: .commonIdentifierArtwork,
                                               value: artworkData as NSData,
                                               dataType: kCMMetadataBaseDataType_PNG as String))
        }
        return metadata
    }

    private static func makeTextMetadata(identifier: AVMetadataIdentifier,
                                         value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.extendedLanguageTag = "und"
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return item
    }

    private static func makeBinaryMetadata(identifier: AVMetadataIdentifier,
                                           value: NSData,
                                           dataType: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value
        item.dataType = dataType
        return item
    }
}
