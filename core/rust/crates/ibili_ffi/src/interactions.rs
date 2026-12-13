use super::{
    default_dm_color, default_dm_fontsize, default_dm_mode, default_like_action, to_value,
    unknown_method, IbiliCore, VideoViewArgs,
};
use ibili_core::CoreError;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct ReplyMainArgs {
    oid: i64,
    #[serde(default = "default_reply_type")]
    kind: i32,
    #[serde(default = "default_reply_sort")]
    sort: i32,
    #[serde(default)]
    next_offset: String,
}

fn default_reply_type() -> i32 {
    1
}

fn default_reply_sort() -> i32 {
    1
}

#[derive(Deserialize)]
struct ReplyDetailArgs {
    oid: i64,
    #[serde(default = "default_reply_type")]
    kind: i32,
    root: i64,
    #[serde(default = "default_page")]
    page: i64,
}

#[derive(Deserialize)]
struct ReplyDetailTargetArgs {
    oid: i64,
    #[serde(default = "default_reply_type")]
    kind: i32,
    root: i64,
    #[serde(default)]
    target_rpid: i64,
    #[serde(default)]
    next_offset: String,
}

fn default_page() -> i64 {
    1
}

#[derive(Deserialize)]
struct AidArgs {
    aid: i64,
    #[serde(default = "default_true")]
    dislike: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
struct FeedDislikeArgs {
    goto: String,
    id: i64,
    #[serde(default)]
    reason_id: Option<i64>,
    #[serde(default)]
    feedback_id: Option<i64>,
}

#[derive(Deserialize)]
struct FeedDislikeCancelArgs {
    goto: String,
    id: i64,
}

#[derive(Deserialize)]
struct LikeArgs {
    aid: i64,
    #[serde(default = "default_like_action")]
    action: i32,
}

#[derive(Deserialize)]
struct CoinArgs {
    aid: i64,
    #[serde(default = "default_multiply")]
    multiply: i32,
    #[serde(default)]
    also_like: bool,
}

fn default_multiply() -> i32 {
    1
}

#[derive(Deserialize)]
struct FavoriteArgs {
    aid: i64,
    #[serde(default)]
    add_ids: Vec<i64>,
    #[serde(default)]
    del_ids: Vec<i64>,
}

#[derive(Deserialize)]
struct RelationArgs {
    fid: i64,
    #[serde(default = "default_relation_act")]
    act: i32,
}

fn default_relation_act() -> i32 {
    1
}

#[derive(Deserialize)]
struct FavFoldersArgs {
    #[serde(default)]
    rid: i64,
    up_mid: i64,
}

#[derive(Deserialize)]
struct HeartbeatArgs {
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    bvid: String,
    cid: i64,
    played_seconds: i64,
}

#[derive(Deserialize)]
struct ReplyLikeArgs {
    oid: i64,
    #[serde(default = "default_reply_type")]
    kind: i32,
    rpid: i64,
    action: i32,
}

#[derive(Deserialize)]
struct SendDanmakuArgs {
    aid: i64,
    cid: i64,
    msg: String,
    #[serde(default)]
    progress_ms: i64,
    #[serde(default = "default_dm_mode")]
    mode: i32,
    #[serde(default = "default_dm_color")]
    color: i32,
    #[serde(default = "default_dm_fontsize")]
    fontsize: i32,
}

#[derive(Deserialize)]
struct ReplyAddArgs {
    oid: i64,
    #[serde(default = "default_reply_type")]
    kind: i32,
    message: String,
    #[serde(default)]
    root: i64,
    #[serde(default)]
    parent: i64,
    #[serde(default)]
    pictures: Vec<ibili_core::dto::ReplyPicture>,
}

#[derive(Deserialize)]
struct UploadBfsArgs {
    /// Base64-encoded image bytes. Keeping the FFI text-only avoids
    /// needing a parallel binary entry point — the iOS layer encodes
    /// the JPEG/PNG once and we decode here.
    bytes_b64: String,
    #[serde(default = "default_bfs_name")]
    file_name: String,
    #[serde(default = "default_bfs_biz")]
    biz: String,
    #[serde(default = "default_bfs_category")]
    category: String,
}

fn default_bfs_name() -> String {
    "image.jpg".into()
}

fn default_bfs_biz() -> String {
    "new_dyn".into()
}

fn default_bfs_category() -> String {
    "daily".into()
}

#[derive(Deserialize)]
struct EmotePanelArgs {
    #[serde(default = "default_emote_business")]
    business: String,
}

fn default_emote_business() -> String {
    "reply".into()
}

pub(super) fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    match method {
        "reply.main" => {
            let a: ReplyMainArgs = serde_json::from_value(args)?;
            to_value(c.inner.reply_main(a.oid, a.kind, a.sort, &a.next_offset)?)
        }
        "reply.detail" => {
            let a: ReplyDetailArgs = serde_json::from_value(args)?;
            to_value(c.inner.reply_detail(a.oid, a.kind, a.root, a.page)?)
        }
        "reply.detail_target" => {
            let a: ReplyDetailTargetArgs = serde_json::from_value(args)?;
            to_value(c.inner.reply_detail_target(
                a.oid,
                a.kind,
                a.root,
                a.target_rpid,
                &a.next_offset,
            )?)
        }
        "interaction.like" => {
            let a: LikeArgs = serde_json::from_value(args)?;
            to_value(c.inner.archive_like(a.aid, a.action)?)
        }
        "interaction.dislike" => {
            let a: AidArgs = serde_json::from_value(args)?;
            c.inner.archive_dislike(a.aid, a.dislike)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.feed_dislike" => {
            let a: FeedDislikeArgs = serde_json::from_value(args)?;
            c.inner
                .feed_dislike(&a.goto, a.id, a.reason_id, a.feedback_id)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.feed_dislike_cancel" => {
            let a: FeedDislikeCancelArgs = serde_json::from_value(args)?;
            c.inner.feed_dislike_cancel(&a.goto, a.id)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.coin" => {
            let a: CoinArgs = serde_json::from_value(args)?;
            to_value(c.inner.archive_coin(a.aid, a.multiply, a.also_like)?)
        }
        "interaction.triple" => {
            let a: AidArgs = serde_json::from_value(args)?;
            to_value(c.inner.archive_triple(a.aid)?)
        }
        "interaction.favorite" => {
            let a: FavoriteArgs = serde_json::from_value(args)?;
            to_value(c.inner.archive_favorite(a.aid, &a.add_ids, &a.del_ids)?)
        }
        "interaction.relation" => {
            let a: RelationArgs = serde_json::from_value(args)?;
            c.inner.relation_modify(a.fid, a.act)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.watchlater_add" => {
            let a: AidArgs = serde_json::from_value(args)?;
            c.inner.watchlater_add(a.aid)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.watchlater_del" => {
            let a: AidArgs = serde_json::from_value(args)?;
            c.inner.watchlater_del(a.aid)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.archive_relation" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            to_value(c.inner.archive_relation(a.aid, &a.bvid)?)
        }
        "interaction.fav_folders" => {
            let a: FavFoldersArgs = serde_json::from_value(args)?;
            to_value(c.inner.fav_folders(a.rid, a.up_mid)?)
        }
        "interaction.heartbeat" => {
            let a: HeartbeatArgs = serde_json::from_value(args)?;
            c.inner
                .archive_heartbeat(a.aid, &a.bvid, a.cid, a.played_seconds)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.watchlater_aids" => {
            let aids = c.inner.watchlater_aids()?;
            to_value(aids)
        }
        "interaction.reply_like" => {
            let a: ReplyLikeArgs = serde_json::from_value(args)?;
            c.inner.reply_like(a.oid, a.kind, a.rpid, a.action)?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.send_danmaku" => {
            let a: SendDanmakuArgs = serde_json::from_value(args)?;
            c.inner.send_danmaku(
                a.aid,
                a.cid,
                &a.msg,
                a.progress_ms,
                a.mode,
                a.color,
                a.fontsize,
            )?;
            Ok(Value::Object(Default::default()))
        }
        "interaction.reply_add" => {
            let a: ReplyAddArgs = serde_json::from_value(args)?;
            to_value(
                c.inner
                    .reply_add(a.oid, a.kind, &a.message, a.root, a.parent, a.pictures)?,
            )
        }
        "interaction.upload_bfs" => {
            let a: UploadBfsArgs = serde_json::from_value(args)?;
            use base64::Engine;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(a.bytes_b64.as_bytes())
                .map_err(|e| ibili_core::CoreError::InvalidArgument(format!("base64: {e}")))?;
            to_value(
                c.inner
                    .upload_bfs(bytes, a.file_name, &a.biz, &a.category)?,
            )
        }
        "interaction.emote_panel" => {
            let a: EmotePanelArgs = serde_json::from_value(args)?;
            to_value(c.inner.emote_panel(&a.business)?)
        }
        _ => unknown_method(method),
    }
}
