use super::{default_one_i64, default_ps, to_value, unknown_method, IbiliCore};
use ibili_core::CoreError;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct SubscriptionListArgs {
    mid: i64,
    #[serde(default = "default_one_i64")]
    page: i64,
    #[serde(default = "default_ps")]
    page_size: i64,
}

#[derive(Deserialize)]
struct SubscriptionResourcesArgs {
    id: i64,
    #[serde(default = "default_one_i64")]
    page: i64,
    #[serde(default = "default_ps")]
    page_size: i64,
}

#[derive(Deserialize)]
struct SubscriptionCancelArgs {
    id: i64,
    #[serde(default)]
    kind: i64,
}

#[derive(Deserialize)]
struct FollowedPgcListArgs {
    #[serde(default = "default_one_i64")]
    kind: i64,
    #[serde(default = "default_one_i64")]
    page: i64,
    #[serde(default = "default_ps")]
    page_size: i64,
}

#[derive(Deserialize)]
struct MessageFeedArgs {
    #[serde(default)]
    kind: String,
    #[serde(default)]
    cursor_id: i64,
    #[serde(default)]
    cursor_time: i64,
}

#[derive(Deserialize)]
struct MessageConversationArgs {
    talker_id: i64,
    #[serde(default)]
    end_sequence: i64,
}

#[derive(Deserialize)]
struct MessageConversationAckArgs {
    talker_id: i64,
    ack_sequence: i64,
}

#[derive(Deserialize)]
struct MessageSendTextArgs {
    talker_id: i64,
    message: String,
}

#[derive(Deserialize)]
struct MidArgs {
    mid: i64,
}

#[derive(Deserialize)]
struct VmidPageArgs {
    vmid: i64,
    #[serde(default = "default_one_i64")]
    pn: i64,
}

#[derive(Deserialize)]
struct HistoryCursorArgs {
    #[serde(default)]
    max: i64,
    #[serde(default)]
    view_at: i64,
}

#[derive(Deserialize)]
struct HistorySearchArgs {
    #[serde(default)]
    keyword: String,
    #[serde(default = "default_one_i64")]
    pn: i64,
}

#[derive(Deserialize)]
struct FavListArgs {
    media_id: i64,
    #[serde(default = "default_one_i64")]
    pn: i64,
    #[serde(default)]
    keyword: String,
    #[serde(default)]
    all_folders: bool,
}

#[derive(Deserialize)]
struct WatchLaterListArgs {
    #[serde(default = "default_one_i64")]
    pn: i64,
    #[serde(default)]
    keyword: String,
}

#[derive(Deserialize)]
struct SpaceArcSearchArgs {
    mid: i64,
    #[serde(default)]
    keyword: String,
    #[serde(default = "default_pubdate")]
    order: String,
    #[serde(default = "default_one_i64")]
    page: i64,
}

fn default_pubdate() -> String {
    "pubdate".into()
}

pub(super) fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    match method {
        "user.card" => {
            let a: MidArgs = serde_json::from_value(args)?;
            to_value(c.inner.user_card(a.mid)?)
        }
        "user.live" => {
            let a: MidArgs = serde_json::from_value(args)?;
            to_value(c.inner.user_live(a.mid)?)
        }
        "user.history" => {
            let a: HistoryCursorArgs =
                serde_json::from_value(args).unwrap_or(HistoryCursorArgs { max: 0, view_at: 0 });
            to_value(c.inner.history_cursor(a.max, a.view_at)?)
        }
        "user.history_search" => {
            let a: HistorySearchArgs = serde_json::from_value(args).unwrap_or(HistorySearchArgs {
                keyword: String::new(),
                pn: 1,
            });
            to_value(c.inner.history_search(&a.keyword, a.pn)?)
        }
        "user.fav_resources" => {
            let a: FavListArgs = serde_json::from_value(args)?;
            to_value(
                c.inner
                    .fav_resource_list(a.media_id, a.pn, &a.keyword, a.all_folders)?,
            )
        }
        "user.subscriptions" => {
            let a: SubscriptionListArgs = serde_json::from_value(args)?;
            to_value(
                c.inner
                    .subscription_folder_list(a.mid, a.page, a.page_size)?,
            )
        }
        "user.subscription_resources" => {
            let a: SubscriptionResourcesArgs = serde_json::from_value(args)?;
            to_value(
                c.inner
                    .subscription_resource_list(a.id, a.page, a.page_size)?,
            )
        }
        "user.subscription_cancel" => {
            let a: SubscriptionCancelArgs = serde_json::from_value(args)?;
            c.inner.subscription_cancel(a.id, a.kind)?;
            Ok(Value::Object(Default::default()))
        }
        "user.followed_pgc" => {
            let a: FollowedPgcListArgs = serde_json::from_value(args)?;
            to_value(c.inner.followed_pgc_list(a.kind, a.page, a.page_size)?)
        }
        "message.unread" => to_value(c.inner.message_unread_summary()?),
        "message.feed" => {
            let a: MessageFeedArgs = serde_json::from_value(args)?;
            to_value(c.inner.message_feed(&a.kind, a.cursor_id, a.cursor_time)?)
        }
        "message.sessions" => to_value(c.inner.message_sessions()?),
        "message.conversation" => {
            let a: MessageConversationArgs = serde_json::from_value(args)?;
            to_value(c.inner.message_conversation(a.talker_id, a.end_sequence)?)
        }
        "message.conversation_ack" => {
            let a: MessageConversationAckArgs = serde_json::from_value(args)?;
            c.inner
                .message_ack_conversation(a.talker_id, a.ack_sequence)?;
            Ok(Value::Object(Default::default()))
        }
        "message.send_text" => {
            let a: MessageSendTextArgs = serde_json::from_value(args)?;
            to_value(c.inner.message_send_text(a.talker_id, &a.message)?)
        }
        "user.watchlater_list" => {
            let a: WatchLaterListArgs =
                serde_json::from_value(args).unwrap_or(WatchLaterListArgs {
                    pn: 1,
                    keyword: String::new(),
                });
            to_value(c.inner.watchlater_list(a.pn, &a.keyword)?)
        }
        "user.followings" => {
            let a: VmidPageArgs = serde_json::from_value(args)?;
            to_value(c.inner.relation_followings(a.vmid, a.pn)?)
        }
        "user.followers" => {
            let a: VmidPageArgs = serde_json::from_value(args)?;
            to_value(c.inner.relation_followers(a.vmid, a.pn)?)
        }
        "user.space_arc_search" => {
            let a: SpaceArcSearchArgs = serde_json::from_value(args)?;
            to_value(
                c.inner
                    .space_arc_search(a.mid, &a.keyword, &a.order, a.page)?,
            )
        }
        _ => unknown_method(method),
    }
}
