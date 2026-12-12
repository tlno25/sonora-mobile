//! Explicit, user-initiated lyrics lookup. Never send account information,
//! source URLs or local file paths to an external lyrics service.
use crate::{CoreError, subsonic, track_details::{TrackDetails, MAX_LYRICS, parse_lrc}};
use serde_json::Value;
use std::sync::Mutex;
use std::time::{Duration, Instant};

fn error(detail: &str) -> CoreError { CoreError::Network { detail: detail.into() } }

fn from_record(value: &Value) -> Option<TrackDetails> {
    let synced = value["syncedLyrics"].as_str().filter(|s| s.len() <= MAX_LYRICS)
        .map(parse_lrc).unwrap_or_default();
    let plain = if synced.is_empty() {
        value["plainLyrics"].as_str().filter(|s| s.len() <= MAX_LYRICS).unwrap_or_default().trim().to_owned()
    } else { String::new() };
    (!synced.is_empty() || !plain.is_empty()).then_some(TrackDetails { artwork: Vec::new(), synced, plain })
}

#[uniffi::export]
pub fn lookup_online_lyrics(title: String, artist: String, album: String, duration_ms: u64) -> Result<Option<TrackDetails>, CoreError> {
    if title.trim().is_empty() || artist.trim().is_empty() || [&title,&artist,&album].iter().any(|v| v.len() > 1024) {
        return Err(error("A valid track title and artist are required."));
    }
    // Refuse concurrent requests and keep a minimum interval between lookups.
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    let mut last = LAST.try_lock().map_err(|_| error("A lyrics lookup is already running."))?;
    if last.is_some_and(|time| time.elapsed() < Duration::from_secs(2)) {
        return Err(error("Please wait before looking up another song."));
    }
    let result = subsonic::runtime()?.block_on(async {
        let client = subsonic::secure_http()?;
        let mut url = url::Url::parse("https://lrclib.net/api/get").map_err(|_| error("Invalid lyrics endpoint."))?;
        {
            let mut query = url.query_pairs_mut();
            query.append_pair("track_name",title.trim()).append_pair("artist_name",artist.trim());
            if !album.trim().is_empty() { query.append_pair("album_name",album.trim()); }
            if (1000..=3_600_000).contains(&duration_ms) {
                query.append_pair("duration",&format!("{:.3}",duration_ms as f64 / 1000.0));
            }
        }
        let response = client.get(url)
            .header("User-Agent", "SonoraMobile/0.1.0 (https://github.com/tlno25/sonora-mobile)")
            .send().await.map_err(|_| error("Lyrics service is unavailable."))?;
        if response.status() == reqwest::StatusCode::NOT_FOUND { return Ok(None); }
        if response.status() == reqwest::StatusCode::TOO_MANY_REQUESTS { return Err(error("Lyrics service rate limit reached. Try again later.")); }
        let mut response = response.error_for_status().map_err(|_| error("Lyrics lookup failed."))?;
        let limit: usize = 2 * 1024 * 1024;
        let mut body = Vec::new();
        if response.content_length().is_some_and(|n| n > limit as u64) { return Err(error("Lyrics response is too large.")); }
        while let Some(chunk) = response.chunk().await.map_err(|_| error("Lyrics response failed."))? {
            if chunk.len() > limit.saturating_sub(body.len()) { return Err(error("Lyrics response is too large.")); }
            body.extend_from_slice(&chunk);
        }
        let value: Value = serde_json::from_slice(&body).map_err(|_| error("Invalid lyrics response."))?;
        Ok(from_record(&value))
    });
    *last = Some(Instant::now());
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn prefers_synced_and_handles_plain_or_empty() {
        let record = serde_json::json!({"syncedLyrics":"[00:01.25]Test","plainLyrics":"Fallback"});
        let result = from_record(&record).unwrap();
        assert_eq!(result.synced[0].start_ms,1250);
        assert!(result.plain.is_empty());
        assert_eq!(from_record(&serde_json::json!({"plainLyrics":"Text"})).unwrap().plain,"Text");
        assert!(from_record(&serde_json::json!({"instrumental":true})).is_none());
    }
}
