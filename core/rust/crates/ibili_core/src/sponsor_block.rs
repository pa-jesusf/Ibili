//! Public community annotations. This client deliberately has no Bilibili cookie jar.
use crate::error::{CoreError, CoreResult};
use once_cell::sync::Lazy;
use reqwest::blocking::Client;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{io::Read, time::Duration};

fn endpoint(server: &str, route: &str) -> CoreResult<reqwest::Url> {
    let mut url = reqwest::Url::parse(server)
        .map_err(|_| CoreError::InvalidArgument("Invalid community server URL".into()))?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(CoreError::InvalidArgument(
            "Expected an HTTPS service base URL".into(),
        ));
    }
    url.path_segments_mut()
        .unwrap()
        .pop_if_empty()
        .extend(route.split('/'));
    Ok(url)
}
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
        .https_only(true)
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
    pub server: String,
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
        .get(endpoint(&request.server, "api/segments")?)
        .query(&[
            ("bv", request.bvid.as_str()),
            ("cid", &request.cid.to_string()),
        ])
        .send()?;
    // Some compatible servers implement the original skipSegments protocol.
    if matches!(response.status().as_u16(), 404 | 405 | 501) {
        let response = client
            .get(endpoint(&request.server, "api/skipSegments")?)
            .query(&[
                ("videoID", request.bvid.clone()),
                ("cid", request.cid.to_string()),
                ("categories", serde_json::to_string(&CATEGORIES)?),
            ])
            .send()?;
        if response.status().as_u16() == 404 {
            return Ok(Annotations::default());
        }
        let bytes = read_response(response)?;
        return Ok(Annotations {
            segments: parse_legacy(&bytes, request.cid)?,
            full_label: None,
        });
    }
    parse(&read_response(response)?, &request)
}

fn read_response(response: reqwest::blocking::Response) -> CoreResult<Vec<u8>> {
    let response = response.error_for_status()?;
    let mut bytes = Vec::new();
    response
        .take(2_000_001)
        .read_to_end(&mut bytes)
        .map_err(|e| CoreError::Network(e.to_string()))?;
    if bytes.len() > 2_000_000 {
        return Err(CoreError::Decode("SponsorBlock response too large".into()));
    }
    Ok(bytes)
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

#[derive(Deserialize)]
pub struct LabelRequest {
    server: String,
    prefix: String,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct VideoLabel {
    bvid: String,
    category: String,
}

#[derive(Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum LabelBucket {
    Supported { labels: Vec<VideoLabel> },
    Missing,
    Unsupported,
}

pub fn query_labels(request: LabelRequest) -> CoreResult<LabelBucket> {
    let prefix = &request.prefix;
    if prefix.len() != 4 || !prefix.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(CoreError::InvalidArgument(
            "Invalid video label prefix".into(),
        ));
    }
    let response = CLIENT
        .as_ref()
        .map_err(|e| CoreError::Network(e.to_string()))?
        .get(endpoint(
            &request.server,
            &format!("api/videoLabels/{prefix}"),
        )?)
        .send()?;
    match response.status().as_u16() {
        404 => Ok(LabelBucket::Missing),
        405 | 501 => Ok(LabelBucket::Unsupported),
        _ => Ok(LabelBucket::Supported {
            labels: parse_labels(&read_response(response)?, prefix)?,
        }),
    }
}

fn parse_labels(bytes: &[u8], prefix: &str) -> CoreResult<Vec<VideoLabel>> {
    use sha2::{Digest, Sha256};
    #[derive(Deserialize)]
    struct LabelRow {
        #[serde(rename = "videoID")]
        bvid: String,
        segments: Vec<Value>,
    }
    let rows: Vec<LabelRow> = serde_json::from_slice(bytes)?;
    let mut labels = Vec::new();
    for row in rows {
        if row.bvid.len() != 12
            || !row.bvid.starts_with("BV")
            || !row.bvid.bytes().all(|b| b.is_ascii_alphanumeric())
            || !hex::encode(Sha256::digest(row.bvid.as_bytes())).starts_with(prefix)
        {
            continue;
        }
        // The extension uses the first (winning) segment as the whole-BV label.
        let category = row.segments.first().and_then(|s| s["category"].as_str());
        if let Some(category @ ("sponsor" | "selfpromo")) = category {
            labels.push(VideoLabel {
                bvid: row.bvid,
                category: category.into(),
            });
        }
    }
    Ok(labels)
}

fn parse_legacy(bytes: &[u8], cid: i64) -> CoreResult<Vec<SponsorSegment>> {
    let rows: Vec<Value> = serde_json::from_slice(bytes)?;
    let mut segments = Vec::new();
    for row in rows {
        let row_cid = row["cid"]
            .as_i64()
            .or_else(|| row["cid"].as_str()?.parse().ok());
        let category = row["category"].as_str().unwrap_or("");
        let id = row["UUID"].as_str().unwrap_or("");
        let Some(times) = row["segment"].as_array().filter(|a| a.len() == 2) else {
            continue;
        };
        let (Some(start), Some(end)) = (times[0].as_f64(), times[1].as_f64()) else {
            continue;
        };
        let duration = match row.get("videoDuration") {
            None | Some(Value::Null) => 0.0,
            Some(value) => match value.as_f64() {
                Some(duration) => duration,
                None => continue,
            },
        };
        if row_cid != Some(cid)
            || row["actionType"].as_str() != Some("skip")
            || !CATEGORIES.contains(&category)
            || id.is_empty()
            || !start.is_finite()
            || !end.is_finite()
            || start < 0.0
            || end <= start
            || !duration.is_finite()
            || duration < 0.0
            || (duration > 0.0 && end > duration)
        {
            continue;
        }
        segments.push(SponsorSegment {
            id: id.into(),
            cid,
            category: category.into(),
            start,
            end,
            video_duration: duration,
        });
    }
    segments.sort_by(|a, b| a.start.total_cmp(&b.start));
    segments.dedup_by(|a, b| a == b);
    Ok(segments)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn labels_require_a_matching_prefix_and_the_winning_full_video_category() {
        use sha2::{Digest, Sha256};
        let prefix = &hex::encode(Sha256::digest(b"BV1fk4y1E7r3"))[..4];
        let result = parse_labels(br#"[{"videoID":"BV1fk4y1E7r3","segments":[{"category":"selfpromo"},{"category":"sponsor"}]}]"#, prefix).unwrap();
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].category, "selfpromo");
        assert!(parse_labels(br#"[{"videoID":"BV1fk4y1E7r3","segments":[{"category":"intro"},{"category":"sponsor"}]}]"#, prefix).unwrap().is_empty());
        assert!(parse_labels(br#"[]"#, prefix).unwrap().is_empty());
        assert!(parse_labels(
            br#"[{"videoID":"BV1fk4y1E7r3","segments":[{"category":"sponsor"}]}]"#,
            "ffff"
        )
        .unwrap()
        .is_empty());
        assert!(parse_labels(br#"[{"unexpected":true}]"#, prefix).is_err());
        assert!(parse_labels(b"<html></html>", prefix).is_err());
        assert_eq!(
            endpoint("https://example.org/community/", "api/videoLabels/7520")
                .unwrap()
                .path(),
            "/community/api/videoLabels/7520"
        );
    }

    #[test]
    fn separates_page_scoped_skip_segments_and_full_labels() {
        let key = SegmentRequest {
            server: "https://example.org/community".into(),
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
