//! The mobile transport uses the same OpenSubsonic protocol implementation as the desktop.
//! A session lives in memory only. Never expose credentials or signed URLs in error messages.
use crate::CoreError;
use crate::track_details::{LyricLine, TrackDetails, MAX_ARTWORK, MAX_LYRICS, parse_lrc};
use opensubsonic::data::StructuredLyrics;
use opensubsonic::{Auth, Client, Search3Options, StreamOptions, AlbumListOptions};
use opensubsonic::api::lists::AlbumListType;
use crate::server_browse::{self as browse, BrowseKind, RemoteCollection, RemotePage, PAGE};
use opensubsonic::data::{Child, AlbumId3};
use std::sync::{Arc, OnceLock};
use std::time::Duration;
use tokio::runtime::Runtime;
use url::Url;

#[derive(Clone, uniffi::Record)]
pub struct RemoteTrack {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub duration_ms: u64,
    pub cover_id: Option<String>,
}

#[derive(uniffi::Object)]
pub struct SubsonicSession {
    client: Client,
}

fn network(detail: &str) -> CoreError {
    CoreError::Network { detail: detail.to_owned() }
}

pub(crate) fn normalize_server(raw: &str) -> Result<String, CoreError> {
    let value = Url::parse(raw.trim()).map_err(|_| network("Enter a valid HTTPS server address."))?;
    if value.scheme() != "https" || value.host_str().is_none() || !value.username().is_empty()
        || value.password().is_some() || value.query().is_some() || value.fragment().is_some()
    {
        return Err(network("Use an HTTPS server address without credentials, a query or a fragment."));
    }
    Ok(value.as_str().trim_end_matches('/').to_owned())
}

pub(crate) fn runtime() -> Result<&'static Runtime, CoreError> {
    static RUNTIME: OnceLock<Result<Runtime, std::io::Error>> = OnceLock::new();
    RUNTIME.get_or_init(|| tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build())
        .as_ref().map_err(|_| network("Unable to initialize the network runtime."))
}

pub(crate) fn secure_http() -> Result<reqwest::Client, CoreError> {
    secure_http_with_timeout(Duration::from_secs(15))
}

pub(crate) fn secure_http_with_timeout(timeout: Duration) -> Result<reqwest::Client, CoreError> {
    // Use public WebPKI roots instead of depending on an Android Java TLS verifier from Rust.
    // Keep verification enabled and refuse cross-origin and insecure redirects.
    let _ = rustls::crypto::ring::default_provider().install_default();
    let tls = rustls::ClientConfig::builder()
        .with_root_certificates(rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned()))
        .with_no_client_auth();
    reqwest::Client::builder()
        .tls_backend_preconfigured(tls)
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .referer(false)
        .timeout(timeout)
        .build().map_err(|_| network("Unable to initialize secure networking."))
}

fn protocol_client(server: &str, username: String, password: String) -> Result<Client, CoreError> {
    let http = secure_http()?;
    Client::new(server, Auth::token(username, password))
        .map(|client| client.with_client_name("sonora-mobile").with_http_client(http))
        .map_err(|_| network("Invalid server address."))
}

#[uniffi::export]
pub fn connect_subsonic(server: String, username: String, password: String) -> Result<Arc<SubsonicSession>, CoreError> {
    let server = normalize_server(&server)?;
    if username.trim().is_empty() || password.is_empty() {
        return Err(network("Enter a username and password."));
    }
    runtime()?.block_on(async {
        let client = protocol_client(&server, username, password)?;
        client.ping().await.map_err(|_| network("Could not connect. Check the address, certificate and credentials."))?;
        Ok(Arc::new(SubsonicSession { client }))
    })
}

#[uniffi::export]
impl SubsonicSession {
    pub fn search(&self, query: String) -> Result<Vec<RemoteTrack>, CoreError> {
        let query = query.trim();
        if query.is_empty() { return Ok(Vec::new()); }
        let found = runtime()?.block_on(self.client.search3(query,
            &Search3Options::new().song_count(50).artist_count(0).album_count(0)))
            .map_err(|_| network("Search failed. Check the server connection."))?;
        Ok(found.song.into_iter().filter(|song| !song.is_dir && !song.is_video.unwrap_or(false)).map(|song| RemoteTrack {
            id: song.id,
            title: song.title,
            artist: song.artist.unwrap_or_default(),
            album: song.album.unwrap_or_default(),
            duration_ms: (song.duration.unwrap_or(0).max(0) as u64).saturating_mul(1000),
            cover_id: song.cover_art,
        }).collect())
    }

    /// Read server-owned metadata for the selected track only. Missing metadata
    /// must not interrupt audio playback; never send credentials to third-party lyric services.
    pub fn track_details(&self, track: RemoteTrack) -> Result<TrackDetails, CoreError> {
        runtime()?.block_on(async {
            let artwork = match track.cover_id.as_deref() {
                Some(id) if !id.is_empty() => self.cover(id).await.unwrap_or_default(),
                _ => Vec::new(),
            };
            let mut synced = Vec::new();
            let mut plain = String::new();
            if let Ok(list) = self.client.get_lyrics_by_song_id(&track.id, Some(false)).await {
                (synced, plain) = select_lyrics(list.structured_lyrics);
            }
            if synced.is_empty() && plain.is_empty() {
                if let Ok(legacy) = self.client.get_lyrics(Some(&track.artist), Some(&track.title)).await {
                    if let Some(raw) = legacy.value.filter(|raw| raw.len() <= MAX_LYRICS) {
                        synced = parse_lrc(&raw);
                        if synced.is_empty() { plain = raw.trim().to_owned(); }
                    }
                }
            }
            Ok(TrackDetails { artwork, synced, plain })
        })
    }

    /// The stream URL contains a request signature. Keep it in the native player only.
    pub fn stream_url(&self, id: String) -> Result<String, CoreError> {
        if id.is_empty() { return Err(network("Invalid track.")); }
        self.client.stream_url(&id, &StreamOptions::new().format("mp3"))
            .map(|url| url.to_string())
            .map_err(|_| network("Cannot prepare the stream."))
    }
}

fn remote_song(song: Child) -> Option<RemoteTrack> {
    if song.is_dir || song.is_video.unwrap_or(false) { return None; }
    Some(RemoteTrack { id: song.id, title: song.title, artist: song.artist.unwrap_or_default(),
        album: song.album.unwrap_or_default(), duration_ms: (song.duration.unwrap_or(0).max(0) as u64).saturating_mul(1000),
        cover_id: song.cover_art })
}
fn album_card(album: AlbumId3) -> RemoteCollection {
    RemoteCollection { id: album.id, title: album.name, subtitle: album.artist.unwrap_or_default(), kind: BrowseKind::Albums }
}

impl SubsonicSession {
    pub(crate) fn browse(&self, kind: BrowseKind, parent: Option<RemoteCollection>, offset: u32) -> Result<RemotePage,CoreError> {
        let offset = browse::valid_offset(offset)?;
        runtime()?.block_on(async {
            let failed = |_| network("Could not load the server library.");
            if let Some(parent) = parent {
                if parent.id.is_empty() || parent.id.len() > 1024 { return Err(browse::invalid()); }
                return match parent.kind {
                    BrowseKind::Artists => {
                        let artist = self.client.get_artist(&parent.id).await.map_err(failed)?;
                        let (rows,next) = browse::slice(artist.album,offset);
                        Ok(RemotePage::collections(rows.into_iter().map(album_card).collect(),next))
                    }
                    BrowseKind::Albums => {
                        let mut album = self.client.get_album(&parent.id).await.map_err(failed)?;
                        album.song.sort_by_key(|song| (song.disc_number.unwrap_or(1), song.track.unwrap_or(0)));
                        let (rows,next) = browse::slice(album.song,offset);
                        Ok(RemotePage::tracks(rows.into_iter().filter_map(remote_song).collect(),next))
                    }
                    BrowseKind::Playlists => {
                        let playlist = self.client.get_playlist(&parent.id).await.map_err(failed)?;
                        let (rows,next) = browse::slice(playlist.entry,offset);
                        Ok(RemotePage::tracks(rows.into_iter().filter_map(remote_song).collect(),next))
                    }
                    _ => Err(browse::invalid())
                };
            }
            match kind {
                BrowseKind::Albums => {
                    let rows = self.client.get_album_list2(AlbumListType::AlphabeticalByName,
                        &AlbumListOptions::new().size(PAGE as i32).offset(offset as i32)).await.map_err(failed)?;
                    let next = browse::next(offset,rows.len());
                    Ok(RemotePage::collections(rows.into_iter().take(PAGE).map(album_card).collect(),next))
                }
                BrowseKind::Artists => {
                    let artists = self.client.get_artists(None).await.map_err(failed)?;
                    let rows = artists.index.into_iter().flat_map(|index| index.artist).collect();
                    let (rows,next) = browse::slice(rows,offset);
                    Ok(RemotePage::collections(rows.into_iter().map(|artist| RemoteCollection {
                        id: artist.id, title: artist.name, subtitle: String::new(), kind: BrowseKind::Artists,
                    }).collect(),next))
                }
                BrowseKind::Playlists => {
                    let rows = self.client.get_playlists(None).await.map_err(failed)?;
                    let (rows,next) = browse::slice(rows,offset);
                    Ok(RemotePage::collections(rows.into_iter().map(|playlist| RemoteCollection {
                        id: playlist.id, title: playlist.name, subtitle: playlist.owner.unwrap_or_default(), kind: BrowseKind::Playlists,
                    }).collect(),next))
                }
                BrowseKind::Favorites => {
                    let starred = self.client.get_starred2(None).await.map_err(failed)?;
                    let (rows,next) = browse::slice(starred.song,offset);
                    Ok(RemotePage::tracks(rows.into_iter().filter_map(remote_song).collect(),next))
                }
                BrowseKind::Songs => {
                    let found = self.client.search3("", &Search3Options::new().song_count(PAGE as i32)
                        .song_offset(offset as i32).artist_count(0).album_count(0)).await.map_err(failed)?;
                    let next = browse::next(offset, found.song.len());
                    Ok(RemotePage::tracks(found.song.into_iter().take(PAGE).filter_map(remote_song).collect(),next))
                }
            }
        })
    }
    pub(crate) fn favorite(&self, id: &str, saved: bool) -> Result<(), CoreError> {
        if id.is_empty() || id.len() > 1024 { return Err(browse::invalid()); }
        runtime()?.block_on(async {
            let ids = [id];
            let result = if saved { self.client.star(&ids,&[],&[]).await }
                else { self.client.unstar(&ids,&[],&[]).await };
            result.map(|_| ()).map_err(|_| network("Could not update server favorite."))
        })
    }
}
impl SubsonicSession {
    async fn cover(&self, id: &str) -> Option<Vec<u8>> {
        let url = self.client.cover_art_url(id, Some(768)).ok()?;
        let mut response = secure_http().ok()?.get(url).send().await.ok()?.error_for_status().ok()?;
        if response.content_length().is_some_and(|length| length > MAX_ARTWORK as u64) { return None; }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.ok()? {
            if chunk.len() > MAX_ARTWORK.saturating_sub(bytes.len()) { return None; }
            bytes.extend_from_slice(&chunk);
        }
        Some(bytes)
    }
}

// Prefer synchronized main lyrics, then plain main lyrics. As in upstream,
// a positive server offset advances the displayed lyrics.
fn select_lyrics(entries: Vec<StructuredLyrics>) -> (Vec<LyricLine>, String) {
    let mut plain = String::new();
    for entry in entries.into_iter().filter(|entry| matches!(entry.kind.as_deref(), None | Some("main"))) {
        let offset = entry.offset.filter(|value| value.is_finite()).unwrap_or(0.);
        let mut bytes = 0;
        let lines = entry.line.into_iter().filter(|line| !line.value.trim().is_empty() && line.value.len() <= 4096)
            .take(10_000).take_while(|line| {
                bytes += line.value.len() + 1;
                bytes <= MAX_LYRICS
            }).collect::<Vec<_>>();
        if entry.synced {
            let mut timed = lines.iter().filter_map(|line| {
                let start = line.start?;
                if !start.is_finite() { return None; }
                let start_ms = (start - offset).max(0.) as u64;
                Some(LyricLine { start_ms, text: line.value.trim().to_owned() })
            }).collect::<Vec<_>>();
            timed.sort_by_key(|line| line.start_ms);
            timed.dedup();
            if !timed.is_empty() { return (timed, String::new()); }
        }
        if plain.is_empty() {
            plain = lines.iter().map(|line| line.value.trim()).collect::<Vec<_>>().join("\n");
        }
    }
    (Vec::new(), plain)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn structured_lyrics_select_main_and_apply_offset() {
        use opensubsonic::data::Line;
        let sheet = |kind: &str, synced: bool, lines: Vec<Line>| StructuredLyrics {
            lang: "eng".into(), synced, line: lines, display_artist: None,
            display_title: None, offset: Some(250.), kind: Some(kind.into()),
            agents: None, cue_line: None,
        };
        let line = |value: &str, start| Line { value: value.into(), start };
        let (timed, plain) = select_lyrics(vec![
            sheet("translation", true, vec![line("Translation", Some(100.))]),
            sheet("main", false, vec![line("Plain", None)]),
            sheet("main", true, vec![line("Later", Some(3000.)), line("First", Some(100.))]),
        ]);
        assert_eq!(timed, vec![LyricLine { start_ms: 0, text: "First".into() },
            LyricLine { start_ms: 2750, text: "Later".into() }]);
        assert!(plain.is_empty());
        assert_eq!(select_lyrics(vec![sheet("main", false, vec![line("Plain", None)])]).1, "Plain");
    }

    #[test]
    fn address_validation() {
        assert_eq!(normalize_server(" https://music.example.com/navidrome/ ").unwrap(), "https://music.example.com/navidrome");
        for invalid in ["http://music.example.com", "https://a:b@example.com", "https://example.com/?p=secret", "https://example.com/#x", "file:///tmp/x"] {
            assert!(normalize_server(invalid).is_err());
        }
    }

    #[test]
    fn search_against_mock_server() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let server = std::thread::spawn(move || {
            let start = std::time::Instant::now();
            let mut socket = loop {
                match listener.accept() {
                    Ok((socket, _)) => break socket,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock
                        && start.elapsed() < Duration::from_secs(5) =>
                            std::thread::sleep(Duration::from_millis(10)),
                    Err(error) => panic!("mock server: {error}"),
                }
            };
            socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            socket.set_write_timeout(Some(Duration::from_secs(5))).unwrap();
            let mut reader = BufReader::new(&mut socket);
            let mut request = String::new();
            reader.read_line(&mut request).unwrap();
            assert!(request.contains("/rest/search3"));
            assert!(request.contains("query=hello"));
            assert!(!request.contains("private-secret"));
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" { break; }
            }
            drop(reader);
            let body = r#"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{"song":[{"id":"music","title":"Hello","artist":"Artist","album":"Album","duration":12},{"id":"video","title":"Video","isVideo":true},{"id":"folder","title":"Folder","isDir":true}]}}}"#;
            write!(socket, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
        });
        // Plain HTTP is used exclusively on a loopback fixture, never by the app.
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = Client::new(&format!("http://{address}"), Auth::token("user", "private-secret")).unwrap()
            .with_http_client(reqwest::Client::builder().no_proxy().timeout(Duration::from_secs(5)).build().unwrap());
        let result = SubsonicSession { client }.search("hello".into()).unwrap();
        server.join().unwrap();
        assert_eq!(result.len(), 1);
        assert_eq!(result[0].id, "music");
        assert_eq!(result[0].duration_ms, 12_000);
        assert_eq!(result[0].artist, "Artist");
    }

    #[test]
    fn metadata_falls_back_to_legacy_lrc() {
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let server = std::thread::spawn(move || {
            for (endpoint, body) in [
                ("getLyricsBySongId", r#"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":0,"message":"Not supported"}}}"#),
                ("getLyrics", r#"{"subsonic-response":{"status":"ok","version":"1.16.1","lyrics":{"value":"[00:01.50]Test"}}}"#),
            ] {
                let start = std::time::Instant::now();
                let mut socket = loop {
                    match listener.accept() {
                        Ok((socket, _)) => break socket,
                        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock
                            && start.elapsed() < Duration::from_secs(5) =>
                                std::thread::sleep(Duration::from_millis(10)),
                        Err(error) => panic!("mock server: {error}"),
                    }
                };
                socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                socket.set_write_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut reader = BufReader::new(&mut socket);
                let mut request = String::new();
                reader.read_line(&mut request).unwrap();
                assert!(request.contains(&format!("/rest/{endpoint}")));
                assert!(!request.contains("private-secret"));
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).unwrap() == 0 || line == "\r\n" { break; }
                }
                drop(reader);
                write!(socket, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
            }
        });
        let _ = rustls::crypto::ring::default_provider().install_default();
        let client = Client::new(&format!("http://{address}"), Auth::token("user", "private-secret")).unwrap()
            .with_http_client(reqwest::Client::builder().no_proxy().timeout(Duration::from_secs(5)).build().unwrap());
        let details = SubsonicSession { client }.track_details(RemoteTrack {
            id: "track".into(), title: "Song".into(), artist: "Artist".into(), album: "Album".into(),
            duration_ms: 2000, cover_id: None,
        }).unwrap();
        server.join().unwrap();
        assert_eq!(details.synced, vec![LyricLine { start_ms: 1500, text: "Test".into() }]);
        assert!(details.plain.is_empty());
        assert!(details.artwork.is_empty());
    }

    #[test]
    fn stream_signature_and_encoding() {
        runtime().unwrap().block_on(async {
            let client = protocol_client("https://music.example.com", "user".into(), "private-secret".into()).unwrap();
            let session = SubsonicSession { client };
            let url = Url::parse(&session.stream_url("a&b".into()).unwrap()).unwrap();
            let params: std::collections::HashMap<_, _> = url.query_pairs().into_owned().collect();
            assert_eq!(params.get("id").map(String::as_str), Some("a&b"));
            assert_eq!(params.get("u").map(String::as_str), Some("user"));
            assert_eq!(params.get("format").map(String::as_str), Some("mp3"));
            assert!(params.contains_key("t") && params.contains_key("s"));
            assert!(!url.as_str().contains("private-secret"));
        });
    }
}
