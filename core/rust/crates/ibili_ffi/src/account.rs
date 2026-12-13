use super::{to_value, unknown_method, IbiliCore};
use ibili_core::CoreError;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct PollArgs {
    auth_code: String,
}

pub(super) fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    match method {
        "session.snapshot" => to_value(c.inner.session_snapshot()),
        "session.check" => to_value(c.inner.auth_check_session()?),
        "session.restore" => {
            let s: ibili_core::session::PersistedSession = serde_json::from_value(args)?;
            c.inner.restore_session(s);
            Ok(Value::Object(Default::default()))
        }
        "session.logout" => {
            c.inner.logout();
            Ok(Value::Object(Default::default()))
        }
        "auth.tv_qr.start" => to_value(c.inner.auth_tv_qr_start()?),
        "auth.password" | "auth.sms.send" | "auth.sms.login" | "auth.cookie" | "auth.captcha"
        | "auth.risk.send" | "auth.risk.verify" => {
            let request: ibili_core::auth::LoginRequest = serde_json::from_value(args)?;
            to_value(c.inner.auth_login(method, request)?)
        }
        "auth.tv_qr.poll" => {
            let a: PollArgs = serde_json::from_value(args)?;
            to_value(c.inner.auth_tv_qr_poll(&a.auth_code)?)
        }
        _ => unknown_method(method),
    }
}
