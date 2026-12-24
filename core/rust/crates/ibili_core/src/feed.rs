use crate::dto::{FeedDislikeReason, FeedItem, FeedPage};
use crate::error::{CoreError, CoreResult};
use crate::Core;
use serde::Deserialize;
use std::collections::HashMap;

const URL_FEED_INDEX: &str = "https://app.bilibili.com/x/v2/feed/index";
const URL_FEED_RCMD_WEB: &str = "https://api.bilibili.com/x/web-interface/wbi/index/top/feed/rcmd";
const URL_FEED_POPULAR: &str = "https://api.bilibili.com/x/web-interface/popular";
const URL_RELATIONS: &str = "https://api.bilibili.com/x/relation/relations";
/// `Constants.statisticsApp` from upstream PiliPlus.
const STATISTICS: &str = r#"{"appId":1,"platform":3,"version":"8.43.0","abtest":""}"#;

#[derive(Deserialize)]
struct FeedRoot {
    #[serde(default)]
    items: Vec<FeedRawItem>,
}

#[derive(Deserialize)]
struct FeedRawItem {
    #[serde(default)]
    card_goto: String,
    #[serde(default)]
    goto: String,
    #[serde(default)]
    uri: String,
    #[serde(default)]
    param: String,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    cover: String,
    #[serde(default)]
    cover_left_text_1: String,
    #[serde(default)]
    cover_left_text_2: String,
    #[serde(default)]
    args: FeedArgs,
    #[serde(default)]
    mask: Option<MaskWrap>,
    #[serde(default)]
    player_args: Option<PlayerArgs>,
    #[serde(default)]
    ad_info: Option<serde_json::Value>,
    #[serde(default, deserialize_with = "lenient_i64")]
    can_play: Option<i64>,
    #[serde(default, deserialize_with = "lenient_string")]
    rcmd_reason: Option<String>,
    #[serde(default)]
    three_point: Option<LegacyThreePoint>,
    #[serde(default)]
    three_point_v2: Option<Vec<ThreePointRaw>>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum LegacyThreePoint {
    Sections(Vec<ThreePointRaw>),
    Menu {
        #[serde(default)]
        dislike_reasons: Vec<FeedReasonRaw>,
        #[serde(default)]
        feedbacks: Vec<FeedReasonRaw>,
    },
}

impl LegacyThreePoint {
    fn into_sections(self) -> Vec<ThreePointRaw> {
        match self {
            Self::Sections(sections) => sections,
            Self::Menu {
                dislike_reasons,
                feedbacks,
            } => vec![
                ThreePointRaw {
                    kind: "dislike".into(),
                    reasons: dislike_reasons,
                },
                ThreePointRaw {
                    kind: "feedback".into(),
                    reasons: feedbacks,
                },
            ],
        }
    }
}

#[derive(Deserialize, Default)]
struct ThreePointRaw {
    #[serde(default, rename = "type")]
    kind: String,
    #[serde(default)]
    reasons: Vec<FeedReasonRaw>,
}

#[derive(Deserialize, Default)]
struct FeedReasonRaw {
    #[serde(default, deserialize_with = "lenient_i64_value")]
    id: i64,
    #[serde(default, deserialize_with = "lenient_string")]
    name: Option<String>,
    #[serde(default, deserialize_with = "lenient_string")]
    toast: Option<String>,
}

#[derive(Deserialize, Default)]
struct FeedArgs {
    #[serde(default, deserialize_with = "lenient_i64")]
    up_id: Option<i64>,
    #[serde(default)]
    up_name: String,
    /// Unix seconds. Some recommendation card variants include this;
    /// when absent we fall back to 0 and the iOS layer just hides the
    /// "投稿时间" line.
    #[serde(default)]
    pubdate: i64,
}

#[derive(Deserialize, Default)]
struct MaskWrap {
    #[serde(default)]
    avatar: Option<Avatar>,
}
#[derive(Deserialize, Default)]
struct Avatar {
    #[serde(default)]
    text: String,
}

#[derive(Deserialize, Default)]
struct PlayerArgs {
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    cid: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    ep_id: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    epid: i64,
    #[serde(default, deserialize_with = "lenient_i64_value")]
    season_id: i64,
    #[serde(default)]
    duration: i64,
}

#[derive(Deserialize)]
struct WebFeedRoot {
    #[serde(default)]
    item: Vec<WebFeedRawItem>,
}

#[derive(Deserialize)]
struct WebFeedRawItem {
    #[serde(default)]
    id: i64,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    cid: i64,
    #[serde(default)]
    goto: String,
    #[serde(default)]
    pic: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    duration: i64,
    #[serde(default)]
    pubdate: i64,
    #[serde(default)]
    owner: Option<WebFeedOwner>,
    #[serde(default)]
    stat: Option<WebFeedStat>,
    #[serde(default, deserialize_with = "lenient_bool")]
    is_followed: Option<bool>,
}

#[derive(Deserialize, Default)]
struct WebFeedOwner {
    #[serde(default, deserialize_with = "lenient_i64")]
    mid: Option<i64>,
    #[serde(default)]
    name: String,
}

#[derive(Deserialize, Default)]
struct WebFeedStat {
    #[serde(default)]
    view: i64,
    #[serde(default)]
    danmaku: i64,
}

#[derive(Deserialize)]
struct PopularRoot {
    #[serde(default)]
    list: Vec<PopularRawItem>,
}

#[derive(Deserialize)]
struct PopularRawItem {
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    cid: i64,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    pic: String,
    #[serde(default)]
    duration: i64,
    #[serde(default)]
    pubdate: i64,
    #[serde(default)]
    owner: PopularOwner,
    #[serde(default)]
    stat: PopularStat,
}

#[derive(Deserialize, Default)]
struct PopularOwner {
    #[serde(default, deserialize_with = "lenient_i64")]
    mid: Option<i64>,
    #[serde(default)]
    name: String,
}

#[derive(Deserialize, Default)]
struct PopularStat {
    #[serde(default)]
    view: i64,
    #[serde(default)]
    danmaku: i64,
}

#[derive(Deserialize)]
struct RelationItem {
    #[serde(default, deserialize_with = "lenient_i64")]
    mid: Option<i64>,
    #[serde(default, deserialize_with = "lenient_i64")]
    attribute: Option<i64>,
}

fn parse_stat_text(raw: &str) -> i64 {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "-" {
        return 0;
    }

    let mut numeric = String::new();
    let mut unit = None;
    for ch in trimmed.chars() {
        if ch.is_ascii_digit() || ch == '.' {
            numeric.push(ch);
            continue;
        }
        if matches!(ch, '千' | '万' | '亿') {
            unit = Some(ch);
        }
        if !numeric.is_empty() {
            break;
        }
    }

    let Ok(base) = numeric.parse::<f64>() else {
        return 0;
    };
    let multiplier = match unit {
        Some('千') => 1_000.0,
        Some('万') => 10_000.0,
        Some('亿') => 100_000_000.0,
        _ => 1.0,
    };
    (base * multiplier) as i64
}

/// Bilibili sometimes returns covers as `//i0.hdslb.com/...` (scheme-relative)
/// or with `http://`; force HTTPS so the iOS image loader stays on ATS-safe URLs.
fn ensure_https(raw: String) -> String {
    if raw.starts_with("//") {
        format!("https:{}", raw)
    } else if let Some(rest) = raw.strip_prefix("http://") {
        format!("https://{}", rest)
    } else {
        raw
    }
}

impl Core {
    pub fn feed_home(&self, fresh_idx: i64, ps: i64) -> CoreResult<FeedPage> {
        self.feed_home_with_source(fresh_idx, ps, "auto")
    }

    pub fn feed_home_with_source(
        &self,
        fresh_idx: i64,
        ps: i64,
        source: &str,
    ) -> CoreResult<FeedPage> {
        self.feed_home_for_action(fresh_idx, ps, source, false)
    }

    pub fn feed_home_for_action(
        &self,
        fresh_idx: i64,
        ps: i64,
        source: &str,
        refresh: bool,
    ) -> CoreResult<FeedPage> {
        match source {
            "auto" if self.session.read().access_key().is_some() => {
                match self.feed_home_app(fresh_idx) {
                    Err(CoreError::Api { code: -101, .. })
                        if self.session.read().has_web_session() =>
                    {
                        self.feed_home_web(fresh_idx, 30, true, refresh)
                    }
                    result => result,
                }
            }
            "app" => self.feed_home_app(fresh_idx),
            "auto" | "desktop" => self.feed_home_web(fresh_idx, 30, true, refresh),
            _ => self.feed_home_web(fresh_idx, ps, false, refresh),
        }
    }

    fn feed_home_web(
        &self,
        fresh_idx: i64,
        ps: i64,
        desktop: bool,
        refresh: bool,
    ) -> CoreResult<FeedPage> {
        let key = self.http.wbi_key()?;
        let params = web_params(fresh_idx, ps, desktop, refresh);
        let raw: WebFeedRoot = self.http.get_signed_web(URL_FEED_RCMD_WEB, params, &key)?;
        let items: Vec<FeedItem> = raw
            .item
            .into_iter()
            .filter(|i| i.goto == "av")
            .filter(|i| i.id != 0)
            .map(|i| {
                let owner = i.owner.unwrap_or_default();
                let stat = i.stat.unwrap_or_default();
                FeedItem {
                    aid: i.id,
                    bvid: i.bvid,
                    cid: i.cid,
                    ep_id: 0,
                    season_id: 0,
                    is_pgc: false,
                    owner_mid: owner.mid.unwrap_or(0),
                    title: i.title,
                    cover: ensure_https(i.pic),
                    author: owner.name,
                    duration_sec: i.duration,
                    play: stat.view,
                    danmaku: stat.danmaku,
                    pubdate: i.pubdate,
                    is_followed: i.is_followed.unwrap_or(false),
                    feed_goto: i.goto,
                    feed_id: i.id,
                    dislike_reasons: Vec::new(),
                    feedback_reasons: Vec::new(),
                }
            })
            .collect();
        Ok(FeedPage {
            items,
            source: if desktop { "desktop" } else { "web" }.into(),
        })
    }

    /// Mirrors `VideoHttp.rcmdVideoListApp` from upstream PiliPlus
    /// (`/x/v2/feed/index`).
    fn feed_home_app(&self, fresh_idx: i64) -> CoreResult<FeedPage> {
        let params = app_params(fresh_idx, self.session.read().access_key());
        let raw: FeedRoot = self.http.get_signed_android_app(URL_FEED_INDEX, params)?;
        let mut items: Vec<FeedItem> = raw
            .items
            .into_iter()
            // Match PiliPlus filtering: drop ads + non-video cards.
            .filter(|i| i.ad_info.is_none())
            .filter(|i| !matches!(i.card_goto.as_str(), "ad_av" | "ad_web_s" | "ad" | "banner"))
            .filter(|i| i.can_play == Some(1))
            .filter(|i| {
                matches!(i.card_goto.as_str(), "av" | "bangumi")
                    || matches!(i.goto.as_str(), "av" | "bangumi")
            })
            .filter_map(|i| {
                let pa = i.player_args.as_ref()?;
                if pa.aid == 0 {
                    return None;
                }
                let is_pgc = i.card_goto == "bangumi" || i.goto == "bangumi";
                let ep_id = if pa.ep_id > 0 { pa.ep_id } else { pa.epid };
                let season_id = if pa.season_id > 0 {
                    pa.season_id
                } else if is_pgc {
                    extract_pgc_id(&i.uri, "ss")
                        .or_else(|| extract_pgc_id(&i.param, "ss"))
                        .unwrap_or(0)
                } else {
                    0
                };
                let menu = i
                    .three_point_v2
                    .or_else(|| i.three_point.map(LegacyThreePoint::into_sections));
                let (dislike_reasons, feedback_reasons) = split_three_point(menu.as_deref());
                let feed_id = feed_param_id(&i.param, pa.aid);
                Some(FeedItem {
                    aid: pa.aid,
                    bvid: if i.bvid.is_empty() {
                        bvid_from_aid(pa.aid)
                    } else {
                        i.bvid
                    },
                    cid: pa.cid,
                    ep_id,
                    season_id,
                    is_pgc,
                    owner_mid: i.args.up_id.unwrap_or(0),
                    title: i.title,
                    cover: ensure_https(i.cover),
                    author: i
                        .mask
                        .as_ref()
                        .and_then(|m| m.avatar.as_ref())
                        .map(|a| a.text.clone())
                        .unwrap_or_else(|| i.args.up_name.clone()),
                    duration_sec: pa.duration,
                    play: parse_stat_text(&i.cover_left_text_1),
                    danmaku: parse_stat_text(&i.cover_left_text_2),
                    pubdate: i.args.pubdate,
                    is_followed: rcmd_reason_marks_followed(i.rcmd_reason.as_deref()),
                    feed_goto: if i.card_goto.is_empty() {
                        i.goto
                    } else {
                        i.card_goto
                    },
                    feed_id,
                    dislike_reasons,
                    feedback_reasons,
                })
            })
            .collect();
        self.enrich_feed_follow_state(&mut items)?;
        Ok(FeedPage {
            items,
            source: "app".into(),
        })
    }

    /// Mirrors PiliPlus `VideoHttp.hotVideoList`
    /// (`lib/http/video.dart`) against `/x/web-interface/popular`.
    pub fn feed_popular(&self, pn: i64, ps: i64) -> CoreResult<FeedPage> {
        let params = vec![
            ("pn".into(), pn.max(1).to_string()),
            ("ps".into(), ps.max(1).to_string()),
        ];
        let raw: PopularRoot = self.http.get_web(URL_FEED_POPULAR, &params)?;
        let mut items: Vec<FeedItem> = raw
            .list
            .into_iter()
            .filter(|item| item.aid != 0)
            .map(|item| FeedItem {
                aid: item.aid,
                bvid: item.bvid,
                cid: item.cid,
                ep_id: 0,
                season_id: 0,
                is_pgc: false,
                owner_mid: item.owner.mid.unwrap_or(0),
                title: item.title,
                cover: item.pic,
                author: item.owner.name,
                duration_sec: item.duration,
                play: item.stat.view,
                danmaku: item.stat.danmaku,
                pubdate: item.pubdate,
                is_followed: false,
                feed_goto: "av".into(),
                feed_id: item.aid,
                dislike_reasons: Vec::new(),
                feedback_reasons: Vec::new(),
            })
            .collect();
        self.enrich_feed_follow_state(&mut items)?;
        Ok(FeedPage {
            items,
            source: "popular".into(),
        })
    }

    fn enrich_feed_follow_state(&self, items: &mut [FeedItem]) -> CoreResult<()> {
        let known: Vec<i64> = items
            .iter()
            .filter(|item| !item.is_followed)
            .map(|item| item.owner_mid)
            .filter(|mid| *mid > 0)
            .collect();
        let Ok(relation) = self.batch_relation_following(known) else {
            return Ok(());
        };
        if relation.is_empty() {
            return Ok(());
        }
        for item in items.iter_mut().filter(|item| !item.is_followed) {
            item.is_followed = relation.get(&item.owner_mid).copied().unwrap_or(false);
        }
        Ok(())
    }

    pub(crate) fn batch_relation_following(
        &self,
        mids: Vec<i64>,
    ) -> CoreResult<HashMap<i64, bool>> {
        if !self.session.read().has_web_session() {
            return Ok(HashMap::new());
        }
        let mut mids: Vec<i64> = mids.into_iter().filter(|mid| *mid > 0).collect();
        mids.sort_unstable();
        mids.dedup();
        if mids.is_empty() {
            return Ok(HashMap::new());
        }
        let mut out = HashMap::new();
        for chunk in mids.chunks(50) {
            let fids = chunk
                .iter()
                .map(|mid| mid.to_string())
                .collect::<Vec<_>>()
                .join(",");
            let raw: HashMap<String, RelationItem> =
                match self.http.get_web(URL_RELATIONS, &[("fids".into(), fids)]) {
                    Ok(raw) => raw,
                    Err(_) => continue,
                };
            for (key, item) in raw {
                let mid = item.mid.or_else(|| key.parse().ok()).unwrap_or(0);
                if mid <= 0 {
                    continue;
                }
                out.insert(
                    mid,
                    relation_attribute_is_following(item.attribute.unwrap_or(0)),
                );
            }
        }
        Ok(out)
    }
}

fn web_params(idx: i64, ps: i64, desktop: bool, refresh: bool) -> Vec<(String, String)> {
    let idx = idx.max(0);
    let mut params = vec![
        ("ps".into(), ps.max(1).to_string()),
        ("fresh_idx".into(), idx.to_string()),
    ];
    if desktop {
        let action = if refresh {
            "3"
        } else if idx == 0 {
            "0"
        } else {
            "4"
        };
        params.extend(
            [
                ("plat", "1"),
                ("feed_version", "V1"),
                ("fresh_type", action),
                ("x_num", "3"),
                ("y_num", "4"),
                ("pc_wx_install", "0"),
                ("pc_wx_gm_install", "0"),
            ]
            .map(|(k, v)| (k.into(), v.into())),
        );
    } else {
        params.extend(
            [
                ("version", "1"),
                ("feed_version", "V8"),
                ("homepage_ver", "1"),
                ("fresh_type", "4"),
            ]
            .map(|(k, v)| (k.into(), v.into())),
        );
        params.push(("brush".into(), idx.to_string()));
    }
    params
}

fn app_params(fresh_idx: i64, access_key: Option<String>) -> Vec<(String, String)> {
    let pull = if fresh_idx == 0 { "true" } else { "false" };
    let mut params = vec![
        ("build".into(), "8430300".into()),
        ("c_locale".into(), "zh_CN".into()),
        ("channel".into(), "master".into()),
        ("column".into(), "2".into()),
        ("device".into(), "phone".into()),
        ("device_name".into(), "android".into()),
        ("device_type".into(), "0".into()),
        ("disable_rcmd".into(), "0".into()),
        ("flush".into(), "8".into()),
        ("fnval".into(), "976".into()),
        ("fnver".into(), "0".into()),
        ("force_host".into(), "2".into()),
        ("fourk".into(), "1".into()),
        ("guidance".into(), "1".into()),
        ("https_url_req".into(), "1".into()),
        ("idx".into(), fresh_idx.to_string()),
        ("mobi_app".into(), "android_i".into()),
        ("network".into(), "wifi".into()),
        ("platform".into(), "android".into()),
        ("player_net".into(), "1".into()),
        ("pull".into(), pull.into()),
        ("qn".into(), "32".into()),
        ("recsys_mode".into(), "0".into()),
        ("s_locale".into(), "zh_CN".into()),
        ("splash_id".into(), "".into()),
        ("statistics".into(), STATISTICS.into()),
        ("voice_balance".into(), "0".into()),
    ];
    if let Some(key) = access_key {
        params.push(("access_key".into(), key));
    }
    params
}

// The mobile API often supplies only the AV number. Cards need the BV for
// navigation, sharing and community labels even before loading the video detail.
fn bvid_from_aid(aid: i64) -> String {
    const ALPHABET: &[u8; 58] = b"FcwAPNKTMug3GV5Lj7EJnHpWsx4tb8haYeviqBz6rkCy12mUSDQX9RdoZf";
    if !(1..(1 << 51)).contains(&aid) {
        return String::new();
    }
    let mut value = ((1 << 51) | aid) ^ 23442827791579;
    let mut bytes = *b"BV1000000000";
    for digit in bytes[3..].iter_mut().rev() {
        *digit = ALPHABET[(value % 58) as usize];
        value /= 58;
    }
    bytes.swap(3, 9);
    bytes.swap(4, 7);
    String::from_utf8(bytes.to_vec()).unwrap()
}

fn rcmd_reason_marks_followed(reason: Option<&str>) -> bool {
    matches!(reason.map(str::trim), Some("已关注" | "新关注"))
}

fn relation_attribute_is_following(attribute: i64) -> bool {
    attribute & 2 != 0
}

fn extract_pgc_id(raw: &str, prefix: &str) -> Option<i64> {
    let index = raw.find(prefix)?;
    let tail = &raw[index + prefix.len()..];
    let digits: String = tail.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn feed_param_id(raw: &str, fallback: i64) -> i64 {
    raw.trim()
        .parse::<i64>()
        .ok()
        .filter(|id| *id > 0)
        .unwrap_or(fallback)
}

fn split_three_point(
    raw: Option<&[ThreePointRaw]>,
) -> (Vec<FeedDislikeReason>, Vec<FeedDislikeReason>) {
    let mut dislikes = Vec::new();
    let mut feedbacks = Vec::new();
    for section in raw.unwrap_or_default() {
        let target = match section.kind.as_str() {
            "dislike" => &mut dislikes,
            "feedback" => &mut feedbacks,
            _ => continue,
        };
        target.extend(section.reasons.iter().filter_map(|reason| {
            let name = reason
                .name
                .as_deref()
                .unwrap_or_default()
                .trim()
                .to_string();
            if reason.id <= 0 || name.is_empty() {
                return None;
            }
            Some(FeedDislikeReason {
                id: reason.id,
                name,
                toast: reason.toast.clone().unwrap_or_default(),
            })
        }));
    }
    (dislikes, feedbacks)
}

fn lenient_string<'de, D>(de: D) -> Result<Option<String>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    use serde_json::Value;
    let v = Option::<Value>::deserialize(de)?;
    Ok(match v {
        Some(Value::String(s)) => Some(s),
        Some(Value::Number(n)) => Some(n.to_string()),
        Some(Value::Bool(b)) => Some(b.to_string()),
        _ => None,
    })
}

fn lenient_i64<'de, D>(de: D) -> Result<Option<i64>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    use serde_json::Value;
    let v = Option::<Value>::deserialize(de)?;
    Ok(match v {
        Some(Value::Number(n)) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
        Some(Value::String(s)) => s.parse().ok(),
        Some(Value::Bool(b)) => Some(if b { 1 } else { 0 }),
        _ => None,
    })
}

fn lenient_i64_value<'de, D>(de: D) -> Result<i64, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(lenient_i64(de)?.unwrap_or(0))
}

fn lenient_bool<'de, D>(de: D) -> Result<Option<bool>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(lenient_i64(de)?.map(|v| v != 0))
}

#[cfg(test)]
mod tests {
    use super::FeedRawItem;

    #[test]
    fn mobile_requests_use_phone_and_desktop_distinguishes_refresh_from_pagination() {
        use super::{app_params, web_params};
        use std::collections::HashMap;
        let first: HashMap<_, _> = app_params(0, Some("account-token".into()))
            .into_iter()
            .collect();
        assert_eq!(first["device"], "phone");
        assert_eq!(first["access_key"], "account-token");
        assert_eq!(first["pull"], "true");
        let next: HashMap<_, _> = app_params(1, None).into_iter().collect();
        assert_eq!(next["idx"], "1");
        assert_eq!(next["pull"], "false");
        assert!(!next.contains_key("access_key"));
        for (idx, refresh, action) in [(0, false, "0"), (0, true, "3"), (1, false, "4")] {
            let p: HashMap<_, _> = web_params(idx, 30, true, refresh).into_iter().collect();
            assert_eq!(p["fresh_type"], action);
            assert_eq!(p["feed_version"], "V1");
        }
        let web: HashMap<_, _> = web_params(0, 20, false, false).into_iter().collect();
        assert_eq!(web["feed_version"], "V8");
        assert_eq!(super::bvid_from_aid(170001), "BV17x411w7KC");
    }

    #[test]
    fn mobile_menu_accepts_both_wire_formats_alongside_the_current_actions() {
        let item = parse_item(
            r#"{"three_point":{"dislike_reasons":[{"id":1,"name":"不感兴趣"}],"feedbacks":[]},"three_point_v2":[{"type":"watch_later"}]}"#,
        );
        let legacy = item.three_point.unwrap().into_sections();
        let (reasons, _) = super::split_three_point(Some(&legacy));
        assert_eq!(reasons[0].id, 1);
        assert_eq!(item.three_point_v2.unwrap()[0].kind, "watch_later");
        assert!(parse_item(r#"{"three_point":[]}"#)
            .three_point
            .unwrap()
            .into_sections()
            .is_empty());
    }

    fn parse_item(json: &str) -> FeedRawItem {
        serde_json::from_str(json).expect("app feed item should deserialize")
    }

    #[test]
    fn app_feed_can_play_is_lenient_but_requires_one() {
        assert_eq!(parse_item(r#"{"can_play":1}"#).can_play, Some(1));
        assert_eq!(parse_item(r#"{"can_play":"1"}"#).can_play, Some(1));
        assert_ne!(parse_item(r#"{"can_play":0}"#).can_play, Some(1));
        assert_ne!(parse_item(r#"{}"#).can_play, Some(1));
    }
}
