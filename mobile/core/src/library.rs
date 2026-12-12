//! A portable, app-owned local library. Native document providers supply an accessible
//! source file; only completed imports are visible to library scans.
use crate::CoreError;
use lofty::config::ParseOptions;
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::prelude::{Accessor, ItemKey};
use lofty::probe::Probe;
use std::fs;
use std::path::{Path, PathBuf};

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

fn describe(id: String, path: PathBuf) -> LocalTrack {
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
    LocalTrack { id, path: path.to_string_lossy().into_owned(), title, artist, album, album_artist, disc_number, track_number, duration_ms }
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

#[uniffi::export]
pub fn list_local_tracks(directory: String) -> Result<Vec<LocalTrack>, CoreError> {
    let root = Path::new(&directory).join("Music");
    fs::create_dir_all(&root).map_err(storage_error)?;
    let mut tracks = Vec::new();
    for entry in fs::read_dir(root).map_err(storage_error)? {
        let entry = entry.map_err(storage_error)?;
        let id = entry.file_name().to_string_lossy().into_owned();
        if id.starts_with('.') || !entry.file_type().map_err(storage_error)?.is_dir() { continue; }
        let mut files = fs::read_dir(entry.path()).map_err(storage_error)?
            .collect::<Result<Vec<_>, _>>().map_err(storage_error)?;
        files.sort_by_key(|file| file.file_name());
        if let Some(file) = files.into_iter().find(|file| file.file_type().is_ok_and(|t| t.is_file())) {
            tracks.push(describe(id, file.path()));
        }
    }
    tracks.sort_by(|a, b| a.title.to_lowercase().cmp(&b.title.to_lowercase()).then(a.id.cmp(&b.id)));
    Ok(tracks)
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
}
