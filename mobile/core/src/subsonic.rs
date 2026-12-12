//! The mobile transport uses the same OpenSubsonic protocol implementation as the desktop.
//! A session lives in memory only. Never expose credentials or signed URLs in error messages.
use crate::CoreError;
use opensubsonic::{Auth, Client, Search3Options, StreamOptions};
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
}

#[derive(uniffi::Object)]
pub struct SubsonicSession {
    client: Client,
}

fn network(detail: &str) -> CoreError {
    CoreError::Network { detail: detail.to_owned() }
}

fn normalize_server(raw: &str) -> Result<String, CoreError> {
    let value = Url::parse(raw.trim()).map_err(|_| network("Enter a valid HTTPS server address."))?;
    if value.scheme() != "https" || value.host_str().is_none() || !value.username().is_empty()
        || value.password().is_some() || value.query().is_some() || value.fragment().is_some()
    {
        return Err(network("Use an HTTPS server address without credentials, a query or a fragment."));
    }
    Ok(value.as_str().trim_end_matches('/').to_owned())
}

fn runtime() -> Result<&'static Runtime, CoreError> {
    static RUNTIME: OnceLock<Result<Runtime, std::io::Error>> = OnceLock::new();
    RUNTIME.get_or_init(|| tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build())
        .as_ref().map_err(|_| network("Unable to initialize the network runtime."))
}

fn protocol_client(server: &str, username: String, password: String) -> Result<Client, CoreError> {
    // Use public WebPKI roots instead of depending on an Android Java TLS verifier from Rust.
    // Keep verification enabled and refuse cross-origin and insecure redirects.
    let _ = rustls::crypto::ring::default_provider().install_default();
    let tls = rustls::ClientConfig::builder()
        .with_root_certificates(rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned()))
        .with_no_client_auth();
    let http = reqwest::Client::builder()
        .tls_backend_preconfigured(tls)
        .https_only(true)
        .redirect(reqwest::redirect::Policy::none())
        .referer(false)
        .timeout(Duration::from_secs(15))
        .build().map_err(|_| network("Unable to initialize secure networking."))?;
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
        }).collect())
    }

    /// The stream URL contains a request signature. Keep it in the native player only.
    pub fn stream_url(&self, id: String) -> Result<String, CoreError> {
        if id.is_empty() { return Err(network("Invalid track.")); }
        self.client.stream_url(&id, &StreamOptions::new().format("mp3"))
            .map(|url| url.to_string())
            .map_err(|_| network("Cannot prepare the stream."))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
