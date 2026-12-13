//! Native-player transport adapters for personal media servers. Authentication
//! and metadata requests stay on the configured HTTPS server. Stream URLs
//! are session-only and must never be persisted or printed.
use crate::{CoreError, subsonic::{self, RemoteTrack, SubsonicSession}, track_details::{TrackDetails, LyricLine, MAX_ARTWORK, MAX_LYRICS, parse_lrc}};
use serde_json::Value;
use crate::server_browse::{self as browse, BrowseKind, RemoteCollection, RemotePage, PAGE};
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
    async fn jelly_browse(&self, kind: BrowseKind, parent: Option<RemoteCollection>, offset: u32) -> Result<RemotePage,CoreError> {
        let offset = browse::valid_offset(offset)?;
        let start = offset.to_string();
        let limit = PAGE.to_string();
        let mut query = vec![("userId", self.user.as_str()), ("StartIndex",&start), ("Limit",&limit)];
        let mut path = vec!["Items"];
        let effective = match parent.as_ref() {
            Some(p) if !id_valid(&p.id) => return Err(browse::invalid()),
            Some(p) if p.kind == BrowseKind::Artists => {
                query.push(("AlbumArtistIds", &p.id));
                BrowseKind::Albums
            }
            Some(p) if p.kind == BrowseKind::Albums => {
                query.push(("ParentId",&p.id));
                BrowseKind::Songs
            }
            Some(p) if p.kind == BrowseKind::Playlists => {
                path = vec!["Playlists",&p.id,"Items"];
                BrowseKind::Songs
            }
            Some(_) => return Err(browse::invalid()),
            None => kind,
        };
        if path == ["Items"] {
            if parent.is_none() && effective == BrowseKind::Artists { path = vec!["Artists","AlbumArtists"]; }
            else {
                let media = match effective {
                    BrowseKind::Albums => "MusicAlbum", BrowseKind::Artists => "MusicArtist",
                    BrowseKind::Playlists => "Playlist", _ => "Audio",
                };
                query.push(("IncludeItemTypes",media));
            }
            query.push(("Recursive","true"));
            query.push(("SortBy",if parent.as_ref().is_some_and(|p| p.kind==BrowseKind::Albums) {"ParentIndexNumber,IndexNumber,SortName"} else {"SortName"}));
            if effective == BrowseKind::Favorites { query.push(("Filters","IsFavorite")); }
        }
        let result = json(self.jelly_query(&path,&query)?).await?;
        let rows = array(&result,"Items");
        let next = match result["TotalRecordCount"].as_u64() {
            Some(total) if total <= (offset+rows.len()) as u64 => None,
            _ => browse::next(offset,rows.len()),
        };
        if matches!(effective,BrowseKind::Songs|BrowseKind::Favorites) {
            Ok(RemotePage::tracks(rows.iter().take(PAGE).filter_map(jelly_track).collect(),next))
        } else {
            Ok(RemotePage::collections(rows.iter().take(PAGE).filter_map(|item| collection(item,effective,false)).collect(),next))
        }
    }

    async fn plex_browse(&self, kind: BrowseKind, parent: Option<RemoteCollection>, cursor: u32) -> Result<RemotePage,CoreError> {
        let limit = PAGE.to_string();
        // For roots traversing multiple music libraries, high bits encode the
        // section index; low bits encode the offset in that section.
        let (section,offset) = if parent.is_none() && kind != BrowseKind::Playlists {
            ((cursor >> 24) as usize, (cursor & 0xffffff) as usize)
        } else { (0,browse::valid_offset(cursor)?) };
        if section >= 16 || offset > 1_000_000 { return Err(browse::invalid()); }
        let effective = match parent.as_ref() {
            Some(p) if !id_valid(&p.id) => return Err(browse::invalid()),
            Some(p) if p.kind==BrowseKind::Artists => BrowseKind::Albums,
            Some(p) if matches!(p.kind,BrowseKind::Albums|BrowseKind::Playlists) => BrowseKind::Songs,
            Some(_) => return Err(browse::invalid()),
            None => kind,
        };
        let mut paths: Vec<Vec<String>> = Vec::new();
        if let Some(p) = parent.as_ref() {
            paths.push(if p.kind==BrowseKind::Playlists {
                vec!["playlists".into(),p.id.clone(),"items".into()]
            } else { vec!["library".into(),"metadata".into(),p.id.clone(),"children".into()] });
        } else if kind==BrowseKind::Playlists {
            paths.push(vec!["playlists".into()]);
        } else {
            let sections = json(self.plex(&["library","sections"])?).await?;
            for item in array(&sections["MediaContainer"],"Directory").iter().filter(|s|s["type"]=="artist").take(16) {
                let key = text(item,"key");
                if id_valid(&key) { paths.push(vec!["library".into(),"sections".into(),key,"all".into()]); }
            }
        }
        let multi = parent.is_none() && kind != BrowseKind::Playlists;
        for (index,path) in paths.iter().enumerate().skip(section) {
            let offset = if index==section {offset}else{0};
            let start = offset.to_string();
            let mut query = vec![("X-Plex-Container-Start",start.as_str()),("X-Plex-Container-Size",limit.as_str())];
            if multi {
                query.push(("type",match effective { BrowseKind::Albums=>"9",BrowseKind::Artists=>"8",_=>"10" }));
                if kind==BrowseKind::Favorites { query.push(("userRating","10")); }
            } else if kind==BrowseKind::Playlists && parent.is_none() { query.push(("playlistType","audio")); }
            let path:Vec<_> = path.iter().map(String::as_str).collect();
            let result = json(self.plex_query(&path,&query)?).await?;
            let container = &result["MediaContainer"];
            let rows = array(container,"Metadata");
            if rows.is_empty() { continue; }
            let more = match container["totalSize"].as_u64() {
                Some(total) => total > (offset + rows.len()) as u64,
                None => rows.len() >= PAGE,
            };
            let next = if more && offset+PAGE <= 1_000_000 {
                Some(((index as u32)<<24) | ((offset+PAGE) as u32))
            } else if multi && index+1 < paths.len() { Some(((index+1) as u32)<<24) }
            else { None };
            if matches!(effective,BrowseKind::Songs|BrowseKind::Favorites) {
                let mut parts = self.parts.lock().unwrap_or_else(|e| e.into_inner());
                parts.clear();
                let tracks = rows.iter().take(PAGE).filter_map(|item| {
                    let track = plex_track(item)?;
                    if let Some(key) = part_key(item) { parts.insert(track.id.clone(),key.to_owned()); }
                    Some(track)
                }).collect();
                return Ok(RemotePage::tracks(tracks,next));
            }
            return Ok(RemotePage::collections(rows.iter().take(PAGE).filter_map(|item|collection(item,effective,true)).collect(),next));
        }
        Ok(RemotePage::tracks(vec![],None))
    }
    async fn set_favorite(&self, id:&str, saved:bool, plex:bool) -> Result<(),CoreError> {
        if !id_valid(id) { return Err(browse::invalid()); }
        let request = if plex {
            let mut url=endpoint(&self.base,&[":","rate"])?;
            url.query_pairs_mut().extend_pairs([("key",id),("identifier","com.plexapp.plugins.library"),("rating",if saved {"10"}else{"-1"})]);
            self.http.put(url).header("X-Plex-Token",&self.token).header("X-Plex-Client-Identifier",&self.device)
        } else {
            let mut url=endpoint(&self.base,&["UserFavoriteItems",id])?;
            url.query_pairs_mut().append_pair("userId",&self.user);
            self.http.request(if saved {reqwest::Method::POST}else{reqwest::Method::DELETE},url).header("Authorization",self.jelly_header())
        };
        request.send().await.map_err(|_|fail("Could not update server favorite."))?
            .error_for_status().map_err(|_|fail("Server rejected the favorite change."))?;
        Ok(())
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

fn collection(item:&Value, kind:BrowseKind, plex:bool)->Option<RemoteCollection> {
    let expected = match (plex,kind) {
        (true,BrowseKind::Albums)=>"album", (true,BrowseKind::Artists)=>"artist",
        (true,BrowseKind::Playlists)=>"playlist",
        (false,BrowseKind::Albums)=>"MusicAlbum", (false,BrowseKind::Artists)=>"MusicArtist",
        (false,BrowseKind::Playlists)=>"Playlist", _=>return None,
    };
    if item[if plex {"type"}else{"Type"}].as_str().is_some_and(|actual|actual!=expected) { return None; }
    let id = text(item,if plex {"ratingKey"}else{"Id"});
    if !id_valid(&id) { return None; }
    let title = text(item,if plex {"title"}else{"Name"});
    let subtitle = if kind==BrowseKind::Albums {text(item,if plex {"parentTitle"}else{"AlbumArtist"})}else{String::new()};
    Some(RemoteCollection {id,title,subtitle,kind})
}

fn jelly_track(value: &Value) -> Option<RemoteTrack> {
    if !matches!(value["Type"].as_str(), None | Some("Audio")) { return None; }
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
    pub fn browse_library(&self, kind: BrowseKind, parent: Option<RemoteCollection>, cursor: u32) -> Result<RemotePage, CoreError> {
        match &self.backend {
            Backend::Subsonic(s) => s.browse(kind,parent,cursor),
            Backend::Jellyfin(s) => subsonic::runtime()?.block_on(s.jelly_browse(kind,parent,cursor)),
            Backend::Plex(s) => subsonic::runtime()?.block_on(s.plex_browse(kind,parent,cursor)),
        }
    }
    pub fn set_track_favorite(&self, id: String, saved: bool) -> Result<(),CoreError> {
        match &self.backend {
            Backend::Subsonic(s) => s.favorite(&id,saved),
            Backend::Jellyfin(s) => subsonic::runtime()?.block_on(s.set_favorite(&id,saved,false)),
            Backend::Plex(s) => subsonic::runtime()?.block_on(s.set_favorite(&id,saved,true)),
        }
    }
    /// An explicit user-requested offline copy. Signed URLs are kept in memory.
    pub fn download_track(&self, directory: String, track: RemoteTrack) -> Result<crate::LocalTrack, CoreError> {
        let stream=self.stream_url(track.id)?;
        crate::downloads::download(directory,stream,track.title)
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

    #[test]
    fn browse_maps_collection_types_and_rejects_non_audio() {
        let album = collection(&serde_json::json!({"Id":"a1","Name":"Album","AlbumArtist":"Artist","Type":"MusicAlbum"}), BrowseKind::Albums,false).unwrap();
        assert_eq!(album.title,"Album");
        assert_eq!(album.subtitle,"Artist");
        assert!(collection(&serde_json::json!({"Id":"a1","Name":"Movie","Type":"Movie"}), BrowseKind::Albums,false).is_none());
        let artist = collection(&serde_json::json!({"ratingKey":123,"title":"Artist","type":"artist"}), BrowseKind::Artists,true).unwrap();
        assert_eq!(artist.id,"123");
        assert!(jelly_track(&serde_json::json!({"Id":"movie","Type":"Movie"})).is_none());
        assert!(collection(&serde_json::json!({"ratingKey":"../other","title":"Bad"}), BrowseKind::Albums,true).is_none());
    }

    #[test]
    fn jellyfin_browse_and_favorite_request_contract() {
        use std::io::{BufRead,BufReader,Write};
        use std::net::TcpListener;
        use std::time::Duration;
        let listener=TcpListener::bind("127.0.0.1:0").unwrap();
        let addr=listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let server=std::thread::spawn(move || {
            for (method,path,params,body) in [
                ("GET","/Items",vec![("IncludeItemTypes","MusicAlbum"),("StartIndex","0"),("Limit","50")],
                    r#"{"Items":[{"Id":"album1","Name":"Album","Type":"MusicAlbum","AlbumArtist":"Artist"}],"TotalRecordCount":1}"#),
                ("GET","/Items",vec![("ParentId","album1"),("IncludeItemTypes","Audio")],
                    r#"{"Items":[{"Id":"song1","Name":"Song","Type":"Audio","Artists":["Artist"],"Album":"Album","RunTimeTicks":10000000}],"TotalRecordCount":1}"#),
                ("POST","/UserFavoriteItems/song1",vec![("userId","user")], "{}"),
                ("DELETE","/UserFavoriteItems/song1",vec![("userId","user")], "{}"),
            ] {
                let began=std::time::Instant::now();
                let mut socket=loop {
                    match listener.accept() {
                        Ok((socket,_))=>break socket,
                        Err(e) if e.kind()==std::io::ErrorKind::WouldBlock && began.elapsed()<Duration::from_secs(5)=>std::thread::sleep(Duration::from_millis(10)),
                        Err(e)=>panic!("fixture: {e}"),
                    }
                };
                socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut reader=BufReader::new(&mut socket);
                let mut line=String::new();
                reader.read_line(&mut line).unwrap();
                let fields:Vec<_>=line.split_whitespace().collect();
                assert_eq!(fields[0],method);
                let url=Url::parse(&format!("http://localhost{}",fields[1])).unwrap();
                assert_eq!(url.path(),path);
                let query:HashMap<_,_>=url.query_pairs().into_owned().collect();
                for (key,value) in params {assert_eq!(query.get(key).map(String::as_str),Some(value));}
                assert!(!url.as_str().contains("test-secret"));
                let mut authorized=false;
                loop {
                    line.clear();
                    if reader.read_line(&mut line).unwrap()==0 || line=="\r\n" {break;}
                    if line.to_ascii_lowercase().starts_with("authorization:") {authorized=line.contains("test-secret");}
                }
                assert!(authorized);
                drop(reader);
                write!(socket,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",body.len(),body).unwrap();
            }
        });
        // The fixture uses loopback HTTP, but reqwest still initializes its TLS backend.
        // Install explicitly instead of relying on another parallel test to run first.
        let _ = rustls::crypto::ring::default_provider().install_default();
        subsonic::runtime().unwrap().block_on(async {
            let client=HttpServer {base:format!("http://{addr}"),
                http:reqwest::Client::builder().no_proxy().timeout(Duration::from_secs(5)).build().unwrap(),
                token:"test-secret".into(),user:"user".into(),device:"device".into(),parts:Mutex::new(HashMap::new())};
            let albums=client.jelly_browse(BrowseKind::Albums,None,0).await.unwrap();
            assert_eq!(albums.collections.len(),1);
            assert!(albums.next.is_none());
            let tracks=client.jelly_browse(BrowseKind::Albums,Some(albums.collections[0].clone()),0).await.unwrap();
            assert_eq!(tracks.tracks[0].id,"song1");
            assert_eq!(tracks.tracks[0].duration_ms,1000);
            client.set_favorite("song1",true,false).await.unwrap();
            client.set_favorite("song1",false,false).await.unwrap();
        });
        server.join().unwrap();
    }
}
