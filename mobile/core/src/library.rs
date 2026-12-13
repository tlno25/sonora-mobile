//! A portable, app-owned local library. Native document providers supply an accessible
//! source file; only completed imports are visible to library scans.
use crate::CoreError;
use lofty::config::ParseOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::prelude::{Accessor, ItemKey};
use lofty::probe::Probe;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;
use serde_json::{Value, json};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LocalTrack {
    pub id: String,
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub album_artist: String,
    pub disc_number: u32,
    pub track_number: u32,
    pub duration_ms: u64,
    pub gain_milli: u32,
}

fn storage_error(error: impl std::fmt::Display) -> CoreError {
    CoreError::Storage { detail: error.to_string() }
}

fn safe_name(name: &str) -> String {
    let basename = name.rsplit(['/', '\\']).next().unwrap_or_default().trim();
    let clean: String = basename.chars().filter(|c| !c.is_control()).collect();
    if clean.is_empty() || clean == "." || clean == ".." {
        "Audio".into()
    } else {
        clean
    }
}

pub(crate) fn describe(id: String, path: PathBuf) -> LocalTrack {
    let fallback = path.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    let tagged = Probe::open(&path).ok()
        .and_then(|probe| probe.options(ParseOptions::new().read_cover_art(false)).read().ok());
    let tag = tagged.as_ref().and_then(|file| file.primary_tag().or_else(|| file.first_tag()));
    let title = tag.and_then(|tag| tag.title()).filter(|s| !s.trim().is_empty())
        .map(|s| s.into_owned()).unwrap_or(fallback);
    let artist = tag.and_then(|tag| tag.artist()).map(|s| s.into_owned()).unwrap_or_default();
    let album = tag.and_then(|tag| tag.album()).map(|s| s.into_owned()).unwrap_or_default();
    let album_artist = tag.and_then(|tag| tag.get_string(ItemKey::AlbumArtist))
        .filter(|value| !value.trim().is_empty()).map(str::to_owned).unwrap_or_else(|| artist.clone());
    let disc_number = tag.and_then(|tag| tag.disk()).unwrap_or(0);
    let track_number = tag.and_then(|tag| tag.track()).unwrap_or(0);
    let duration_ms = tagged.as_ref().map(|file| file.properties().duration().as_millis()
        .min(u64::MAX as u128) as u64).unwrap_or(0);
    let gain_milli = tagged.as_ref().map(crate::replaygain::track_gain).unwrap_or(1000);
    LocalTrack { id, path: path.to_string_lossy().into_owned(), title, artist, album, album_artist, disc_number, track_number, duration_ms, gain_milli }
}

#[uniffi::export]
pub fn import_local_track(directory: String, source: String, name: String) -> Result<LocalTrack, CoreError> {
    let root = Path::new(&directory).join("Music");
    fs::create_dir_all(&root).map_err(storage_error)?;
    let id = format!("{:016x}{:016x}", fastrand::u64(..), fastrand::u64(..));
    let pending = root.join(format!(".import-{id}"));
    fs::create_dir(&pending).map_err(storage_error)?;
    let name = safe_name(&name);
    let result = (|| {
        fs::copy(&source, pending.join(&name)).map_err(storage_error)?;
        let final_dir = root.join(&id);
        fs::rename(&pending, &final_dir).map_err(storage_error)?;
        Ok(describe(id, final_dir.join(name)))
    })();
    if result.is_err() { let _ = fs::remove_dir_all(&pending); }
    result
}

// Reuse the desktop cache database and local_files index. Metadata is
// reconstructable; a damaged or unavailable cache must never hide music.
// Store relative names, not sandbox paths (iOS can relocate app containers).
fn file_stamp(metadata: &fs::Metadata) -> Option<(i64,i64)> {
    let mtime = metadata.modified().ok()?.duration_since(UNIX_EPOCH).ok()?.as_nanos();
    Some((i64::try_from(mtime).ok()?, i64::try_from(metadata.len()).ok()?))
}
fn cache_value(track: &LocalTrack) -> String {
    json!({
        "version": 2, "title": track.title, "artist": track.artist, "album": track.album,
        "album_artist": track.album_artist, "disc": track.disc_number,
        "track": track.track_number, "duration_ms": track.duration_ms, "gain_milli": track.gain_milli
    }).to_string()
}
fn cached_track(id: String, path: &Path, raw: &str) -> Option<LocalTrack> {
    let value: Value = serde_json::from_str(raw).ok()?;
    if value["version"].as_u64()? != 2 { return None; }
    Some(LocalTrack {
        id, path: path.to_string_lossy().into_owned(),
        title: value["title"].as_str()?.into(),
        artist: value["artist"].as_str()?.into(),
        album: value["album"].as_str()?.into(),
        album_artist: value["album_artist"].as_str()?.into(),
        disc_number: u32::try_from(value["disc"].as_u64()?).ok()?,
        track_number: u32::try_from(value["track"].as_u64()?).ok()?,
        duration_ms: value["duration_ms"].as_u64()?,
        gain_milli: u32::try_from(value["gain_milli"].as_u64()?).ok()?.min(1000),
    })
}
fn valid_track_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[uniffi::export]
pub fn list_local_tracks(directory: String) -> Result<Vec<LocalTrack>, CoreError> {
    let base = Path::new(&directory);
    let root = base.join("Music");
    fs::create_dir_all(&root).map_err(storage_error)?;
    let cache = storage::Cache::at(base.join("cache.sqlite"));
    let mut connection = cache.open().ok();
    let mut tracks = Vec::new();
    let mut updates = Vec::new();
    for entry in fs::read_dir(root).map_err(storage_error)? {
        let entry = entry.map_err(storage_error)?;
        let id = entry.file_name().to_string_lossy().into_owned();
        if !valid_track_id(&id) || !entry.file_type().map_err(storage_error)?.is_dir() { continue; }
        let mut files = fs::read_dir(entry.path()).map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>().map_err(storage_error)?;
        files.sort_by_key(|file| file.file_name());
        let Some(file) = files.into_iter().find(|file| file.file_type().is_ok_and(|t| t.is_file())) else { continue; };
        let path = file.path();
        let relative = format!("{id}/{}", file.file_name().to_string_lossy());
        let stamp = file.metadata().ok().and_then(|meta| file_stamp(&meta));
        let cached = stamp.and_then(|(mtime,size)| {
            let conn = connection.as_ref()?;
            let mut stmt = conn.prepare_cached("SELECT track FROM local_files WHERE path=?1 AND mtime=?2 AND size=?3").ok()?;
            let raw: String = stmt.query_row((&relative,mtime,size), |row| row.get(0)).ok()?;
            cached_track(id.clone(),&path,&raw)
        });
        if let Some(track) = cached {
            tracks.push(track);
            continue;
        }
        let track = describe(id.clone(),path);
        if let Some((mtime,size)) = stamp {
            updates.push((relative,id,mtime,size,cache_value(&track)));
        }
        tracks.push(track);
    }
    if let Some(conn) = connection.as_mut().filter(|_| !updates.is_empty()) {
        // No SQLite write lock is held while audio tags are read.
        let _ = (|| {
            let tx = conn.transaction()?;
            {
                let mut insert = tx.prepare_cached("INSERT INTO local_files (path,parent,mtime,size,track)
                    VALUES (?1,?2,?3,?4,?5) ON CONFLICT(path) DO UPDATE SET
                    parent=excluded.parent,mtime=excluded.mtime,size=excluded.size,track=excluded.track")?;
                for (path,id,mtime,size,value) in &updates {
                    insert.execute((path,id,mtime,size,value))?;
                }
            }
            tx.commit()
        })();
    }
    tracks.sort_by(|a, b| a.title.to_lowercase().cmp(&b.title.to_lowercase()).then(a.id.cmp(&b.id)));
    Ok(tracks)
}

/// Remove only the application's imported copy, never the original document.
/// Hide the folder first; restore it if the SQLite cleanup fails.
#[uniffi::export]
pub fn delete_local_track(directory: String, track_id: String) -> Result<(), CoreError> {
    if !valid_track_id(&track_id) {
        return Err(storage_error("Invalid track identity."));
    }
    let root = Path::new(&directory);
    let track = root.join("Music").join(&track_id);
    if !fs::symlink_metadata(&track).is_ok_and(|m| m.file_type().is_dir()) {
        return Err(storage_error("Track is not in the local library."));
    }
    let pending = root.join("Music").join(format!(".delete-{track_id}-{:016x}", fastrand::u64(..)));
    fs::rename(&track, &pending).map_err(storage_error)?;
    let result = (|| {
        let db = crate::state_db::at(root.join("state.sqlite"));
        let mut conn = db.open().map_err(storage_error)?;
        let tx = conn.transaction().map_err(storage_error)?;
        tx.execute("DELETE FROM playlist_tracks WHERE track_id=?1", [&track_id]).map_err(storage_error)?;
        tx.execute("DELETE FROM favorites WHERE track_id=?1", [&track_id]).map_err(storage_error)?;
        tx.commit().map_err(storage_error)
    })();
    if let Err(error) = result {
        fs::rename(&pending, &track).map_err(storage_error)?;
        return Err(error);
    }
    fs::remove_dir_all(&pending).map_err(storage_error)?;
    // Cache cleanup is best effort; the actual file and playlist transaction
    // are authoritative and a stale row can never create a visible track.
    if let Ok(conn) = storage::Cache::at(root.join("cache.sqlite")).open() {
        let _ = conn.execute("DELETE FROM local_files WHERE parent=?1", [&track_id]);
    }
    let lyrics = root.join("Lyrics").join(format!("{track_id}.lrc"));
    if let Err(error) = fs::remove_file(lyrics) {
        if error.kind() != std::io::ErrorKind::NotFound { return Err(storage_error(error)); }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn import_is_persistent_and_duplicate_names_do_not_overwrite() {
        let root = std::env::temp_dir().join(format!("sonora-import-{:016x}", fastrand::u64(..)));
        fs::create_dir_all(&root).unwrap();
        let source = root.join("input");
        fs::write(&source, b"placeholder").unwrap();
        let path = root.to_string_lossy().into_owned();
        let first = import_local_track(path.clone(), source.to_string_lossy().into_owned(), "../Song.wav".into()).unwrap();
        let second = import_local_track(path.clone(), source.to_string_lossy().into_owned(), "Song.wav".into()).unwrap();
        assert_ne!(first.id, second.id);
        assert_eq!(first.title, "Song");
        assert!(Path::new(&first.path).starts_with(root.join("Music")));
        assert_eq!(fs::read(&first.path).unwrap(), b"placeholder");
        assert_eq!(list_local_tracks(path.clone()).unwrap().len(), 2);
        assert!(import_local_track(path.clone(), root.join("missing").to_string_lossy().into_owned(), "bad.wav".into()).is_err());
        assert_eq!(list_local_tracks(path).unwrap().len(), 2);
        assert_eq!(fs::read_dir(root.join("Music")).unwrap().count(), 2);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn valid_audio_and_library_edits_preserve_original() {
        use crate::{favorites::{list_favorite_ids,set_favorite}, playlists::{create_playlist,add_playlist_track,list_playlists,move_playlist_track,rename_playlist}, playback_state::{PlaybackSnapshot,save_playback_snapshot,load_playback_snapshot}};
        let root = std::env::temp_dir().join(format!("sonora-library-edits-{:016x}", fastrand::u64(..)));
        fs::create_dir_all(&root).unwrap();
        let source = root.join("fixture.wav");
        let samples = vec![0_u8; 16_000];
        let mut wave = Vec::new();
        wave.extend(b"RIFF");
        wave.extend((36_u32 + samples.len() as u32).to_le_bytes());
        wave.extend(b"WAVEfmt ");
        wave.extend(16_u32.to_le_bytes());
        wave.extend(1_u16.to_le_bytes());
        wave.extend(1_u16.to_le_bytes());
        wave.extend(8000_u32.to_le_bytes());
        wave.extend(16000_u32.to_le_bytes());
        wave.extend(2_u16.to_le_bytes());
        wave.extend(16_u16.to_le_bytes());
        wave.extend(b"data");
        wave.extend((samples.len() as u32).to_le_bytes());
        wave.extend(samples);
        fs::write(&source, &wave).unwrap();
        let dir = root.to_string_lossy().into_owned();
        let a = import_local_track(dir.clone(), source.to_string_lossy().into_owned(), "A.wav".into()).unwrap();
        let b = import_local_track(dir.clone(), source.to_string_lossy().into_owned(), "B.wav".into()).unwrap();
        assert_eq!(a.duration_ms, 1000);
        let playlist = create_playlist(dir.clone(),"Old".into()).unwrap();
        for track in [&a,&b] { add_playlist_track(dir.clone(),playlist.id.clone(),track.id.clone()).unwrap(); }
        rename_playlist(dir.clone(),playlist.id.clone(),"New".into()).unwrap();
        move_playlist_track(dir.clone(),playlist.id.clone(),b.id.clone(),-1).unwrap();
        let edited = list_playlists(dir.clone()).unwrap().remove(0);
        assert_eq!(edited.name,"New");
        assert_eq!(edited.track_ids,vec![b.id.clone(),a.id.clone()]);
        set_favorite(dir.clone(),a.id.clone(),true).unwrap();
        save_playback_snapshot(dir.clone(),Some(PlaybackSnapshot { track_ids:vec![a.id.clone(),b.id.clone()], shuffle_order:vec![], selected_id:a.id.clone(),position_ms:400,shuffle:false,repeat_mode:0 })).unwrap();
        assert!(delete_local_track(dir.clone(),"../fixture.wav".into()).is_err());
        delete_local_track(dir.clone(),a.id.clone()).unwrap();
        assert!(!Path::new(&a.path).exists());
        assert_eq!(fs::read(&source).unwrap(),wave);
        assert_eq!(list_local_tracks(dir.clone()).unwrap(),vec![b.clone()]);
        assert_eq!(list_playlists(dir.clone()).unwrap()[0].track_ids,vec![b.id.clone()]);
        assert!(list_favorite_ids(dir.clone()).unwrap().is_empty());
        let restored = load_playback_snapshot(dir).unwrap().unwrap();
        assert_eq!(restored.selected_id,b.id);
        assert_eq!(restored.position_ms,0);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn metadata_cache_is_reused_and_invalidated() {
        let root = std::env::temp_dir().join(format!("sonora-cache-{:016x}",fastrand::u64(..)));
        fs::create_dir_all(&root).unwrap();
        let source=root.join("original");
        fs::write(&source,b"initial bytes").unwrap();
        let dir=root.to_string_lossy().into_owned();
        let track=import_local_track(dir.clone(),source.to_string_lossy().into_owned(),"Original.wav".into()).unwrap();
        assert_eq!(list_local_tracks(dir.clone()).unwrap(),vec![track.clone()]);
        let cache=storage::Cache::at(root.join("cache.sqlite"));
        let conn=cache.open().unwrap();
        let count: i64=conn.query_row("SELECT count(*) FROM local_files WHERE parent=?1",[&track.id],|r|r.get(0)).unwrap();
        assert_eq!(count,1);
        let mut fake=track.clone(); fake.title="Cached".into();
        conn.execute("UPDATE local_files SET track=?1 WHERE parent=?2",(cache_value(&fake),&track.id)).unwrap();
        assert_eq!(list_local_tracks(dir.clone()).unwrap()[0].title,"Cached");
        fs::write(&track.path,b"different file length").unwrap();
        assert_eq!(list_local_tracks(dir.clone()).unwrap()[0].title,"Original");
        conn.execute("UPDATE local_files SET track='invalid json' WHERE parent=?1",[&track.id]).unwrap();
        assert_eq!(list_local_tracks(dir.clone()).unwrap()[0].title,"Original");
        delete_local_track(dir.clone(),track.id.clone()).unwrap();
        assert!(list_local_tracks(dir).unwrap().is_empty());
        let count:i64=conn.query_row("SELECT count(*) FROM local_files WHERE parent=?1",[&track.id],|r|r.get(0)).unwrap();
        assert_eq!(count,0);
        drop(conn); drop(cache);
        fs::remove_dir_all(root).unwrap();
    }
}
