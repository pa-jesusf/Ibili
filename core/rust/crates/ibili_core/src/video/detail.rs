//! Detail and related video wire models are independent of play URL selection.
use super::null_as_default;
use crate::dto::{
    RelatedVideoItem, UgcSeason, UgcSeasonEpisode, UgcSeasonSection, VideoDescNode, VideoDimension,
    VideoHonor, VideoOwner, VideoPage, VideoStat, VideoView,
};
use crate::error::{CoreError, CoreResult};
use crate::Core;
use serde::Deserialize;
const URL_VIEW_FULL: &str = "https://api.bilibili.com/x/web-interface/wbi/view";
const URL_RELATED: &str = "https://api.bilibili.com/x/web-interface/archive/related";

fn video_lookup_params(aid: i64, bvid: &str) -> CoreResult<Vec<(String, String)>> {
    if !bvid.is_empty() {
        return Ok(vec![("bvid".to_string(), bvid.to_string())]);
    }
    if aid > 0 {
        return Ok(vec![("aid".to_string(), aid.to_string())]);
    }
    Err(CoreError::InvalidArgument("aid and bvid empty".into()))
}

#[derive(Deserialize)]
struct ViewFullRoot {
    #[serde(default)]
    rights: ViewRightsWire,
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    cid: i64,
    #[serde(default)]
    title: String,
    #[serde(default, alias = "pic")]
    cover: String,
    #[serde(default)]
    desc: String,
    #[serde(default, deserialize_with = "null_as_default")]
    desc_v2: Vec<DescV2Wire>,
    #[serde(default)]
    duration: i64,
    #[serde(default)]
    pubdate: i64,
    #[serde(default)]
    ctime: i64,
    #[serde(default)]
    videos: i32,
    #[serde(default)]
    stat: ViewStatWire,
    #[serde(default)]
    owner: ViewOwnerWire,
    #[serde(default, deserialize_with = "null_as_default")]
    pages: Vec<ViewPageWire>,
    #[serde(default, deserialize_with = "null_as_default")]
    honor_reply: HonorReplyWire,
    #[serde(default)]
    ugc_season: Option<UgcSeasonWire>,
    #[serde(default)]
    redirect_url: String,
}

#[derive(Default, Deserialize)]
struct ViewRightsWire {
    #[serde(default)]
    is_stein_gate: i64,
}

#[derive(Default, Deserialize)]
struct ViewStatWire {
    #[serde(default)]
    view: i64,
    #[serde(default)]
    danmaku: i64,
    #[serde(default)]
    reply: i64,
    #[serde(default)]
    favorite: i64,
    #[serde(default)]
    coin: i64,
    #[serde(default)]
    share: i64,
    #[serde(default)]
    like: i64,
}

#[derive(Default, Deserialize)]
struct ViewOwnerWire {
    #[serde(default)]
    mid: i64,
    #[serde(default)]
    name: String,
    #[serde(default)]
    face: String,
}

#[derive(Deserialize)]
struct ViewPageWire {
    #[serde(default)]
    cid: i64,
    #[serde(default)]
    page: i32,
    #[serde(default)]
    part: String,
    #[serde(default)]
    duration: i64,
    #[serde(default)]
    first_frame: String,
    #[serde(default)]
    dimension: Option<ViewDimensionWire>,
}

#[derive(Default, Deserialize)]
struct ViewDimensionWire {
    #[serde(default)]
    width: i64,
    #[serde(default)]
    height: i64,
    #[serde(default)]
    rotate: i64,
}

#[derive(Deserialize)]
struct DescV2Wire {
    #[serde(default, alias = "type")]
    kind: i32,
    #[serde(default)]
    raw_text: String,
    #[serde(default)]
    biz_id: i64,
}

#[derive(Default, Deserialize)]
struct HonorReplyWire {
    #[serde(default, deserialize_with = "null_as_default")]
    honor: Vec<HonorEntryWire>,
}

#[derive(Deserialize)]
struct HonorEntryWire {
    #[serde(default, alias = "type")]
    kind: i32,
    #[serde(default)]
    desc: String,
}

#[derive(Deserialize)]
struct UgcSeasonWire {
    #[serde(default)]
    id: i64,
    #[serde(default)]
    title: String,
    #[serde(default)]
    cover: String,
    #[serde(default)]
    mid: i64,
    #[serde(default)]
    intro: String,
    #[serde(default)]
    ep_count: i32,
    #[serde(default, deserialize_with = "null_as_default")]
    sections: Vec<UgcSectionWire>,
}

#[derive(Deserialize)]
struct UgcSectionWire {
    #[serde(default)]
    id: i64,
    #[serde(default)]
    title: String,
    #[serde(default, deserialize_with = "null_as_default")]
    episodes: Vec<UgcEpisodeWire>,
}

#[derive(Deserialize)]
struct UgcEpisodeWire {
    #[serde(default)]
    id: i64,
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    cid: i64,
    #[serde(default)]
    title: String,
    #[serde(default)]
    arc: UgcEpisodeArcWire,
}

#[derive(Default, Deserialize)]
struct UgcEpisodeArcWire {
    #[serde(default)]
    pic: String,
    #[serde(default)]
    duration: i64,
}

#[derive(Deserialize)]
struct RelatedItemWire {
    #[serde(default)]
    aid: i64,
    #[serde(default)]
    bvid: String,
    #[serde(default)]
    cid: i64,
    #[serde(default)]
    title: String,
    #[serde(default)]
    pic: String,
    #[serde(default)]
    duration: i64,
    #[serde(default)]
    pubdate: i64,
    #[serde(default)]
    owner: ViewOwnerWire,
    #[serde(default)]
    stat: ViewStatWire,
}

impl Core {
    /// Fetch the full video detail used by the player detail page.
    /// Mirrors `VideoHttp.videoIntro` (`/x/web-interface/wbi/view`).
    pub fn video_view_full(&self, aid: i64, bvid: &str) -> CoreResult<VideoView> {
        let mut detail = self.video_overview(aid, bvid)?;
        detail.tags = self.video_tags(detail.aid).unwrap_or_default();
        Ok(detail)
    }

    /// Resolving a link or rendering the first screen only needs the view response.
    pub fn video_overview(&self, aid: i64, bvid: &str) -> CoreResult<VideoView> {
        let key = self.http.wbi_key()?;
        let params = video_lookup_params(aid, bvid)?;
        let raw: ViewFullRoot = self.http.get_signed_web(URL_VIEW_FULL, params, &key)?;
        Ok(map_view_full(raw, Vec::new()))
    }

    /// Optional enrichment, fetched only after resolving a canonical aid.
    pub fn video_tags(&self, aid: i64) -> CoreResult<Vec<String>> {
        const URL_TAG: &str = "https://api.bilibili.com/x/tag/archive/tags";
        if aid <= 0 {
            return Ok(Vec::new());
        }
        #[derive(Deserialize)]
        struct TagItem {
            #[serde(default)]
            tag_name: String,
        }
        let items: Vec<TagItem> = self
            .http
            .get_web(URL_TAG, &[("aid".to_string(), aid.to_string())])?;
        Ok(items
            .into_iter()
            .map(|t| t.tag_name)
            .filter(|s| !s.is_empty())
            .collect())
    }

    /// Mirrors `Api.relatedList` — list of related videos shown on the
    /// detail page "相关视频" tab.
    pub fn video_related(&self, aid: i64, bvid: &str) -> CoreResult<Vec<RelatedVideoItem>> {
        let params = video_lookup_params(aid, bvid)?;
        let raw: Vec<RelatedItemWire> = self.http.get_web(URL_RELATED, &params)?;
        Ok(raw.into_iter().map(map_related_item).collect())
    }
}

fn map_view_full(r: ViewFullRoot, tags: Vec<String>) -> VideoView {
    VideoView {
        is_interactive: r.rights.is_stein_gate == 1,
        aid: r.aid,
        bvid: r.bvid,
        cid: r.cid,
        title: r.title,
        cover: r.cover,
        desc: r.desc,
        desc_v2: r
            .desc_v2
            .into_iter()
            .map(|n| VideoDescNode {
                kind: n.kind,
                raw_text: n.raw_text,
                biz_id: n.biz_id,
            })
            .collect(),
        duration_sec: r.duration,
        pubdate: r.pubdate,
        ctime: r.ctime,
        videos: r.videos,
        stat: VideoStat {
            view: r.stat.view,
            danmaku: r.stat.danmaku,
            reply: r.stat.reply,
            favorite: r.stat.favorite,
            coin: r.stat.coin,
            share: r.stat.share,
            like: r.stat.like,
        },
        owner: VideoOwner {
            mid: r.owner.mid,
            name: r.owner.name,
            face: r.owner.face,
        },
        pages: r.pages.into_iter().map(video_page_from_wire).collect(),
        tags,
        honor: r
            .honor_reply
            .honor
            .into_iter()
            .map(|h| VideoHonor {
                kind: h.kind,
                desc: h.desc,
            })
            .collect(),
        ugc_season: r.ugc_season.map(|s| UgcSeason {
            id: s.id,
            title: s.title,
            cover: s.cover,
            mid: s.mid,
            intro: s.intro,
            ep_count: s.ep_count,
            sections: s
                .sections
                .into_iter()
                .map(|sec| UgcSeasonSection {
                    id: sec.id,
                    title: sec.title,
                    episodes: sec
                        .episodes
                        .into_iter()
                        .map(|ep| UgcSeasonEpisode {
                            id: ep.id,
                            aid: ep.aid,
                            bvid: ep.bvid,
                            cid: ep.cid,
                            title: ep.title,
                            cover: ep.arc.pic,
                            duration_sec: ep.arc.duration,
                        })
                        .collect(),
                })
                .collect(),
        }),
        redirect_url: r.redirect_url,
    }
}

fn video_page_from_wire(page: ViewPageWire) -> VideoPage {
    let dimension = page.dimension.and_then(|dimension| {
        let (width, height) = if dimension.rotate == 1 {
            (dimension.height, dimension.width)
        } else {
            (dimension.width, dimension.height)
        };
        (width > 0 && height > 0).then_some(VideoDimension { width, height })
    });
    VideoPage {
        cid: page.cid,
        page: page.page,
        part: page.part,
        duration_sec: page.duration,
        first_frame: page.first_frame,
        dimension,
    }
}

fn map_related_item(r: RelatedItemWire) -> RelatedVideoItem {
    RelatedVideoItem {
        aid: r.aid,
        bvid: r.bvid,
        cid: r.cid,
        title: r.title,
        cover: r.pic,
        author: r.owner.name,
        face: r.owner.face,
        mid: r.owner.mid,
        duration_sec: r.duration,
        play: r.stat.view,
        danmaku: r.stat.danmaku,
        pubdate: r.pubdate,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn video_page_preserves_title_and_normalizes_rotated_dimension() {
        let wire: ViewPageWire = serde_json::from_str(
            r#"{
                "cid": 123,
                "page": 2,
                "part": "竖屏片段",
                "duration": 42,
                "dimension": { "width": 1920, "height": 1080, "rotate": 1 }
            }"#,
        )
        .expect("video page should deserialize");

        let page = video_page_from_wire(wire);
        assert_eq!(page.part, "竖屏片段");
        assert_eq!(
            page.dimension,
            Some(VideoDimension {
                width: 1080,
                height: 1920,
            })
        );
    }
}
