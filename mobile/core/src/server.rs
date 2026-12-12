//! Native-player transport adapters for personal media servers. Authentication
//! and metadata requests stay on the configured HTTPS server. Stream URLs
//! are session-only and must never be persisted or printed.
use crate::{CoreError, subsonic::{self, RemoteTrack, SubsonicSession}, track_details::{TrackDetails, LyricLine, MAX_ARTWORK, MAX_LYRICS, parse_lrc}};
use serde_json::Value;
use std::sync::{Arc, Mutex};
use std::collections::HashMap;
use url::Url;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum ServerKind { Subsonic, Jellyfin, Plex }

#[derive(uniffi::Object)]
pub struct ServerSession { backend: Backend }

enum Backend {
    Subsonic(Arc<SubsonicSession>),
    Jellyfin(HttpServer),
    Plex(HttpServer),
}

struct HttpServer {
    base: String,
    http: reqwest::Client,
    token: String,
    user: String,
    device: String,
    parts: Mutex<HashMap<String, String>>,
}

fn fail(detail: &str) -> CoreError { CoreError::Network { detail: detail.into() } }
fn text(value: &Value, key: &str) -> String {
    match &value[key] { Value::String(s) => s.clone(), Value::Number(n) => n.to_string(), _ => String::new() }
}
fn array<'a>(value: &'a Value, key: &str) -> &'a [Value] { value[key].as_array().map(Vec::as_slice).unwrap_or_default() }

fn id_valid(id: &str) -> bool {
    !id.is_empty() && id.len() <= 256 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn valid_token(token: &str) -> bool {
    !token.is_empty() && token.len() <= 4096 && token.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.~+/=".contains(&b))
}

fn endpoint(base: &str, segments: &[&str]) -> Result<Url, CoreError> {
    let mut url = Url::parse(base).map_err(|_| fail("Invalid server URL."))?;
    {
        let mut path = url.path_segments_mut().map_err(|_| fail("Invalid server URL."))?;
        path.pop_if_empty();
        for segment in segments {
            if segment.is_empty() || *segment == "." || *segment == ".." { return Err(fail("Invalid media path.")); }
            path.push(segment);
        }
    }
    Ok(url)
}

async fn bytes(request: reqwest::RequestBuilder, limit: usize) -> Result<Vec<u8>, CoreError> {
    let mut response = request.send().await.map_err(|_| fail("Server request failed."))?
        .error_for_status().map_err(|_| fail("Server rejected the request."))?;
    if response.content_length().is_some_and(|n| n > limit as u64) { return Err(fail("Server response is too large.")); }
    let mut data = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| fail("Server response failed."))? {
        if chunk.len() > limit.saturating_sub(data.len()) { return Err(fail("Server response is too large.")); }
        data.extend_from_slice(&chunk);
    }
    Ok(data)
}
async fn json(request: reqwest::RequestBuilder) -> Result<Value, CoreError> {
    serde_json::from_slice(&bytes(request, 8 * 1024 * 1024).await?).map_err(|_| fail("Invalid server response."))
}

impl HttpServer {
    fn jelly_header(&self) -> String {
        let prefix = format!("MediaBrowser Client=\"Sonora Mobile\", Device=\"Mobile\", DeviceId=\"{}\", Version=\"0.1.0\"", self.device);
        if self.token.is_empty() { prefix } else { format!("{prefix}, Token=\"{}\"", self.token) }
    }
    fn jelly(&self, path: &[&str]) -> Result<reqwest::RequestBuilder, CoreError> {
        self.jelly_query(path, &[])
    }
    fn jelly_query(&self, path: &[&str], query: &[(&str, &str)]) -> Result<reqwest::RequestBuilder, CoreError> {
        let mut url = endpoint(&self.base, path)?;
        if !query.is_empty() { url.query_pairs_mut().extend_pairs(query.iter().copied()); }
        Ok(self.http.get(url).header("Authorization", self.jelly_header()))
    }
    fn plex(&self, path: &[&str]) -> Result<reqwest::RequestBuilder, CoreError> {
        self.plex_query(path, &[])
    }
    fn plex_query(&self, path: &[&str], query: &[(&str, &str)]) -> Result<reqwest::RequestBuilder, CoreError> {
        let mut url = endpoint(&self.base, path)?;
        if !query.is_empty() { url.query_pairs_mut().extend_pairs(query.iter().copied()); }
        Ok(self.http.get(url).header("Accept", "application/json")
            .header("X-Plex-Token", &self.token).header("X-Plex-Client-Identifier", &self.device))
    }
    async fn jelly_search(&self, query: &str) -> Result<Vec<RemoteTrack>, CoreError> {
        let result = json(self.jelly_query(&["Items"], &[("userId", self.user.as_str()), ("Recursive","true"),
            ("IncludeItemTypes","Audio"), ("SearchTerm",query), ("Limit","50")])?).await?;
        Ok(array(&result, "Items").iter().filter_map(jelly_track).collect())
    }
    async fn plex_search(&self, query: &str) -> Result<Vec<RemoteTrack>, CoreError> {
        let sections = json(self.plex(&["library","sections"])?).await?;
        let mut tracks = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut parts = HashMap::new();
        for section in array(&sections["MediaContainer"], "Directory").iter().filter(|s| s["type"] == "artist").take(16) {
            let key = text(section,"key");
            if !id_valid(&key) { continue; }
            let remaining = (50_usize - tracks.len()).to_string();
            let result = json(self.plex_query(&["library","sections",&key,"search"],
                &[("type","10"),("query",query),("X-Plex-Container-Start","0"),("X-Plex-Container-Size",&remaining)])?).await?;
            for item in array(&result["MediaContainer"],"Metadata") {
                let Some(track) = plex_track(item) else { continue; };
                if seen.insert(track.id.clone()) {
                    if let Some(key) = part_key(item) { parts.insert(track.id.clone(), key.to_owned()); }
                    tracks.push(track);
                }
                if tracks.len() == 50 { break; }
            }
            if tracks.len() == 50 { break; }
        }
        *self.parts.lock().unwrap_or_else(|e| e.into_inner()) = parts;
        Ok(tracks)
    }
    fn jelly_stream(&self, id: &str) -> Result<String, CoreError> {
        if !id_valid(id) { return Err(fail("Invalid track.")); }
        let mut url = endpoint(&self.base, &["Audio",id,"stream.mp3"])?;
        url.query_pairs_mut().append_pair("audioCodec","mp3").append_pair("ApiKey",&self.token)
            .append_pair("userId",&self.user).append_pair("deviceId",&self.device);
        Ok(url.to_string())
    }
    async fn plex_stream(&self, id: &str) -> Result<String, CoreError> {
        if !id_valid(id) { return Err(fail("Invalid track.")); }
        let cached = self.parts.lock().unwrap_or_else(|e| e.into_inner()).get(id).cloned();
        let key = if let Some(key) = cached { key } else {
            let result = json(self.plex(&["library","metadata",id])?).await?;
            let track = array(&result["MediaContainer"],"Metadata").iter().find(|track| matches!(track["type"].as_str(), None | Some("track")) && text(track,"ratingKey") == id)
                .ok_or_else(|| fail("Track not found."))?;
            part_key(track).ok_or_else(|| fail("No playable audio file."))?.to_owned()
        };
        let segments = plex_part(&key).ok_or_else(|| fail("Invalid media path."))?;
        let mut url = endpoint(&self.base,&segments)?;
        url.query_pairs_mut().append_pair("X-Plex-Token",&self.token);
        Ok(url.to_string())
    }
    async fn jelly_details(&self, track: RemoteTrack) -> TrackDetails {
        let artwork = if let Some(id) = track.cover_id.filter(|id| id_valid(id)) {
            match self.jelly_query(&["Items",&id,"Images","Primary"], &[("maxWidth","768"),("maxHeight","768")]) {
                Ok(request) => bytes(request, MAX_ARTWORK).await.unwrap_or_default(),
                Err(_) => Vec::new(),
            }
        } else { Vec::new() };
        let mut details = TrackDetails { artwork, synced: Vec::new(), plain: String::new() };
        if let Ok(request) = self.jelly(&["Audio",&track.id,"Lyrics"]) {
            if let Ok(result) = json(request).await {
                let offset = result["Metadata"]["Offset"].as_i64().unwrap_or(0);
                let mut total = 0;
                for line in array(&result,"Lyrics").iter().take(10_000) {
                    let value = text(line,"Text");
                    total += value.len() + 1;
                    if total > MAX_LYRICS { break; }
                    if let Some(ticks) = line["Start"].as_u64() {
                        details.synced.push(LyricLine { start_ms: (if offset >= 0 { ticks.saturating_sub(offset as u64) } else { ticks.saturating_add(offset.unsigned_abs()) }) / 10_000, text: value });
                    } else {
                        details.plain.push_str(&value);
                        details.plain.push('\n');
                    }
                }
                details.synced.sort_by_key(|l| l.start_ms);
                if !details.synced.is_empty() { details.plain.clear(); }
                else { details.synced = parse_lrc(&details.plain); if !details.synced.is_empty() { details.plain.clear(); } }
            }
        }
        details
    }
    async fn plex_details(&self, track: RemoteTrack) -> TrackDetails {
        let artwork = if id_valid(&track.id) {
            match self.plex(&["library","metadata",&track.id,"thumb"]) {
                Ok(request) => bytes(request,MAX_ARTWORK).await.unwrap_or_default(),
                Err(_) => Vec::new(),
            }
        } else { Vec::new() };
        TrackDetails { artwork, synced: Vec::new(), plain: String::new() }
    }
}

// Only the server's conventional library part path is allowed. Reject external
// origins, query strings, traversal and encoded separators before appending a token.
fn part_key(item: &Value) -> Option<&str> {
    array(item,"Media").iter().flat_map(|media| array(media,"Part"))
        .filter_map(|part| part["key"].as_str()).find(|key| plex_part(key).is_some())
}

fn plex_part(key: &str) -> Option<Vec<&str>> {
    let parts: Vec<_> = key.strip_prefix('/')?.split('/').collect();
    if parts.len() < 4 || parts.len() > 8 || parts[0] != "library" || parts[1] != "parts" ||
        !parts[2..].iter().all(|p| !p.is_empty() && *p != "." && *p != ".."
            && p.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))) { return None; }
    Some(parts)
}

fn jelly_track(value: &Value) -> Option<RemoteTrack> {
    let id = text(value,"Id");
    if !id_valid(&id) { return None; }
    let artist = array(value,"Artists").iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", ");
    let cover = text(value,"AlbumId");
    Some(RemoteTrack { id: id.clone(), title: text(value,"Name"), artist: if artist.is_empty() { text(value,"AlbumArtist") } else { artist },
        album: text(value,"Album"), duration_ms: value["RunTimeTicks"].as_u64().unwrap_or(0) / 10_000,
        cover_id: Some(if id_valid(&cover) { cover } else { id }) })
}
fn plex_track(value: &Value) -> Option<RemoteTrack> {
    let id = text(value,"ratingKey");
    if !matches!(value["type"].as_str(), None | Some("track")) || !id_valid(&id) { return None; }
    let artist = text(value,"originalTitle");
    Some(RemoteTrack { id: id.clone(), title: text(value,"title"), artist: if artist.is_empty() { text(value,"grandparentTitle") } else { artist },
        album: text(value,"parentTitle"), duration_ms: value["duration"].as_u64().unwrap_or(0), cover_id: Some(id) })
}

#[uniffi::export]
pub fn connect_server(kind: ServerKind, server: String, username: String, password: String) -> Result<Arc<ServerSession>, CoreError> {
    if kind == ServerKind::Subsonic {
        return Ok(Arc::new(ServerSession { backend: Backend::Subsonic(subsonic::connect_subsonic(server,username,password)?) }));
    }
    let base = subsonic::normalize_server(&server)?;
    subsonic::runtime()?.block_on(async {
        let mut client = HttpServer { base, http: subsonic::secure_http()?, token: String::new(), user: String::new(),
            device: format!("sonora-mobile-{:016x}",fastrand::u64(..)), parts: Mutex::new(HashMap::new()) };
        let backend = match kind {
            ServerKind::Jellyfin => {
                if username.trim().is_empty() || password.is_empty() { return Err(fail("Enter a username and password.")); }
                let payload = serde_json::json!({"Username": username, "Pw": password}).to_string();
                let answer = json(client.http.post(endpoint(&client.base,&["Users","AuthenticateByName"])?)
                    .header("Authorization",client.jelly_header()).header("Content-Type","application/json").body(payload)).await?;
                client.token = text(&answer,"AccessToken");
                client.user = text(&answer["User"],"Id");
                if !valid_token(&client.token) || !id_valid(&client.user) { return Err(fail("Invalid authentication response.")); }
                Backend::Jellyfin(client)
            }
            ServerKind::Plex => {
                if !valid_token(&password) { return Err(fail("Enter a valid Plex access token.")); }
                client.token = password;
                let _ = json(client.plex(&["library","sections"])?).await?;
                Backend::Plex(client)
            }
            ServerKind::Subsonic => unreachable!(),
        };
        Ok(Arc::new(ServerSession { backend }))
    })
}

#[uniffi::export]
impl ServerSession {
    pub fn search(&self, query: String) -> Result<Vec<RemoteTrack>, CoreError> {
        let query = query.trim();
        if query.is_empty() { return Ok(Vec::new()); }
        match &self.backend {
            Backend::Subsonic(s) => s.search(query.into()),
            Backend::Jellyfin(s) => subsonic::runtime()?.block_on(s.jelly_search(query)),
            Backend::Plex(s) => subsonic::runtime()?.block_on(s.plex_search(query)),
        }
    }
    pub fn stream_url(&self, id: String) -> Result<String, CoreError> {
        match &self.backend {
            Backend::Subsonic(s) => s.stream_url(id),
            Backend::Jellyfin(s) => s.jelly_stream(&id),
            Backend::Plex(s) => subsonic::runtime()?.block_on(s.plex_stream(&id)),
        }
    }
    pub fn track_details(&self, track: RemoteTrack) -> Result<TrackDetails, CoreError> {
        match &self.backend {
            Backend::Subsonic(s) => s.track_details(track),
            Backend::Jellyfin(s) => Ok(subsonic::runtime()?.block_on(s.jelly_details(track))),
            Backend::Plex(s) => Ok(subsonic::runtime()?.block_on(s.plex_details(track))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn paths_remain_on_configured_server() {
        assert_eq!(endpoint("https://example.com/jellyfin",&["Audio","track","stream.mp3"]).unwrap().as_str(),
            "https://example.com/jellyfin/Audio/track/stream.mp3");
        assert!(plex_part("/library/parts/123/456/file.flac").is_some());
        for key in ["https://evil.example/library/parts/1/file","//evil.example/a","/library/parts/../file","/library/parts/1/%2f","/library/parts/1/file?token=1"] {
            assert!(plex_part(key).is_none());
        }
        assert!(!valid_token("a\"b"));
    }
    #[test]
    fn map_native_server_tracks() {
        let jelly = jelly_track(&serde_json::json!({"Id":"abc","Name":"Song","Artists":["A","B"],"Album":"Album","RunTimeTicks":120000000,"AlbumId":"album"})).unwrap();
        assert_eq!(jelly.artist,"A, B");
        assert_eq!(jelly.duration_ms,12000);
        assert_eq!(jelly.cover_id.as_deref(),Some("album"));
        let plex = plex_track(&serde_json::json!({"type":"track","ratingKey":"123","title":"Song","grandparentTitle":"Artist","duration":12000})).unwrap();
        assert_eq!(plex.artist,"Artist");
        assert_eq!(plex.duration_ms,12000);
        assert!(plex_track(&serde_json::json!({"type":"movie","ratingKey":"123"})).is_none());
    }

    #[test]
    fn requests_encode_parameters_and_keep_tokens_on_server() {
        subsonic::runtime().unwrap().block_on(async {
            let client = HttpServer {
                base: "https://music.example.com/server".into(),
                http: subsonic::secure_http().unwrap(),
                token: "example-token".into(), user: "user".into(), device: "test-device".into(),
                parts: Mutex::new(HashMap::from([("123".into(), "/library/parts/123/456/file.flac".into())])),
            };
            let req = client.jelly_query(&["Items"], &[("SearchTerm","a & b")]).unwrap().build().unwrap();
            assert_eq!(req.url().host_str(), Some("music.example.com"));
            assert_eq!(req.url().path(), "/server/Items");
            assert_eq!(req.url().query_pairs().find(|(k,_)| k=="SearchTerm").unwrap().1, "a & b");
            assert!(!req.url().as_str().contains("example-token"));
            assert!(req.headers()["Authorization"].to_str().unwrap().contains("example-token"));
            let url = Url::parse(&client.jelly_stream("track").unwrap()).unwrap();
            assert_eq!(url.path(), "/server/Audio/track/stream.mp3");
            assert_eq!(url.query_pairs().find(|(k,_)| k=="ApiKey").unwrap().1, "example-token");
            assert!(client.jelly_stream("../other").is_err());
            let request = client.plex_query(&["library","sections","1","search"], &[("query","a/b")]).unwrap().build().unwrap();
            assert_eq!(request.headers()["X-Plex-Token"].to_str().unwrap(), "example-token");
            assert!(!request.url().as_str().contains("example-token"));
            let url = Url::parse(&client.plex_stream("123").await.unwrap()).unwrap();
            assert_eq!(url.host_str(),Some("music.example.com"));
            assert_eq!(url.path(),"/server/library/parts/123/456/file.flac");
            assert_eq!(url.query_pairs().find(|(k,_)| k=="X-Plex-Token").unwrap().1,"example-token");
        });
    }
}
