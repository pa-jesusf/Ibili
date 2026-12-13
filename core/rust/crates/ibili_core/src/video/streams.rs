//! Normalize shared play metadata once. Web playback prefers DASH and falls
//! back to DURL. TV responses must keep their original quality lists.
use super::{map_subtitles, map_view_points, Dash, DashAudio, DashVideo, PlayUrlRoot};
use crate::cdn::rank_urls_for_selection;
use crate::dto::{PlayUrl, VideoVariant};
use crate::error::{CoreError, CoreResult};

#[derive(Clone, Copy)]
pub(super) enum StreamSource {
    Web,
    VideoTV,
    EpisodeTV,
}

pub(super) fn build_playurl_from_web_response(
    response: PlayUrlRoot,
    requested_qn: i64,
    audio_qn: i64,
    cdn_selection: &str,
    codec_preference: &str,
) -> CoreResult<PlayUrl> {
    build_stream(
        response,
        StreamSource::Web,
        requested_qn,
        audio_qn,
        cdn_selection,
        codec_preference,
    )
}

pub(super) fn build_stream(
    response: PlayUrlRoot,
    source: StreamSource,
    requested_qn: i64,
    audio_qn: i64,
    cdn_selection: &str,
    codec_preference: &str,
) -> CoreResult<PlayUrl> {
    let mut play = PlayUrl {
        variants: vec![],
        video_head: None,
        audio_head: None,
        url: String::new(),
        audio_url: None,
        format: response.format,
        stream_type: String::new(),
        quality: response.quality,
        duration_ms: response.timelength,
        backup_urls: Vec::new(),
        audio_backup_urls: Vec::new(),
        accept_quality: response.accept_quality,
        accept_description: response.accept_description,
        video_codec: String::new(),
        audio_codec: String::new(),
        video_width: None,
        video_height: None,
        video_frame_rate: None,
        video_range: None,
        debug_message: None,
        audio_quality: 0,
        audio_quality_label: String::new(),
        accept_audio_quality: Vec::new(),
        accept_audio_description: Vec::new(),
        volume: response.volume,
        last_play_time_ms: response.last_play_time,
        last_play_cid: response.last_play_cid,
        subtitles: map_subtitles(response.subtitle),
        view_points: map_view_points(response.view_points),
        interaction: None,
    };
    if matches!(source, StreamSource::Web) {
        if play.accept_quality.is_empty() {
            if let Some(dash) = &response.dash {
                play.accept_quality = collect_dash_qualities(&dash.video);
            }
        }
        if play.accept_description.is_empty() {
            play.accept_description = play
                .accept_quality
                .iter()
                .map(|qn| quality_label(*qn))
                .collect();
        }
        if let Some(dash) = response.dash {
            if select_dash(
                &mut play,
                dash,
                requested_qn,
                audio_qn,
                cdn_selection,
                codec_preference,
            )
            .is_some()
            {
                return Ok(play);
            }
        }
    }
    let (kind, missing) = match source {
        StreamSource::Web => ("web_durl", "missing playable stream"),
        StreamSource::VideoTV => ("tv_durl", "empty durl"),
        StreamSource::EpisodeTV => ("pgc_tv_durl", "empty pgc tv durl"),
    };
    let first = response
        .durl
        .into_iter()
        .next()
        .ok_or_else(|| CoreError::Decode(missing.into()))?;
    let mut urls = ranked_urls(&first.url, &first.backup_url, cdn_selection);
    play.stream_type = kind.into();
    play.url = urls.next().unwrap_or(first.url);
    play.backup_urls = urls.collect();
    Ok(play)
}

fn ranked_urls(primary: &str, backups: &[String], selection: &str) -> std::vec::IntoIter<String> {
    rank_urls_for_selection(&collect_candidates(primary, backups), selection).into_iter()
}

fn select_dash(
    play: &mut PlayUrl,
    dash: Dash,
    requested_qn: i64,
    audio_qn: i64,
    cdn_selection: &str,
    codec_preference: &str,
) -> Option<()> {
    let target = pick_target_quality(requested_qn, &play.accept_quality, &dash.video);
    let video = pick_video_stream(&dash.video, target, codec_preference)?;
    let mut urls = ranked_urls(&video.base_url, &video.backup_url, cdn_selection);
    // Resolve all fallible choices before mutating the DURL fallback.
    play.url = urls.next()?;
    play.backup_urls = urls.collect();
    play.stream_type = "web_dash".into();
    play.quality = video.id;
    play.video_head = video.head;
    play.video_width = positive_i64(video.width);
    play.video_height = positive_i64(video.height);
    play.video_frame_rate = normalize_frame_rate(&video.frame_rate);
    play.video_range = playurl_video_range_hint(video.id, &video.codecs);
    play.video_codec = video.codecs;
    play.variants = alternatives(&dash.video, video.id, codec_preference, cdn_selection);

    let audio = dash.all_audio();
    (play.accept_audio_quality, play.accept_audio_description) = collect_audio_qualities(&audio);
    if let Some(track) = pick_audio_stream_by_quality(&audio, audio_qn) {
        let mut urls = ranked_urls(&track.base_url, &track.backup_url, cdn_selection);
        play.audio_url = urls.next();
        play.audio_backup_urls = urls.collect();
        play.audio_codec = track.codecs;
        play.audio_head = track.head;
        play.audio_quality = track.id;
    }
    play.audio_quality_label = audio_quality_label(play.audio_quality);
    Some(())
}

fn alternatives(
    videos: &[DashVideo],
    selected: i64,
    codec_preference: &str,
    cdn_selection: &str,
) -> Vec<VideoVariant> {
    collect_dash_qualities(videos)
        .into_iter()
        .filter(|&id| id != selected)
        .filter_map(|id| {
            let v = pick_video_stream(videos, id, codec_preference)?;
            if v.id != id {
                return None;
            }
            let urls = rank_urls_for_selection(
                &collect_candidates(&v.base_url, &v.backup_url),
                cdn_selection,
            );
            if urls.is_empty() {
                return None;
            }
            Some(VideoVariant {
                quality: id,
                urls,
                width: positive_i64(v.width),
                height: positive_i64(v.height),
                fps: normalize_frame_rate(&v.frame_rate),
                range: playurl_video_range_hint(id, &v.codecs),
                codec: v.codecs,
                head: v.head,
            })
        })
        .collect()
}
impl Dash {
    fn all_audio(self) -> Vec<DashAudio> {
        let mut audio = Vec::new();
        if let Some(flac) = self.flac.and_then(|item| item.audio) {
            audio.push(flac);
        }
        if let Some(dolby) = self.dolby {
            audio.extend(dolby.audio);
        }
        audio.extend(self.audio);
        audio
    }
}

fn collect_candidates(primary: &str, backups: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::with_capacity(backups.len() + 1);
    if !primary.is_empty() {
        out.push(primary.to_string());
    }
    for u in backups {
        if u.is_empty() {
            continue;
        }
        if !out.iter().any(|x| x == u) {
            out.push(u.clone());
        }
    }
    out
}

fn positive_i64(value: i64) -> Option<i64> {
    (value > 0).then_some(value)
}

fn normalize_frame_rate(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some((numerator, denominator)) = trimmed.split_once('/') {
        let numerator = numerator.trim().parse::<f64>().ok()?;
        let denominator = denominator.trim().parse::<f64>().ok()?;
        if denominator <= 0.0 {
            return None;
        }
        return Some(format!("{:.3}", numerator / denominator));
    }
    trimmed
        .parse::<f64>()
        .ok()
        .filter(|value| *value > 0.0)
        .map(|value| format!("{value:.3}"))
}

fn playurl_video_range_hint(quality: i64, codec: &str) -> Option<String> {
    let codec = codec.to_ascii_lowercase();
    let is_hdr_capable_codec = codec.starts_with("hvc1")
        || codec.starts_with("hev1")
        || codec.starts_with("dvh1")
        || codec.starts_with("dvhe");
    if is_hdr_capable_codec && matches!(quality, 125 | 126) {
        Some("PQ".to_string())
    } else {
        None
    }
}

fn collect_dash_qualities(videos: &[DashVideo]) -> Vec<i64> {
    let mut items = videos.iter().map(|item| item.id).collect::<Vec<_>>();
    items.sort_unstable_by(|a, b| b.cmp(a));
    items.dedup();
    items
}

fn pick_target_quality(requested_qn: i64, accept_quality: &[i64], videos: &[DashVideo]) -> i64 {
    let mut candidates = if accept_quality.is_empty() {
        collect_dash_qualities(videos)
    } else {
        accept_quality.to_vec()
    };
    candidates.sort_unstable_by(|a, b| b.cmp(a));
    candidates.dedup();
    let highest = candidates
        .first()
        .copied()
        .or_else(|| videos.iter().map(|item| item.id).max())
        .unwrap_or(64);
    if requested_qn <= 0 {
        return highest;
    }
    candidates
        .into_iter()
        .find(|item| *item <= requested_qn)
        .unwrap_or(highest)
}

fn pick_video_stream(
    videos: &[DashVideo],
    target_qn: i64,
    codec_preference: &str,
) -> Option<DashVideo> {
    let mut qns = videos.iter().map(|item| item.id).collect::<Vec<_>>();
    qns.sort_unstable_by(|a, b| b.cmp(a));
    qns.dedup();
    let resolved_qns = qns
        .iter()
        .copied()
        .filter(|item| *item <= target_qn)
        .chain(qns.iter().copied().filter(|item| *item > target_qn))
        .collect::<Vec<_>>();

    if is_avc_codec_preference(codec_preference) {
        for qn in resolved_qns.iter().copied() {
            if let Some(video) = videos
                .iter()
                .filter(|item| {
                    item.id == qn && item.codecs.to_ascii_lowercase().starts_with("avc1")
                })
                .max_by_key(|item| item.bandwidth)
            {
                return Some(video.clone());
            }
        }
    }

    let resolved_qn = resolved_qns.first().copied()?;
    videos
        .iter()
        .filter(|item| item.id == resolved_qn)
        .max_by_key(|item| (video_codec_score(&item.codecs), item.bandwidth))
        .cloned()
}

fn is_avc_codec_preference(preference: &str) -> bool {
    matches!(
        preference.to_ascii_lowercase().as_str(),
        "avc" | "h264" | "h.264" | "avc1"
    )
}

/// Map audio stream id to a quality tier for sorting/comparison.
/// Higher score = better quality. B站's ids are NOT monotonically
/// ordered by quality: 30280(192K) > 30251(Hi-Res) numerically,
/// but Hi-Res is higher quality. 100010/100009/100008 mirror upstream
/// PiliPlus's extra audio-quality ids and should sort above Hi-Res when
/// the API returns them.
fn audio_quality_rank(id: i64) -> i32 {
    match id {
        100010 => 800,
        100009 => 700,
        100008 => 600,
        30251 => 500,         // Hi-Res无损
        30250 | 30255 => 400, // 杜比全景声
        30280 => 300,         // 192K
        30232 => 200,         // 132K
        30216 => 100,         // 64K
        _ => 0,
    }
}

fn pick_audio_stream(audio: &[DashAudio]) -> Option<DashAudio> {
    audio
        .iter()
        .max_by_key(|item| {
            (
                audio_quality_rank(item.id),
                audio_codec_score(&item.codecs),
                item.bandwidth,
            )
        })
        .cloned()
}

fn pick_audio_stream_by_quality(audio: &[DashAudio], preferred_id: i64) -> Option<DashAudio> {
    if preferred_id <= 0 {
        return pick_audio_stream(audio);
    }
    if let Some(exact) = audio.iter().find(|a| a.id == preferred_id) {
        return Some(exact.clone());
    }
    let preferred_rank = audio_quality_rank(preferred_id);
    let mut sorted: Vec<&DashAudio> = audio.iter().collect();
    sorted.sort_by(|a, b| audio_quality_rank(b.id).cmp(&audio_quality_rank(a.id)));
    sorted
        .into_iter()
        .find(|a| audio_quality_rank(a.id) <= preferred_rank)
        .or_else(|| audio.iter().min_by_key(|a| audio_quality_rank(a.id)))
        .cloned()
}

fn collect_audio_qualities(audio: &[DashAudio]) -> (Vec<i64>, Vec<String>) {
    let mut ids: Vec<i64> = audio.iter().map(|a| a.id).collect();
    ids.sort_unstable_by(|a, b| audio_quality_rank(*b).cmp(&audio_quality_rank(*a)));
    ids.dedup();
    let labels: Vec<String> = ids.iter().map(|id| audio_quality_label(*id)).collect();
    (ids, labels)
}

fn audio_quality_label(id: i64) -> String {
    match id {
        100010 => "100010".into(),
        100009 => "100009".into(),
        100008 => "100008".into(),
        30251 => "Hi-Res无损".into(),
        30250 | 30255 => "杜比全景声".into(),
        30280 => "192K".into(),
        30232 => "132K".into(),
        30216 => "64K".into(),
        0 => String::new(),
        _ => format!("音质 {id}"),
    }
}

/// Codec preference score for picking the best video stream.
///
/// HEVC / Dolby Vision is always preferred on iOS: Apple Silicon has
/// dedicated hardware decoders and HEVC delivers better quality per bit
/// than H.264 at every resolution. For HDR quality levels (qn >= 125)
/// H.264 additionally cannot carry PQ/HLG transfer characteristics, so
/// picking it would produce an unplayable stream.
///
/// AV1 (`av01.*`) is scored below HEVC: while Apple Silicon decodes AV1
/// in hardware from A17 Pro onwards, AVPlayer's HLS byte-range fMP4
/// path has exhibited intermittent failures with AV1 content; HEVC is
/// the safer default.
fn video_codec_score(codecs: &str) -> i32 {
    if codecs.starts_with("hev1")
        || codecs.starts_with("hvc1")
        || codecs.starts_with("dvh1")
        || codecs.starts_with("dvhe")
    {
        400
    } else if codecs.starts_with("av01") {
        300
    } else if codecs.starts_with("avc1") {
        200
    } else {
        50
    }
}

fn audio_codec_score(codecs: &str) -> i32 {
    if codecs.starts_with("mp4a") {
        200
    } else if codecs.starts_with("ec-3") || codecs.starts_with("ac-3") {
        100
    } else {
        0
    }
}

fn quality_label(qn: i64) -> String {
    match qn {
        127 => "8K".into(),
        126 => "杜比".into(),
        125 => "HDR".into(),
        120 => "4K".into(),
        116 => "1080P60".into(),
        112 => "1080P+".into(),
        80 => "1080P".into(),
        74 => "720P60".into(),
        64 => "720P".into(),
        32 => "480P".into(),
        16 => "360P".into(),
        6 => "240P".into(),
        _ => format!("画质 {qn}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn durl_fallback_preserves_tv_kind_and_web_quality_labels() {
        for (source, kind) in [
            (StreamSource::VideoTV, "tv_durl"),
            (StreamSource::EpisodeTV, "pgc_tv_durl"),
            (StreamSource::Web, "web_durl"),
        ] {
            let response = serde_json::from_str(
                r#"{"quality":80,"accept_quality":[80],
                "dash":{"video":[{"id":80,"baseUrl":""}],"audio":[]},
                "durl":[{"url":"https://a.test/v","backup_url":["https://b.test/v"]}],
                "last_play_time":777}"#,
            )
            .unwrap();
            let play = build_stream(response, source, 80, 0, "auto", "auto").unwrap();
            assert_eq!(play.stream_type, kind);
            assert_eq!(play.url, "https://a.test/v");
            assert_eq!(play.backup_urls, ["https://b.test/v"]);
            assert_eq!(play.last_play_time_ms, 777);
            assert_eq!(
                play.accept_description.is_empty(),
                !matches!(source, StreamSource::Web)
            );
            assert!(play.variants.is_empty());
        }
    }
}
