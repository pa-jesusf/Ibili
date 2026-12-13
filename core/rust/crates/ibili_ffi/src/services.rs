use super::{to_value, unknown_method, IbiliCore};
use ibili_core::CoreError;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct PackagingOfflineBuildArgs {
    diagnostics_dir: String,
    #[serde(default)]
    output_root_dir: String,
}

pub(super) fn handle(c: &IbiliCore, method: &str, args: Value) -> Result<Value, CoreError> {
    match method {
        "sponsor_block.labels" => to_value(ibili_core::sponsor_block::query_labels(
            serde_json::from_value(args)?,
        )?),
        "sponsor_block.annotations" => {
            let request = serde_json::from_value(args)?;
            to_value(ibili_core::sponsor_block::query(request)?)
        }
        "packaging.offline_build" => {
            let a: PackagingOfflineBuildArgs = serde_json::from_value(args)?;
            to_value(c.inner.packaging_offline_build(
                ibili_core::packaging::OfflinePackagingRequest {
                    diagnostics_dir: a.diagnostics_dir,
                    output_root_dir: a.output_root_dir,
                },
            )?)
        }
        _ => unknown_method(method),
    }
}
