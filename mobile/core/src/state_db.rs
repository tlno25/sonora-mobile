//! Shared preparation state for the upstream SQLite database. Connections remain
//! independent; the map lock is released before any filesystem or SQL work.
use std::{collections::VecDeque, path::PathBuf, sync::{LazyLock, Mutex}};
use storage::Database;

static DATABASES: LazyLock<Mutex<VecDeque<(PathBuf, Database)>>> =
    LazyLock::new(|| Mutex::new(VecDeque::new()));

pub(crate) fn at(path: PathBuf) -> Database {
    let mut databases = DATABASES.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(index) = databases.iter().position(|(key, _)| *key == path) {
        let entry = databases.remove(index).expect("known database index");
        let database = entry.1.clone();
        databases.push_front(entry);
        return database;
    }
    let database = Database::at(path.clone());
    databases.push_front((path, database.clone()));
    databases.truncate(8);
    database
}

#[cfg(test)]
mod tests {
    use crate::playback_state::{PlaybackSnapshot, load_playback_snapshot, save_playback_snapshot};

    #[test]
    fn concurrent_checkpoint_reads_do_not_block_writer() {
        let dir = std::env::temp_dir().join(format!("sonora-concurrent-{:016x}", fastrand::u64(..)));
        let path = dir.to_string_lossy().into_owned();
        let id = "a".repeat(32);
        std::fs::create_dir_all(dir.join("Music").join(&id)).unwrap();
        let initial = PlaybackSnapshot { track_ids: vec![id.clone()], shuffle_order: vec![],
            selected_id: id, position_ms: 0, shuffle: false, repeat_mode: 0 };
        save_playback_snapshot(path.clone(), Some(initial.clone())).unwrap();
        std::thread::scope(|scope| {
            for _ in 0..3 {
                let path = path.clone();
                scope.spawn(move || {
                    for _ in 0..40 {
                        assert!(load_playback_snapshot(path.clone()).unwrap().is_some());
                    }
                });
            }
            let path = path.clone();
            scope.spawn(move || {
                for i in 1..=40 {
                    let mut snapshot = initial.clone();
                    snapshot.position_ms = i * 100;
                    save_playback_snapshot(path.clone(), Some(snapshot)).unwrap();
                }
            });
        });
        assert_eq!(load_playback_snapshot(path).unwrap().unwrap().position_ms, 4000);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
