//! Device-local recent playback list. No account, remote URLs or remote identities.
use crate::CoreError;
use std::path::{Path, PathBuf};
const KEY: &str = "mobile.recents.v1";
fn error(e: impl std::fmt::Display) -> CoreError { CoreError::Storage { detail: e.to_string() } }
fn valid(id: &str) -> bool { id.len()==32 && id.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) }
fn read_ids(raw: &str, directory: &Path) -> Vec<String> {
    raw.split(',').filter(|id| valid(id) && directory.join("Music").join(id).is_dir())
        .take(100).map(str::to_owned).collect()
}

#[uniffi::export]
pub fn list_recent_ids(directory: String) -> Result<Vec<String>, CoreError> {
    let root = PathBuf::from(directory);
    let db = storage::Database::at(root.join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let mut stmt = conn.prepare("SELECT value FROM app_state WHERE key=?1").map_err(error)?;
    let mut rows = stmt.query([KEY]).map_err(error)?;
    let raw: String = match rows.next().map_err(error)? { Some(row) => row.get(0).map_err(error)?, None => String::new() };
    Ok(read_ids(&raw,&root))
}
#[uniffi::export]
pub fn record_recent(directory: String, track_id: String) -> Result<Vec<String>, CoreError> {
    let root = PathBuf::from(directory);
    if !valid(&track_id) || !root.join("Music").join(&track_id).is_dir() { return Err(error("Track is not in the local library.")); }
    let db = storage::Database::at(root.join("state.sqlite"));
    let mut conn = db.open().map_err(error)?;
    let tx = conn.transaction().map_err(error)?;
    let raw: String = {
        let mut stmt = tx.prepare("SELECT value FROM app_state WHERE key=?1").map_err(error)?;
        let mut rows = stmt.query([KEY]).map_err(error)?;
        match rows.next().map_err(error)? { Some(row) => row.get(0).map_err(error)?, None => String::new() }
    };
    let mut ids = read_ids(&raw,&root);
    ids.retain(|id| id != &track_id);
    ids.insert(0,track_id);
    ids.truncate(100);
    tx.execute("INSERT INTO app_state (key,value) VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
        (KEY,ids.join(","))).map_err(error)?;
    tx.commit().map_err(error)?;
    Ok(ids)
}
#[uniffi::export]
pub fn clear_recents(directory: String) -> Result<(), CoreError> {
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    db.open().map_err(error)?.execute("DELETE FROM app_state WHERE key=?1",[KEY]).map_err(error)?;
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn history_is_local_ordered_unique_and_clearable() {
        let root=std::env::temp_dir().join(format!("sonora-recent-{:016x}",fastrand::u64(..)));
        let dir=root.to_string_lossy().into_owned();
        let a="a".repeat(32); let b="b".repeat(32);
        for id in [&a,&b] { std::fs::create_dir_all(root.join("Music").join(id)).unwrap(); }
        assert!(record_recent(dir.clone(),"remote:example".into()).is_err());
        record_recent(dir.clone(),a.clone()).unwrap();
        record_recent(dir.clone(),b.clone()).unwrap();
        record_recent(dir.clone(),a.clone()).unwrap();
        assert_eq!(list_recent_ids(dir.clone()).unwrap(),vec![a.clone(),b.clone()]);
        std::fs::remove_dir_all(root.join("Music").join(a)).unwrap();
        assert_eq!(list_recent_ids(dir.clone()).unwrap(),vec![b]);
        clear_recents(dir.clone()).unwrap();
        assert!(list_recent_ids(dir).unwrap().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }
}
