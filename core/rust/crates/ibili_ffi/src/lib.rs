//! C ABI exposing [`ibili_core`] through a single JSON dispatch entry.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::ptr;

use ibili_core::{Core, CoreError};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

mod account;
mod discovery;
mod interactions;
mod profile;
mod services;
mod video;

/// Opaque handle.
pub struct IbiliCore {
    inner: Core,
}

/// Create a core. Returns null on failure.
#[no_mangle]
pub extern "C" fn ibili_core_new(config_json: *const c_char) -> *mut IbiliCore {
    let cfg = if config_json.is_null() {
        "{}".to_string()
    } else {
        match unsafe { CStr::from_ptr(config_json) }.to_str() {
            Ok(s) => s.to_owned(),
            Err(_) => return ptr::null_mut(),
        }
    };
    match Core::new(&cfg) {
        Ok(inner) => Box::into_raw(Box::new(IbiliCore { inner })),
        Err(_) => ptr::null_mut(),
    }
}

/// Destroy a core handle.
#[no_mangle]
pub extern "C" fn ibili_core_free(core: *mut IbiliCore) {
    if !core.is_null() {
        unsafe {
            drop(Box::from_raw(core));
        }
    }
}

/// Free a string previously returned by ibili_call / ibili_core_*.
#[no_mangle]
pub extern "C" fn ibili_string_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            drop(CString::from_raw(s));
        }
    }
}

/// Dispatch a method by name. Returns a freshly-allocated JSON string
/// `{ "ok": bool, "data": ..., "error": { "category": "...", "message": "...", "code": ?} }`.
/// Caller MUST free with `ibili_string_free`.
#[no_mangle]
pub extern "C" fn ibili_call(
    core: *mut IbiliCore,
    method: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    let resp = match dispatch(core, method, args_json) {
        Ok(v) => json!({ "ok": true, "data": v }),
        Err(e) => {
            let env = ibili_core::error::ErrorEnvelope::from(&e);
            json!({ "ok": false, "error": env })
        }
    };
    let s = serde_json::to_string(&resp).unwrap_or_else(|_| "{\"ok\":false}".into());
    CString::new(s).unwrap().into_raw()
}

fn dispatch(
    core: *mut IbiliCore,
    method: *const c_char,
    args_json: *const c_char,
) -> Result<Value, CoreError> {
    if core.is_null() {
        return Err(CoreError::InvalidArgument("null core".into()));
    }
    let core = unsafe { &*core };
    let method = unsafe { CStr::from_ptr(method) }
        .to_str()
        .map_err(|_| CoreError::InvalidArgument("method utf8".into()))?;
    let args: Value = if args_json.is_null() {
        Value::Object(Default::default())
    } else {
        let s = unsafe { CStr::from_ptr(args_json) }
            .to_str()
            .map_err(|_| CoreError::InvalidArgument("args utf8".into()))?;
        if s.is_empty() {
            Value::Object(Default::default())
        } else {
            serde_json::from_str(s)?
        }
    };
    handle(core, method, args)
}

fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    let namespace = method.split('.').next().unwrap_or_default();
    match namespace {
        "auth" | "session" => account::handle(c, method, args),
        "feed" | "live" | "dynamic" | "search" | "article" => discovery::handle(c, method, args),
        "video" | "pgc" | "danmaku" => video::handle(c, method, args),
        "reply" | "interaction" => interactions::handle(c, method, args),
        "user" | "message" => profile::handle(c, method, args),
        "packaging" | "sponsor_block" => services::handle(c, method, args),
        _ => unknown_method(method),
    }
}

fn unknown_method(method: &str) -> Result<Value, CoreError> {
    Err(CoreError::InvalidArgument(format!(
        "unknown method: {method}"
    )))
}

fn to_value<T: Serialize>(v: T) -> Result<Value, CoreError> {
    serde_json::to_value(v).map_err(Into::into)
}

fn default_ps() -> i64 {
    20
}

fn default_cdn_selection() -> String {
    "auto".into()
}

#[derive(Deserialize)]
struct VideoViewArgs {
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    ep_id: i64,
    #[serde(default)]
    season_id: i64,
}

fn default_like_action() -> i32 {
    1
}

fn default_dm_mode() -> i32 {
    1
}

fn default_dm_color() -> i32 {
    16777215
}

fn default_dm_fontsize() -> i32 {
    25
}

fn default_one_i64() -> i64 {
    1
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn routes_validate_payloads_without_network_access() {
        let core = IbiliCore {
            inner: Core::new("{}").unwrap(),
        };
        assert!(handle(&core, "session.snapshot", json!({})).is_ok());
        for method in [
            "auth.tv_qr.poll",
            "article.read",
            "video.interactive_node",
            "interaction.coin",
            "message.send_text",
            "packaging.offline_build",
        ] {
            let error = handle(&core, method, Value::Null).unwrap_err();
            assert!(!error.to_string().contains("unknown method"), "{method}");
        }
        for method in [
            "",
            "video",
            "video.xyz",
            "unknown.playurl",
            "video.playurl.tv.extra",
        ] {
            assert!(matches!(handle(&core, method, json!({})),
                Err(CoreError::InvalidArgument(message)) if message == format!("unknown method: {method}")));
        }
    }
}
