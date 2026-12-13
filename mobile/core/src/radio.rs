//! Personal radio stations, stored in the upstream Sonora state schema.
use crate::CoreError;
use std::{path::PathBuf, time::{SystemTime, UNIX_EPOCH}};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct MobileRadioStation {
    pub id: String,
    pub name: String,
    pub address: String,
}

fn error(e: impl std::fmt::Display) -> CoreError {
    CoreError::Storage { detail: e.to_string() }
}

fn checked_address(raw: &str) -> Result<String, CoreError> {
    let message = "Enter a public HTTPS audio stream URL without credentials, query parameters or a fragment.";
    if raw.len() > 2048 || raw.chars().any(char::is_control) {
        return Err(error(message));
    }
    let url = url::Url::parse(raw.trim()).map_err(|_| error(message))?;
    if url.scheme() != "https" || url.host_str().is_none()
        || !url.username().is_empty() || url.password().is_some()
        || url.query().is_some() || url.fragment().is_some() {
        return Err(error(message));
    }
    Ok(url.to_string())
}

#[uniffi::export]
pub fn list_mobile_radio_stations(directory: String) -> Result<Vec<MobileRadioStation>, CoreError> {
    let db = crate::state_db::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let mut stmt = conn.prepare("SELECT id, name, address FROM radio_stations ORDER BY added_at, rowid").map_err(error)?;
    let rows = stmt.query_map([], |row| Ok(MobileRadioStation {
        id: row.get(0)?, name: row.get(1)?, address: row.get(2)?,
    })).map_err(error)?.collect::<Result<Vec<_>,_>>().map_err(error)?;
    Ok(rows.into_iter().filter(|row| checked_address(&row.address).is_ok()).collect())
}

#[uniffi::export]
pub fn add_mobile_radio_station(directory: String, name: String, address: String) -> Result<MobileRadioStation, CoreError> {
    let name = name.trim().to_owned();
    if name.is_empty() || name.chars().count() > 120 || name.chars().any(char::is_control) {
        return Err(error("Enter a station name of 1–120 characters."));
    }
    let address = checked_address(&address)?;
    let db = crate::state_db::at(PathBuf::from(directory).join("state.sqlite"));
    let conn = db.open().map_err(error)?;
    let id = format!("mobile-{:016x}{:016x}", fastrand::u64(..), fastrand::u64(..));
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() as i64;
    conn.execute("INSERT INTO radio_stations (id, name, address, added_at) VALUES (?1, ?2, ?3, ?4)",
        (&id, &name, &address, now)).map_err(error)?;
    Ok(MobileRadioStation { id, name, address })
}

#[uniffi::export]
pub fn delete_mobile_radio_station(directory: String, id: String) -> Result<(), CoreError> {
    let db = crate::state_db::at(PathBuf::from(directory).join("state.sqlite"));
    let mut conn = db.open().map_err(error)?;
    let tx = conn.transaction().map_err(error)?;
    tx.execute("DELETE FROM radio_station_order WHERE station=?1", [&id]).map_err(error)?;
    tx.execute("DELETE FROM radio_station_covers WHERE station=?1", [&id]).map_err(error)?;
    tx.execute("DELETE FROM radio_stations WHERE id=?1", [&id]).map_err(error)?;
    tx.commit().map_err(error)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn round_trip_and_reject_unsafe_or_authenticated_urls() {
        let root = std::env::temp_dir().join(format!("sonora-radio-{:016x}", fastrand::u64(..)));
        let dir = root.to_string_lossy().into_owned();
        for raw in ["file:///tmp/a", "http://example.org/radio", "https://user:pass@example.org/live",
                    "https://example.org/live?token=secret", "https://example.org/live#private"] {
            assert!(add_mobile_radio_station(dir.clone(), "Radio".into(), raw.into()).is_err());
        }
        let row = add_mobile_radio_station(dir.clone(), " Test ".into(), "https://example.org/live.mp3".into()).unwrap();
        assert_eq!(row.name, "Test");
        assert_eq!(list_mobile_radio_stations(dir.clone()).unwrap(), vec![row.clone()]);
        delete_mobile_radio_station(dir.clone(), row.id).unwrap();
        assert!(list_mobile_radio_stations(dir).unwrap().is_empty());
        std::fs::remove_dir_all(root).unwrap();
    }
}
