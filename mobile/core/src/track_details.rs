//! Read artwork and lyrics on demand rather than loading pictures during library scans.
use crate::CoreError;
use lofty::{config::ParseOptions, file::TaggedFileExt, picture::PictureType, probe::Probe, tag::ItemKey};
use std::{fs, io::Read, path::{Path, PathBuf}};

pub(crate) const MAX_LYRICS: usize = 256 * 1024;
pub(crate) const MAX_ARTWORK: usize = 8 * 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LyricLine {
    pub start_ms: u64,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct TrackDetails {
    pub artwork: Vec<u8>,
    pub synced: Vec<LyricLine>,
    pub plain: String,
}

fn error(detail: impl std::fmt::Display) -> CoreError {
    CoreError::Storage { detail: detail.to_string() }
}

fn local_audio(directory: &str, id: &str) -> Result<PathBuf, CoreError> {
    if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(error("Invalid local track."));
    }
    let folder = Path::new(directory).join("Music").join(id);
    let mut files = fs::read_dir(folder).map_err(error)?.collect::<Result<Vec<_>, _>>().map_err(error)?;
    files.sort_by_key(|entry| entry.file_name());
    files.into_iter().find(|entry| entry.file_type().is_ok_and(|kind| kind.is_file()))
        .map(|entry| entry.path()).ok_or_else(|| error("Track is not in the library."))
}

// Basic LRC timestamps: mm:ss, mm:ss.xx, mm:ss.xxx. Enhanced word timestamps
// are not interpreted here; a future portable upstream parser can replace this adapter.
fn timestamp(tag: &str) -> Option<u64> {
    let (minutes, seconds) = tag.split_once(':')?;
    let minutes: u64 = minutes.parse().ok()?;
    let (seconds, fraction) = seconds.split_once('.').unwrap_or((seconds, ""));
    let seconds: u64 = seconds.parse().ok()?;
    if seconds >= 60 || fraction.len() > 3 || !fraction.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let millis = if fraction.is_empty() { 0 } else {
        fraction.parse::<u64>().ok()? * 10_u64.pow(3 - fraction.len() as u32)
    };
    minutes.checked_mul(60_000)?.checked_add(seconds * 1000 + millis)
}

pub(crate) fn parse_lrc(raw: &str) -> Vec<LyricLine> {
    let mut lines = Vec::new();
    let mut offset = 0_i64;
    for line in raw.trim_start_matches('\u{feff}').lines() {
        let mut rest = line.trim();
        if let Some(value) = rest.strip_prefix("[offset:").and_then(|s| s.strip_suffix(']')) {
            if let Ok(value) = value.trim().parse::<i64>() { offset = value; }
            continue;
        }
        let mut times = Vec::new();
        while let Some((tag, tail)) = rest.strip_prefix('[').and_then(|s| s.split_once(']')) {
            let Some(ms) = timestamp(tag) else { break; };
            if times.len() < 64 { times.push(ms); }
            rest = tail;
        }
        let text = rest.trim();
        if !text.is_empty() && text.len() <= 4096 {
            let remaining = 10_000_usize.saturating_sub(lines.len());
            lines.extend(times.into_iter().take(remaining).map(|start_ms| LyricLine { start_ms, text: text.to_owned() }));
        }
    }
    // LRC positive offset displays lyrics earlier, consistent with Sonora's desktop parser.
    for line in &mut lines {
        line.start_ms = if offset >= 0 {
            line.start_ms.saturating_sub(offset as u64)
        } else { line.start_ms.saturating_add(offset.unsigned_abs()) };
    }
    lines.sort_by_key(|line| line.start_ms);
    lines.dedup();
    lines
}

fn lyric_path(directory: &str, id: &str) -> PathBuf {
    Path::new(directory).join("Lyrics").join(format!("{id}.lrc"))
}

fn read_text(path: &Path) -> Result<String, CoreError> {
    let mut bytes = Vec::new();
    fs::File::open(path).map_err(error)?.take((MAX_LYRICS + 1) as u64).read_to_end(&mut bytes).map_err(error)?;
    if bytes.len() > MAX_LYRICS { return Err(error("Lyrics file is too large.")); }
    String::from_utf8(bytes).map_err(|_| error("Lyrics must be UTF-8 text."))
}

#[uniffi::export]
pub fn save_local_lyrics(directory: String, track_id: String, source: String) -> Result<(), CoreError> {
    local_audio(&directory, &track_id)?;
    let text = read_text(Path::new(&source))?;
    if text.trim().is_empty() { return Err(error("The lyrics file is empty.")); }
    let destination = lyric_path(&directory, &track_id);
    let folder = destination.parent().ok_or_else(|| error("Invalid lyrics folder."))?;
    fs::create_dir_all(folder).map_err(error)?;
    let temp = folder.join(format!(".{track_id}-{:016x}.tmp", fastrand::u64(..)));
    let result = fs::write(&temp, text).and_then(|_| fs::rename(&temp, &destination));
    if result.is_err() { let _ = fs::remove_file(&temp); }
    result.map_err(error)
}

#[uniffi::export]
pub fn local_artwork(directory: String, track_id: String) -> Result<Vec<u8>, CoreError> {
    let path = local_audio(&directory, &track_id)?;
    let tagged = Probe::open(&path).ok()
        .and_then(|probe| probe.options(ParseOptions::new().read_cover_art(true)).read().ok());
    let tag = tagged.as_ref().and_then(|file| file.primary_tag().or_else(|| file.first_tag()));
    Ok(tag.and_then(|tag| {
        tag.pictures().iter().find(|picture| picture.pic_type() == PictureType::CoverFront)
            .or_else(|| tag.pictures().first())
    }).filter(|picture| picture.data().len() <= MAX_ARTWORK)
        .map(|picture| picture.data().to_vec()).unwrap_or_default())
}

#[uniffi::export]
pub fn local_track_details(directory: String, track_id: String) -> Result<TrackDetails, CoreError> {
    let path = local_audio(&directory, &track_id)?;
    let tagged = Probe::open(&path).ok()
        .and_then(|probe| probe.options(ParseOptions::new().read_cover_art(true)).read().ok());
    let tag = tagged.as_ref().and_then(|file| file.primary_tag().or_else(|| file.first_tag()));
    let artwork = tag.and_then(|tag| {
        tag.pictures().iter().find(|picture| picture.pic_type() == PictureType::CoverFront)
            .or_else(|| tag.pictures().first())
    }).filter(|picture| picture.data().len() <= MAX_ARTWORK)
        .map(|picture| picture.data().to_vec()).unwrap_or_default();
    let imported = lyric_path(&directory, &track_id);
    let raw = if imported.is_file() {
        read_text(&imported)?
    } else {
        tag.and_then(|tag| tag.get_string(ItemKey::Lyrics).or_else(|| tag.get_string(ItemKey::UnsyncLyrics)))
            .filter(|text| text.len() <= MAX_LYRICS).unwrap_or_default().to_owned()
    };
    let synced = parse_lrc(&raw);
    let plain = if synced.is_empty() { raw.trim_start_matches('\u{feff}').trim().to_owned() } else { String::new() };
    Ok(TrackDetails { artwork, synced, plain })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lrc_offsets_order_and_multiple_timestamps() {
        let lines = parse_lrc("\u{feff}[ar:Artist]\n[00:03.5][00:01.25]Hello\n[offset:250]\n[01:00.001]World\n[00:60]Invalid");
        assert_eq!(lines.iter().map(|line| line.start_ms).collect::<Vec<_>>(), vec![1000, 3250, 59751]);
        assert_eq!(lines[0].text, "Hello");
        assert!(parse_lrc("plain lyrics").is_empty());
        assert_eq!(parse_lrc("[offset:-100]\n[00:00]A")[0].start_ms, 100);
        assert!(timestamp("99999999999999999999:00").is_none());
    }

    #[test]
    fn lyrics_are_separate_from_audio_and_persist() {
        let root = std::env::temp_dir().join(format!("sonora-lyrics-{:016x}", fastrand::u64(..)));
        fs::create_dir_all(&root).unwrap();
        let audio = root.join("source");
        fs::write(&audio, b"audio fixture").unwrap();
        let directory = root.to_string_lossy().into_owned();
        let track = crate::import_local_track(directory.clone(), audio.to_string_lossy().into_owned(), "song.wav".into()).unwrap();
        let lyrics = root.join("source.lrc");
        fs::write(&lyrics, "[00:01.25]Test").unwrap();
        let source = lyrics.to_string_lossy().into_owned();
        assert!(save_local_lyrics(directory.clone(), "../invalid".into(), source.clone()).is_err());
        save_local_lyrics(directory.clone(), track.id.clone(), source.clone()).unwrap();
        let details = local_track_details(directory.clone(), track.id.clone()).unwrap();
        assert_eq!(details.synced[0].start_ms, 1250);
        fs::write(&lyrics, "Plain text").unwrap();
        save_local_lyrics(directory.clone(), track.id.clone(), source).unwrap();
        assert_eq!(local_track_details(directory.clone(), track.id).unwrap().plain, "Plain text");
        assert_eq!(crate::list_local_tracks(directory).unwrap()[0].path, track.path);
        fs::remove_dir_all(root).unwrap();
    }
}
