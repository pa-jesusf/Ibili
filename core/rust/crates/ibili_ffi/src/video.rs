use super::{default_cdn_selection, to_value, unknown_method, IbiliCore, VideoViewArgs};
use ibili_core::CoreError;
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
struct PlayurlArgs {
    aid: i64,
    #[serde(default)]
    bvid: String,
    cid: i64,
    #[serde(default)]
    ep_id: i64,
    #[serde(default)]
    season_id: i64,
    #[serde(default = "default_qn")]
    qn: i64,
    #[serde(default)]
    audio_qn: i64,
    #[serde(default = "default_cdn_selection")]
    cdn: String,
    #[serde(default = "default_codec_preference")]
    codec_preference: String,
}

fn default_qn() -> i64 {
    0
}

fn default_codec_preference() -> String {
    "auto".into()
}

#[derive(Deserialize)]
struct DanmakuArgs {
    cid: i64,
    #[serde(default)]
    duration_sec: i64,
}

#[derive(Deserialize)]
struct DanmakuSegmentArgs {
    cid: i64,
    segment_index: i64,
}

pub(super) fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    match method {
        "video.playurl" => {
            let a: PlayurlArgs = serde_json::from_value(args)?;
            to_value(c.inner.video_playurl_with_audio_playback_options_bvid(
                a.aid,
                &a.bvid,
                a.cid,
                a.qn,
                a.audio_qn,
                &a.cdn,
                &a.codec_preference,
            )?)
        }
        "video.offline_playurl" => {
            let a: PlayurlArgs = serde_json::from_value(args)?;
            to_value(
                c.inner.video_offline_playurl_with_bvid(
                    a.aid, &a.bvid, a.cid, a.qn, a.audio_qn, &a.cdn,
                )?,
            )
        }
        "pgc.playurl" => {
            let a: PlayurlArgs = serde_json::from_value(args)?;
            to_value(c.inner.pgc_playurl_with_audio_playback_options(
                a.aid,
                a.cid,
                a.ep_id,
                a.season_id,
                a.qn,
                a.audio_qn,
                &a.cdn,
                &a.codec_preference,
            )?)
        }
        "pgc.offline_playurl" => {
            let a: PlayurlArgs = serde_json::from_value(args)?;
            to_value(c.inner.pgc_offline_playurl(
                a.aid,
                a.cid,
                a.ep_id,
                a.season_id,
                a.qn,
                a.audio_qn,
                &a.cdn,
            )?)
        }
        "pgc.season" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            to_value(c.inner.pgc_season(a.season_id, a.ep_id)?)
        }
        "video.playurl.tv" => {
            let a: PlayurlArgs = serde_json::from_value(args)?;
            to_value(c.inner.video_playurl_tv_compat(a.aid, a.cid, a.qn)?)
        }
        "danmaku.list" => {
            let a: DanmakuArgs = serde_json::from_value(args)?;
            to_value(c.inner.danmaku_list(a.cid, a.duration_sec)?)
        }
        "danmaku.segment" => {
            let a: DanmakuSegmentArgs = serde_json::from_value(args)?;
            to_value(c.inner.danmaku_segment(a.cid, a.segment_index)?)
        }
        "video.view_cid" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            let cid = c.inner.video_view_cid(a.aid, &a.bvid)?;
            Ok(json!({ "cid": cid }))
        }
        "video.overview" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            to_value(c.inner.video_overview(a.aid, &a.bvid)?)
        }
        "video.tags" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            to_value(c.inner.video_tags(a.aid)?)
        }
        "video.view_full" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            to_value(c.inner.video_view_full(a.aid, &a.bvid)?)
        }
        "video.interactive_node" => {
            #[derive(Deserialize)]
            struct Args {
                bvid: String,
                graph_version: i64,
                #[serde(default)]
                edge_id: i64,
                #[serde(default)]
                choices: Vec<i64>,
                #[serde(default)]
                portal: i64,
            }
            let a: Args = serde_json::from_value(args)?;
            to_value(c.inner.video_interactive_node(
                &a.bvid,
                a.graph_version,
                a.edge_id,
                &a.choices,
                a.portal,
            )?)
        }
        "video.interactive_info" => {
            #[derive(Deserialize)]
            struct Args {
                aid: i64,
                bvid: String,
                cid: i64,
            }
            let a: Args = serde_json::from_value(args)?;
            Ok(json!({ "interaction": c.inner.video_interactive_info(a.aid, &a.bvid, a.cid)? }))
        }
        "video.related" => {
            let a: VideoViewArgs = serde_json::from_value(args)?;
            to_value(c.inner.video_related(a.aid, &a.bvid)?)
        }
        _ => unknown_method(method),
    }
}
