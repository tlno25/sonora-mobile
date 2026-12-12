//! Reuse the upstream Sonora favorites table for the local library.
use crate::CoreError;
use std::{path::PathBuf, time::{SystemTime, UNIX_EPOCH}};

fn error(e: impl std::fmt::Display) -> CoreError { CoreError::Storage { detail: e.to_string() } }
fn local_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[uniffi::export]
pub fn list_favorite_ids(directory: String) -> Result<Vec<String>, CoreError> {
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let mut stmt = conn.prepare("SELECT track_id FROM favorites ORDER BY added_at DESC, track_id").map_err(error)?;
    let ids = stmt.query_map([], |row| row.get::<_, String>(0)).map_err(error)?
        .collect::<Result<Vec<_>,_>>().map_err(error)?;
    Ok(ids.into_iter().filter(|id| local_id(id)).collect())
}

#[uniffi::export]
pub fn set_favorite(directory: String, track_id: String, favorite: bool) -> Result<(), CoreError> {
    let root = PathBuf::from(directory);
    if !local_id(&track_id) || (favorite && !root.join("Music").join(&track_id).is_dir()) {
        return Err(error("Track is not in the local library."));
    }
    let db = storage::Database::at(root.join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    if favorite {
        let time = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
        conn.execute("INSERT OR IGNORE INTO favorites (track_id, added_at) VALUES (?1, ?2)", (&track_id,time)).map_err(error)?;
    } else {
        conn.execute("DELETE FROM favorites WHERE track_id=?1", [&track_id]).map_err(error)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn favorite_round_trip() {
        let root = std::env::temp_dir().join(format!("sonora-favorites-{:016x}", fastrand::u64(..)));
        let dir = root.to_string_lossy().into_owned();
        let id = "a".repeat(32);
        std::fs::create_dir_all(root.join("Music").join(&id)).unwrap();
        assert!(set_favorite(dir.clone(), "../bad".into(), true).is_err());
        set_favorite(dir.clone(),id.clone(),true).unwrap();
        set_favorite(dir.clone(),id.clone(),true).unwrap();
        assert_eq!(list_favorite_ids(dir.clone()).unwrap(),vec![id.clone()]);
        set_favorite(dir.clone(),id,false).unwrap();
        assert!(list_favorite_ids(dir).unwrap().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }
}
