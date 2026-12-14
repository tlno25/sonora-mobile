//! Mobile byte-source adapter for the upstream Sonora YouTube stream.
//! Keep signed media locations inside ytmusic, with no exported audio URL,
//! browser interception, or persistent downloaded track.
use crate::{CoreError, subsonic};
use std::{
    fs::{File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};

const MAX_BYTES: u64 = 256 * 1024 * 1024;
const MAX_READ: u32 = 256 * 1024;
fn failed(detail: &str) -> CoreError { CoreError::Network { detail: detail.into() } }

struct Spool {
    file: File,
    received: u64,
    stream: ytmusic::AudioStream,
    failed: bool,
}

#[derive(uniffi::Object)]
pub struct YoutubeAudio {
    // The locator inside AudioStream weakly references its authenticated client.
    _account: Arc<ytmusic::YtMusic>,
    total: u64,
    duration_ms: u64,
    state: Mutex<Spool>,
}

fn temporary_file(directory: &str) -> Result<File, CoreError> {
    // This is an app-private cache directory supplied by the native player.
    // Unlink before receiving audio so even a process crash leaves no recording.
    let path = Path::new(directory).join(format!("sonora-stream-{:032x}", fastrand::u128(..)));
    let file = OpenOptions::new().read(true).write(true).create_new(true).open(&path)
        .map_err(|_| failed("Unable to create temporary playback buffer."))?;
    std::fs::remove_file(&path).map_err(|_| failed("Unable to open anonymous playback buffer."))?;
    Ok(file)
}

impl YoutubeAudio {
    pub(crate) fn open(account: Arc<ytmusic::YtMusic>, id: &str, directory: &str) -> Result<Arc<Self>, CoreError> {
        // Same stream acquisition as the desktop provider. Leave provider
        // authorization, format selection and network handling to the pinned library.
        let (format, stream) = subsonic::runtime()?.block_on(async {
            tokio::time::timeout(Duration::from_secs(30), account.open_audio_within(id, None)).await
        }).map_err(|_| failed("YouTube Music playback timed out."))?
          .map_err(|_| failed("YouTube Music could not open this track."))?;
        if !format.mime.starts_with("audio/mp4") || !format.codec.starts_with("mp4a") {
            return Err(failed("This YouTube Music audio format is not supported on mobile."));
        }
        let total = stream.total().filter(|n| *n > 0 && *n <= MAX_BYTES)
            .ok_or_else(|| failed("The audio stream has an unsupported size."))?;
        let duration_ms = format.duration.map(|d| d.as_millis().min(u64::MAX as u128) as u64).unwrap_or(0);
        Ok(Arc::new(Self {
            _account: account, total, duration_ms,
            state: Mutex::new(Spool { file: temporary_file(directory)?, received: 0, stream, failed: false }),
        }))
    }
}

#[uniffi::export]
impl YoutubeAudio {
    pub fn total_bytes(&self) -> u64 { self.total }
    pub fn duration_ms(&self) -> u64 { self.duration_ms }

    /// Read at an absolute byte offset. Native decoders are free to seek
    /// backwards. A forward seek waits for the corresponding upstream bytes.
    /// No complete-file download is required before playback starts.
    pub fn read_at(&self, offset: u64, length: u32) -> Result<Vec<u8>, CoreError> {
        if offset > self.total || length > MAX_READ {
            return Err(failed("Invalid playback read range."));
        }
        let end = offset.saturating_add(length as u64).min(self.total);
        if end == offset { return Ok(Vec::new()); }
        let mut state = self.state.lock().map_err(|_| failed("Playback buffer is unavailable."))?;
        if state.failed { return Err(failed("The audio stream was interrupted.")); }
        let result = (|| {
            let deadline = std::time::Instant::now() + Duration::from_secs(45);
            while state.received < end {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                if remaining.is_zero() { return Err(failed("Audio stream timed out.")); }
                let chunk = subsonic::runtime()?.block_on(async {
                    tokio::time::timeout(remaining.min(Duration::from_secs(30)), state.stream.chunk()).await
                }).map_err(|_| failed("Audio stream timed out."))?
                  .map_err(|_| failed("The audio stream was interrupted."))?
                  .ok_or_else(|| failed("The audio stream ended early."))?;
                if chunk.is_empty() || chunk.len() as u64 > self.total - state.received {
                    return Err(failed("Invalid audio stream length."));
                }
                let received = state.received;
                state.file.seek(SeekFrom::Start(received)).and_then(|_| state.file.write_all(&chunk))
                    .map_err(|_| failed("Unable to buffer audio."))?;
                state.received += chunk.len() as u64;
            }
            let mut data = vec![0; (end - offset) as usize];
            state.file.seek(SeekFrom::Start(offset)).and_then(|_| state.file.read_exact(&mut data))
                .map_err(|_| failed("Unable to read buffered audio."))?;
            Ok(data)
        })();
        if result.is_err() { state.failed = true; }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn playback_buffer_is_unlinked_and_seekable() {
        let dir = std::env::temp_dir().join(format!("sonora-buffer-test-{:032x}", fastrand::u128(..)));
        std::fs::create_dir(&dir).unwrap();
        let mut file = temporary_file(dir.to_str().unwrap()).unwrap();
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
        file.write_all(b"test audio").unwrap();
        file.seek(SeekFrom::Start(5)).unwrap();
        let mut bytes = [0; 5];
        file.read_exact(&mut bytes).unwrap();
        assert_eq!(&bytes, b"audio");
        drop(file);
        std::fs::remove_dir(dir).unwrap();
    }
}
