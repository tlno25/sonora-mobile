//! Store only local track identities, never signed URLs, credentials or absolute file paths.
use crate::CoreError;
use std::{collections::HashSet, path::{Path, PathBuf}};

const KEY: &str = "mobile.playback.v1";
const MAX_TRACKS: usize = 10_000;

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct PlaybackSnapshot {
    pub track_ids: Vec<String>,
    pub shuffle_order: Vec<String>,
    pub selected_id: String,
    pub position_ms: u64,
    pub shuffle: bool,
    /// 0 = off, 1 = all, 2 = one.
    pub repeat_mode: u8,
}

fn error(detail: impl std::fmt::Display) -> CoreError {
    CoreError::Storage { detail: detail.to_string() }
}

fn local_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl PlaybackSnapshot {
    fn valid(&self) -> bool {
        if self.track_ids.is_empty() || self.track_ids.len() > MAX_TRACKS || self.repeat_mode > 2 {
            return false;
        }
        let ids: HashSet<_> = self.track_ids.iter().collect();
        if ids.len() != self.track_ids.len() || !ids.contains(&self.selected_id)
            || !ids.iter().all(|id| local_id(id)) { return false; }
        if self.shuffle {
            self.shuffle_order.len() == ids.len()
                && self.shuffle_order.iter().collect::<HashSet<_>>() == ids
        } else { self.shuffle_order.is_empty() }
    }

    fn encode(&self) -> String {
        format!("{}\n{}\n{}\n{}\n{}\n{}", self.selected_id, self.position_ms,
            self.repeat_mode, u8::from(self.shuffle), self.track_ids.join(","), self.shuffle_order.join(","))
    }

    fn decode(raw: &str) -> Option<Self> {
        if raw.len() > MAX_TRACKS * 66 + 128 { return None; }
        let mut fields = raw.split('\n');
        let result = Self {
            selected_id: fields.next()?.to_owned(),
            position_ms: fields.next()?.parse().ok()?,
            repeat_mode: fields.next()?.parse().ok()?,
            shuffle: match fields.next()? { "0" => false, "1" => true, _ => return None },
            track_ids: fields.next()?.split(',').map(str::to_owned).collect(),
            shuffle_order: fields.next()?.split(',').filter(|id| !id.is_empty()).map(str::to_owned).collect(),
        };
        (fields.next().is_none() && result.valid()).then_some(result)
    }

    fn retain_existing(&mut self, exists: impl Fn(&str) -> bool) -> bool {
        self.track_ids.retain(|id| exists(id));
        let remaining: HashSet<_> = self.track_ids.iter().collect();
        self.shuffle_order.retain(|id| remaining.contains(id));
        if !self.track_ids.contains(&self.selected_id) {
            let Some(first) = self.track_ids.first() else { return false; };
            self.selected_id = first.clone();
            self.position_ms = 0;
        }
        self.valid()
    }
}

#[uniffi::export]
pub fn save_playback_snapshot(directory: String, snapshot: Option<PlaybackSnapshot>) -> Result<(), CoreError> {
    if snapshot.as_ref().is_some_and(|state| !state.valid()) {
        return Err(error("Invalid local playback snapshot."));
    }
    let db = storage::Database::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    if let Some(state) = snapshot {
        conn.execute("INSERT INTO app_state (key, value) VALUES (?1, ?2)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value", (KEY, state.encode())).map_err(error)?;
    } else {
        conn.execute("DELETE FROM app_state WHERE key=?1", [KEY]).map_err(error)?;
    }
    Ok(())
}

#[uniffi::export]
pub fn load_playback_snapshot(directory: String) -> Result<Option<PlaybackSnapshot>, CoreError> {
    let root = Path::new(&directory).join("Music");
    let db = storage::Database::at(PathBuf::from(&directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let mut statement = conn.prepare("SELECT value FROM app_state WHERE key=?1").map_err(error)?;
    let mut rows = statement.query([KEY]).map_err(error)?;
    let Some(row) = rows.next().map_err(error)? else { return Ok(None); };
    let raw: String = row.get(0).map_err(error)?;
    let Some(mut snapshot) = PlaybackSnapshot::decode(&raw) else { return Ok(None); };
    Ok(snapshot.retain_existing(|id| root.join(id).is_dir()).then_some(snapshot))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_snapshot_round_trip_and_missing_track() {
        let dir = std::env::temp_dir().join(format!("sonora-snapshot-{:016x}", fastrand::u64(..)));
        let directory = dir.to_string_lossy().into_owned();
        let a = "a".repeat(32);
        let b = "b".repeat(32);
        for id in [&a, &b] { std::fs::create_dir_all(dir.join("Music").join(id)).unwrap(); }
        let snapshot = PlaybackSnapshot { track_ids: vec![a.clone(), b.clone()],
            shuffle_order: vec![b.clone(), a.clone()], selected_id: b.clone(),
            position_ms: 12345, shuffle: true, repeat_mode: 2 };
        save_playback_snapshot(directory.clone(), Some(snapshot.clone())).unwrap();
        assert_eq!(load_playback_snapshot(directory.clone()).unwrap(), Some(snapshot.clone()));
        let mut invalid = snapshot.clone();
        invalid.track_ids[0] = "https://example.com/stream?token=secret".into();
        assert!(save_playback_snapshot(directory.clone(), Some(invalid)).is_err());
        let mut invalid_order = snapshot.clone();
        invalid_order.shuffle_order = vec![a.clone(), a.clone()];
        assert!(save_playback_snapshot(directory.clone(), Some(invalid_order)).is_err());
        let mut duplicate = snapshot.clone();
        duplicate.track_ids.push(a.clone());
        assert!(save_playback_snapshot(directory.clone(), Some(duplicate)).is_err());
        assert_eq!(load_playback_snapshot(directory.clone()).unwrap(), Some(snapshot));
        std::fs::remove_dir_all(dir.join("Music").join(&b)).unwrap();
        let restored = load_playback_snapshot(directory.clone()).unwrap().unwrap();
        assert_eq!(restored.selected_id, a);
        assert_eq!(restored.position_ms, 0);
        assert_eq!(restored.track_ids, restored.shuffle_order);
        save_playback_snapshot(directory.clone(), None).unwrap();
        assert_eq!(load_playback_snapshot(directory).unwrap(), None);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
