//! Mobile access to the upstream Sonora playlist schema.
use crate::CoreError;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LocalPlaylist {
    pub id: String,
    pub name: String,
    pub track_ids: Vec<String>,
}

fn error(err: impl std::fmt::Display) -> CoreError {
    CoreError::Storage { detail: err.to_string() }
}

#[uniffi::export]
pub fn list_playlists(directory: String) -> Result<Vec<LocalPlaylist>, CoreError> {
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let mut playlists = conn.prepare("SELECT id, name FROM playlists ORDER BY modified_at DESC, id").map_err(error)?;
    let mut tracks = conn.prepare("SELECT track_id FROM playlist_tracks WHERE playlist_id = ?1 ORDER BY position, track_id").map_err(error)?;
    let rows = playlists.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))).map_err(error)?;
    let mut result = Vec::new();
    for row in rows {
        let (id, name) = row.map_err(error)?;
        let track_ids = tracks.query_map([&id], |row| row.get::<_, String>(0)).map_err(error)?
            .collect::<Result<Vec<_>, _>>().map_err(error)?;
        result.push(LocalPlaylist { id, name, track_ids });
    }
    Ok(result)
}

#[uniffi::export]
pub fn create_playlist(directory: String, name: String) -> Result<LocalPlaylist, CoreError> {
    let name = name.trim().to_owned();
    if name.is_empty() || name.chars().count() > 120 {
        return Err(error("Enter a playlist name of 1–120 characters."));
    }
    let id = format!("mobile-{:016x}{:016x}", fastrand::u64(..), fastrand::u64(..));
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    conn.execute("INSERT INTO playlists (id, name, modified_at) VALUES (?1, ?2, ?3)", (&id, &name, now)).map_err(error)?;
    Ok(LocalPlaylist { id, name, track_ids: Vec::new() })
}

#[uniffi::export]
pub fn rename_playlist(directory: String, playlist_id: String, name: String) -> Result<(), CoreError> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > 120 {
        return Err(error("Enter a playlist name of 1–120 characters."));
    }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let changed = conn.execute("UPDATE playlists SET name=?1, modified_at=?2 WHERE id=?3", (name, now, &playlist_id)).map_err(error)?;
    if changed == 0 { return Err(error("Playlist does not exist.")); }
    Ok(())
}

#[uniffi::export]
pub fn move_playlist_track(directory: String, playlist_id: String, track_id: String, direction: i32) -> Result<(), CoreError> {
    if !matches!(direction, -1 | 1) { return Err(error("Invalid move direction.")); }
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let mut conn = db.open().map_err(error)?;
    let tx = conn.transaction().map_err(error)?;
    let mut ids: Vec<String> = {
        let mut stmt = tx.prepare("SELECT track_id FROM playlist_tracks WHERE playlist_id=?1 ORDER BY position, track_id").map_err(error)?;
        let rows = stmt.query_map([&playlist_id], |row| row.get::<_, String>(0)).map_err(error)?;
        rows.collect::<Result<Vec<_>,_>>().map_err(error)?
    };
    let index = ids.iter().position(|id| id == &track_id).ok_or_else(|| error("Track is not in the playlist."))?;
    let Some(target) = index.checked_add_signed(direction as isize).filter(|target| *target < ids.len()) else { return Ok(()); };
    ids.swap(index, target);
    {
        let mut stmt = tx.prepare("UPDATE playlist_tracks SET position=?1 WHERE playlist_id=?2 AND track_id=?3").map_err(error)?;
        for (position, id) in ids.iter().enumerate() {
            stmt.execute((position as i64, &playlist_id, id)).map_err(error)?;
        }
    }
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
    tx.execute("UPDATE playlists SET modified_at=?1 WHERE id=?2", (now, &playlist_id)).map_err(error)?;
    tx.commit().map_err(error)
}

#[uniffi::export]
pub fn add_playlist_track(directory: String, playlist_id: String, track_id: String) -> Result<(), CoreError> {
    let root = PathBuf::from(&directory).join("Music");
    if track_id.len() != 32 || !track_id.bytes().all(|b| b.is_ascii_hexdigit()) || !root.join(&track_id).is_dir() {
        return Err(error("Track is not in the local library."));
    }
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let mut conn = db.open().map_err(error)?;
    let tx = conn.transaction().map_err(error)?;
    let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM playlists WHERE id=?1)", [&playlist_id], |row| row.get(0)).map_err(error)?;
    if !exists { return Err(error("Playlist does not exist.")); }
    tx.execute("INSERT OR IGNORE INTO playlist_tracks (playlist_id, track_id, position)
        SELECT ?1, ?2, COALESCE(MAX(position)+1, 0) FROM playlist_tracks WHERE playlist_id=?1",
        (&playlist_id, &track_id)).map_err(error)?;
    tx.commit().map_err(error)?;
    Ok(())
}

#[uniffi::export]
pub fn remove_playlist_track(directory: String, playlist_id: String, track_id: String) -> Result<(), CoreError> {
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    db.open().map_err(error)?.execute("DELETE FROM playlist_tracks WHERE playlist_id=?1 AND track_id=?2", (&playlist_id, &track_id)).map_err(error)?;
    Ok(())
}

#[uniffi::export]
pub fn delete_playlist(directory: String, playlist_id: String) -> Result<(), CoreError> {
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let mut conn = db.open().map_err(error)?;
    let tx = conn.transaction().map_err(error)?;
    tx.execute("DELETE FROM playlist_tracks WHERE playlist_id=?1", [&playlist_id]).map_err(error)?;
    tx.execute("DELETE FROM playlists WHERE id=?1", [&playlist_id]).map_err(error)?;
    tx.commit().map_err(error)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn playlist_round_trip() {
        let dir = std::env::temp_dir().join(format!("sonora-playlists-{:016x}", fastrand::u64(..)));
        let path = dir.to_string_lossy().into_owned();
        let a = "a".repeat(32);
        let b = "b".repeat(32);
        for id in [&a, &b] { std::fs::create_dir_all(dir.join("Music").join(id)).unwrap(); }
        assert!(create_playlist(path.clone(), " ".into()).is_err());
        let p = create_playlist(path.clone(), "  Favorites  ".into()).unwrap();
        assert_eq!(p.name, "Favorites");
        assert!(add_playlist_track(path.clone(), p.id.clone(), "../x".into()).is_err());
        for id in [&a, &b, &a] { add_playlist_track(path.clone(), p.id.clone(), id.clone()).unwrap(); }
        assert_eq!(list_playlists(path.clone()).unwrap()[0].track_ids, vec![a.clone(), b.clone()]);
        remove_playlist_track(path.clone(), p.id.clone(), a).unwrap();
        assert_eq!(list_playlists(path.clone()).unwrap()[0].track_ids, vec![b]);
        delete_playlist(path.clone(), p.id).unwrap();
        assert!(list_playlists(path).unwrap().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
