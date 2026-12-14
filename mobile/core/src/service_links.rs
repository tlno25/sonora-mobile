//! Public provider URLs, without extracting protected streams or credentials.
use crate::{CoreError, subsonic};
use url::Url;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum PublicProvider { Youtube, Spotify }

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ServiceLink {
    pub provider: PublicProvider,
    pub id: String,
    pub kind: String,
    pub title: String,
    pub subtitle: String,
    pub canonical_url: String,
    pub embed_url: String,
    pub artwork_url: Option<String>,
}

fn invalid() -> CoreError { CoreError::Network { detail: "Enter a supported YouTube or Spotify link.".into() } }
fn video_id(id: &str) -> bool {
    id.len() == 11 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn playlist_id(id: &str) -> bool {
    (10..=128).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn spotify_id(id: &str) -> bool { id.len() == 22 && id.bytes().all(|b| b.is_ascii_alphanumeric()) }

fn youtube(id: &str, title: String, subtitle: String) -> ServiceLink {
    ServiceLink { provider: PublicProvider::Youtube, id: id.into(), kind: "video".into(), title, subtitle, artwork_url: None,
        canonical_url: format!("https://www.youtube.com/watch?v={id}"),
        embed_url: format!("https://www.youtube.com/embed/{id}?playsinline=1&controls=1") }
}
fn youtube_playlist(id: &str, title: String, subtitle: String) -> ServiceLink {
    ServiceLink { provider: PublicProvider::Youtube, id: id.into(), kind: "playlist".into(), title, subtitle, artwork_url: None,
        canonical_url: format!("https://www.youtube.com/playlist?list={id}"),
        embed_url: format!("https://www.youtube.com/embed?listType=playlist&list={id}&playsinline=1&controls=1") }
}
fn spotify(kind: &str, id: &str) -> ServiceLink {
    ServiceLink { provider: PublicProvider::Spotify, id: id.into(), kind: kind.into(),
        title: format!("Spotify {kind}"), subtitle: String::new(), artwork_url: None,
        canonical_url: format!("https://open.spotify.com/{kind}/{id}"),
        embed_url: format!("https://open.spotify.com/embed/{kind}/{id}") }
}

#[uniffi::export]
pub fn parse_service_link(input: String) -> Result<ServiceLink, CoreError> {
    let raw = input.trim();
    if raw.len() > 2048 { return Err(invalid()); }
    if let Some(uri) = raw.strip_prefix("spotify:") {
        let (kind,id) = uri.split_once(':').ok_or_else(invalid)?;
        if matches!(kind,"track"|"album"|"playlist"|"episode"|"show"|"artist") && spotify_id(id) {
            return Ok(spotify(kind,id));
        }
        return Err(invalid());
    }
    let url = Url::parse(raw).map_err(|_| invalid())?;
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() || url.port().is_some() {
        return Err(invalid());
    }
    let parts: Vec<_> = url.path_segments().ok_or_else(invalid)?.filter(|s| !s.is_empty()).collect();
    match url.host_str() {
        Some("youtube.com"|"www.youtube.com"|"m.youtube.com"|"music.youtube.com") => {
            if parts == ["playlist"] || parts == ["embed","videoseries"] || parts == ["embed"] {
                let id = url.query_pairs().find(|(key,_)| key == "list").map(|(_,v)| v.into_owned())
                    .filter(|id| playlist_id(id)).ok_or_else(invalid)?;
                return Ok(youtube_playlist(&id,"YouTube playlist".into(),String::new()));
            }
            let id = if parts == ["watch"] {
                url.query_pairs().find(|(key,_)| key == "v").map(|(_,v)| v.into_owned())
            } else if parts.len() == 2 && matches!(parts[0],"shorts"|"embed"|"live") {
                Some(parts[1].to_owned())
            } else { None }.filter(|id| video_id(id)).ok_or_else(invalid)?;
            Ok(youtube(&id,"YouTube".into(),String::new()))
        }
        Some("youtu.be") if parts.len() == 1 && video_id(parts[0]) => Ok(youtube(parts[0],"YouTube".into(),String::new())),
        Some("open.spotify.com") => {
            let parts = if parts.first().is_some_and(|s| s.starts_with("intl-") || *s == "embed") { &parts[1..] } else { &parts[..] };
            if parts.len() != 2 || !matches!(parts[0],"track"|"album"|"playlist"|"episode"|"show"|"artist") || !spotify_id(parts[1]) { return Err(invalid()); }
            Ok(spotify(parts[0],parts[1]))
        }
        _ => Err(invalid())
    }
}

/// Optional official YouTube Data API search. The caller supplies their own
/// restricted API key. Only the official endpoint receives it; no storage.
#[uniffi::export]
pub fn search_youtube(query: String, api_key: String) -> Result<Vec<ServiceLink>, CoreError> {
    search_youtube_kind(query,api_key,false)
}

#[uniffi::export]
pub fn search_youtube_playlists(query: String, api_key: String) -> Result<Vec<ServiceLink>, CoreError> {
    search_youtube_kind(query,api_key,true)
}

fn search_youtube_kind(query: String, api_key: String, playlists: bool) -> Result<Vec<ServiceLink>, CoreError> {
    let query = query.trim();
    if query.is_empty() { return Ok(Vec::new()); }
    if query.len() > 500 || api_key.is_empty() || api_key.len() > 200
        || !api_key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
        return Err(CoreError::Network { detail: "Enter a valid YouTube Data API key and search query.".into() });
    }
    subsonic::runtime()?.block_on(async {
        let mut url = Url::parse("https://www.googleapis.com/youtube/v3/search").map_err(|_| invalid())?;
        {
            let mut params=url.query_pairs_mut();
            params.append_pair("part","snippet").append_pair("type",if playlists {"playlist"}else{"video"})
                .append_pair("maxResults","25").append_pair("q",query);
            if !playlists {params.append_pair("videoEmbeddable","true");}
        }
        let mut response = subsonic::secure_http()?.get(url).header("X-Goog-Api-Key",api_key).send().await
            .map_err(|_| CoreError::Network { detail: "YouTube search failed.".into() })?
            .error_for_status().map_err(|_| CoreError::Network { detail: "YouTube rejected the request. Check the API key and quota.".into() })?;
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| invalid())? {
            if chunk.len() > (2*1024*1024_usize).saturating_sub(data.len()) { return Err(invalid()); }
            data.extend_from_slice(&chunk);
        }
        let value: serde_json::Value = serde_json::from_slice(&data).map_err(|_| invalid())?;
        let result = value["items"].as_array().into_iter().flatten().filter_map(|item| {
            let title = item["snippet"]["title"].as_str().unwrap_or("YouTube").to_owned();
            let subtitle = item["snippet"]["channelTitle"].as_str().unwrap_or_default().to_owned();
            if playlists {
                let id=item["id"]["playlistId"].as_str().filter(|id| playlist_id(id))?;
                Some(youtube_playlist(id,title,subtitle))
            } else {
                let id=item["id"]["videoId"].as_str().filter(|id| video_id(id))?;
                Some(youtube(id,title,subtitle))
            }
        }).collect();
        Ok(result)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn canonical_links_strip_tracking_and_reject_foreign_origins() {
        let link = parse_service_link("https://youtu.be/dQw4w9WgXcQ?si=tracking".into()).unwrap();
        assert_eq!(link.id,"dQw4w9WgXcQ");
        assert!(!link.embed_url.contains("tracking"));
        let playlist = parse_service_link("https://music.youtube.com/playlist?list=PL0123456789abcdef&si=tracking".into()).unwrap();
        assert_eq!(playlist.kind,"playlist");
        assert!(playlist.embed_url.contains("list=PL0123456789abcdef"));
        assert!(!playlist.embed_url.contains("tracking"));
        assert!(parse_service_link("https://youtube.com/playlist?list=bad%26list%3Dother".into()).is_err());
        let link = parse_service_link("spotify:track:0123456789012345678901".into()).unwrap();
        assert_eq!(link.canonical_url,"https://open.spotify.com/track/0123456789012345678901");
        for input in ["https://youtube.com.evil.example/watch?v=dQw4w9WgXcQ","https://user@youtube.com/watch?v=dQw4w9WgXcQ","http://youtu.be/dQw4w9WgXcQ","https://open.spotify.com/track/../../example","javascript:alert(1)"] {
            assert!(parse_service_link(input.into()).is_err());
        }
    }
}
