mod service_accounts;
mod youtube_audio;
mod radio;
mod replaygain;
mod downloads;
mod server_browse;
mod state_db;
mod adaptive_theme;
mod recents;
mod service_links;
mod favorites;
mod online_lyrics;
mod server;
mod playback_state;
mod track_details;
mod library;
mod playlists;
mod subsonic;
pub use playlists::{LocalPlaylist, list_playlists, create_playlist, add_playlist_track, remove_playlist_track, delete_playlist};

use std::path::PathBuf;
pub use library::{LocalTrack, import_local_track, list_local_tracks};

uniffi::setup_scaffolding!();

#[derive(Debug, uniffi::Error)]
pub enum CoreError {
    Storage { detail: String },
    Network { detail: String },
}

impl std::fmt::Display for CoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self { Self::Storage { detail } | Self::Network { detail } => f.write_str(detail) }
    }
}
impl std::error::Error for CoreError {}

#[uniffi::export]
pub fn mobile_core_version() -> String { env!("CARGO_PKG_VERSION").to_owned() }

/// Opens the official Sonora state schema in the host app's private directory.
#[uniffi::export]
pub fn initialize_library(directory: String) -> Result<u64, CoreError> {
    let db = crate::state_db::at(PathBuf::from(directory).join("state.sqlite"));
    let fail = |detail: String| CoreError::Storage { detail };
    let connection = db.open().map_err(|error| fail(error.to_string()))?;
    let tables: i64 = connection.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'playlists'",
        [], |row| row.get(0),
    ).map_err(|error| fail(error.to_string()))?;
    Ok(tables as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn official_schema_is_created_and_reopened() {
        let directory = std::env::temp_dir().join(format!("sonora-mobile-{}", std::process::id()));
        let path = directory.to_string_lossy().into_owned();
        assert_eq!(initialize_library(path.clone()).unwrap(), 1);
        assert!(directory.join("state.sqlite").is_file());
        assert_eq!(initialize_library(path).unwrap(), 1);
        std::fs::remove_dir_all(directory).unwrap();
    }
}
