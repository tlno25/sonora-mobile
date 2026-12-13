//! Explicit offline copies of user-authorized personal server audio.
//! Never write the server URL, authentication token, or account data to disk.
use crate::{CoreError, library::{self,LocalTrack}, subsonic};
use lofty::{config::ParseOptions,file::{AudioFile,FileType,TaggedFileExt},probe::Probe};
use std::{fs,io::Write,path::{Path,PathBuf},time::Duration};

const MAX_BYTES:u64=256*1024*1024;

fn network(detail:&str)->CoreError { CoreError::Network {detail:detail.into()} }
fn disk(_:std::io::Error)->CoreError {CoreError::Storage {detail:"Could not save offline audio. Check available storage.".into()}}

struct Pending {
    id:String,
    path:PathBuf,
    root:PathBuf,
}
impl Pending {
    fn new(directory:&str)->Result<Self,CoreError> {
        let root=Path::new(directory).join("Music");
        fs::create_dir_all(&root).map_err(disk)?;
        let id=format!("{:016x}{:016x}",fastrand::u64(..),fastrand::u64(..));
        let path=root.join(format!(".download-{id}"));
        fs::create_dir(&path).map_err(disk)?;
        Ok(Self{id,path,root})
    }
    fn publish(&self,title:&str)->Result<LocalTrack,CoreError> {
        let source=self.path.join("audio.part");
        let tagged=Probe::open(&source).ok().and_then(|p|p.guess_file_type().ok())
            .and_then(|p|p.options(ParseOptions::new().read_cover_art(false)).read().ok())
            .ok_or_else(||network("Server did not return a supported audio file."))?;
        if tagged.properties().duration().is_zero() {return Err(network("Downloaded audio has no valid duration."));}
        let extension=match tagged.file_type() {
            FileType::Mpeg=>"mp3",FileType::Flac=>"flac",FileType::Mp4=>"m4a",
            FileType::Wav=>"wav",FileType::Aiff=>"aiff",FileType::Aac=>"aac",
            FileType::Vorbis=>"ogg",FileType::Opus=>"opus",
            _=>return Err(network("Downloaded audio format is not supported.")),
        };
        let mut safe=String::new();
        for c in title.chars().filter(|c|!c.is_control() && !matches!(*c,'/'|'\\'|':')) {
            if safe.len()+c.len_utf8()>180 {break;}
            safe.push(c);
        }
        let title=safe;
        let title=title.trim().trim_matches('.');
        let name=format!("{}.{extension}",if title.is_empty(){"Audio"}else{title});
        fs::rename(source,self.path.join(&name)).map_err(disk)?;
        let final_dir=self.root.join(&self.id);
        fs::rename(&self.path,&final_dir).map_err(disk)?;
        Ok(library::describe(self.id.clone(),final_dir.join(name)))
    }
}
impl Drop for Pending {
    fn drop(&mut self){let _=fs::remove_dir_all(&self.path);}
}

pub(crate) fn download(directory:String,stream:String,title:String)->Result<LocalTrack,CoreError>{
    let url=url::Url::parse(&stream).map_err(|_|network("Invalid stream address."))?;
    if url.scheme()!="https" || url.host_str().is_none() || !url.username().is_empty() || url.password().is_some() {
        return Err(network("Only authenticated HTTPS audio downloads are supported."));
    }
    let pending=Pending::new(&directory)?;
    subsonic::runtime()?.block_on(async {
        let http=subsonic::secure_http_with_timeout(Duration::from_secs(180))?;
        let mut response=http.get(url).send().await.map_err(|_|network("Audio download failed."))?;
        if response.status()!=reqwest::StatusCode::OK {return Err(network("Server rejected the audio download."));}
        if response.content_length().is_some_and(|n|n>MAX_BYTES) {return Err(network("Audio exceeds the 256 MiB download limit."));}
        let mut file=fs::OpenOptions::new().write(true).create_new(true).open(pending.path.join("audio.part")).map_err(disk)?;
        let mut written=0u64;
        while let Some(chunk)=response.chunk().await.map_err(|_|network("Audio download was interrupted."))? {
            written=written.saturating_add(chunk.len() as u64);
            if written>MAX_BYTES{return Err(network("Audio exceeds the 256 MiB download limit."));}
            file.write_all(&chunk).map_err(disk)?;
        }
        file.sync_all().map_err(disk)?;
        drop(file);
        pending.publish(&title)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn staged_audio_is_validated_and_published_without_urls() {
        let root=std::env::temp_dir().join(format!("sonora-offline-{:016x}",fastrand::u64(..)));
        let dir=root.to_string_lossy().into_owned();
        {
            let p=Pending::new(&dir).unwrap();
            fs::write(p.path.join("audio.part"),b"<html>Not audio</html>").unwrap();
            assert!(p.publish("../bad").is_err());
        }
        assert_eq!(fs::read_dir(root.join("Music")).unwrap().count(),0);
        let p=Pending::new(&dir).unwrap();
        let mut wave=Vec::new();
        wave.extend(b"RIFF");wave.extend(16036u32.to_le_bytes());wave.extend(b"WAVEfmt ");
        wave.extend(16u32.to_le_bytes());wave.extend(1u16.to_le_bytes());wave.extend(1u16.to_le_bytes());
        wave.extend(8000u32.to_le_bytes());wave.extend(16000u32.to_le_bytes());wave.extend(2u16.to_le_bytes());
        wave.extend(16u16.to_le_bytes());wave.extend(b"data");wave.extend(16000u32.to_le_bytes());
        wave.resize(16044,0);
        fs::write(p.path.join("audio.part"),&wave).unwrap();
        let track=p.publish("Ocean Signals").unwrap();
        assert_eq!(track.title,"Ocean Signals");
        assert_eq!(track.duration_ms,1000);
        assert_eq!(fs::read(&track.path).unwrap(),wave);
        assert_eq!(library::list_local_tracks(dir.clone()).unwrap(),vec![track]);
        drop(p);
        assert_eq!(fs::read_dir(root.join("Music")).unwrap().count(),1);
        fs::remove_dir_all(root).unwrap();
    }
}
