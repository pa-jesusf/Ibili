import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

/// Toggle for displaying BV vs legacy AV id on the video detail page.
enum VideoIdDisplay: String, CaseIterable, Identifiable {
    case bv
    case av
    var id: String { rawValue }
    var label: String { self == .bv ? "BV 号" : "AV 号" }
}

enum DanmakuFrameRateOption: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps90 = 90
    case fps120 = 120

    static let defaultValue = 60

    var id: Int { rawValue }
    var label: String { "\(rawValue) 帧" }

    static func resolve(_ value: Int) -> Int {
        Self(rawValue: value)?.rawValue ?? defaultValue
    }
}

/// Which numeric stat is shown next to the publish-date line on a feed
/// card. Users frequently switch between 弹幕 / 点赞 depending on what
/// they care about; "none" hides the column entirely. 收藏 was removed
/// because the home recommendation feed never carries it, so the option
/// only ever produced empty cards.
enum FeedCardStat: String, CaseIterable, Identifiable {
    case none, danmaku, like
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "不显示"
        case .danmaku: return "弹幕数"
        case .like: return "点赞数"
        }
    }
    var systemImage: String {
        switch self {
        case .none: return ""
        case .danmaku: return "text.bubble.fill"
        case .like: return "heart.fill"
        }
    }
}

enum HomeRecommendSource: String, CaseIterable, Identifiable, Sendable {
    case auto, app, web, desktop
    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动"
        case .app: return "App 推荐"
        case .web: return "Web 推荐"
        case .desktop: return "桌面端推荐"
        }
    }

    var detail: String {
        switch self {
        case .auto: return "优先使用移动端个性化推荐。仅使用 Cookie 登录时采用桌面端推荐。"
        case .app: return "使用移动端推荐。仅有网页 Cookie 时以访客身份请求移动端推荐。"
        case .web: return "使用哔哩哔哩网页首页推荐。"
        case .desktop: return "使用哔哩哔哩桌面客户端的推荐参数。"
        }
    }

    /// The App endpoint mainly returns 4:3 covers. Web and desktop endpoints
    /// mainly return 16:9 covers. Resolve this from the response source because
    /// `auto` may use any of those endpoints.
    static func cardCoverAspectRatio(forResponseSource source: String) -> CGFloat {
        source == "app" ? MediaCardLayout.appRecommendationCoverAspectRatio : MediaCardLayout.coverAspectRatio
    }
}

/// CDN selection for Bilibili media URLs. Names mirror upstream PiliPlus's
/// `CDNService` enum; `auto` keeps Bilibili's returned candidates and lets
/// our HLS proxy pick the fastest reachable host with its startup Range race.
enum MediaCDNService: String, CaseIterable, Identifiable, Sendable {
    case auto
    case baseUrl
    case backupUrl
    case ali
    case alib
    case alio1
    case cos
    case cosb
    case coso1
    case hw
    case hwb
    case hwo1
    case hw_08c
    case hw_08h
    case hw_08ct
    case tf_hw
    case tf_tx
    case akamai
    case aliov
    case cosov
    case hwov
    case hk_bcache

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动"
        case .baseUrl: return "基础 URL"
        case .backupUrl: return "备用 URL"
        case .ali: return "ali（阿里云）"
        case .alib: return "alib（阿里云）"
        case .alio1: return "alio1（阿里云）"
        case .cos: return "cos（腾讯云）"
        case .cosb: return "cosb（腾讯云 VOD）"
        case .coso1: return "coso1（腾讯云）"
        case .hw: return "hw（华为云）"
        case .hwb: return "hwb（华为云）"
        case .hwo1: return "hwo1（华为云）"
        case .hw_08c: return "08c（华为云）"
        case .hw_08h: return "08h（华为云）"
        case .hw_08ct: return "08ct（华为云）"
        case .tf_hw: return "tf_hw（华为云）"
        case .tf_tx: return "tf_tx（腾讯云）"
        case .akamai: return "akamai（海外）"
        case .aliov: return "aliov（阿里云海外）"
        case .cosov: return "cosov（腾讯云海外）"
        case .hwov: return "hwov（华为云海外）"
        case .hk_bcache: return "hk_bcache（Bilibili 海外）"
        }
    }

}

enum PlayerCompletionBehavior: String, CaseIterable, Identifiable {
    case pause
    case loop
    case nextPart

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pause: return "播放完暂停"
        case .loop: return "循环播放"
        case .nextPart: return "自动下一 P"
        }
    }

    var systemImage: String {
        switch self {
        case .pause: return "pause.circle"
        case .loop: return "repeat"
        case .nextPart: return "forward.end"
        }
    }
}

/// Per-screen visibility config for video card meta. Pure value type so
/// it can be diffed cheaply by SwiftUI when passed into card views.
struct FeedCardMetaConfig: Equatable, Hashable {
    var showPlay: Bool
    var showDuration: Bool
    var showPubdate: Bool
    var showAuthor: Bool
    var stat: FeedCardStat
    var statOnPublicationRow = false
    var coverAspectRatio: CGFloat = 16.0 / 9.0

    static let standard = FeedCardMetaConfig(
        showPlay: true,
        showDuration: true,
        showPubdate: false,
        showAuthor: true,
        stat: .danmaku
    )
}

/// User-tunable display preferences. Persisted via `@AppStorage`.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("ibili.appearance") var appearance: AppAppearance = .dark

    /// `0` means "auto" — pick by size class. Otherwise an explicit column count.
    @AppStorage("ibili.feed.columns") var columnsRaw: Int = 0
    /// `0` means "auto" — quality derived from cell pixel size. Otherwise a
    /// Bilibili `@<q>q.webp` quality value (e.g. 60, 75, 90, 100).
    @AppStorage("ibili.feed.imageQuality") var imageQualityRaw: Int = 0
    /// Preferred initial video quality (Bilibili `qn` code).
    /// `0` means "use the highest quality available for this video".
    /// Common values: 16=360P, 32=480P, 64=720P, 80=1080P, 112=1080P+, 120=4K,
    /// 116=1080P60, 125=HDR, 126=杜比, 127=8K.
    @AppStorage("ibili.player.preferredQn") var preferredQn: Int = 0
    /// Preferred audio quality (Bilibili audio stream id).
    /// `0` means "use the highest audio quality available for this video".
    /// Common values: 30251=Hi-Res, 30250=杜比全景声, 30280=192K, 30232=132K, 30216=64K.
    @AppStorage("ibili.player.preferredAudioQn") var preferredAudioQn: Int = 0
    /// One-shot migration for older builds that hard-coded `64` (720P) as the
    /// implicit default. New default behaviour is "highest available".
    @AppStorage("ibili.player.preferredQnMigrated") private var preferredQnMigrated: Bool = false
    /// One-shot migration from the previous hard-coded Hi-Res default to
    /// the new "highest available" behaviour.
    @AppStorage("ibili.player.preferredAudioQnMigrated") private var preferredAudioQnMigrated: Bool = false
    /// Whether to show danmaku overlay during playback.
    @AppStorage("ibili.player.autoPiP") var autoPiP = PlayerAutoPiPSettings().normal
    @AppStorage("ibili.player.autoPiPCasting") var autoPiPCasting = PlayerAutoPiPSettings().casting

    var autoPiPSettings: PlayerAutoPiPSettings {
        PlayerAutoPiPSettings(normal: autoPiP, casting: autoPiPCasting)
    }

    @AppStorage("ibili.player.castDanmaku") var castDanmaku = false
    @AppStorage("ibili.player.danmakuEnabled") var danmakuEnabled: Bool = true
    /// Show a transient "长按可发送弹幕" hint when danmaku is enabled.
    /// Off ⇒ user has acknowledged it and doesn't want to be reminded.
    @AppStorage("ibili.player.showDanmakuSendHint") var showDanmakuSendHint: Bool = true
    /// Danmaku opacity, 0.1 ... 1.0.
    @AppStorage("ibili.player.danmakuOpacity") var danmakuOpacity: Double = 0.85
    /// Upstream-compatible danmaku cloud-block weight, 0...11.
    @AppStorage("ibili.player.danmakuBlockLevel") var danmakuBlockLevel: Int = 0
    /// Preferred danmaku render/update frame rate.
    @AppStorage("ibili.player.danmakuFrameRate") var danmakuFrameRate: Int = 60
    /// Black outline width applied to *normal* danmaku (modes 1/4/5)
    /// for readability over busy backgrounds. Stored as a percentage
    /// of the font's point size (CoreText `kCTStrokeWidthAttributeName`
    /// is interpreted in those units), 0 disables the outline. Does
    /// not touch advanced (mode 7) bullets — those carry their own
    /// styling already and the user explicitly does not want them
    /// touched. Range 0...6, default 3.
    @AppStorage("ibili.player.danmakuStrokeWidth") var danmakuStrokeWidth: Double = 3.0
    /// Font weight for *normal* danmaku, 1...9 mapping to
    /// UIFont.Weight (1=ultraLight ... 5=medium 6=semibold 9=black).
    /// Default 6 (semibold) matches the previous hard-coded weight.
    @AppStorage("ibili.player.danmakuFontWeight") var danmakuFontWeight: Int = 6
    /// Font-size multiplier for *normal* danmaku, applied on top of
    /// the per-bullet `fontSize` field. Range 0.6...1.6, default 1.0.
    @AppStorage("ibili.player.danmakuFontScale") var danmakuFontScale: Double = 1.0
    /// Global playback gain in decibels, applied to every AVPlayer via
    /// its `volume` property (relative to the system volume slider).
    /// Range -20 ... 0 dB — only attenuation is supported because
    /// AVPlayer's volume caps at 1.0. Default -15 dB brings B 站
    /// content roughly in line with system loudness of 标准 apps
    /// (≈ 40 dB SPL at min system volume), which the user reported
    /// is otherwise ~15 dB louder than peers.
    @AppStorage("ibili.player.audioGainDb") var audioGainDb: Double = -15
    /// Applies Bilibili's per-video loudness analysis on top of the base
    /// attenuation. The result never exceeds AVPlayer's unity gain.
    @AppStorage("ibili.player.loudnessNormalizationEnabled") var loudnessNormalizationEnabled: Bool = true
    @AppStorage("ibili.sponsorBlock.server") var sponsorServer = SponsorServer.community
    @AppStorage("ibili.sponsorBlock.enabled") var sponsorBlockEnabled = true
    @AppStorage("ibili.sponsorBlock.notifications") var sponsorBlockNotifications = true
    @AppStorage("ibili.sponsorBlock.sources") private var sponsorBlockSourcesRaw = "https://bsb.prts.cc\nhttps://bsb.nekoha149.dpdns.org"
    @AppStorage("ibili.sponsorBlock.policies") private var sponsorBlockPoliciesRaw = "{}"
    @AppStorage("ibili.sponsorBlock.disabledVideos") private var sponsorBlockDisabledVideosRaw = "[]"

    var sponsorSourceServers: [String] {
        sponsorBlockSourcesRaw
            .split(whereSeparator: \.isNewline)
            .compactMap { SponsorServer.normalize(String($0)) }
    }

    var sponsorConfiguration: SponsorConfiguration {
        let raw = (try? JSONDecoder().decode([String: SponsorSkipPolicy].self, from: Data(sponsorBlockPoliciesRaw.utf8))) ?? [:]
        let policies = Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
            SponsorCategory(rawValue: key).map { ($0, value) }
        })
        let disabled = (try? JSONDecoder().decode(Set<String>.self, from: Data(sponsorBlockDisabledVideosRaw.utf8))) ?? []
        return SponsorConfiguration(server: sponsorServer, additionalServers: sponsorSourceServers,
                                    enabled: sponsorBlockEnabled, showsNotification: sponsorBlockNotifications,
                                    policies: policies, disabledVideos: disabled)
    }

    func setSponsorSourceEnabled(_ enabled: Bool, for server: String) {
        guard let normalized = SponsorServer.normalize(server) else { return }
        var sources = sponsorSourceServers.filter { $0 != normalized }
        if enabled { sources.append(normalized) }
        sponsorBlockSourcesRaw = sources.joined(separator: "\n")
    }

    func setSponsorPolicy(_ value: SponsorSkipPolicy, for category: SponsorCategory) {
        var policies = sponsorConfiguration.policies
        policies[category] = value
        let raw = Dictionary(uniqueKeysWithValues: policies.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(raw), let string = String(data: data, encoding: .utf8) {
            sponsorBlockPoliciesRaw = string
        }
    }

    func setSponsorDisabled(_ disabled: Bool, for bvid: String) {
        var videos = sponsorConfiguration.disabledVideos
        if disabled { videos.insert(bvid) } else { videos.remove(bvid) }
        if let data = try? JSONEncoder().encode(videos), let string = String(data: data, encoding: .utf8) {
            sponsorBlockDisabledVideosRaw = string
        }
    }
    @AppStorage("ibili.player.completionBehavior") private var completionBehaviorRaw: String = PlayerCompletionBehavior.pause.rawValue
    @AppStorage("ibili.player.cdnService") private var cdnServiceRaw: String = MediaCDNService.auto.rawValue
    @AppStorage("ibili.home.recommendSource") private var homeRecommendSourceRaw: String = HomeRecommendSource.auto.rawValue

    /// Whether the video detail page displays the canonical BV id or
    /// the legacy `av<aid>` form. Mirrors the upstream toggle.
    @AppStorage("ibili.video.idDisplay") var videoIdDisplayRaw: String = VideoIdDisplay.bv.rawValue
    var videoIdDisplay: VideoIdDisplay {
        get { VideoIdDisplay(rawValue: videoIdDisplayRaw) ?? .bv }
        set { videoIdDisplayRaw = newValue.rawValue }
    }

    var cdnService: MediaCDNService {
        get { MediaCDNService(rawValue: cdnServiceRaw) ?? .auto }
        set { cdnServiceRaw = newValue.rawValue }
    }

    var homeRecommendSource: HomeRecommendSource {
        get { HomeRecommendSource(rawValue: homeRecommendSourceRaw) ?? .auto }
        set { homeRecommendSourceRaw = newValue.rawValue }
    }

    var completionBehavior: PlayerCompletionBehavior {
        get { PlayerCompletionBehavior(rawValue: completionBehaviorRaw) ?? .pause }
        set {
            guard completionBehaviorRaw != newValue.rawValue else { return }
            objectWillChange.send()
            completionBehaviorRaw = newValue.rawValue
        }
    }

    func playbackCacheVariantKey() -> String {
        cdnService.rawValue
    }

    // MARK: - Feed-card meta visibility (per screen)
    //
    // Home and Search keep separate flags where those flags actually
    // affect rendering. Home recommendation cards do not receive stable
    // publish-time / extra-stat data, so those two slots are hard-disabled.
    @AppStorage("ibili.card.home.showPlay") var homeShowPlay: Bool = true
    @AppStorage("ibili.card.home.showDuration") var homeShowDuration: Bool = true
    @AppStorage("ibili.card.home.showAuthor") var homeShowAuthor: Bool = true

    @AppStorage("ibili.card.search.showPlay") var searchShowPlay: Bool = true
    @AppStorage("ibili.card.search.showDuration") var searchShowDuration: Bool = true
    @AppStorage("ibili.card.search.showPubdate") var searchShowPubdate: Bool = true
    @AppStorage("ibili.card.search.showAuthor") var searchShowAuthor: Bool = true
    @AppStorage("ibili.card.search.stat") private var searchStatRaw: String = FeedCardStat.danmaku.rawValue

    @AppStorage("ibili.comments.showPreviewReplies") var commentShowPreviewReplies: Bool = true
    @AppStorage("ibili.comments.showLevel") var commentShowLevel: Bool = true
    @AppStorage("ibili.comments.showUPBadge") var commentShowUPBadge: Bool = true
    @AppStorage("ibili.comments.showLocation") var commentShowLocation: Bool = true

    var searchCardStat: FeedCardStat {
        get { FeedCardStat(rawValue: searchStatRaw) ?? .danmaku }
        set { searchStatRaw = newValue.rawValue }
    }

    /// Disk-cache size cap for cover images, in MB. Stored as raw
    /// `Int64` bytes so `ImageDiskCache` can read the same value
    /// without going through `@AppStorage`.
    @AppStorage("ibili.cache.imageMaxBytes") var imageCacheMaxBytesRaw: Int = 256 * 1024 * 1024
    var imageCacheMaxMB: Int {
        get { max(imageCacheMaxBytesRaw / (1024 * 1024), 16) }
        set {
            let clamped = min(max(newValue, 16), 4096)
            imageCacheMaxBytesRaw = clamped * 1024 * 1024
            ImageDiskCache.shared.maxBytes = Int64(clamped) * 1024 * 1024
        }
    }

    var homeCardMeta: FeedCardMetaConfig {
        // Home recommendation feed never carries a like count and
        // rarely carries a pubdate, so we hard-disable both slots
        // regardless of the user's stored preference — keeps every
        // home card visually consistent.
        FeedCardMetaConfig(
            showPlay: homeShowPlay,
            showDuration: homeShowDuration,
            showPubdate: false,
            showAuthor: homeShowAuthor,
            stat: .none,
            coverAspectRatio: MediaCardLayout.coverAspectRatio
        )
    }

    var searchCardMeta: FeedCardMetaConfig {
        FeedCardMetaConfig(
            showPlay: searchShowPlay,
            showDuration: searchShowDuration,
            showPubdate: searchShowPubdate,
            showAuthor: searchShowAuthor,
            stat: searchCardStat,
            statOnPublicationRow: true
        )
    }

    private let maxFeedColumns = 4

    /// Resolves the effective column count given the current layout context.
    /// iOS defaults to 2 columns on phones and opens at most 4 columns.
    func effectiveColumns(horizontal: UserInterfaceSizeClass?, width: CGFloat) -> Int {
        let clampedStoredColumns = min(max(columnsRaw, 0), maxFeedColumns)
        if clampedStoredColumns != columnsRaw {
            columnsRaw = clampedStoredColumns
        }
        if clampedStoredColumns > 0 { return clampedStoredColumns }
        // Auto: width buckets tuned for iPhone portrait/landscape, iPad split
        // columns, and full-width iPad grids.
        switch width {
        case ..<480:   return 2          // iPhone portrait
        case ..<700:   return 3          // iPhone landscape / small iPad split
        case ..<900:   return 3          // iPad half-width split
        case ..<1120:  return horizontal == .compact ? 2 : 4
        default:       return horizontal == .compact ? 2 : 4
        }
    }

    /// Returns the Bilibili `@<q>q` quality to request, or `nil` for "size-only,
    /// no explicit quality" so the CDN picks based on the resize box.
    func resolvedImageQuality() -> Int? {
        imageQualityRaw <= 0 ? nil : imageQualityRaw
    }

    /// Returns the preferred startup quality after applying the one-shot
    /// migration from the previous hard-coded 720P default.
    func resolvedPreferredVideoQn() -> Int {
        if !preferredQnMigrated && preferredQn == 64 {
            preferredQn = 0
            preferredQnMigrated = true
        } else if !preferredQnMigrated {
            preferredQnMigrated = true
        }
        return preferredQn
    }

    func resolvedPreferredAudioQn() -> Int {
        if !preferredAudioQnMigrated && preferredAudioQn == 30251 {
            preferredAudioQn = 0
            preferredAudioQnMigrated = true
        } else if !preferredAudioQnMigrated {
            preferredAudioQnMigrated = true
        }
        return preferredAudioQn
    }

    func resolvedDanmakuBlockLevel() -> Int {
        let resolved = min(max(danmakuBlockLevel, 0), 11)
        if danmakuBlockLevel != resolved {
            danmakuBlockLevel = resolved
        }
        return resolved
    }

    func resolvedDanmakuFrameRate() -> Int {
        let resolved = DanmakuFrameRateOption.resolve(danmakuFrameRate)
        if danmakuFrameRate != resolved {
            danmakuFrameRate = resolved
        }
        return resolved
    }

    func resolvedDanmakuStrokeWidth() -> Double {
        let resolved = min(max(danmakuStrokeWidth, 0), 6)
        if danmakuStrokeWidth != resolved {
            danmakuStrokeWidth = resolved
        }
        return resolved
    }

    func resolvedDanmakuFontWeight() -> Int {
        let resolved = min(max(danmakuFontWeight, 1), 9)
        if danmakuFontWeight != resolved {
            danmakuFontWeight = resolved
        }
        return resolved
    }

    func resolvedDanmakuFontScale() -> Double {
        let resolved = min(max(danmakuFontScale, 0.6), 1.6)
        if danmakuFontScale != resolved {
            danmakuFontScale = resolved
        }
        return resolved
    }

    /// Clamps `audioGainDb` to the supported attenuation range and
    /// returns it. AVPlayer's `volume` cannot boost above unity, so
    /// we cap the maximum at 0 dB.
    func resolvedAudioGainDb() -> Double {
        let resolved = min(max(audioGainDb, -20), 0)
        if audioGainDb != resolved {
            audioGainDb = resolved
        }
        return resolved
    }

}
