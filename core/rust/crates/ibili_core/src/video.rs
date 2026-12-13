mod detail;
mod streams;
use crate::dto::{OfflinePlayUrl, PlayUrl, PlayUrlVolume, VideoSubtitle, VideoViewPoint};
use crate::dto::{PgcEpisode, PgcSeason, PgcStat};
use crate::error::{CoreError, CoreResult};
use crate::signer::{WbiKey, WbiSigner};
use crate::Core;
use serde::{Deserialize, Deserializer};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};
use streams::{build_playurl_from_web_response, StreamSource};

const URL_PLAYURL_WEB: &str = "https://api.bilibili.com/x/player/wbi/playurl";
const URL_PLAYER_INFO: &str = "https://api.bilibili.com/x/player/wbi/v2";
const URL_PLAYVIEW_OGV: &str = "https://api.bilibili.com/ogv/player/playview";
const URL_PLAYURL_PGC: &str = "https://api.bilibili.com/pgc/player/web/v2/playurl";
const URL_PLAYURL_TV: &str = "https://api.bilibili.com/x/tv/playurl";
const URL_PGC_INFO: &str = "https://api.bilibili.com/pgc/view/web/season";
static DM_PARAM_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Deserialize)]
struct PlayUrlRoot {
    #[serde(default)]
    quality: i64,
    #[serde(default)]
    format: String,
    #[serde(default)]
    timelength: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    durl: Vec<Durl>,
    #[serde(default, deserialize_with = "null_as_default")]
    accept_quality: Vec<i64>,
    #[serde(default, deserialize_with = "null_as_default")]
    accept_description: Vec<String>,
    #[serde(default)]
    dash: Option<Dash>,
    #[serde(default)]
    volume: Option<PlayUrlVolume>,
    /// Bilibili-recorded resume position in milliseconds. Present
    /// for logged-in playback when the user previously watched this
    /// cid; absent / 0 otherwise.
    #[serde(default)]
    last_play_time: i64,
    #[serde(default)]
    last_play_cid: i64,
    #[serde(default)]
    subtitle: Option<SubtitleInfoWire>,
    #[serde(default, deserialize_with = "null_as_default")]
    view_points: Vec<ViewPointWire>,
}

#[derive(Default, Deserialize)]
struct PlayerInfoWire {
    #[serde(default)]
    interaction: Option<crate::interactive_video::InteractiveInfo>,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    last_play_cid: i64,
    #[serde(default)]
    subtitle: Option<SubtitleInfoWire>,
    #[serde(default, deserialize_with = "null_as_default")]
    view_points: Vec<ViewPointWire>,
}

#[derive(Default, Deserialize)]
struct SubtitleInfoWire {
    #[serde(default, deserialize_with = "null_as_default")]
    subtitles: Vec<SubtitleWire>,
}

#[derive(Default, Deserialize)]
struct SubtitleWire {
    #[serde(default, deserialize_with = "null_as_default")]
    lan: String,
    #[serde(default, deserialize_with = "null_as_default")]
    lan_doc: String,
    #[serde(default, deserialize_with = "null_as_default")]
    subtitle_url: String,
    #[serde(default, deserialize_with = "null_as_default")]
    subtitle_url_v2: String,
    #[serde(default, rename = "type", deserialize_with = "lenient_i64_value")]
    kind: i64,
}

#[derive(Default, Deserialize)]
struct ViewPointWire {
    #[serde(default, rename = "type", deserialize_with = "lenient_i64_value")]
    kind: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    from: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    to: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    content: String,
    #[serde(default, alias = "imgUrl", deserialize_with = "null_as_default")]
    img_url: String,
}

#[derive(Deserialize)]
struct OgvPlayView {
    video_info: Option<PlayUrlRoot>,
    watch_progress: Option<OgvWatchProgress>,
    arc: Option<OgvArc>,
    not_playable_reason: Option<OgvUnavailable>,
}

#[derive(Deserialize)]
struct OgvArc {
    #[serde(default)]
    is_drm: bool,
}

#[derive(Deserialize)]
struct OgvUnavailable {
    #[serde(default, deserialize_with = "lenient_i64_value")]
    code: i64,
    #[serde(default)]
    message: String,
}

#[derive(Deserialize)]
struct OgvWatchProgress {
    current_watch_progress: Option<i64>,
    current_progress: Option<i64>,
}

impl OgvWatchProgress {
    fn milliseconds(&self) -> i64 {
        self.current_watch_progress
            .or(self.current_progress)
            .unwrap_or(0)
    }
}

impl OgvPlayView {
    // The upstream protocol directs DRM titles without video_info to the PGC endpoint.
    fn into_stream(self) -> CoreResult<Option<(PlayUrlRoot, i64)>> {
        if let Some(info) = self.video_info {
            return Ok(Some((
                info,
                self.watch_progress.map_or(0, |p| p.milliseconds()),
            )));
        }
        if self.arc.is_some_and(|arc| arc.is_drm) {
            return Ok(None);
        }
        if let Some(reason) = self.not_playable_reason {
            return Err(CoreError::Api {
                code: reason.code,
                msg: reason.message,
            });
        }
        Err(CoreError::Decode("missing OGV video_info".into()))
    }
}

#[derive(Deserialize)]
struct PgcPlayUrlEnvelope {
    #[serde(default)]
    code: i64,
    #[serde(default)]
    message: String,
    #[serde(default)]
    result: Option<PgcPlayUrlResult>,
}

#[derive(Deserialize)]
struct PgcPlayUrlResult {
    video_info: PlayUrlRoot,
    #[serde(default)]
    play_view_business_info: Option<PgcPlayViewBusinessInfo>,
}

#[derive(Default, Deserialize)]
struct PgcPlayViewBusinessInfo {
    #[serde(default)]
    user_status: Option<PgcPlayUserStatus>,
}

#[derive(Default, Deserialize)]
struct PgcPlayUserStatus {
    watch_progress: Option<OgvWatchProgress>,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    current_watch_progress: i64,
}

#[derive(Deserialize)]
struct PgcSeasonEnvelope {
    #[serde(default)]
    code: i64,
    #[serde(default)]
    message: String,
    #[serde(default)]
    result: Option<PgcSeasonWire>,
}

#[derive(Default, Deserialize)]
struct PgcSeasonWire {
    #[serde(default, deserialize_with = "lenient_i64_value")]
    season_id: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    media_id: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    title: String,
    #[serde(default, deserialize_with = "null_as_default")]
    season_title: String,
    #[serde(default, deserialize_with = "null_as_default")]
    cover: String,
    #[serde(default, deserialize_with = "null_as_default")]
    evaluate: String,
    #[serde(default, deserialize_with = "null_as_default")]
    subtitle: String,
    #[serde(default, deserialize_with = "null_as_default")]
    areas: Vec<PgcAreaWire>,
    #[serde(default, deserialize_with = "null_as_default")]
    actors: String,
    #[serde(default)]
    rating: Option<PgcRatingWire>,
    #[serde(default)]
    new_ep: Option<PgcNewEpWire>,
    #[serde(default, rename = "type", deserialize_with = "lenient_i64_value")]
    season_type: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    episodes: Vec<PgcEpisodeWire>,
    #[serde(default, deserialize_with = "null_as_default")]
    section: Vec<PgcSectionWire>,
    #[serde(default)]
    stat: Option<PgcStatWire>,
    #[serde(default)]
    up_info: Option<PgcUpInfoWire>,
}

#[derive(Default, Deserialize)]
struct PgcSectionWire {
    #[serde(default, deserialize_with = "null_as_default")]
    episodes: Vec<PgcEpisodeWire>,
}

#[derive(Default, Deserialize)]
struct PgcAreaWire {
    #[serde(default, deserialize_with = "null_as_default")]
    name: String,
}

#[derive(Default, Deserialize)]
struct PgcRatingWire {
    #[serde(default, deserialize_with = "lenient_score_string")]
    score: String,
}

#[derive(Default, Deserialize)]
struct PgcNewEpWire {
    #[serde(default, deserialize_with = "null_as_default")]
    desc: String,
}

#[derive(Clone, Default, Deserialize)]
struct PgcEpisodeWire {
    #[serde(default, deserialize_with = "lenient_i64_value")]
    aid: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    cid: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    bvid: String,
    #[serde(default, deserialize_with = "null_as_default")]
    cover: String,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    ep_id: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    id: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    title: String,
    #[serde(default, deserialize_with = "null_as_default")]
    long_title: String,
    #[serde(default, deserialize_with = "null_as_default")]
    show_title: String,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    duration: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    pub_time: i64,
    #[serde(
        default,
        alias = "release_date",
        deserialize_with = "lenient_i64_value"
    )]
    release_date: i64,
    #[serde(default, deserialize_with = "null_as_default")]
    badge: String,
}

#[derive(Default, Deserialize)]
struct PgcStatWire {
    #[serde(default, alias = "views", deserialize_with = "lenient_i64_value")]
    view: i64,
    #[serde(default, alias = "danmakus", deserialize_with = "lenient_i64_value")]
    danmaku: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    reply: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    favorite: i64,
    #[serde(default, alias = "coins", deserialize_with = "lenient_i64_value")]
    coin: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    share: i64,
    #[serde(default, alias = "likes", deserialize_with = "lenient_i64_value")]
    like: i64,
}

#[derive(Default, Deserialize)]
struct PgcUpInfoWire {
    #[serde(default, deserialize_with = "lenient_i64_value")]
    mid: i64,
    #[serde(default, alias = "uname", deserialize_with = "null_as_default")]
    name: String,
}

#[derive(Clone, Deserialize)]
struct Durl {
    #[serde(default)]
    url: String,
    #[serde(default, deserialize_with = "null_as_default")]
    backup_url: Vec<String>,
}

#[derive(Deserialize)]
struct Dash {
    #[serde(default, deserialize_with = "null_as_default")]
    video: Vec<DashVideo>,
    #[serde(default, deserialize_with = "null_as_default")]
    audio: Vec<DashAudio>,
    #[serde(default)]
    flac: Option<FlacAudio>,
    #[serde(default)]
    dolby: Option<DolbyAudio>,
}

#[derive(Default, Deserialize)]
struct FlacAudio {
    #[serde(default)]
    audio: Option<DashAudio>,
}

#[derive(Default, Deserialize)]
struct DolbyAudio {
    #[serde(default, deserialize_with = "null_as_default")]
    audio: Vec<DashAudio>,
}

#[derive(Clone)]
struct DashVideo {
    head: Option<u64>,
    id: i64,
    base_url: String,
    backup_url: Vec<String>,
    codecs: String,
    bandwidth: i64,
    width: i64,
    height: i64,
    frame_rate: String,
}

#[derive(Clone)]
struct DashAudio {
    head: Option<u64>,
    id: i64,
    base_url: String,
    backup_url: Vec<String>,
    codecs: String,
    bandwidth: i64,
}

#[derive(Default, Deserialize)]
struct DashVideoWire {
    #[serde(default)]
    segment_base: serde_json::Value,
    #[serde(default, rename = "SegmentBase")]
    segment_base_camel: serde_json::Value,
    #[serde(default)]
    id: i64,
    #[serde(default)]
    base_url: String,
    #[serde(default, rename = "baseUrl")]
    base_url_camel: String,
    #[serde(default, deserialize_with = "null_as_default")]
    backup_url: Vec<String>,
    #[serde(default, rename = "backupUrl", deserialize_with = "null_as_default")]
    backup_url_camel: Vec<String>,
    #[serde(default)]
    codecs: String,
    #[serde(default)]
    bandwidth: i64,
    #[serde(default, rename = "bandWidth")]
    bandwidth_camel: i64,
    #[serde(default)]
    width: i64,
    #[serde(default)]
    height: i64,
    #[serde(default)]
    frame_rate: String,
    #[serde(default, rename = "frameRate")]
    frame_rate_camel: String,
}

#[derive(Default, Deserialize)]
struct DashAudioWire {
    #[serde(default)]
    segment_base: serde_json::Value,
    #[serde(default, rename = "SegmentBase")]
    segment_base_camel: serde_json::Value,
    #[serde(default)]
    id: i64,
    #[serde(default)]
    base_url: String,
    #[serde(default, rename = "baseUrl")]
    base_url_camel: String,
    #[serde(default, deserialize_with = "null_as_default")]
    backup_url: Vec<String>,
    #[serde(default, rename = "backupUrl", deserialize_with = "null_as_default")]
    backup_url_camel: Vec<String>,
    #[serde(default)]
    codecs: String,
    #[serde(default)]
    bandwidth: i64,
    #[serde(default, rename = "bandWidth")]
    bandwidth_camel: i64,
}

fn null_as_default<'de, D, T>(de: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Default + serde::Deserialize<'de>,
{
    Ok(Option::<T>::deserialize(de)?.unwrap_or_default())
}

fn lenient_i64_value<'de, D>(de: D) -> Result<i64, D::Error>
where
    D: serde::Deserializer<'de>,
{
    use serde_json::Value;
    let v = Option::<Value>::deserialize(de)?;
    Ok(match v {
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0),
        Some(Value::String(s)) => s.parse().unwrap_or(0),
        Some(Value::Bool(b)) => i64::from(b),
        _ => 0,
    })
}

fn lenient_score_string<'de, D>(de: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    use serde_json::Value;
    let v = Option::<Value>::deserialize(de)?;
    Ok(match v {
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                if i > 0 {
                    i.to_string()
                } else {
                    String::new()
                }
            } else if let Some(f) = n.as_f64() {
                if f > 0.0 {
                    let mut s = format!("{:.1}", f);
                    if s.ends_with(".0") {
                        s.truncate(s.len() - 2);
                    }
                    s
                } else {
                    String::new()
                }
            } else {
                String::new()
            }
        }
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            if trimmed.is_empty() || trimmed == "0" || trimmed == "0.0" {
                String::new()
            } else {
                trimmed.to_string()
            }
        }
        _ => String::new(),
    })
}

fn prefer_non_empty(primary: String, secondary: String) -> String {
    if !primary.is_empty() {
        primary
    } else {
        secondary
    }
}

fn prefer_non_empty_vec<T>(primary: Vec<T>, secondary: Vec<T>) -> Vec<T> {
    if !primary.is_empty() {
        primary
    } else {
        secondary
    }
}

fn prefer_non_zero(primary: i64, secondary: i64) -> i64 {
    if primary != 0 {
        primary
    } else {
        secondary
    }
}

fn map_subtitles(info: Option<SubtitleInfoWire>) -> Vec<VideoSubtitle> {
    let mut subtitles = info
        .map(|info| {
            info.subtitles
                .into_iter()
                .filter_map(|s| {
                    let subtitle_url = s.subtitle_url.trim().to_string();
                    let subtitle_url_v2 = s.subtitle_url_v2.trim().to_string();
                    if subtitle_url.is_empty() && subtitle_url_v2.is_empty() {
                        return None;
                    }
                    let is_ai = s.kind == 1;
                    let mut lan_doc = s.lan_doc.trim().to_string();
                    if lan_doc.is_empty() {
                        lan_doc = s.lan.clone();
                    }
                    if is_ai && !lan_doc.contains("AI") && !lan_doc.contains("ai") {
                        lan_doc.push_str("（AI）");
                    }
                    Some(VideoSubtitle {
                        lan: s.lan,
                        lan_doc,
                        subtitle_url,
                        subtitle_url_v2,
                        is_ai,
                    })
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    subtitles.sort_by(|a, b| {
        let a_zh = a.lan.contains("zh");
        let b_zh = b.lan.contains("zh");
        b_zh.cmp(&a_zh).then(a.is_ai.cmp(&b.is_ai))
    });
    subtitles
}

fn map_view_points(points: Vec<ViewPointWire>) -> Vec<VideoViewPoint> {
    points
        .into_iter()
        .filter(|p| p.kind == 2 && p.to > p.from && p.from >= 0)
        .map(|p| VideoViewPoint {
            kind: p.kind,
            from_sec: p.from,
            to_sec: p.to,
            content: p.content,
            image_url: p.img_url,
        })
        .collect()
}

fn merge_player_info(play: &mut PlayUrl, info: PlayerInfoWire) {
    play.interaction = info.interaction.filter(|i| i.graph_version > 0);
    let subtitles = map_subtitles(info.subtitle);
    if !subtitles.is_empty() {
        play.subtitles = subtitles;
    }

    let view_points = map_view_points(info.view_points);
    if !view_points.is_empty() {
        play.view_points = view_points;
    }

    if play.last_play_cid == 0 && info.last_play_cid != 0 {
        play.last_play_cid = info.last_play_cid;
    }
}

fn index_end(base: &serde_json::Value) -> Option<u64> {
    let raw = base
        .get("index_range")
        .or_else(|| base.get("indexRange"))?
        .as_str()?;
    let (start, end) = raw.split_once('-')?;
    let end = end.parse::<u64>().ok()?;
    (start.parse::<u64>().ok()? <= end && end < 1_048_576).then_some(end + 1)
}

impl From<DashVideoWire> for DashVideo {
    fn from(wire: DashVideoWire) -> Self {
        Self {
            head: index_end(&wire.segment_base).or_else(|| index_end(&wire.segment_base_camel)),
            id: wire.id,
            base_url: prefer_non_empty(wire.base_url, wire.base_url_camel),
            backup_url: prefer_non_empty_vec(wire.backup_url, wire.backup_url_camel),
            codecs: wire.codecs,
            bandwidth: prefer_non_zero(wire.bandwidth, wire.bandwidth_camel),
            width: wire.width,
            height: wire.height,
            frame_rate: prefer_non_empty(wire.frame_rate, wire.frame_rate_camel),
        }
    }
}

impl From<DashAudioWire> for DashAudio {
    fn from(wire: DashAudioWire) -> Self {
        Self {
            head: index_end(&wire.segment_base).or_else(|| index_end(&wire.segment_base_camel)),
            id: wire.id,
            base_url: prefer_non_empty(wire.base_url, wire.base_url_camel),
            backup_url: prefer_non_empty_vec(wire.backup_url, wire.backup_url_camel),
            codecs: wire.codecs,
            bandwidth: prefer_non_zero(wire.bandwidth, wire.bandwidth_camel),
        }
    }
}

impl<'de> Deserialize<'de> for DashVideo {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        DashVideoWire::deserialize(deserializer).map(Into::into)
    }
}

impl<'de> Deserialize<'de> for DashAudio {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        DashAudioWire::deserialize(deserializer).map(Into::into)
    }
}

impl PgcSeasonWire {
    fn into_pgc_season(self) -> PgcSeason {
        let mut episodes = self
            .episodes
            .into_iter()
            .chain(
                self.section
                    .into_iter()
                    .flat_map(|section| section.episodes),
            )
            .map(PgcEpisodeWire::into_pgc_episode)
            .filter(|ep| ep.ep_id > 0 && ep.cid > 0)
            .collect::<Vec<_>>();
        episodes.sort_by_key(|ep| ep.ep_id);
        episodes.dedup_by_key(|ep| ep.ep_id);

        let stat = self.stat.unwrap_or_default();
        let up_info = self.up_info.unwrap_or_default();
        let rating_score = self.rating.map(|rating| rating.score).unwrap_or_default();
        let new_ep_desc = self.new_ep.map(|ep| ep.desc).unwrap_or_default();
        PgcSeason {
            season_id: self.season_id,
            media_id: self.media_id,
            title: self.title,
            season_title: self.season_title,
            cover: self.cover,
            evaluate: self.evaluate,
            subtitle: self.subtitle,
            areas: self
                .areas
                .into_iter()
                .map(|area| area.name)
                .filter(|name| !name.trim().is_empty())
                .collect(),
            actors: self.actors,
            rating_score,
            new_ep_desc,
            season_type: self.season_type,
            up_mid: up_info.mid,
            up_name: up_info.name,
            stat: PgcStat {
                view: stat.view,
                danmaku: stat.danmaku,
                reply: stat.reply,
                favorite: stat.favorite,
                coin: stat.coin,
                share: stat.share,
                like: stat.like,
            },
            episodes,
        }
    }
}

impl PgcEpisodeWire {
    fn into_pgc_episode(self) -> PgcEpisode {
        let title = if !self.show_title.is_empty() {
            self.show_title
        } else {
            self.title
        };
        PgcEpisode {
            ep_id: if self.ep_id > 0 { self.ep_id } else { self.id },
            aid: self.aid,
            bvid: self.bvid,
            cid: self.cid,
            title,
            long_title: self.long_title,
            cover: self.cover,
            duration_sec: normalize_pgc_duration_sec(self.duration),
            pub_time: if self.pub_time > 0 {
                self.pub_time
            } else {
                self.release_date
            },
            badge: self.badge,
        }
    }
}

fn normalize_pgc_duration_sec(duration: i64) -> i64 {
    if duration > 24 * 60 * 60 {
        duration / 1000
    } else {
        duration
    }
}

fn video_identity_params(aid: i64, bvid: &str) -> CoreResult<Vec<(String, String)>> {
    if !bvid.trim().is_empty() {
        Ok(vec![("bvid".into(), bvid.trim().to_string())])
    } else if aid > 0 {
        Ok(vec![("aid".into(), aid.to_string())])
    } else {
        Err(CoreError::InvalidArgument("aid/bvid invalid".into()))
    }
}

enum TvTarget {
    Video(i64),
    Episode(i64),
}

impl Core {
    pub fn video_interactive_info(
        &self,
        aid: i64,
        bvid: &str,
        cid: i64,
    ) -> CoreResult<Option<crate::interactive_video::InteractiveInfo>> {
        if cid <= 0 {
            return Err(CoreError::InvalidArgument("cid required".into()));
        }
        let key = self.http.wbi_key()?;
        Ok(self
            .fetch_player_info(aid, bvid, cid, 0, 0, &key)?
            .interaction
            .filter(|i| i.graph_version > 0))
    }

    /// Resolve the default page `cid` from either canonical UGC identity.
    /// Message notifications commonly carry only an aid, while search rows
    /// commonly carry only a bvid.
    pub fn video_view_cid(&self, aid: i64, bvid: &str) -> CoreResult<i64> {
        const URL_VIEW: &str = "https://api.bilibili.com/x/web-interface/view";

        #[derive(Deserialize)]
        struct ViewData {
            #[serde(default)]
            cid: i64,
            #[serde(default)]
            pages: Vec<ViewPage>,
        }
        #[derive(Deserialize)]
        struct ViewPage {
            #[serde(default)]
            cid: i64,
        }

        let identity = video_identity_params(aid, bvid)?;
        let data: ViewData = self.http.get_web(URL_VIEW, &identity)?;
        if data.cid > 0 {
            return Ok(data.cid);
        }
        if let Some(p) = data.pages.first() {
            if p.cid > 0 {
                return Ok(p.cid);
            }
        }
        Err(CoreError::Internal(format!(
            "view returned no cid for aid={aid} bvid={bvid}"
        )))
    }

    pub fn video_playurl(&self, aid: i64, cid: i64, qn: i64) -> CoreResult<PlayUrl> {
        self.video_playurl_with_audio(aid, cid, qn, 0)
    }

    pub fn video_playurl_with_audio(
        &self,
        aid: i64,
        cid: i64,
        qn: i64,
        audio_qn: i64,
    ) -> CoreResult<PlayUrl> {
        self.video_playurl_with_audio_options(aid, cid, qn, audio_qn, "auto")
    }

    pub fn video_playurl_with_audio_options(
        &self,
        aid: i64,
        cid: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
    ) -> CoreResult<PlayUrl> {
        self.video_playurl_with_audio_playback_options(
            aid,
            cid,
            qn,
            audio_qn,
            cdn_selection,
            "auto",
        )
    }

    pub fn video_playurl_with_audio_playback_options(
        &self,
        aid: i64,
        cid: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
        codec_preference: &str,
    ) -> CoreResult<PlayUrl> {
        self.video_playurl_with_audio_playback_options_bvid(
            aid,
            "",
            cid,
            qn,
            audio_qn,
            cdn_selection,
            codec_preference,
        )
    }

    pub fn video_playurl_with_audio_playback_options_bvid(
        &self,
        aid: i64,
        bvid: &str,
        cid: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
        codec_preference: &str,
    ) -> CoreResult<PlayUrl> {
        match self.video_playurl_web_with_audio(
            aid,
            bvid,
            cid,
            qn,
            audio_qn,
            cdn_selection,
            codec_preference,
        ) {
            Ok(play) => Ok(play),
            Err(web_err) => {
                let web_msg = format!("wbi/playurl failed → fell back to tv_durl: {web_err}");
                eprintln!("[ibili_core] {web_msg}");
                match self.tv_stream(TvTarget::Video(aid), cid, qn, cdn_selection) {
                    Ok(mut play) => {
                        // Embed the web-path failure into the response so
                        // iOS log viewer can show the real cause without
                        // requiring an Xcode console attachment.
                        play.debug_message = Some(web_msg);
                        Ok(play)
                    }
                    Err(tv_err) => Err(CoreError::Internal(format!(
                        "web playurl failed: {web_err}; tv playurl failed: {tv_err}"
                    ))),
                }
            }
        }
    }

    pub fn video_offline_playurl(
        &self,
        aid: i64,
        cid: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
    ) -> CoreResult<OfflinePlayUrl> {
        let play = self.video_playurl_with_audio_options(aid, cid, qn, audio_qn, cdn_selection)?;
        Ok(build_offline_playurl(play))
    }

    pub fn video_offline_playurl_with_bvid(
        &self,
        aid: i64,
        bvid: &str,
        cid: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
    ) -> CoreResult<OfflinePlayUrl> {
        let play = self.video_playurl_with_audio_playback_options_bvid(
            aid,
            bvid,
            cid,
            qn,
            audio_qn,
            cdn_selection,
            "auto",
        )?;
        Ok(build_offline_playurl(play))
    }

    pub fn pgc_playurl_with_audio_options(
        &self,
        aid: i64,
        cid: i64,
        ep_id: i64,
        season_id: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
    ) -> CoreResult<PlayUrl> {
        self.pgc_playurl_with_audio_playback_options(
            aid,
            cid,
            ep_id,
            season_id,
            qn,
            audio_qn,
            cdn_selection,
            "auto",
        )
    }

    pub fn pgc_playurl_with_audio_playback_options(
        &self,
        aid: i64,
        cid: i64,
        ep_id: i64,
        season_id: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
        codec_preference: &str,
    ) -> CoreResult<PlayUrl> {
        self.pgc_playurl_web_with_audio(
            aid,
            cid,
            ep_id,
            season_id,
            qn,
            audio_qn,
            cdn_selection,
            codec_preference,
        )
    }

    pub fn pgc_offline_playurl(
        &self,
        aid: i64,
        cid: i64,
        ep_id: i64,
        season_id: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
    ) -> CoreResult<OfflinePlayUrl> {
        let play = self.pgc_playurl_with_audio_options(
            aid,
            cid,
            ep_id,
            season_id,
            qn,
            audio_qn,
            cdn_selection,
        )?;
        Ok(build_offline_playurl(play))
    }

    pub fn video_playurl_tv_compat(&self, aid: i64, cid: i64, qn: i64) -> CoreResult<PlayUrl> {
        self.tv_stream(TvTarget::Video(aid), cid, qn, "auto")
    }

    pub fn pgc_season(&self, season_id: i64, ep_id: i64) -> CoreResult<PgcSeason> {
        if season_id <= 0 && ep_id <= 0 {
            return Err(CoreError::InvalidArgument(
                "season_id or ep_id required".into(),
            ));
        }
        let mut params: Vec<(String, String)> = Vec::new();
        if season_id > 0 {
            params.push(("season_id".into(), season_id.to_string()));
        }
        if ep_id > 0 {
            params.push(("ep_id".into(), ep_id.to_string()));
        }
        let body = self
            .http
            .client
            .get(URL_PGC_INFO)
            .headers(crate::http::default_web_header_map(&self.http))
            .query(&params)
            .send()
            .map_err(|e| CoreError::Network(e.to_string()))?
            .text()
            .map_err(|e| CoreError::Network(e.to_string()))?;
        let env: PgcSeasonEnvelope = serde_json::from_str(&body).map_err(|e| {
            CoreError::Decode(format!(
                "{}: {}",
                e,
                body.chars().take(500).collect::<String>()
            ))
        })?;
        if env.code != 0 {
            return Err(CoreError::Api {
                code: env.code,
                msg: env.message,
            });
        }
        let wire = env
            .result
            .ok_or_else(|| CoreError::Decode("missing pgc result".into()))?;
        Ok(wire.into_pgc_season())
    }

    fn video_playurl_web_with_audio(
        &self,
        aid: i64,
        bvid: &str,
        cid: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
        codec_preference: &str,
    ) -> CoreResult<PlayUrl> {
        let has_access_token = self.session.read().access_key().is_some();
        let activation = self.http.ensure_web_identity_activated();
        let identity = self.http.web_session_identity_snapshot(has_access_token);
        let qn = if qn <= 0 { 80 } else { qn };
        let wbi_key = self.http.wbi_key()?;
        let mut params = vec![
            ("cid".into(), cid.to_string()),
            ("qn".into(), qn.to_string()),
            ("fnval".into(), "4048".into()),
            ("fourk".into(), "1".into()),
            ("fnver".into(), "0".into()),
            // Ask for Bilibili's loudness analysis. Playback remains the
            // original stream; iOS decides locally whether to apply it.
            ("voice_balance".into(), "1".into()),
            ("gaia_source".into(), "pre-load".into()),
            ("isGaiaAvoided".into(), "true".into()),
            ("web_location".into(), "1315873".into()),
        ];
        let lookup = if !bvid.is_empty() {
            params.push(("bvid".into(), bvid.to_string()));
            "bvid"
        } else {
            params.push(("avid".into(), aid.to_string()));
            "avid"
        };
        append_playurl_dm_params(&mut params);
        let (response, info) = std::thread::scope(|scope| {
            let info = scope.spawn(|| self.fetch_player_info(aid, bvid, cid, 0, 0, &wbi_key));
            let response = self.http.get_signed_web(URL_PLAYURL_WEB, params, &wbi_key);
            (response, info.join().ok().and_then(Result::ok))
        });
        let mut play = build_playurl_from_web_response(
            response?,
            qn,
            audio_qn,
            cdn_selection,
            codec_preference,
        )?;
        if let Some(info) = info {
            merge_player_info(&mut play, info);
        }
        append_playurl_debug_message(&mut play, &activation, &identity, lookup);
        Ok(play)
    }

    fn pgc_playurl_web_with_audio(
        &self,
        aid: i64,
        cid: i64,
        ep_id: i64,
        season_id: i64,
        qn: i64,
        audio_qn: i64,
        cdn_selection: &str,
        codec_preference: &str,
    ) -> CoreResult<PlayUrl> {
        let has_access_token = self.session.read().access_key().is_some();
        let activation = self.http.ensure_web_identity_activated();
        let identity = self.http.web_session_identity_snapshot(has_access_token);
        let qn = if qn <= 0 { 80 } else { qn };
        let wbi_key = self.http.wbi_key()?;
        let mut params = vec![
            ("cid".into(), cid.to_string()),
            ("qn".into(), qn.to_string()),
            ("fnval".into(), "4048".into()),
            ("fourk".into(), "1".into()),
            ("fnver".into(), "0".into()),
            ("voice_balance".into(), "1".into()),
            ("gaia_source".into(), "pre-load".into()),
            ("isGaiaAvoided".into(), "true".into()),
            ("web_location".into(), "1315873".into()),
        ];
        append_playurl_dm_params(&mut params);
        if aid > 0 {
            params.push(("avid".into(), aid.to_string()));
        }
        if ep_id > 0 {
            params.push(("ep_id".into(), ep_id.to_string()));
        }
        if season_id > 0 {
            params.push(("season_id".into(), season_id.to_string()));
        }
        let mut ogv_params = params.clone();
        ogv_params.extend(
            [
                ("biz_type", "ogv"),
                ("scene", "normal"),
                ("from_client", "BROWSER"),
                ("drm_tech_type", "0"),
                ("app_id", "100"),
            ]
            .map(|(k, v)| (k.into(), v.into())),
        );
        let (response, player_info) = std::thread::scope(|scope| {
            let info =
                scope.spawn(|| self.fetch_player_info(aid, "", cid, season_id, ep_id, &wbi_key));
            let response =
                self.http
                    .get_signed_web::<OgvPlayView>(URL_PLAYVIEW_OGV, ogv_params, &wbi_key);
            (response, info.join().ok().and_then(Result::ok))
        });
        let stream = match response {
            Ok(data) => data.into_stream()?,
            // Keep older deployments working when the new endpoint cannot be read.
            Err(CoreError::Network(_) | CoreError::Decode(_)) => None,
            Err(error) => return Err(error),
        };
        let (info, resume_ms) = match stream {
            Some(stream) => stream,
            None => match self.legacy_pgc_stream(params, &wbi_key) {
                Ok(stream) => stream,
                Err(error) if ep_id > 0 && !matches!(error, CoreError::Api { .. }) => {
                    return self.tv_stream(TvTarget::Episode(ep_id), cid, qn, cdn_selection);
                }
                Err(error) => return Err(error),
            },
        };
        let mut play =
            build_playurl_from_web_response(info, qn, audio_qn, cdn_selection, codec_preference)?;
        if let Some(info) = player_info {
            merge_player_info(&mut play, info);
        }
        append_playurl_debug_message(&mut play, &activation, &identity, "pgc");
        play.last_play_time_ms = resume_ms;
        play.stream_type = format!("pgc_{}", play.stream_type);
        Ok(play)
    }

    fn legacy_pgc_stream(
        &self,
        mut params: Vec<(String, String)>,
        wbi_key: &crate::signer::WbiKey,
    ) -> CoreResult<(PlayUrlRoot, i64)> {
        WbiSigner::sign(&mut params, wbi_key);
        let body = self
            .http
            .client
            .get(URL_PLAYURL_PGC)
            .headers(crate::http::default_web_header_map(&self.http))
            .query(&params)
            .send()
            .map_err(|e| CoreError::Network(e.to_string()))?
            .text()
            .map_err(|e| CoreError::Network(e.to_string()))?;
        let env: PgcPlayUrlEnvelope = serde_json::from_str(&body)?;
        if env.code != 0 {
            self.http.reject_wbi_key(env.code, wbi_key);
            return Err(CoreError::Api {
                code: env.code,
                msg: env.message,
            });
        }
        let result = env
            .result
            .ok_or_else(|| CoreError::Decode("missing pgc playurl result".into()))?;
        let resume_ms = result
            .play_view_business_info
            .and_then(|info| info.user_status)
            .map(|status| {
                status
                    .watch_progress
                    .map_or(status.current_watch_progress, |p| p.milliseconds())
            })
            .unwrap_or(0);
        Ok((result.video_info, resume_ms))
    }

    /// Mirrors `VideoHttp.tvPlayUrl` from upstream PiliPlus.
    fn tv_stream(
        &self,
        target: TvTarget,
        cid: i64,
        qn: i64,
        cdn_selection: &str,
    ) -> CoreResult<PlayUrl> {
        let access_key = self
            .session
            .read()
            .access_key()
            .ok_or(CoreError::AuthRequired)?;
        let qn = if qn <= 0 { 80 } else { qn };
        let (object_id, playurl_type, source) = match target {
            TvTarget::Video(aid) => (aid, "1", StreamSource::VideoTV),
            TvTarget::Episode(ep_id) => (ep_id, "2", StreamSource::EpisodeTV),
        };
        let params = vec![
            ("access_key".into(), access_key.clone()),
            ("actionKey".into(), "appkey".into()),
            ("cid".into(), cid.to_string()),
            ("fourk".into(), "1".into()),
            ("is_proj".into(), "1".into()),
            ("mobile_access_key".into(), access_key),
            ("mobi_app".into(), "android".into()),
            ("object_id".into(), object_id.to_string()),
            ("platform".into(), "android".into()),
            ("playurl_type".into(), playurl_type.into()),
            ("protocol".into(), "0".into()),
            ("qn".into(), qn.to_string()),
        ];
        let r: PlayUrlRoot = self.http.get_signed_app(URL_PLAYURL_TV, params)?;
        streams::build_stream(r, source, qn, 0, cdn_selection, "auto")
    }

    fn fetch_player_info(
        &self,
        aid: i64,
        bvid: &str,
        cid: i64,
        season_id: i64,
        ep_id: i64,
        wbi_key: &WbiKey,
    ) -> CoreResult<PlayerInfoWire> {
        let mut params = vec![("cid".into(), cid.to_string())];
        if !bvid.trim().is_empty() {
            params.push(("bvid".into(), bvid.to_string()));
        } else if aid > 0 {
            params.push(("aid".into(), aid.to_string()));
        }
        if season_id > 0 {
            params.push(("season_id".into(), season_id.to_string()));
        }
        if ep_id > 0 {
            params.push(("ep_id".into(), ep_id.to_string()));
        }
        self.http.get_signed_web(URL_PLAYER_INFO, params, wbi_key)
    }
}

fn build_offline_playurl(play: PlayUrl) -> OfflinePlayUrl {
    let is_dash = play.audio_url.is_some();
    let candidates = if is_dash {
        vec!["bilibili_dash".to_string()]
    } else {
        vec!["source".to_string()]
    };
    let lossless_note = if is_dash {
        "保存 B 站原始 DASH 结构，不转码、不降级".to_string()
    } else {
        "单流可直接保存为原始文件，不转码、不降级".to_string()
    };
    OfflinePlayUrl {
        play,
        lossless_container_candidates: candidates,
        can_lossless_remux: true,
        lossless_note,
    }
}

fn append_playurl_debug_message(
    play: &mut PlayUrl,
    activation: &crate::http::WebIdentityActivationSnapshot,
    identity: &crate::http::WebSessionIdentitySnapshot,
    lookup: &str,
) {
    let has_premium_audio = play
        .accept_audio_quality
        .iter()
        .any(|id| matches!(*id, 100010 | 100009 | 100008 | 30251 | 30250 | 30255));
    let max_video_qn = play
        .accept_quality
        .iter()
        .copied()
        .max()
        .unwrap_or(play.quality);
    let server_video_degraded = max_video_qn > play.quality && play.quality > 0;
    let should_attach = activation.attempted_now
        || !activation.succeeded
        || !has_premium_audio
        || server_video_degraded;
    if !should_attach {
        return;
    }
    let mut parts = Vec::new();
    parts.push(format!("lookup={}", lookup));
    parts.push(format!(
        "buvidActive attempted={} attemptedNow={} succeeded={}",
        activation.attempted, activation.attempted_now, activation.succeeded
    ));
    if let Some(error) = &activation.error {
        parts.push(format!("buvidActiveError={}", error));
    }
    let suffix_len = activation.buvid3.len().min(8);
    let suffix = &activation.buvid3[activation.buvid3.len().saturating_sub(suffix_len)..];
    parts.push(format!("buvid3Suffix={}", suffix));
    parts.push(format!(
        "webIdentity sessdata={} dedeUserID={} biliJct={} accessToken={} cookieCount={} mid={}",
        identity.has_sessdata,
        identity.has_dede_user_id,
        identity.has_bili_jct,
        identity.has_access_token,
        identity.cookie_count,
        identity
            .mid
            .map(|value| value.to_string())
            .unwrap_or_else(|| "none".into())
    ));
    parts.push(format!(
        "serverVideo picked={} maxAccept={} accept={}",
        play.quality,
        max_video_qn,
        if play.accept_quality.is_empty() {
            "none".to_string()
        } else {
            play.accept_quality
                .iter()
                .map(|id| id.to_string())
                .collect::<Vec<_>>()
                .join(",")
        }
    ));
    parts.push(format!(
        "serverAudio={}",
        if play.accept_audio_quality.is_empty() {
            "none".to_string()
        } else {
            play.accept_audio_quality
                .iter()
                .map(|id| id.to_string())
                .collect::<Vec<_>>()
                .join(",")
        }
    ));
    parts.push(format!("serverPremiumAudio={}", has_premium_audio));
    let extra = parts.join(" ");
    play.debug_message = Some(match play.debug_message.take() {
        Some(existing) if !existing.is_empty() => format!("{existing}; {extra}"),
        _ => extra,
    });
}

fn append_playurl_dm_params(params: &mut Vec<(String, String)>) {
    params.push(("dm_img_list".into(), "[]".into()));
    params.push(("dm_img_str".into(), dm_param_random_base64(16, 64)));
    params.push(("dm_cover_img_str".into(), dm_param_random_base64(32, 128)));
    params.push((
        "dm_img_inter".into(),
        r#"{"ds":[],"wh":[0,0,0],"of":[0,0,0]}"#.into(),
    ));
}

fn dm_param_random_base64(min_len: usize, max_len: usize) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let span = max_len.saturating_sub(min_len).saturating_add(1).max(1);
    let seed = dm_param_seed();
    let raw_len = min_len + (seed as usize % span);
    let mut state = seed;
    let mut bytes = Vec::with_capacity(raw_len);
    for _ in 0..raw_len {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        bytes.push(0x26 + ((state >> 32) % 0x59) as u8);
    }

    let output_len = ((bytes.len() + 2) / 3) * 4;
    let mut out = String::with_capacity(output_len);
    let mut index = 0;
    while index < bytes.len() {
        let b0 = bytes[index];
        let b1 = bytes.get(index + 1).copied().unwrap_or(0);
        let b2 = bytes.get(index + 2).copied().unwrap_or(0);
        out.push(TABLE[(b0 >> 2) as usize] as char);
        out.push(TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        out.push(TABLE[(((b1 & 0x0f) << 2) | (b2 >> 6)) as usize] as char);
        out.push(TABLE[(b2 & 0x3f) as usize] as char);
        index += 3;
    }
    let trim = out.len().min(2);
    out.truncate(out.len() - trim);
    out
}

fn dm_param_seed() -> u64 {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos() as u64)
        .unwrap_or(0);
    nanos
        ^ DM_PARAM_COUNTER
            .fetch_add(1, Ordering::Relaxed)
            .rotate_left(17)
}

#[cfg(test)]
mod tests {
    use super::{
        build_playurl_from_web_response, video_identity_params, DashAudio, DashVideo, PlayUrlRoot,
    };

    #[test]
    fn ogv_uses_nested_progress_and_distinguishes_drm_from_playback_denial() {
        fn decode(raw: &str) -> super::OgvPlayView {
            serde_json::from_str(raw).unwrap()
        }
        for (progress, expected) in [
            (r#"{"current_watch_progress":0,"current_progress":99}"#, 0),
            (r#"{"current_progress":9300}"#, 9300),
        ] {
            let body = format!(r#"{{"video_info":{{"quality":64}},"watch_progress":{progress}}}"#);
            let (info, ms) = decode(&body).into_stream().unwrap().unwrap();
            assert_eq!((info.quality, ms), (64, expected));
        }
        assert!(decode(r#"{"arc":{"is_drm":true}}"#)
            .into_stream()
            .unwrap()
            .is_none());
        assert!(matches!(
            decode(r#"{"not_playable_reason":{"code":6002105,"message":"restricted"}}"#)
                .into_stream(),
            Err(crate::CoreError::Api { code: 6002105, .. })
        ));
    }

    #[test]
    fn dash_video_accepts_snake_and_camel_fields_together() {
        let video: DashVideo = serde_json::from_str(
            r#"{
            "id": 112,
            "baseUrl": "https://example.com/camel.mp4",
            "base_url": "https://example.com/snake.mp4",
            "backupUrl": ["https://example.com/camel-backup.mp4"],
            "backup_url": ["https://example.com/snake-backup.mp4"],
            "codecs": "avc1.640032",
            "bandWidth": 1000,
            "bandwidth": 2000
        }"#,
        )
        .expect("dash video should deserialize");

        assert_eq!(video.id, 112);
        assert_eq!(video.base_url, "https://example.com/snake.mp4");
        assert_eq!(
            video.backup_url,
            vec!["https://example.com/snake-backup.mp4"]
        );
        assert_eq!(video.bandwidth, 2000);
    }

    #[test]
    fn dash_audio_accepts_camel_only_fields() {
        let audio: DashAudio = serde_json::from_str(
            r#"{
            "id": 30280,
            "baseUrl": "https://example.com/audio.m4s",
            "backupUrl": ["https://example.com/audio-backup.m4s"],
            "codecs": "mp4a.40.2",
            "bandWidth": 192000
        }"#,
        )
        .expect("dash audio should deserialize");

        assert_eq!(audio.id, 30280);
        assert_eq!(audio.base_url, "https://example.com/audio.m4s");
        assert_eq!(
            audio.backup_url,
            vec!["https://example.com/audio-backup.m4s"]
        );
        assert_eq!(audio.bandwidth, 192000);
    }

    #[test]
    fn dash_carries_alternative_quality_and_both_index_formats() {
        let wire: PlayUrlRoot = serde_json::from_str(r#"{
            "quality":120, "format":"dash", "timelength":30000,
            "dash":{"video":[
                {"id":120,"baseUrl":"https://a.test/120","SegmentBase":{"indexRange":"800-1400"}},
                {"id":80,"base_url":"https://a.test/80","segment_base":{"index_range":"700-999"}}
            ],"audio":[{"id":30280,"baseUrl":"https://a.test/a","SegmentBase":{"indexRange":"123-456"}}]}
        }"#).unwrap();
        let play = build_playurl_from_web_response(wire, 120, 0, "auto", "auto").unwrap();
        assert_eq!(play.video_head, Some(1401));
        assert_eq!(play.audio_head, Some(457));
        assert_eq!(play.variants.len(), 1);
        assert_eq!(play.variants[0].quality, 80);
        assert_eq!(play.variants[0].head, Some(1000));
    }

    #[test]
    fn playurl_preserves_loudness_analysis() {
        let wire: PlayUrlRoot = serde_json::from_str(
            r#"{
                "quality": 80,
                "format": "mp4",
                "timelength": 120000,
                "durl": [{ "url": "https://example.com/video.mp4" }],
                "volume": {
                    "measured_i": -23.4,
                    "measured_lra": 7.2,
                    "measured_tp": -3.1,
                    "measured_threshold": -34.0,
                    "target_offset": 0.2,
                    "target_i": -16.0,
                    "target_tp": -1.5
                }
            }"#,
        )
        .expect("playurl should deserialize");

        let play = build_playurl_from_web_response(wire, 80, 0, "auto", "auto")
            .expect("playurl should remain playable");
        let volume = play.volume.expect("volume analysis should be preserved");
        assert_eq!(volume.measured_i, Some(-23.4));
        assert_eq!(volume.measured_lra, Some(7.2));
        assert_eq!(volume.measured_tp, Some(-3.1));
        assert_eq!(volume.target_i, Some(-16.0));
        assert_eq!(volume.target_tp, Some(-1.5));
    }

    #[test]
    fn video_identity_prefers_bvid_and_falls_back_to_aid() {
        assert_eq!(
            video_identity_params(123, " BV1example ").unwrap(),
            vec![("bvid".to_string(), "BV1example".to_string())]
        );
        assert_eq!(
            video_identity_params(123, "").unwrap(),
            vec![("aid".to_string(), "123".to_string())]
        );
        assert!(video_identity_params(0, " ").is_err());
    }
}
