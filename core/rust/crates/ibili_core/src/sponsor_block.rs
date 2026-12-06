//! Public community annotations. This client deliberately has no Bilibili cookie jar.
use crate::error::{CoreError, CoreResult};
use once_cell::sync::Lazy;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{io::Read, time::Duration};

const SEGMENTS_URL: &str = "https://bili-community-segments-pilot-20261205.young-heart-7bbd.workers.dev/community/api/segments";
const CATEGORIES: [&str; 9] = [
    "sponsor",
    "selfpromo",
    "interaction",
    "intro",
    "outro",
    "preview",
    "padding",
    "filler",
    "music_offtopic",
];
static CLIENT: Lazy<Result<Client, reqwest::Error>> = Lazy::new(|| {
    Client::builder()
        .connect_timeout(Duration::from_secs(4))
        .timeout(Duration::from_secs(10))
        .user_agent("Ibili/SponsorBlock")
        .build()
});

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct SponsorSegment {
    pub id: String,
    pub cid: i64,
    pub category: String,
    pub start: f64,
    pub end: f64,
    pub video_duration: f64,
}

#[derive(Deserialize)]
pub struct SegmentRequest {
    pub bvid: String,
    pub cid: i64,
}
#[derive(Default, Debug, Serialize)]
pub struct Annotations {
    pub segments: Vec<SponsorSegment>,
    pub full_label: Option<String>,
}

pub fn query(request: SegmentRequest) -> CoreResult<Annotations> {
    if request.bvid.len() != 12
        || !request.bvid.starts_with("BV")
        || !request.bvid.bytes().all(|b| b.is_ascii_alphanumeric())
        || request.cid <= 0
    {
        return Err(CoreError::InvalidArgument(
            "SponsorBlock requires BVID and CID".into(),
        ));
    }
    let client = CLIENT
        .as_ref()
        .map_err(|e| CoreError::Network(e.to_string()))?;
    let response = client
        .get(SEGMENTS_URL)
        .query(&[
            ("bv", request.bvid.as_str()),
            ("cid", &request.cid.to_string()),
        ])
        .send()?
        .error_for_status()?;
    let mut bytes = Vec::new();
    response
        .take(2_000_001)
        .read_to_end(&mut bytes)
        .map_err(|e| CoreError::Network(e.to_string()))?;
    if bytes.len() > 2_000_000 {
        return Err(CoreError::Decode("SponsorBlock response too large".into()));
    }
    parse(&bytes, &request)
}

fn parse(bytes: &[u8], request: &SegmentRequest) -> CoreResult<Annotations> {
    let rows: Vec<Value> = serde_json::from_slice(bytes)?;
    let mut result = Annotations::default();
    for row in rows {
        // The endpoint scopes rows by the requested CID and echoes the BV.
        if row["videoID"].as_str() != Some(request.bvid.as_str()) {
            continue;
        }
        let category = row["category"].as_str().unwrap_or("");
        let id = row["UUID"].as_str().unwrap_or("");
        let (Some(start), Some(end)) = (row["startTime"].as_f64(), row["endTime"].as_f64()) else {
            continue;
        };
        if row["actionType"] == "full" && start == 0.0 && end == 0.0 && !id.is_empty() {
            if matches!(category, "sponsor" | "selfpromo")
                && (result.full_label.is_none() || category == "sponsor")
            {
                result.full_label = Some(category.into());
            }
            continue;
        }
        if row["actionType"].as_str() != Some("skip")
            || !CATEGORIES.contains(&category)
            || id.is_empty()
            || !start.is_finite()
            || !end.is_finite()
            || start < 0.0
            || end <= start
        {
            continue;
        }
        result.segments.push(SponsorSegment {
            id: id.into(),
            cid: request.cid,
            category: category.into(),
            start,
            end,
            video_duration: 0.0,
        });
    }
    result.segments.sort_by(|a, b| a.start.total_cmp(&b.start));
    result.segments.dedup_by(|a, b| a == b);
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn separates_page_scoped_skip_segments_and_full_labels() {
        let key = SegmentRequest {
            bvid: "BV1fVySYpEtH".into(),
            cid: 26453804472,
        };
        let rows = br#"[
          {"videoID":"BV1fVySYpEtH","startTime":51.138,"endTime":65.063,"category":"sponsor","actionType":"skip","UUID":"a"},
          {"videoID":"BV1fVySYpEtH","startTime":0,"endTime":0,"category":"selfpromo","actionType":"full","UUID":"b"},
          {"videoID":"BV1fVySYpEtH","startTime":3,"endTime":4,"category":"sponsor","actionType":"mute","UUID":"c"},
          {"videoID":"BV1fVySYpEtH","startTime":3,"endTime":2,"category":"intro","actionType":"skip","UUID":"d"},
          {"videoID":"BV1fk4y1E7r3","startTime":0,"endTime":0,"category":"sponsor","actionType":"full","UUID":"e"}
        ]"#;
        let data = parse(rows, &key).unwrap();
        assert_eq!(data.full_label.as_deref(), Some("selfpromo"));
        assert_eq!(data.segments.len(), 1);
        let segment = &data.segments[0];
        assert_eq!(
            (segment.cid, segment.start, segment.end),
            (key.cid, 51.138, 65.063)
        );
        assert!(parse(br#"[]"#, &key).unwrap().full_label.is_none());
        assert!(parse(br#"{"error":"unavailable"}"#, &key).is_err());
    }
}
