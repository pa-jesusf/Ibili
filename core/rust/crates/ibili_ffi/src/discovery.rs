use super::{
    default_cdn_selection, default_dm_color, default_dm_fontsize, default_dm_mode,
    default_like_action, default_one_i64, default_ps, to_value, unknown_method, IbiliCore,
};
use ibili_core::CoreError;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct FeedArgs {
    #[serde(default)]
    refresh: bool,
    #[serde(default)]
    idx: i64,
    #[serde(default = "default_ps")]
    ps: i64,
    #[serde(default = "default_recommend_source")]
    source: String,
}

fn default_recommend_source() -> String {
    "auto".into()
}

#[derive(Deserialize)]
struct PopularArgs {
    #[serde(default = "default_one_i64")]
    pn: i64,
    #[serde(default = "default_ps")]
    ps: i64,
}

#[derive(Deserialize)]
struct LiveFeedArgs {
    #[serde(default = "default_one_i64")]
    page: i64,
}

#[derive(Deserialize)]
struct LiveRoomArgs {
    room_id: i64,
    #[serde(default)]
    qn: i64,
    #[serde(default = "default_cdn_selection")]
    cdn: String,
}

#[derive(Deserialize)]
struct SendLiveDanmakuArgs {
    room_id: i64,
    msg: String,
    #[serde(default = "default_dm_mode")]
    mode: i32,
    #[serde(default = "default_dm_color")]
    color: i32,
    #[serde(default = "default_dm_fontsize")]
    fontsize: i32,
}

#[derive(Deserialize)]
struct SearchVideoArgs {
    keyword: String,
    #[serde(default = "default_search_page")]
    page: i64,
    #[serde(default)]
    order: Option<String>,
    #[serde(default)]
    duration: Option<i64>,
    #[serde(default)]
    tids: Option<i64>,
}

fn default_search_page() -> i64 {
    1
}

#[derive(Deserialize)]
struct SearchLiveArgs {
    keyword: String,
    #[serde(default = "default_search_page")]
    page: i64,
}

#[derive(Deserialize)]
struct SearchPgcArgs {
    keyword: String,
    #[serde(default = "default_search_page")]
    page: i64,
    #[serde(default = "default_search_pgc_type")]
    search_type: String,
}

fn default_search_pgc_type() -> String {
    "media_bangumi".into()
}

#[derive(Deserialize)]
struct SearchUserArgs {
    keyword: String,
    #[serde(default = "default_search_page")]
    page: i64,
    #[serde(default)]
    order: Option<String>,
    #[serde(default)]
    order_sort: Option<i64>,
    #[serde(default)]
    user_type: Option<i64>,
}

#[derive(Deserialize)]
struct SearchArticleArgs {
    keyword: String,
    #[serde(default = "default_search_page")]
    page: i64,
    #[serde(default)]
    order: Option<String>,
    #[serde(default)]
    category_id: Option<i64>,
}

#[derive(Deserialize)]
struct ArticleReadArgs {
    cvid: i64,
}

#[derive(Deserialize)]
struct ArticleOpusArgs {
    id: String,
}

#[derive(Deserialize)]
struct DynamicFeedArgs {
    #[serde(default = "default_feed_type")]
    feed_type: String,
    #[serde(default = "default_one_i64")]
    page: i64,
    #[serde(default)]
    offset: String,
}

fn default_feed_type() -> String {
    "all".into()
}

#[derive(Deserialize)]
struct SpaceDynamicArgs {
    host_mid: i64,
    #[serde(default)]
    offset: String,
}

#[derive(Deserialize)]
struct DynamicLikeArgs {
    dynamic_id: String,
    #[serde(default = "default_like_action")]
    action: i32,
}

pub(super) fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    match method {
        "feed.home" => {
            let a: FeedArgs = serde_json::from_value(args).unwrap_or(FeedArgs {
                idx: 0,
                refresh: false,
                ps: 20,
                source: default_recommend_source(),
            });
            to_value(
                c.inner
                    .feed_home_for_action(a.idx, a.ps, &a.source, a.refresh)?,
            )
        }
        "feed.popular" => {
            let a: PopularArgs =
                serde_json::from_value(args).unwrap_or(PopularArgs { pn: 1, ps: 20 });
            to_value(c.inner.feed_popular(a.pn, a.ps)?)
        }
        "live.feed" => {
            let a: LiveFeedArgs = serde_json::from_value(args).unwrap_or(LiveFeedArgs { page: 1 });
            to_value(c.inner.live_feed(a.page)?)
        }
        "live.room_info" => {
            let a: LiveRoomArgs = serde_json::from_value(args)?;
            to_value(c.inner.live_room_info(a.room_id)?)
        }
        "live.playurl" => {
            let a: LiveRoomArgs = serde_json::from_value(args)?;
            to_value(
                c.inner
                    .live_playurl_with_cdn_selection(a.room_id, a.qn, &a.cdn)?,
            )
        }
        "live.danmaku_info" => {
            let a: LiveRoomArgs = serde_json::from_value(args)?;
            to_value(c.inner.live_danmaku_info(a.room_id)?)
        }
        "live.danmaku_history" => {
            let a: LiveRoomArgs = serde_json::from_value(args)?;
            to_value(c.inner.live_danmaku_history(a.room_id)?)
        }
        "live.send_danmaku" => {
            let a: SendLiveDanmakuArgs = serde_json::from_value(args)?;
            c.inner
                .send_live_danmaku(a.room_id, &a.msg, a.mode, a.color, a.fontsize)?;
            Ok(Value::Object(Default::default()))
        }
        "search.video" => {
            let a: SearchVideoArgs = serde_json::from_value(args)?;
            to_value(c.inner.search_video(
                &a.keyword,
                a.page,
                a.order.as_deref(),
                a.duration,
                a.tids,
            )?)
        }
        "search.live" => {
            let a: SearchLiveArgs = serde_json::from_value(args)?;
            to_value(c.inner.search_live(&a.keyword, a.page)?)
        }
        "search.pgc" => {
            let a: SearchPgcArgs = serde_json::from_value(args)?;
            to_value(c.inner.search_pgc(&a.keyword, a.page, &a.search_type)?)
        }
        "search.user" => {
            let a: SearchUserArgs = serde_json::from_value(args)?;
            to_value(c.inner.search_user_with_filters(
                &a.keyword,
                a.page,
                a.order.as_deref(),
                a.order_sort,
                a.user_type,
            )?)
        }
        "search.article" => {
            let a: SearchArticleArgs = serde_json::from_value(args)?;
            to_value(c.inner.search_article(
                &a.keyword,
                a.page,
                a.order.as_deref(),
                a.category_id,
            )?)
        }
        "article.read" => {
            let a: ArticleReadArgs = serde_json::from_value(args)?;
            to_value(c.inner.article_read_detail(a.cvid)?)
        }
        "article.opus" => {
            let a: ArticleOpusArgs = serde_json::from_value(args)?;
            to_value(c.inner.article_opus_detail(&a.id)?)
        }
        "dynamic.feed" => {
            let a: DynamicFeedArgs = serde_json::from_value(args).unwrap_or(DynamicFeedArgs {
                feed_type: "all".into(),
                page: 1,
                offset: String::new(),
            });
            to_value(c.inner.dynamic_feed(&a.feed_type, a.page, &a.offset)?)
        }
        "dynamic.space_feed" => {
            let a: SpaceDynamicArgs = serde_json::from_value(args)?;
            to_value(c.inner.space_dynamic_feed(a.host_mid, &a.offset)?)
        }
        "dynamic.like" => {
            let a: DynamicLikeArgs = serde_json::from_value(args)?;
            c.inner.dynamic_like(&a.dynamic_id, a.action)?;
            Ok(Value::Object(Default::default()))
        }
        _ => unknown_method(method),
    }
}
