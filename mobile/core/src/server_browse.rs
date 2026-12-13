//! Read-only server library navigation. Pages are capped to keep playback
//! preparation, FFI transfer and memory consumption bounded on mobile.
use crate::{CoreError, subsonic::RemoteTrack};
pub(crate) const PAGE: usize = 50;

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum BrowseKind { Songs, Albums, Artists, Playlists, Favorites }

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct RemoteCollection {
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub kind: BrowseKind,
}

#[derive(Clone, uniffi::Record)]
pub struct RemotePage {
    pub collections: Vec<RemoteCollection>,
    pub tracks: Vec<RemoteTrack>,
    pub next: Option<u32>,
}

pub(crate) fn invalid() -> CoreError {
    CoreError::Network { detail: "Invalid library page.".into() }
}

pub(crate) fn valid_offset(offset: u32) -> Result<usize,CoreError> {
    if offset > 1_000_000 { return Err(invalid()); }
    Ok(offset as usize)
}

pub(crate) fn next(offset: usize, count: usize) -> Option<u32> {
    (count >= PAGE && offset + PAGE <= 1_000_000).then_some((offset + PAGE) as u32)
}

pub(crate) fn slice<T>(items: Vec<T>, offset: usize) -> (Vec<T>, Option<u32>) {
    let has_more = items.len() > offset.saturating_add(PAGE);
    (items.into_iter().skip(offset).take(PAGE).collect(),
        has_more.then_some((offset + PAGE) as u32))
}

impl RemotePage {
    pub(crate) fn collections(rows: Vec<RemoteCollection>, next: Option<u32>) -> Self {
        Self { collections: rows, tracks: vec![], next }
    }
    pub(crate) fn tracks(rows: Vec<RemoteTrack>, next: Option<u32>) -> Self {
        Self { collections: vec![], tracks: rows, next }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pages_are_bounded_and_exact_at_the_end() {
        let (a,n) = slice((0..101).collect(),0);
        assert_eq!(a,(0..50).collect::<Vec<_>>());
        assert_eq!(n,Some(50));
        let (b,n) = slice((0..101).collect(),50);
        assert_eq!(b,(50..100).collect::<Vec<_>>());
        assert_eq!(n,Some(100));
        let (c,n) = slice((0..101).collect(),100);
        assert_eq!(c,vec![100]); assert_eq!(n,None);
        assert!(valid_offset(u32::MAX).is_err());
    }
}
