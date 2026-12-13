import SwiftUI
import Combine
import AVKit
import AVFoundation
import UIKit

private func resolvePlayableItemIfNeeded(_ item: FeedItemDTO) async throws -> FeedItemDTO {
    guard !item.isPGC else { return item }
    guard item.cid <= 0 || item.aid <= 0 || item.linkSelection != nil else { return item }
    if let local = await OfflineDownloadService.shared.resolveLocalLink(item) { return local }
    let view = try await VideoDetailRepository.shared.detail(aid: item.aid, bvid: item.bvid)
    return try VideoLinkRequest.resolve(item, using: view)
}

@MainActor
final class PlayerViewModel: ObservableObject, PlayerSystemMediaSessionOwner {
    @Published var isLoading = true
    @Published var errorText: String?
    @Published private(set) var player: AVPlayer?
    /// `true` once the active `AVPlayerItem` has reached `.readyToPlay`.
    /// The view shows a loading spinner until this flips, so users never
    /// see AVKit's empty native chrome with a phantom pause icon while
    /// the master playlist + init segment are still loading from the
    /// local proxy.
    @Published private(set) var isVideoReady = false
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
    @Published private(set) var prefersScreenMirroring = false
    @Published private(set) var isPausedForDetailCollapse = false
    @Published private(set) var playbackCompletionSignal = 0
    @Published private(set) var isInteractiveVideo = false
    @Published private(set) var interactiveMediaRevision = 0
    private let holdSpeedRate: Float = 2.0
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
    private var systemTimelineSubscription: AnyCancellable?
    private var itemStatusObservation: NSKeyValueObservation?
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
    private var activePreparation: EnginePreparation?
    private let sessionID: PlayerSessionID
    private var behaviorState = PlayerSessionBehaviorState()
    private var playbackIntentRevision = UUID()
    private var playerTimeControlObservation: PlayerTimeControlObservation?
    private var isPlaybackCompleted = false
    private var settlingCompletion = false
    private var loadStart: TimeInterval?
    private var waitStart: TimeInterval?

    func firstFrameReady(_ item: AVPlayerItem) {
        guard let loadStart, player?.currentItem === item else { return }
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
    private var dismissalFadeTask: Task<Void, Never>?
    private var audioVolumeRampTask: Task<Void, Never>?
    private var foregroundRecoveryTask: Task<Void, Never>?

    init(sessionID: PlayerSessionID = PlayerSessionID(), initialPlayer: AVPlayer? = nil) {
        self.sessionID = sessionID
        if let initialPlayer { setPlayer(initialPlayer) }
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
                  seconds <= item.duration.seconds else { return false }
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
                player.volume = 0
                player.pause()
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
        metadata["externalPlayback"] = String(player?.isExternalPlaybackActive == true)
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
        aid = item.aid; cid = item.cid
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
        isPlaybackCompleted = false
        currentAudioQn = requestedAudioQn
        isLoading = true; errorText = nil; isVideoReady = false; isPausedForDetailCollapse = false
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
        do {
            while let offline = await OfflineDownloadService.shared.playbackSource(
                for: item, preferredQn: preferredQn, audioQn: requestedAudioQn,
                excluding: rejectedEntries, exactEntry: offlineOnly
            ) {
                guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
                do {
                    activeEntryID = offline.metadata.id
                    localDirectory = offline.directory
                    if pendingResumeMs == nil {
                        pendingResumeMs = (UserDefaults.standard.object(forKey: progressKey) as? NSNumber)?.int64Value
                    }
                    try await loadOfflineSource(offline, item: item, generation: generation, startedAt: startedAt)
                    if isCurrentLoad(generation, aid: item.aid, cid: item.cid) { isLoading = false }
                    return
                } catch {
                    guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
                    rejectLocalSource()
                    AppLog.warning("player", "本地媒体无法解析，尝试其他可用版本")
                }
            }
            guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
            if offlineOnly { throw OfflineDownloadError.message("离线文件不可用或已损坏") }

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
            let finalQualities = normalizedQualities(from: info).isEmpty ? qualities : normalizedQualities(from: info)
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
            if !isSameVideo {
                self.pendingResumeMs = PlayerResumePolicy.initialResumeMilliseconds(
                    previous: previousItem,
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
            let player = AVPlayer(playerItem: prep.item)
            configureExternalPlayback(for: player)
            // Leave `automaticallyWaitsToMinimizeStalling` at its
            // default (`true`). With our HLS proxy AVPlayer needs to
            // fetch the master + media playlists and the init
            // segment before it can emit frames; forcing the flag
            // off makes it call `play()` before there is anything
            // to render and the playback gets stuck at rate=1 with
            // no frames (the user has to tap once to unstick it).
            self.activePreparation = prep
            observeItemStatus(prep.item, generation: generation)
            setPlayer(player)
            applyPlaybackIntent(to: player)
            let startupMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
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
        } catch {
            guard isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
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

    /// Re-runs `load(...)` for the most recently loaded item after an
    /// automatic playback recovery decides the current source is unusable.
    func reload(trigger: String = "automatic-recovery") async {
        guard !isClosing, let item = lastLoadedItem else { return }
        AppLog.info("player", "重新加载播放源", metadata: [
            "aid": String(item.aid),
            "cid": String(item.cid),
            "trigger": trigger,
        ])
        // Force `load` past its idempotency check by clearing the
        // currently-loaded coordinates and tearing down the player.
        let priorAttempts = autoReloadAttempts
        stopHeartbeat()
        clearPlaybackCompletionObserver()
        suppressNextObservedPlaybackIntent(.pause)
        itemStatusObservation = nil
        if let player {
            player.pause()
            endTemporarySpeedBoost(on: player)
            clearPlaybackCompletionObserver()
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
        // `load(...)` zeroes the counter; preserve our caller's tally
        // so a chain of failed reloads cannot loop indefinitely.
        autoReloadAttempts = max(autoReloadAttempts, priorAttempts)
    }

    /// Whether the engine still owns a live proxy stream. False after
    /// iOS suspends the app long enough to kill the listener.
    private func isEngineAlive() async -> Bool {
        if let asset = activePreparation?.item.asset as? AVURLAsset, asset.url.isFileURL { return true }
        return await HLSProxyEngine.shared.isAlive()
    }

    func handle(_ event: PlayerSessionEvent) {
        guard !isClosing || event == .interfaceDeactivated || event.isPictureInPictureStop else { return }
        defer {
            sponsorBlock.playbackStateChanged(allowed: canUseSponsorTimeline)
            interactiveVideo.playbackStateChanged(allowed: canUseInteractiveTimeline, presentationAllowed: canShowInteractivePrompt)
        }
        switch event {
        case .interfaceActivated:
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
            applyPlaybackIntent()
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
        let duration = player?.currentItem?.duration.seconds ?? 0
        return PlayerNowPlayingMetadata(
            title: item.title,
            artist: item.author,
            artworkURL: artwork(for: item),
            duration: duration.isFinite && duration > 0 ? duration : (item.durationSec > 0 ? TimeInterval(item.durationSec) : nil)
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
    }

    var shouldExposeSystemMediaSession: Bool {
        guard player != nil, nowPlayingMetadata != nil else { return false }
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
              seconds.isFinite, seconds >= 0, seconds <= item.duration.seconds else { return false }
        sponsorBlock.userWillSeek(to: seconds)
        // Leave playback intent untouched, including a paused seek away from EOF.
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player, weak item] finished in
            Task { @MainActor in
                guard finished, let self, !self.isClosing, let player, let item,
                      self.player === player, player.currentItem === item else { return }
                if player.currentTime() < item.duration { self.isPlaybackCompleted = false }
                self.refreshSystemMediaSession()
            }
        }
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
        defer { settlingCompletion = false }
        isPlaybackCompleted = true
        MediaNetwork.shared.waiting(sessionID, false)
        waitStart = nil
        // Stop transport before restoring the default rate. A live rate write
        // here can synchronously re-enter KVO as an apparent native replay.
        player?.pause()
        handle(.playbackIntentChanged(.pause))
        refreshSystemMediaSession()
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
        guard !isClosing, foregroundRecoveryTask == nil, let trackedPlayer = player else { return }
        let generation = loadGeneration
        let trackedItem = trackedPlayer.currentItem
        // Once recovery starts replacing a source it belongs to this session,
        // not to the scene's active/inactive cycle or a SwiftUI view instance.
        foregroundRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.foregroundRecoveryTask = nil }
            guard !Task.isCancelled, !self.isClosing, self.loadGeneration == generation,
                  self.player === trackedPlayer, trackedPlayer.currentItem === trackedItem else { return }
            await self.recoverAfterSystemTransitionIfNeeded(
                trigger: "foreground-active", inactiveDuration: inactiveDuration,
                presentationNeedsRecovery: presentationNeedsRecovery
            )
        }
    }

    private func recoverAfterSystemTransitionIfNeeded(trigger: String,
                                               inactiveDuration: TimeInterval,
                                               presentationNeedsRecovery: Bool = false) async {
        guard !isClosing else { return }
        guard behaviorState.isInterfacePresentingPlayer else { return }
        guard let trackedPlayer = player else { return }

        let generation = loadGeneration
        let trackedItem = trackedPlayer.currentItem
        let engineAlive = await isEngineAlive()
        guard !Task.isCancelled, !isClosing, loadGeneration == generation,
              player === trackedPlayer, trackedPlayer.currentItem === trackedItem,
              behaviorState.isInterfacePresentingPlayer else { return }

        let recoveryAction = behaviorState.systemTransitionRecoveryAction(
            inactiveDuration: inactiveDuration,
            engineIsAlive: engineAlive,
            sourceIsOffline: isCurrentSourceOffline,
            itemHasFailed: trackedItem?.status == .failed,
            presentationNeedsRecovery: presentationNeedsRecovery
        )
        switch recoveryAction {
        case .none:
            return
        case .rebuildSource:
            let reason = engineAlive ? "suspended-presentation" : "engine-dead"
            await rebuildPlaybackSourcePreservingPosition(trigger: "\(trigger)-\(reason)")
            return
        case .verifyPlaybackProgress:
            break
        }

        let baselineSeconds = trackedPlayer.currentTime().seconds
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard !Task.isCancelled,
              !isClosing,
              player === trackedPlayer,
              trackedPlayer.currentItem === trackedItem,
              shouldHoldAudioSession else { return }

        let currentSeconds = trackedPlayer.currentTime().seconds
        let madeProgress = baselineSeconds.isFinite
            && currentSeconds.isFinite
            && currentSeconds - baselineSeconds >= 0.2
        guard !madeProgress else { return }

        AppLog.warning("player", "前台恢复后播放无进度，刷新播放源", metadata: playbackDebugMetadata(for: trackedPlayer, extra: [
            "trigger": trigger,
            "inactiveMs": String(Int(inactiveDuration * 1000)),
            "itemStatus": String(trackedItem?.status.rawValue ?? -1),
            "bufferEmpty": String(trackedItem?.isPlaybackBufferEmpty ?? false),
            "likelyToKeepUp": String(trackedItem?.isPlaybackLikelyToKeepUp ?? false),
        ]))
        await rebuildPlaybackSourcePreservingPosition(trigger: "\(trigger)-stalled")
    }

    private func rebuildPlaybackSourcePreservingPosition(trigger: String) async {
        let generation = loadGeneration
        let expectedAid = aid
        let expectedCid = cid
        let trackedPlayer = player
        let trackedItem = trackedPlayer?.currentItem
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

    private func prepareMedia(_ info: PlayUrlDTO, start: Double?) async throws -> EnginePreparation {
        let position = start ?? PlayerResumePolicy.targetSeconds(milliseconds: pendingResumeMs ?? 0,
            duration: Double(info.durationMs) / 1000, isExplicit: pendingResumeIsLocal || lastLoadedItem?.resumePositionMs != nil)
        return try await engine.makeItem(for: info, startSeconds: position.isFinite ? max(0, position) : 0,
                                         automatic: cdnSelection == MediaCDNService.auto.rawValue)
    }

    // Keep this choice with the playback session, including quality changes
    // and decoder rebuilds. A new page should still offer normal AirPlay.
    func setScreenMirroringPreferred(_ enabled: Bool) {
        guard !isClosing, prefersScreenMirroring != enabled else { return }
        prefersScreenMirroring = enabled
        if let player { configureExternalPlayback(for: player) }
        AppLog.info("player", "更新投屏兼容模式", metadata: ["enabled": String(enabled)])
    }

    private func configureExternalPlayback(for player: AVPlayer) {
        // The user starts iOS Screen Mirroring from Control Center. Do not
        // hand the decoder back to a receiver that ignores seeks or speed.
        player.allowsExternalPlayback = !prefersScreenMirroring
        player.usesExternalPlaybackWhileExternalScreenIsActive = !prefersScreenMirroring
        // iOS 15+ supports continuing audiovisual playback without removing
        // the player's display binding. The app already has background audio
        // capability and owns its playback audio session.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    func reapplyPlaybackBehavior(to targetPlayer: AVPlayer? = nil) {
        applyPlaybackIntent(to: targetPlayer)
    }

    var canBeginTemporarySpeedBoost: Bool {
        guard !isClosing else { return false }
        guard let player else { return false }
        return player.timeControlStatus == .playing || player.rate > 0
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
        guard animated, abs(startVolume - targetVolume) >= 0.002 else {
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
        guard !isClosing, !interactiveVideo.isTransitioning, let player else { return }
        let generation = loadGeneration
        let resumeAt = player.currentTime()
        AppLog.info("player", "开始切换清晰度", metadata: [
            "aid": String(aid),
            "cid": String(cid),
            "fromQn": String(currentQn),
            "toQn": String(qn),
        ])
        do {
            stopHeartbeat()
            // Detach the active item and its KVO BEFORE tearing the
            // proxy down. Otherwise the old item's resource loader
            // starts getting 404s the instant the token is gone, the
            // item flips to `.failed`, and our `observeItemStatus`
            // auto-reload kicks in mid-switch and races the new
            // `makeItem` we are about to await.
            isVideoReady = false
            itemStatusObservation = nil
            suppressNextObservedPlaybackIntent(.pause)
            player.pause()
            endTemporarySpeedBoost(on: player)
            clearPlaybackCompletionObserver()
            player.replaceCurrentItem(with: nil)
            activePreparation?.release()
            activePreparation = nil
            // Releasing the previous source before allocating the new
            // one keeps the proxy token table from growing across
            // switches without tearing down other tab's retained players.
            let info: PlayUrlDTO
            if let item = lastLoadedItem {
                let offline = await OfflineDownloadService.shared.playbackSource(
                    for: item,
                    preferredQn: qn,
                    audioQn: currentAudioQn,
                    excluding: rejectedEntries
                )
                guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
                if let offline, offline.metadata.qn == qn {
                    info = offline.play
                    activeEntryID = offline.metadata.id
                    localDirectory = offline.directory
                    AppLog.info("player", "清晰度切换命中离线缓存", metadata: [
                        "aid": String(item.aid),
                        "cid": String(item.cid),
                        "qn": String(qn),
                    ])
                } else {
                    guard !offlineRoute else { throw OfflineDownloadError.message("没有可用的离线版本") }
                    info = try await fetchPlayUrl(for: item, qn: qn)
                }
            } else {
                info = try await fetchPlayUrl(aid: aid, cid: cid, qn: qn)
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
            observeItemStatus(prep.item, generation: generation)
            player.replaceCurrentItem(with: prep.item)
            observePlaybackCompletion(for: player)
            await player.seek(to: resumeAt, toleranceBefore: .zero, toleranceAfter: .zero)
            guard isCurrentLoad(generation, aid: aid, cid: cid),
                  self.player === player, player.currentItem === prep.item else { return }
            applyPlaybackIntent(to: player)
            self.availableQualities = normalizedQualities(from: info)
            self.currentQn = info.quality
            self.availableAudioQualities = normalizedAudioQualities(from: info)
            self.currentAudioQn = info.audioQuality
            var meta = prep.logSummary
            meta["aid"] = String(aid)
            meta["cid"] = String(cid)
            meta["quality"] = String(info.quality)
            meta["resumeSec"] = String(format: "%.3f", resumeAt.seconds)
            meta["streamType"] = info.streamType
            meta["videoCodec"] = info.videoCodec.isEmpty ? "-" : info.videoCodec
            meta["audioCodec"] = info.audioCodec.isEmpty ? "-" : info.audioCodec
            meta["audioQuality"] = String(info.audioQuality)
            meta["audioQualityLabel"] = info.audioQualityLabel.isEmpty ? "-" : info.audioQualityLabel
            meta["availableAudio"] = availableAudioQualities.map { String($0.qn) }.joined(separator: ",")
            meta["separateAudio"] = info.audioUrl == nil ? "false" : "true"
            meta["prepMs"] = String(prep.totalElapsedMs)
            AppLog.info("player", "清晰度切换成功", metadata: meta)
            if let msg = info.debugMessage {
                AppLog.warning("player", "core 返回调试信息", metadata: ["detail": msg])
            }
        } catch {
            guard isCurrentLoad(generation, aid: aid, cid: cid) else { return }
            errorText = error.localizedDescription
            AppLog.error("player", "清晰度切换失败", error: error, metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "toQn": String(qn),
            ])
        }
    }

    func teardown() {
        pictureInPicture.reset()
        isClosing = true
        interactiveVideo.reset()
        sponsorBindingTask?.cancel()
        sponsorBlock.detach()
        foregroundRecoveryTask?.cancel()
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
            player.volume = 0
            player.pause()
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

    func prepareForDismissal() {
        if behaviorState.pictureInPictureIsActive {
            handle(.interfaceDeactivated)
            return
        }
        guard !isClosing else { return }
        isClosing = true
        interactiveVideo.reset()
        sponsorBindingTask?.cancel()
        sponsorBlock.detach()
        foregroundRecoveryTask?.cancel()
        loadGeneration &+= 1
        clearTransientPauseSuppression()
        clearPausedForDetailCollapse()
        itemStatusObservation = nil
        stopHeartbeat()
        clearPlaybackCompletionObserver()
        PlayerPlaybackCoordinator.shared.unregister(self)
        PlayerNowPlayingCoordinator.shared.unregister(self)
        fadeOutAndPauseForDismissal()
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
        player.replaceCurrentItem(with: nil)
        activePreparation?.release()
        activePreparation = nil
    }

    private func setPlayer(_ newPlayer: AVPlayer?) {
        if newPlayer == nil { pictureInPicture.reset() }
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
        player = newPlayer
        updatePausedForDetailCollapse(from: newPlayer)
        if let newPlayer {
            if behaviorState.interfaceIsActive,
               PlayerRuntimeCoordinator.shared.isForeground(routeID: sessionID) {
                PlayerPlaybackCoordinator.shared.activate(self)
            }
            newPlayer.volume = audioVolumeLinear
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
        MediaNetwork.shared.waiting(sessionID, !isCurrentSourceOffline && status == .waitingToPlayAtSpecifiedRate)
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
           let item = player.currentItem, item.duration.seconds.isFinite,
           player.currentTime().seconds >= item.duration.seconds - 0.05 {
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
        guard !isClosing else { return }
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
            guard targetPlayer.timeControlStatus == .paused || targetPlayer.rate == 0 else { return }
            AppLog.debug("player", "向 AVPlayer 下发播放命令", metadata: playbackDebugMetadata(for: targetPlayer, extra: [
                "command": "play",
                "commandRate": String(rate),
            ]))
            suppressNextObservedPlaybackIntent(.play)
            targetPlayer.playImmediately(atRate: rate)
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
        ) { [weak player, weak item] _ in
            MainActor.assumeIsolated {
                guard let player, let item, player.currentItem === item else { return }
                session.report(seconds: CMTimeGetSeconds(item.duration))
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
        let player = AVPlayer(playerItem: prep.item)
        configureExternalPlayback(for: player)
        activePreparation = prep
        observeItemStatus(prep.item, generation: generation)
        setPlayer(player)
        applyPlaybackIntent(to: player)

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

    /// item has buffered enough to render its first frame. The earlier
    /// generation guard ensures stale loads (rapid quality switches /
    /// dismissals) cannot resurrect a closed player.
    private func observeItemStatus(_ item: AVPlayerItem, generation: UInt64) {
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, change in
            // Keep this event's status: a queued .unknown event must not become
            // a second .readyToPlay handler while the first one is seeking.
            let status = change.newValue ?? item.status
            Task { @MainActor in
                guard let self, !self.isClosing, self.loadGeneration == generation,
                      let player = self.player, player.currentItem === item else { return }
                switch status {
                case .readyToPlay:
                    self.isPlaybackCompleted = false
                    guard await self.applyPendingResume(to: player, item: item, generation: generation) else { return }
                    self.isVideoReady = true
                    self.configureInteractiveVideo()
                    self.configureSponsorBlock()
                    self.updatePausedForDetailCollapse()
                    self.startHeartbeatIfNeeded()
                    self.refreshSystemMediaSession()
                case .failed:
                    let detail = item.error?.localizedDescription ?? "unknown"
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
                        self.errorText = detail
                    }
                    self.refreshSystemMediaSession()
                default:
                    break
                }
            }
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

    private func fetchPlayUrl(aid: Int64, cid: Int64, qn: Int64) async throws -> PlayUrlDTO {
        try await fetchPlayUrl(aid: aid, bvid: bvid, cid: cid, qn: qn, audioQn: currentAudioQn)
    }

    private func fetchPlayUrl(for item: FeedItemDTO, qn: Int64) async throws -> PlayUrlDTO {
        try await fetchPlayUrl(for: item, qn: qn, audioQn: currentAudioQn)
    }

    private func fetchPlayUrl(for item: FeedItemDTO, qn: Int64, audioQn: Int64) async throws -> PlayUrlDTO {
        if item.isPGC {
            return try await fetchPgcPlayUrl(item: item, qn: qn, audioQn: audioQn)
        }
        return try await fetchPlayUrl(aid: item.aid, bvid: item.bvid, cid: item.cid, qn: qn, audioQn: audioQn)
    }

    private func fetchPlayUrl(aid: Int64, cid: Int64, qn: Int64, audioQn: Int64) async throws -> PlayUrlDTO {
        try await fetchPlayUrl(aid: aid, bvid: bvid, cid: cid, qn: qn, audioQn: audioQn)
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
        let prep = try await prepareMedia(info, start: nil)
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
            milliseconds: ms, duration: item.duration.seconds, isExplicit: isExplicit
        )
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
        let playbackRate = desiredPlaybackRate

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
            // Recreate the suspended decoder/display pipeline, not just its
            // source item. SwiftUI will bind this new identity to native AVKit.
            // Retire old KVO before pausing so it cannot change the new intent.
            MediaNetwork.shared.waiting(sessionID, false)
            playerTimeControlObservation?.invalidate()
            playerTimeControlObservation = nil
            previousPlayer.pause()
            endTemporarySpeedBoost(on: previousPlayer)
            clearPlaybackCompletionObserver()
            previousPlayer.replaceCurrentItem(with: nil)
            let targetPlayer = AVPlayer(playerItem: prep.item)
            configureExternalPlayback(for: targetPlayer)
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

    func switchAudioQuality(to audioQn: Int64) async {
        guard !isClosing, !interactiveVideo.isTransitioning, let player else { return }
        let generation = loadGeneration
        let resumeAt = player.currentTime()
        AppLog.info("player", "开始切换音质", metadata: [
            "aid": String(aid),
            "cid": String(cid),
            "fromAudioQn": String(currentAudioQn),
            "toAudioQn": String(audioQn),
        ])
        do {
            stopHeartbeat()
            isVideoReady = false
            itemStatusObservation = nil
            suppressNextObservedPlaybackIntent(.pause)
            player.pause()
            endTemporarySpeedBoost(on: player)
            clearPlaybackCompletionObserver()
            player.replaceCurrentItem(with: nil)
            activePreparation?.release()
            activePreparation = nil
            let info: PlayUrlDTO
            if let item = lastLoadedItem {
                let offline = await OfflineDownloadService.shared.playbackSource(
                    for: item,
                    preferredQn: currentQn,
                    audioQn: audioQn,
                    excluding: rejectedEntries
                )
                guard !Task.isCancelled, isCurrentLoad(generation, aid: item.aid, cid: item.cid) else { return }
                if let offline, offline.metadata.qn == currentQn, offline.metadata.audioQn == audioQn {
                    info = offline.play
                    activeEntryID = offline.metadata.id
                    localDirectory = offline.directory
                    AppLog.info("player", "音质切换命中离线缓存", metadata: [
                        "aid": String(item.aid),
                        "cid": String(item.cid),
                        "qn": String(currentQn),
                        "audioQn": String(audioQn),
                    ])
                } else {
                    guard !offlineRoute else { throw OfflineDownloadError.message("没有可用的离线版本") }
                    info = try await fetchPlayUrl(for: item, qn: currentQn, audioQn: audioQn)
                }
            } else {
                info = try await fetchPlayUrl(aid: aid, cid: cid, qn: currentQn, audioQn: audioQn)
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
            stopHeartbeat()
            activePreparation = prep
            rememberActivePlayURL(info)
            observeItemStatus(prep.item, generation: generation)
            player.replaceCurrentItem(with: prep.item)
            observePlaybackCompletion(for: player)
            await player.seek(to: resumeAt, toleranceBefore: .zero, toleranceAfter: .zero)
            guard isCurrentLoad(generation, aid: aid, cid: cid),
                  self.player === player, player.currentItem === prep.item else { return }
            applyPlaybackIntent(to: player)
            self.currentAudioQn = info.audioQuality
            self.availableAudioQualities = normalizedAudioQualities(from: info)
            AppLog.info("player", "音质切换成功", metadata: [
                "audioQuality": String(info.audioQuality),
                "audioQualityLabel": info.audioQualityLabel,
            ])
        } catch {
            guard isCurrentLoad(generation, aid: aid, cid: cid) else { return }
            errorText = error.localizedDescription
            AppLog.error("player", "音质切换失败", error: error, metadata: [
                "aid": String(aid),
                "cid": String(cid),
                "toAudioQn": String(audioQn),
            ])
        }
    }

    private func applyPresentationMetadata(to playerItem: AVPlayerItem, for item: FeedItemDTO) {
        let title = item.title
        let author = item.author
        let coverURL = artwork(for: item)
        playerItem.externalMetadata = Self.makeExternalMetadata(title: title,
                                                                author: author,
                                                                artworkData: nil)
        Task { [weak playerItem, title, author, coverURL] in
            guard let playerItem else { return }
            guard let artworkData = await PlayerArtworkStore.shared.load(from: coverURL) else { return }
            playerItem.externalMetadata = Self.makeExternalMetadata(title: title,
                                                                    author: author,
                                                                    artworkData: artworkData)
        }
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

actor PlayerArtworkStore {
    static let shared = PlayerArtworkStore()

    private let cache = NSCache<NSURL, NSData>()

    func load(from urlString: String) async -> Data? {
        guard !urlString.isEmpty, let url = URL(string: urlString) else { return nil }
        if url.isFileURL { return try? Data(contentsOf: url) }
        if let cached = cache.object(forKey: url as NSURL) {
            return cached as Data
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard let image = UIImage(data: data),
                  let pngData = image.pngData() else { return nil }
            cache.setObject(pngData as NSData, forKey: url as NSURL, cost: pngData.count)
            return pngData
        } catch {
            return nil
        }
    }
}

// MARK: - Player view

struct PlayerNextPartCandidate: Equatable {
    let item: FeedItemDTO
    let label: String
}

private enum PlayerSheet: String, Identifiable {
    case danmakuSend
    case danmakuStyle
    case offlineDownload
    case sponsorBlock

    var id: String { rawValue }
}

struct PlayerPageLayoutMetrics: Equatable {
    let viewportSize: CGSize
    let interfaceIdiom: UIUserInterfaceIdiom
    var videoSizeHint: CGSize? = nil

    private var maximumInlinePlayerHeight: CGFloat {
        max(1, viewportSize.height * 0.5)
    }

    private var minimumInlinePlayerHeight: CGFloat {
        min(
            maximumInlinePlayerHeight,
            max(180, viewportSize.width * 9.0 / 32.0)
        )
    }

    var usesLandscapePageScroll: Bool {
        interfaceIdiom == .phone && viewportSize.width > viewportSize.height
    }

    var expandedPlayerHeight: CGFloat {
        guard !usesLandscapePageScroll else {
            return max(1, viewportSize.height)
        }

        let fallbackHeight = viewportSize.width * 9.0 / 16.0
        guard let videoSizeHint,
              videoSizeHint.width.isFinite,
              videoSizeHint.height.isFinite,
              videoSizeHint.width > 0,
              videoSizeHint.height > 0 else {
            return min(maximumInlinePlayerHeight, max(1, fallbackHeight))
        }

        let aspectFittedHeight = viewportSize.width * videoSizeHint.height / videoSizeHint.width
        return min(
            maximumInlinePlayerHeight,
            max(minimumInlinePlayerHeight, aspectFittedHeight)
        )
    }

    func detailViewportHeight(visiblePlayerHeight: CGFloat) -> CGFloat {
        usesLandscapePageScroll
            ? max(1, viewportSize.height)
            : max(1, viewportSize.height - visiblePlayerHeight)
    }
}

enum PlayerCollapseScrollAction: Equatable {
    case collapse
    case expandAtTop
}

final class PlayerCollapseScrollTracker {
    private let collapseTriggerDistance: CGFloat
    private let topRestoreOverscroll: CGFloat

    private(set) var currentOffset: CGFloat = 0
    private var collapseStartOffset: CGFloat?

    init(collapseTriggerDistance: CGFloat = 56, topRestoreOverscroll: CGFloat = 36) {
        self.collapseTriggerDistance = collapseTriggerDistance
        self.topRestoreOverscroll = topRestoreOverscroll
    }

    func pauseBecameEligible() {
        collapseStartOffset = max(0, currentOffset)
    }

    func update(
        offset: CGFloat,
        pauseEligible: Bool,
        isCollapsed: Bool
    ) -> PlayerCollapseScrollAction? {
        currentOffset = offset

        if isCollapsed {
            guard offset <= -topRestoreOverscroll else { return nil }
            collapseStartOffset = 0
            return .expandAtTop
        }

        guard pauseEligible else {
            collapseStartOffset = nil
            return nil
        }

        let clampedOffset = max(0, offset)
        let startOffset = collapseStartOffset ?? clampedOffset
        collapseStartOffset = startOffset
        guard clampedOffset - startOffset >= collapseTriggerDistance else { return nil }
        collapseStartOffset = nil
        return .collapse
    }

    func reset() {
        currentOffset = 0
        collapseStartOffset = nil
    }
}

struct PlayerView: View {
    private static let deferredDetailMountDelay: TimeInterval = 0.24
    private static let danmakuSegmentLengthSec: Double = 6 * 60
    private static let longDanmakuDurationThresholdSec: Int64 = 2 * 60 * 60
    private static let playerPageTopAnchorID = "player-page-video-top"

    let item: FeedItemDTO
    let offlineOnly: Bool
    let commentTarget: PlayerCommentTarget?
    @StateObject private var vm: PlayerViewModel
    private let onPictureInPictureTransition: ((PlayerPictureInPictureTransition) -> Void)?
    private let onPictureInPictureRestore: (((@escaping (Bool) -> Void) -> Void))?
    /// Plain reference type — see `DanmakuController` notes.
    @State private var danmaku = DanmakuController()
    @State private var subtitle = SubtitleController()
    @State private var didBootstrap = false
    @State private var loadedMediaKey: String?
    /// Weak handle to the AVPlayerViewController for PiP and background audio handling.
    @State private var playerVCRef = PlayerVCBox()
    @State private var presentationOwnerID = UUID()
    /// Long-press on the danmaku toggle opens this sheet for sending.
    @State private var activeSheet: PlayerSheet?
    @State private var showsMirroringInstructions = false
    @State private var subtitleEnabled = false
    @State private var subtitleLoadingID: String?
    @State private var selectedSubtitleID: String?
    /// Plain `let` on purpose (NOT `@StateObject`): this page only calls
    /// methods on the service and never reads its `@Published` state in
    /// `body`. Subscribing would re-render the page (and tear down the
    /// open toolbar `Menu`) every time a background download mutates
    /// `entries`.
    private let offlineService = OfflineDownloadService.shared
    @State private var playerActionToast: String?
    @State private var playerActionToastWork: DispatchWorkItem?
    /// One-shot transient hint that surfaces when the user enables
    /// danmaku, telling them they can long-press the toggle to send one.
    /// Suppressible via `AppSettings.showDanmakuSendHint`.
    @State private var danmakuHint: String?
    @State private var danmakuHintWork: DispatchWorkItem?
    @State private var deferredDetailMountWork: DispatchWorkItem?
    @State private var shouldMountDetailContent = false
    @State private var pendingDanmakuLoadKey: String?
    @State private var loadedDanmakuKey: String?
    @State private var danmakuLoadGeneration = UUID()
    @State private var danmakuLoadTask: Task<Void, Never>?
    @State private var danmakuLoadedSegments: Set<Int64> = []
    @State private var danmakuSegmentLoadTasks: [Int64: Task<Void, Never>] = [:]
    @State private var danmakuTimeObserver: Any?
    @State private var danmakuTimeObserverPlayer: AVPlayer?
    @State private var danmakuTimeJumpObserver: NSObjectProtocol?
    @State private var detailTimelineObserver: Any?
    @State private var detailTimelineObserverPlayer: AVPlayer?
    /// Held via `@State` (NOT `@StateObject`) so the per-second tick
    /// does not invalidate this view's `body`; rebuilding the body every
    /// second destroys the open toolbar `Menu` (flicker + dead taps).
    /// Only `VideoTimelineSection` down in the detail area observes it.
    @State private var detailTimelineClock = PlaybackTimelineClock()
    @State private var nextPartCandidate: PlayerNextPartCandidate?
    @State private var playerCollapseScrollTracker = PlayerCollapseScrollTracker()
    @State private var isPlayerCollapsed = false
    @StateObject private var pageScrollContext = InterruptibleScrollContext()
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var router: DeepLinkRouter
    @Environment(\.isInPlayerHostNavigation) private var isInPlayerHostNavigation
    @Environment(\.rootContentNavigation) private var rootNavigation
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.beginNativePlayerFullscreenExit) private var beginNativePlayerFullscreenExit
    @Environment(\.endNativePlayerFullscreenExit) private var endNativePlayerFullscreenExit

    init(item: FeedItemDTO,
         offlineOnly: Bool = false,
         commentTarget: PlayerCommentTarget? = nil,
         viewModel: PlayerViewModel? = nil,
         onPictureInPictureTransition: ((PlayerPictureInPictureTransition) -> Void)? = nil,
         onPictureInPictureRestore: (((@escaping (Bool) -> Void) -> Void))? = nil) {
        self.item = item
        self.offlineOnly = offlineOnly
        self.commentTarget = commentTarget
        self.onPictureInPictureTransition = onPictureInPictureTransition
        self.onPictureInPictureRestore = onPictureInPictureRestore
        _vm = StateObject(wrappedValue: viewModel ?? PlayerViewModel())
    }

    private var mediaLoadKey: String {
        "\(item.isPGC ? "pgc" : "ugc"):\(item.aid):\(item.bvid):\(item.cid):\(item.epID):\(item.linkSelection?.page ?? 0):\(item.linkSelection?.cid ?? 0):\(item.resumePositionMs ?? -1):\(offlineOnly):\(item.offlineEntryID ?? "")"
    }

    private func configurePictureInPicture() {
        let transition = onPictureInPictureTransition
        let restore = onPictureInPictureRestore
        let routeID = vm.currentSessionID
        vm.pictureInPicture.isRouteForeground = {
            PlayerRuntimeCoordinator.shared.isForeground(routeID: routeID)
        }
        vm.pictureInPicture.onWillStop = { [weak vm] in vm?.handle(.pictureInPictureWillStop) }
        vm.pictureInPicture.onTransition = { [weak vm] value in
            if let transition { transition(value) }
            else { vm?.handle(.pictureInPictureTransition(value)) }
        }
        vm.pictureInPicture.restoreInterface = { completion in
            restore?(completion) ?? completion(false)
        }
    }

    private func handlePresentationEvent(_ event: PlayerPresentationEvent) {
        switch event {
        case .nativeFullscreenWillBegin(let identity):
            guard presentationIdentityMatchesCurrentRoute(identity) else { return }
            beginNativePlayerFullscreenExit()
        case .nativeFullscreenDidBegin(let identity):
            guard presentationIdentityMatchesCurrentRoute(identity) else { return }
            endNativePlayerFullscreenExit()
        case .nativeFullscreenEntryWasCancelled(let identity):
            guard presentationIdentityMatchesCurrentRoute(identity) else { return }
            endNativePlayerFullscreenExit()
        case .nativeFullscreenExitWillBegin(let identity, let shouldResumePlayback):
            guard presentationIdentityMatchesCurrentRoute(identity) else { return }
            beginNativePlayerFullscreenExit()
            vm.prepareForNativeFullscreenExit(shouldResumePlayback: shouldResumePlayback)
        case .nativeFullscreenExitDidEnd(let identity, let shouldResumePlayback):
            guard presentationIdentityMatchesCurrentRoute(identity) else { return }
            vm.completeNativeFullscreenExit(shouldResumePlayback: shouldResumePlayback)
            endNativePlayerFullscreenExit()
        case .nativeFullscreenExitWasCancelled(let identity, let shouldResumePlayback):
            guard presentationIdentityMatchesCurrentRoute(identity) else { return }
            vm.completeNativeFullscreenExit(shouldResumePlayback: shouldResumePlayback)
            endNativePlayerFullscreenExit()
        }
    }

    private func presentationIdentityMatchesCurrentRoute(_ identity: PlayerPresentationIdentity) -> Bool {
        guard identity.sessionID == vm.currentSessionID else { return false }
        guard let currentPlayerID = vm.player.map(ObjectIdentifier.init),
              let incomingPlayerID = identity.playerID else { return true }
        return currentPlayerID == incomingPlayerID
    }

    private var canCollapsePlayerForDetailScroll: Bool {
        shouldMountDetailContent
            && vm.isPausedForDetailCollapse
    }

    private var usesPhoneLandscapePresentation: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && verticalSizeClass == .compact
    }

    private var hidesPhoneLandscapeNavigationBar: Bool {
        usesPhoneLandscapePresentation && !pageScrollContext.isPastVerticalOffsetThreshold
    }

    private var playerPageIgnoredSafeAreaEdges: Edge.Set {
        guard usesPhoneLandscapePresentation else { return .bottom }
        return hidesPhoneLandscapeNavigationBar ? .all : [.horizontal, .bottom]
    }

    private func collapsedPlayerHeight(expandedHeight: CGFloat) -> CGFloat {
        min(expandedHeight, 72)
    }

    private func playerCollapseProgress() -> CGFloat {
        isPlayerCollapsed ? 1 : 0
    }

    private func playerHeight(expandedHeight: CGFloat) -> CGFloat {
        let collapsedHeight = collapsedPlayerHeight(expandedHeight: expandedHeight)
        let progress = playerCollapseProgress()
        return expandedHeight - (expandedHeight - collapsedHeight) * progress
    }

    private func handleDetailScrollOffsetForPlayerCollapse(_ offset: CGFloat) {
        let action = playerCollapseScrollTracker.update(
            offset: offset,
            pauseEligible: canCollapsePlayerForDetailScroll,
            isCollapsed: isPlayerCollapsed
        )
        switch action {
        case .collapse:
            setPlayerCollapsed(true)
        case .expandAtTop:
            setPlayerCollapsed(false)
        case nil:
            break
        }
    }

    private func setPlayerCollapsed(_ collapsed: Bool) {
        guard isPlayerCollapsed != collapsed else { return }
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.9, blendDuration: 0.1)) {
            isPlayerCollapsed = collapsed
        }
    }

    private func resetPlayerCollapseState() {
        playerCollapseScrollTracker.reset()
        if isPlayerCollapsed {
            isPlayerCollapsed = false
        }
    }

    private func configurePageScroll(
        _ proxy: ScrollViewProxy,
        landscapeEnabled: Bool
    ) {
        pageScrollContext.configureUserScrolling(
            enabled: landscapeEnabled,
            alwaysBounceVertical: landscapeEnabled
        )
        pageScrollContext.configureVerticalOffsetThreshold(
            showAfter: landscapeEnabled ? 32 : nil,
            resetBelow: 0
        )
        proxy.interruptingScrollTo(
            Self.playerPageTopAnchorID,
            anchor: .top,
            context: pageScrollContext,
            animation: nil
        )
    }

    private func expandCollapsedPlayerAndPlay() {
        setPlayerCollapsed(false)
        playerCollapseScrollTracker.pauseBecameEligible()
        vm.handle(.playbackIntentChanged(.play))
    }

    @ViewBuilder
    private func collapsedPlayerButton(progress: CGFloat) -> some View {
        let visibility = min(max((progress - 0.42) / 0.58, 0), 1)
        Button(action: expandCollapsedPlayerAndPlay) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(IbiliTheme.accent)
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 1)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text("继续播放")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(IbiliTheme.textPrimary)
                    Text((vm.currentFeedItem ?? item).title)
                        .font(.caption)
                        .foregroundStyle(IbiliTheme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.up")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(IbiliTheme.textSecondary)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(IbiliTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color(.separator).opacity(0.35), lineWidth: 0.5)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
        .buttonStyle(.plain)
        .opacity(Double(visibility))
        .allowsHitTesting(progress > 0.72)
        .accessibilityLabel("继续播放")
    }

    private func resetSubtitleState() {
        subtitleEnabled = false
        subtitleLoadingID = nil
        selectedSubtitleID = nil
        subtitle.setTrack(nil)
        subtitle.setVisible(false)
    }

    private func handlePlaybackCompleted() {
        switch settings.completionBehavior {
        case .pause:
            vm.pauseForPlaybackCompletion()
        case .loop:
            vm.restartCurrentItem()
            flashPlayerAction("已循环播放")
        case .nextPart:
            guard let candidate = nextPartCandidate else {
                vm.pauseForPlaybackCompletion()
                flashPlayerAction("已是最后一 P")
                return
            }
            guard let next = offlineOnly ? offlineService.cachedItem(candidate.item) : candidate.item else {
                vm.pauseForPlaybackCompletion()
                flashPlayerAction("下一集尚未缓存")
                return
            }
            vm.handle(.prepareAutoplayForMediaReplacement)
            nextPartCandidate = nil
            openPlayer(next, mode: .replaceCurrent)
            flashPlayerAction("自动播放 \(candidate.label)")
        }
    }

    private func openPlayer(_ item: FeedItemDTO, mode: DeepLinkRouter.OpenMode = .push) {
        if isInPlayerHostNavigation {
            if offlineOnly { router.openOffline(item, mode: mode) }
            else { router.open(item, mode: mode) }
        } else {
            rootNavigation.openPlayer(item, offlineOnly: offlineOnly, mode: mode)
        }
    }

    private func disableSubtitle() {
        resetSubtitleState()
    }

    private func selectSubtitle(_ track: VideoSubtitleDTO) async {
        guard subtitleLoadingID == nil else { return }
        let candidates = subtitleURLCandidates(for: track)
        guard !candidates.isEmpty else { return }
        subtitleLoadingID = track.id
        do {
            let subtitleTrack: SubtitleTrackDTO
            if let directory = vm.localDirectory, let saved = await OfflineDetailStore.subtitle(track, directory: directory) {
                subtitleTrack = saved
            } else {
                guard !offlineOnly else { throw OfflineDownloadError.message("本地未保存此字幕") }
                subtitleTrack = try await loadSubtitleTrack(from: candidates)
            }
            guard subtitleLoadingID == track.id else { return }
            selectedSubtitleID = track.id
            subtitleEnabled = true
            subtitle.setTrack(subtitleTrack)
            subtitle.setVisible(true)
            flashPlayerAction("字幕已切换")
        } catch {
            AppLog.error("player", "字幕加载失败", error: error, metadata: [
                "lan": track.lan,
                "sources": candidates.map { $0.label }.joined(separator: ","),
            ])
            if selectedSubtitleID == nil {
                subtitleEnabled = false
                subtitle.setVisible(false)
            }
            flashPlayerAction("字幕加载失败")
        }
        if subtitleLoadingID == track.id {
            subtitleLoadingID = nil
        }
    }

    private func subtitleURLCandidates(for track: VideoSubtitleDTO) -> [(label: String, url: String)] {
        var seen = Set<String>()
        var candidates: [(label: String, url: String)] = []
        func append(_ label: String, _ raw: String) {
            let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, seen.insert(url).inserted else { return }
            candidates.append((label: label, url: url))
        }
        // PiliPlus still fetches `subtitle_url`; keep v2 as a fallback
        // because some subtitle_url_v2 hosts fail TLS on-device.
        append("subtitle_url", track.subtitleUrl)
        append("subtitle_url_v2", track.subtitleUrlV2)
        return candidates
    }

    private func loadSubtitleTrack(from candidates: [(label: String, url: String)]) async throws -> SubtitleTrackDTO {
        var lastError: Error?
        for candidate in candidates {
            do {
                let track = try await CoreClient.shared.subtitleTrack(from: candidate.url)
                guard !track.items.isEmpty else {
                    lastError = URLError(.zeroByteResource)
                    AppLog.error("player", "字幕候选为空", error: lastError!, metadata: [
                        "source": candidate.label,
                    ])
                    continue
                }
                AppLog.info("player", "字幕加载成功", metadata: [
                    "source": candidate.label,
                    "count": String(track.items.count),
                ])
                return track
            } catch {
                lastError = error
                AppLog.error("player", "字幕候选加载失败", error: error, metadata: [
                    "source": candidate.label,
                ])
            }
        }
        throw lastError ?? URLError(.badURL)
    }

    private func seekTo(seconds: Int64) {
        guard let player = vm.player, let playerItem = player.currentItem,
              vm.isVideoReady,
              PlayerRuntimeCoordinator.shared.isForeground(routeID: vm.currentSessionID),
              PlaybackTimecode.isValid(seconds, duration: playerItem.duration.seconds) else { return }
        let target = CMTime(seconds: Double(seconds), preferredTimescale: 600)
        Task { @MainActor in
            guard !Task.isCancelled, vm.player === player, player.currentItem === playerItem,
                  PlayerRuntimeCoordinator.shared.isForeground(routeID: vm.currentSessionID) else { return }
            vm.sponsorBlock.userWillSeek(to: Double(seconds))
            let completed = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            guard completed, vm.player === player, player.currentItem === playerItem,
                  PlayerRuntimeCoordinator.shared.isForeground(routeID: vm.currentSessionID) else { return }
            detailTimelineClock.seconds = Double(seconds)
            detailTimelineClock.lastWholeSecond = seconds
            if player.rate == 0 {
                vm.handle(.playbackIntentChanged(.play))
            }
        }
    }

    private var playbackTextContext: PlaybackTextContext? {
        guard vm.isVideoReady, let player = vm.player, let playerItem = player.currentItem else { return nil }
        let cid = vm.currentCid
        return PlaybackTextContext(identity: "\(vm.currentSessionID.uuidString)-\(cid)",
                                   duration: playerItem.duration.seconds) { seconds in
            guard vm.player === player, player.currentItem === playerItem, vm.currentCid == cid else { return }
            seekTo(seconds: seconds)
        }
    }

    private func playerPage(detailWidth: CGFloat, detailLeadingInset: CGFloat, bottomInset: CGFloat) -> some View {
        GeometryReader { proxy in
            let layoutMetrics = PlayerPageLayoutMetrics(
                viewportSize: proxy.size,
                interfaceIdiom: UIDevice.current.userInterfaceIdiom,
                videoSizeHint: vm.currentVideoSizeHint
            )
            let playerWidth = proxy.size.width
            let expandedPlayerHeight = layoutMetrics.expandedPlayerHeight
            let collapseProgress = layoutMetrics.usesLandscapePageScroll
                ? 0
                : playerCollapseProgress()
            let visiblePlayerHeight = layoutMetrics.usesLandscapePageScroll
                ? expandedPlayerHeight
                : playerHeight(expandedHeight: expandedPlayerHeight)
            let detailViewportHeight = layoutMetrics.detailViewportHeight(
                visiblePlayerHeight: visiblePlayerHeight
            )

            ScrollViewReader { pageScrollProxy in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        InterruptibleScrollCapture(context: pageScrollContext)
                            .frame(width: 0, height: 0)
                            .id(Self.playerPageTopAnchorID)

                        ZStack(alignment: .top) {
                            ZStack {
                                Color.black
                                if let p = vm.player {
                                    PlayerContainer(
                                        player: p,
                                        pictureInPicture: vm.pictureInPicture,
                                        presentationOwnerID: presentationOwnerID,
                                        sessionID: vm.currentSessionID,
                                        title: item.title,
                                        danmaku: danmaku,
                                        subtitle: subtitle,
                                        subtitleEnabled: subtitleEnabled,
                                        danmakuEnabled: shouldRunDanmaku,
                                        danmakuOpacity: settings.danmakuOpacity,
                                        danmakuBlockLevel: settings.resolvedDanmakuBlockLevel(),
                                        danmakuFrameRate: settings.resolvedDanmakuFrameRate(),
                                        danmakuStrokeWidth: settings.resolvedDanmakuStrokeWidth(),
                                        danmakuFontWeight: settings.resolvedDanmakuFontWeight(),
                                        danmakuFontScale: settings.resolvedDanmakuFontScale(),
                                        sourceVideoSizeHint: vm.currentVideoSizeHint,
                                        isTemporarySpeedBoostActive: { vm.isTemporarySpeedBoostActive },
                                        canBeginTemporarySpeedBoost: { vm.canBeginTemporarySpeedBoost },
                                        beginTemporarySpeedBoost: { vm.beginTemporarySpeedBoost() },
                                        endTemporarySpeedBoost: { vm.endTemporarySpeedBoost() },
                                        shouldResumePlaybackAfterNativeFullscreenExit: { vm.shouldResumePlaybackAfterNativeFullscreenExit },
                                        onFirstFrame: { vm.firstFrameReady($0) },
                                        onCreated: { vc in playerVCRef.vc = vc },
                                        onPresentationEvent: handlePresentationEvent,
                                        onSeekToTime: { seekTo(seconds: $0) },
                                        sponsorBlock: vm.sponsorBlock,
                                        interactiveVideo: vm.interactiveVideo
                                    )
                                    // Cover the native chrome until the first frame is
                                    // ready, otherwise users see a misleading pause icon
                                    // hovering over a black surface during buffering.
                                    if !vm.isVideoReady {
                                        Color.black.opacity(0.85)
                                        ProgressView().tint(.white)
                                    }
                                } else if vm.isLoading {
                                    ProgressView().tint(.white)
                                }
                                if let err = vm.errorText {
                                    Color.black.opacity(0.9)
                                    VStack(spacing: 12) {
                                        Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                                            .foregroundStyle(.yellow)
                                        Text(err).foregroundStyle(.white).multilineTextAlignment(.center)
                                            .padding(.horizontal)
                                        if vm.currentFeedItem != nil {
                                            Button("重试") {
                                                Task { await vm.retryPlayback() }
                                            }
                                            .buttonStyle(.bordered)
                                        }
                                    }
                                }
                            }
                            .frame(width: playerWidth, height: expandedPlayerHeight)
                            .opacity(Double(max(0, 1 - collapseProgress * 1.6)))
                            .allowsHitTesting(collapseProgress < 0.78)

                            collapsedPlayerButton(progress: collapseProgress)
                        }
                        .frame(width: playerWidth, height: visiblePlayerHeight, alignment: .top)
                        .clipped()

                        Group {
                            if shouldMountDetailContent && (!offlineOnly || vm.localDirectory != nil) {
                                VideoDetailContent(item: item,
                                                   offlineDirectory: offlineOnly ? vm.localDirectory : nil,
                                                   currentCid: vm.currentCid,
                                                   currentSeasonID: vm.currentSeasonID,
                                                   currentEpisodeID: vm.currentEpisodeID,
                                               commentTarget: commentTarget,
                                               detailViewModel: vm.pageCache.detailViewModel,
                                               commentListViewModel: vm.pageCache.commentListViewModel,
                                               interactionService: vm.pageCache.interactionService,
                                               viewPoints: vm.viewPoints,
                                               playbackTimeline: detailTimelineClock,
                                               onSeekToTime: { seconds in seekTo(seconds: seconds) },
                                               onNextPartCandidateChange: { candidate in
                                                   nextPartCandidate = candidate
                                               },
                                               onInteractiveVideoDetected: { vm.requireInteractiveVideo() },
                                               onScrollOffsetChange: handleDetailScrollOffsetForPlayerCollapse)
                                    .id(offlineOnly ? vm.localDirectory?.path : nil)
                                    .environment(\.playbackTextContext, playbackTextContext)
                                    .transition(.opacity)
                            } else {
                                VStack(spacing: 12) {
                                    ProgressView().tint(IbiliTheme.accent)
                                    Text("正在准备详情")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 160)
                                .background(IbiliTheme.background)
                            }
                        }
                        .environment(\.rootBottomSafeAreaInset, bottomInset)
                        .frame(width: detailWidth, height: detailViewportHeight, alignment: .top)
                        .padding(.leading, usesPhoneLandscapePresentation ? detailLeadingInset : 0)
                        .frame(width: playerWidth, alignment: .leading)
                    }
                    .frame(width: playerWidth, alignment: .top)
                }
                .scrollIndicators(.hidden)
                .onAppear {
                    configurePageScroll(
                        pageScrollProxy,
                        landscapeEnabled: layoutMetrics.usesLandscapePageScroll
                    )
                }
                .onChange(of: layoutMetrics.usesLandscapePageScroll) { landscapeEnabled in
                    if landscapeEnabled {
                        resetPlayerCollapseState()
                    }
                    configurePageScroll(
                        pageScrollProxy,
                        landscapeEnabled: landscapeEnabled
                    )
                }
            }
            .background(IbiliTheme.background)
        }
    }

    var body: some View {
        GeometryReader { safeViewport in
            playerPage(detailWidth: safeViewport.size.width,
                       detailLeadingInset: safeViewport.safeAreaInsets.leading,
                       bottomInset: safeViewport.safeAreaInsets.bottom)
                .ignoresSafeArea(.container, edges: playerPageIgnoredSafeAreaEdges)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(
            hidesPhoneLandscapeNavigationBar ? Visibility.hidden : Visibility.visible,
            for: .navigationBar
        )
        .toolbarBackground(.automatic, for: .navigationBar)
        .toolbar {
            playerToolbar
        }
        .alert("开启投屏兼容模式？", isPresented: $showsMirroringInstructions) {
            Button("取消", role: .cancel) {}
            Button("开启") { vm.setScreenMirroringPreferred(true) }
        } message: {
            Text("此播放页将停用视频直投，由本机控制进度和倍速。请在控制中心选择「屏幕镜像」并连接电视。镜像期间请保持亮屏，电视会显示整个屏幕。")
        }
        .onChange(of: activeSheet?.id) { newValue in
            logPlayerMenu("菜单 sheet 状态变化", metadata: [
                "activeSheet": newValue ?? "nil",
            ])
        }
        .onChange(of: settings.completionBehavior) { newValue in
            logPlayerMenu("播放完行为状态已观察到变化", metadata: [
                "value": newValue.rawValue,
            ])
        }
        .onChange(of: settings.sponsorConfiguration) { _ in
            vm.configureSponsorBlock()
        }
        .task(id: mediaLoadKey) {
            configurePictureInPicture()
            // A PiP restoration can rebuild this view while its retained VM
            // is already playing another interactive node. The route's seed
            // item must not reload that session back to its original CID.
            let restoringRetainedSession = loadedMediaKey == nil && vm.player != nil
                && vm.presentationMediaLoadKey == mediaLoadKey
            vm.setAudioConfiguration(
                baseGainDb: settings.resolvedAudioGainDb(),
                normalizationEnabled: settings.loudnessNormalizationEnabled,
                animated: false
            )
            if !didBootstrap {
                didBootstrap = true
            }

            if loadedMediaKey != mediaLoadKey {
                resetPlayerCollapseState()
                clearDetailTimelineObserver()
                detailTimelineClock.seconds = 0
                detailTimelineClock.lastWholeSecond = -1
                scheduleDeferredDetailMount(for: mediaLoadKey)
            } else if !shouldMountDetailContent {
                shouldMountDetailContent = true
            }

            // Claim playback focus as soon as the pushed player page
            // starts loading so route-to-route navigation does not
            // momentarily release the shared audio session while the
            // new AVPlayer is still buffering.
            vm.activateInterfaceIfForeground()

            guard loadedMediaKey != mediaLoadKey || vm.player == nil else {
                vm.activateInterfaceIfForeground()
                return
            }

            loadedMediaKey = mediaLoadKey
            nextPartCandidate = nil
            loadedDanmakuKey = nil
            pendingDanmakuLoadKey = mediaLoadKey
            resetSubtitleState()
            resetDanmakuSegmentLoading()
            clearDanmakuTimeObserver()
            danmaku.clear()
            if restoringRetainedSession, let player = vm.player {
                danmaku.attach(player)
                subtitle.attach(player)
                configureDanmakuSegmentObserver(for: player)
                configureDetailTimelineObserver(for: player)
                if vm.isVideoReady { loadPendingDanmakuIfNeeded() }
            } else {
                await vm.load(item: item,
                          preferredQn: Int64(settings.resolvedPreferredVideoQn()),
                          preferredAudioQn: Int64(settings.resolvedPreferredAudioQn()),
                          cdnSelection: settings.cdnService.rawValue,
                          cacheVariant: settings.playbackCacheVariantKey(),
                          offlineOnly: offlineOnly)
                if !Task.isCancelled, vm.errorText == nil, vm.player != nil {
                    vm.presentationMediaLoadKey = mediaLoadKey
                }
            }
            vm.activateInterfaceIfForeground()
        }
        .onChange(of: vm.isVideoReady) { ready in
            guard ready else { return }
            if let p = vm.player {
                configureDanmakuSegmentObserver(for: p)
            }
            loadPendingDanmakuIfNeeded()
        }
        .onChange(of: vm.interactiveMediaRevision) { _ in
            loadedDanmakuKey = nil
            pendingDanmakuLoadKey = mediaLoadKey
            resetSubtitleState()
            resetDanmakuSegmentLoading()
            clearDanmakuTimeObserver()
            danmaku.clear()
            detailTimelineClock.seconds = 0
            detailTimelineClock.lastWholeSecond = -1
            if let player = vm.player {
                danmaku.attach(player); subtitle.attach(player)
                configureDetailTimelineObserver(for: player)
            }
            if vm.isVideoReady { loadPendingDanmakuIfNeeded() }
        }
        .onChange(of: vm.player) { newPlayer in
            if let p = newPlayer {
                vm.setAudioConfiguration(
                    baseGainDb: settings.resolvedAudioGainDb(),
                    normalizationEnabled: settings.loudnessNormalizationEnabled,
                    animated: false
                )
                danmaku.attach(p)
                subtitle.attach(p)
                configureDanmakuSegmentObserver(for: p)
                configureDetailTimelineObserver(for: p)
                vm.activateInterfaceIfForeground()
                if vm.isVideoReady {
                    loadPendingDanmakuIfNeeded()
                }
            } else {
                clearDanmakuTimeObserver()
                clearDetailTimelineObserver()
                subtitle.detach()
            }
        }
        .onChange(of: vm.availableSubtitles) { subtitles in
            guard let selectedSubtitleID,
                  !subtitles.contains(where: { $0.id == selectedSubtitleID }) else {
                return
            }
            disableSubtitle()
        }
        .onChange(of: vm.isPausedForDetailCollapse) { paused in
            if paused {
                playerCollapseScrollTracker.pauseBecameEligible()
            } else if !isPlayerCollapsed {
                playerCollapseScrollTracker.reset()
            }
        }
        .onChange(of: vm.playbackCompletionSignal) { _ in
            handlePlaybackCompleted()
        }
        .onChange(of: settings.cdnService.rawValue) { _ in
            PlayUrlPrefetcher.shared.clear()
        }
        .onChange(of: settings.audioGainDb) { _ in
            vm.setAudioConfiguration(
                baseGainDb: settings.resolvedAudioGainDb(),
                normalizationEnabled: settings.loudnessNormalizationEnabled
            )
        }
        .onChange(of: settings.loudnessNormalizationEnabled) { enabled in
            vm.setAudioConfiguration(
                baseGainDb: settings.resolvedAudioGainDb(),
                normalizationEnabled: enabled
            )
        }
        .onChange(of: scenePhase) { phase in
            PlayerViewLifecycleController.handleScenePhaseChange(
                phase,
                didBootstrap: didBootstrap,
                viewModel: vm,
                playerBox: playerVCRef
            )
        }
        .background {
            PlayerPageAppearanceObserver {
                vm.handle(.interfaceDidAppear)
                vm.pictureInPicture.inlineDidAppear(ownerID: presentationOwnerID)
            }
            .allowsHitTesting(false)
        }
        .onAppear {
            configurePictureInPicture()
            AppLog.debug("player", "播放器页面 onAppear", metadata: [
                "aid": String(vm.currentAid),
                "cid": String(vm.currentCid),
            ])
            PlayerViewLifecycleController.handleAppear(
                didBootstrap: didBootstrap,
                viewModel: vm,
                danmaku: danmaku,
                baseAudioGainDb: settings.resolvedAudioGainDb(),
                loudnessNormalizationEnabled: settings.loudnessNormalizationEnabled
            )
        }
        .onDisappear {
            vm.pictureInPicture.inlineDidDisappear(ownerID: presentationOwnerID)
            AppLog.debug("player", "播放器页面 onDisappear", metadata: [
                "aid": String(vm.currentAid),
                "cid": String(vm.currentCid),
            ])
            deferredDetailMountWork?.cancel()
            deferredDetailMountWork = nil
            PlayerViewLifecycleController.handleDisappear(viewModel: vm)
        }
        .onChange(of: settings.danmakuEnabled) { newValue in
            // Surface a one-shot reminder the first few times the user
            // enables danmaku — long-press to send is otherwise hidden.
            // Users can disable this from 设置 once they've internalised
            // the gesture.
            guard newValue, settings.showDanmakuSendHint else { return }
            danmakuHint = "长按弹幕开关可发送弹幕（可在设置中关闭提示）"
            danmakuHintWork?.cancel()
            let work = DispatchWorkItem { danmakuHint = nil }
            danmakuHintWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
        }
        .onChange(of: shouldRunDanmaku) { _ in
            updateDanmakuActivity()
        }
        .overlay(alignment: .top) {
            if let m = danmakuHint {
                Text(m)
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.regularMaterial))
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            if let message = playerActionToast {
                Text(message)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(.regularMaterial))
                    .padding(.top, 48)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: danmakuHint)
        .animation(.easeInOut(duration: 0.2), value: playerActionToast)
        .sheet(item: $activeSheet) { sheet in
            Group {
                switch sheet {
                case .danmakuSend:
                    DanmakuSendSheet(
                        aid: vm.currentAid > 0 ? vm.currentAid : item.aid,
                        cid: vm.currentCid > 0 ? vm.currentCid : item.cid,
                        progressProvider: { currentPlayheadMs() },
                        onSent: { echo in
                            // Local-echo into the live renderer so the user
                            // sees their bullet immediately. Frame styling is
                            // handled inside the canvas based on `isSelf`.
                            danmaku.appendLive(echo)
                        }
                    )
                case .danmakuStyle:
                    DanmakuStyleSettingsView()
                        .environmentObject(settings)
                case .sponsorBlock:
                    SponsorBlockPlayerSheet(coordinator: vm.sponsorBlock)
                        .environmentObject(settings)
                case .offlineDownload:
                    OfflineDownloadSheet(
                        item: vm.currentFeedItem ?? item,
                        qualities: vm.availableQualities,
                        currentQn: vm.currentQn,
                        audioQualities: vm.availableAudioQualities,
                        currentAudioQn: vm.currentAudioQn,
                        cdn: settings.cdnService.rawValue,
                        onStart: { request in
                            offlineService.start(request)
                            activeSheet = nil
                            flashPlayerAction("已加入离线缓存")
                        }
                    )
                }
            }
            .tint(IbiliTheme.accent)
        }
    }

    @ToolbarContentBuilder
    private var playerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            PlayerToolbarPictureInPicture(coordinator: vm.pictureInPicture)
            PlayerToolbarDanmaku(
                danmakuEnabled: $settings.danmakuEnabled,
                isEnabled: vm.player != nil,
                onLongPress: { activeSheet = .danmakuSend }
            )
            if !vm.availableSubtitles.isEmpty {
                PlayerToolbarSubtitle(
                    subtitles: vm.availableSubtitles,
                    selectedID: selectedSubtitleID,
                    isEnabled: vm.player != nil,
                    isLoadingID: subtitleLoadingID,
                    onPick: { track in
                        logPlayerMenu("选择字幕", metadata: [
                            "subtitleID": track.id,
                            "subtitleLanguage": track.lan,
                        ])
                        Task { await selectSubtitle(track) }
                    },
                    onDisable: {
                        logPlayerMenu("关闭字幕")
                        disableSubtitle()
                    },
                    onOpen: {
                        logPlayerMenu("打开字幕菜单", metadata: [
                            "subtitleCount": String(vm.availableSubtitles.count),
                        ])
                    }
                )
            }
            PlayerToolbarVideoQuality(
                qualities: vm.availableQualities,
                currentQn: vm.currentQn,
                onPick: { qn in
                    logPlayerMenu("选择画质", metadata: [
                        "qn": String(qn),
                    ])
                    Task { await vm.switchQuality(to: qn) }
                },
                onOpen: {
                    logPlayerMenu("打开画质菜单", metadata: [
                        "qualityCount": String(vm.availableQualities.count),
                    ])
                }
            )
            if vm.hasSponsorSegments {
                Button {
                    presentPlayerSheet(.sponsorBlock, logMessage: "打开空降助手")
                } label: {
                    PlayerToolbarIcon(systemName: "forward.end")
                        .foregroundStyle(IbiliTheme.accent)
                }
                .tint(IbiliTheme.accent)
                .accessibilityLabel("空降助手")
            }
            PlayerToolbarOverflowMenu(
                audioQualities: vm.availableAudioQualities,
                currentAudioQn: vm.currentAudioQn,
                completionBehavior: settings.completionBehavior,
                prefersScreenMirroring: vm.prefersScreenMirroring,
                isEnabled: vm.player != nil,
                onPickAudioQuality: { qn in
                    if let quality = vm.availableAudioQualities.first(where: { $0.qn == qn }) {
                        selectAudioQuality(quality)
                    } else {
                        logPlayerMenu("选择音质", metadata: [
                            "audioQn": String(qn),
                            "label": "",
                        ])
                        Task { await vm.switchAudioQuality(to: qn) }
                    }
                },
                onSelectCompletionBehavior: { behavior in
                    selectCompletionBehavior(behavior)
                },
                onToggleScreenMirroring: {
                    if vm.prefersScreenMirroring {
                        vm.setScreenMirroringPreferred(false)
                    } else {
                        showsMirroringInstructions = true
                    }
                },
                onOpenOfflineDownload: offlineOnly || vm.isCurrentSourceOffline ? nil : {
                    presentPlayerSheet(.offlineDownload, logMessage: "打开离线缓存")
                },
                onOpenDanmakuStyle: {
                    presentPlayerSheet(.danmakuStyle, logMessage: "打开弹幕样式")
                },
                onSaveCover: {
                    logPlayerMenu("保存封面请求")
                    saveCurrentCover()
                },
                onOpen: {
                    logPlayerMenu("打开更多菜单", metadata: [
                        "isDisabled": String(vm.player == nil),
                        "completionBehavior": settings.completionBehavior.rawValue,
                        "availableAudioCount": String(vm.availableAudioQualities.count),
                    ])
                }
            )
        }
    }

    /// Snapshot the live AVPlayer playhead in milliseconds. Falls back
    /// to 0 if the player isn't ready or the time is invalid.
    private func currentPlayheadMs() -> Int64 {
        guard let p = vm.player else { return 0 }
        let t = p.currentTime()
        guard t.isValid, !t.isIndefinite else { return 0 }
        let s = CMTimeGetSeconds(t)
        guard s.isFinite, s >= 0 else { return 0 }
        return Int64(s * 1000)
    }

    private func saveCurrentCover() {
        let cover = offlineOnly ? vm.localDirectory?.appendingPathComponent("cover.image").absoluteString ?? ""
                                : (vm.currentFeedItem ?? item).cover
        logPlayerMenu("保存封面任务开始", metadata: [
            "coverEmpty": String(cover.isEmpty),
            "cover": cover,
        ])
        Task {
            do {
                try await offlineService.saveCoverToPhotos(urlString: cover)
                await MainActor.run {
                    logPlayerMenu("保存封面成功")
                    flashPlayerAction("封面已保存到相册")
                }
            } catch {
                await MainActor.run {
                    AppLog.error("player.menu", "保存封面失败", error: error, metadata: playerMenuMetadata())
                    flashPlayerAction((error as? LocalizedError)?.errorDescription ?? "封面保存失败")
                }
            }
        }
    }

    private func presentPlayerSheet(_ sheet: PlayerSheet, logMessage: String) {
        logPlayerMenu(logMessage)
        activeSheet = sheet
    }

    private func selectAudioQuality(_ quality: (qn: Int64, label: String)) {
        logPlayerMenu("选择音质", metadata: [
            "audioQn": String(quality.qn),
            "label": quality.label,
        ])
        Task {
            await vm.switchAudioQuality(to: quality.qn)
        }
    }

    private func selectCompletionBehavior(_ behavior: PlayerCompletionBehavior) {
        let oldValue = settings.completionBehavior
        logPlayerMenu("选择播放完行为", metadata: [
            "oldValue": oldValue.rawValue,
            "newValue": behavior.rawValue,
        ])
        settings.completionBehavior = behavior
        logPlayerMenu("播放完行为写入完成", metadata: [
            "oldValue": oldValue.rawValue,
            "newValue": settings.completionBehavior.rawValue,
        ])
    }

    private func logPlayerMenu(_ message: String, metadata: [String: String] = [:]) {
        AppLog.info("player.menu", message, metadata: playerMenuMetadata(extra: metadata))
    }

    private func playerMenuMetadata(extra: [String: String] = [:]) -> [String: String] {
        var metadata = [
            "aid": String(vm.currentAid),
            "cid": String(vm.currentCid),
            "hasPlayer": String(vm.player != nil),
            "currentQn": String(vm.currentQn),
            "currentAudioQn": String(vm.currentAudioQn),
            "completionBehavior": settings.completionBehavior.rawValue,
            "activeSheet": activeSheet?.id ?? "nil",
        ]
        for (key, value) in extra {
            metadata[key] = value
        }
        return metadata
    }

    private func flashPlayerAction(_ message: String) {
        playerActionToast = message
        playerActionToastWork?.cancel()
        let work = DispatchWorkItem { playerActionToast = nil }
        playerActionToastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    @ViewBuilder
    private var controlBar: some View {
        HStack(spacing: 10) {
            if !vm.availableQualities.isEmpty {
                Menu {
                    ForEach(vm.availableQualities, id: \.qn) { q in
                        Button {
                            Task {
                                await vm.switchQuality(to: q.qn)
                            }
                        } label: {
                            if q.qn == vm.currentQn {
                                Label(q.label, systemImage: "checkmark")
                            } else {
                                Text(q.label)
                            }
                        }
                    }
                } label: { chip(icon: "slider.horizontal.3", text: currentQualityLabel) }
            }

            if !vm.availableAudioQualities.isEmpty {
                Menu {
                    ForEach(vm.availableAudioQualities, id: \.qn) { q in
                        Button {
                            Task {
                                await vm.switchAudioQuality(to: q.qn)
                            }
                        } label: {
                            if q.qn == vm.currentAudioQn {
                                Label(q.label, systemImage: "checkmark")
                            } else {
                                Text(q.label)
                            }
                        }
                    }
                } label: { chip(icon: "hifispeaker", text: currentAudioQualityLabel) }
            }

            Button {
                settings.danmakuEnabled.toggle()
            } label: {
                chip(icon: settings.danmakuEnabled ? "captions.bubble.fill" : "captions.bubble",
                     text: settings.danmakuEnabled ? "弹幕" : "弹幕关",
                     tint: settings.danmakuEnabled ? IbiliTheme.accent : .white)
            }

            Spacer()
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func chip(icon: String, text: String, tint: Color = .primary) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(text).font(.subheadline.weight(.medium))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.thinMaterial, in: Capsule())
        .contentShape(Capsule())
    }

    private var currentQualityLabel: String {
        vm.availableQualities.first { $0.qn == vm.currentQn }?.label ?? "清晰度"
    }

    private var currentAudioQualityLabel: String {
        vm.availableAudioQualities.first { $0.qn == vm.currentAudioQn }?.label ?? "音质"
    }

    private func loadDanmaku(generation: UUID) async {
        guard shouldRunDanmaku, generation == danmakuLoadGeneration, !Task.isCancelled else { return }
        do {
            let resolvedItem: FeedItemDTO
            if let currentFeedItem = vm.currentFeedItem {
                resolvedItem = currentFeedItem
            } else {
                resolvedItem = try await resolvePlayableItemIfNeeded(item)
            }
            guard generation == danmakuLoadGeneration, !Task.isCancelled,
                  resolvedItem.cid > 0, resolvedItem.cid == vm.currentCid else { return }
            let offlineItems = await OfflineDownloadService.shared.danmakuItems(for: resolvedItem)
            guard shouldRunDanmaku, generation == danmakuLoadGeneration, !Task.isCancelled,
                  resolvedItem.cid == vm.currentCid else { return }
            if let offlineItems {
                vm.pageCache.storeDanmaku(offlineItems, for: resolvedItem.cid)
                danmaku.setItems(offlineItems)
                if let p = vm.player { danmaku.attach(p) }
                AppLog.info("danmaku", "命中离线弹幕", metadata: [
                    "cid": String(resolvedItem.cid),
                    "count": String(offlineItems.count),
                ])
                return
            }
            guard !offlineOnly else {
                AppLog.warning("danmaku", "离线播放未找到本地弹幕，跳过联网加载", metadata: [
                    "cid": String(resolvedItem.cid),
                ])
                return
            }
            guard !usesSegmentedDanmaku(resolvedItem) else {
                await MainActor.run {
                    guard generation == danmakuLoadGeneration, !Task.isCancelled,
                          resolvedItem.cid == vm.currentCid else { return }
                    if let p = vm.player {
                        danmaku.attach(p)
                        configureDanmakuSegmentObserver(for: p)
                    }
                    scheduleDanmakuSegmentsAroundCurrentTime(for: resolvedItem)
                }
                return
            }
            if let cachedItems = vm.pageCache.danmaku(for: resolvedItem.cid) {
                danmaku.setItems(cachedItems)
                if let p = vm.player { danmaku.attach(p) }
                AppLog.debug("danmaku", "命中播放页缓存的弹幕", metadata: [
                    "cid": String(resolvedItem.cid),
                    "count": String(cachedItems.count),
                ])
                return
            }
            AppLog.info("danmaku", "开始加载弹幕", metadata: [
                "cid": String(resolvedItem.cid),
                "isPGC": String(resolvedItem.isPGC),
            ])
            let sortedItems = try await CoreClient.shared.perform { [cid = resolvedItem.cid, durationSec = resolvedItem.durationSec] core in
                try core.danmakuList(cid: cid, durationSec: durationSec)
                    .items
                    .sorted { $0.timeSec < $1.timeSec }
            }
            guard generation == danmakuLoadGeneration, !Task.isCancelled,
                  resolvedItem.cid == vm.currentCid else { return }
            vm.pageCache.storeDanmaku(sortedItems, for: resolvedItem.cid)
            danmaku.setItems(sortedItems)
            if let p = vm.player { danmaku.attach(p) }
            AppLog.info("danmaku", "弹幕加载完成", metadata: [
                "cid": String(resolvedItem.cid),
                "count": String(sortedItems.count),
            ])
        } catch {
            guard generation == danmakuLoadGeneration, !Task.isCancelled else { return }
            AppLog.error("danmaku", "弹幕加载失败", error: error, metadata: [
                "cid": String(item.cid),
            ])
        }
    }

    private func loadPendingDanmakuIfNeeded() {
        guard shouldRunDanmaku, vm.isVideoReady, let key = pendingDanmakuLoadKey,
              key == mediaLoadKey,
              loadedDanmakuKey != key else {
            return
        }
        loadedDanmakuKey = key
        let generation = danmakuLoadGeneration
        danmakuLoadTask = Task { await loadDanmaku(generation: generation) }
    }

    private var shouldRunDanmaku: Bool {
        settings.danmakuEnabled && settings.danmakuOpacity > 0
            && scenePhase == .active && vm.isOverlayPresentationActive
    }

    private func updateDanmakuActivity() {
        if shouldRunDanmaku {
            if let player = vm.player { configureDanmakuSegmentObserver(for: player) }
            loadPendingDanmakuIfNeeded()
        } else {
            danmakuLoadGeneration = UUID()
            danmakuLoadTask?.cancel()
            danmakuLoadTask = nil
            loadedDanmakuKey = nil
            cancelDanmakuSegmentTasks()
            clearDanmakuTimeObserver()
        }
    }

    private func usesSegmentedDanmaku(_ item: FeedItemDTO) -> Bool {
        !offlineOnly && !item.isPGC && item.durationSec >= Self.longDanmakuDurationThresholdSec
    }

    private func configureDanmakuSegmentObserver(for player: AVPlayer) {
        clearDanmakuTimeObserver()
        guard shouldRunDanmaku else { return }
        let generation = danmakuLoadGeneration
        let interval = CMTime(seconds: 8, preferredTimescale: 600)
        danmakuTimeObserverPlayer = player
        danmakuTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak vm] time in
            Task { @MainActor in
                guard let current = vm?.currentFeedItem,
                      generation == self.danmakuLoadGeneration,
                      self.vm.player === player, current.cid == self.vm.currentCid,
                      self.usesSegmentedDanmaku(current),
                      self.loadedDanmakuKey == self.mediaLoadKey else { return }
                let seconds = time.seconds.isFinite ? max(0, time.seconds) : 0
                self.scheduleDanmakuSegments(around: seconds, for: current)
            }
        }
        danmakuTimeJumpObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemTimeJumped,
            object: player.currentItem,
            queue: .main
        ) { [weak vm] _ in
            Task { @MainActor in
                guard let current = vm?.currentFeedItem,
                      generation == self.danmakuLoadGeneration,
                      self.vm.player === player, current.cid == self.vm.currentCid,
                      self.usesSegmentedDanmaku(current),
                      self.loadedDanmakuKey == self.mediaLoadKey else { return }
                self.scheduleDanmakuSegmentsAroundCurrentTime(for: current)
            }
        }
    }

    private func clearDanmakuTimeObserver() {
        if let observer = danmakuTimeObserver, let player = danmakuTimeObserverPlayer {
            player.removeTimeObserver(observer)
        }
        danmakuTimeObserver = nil
        danmakuTimeObserverPlayer = nil
        if let observer = danmakuTimeJumpObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        danmakuTimeJumpObserver = nil
    }

    private func configureDetailTimelineObserver(for player: AVPlayer) {
        clearDetailTimelineObserver()
        detailTimelineObserverPlayer = player
        let clock = detailTimelineClock
        if let seconds = vm.currentElapsedPlaybackTime {
            clock.seconds = seconds
        }
        detailTimelineObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.6, preferredTimescale: 600),
            queue: .main
        ) { time in
            Task { @MainActor in
                let seconds = time.seconds
                guard seconds.isFinite, seconds >= 0 else { return }
                let wholeSecond = Int64(seconds.rounded(.down))
                guard wholeSecond != clock.lastWholeSecond else { return }
                clock.lastWholeSecond = wholeSecond
                clock.seconds = seconds
            }
        }
    }

    private func clearDetailTimelineObserver() {
        if let observer = detailTimelineObserver, let player = detailTimelineObserverPlayer {
            player.removeTimeObserver(observer)
        }
        detailTimelineObserver = nil
        detailTimelineObserverPlayer = nil
        detailTimelineClock.lastWholeSecond = -1
    }

    private func resetDanmakuSegmentLoading() {
        danmakuLoadGeneration = UUID()
        danmakuLoadTask?.cancel()
        danmakuLoadTask = nil
        cancelDanmakuSegmentTasks()
        danmakuLoadedSegments.removeAll()
    }

    private func cancelDanmakuSegmentTasks() {
        danmakuSegmentLoadTasks.values.forEach { $0.cancel() }
        danmakuSegmentLoadTasks.removeAll()
    }

    private func scheduleDanmakuSegmentsAroundCurrentTime(for item: FeedItemDTO) {
        let seconds = vm.player?.currentTime().seconds ?? 0
        scheduleDanmakuSegments(around: seconds.isFinite ? max(0, seconds) : 0, for: item)
    }

    private func scheduleDanmakuSegments(around seconds: Double, for item: FeedItemDTO) {
        guard shouldRunDanmaku, usesSegmentedDanmaku(item), item.cid > 0 else { return }
        let current = danmakuSegmentIndex(for: seconds)
        loadDanmakuSegment(current, for: item)
        let maxSegment = max(Int64(1), Int64(ceil(Double(item.durationSec) / Self.danmakuSegmentLengthSec)))
        if current < maxSegment {
            loadDanmakuSegment(current + 1, for: item)
        }
    }

    private func danmakuSegmentIndex(for seconds: Double) -> Int64 {
        max(1, Int64(floor(seconds / Self.danmakuSegmentLengthSec)) + 1)
    }

    private func loadDanmakuSegment(_ segmentIndex: Int64, for item: FeedItemDTO) {
        guard segmentIndex > 0,
              !danmakuLoadedSegments.contains(segmentIndex),
              danmakuSegmentLoadTasks[segmentIndex] == nil else {
            return
        }
        if let cached = vm.pageCache.danmakuSegment(cid: item.cid, segmentIndex: segmentIndex) {
            danmakuLoadedSegments.insert(segmentIndex)
            danmaku.mergeItems(cached)
            if let p = vm.player { danmaku.attach(p) }
            return
        }

        let generation = danmakuLoadGeneration
        let cid = item.cid
        danmakuSegmentLoadTasks[segmentIndex] = Task {
            do {
                AppLog.info("danmaku", "开始加载分段弹幕", metadata: [
                    "cid": String(cid),
                    "segment": String(segmentIndex),
                ])
                let sortedItems = try await CoreClient.shared.perform(priority: .utility) { core in
                    try core.danmakuSegment(cid: cid, segmentIndex: segmentIndex)
                        .items
                        .sorted { $0.timeSec < $1.timeSec }
                }
                await MainActor.run {
                    guard generation == danmakuLoadGeneration, !Task.isCancelled,
                          cid == vm.currentCid else { return }
                    danmakuSegmentLoadTasks[segmentIndex] = nil
                    danmakuLoadedSegments.insert(segmentIndex)
                    vm.pageCache.storeDanmakuSegment(sortedItems, cid: cid, segmentIndex: segmentIndex)
                    danmaku.mergeItems(sortedItems)
                    if let p = vm.player { danmaku.attach(p) }
                    AppLog.info("danmaku", "分段弹幕加载完成", metadata: [
                        "cid": String(cid),
                        "segment": String(segmentIndex),
                        "count": String(sortedItems.count),
                    ])
                }
            } catch {
                await MainActor.run {
                    guard generation == danmakuLoadGeneration, !Task.isCancelled else { return }
                    danmakuSegmentLoadTasks[segmentIndex] = nil
                    AppLog.error("danmaku", "分段弹幕加载失败", error: error, metadata: [
                        "cid": String(cid),
                        "segment": String(segmentIndex),
                    ])
                }
            }
        }
    }

    private func scheduleDeferredDetailMount(for key: String) {
        deferredDetailMountWork?.cancel()
        shouldMountDetailContent = false
        let work = DispatchWorkItem { [key] in
            guard key == mediaLoadKey else { return }
            shouldMountDetailContent = true
            deferredDetailMountWork = nil
        }
        deferredDetailMountWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.deferredDetailMountDelay,
            execute: work
        )
    }

}
