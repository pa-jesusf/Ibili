import SwiftUI
import Combine
import AVKit
import AVFoundation
import UIKit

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
    @Environment(\.dismissPlayerHost) private var dismissPlayerHost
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
        vm.pictureInPicture.updateAutomaticStart(settings.autoPiPSettings)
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
              PlaybackTimecode.isValid(seconds, duration: vm.playbackDuration ?? 0) else { return }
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
                                   duration: vm.playbackDuration ?? 0) { seconds in
            guard vm.player === player, player.currentItem === playerItem, vm.currentCid == cid else { return }
            seekTo(seconds: seconds)
        }
    }

    private var playbackSurface: some View {
        ZStack {
            Color.black
            if let p = vm.player, !vm.isPreparingInitialItem {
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
                    playbackDuration: vm.playbackDuration,
                    allowsAuxiliaryLayers: vm.isVideoReady && vm.isOverlayPresentationActive,
                    isTemporarySpeedBoostActive: { vm.isTemporarySpeedBoostActive },
                    canBeginTemporarySpeedBoost: { vm.canBeginTemporarySpeedBoost },
                    beginTemporarySpeedBoost: { vm.beginTemporarySpeedBoost() },
                    endTemporarySpeedBoost: { vm.endTemporarySpeedBoost() },
                    shouldResumePlaybackAfterNativeFullscreenExit: { vm.shouldResumePlaybackAfterNativeFullscreenExit },
                    onFirstFrame: { vm.firstFrameReady($0) },
                    onCreated: { vc in
                        playerVCRef.vc = vc
                        vm.frameDisplayState.attach(vc)
                    },
                    onPresentationEvent: handlePresentationEvent,
                    onSeekToTime: { seekTo(seconds: $0) },
                    sponsorBlock: vm.sponsorBlock,
                    interactiveVideo: vm.interactiveVideo
                )
            }
            PlayerLoadingOverlay(
                isCasting: vm.pictureInPicture.isCasting,
                hasError: vm.errorText != nil,
                cover: offlineOnly ? vm.localDirectory?.appendingPathComponent("cover.image").absoluteString ?? "" : item.cover,
                isLoading: vm.isLoading,
                isItemReady: vm.isVideoReady,
                isPreparingItem: vm.isPreparingInitialItem,
                presentation: vm.loadingPresentation,
                displayState: vm.frameDisplayState
            )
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
                        .tint(.white)
                    }
                }
            }
        }
    }

    private func detailContent(viewportSize: CGSize) -> some View {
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
                               onScrollOffsetChange: handleDetailScrollOffsetForPlayerCollapse,
                               viewportSize: viewportSize)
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
            let detailContentWidth = layoutMetrics.detailContentWidth(
                playerWidth: playerWidth,
                safeViewportWidth: detailWidth,
                leadingInset: detailLeadingInset
            )

            ScrollViewReader { pageScrollProxy in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        InterruptibleScrollCapture(context: pageScrollContext)
                            .frame(width: 0, height: 0)
                            .id(Self.playerPageTopAnchorID)

                        ZStack(alignment: .top) {
                            playbackSurface
                            .frame(width: playerWidth, height: expandedPlayerHeight)
                            .opacity(Double(max(0, 1 - collapseProgress * 1.6)))
                            .allowsHitTesting(collapseProgress < 0.78)

                            collapsedPlayerButton(progress: collapseProgress)
                        }
                        .frame(width: playerWidth, height: visiblePlayerHeight, alignment: .top)
                        .clipped()

                        detailContent(viewportSize: CGSize(width: detailContentWidth,
                                                          height: detailViewportHeight))
                        .environment(\.rootBottomSafeAreaInset, bottomInset)
                        .frame(width: detailContentWidth, height: detailViewportHeight, alignment: .top)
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
        .onChange(of: activeSheet?.id) { newValue in
            logPlayerMenu("菜单 sheet 状态变化", metadata: [
                "activeSheet": newValue ?? "nil",
            ])
        }
        .onChange(of: settings.autoPiPSettings) { value in
            vm.pictureInPicture.updateAutomaticStart(value)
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
                danmaku.detach()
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
        .onChange(of: settings.castDanmaku) { _ in vm.refreshCastDanmaku() }
        .onChange(of: settings.danmakuEnabled) { newValue in
            vm.refreshCastDanmaku()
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
                            danmaku.appendLocalEcho(echo)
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
            PlayerToolbarPictureInPicture(coordinator: vm.pictureInPicture) {
                if !isInPlayerHostNavigation {
                    rootNavigation.minimizePlayer()
                } else if router.path.count > 1 {
                    router.minimizePlayer()
                } else {
                    dismissPlayerHost()
                }
            }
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
                     tint: settings.danmakuEnabled ? IbiliTheme.accent : IbiliTheme.textPrimary)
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
