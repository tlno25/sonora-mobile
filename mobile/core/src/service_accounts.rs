//! Account metadata and authenticated playback sessions. Cookies are
//! explicitly supplied by the owner and remain in memory; OAuth grants use
//! provider-approved system-browser/OS authorization with minimal scopes.
use crate::{CoreError,service_links::{parse_service_link,PublicProvider,ServiceLink},subsonic};
use base64::{Engine as _,engine::general_purpose::URL_SAFE_NO_PAD};
use ring::{digest,rand::{SecureRandom,SystemRandom}};
use serde_json::Value;
use std::{sync::{Arc,Mutex},time::{Duration,Instant}};
use url::Url;

const SPOTIFY_REDIRECT:&str="sonora-mobile://account/spotify";
const GOOGLE_SCOPE:&str="https://www.googleapis.com/auth/youtube.readonly";
const SPOTIFY_SCOPE:&str="user-library-read playlist-read-private playlist-read-collaborative user-read-recently-played";
const PAGE:usize=50;
fn fail(message:&str)->CoreError{CoreError::Network{detail:message.into()}}
fn invalid()->CoreError{fail("Invalid or expired account authorization.")}
fn random_secret()->Result<String,CoreError>{
    let mut bytes=[0u8;32];
    SystemRandom::new().fill(&mut bytes).map_err(|_|invalid())?;
    Ok(URL_SAFE_NO_PAD.encode(bytes))
}
fn valid_client(provider:PublicProvider,client:&str)->bool {
    match provider {
        PublicProvider::Spotify=>client.len()==32&&client.bytes().all(|b|b.is_ascii_hexdigit()),
        PublicProvider::Youtube=>client.len()<200&&client.strip_suffix(".apps.googleusercontent.com")
            .is_some_and(|s|!s.is_empty()&&s.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'-')),
    }
}
fn redirect(provider:PublicProvider,client:&str)->String{
    match provider {
        PublicProvider::Spotify=>SPOTIFY_REDIRECT.into(),
        PublicProvider::Youtube=>format!("com.googleusercontent.apps.{}:/oauth2redirect",client.trim_end_matches(".apps.googleusercontent.com")),
    }
}

#[derive(uniffi::Object)]
pub struct ServiceAuthorization {
    provider:PublicProvider,
    client:String,
    redirect:String,
    url:String,
    state:String,
    verifier:Mutex<Option<String>>,
    created:Instant,
}
#[uniffi::export]
impl ServiceAuthorization {
    pub fn authorization_url(&self)->String{self.url.clone()}
    pub fn callback_scheme(&self)->String{self.redirect.split(':').next().unwrap_or_default().into()}
    pub fn finish(&self,callback:String)->Result<Arc<ServiceAccount>,CoreError>{
        if self.created.elapsed()>Duration::from_secs(600){return Err(invalid());}
        let code=callback_code(&callback,&self.redirect,&self.state)?;
        let verifier=self.verifier.lock().unwrap_or_else(|e|e.into_inner()).take().ok_or_else(invalid)?;
        let provider=self.provider;
        let endpoint=if provider==PublicProvider::Spotify{"https://accounts.spotify.com/api/token"}else{"https://oauth2.googleapis.com/token"};
        let fields=[("grant_type","authorization_code"),("client_id",&self.client),("code",&code),("redirect_uri",&self.redirect),("code_verifier",&verifier)];
        let token=subsonic::runtime()?.block_on(exchange(endpoint,&fields,None))?;
        ServiceAccount::authorized(provider,self.client.clone(),token)
    }
}
#[uniffi::export]
pub fn begin_service_authorization(provider:PublicProvider,client_id:String)->Result<Arc<ServiceAuthorization>,CoreError>{
    if !valid_client(provider,&client_id){return Err(fail("Enter the registered OAuth Client ID for this app."));}
    let verifier=random_secret()?;
    let state=random_secret()?;
    let challenge=URL_SAFE_NO_PAD.encode(digest::digest(&digest::SHA256,verifier.as_bytes()).as_ref());
    let redirect=redirect(provider,&client_id);
    let (endpoint,scope)=if provider==PublicProvider::Spotify{("https://accounts.spotify.com/authorize",SPOTIFY_SCOPE)}else{("https://accounts.google.com/o/oauth2/v2/auth",GOOGLE_SCOPE)};
    let mut url=Url::parse(endpoint).map_err(|_|invalid())?;
    url.query_pairs_mut().extend_pairs([("client_id",client_id.as_str()),("response_type","code"),("redirect_uri",&redirect),("scope",scope),
        ("state",&state),("code_challenge_method","S256"),("code_challenge",&challenge)]);
    if provider==PublicProvider::Youtube {url.query_pairs_mut().append_pair("access_type","offline").append_pair("prompt","consent");}
    Ok(Arc::new(ServiceAuthorization{provider,client:client_id,redirect,url:url.to_string(),state,verifier:Mutex::new(Some(verifier)),created:Instant::now()}))
}
fn callback_code(raw:&str,redirect:&str,state:&str)->Result<String,CoreError>{
    if raw.len()>8192{return Err(invalid());}
    let mut url=Url::parse(raw).map_err(|_|invalid())?;
    if url.fragment().is_some(){return Err(invalid());}
    let mut found_state=None;let mut code=None;
    for (k,v) in url.query_pairs(){
        match k.as_ref(){
            "state" if found_state.is_none()=>found_state=Some(v.into_owned()),
            "code" if code.is_none()=>code=Some(v.into_owned()),
            "state"|"code"|"error"=>return Err(invalid()),
            _=>{}
        }
    }
    url.set_query(None);
    if url.as_str()!=redirect||found_state.as_deref()!=Some(state){return Err(invalid());}
    code.filter(|c|!c.is_empty()&&c.len()<4096).ok_or_else(invalid)
}

#[derive(Clone)]
struct Token {access:String,refresh:Option<String>,expires:Instant}
async fn response_json(response:reqwest::Response)->Result<Value,CoreError>{
    let mut response=response.error_for_status().map_err(|_|fail("The provider rejected this request. Reconnect or check API permissions."))?;
    let mut bytes=Vec::new();
    while let Some(chunk)=response.chunk().await.map_err(|_|fail("Could not read provider response."))?{
        if bytes.len()+chunk.len()>8*1024*1024{return Err(fail("Provider response exceeded the size limit."));}
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|_|fail("Invalid provider response."))
}
async fn exchange(endpoint:&str,fields:&[(&str,&str)],old_refresh:Option<String>)->Result<Token,CoreError>{
    let body=url::form_urlencoded::Serializer::new(String::new()).extend_pairs(fields.iter().copied()).finish();
    let response=subsonic::secure_http()?.post(endpoint).header("Content-Type","application/x-www-form-urlencoded")
        .body(body).send().await.map_err(|_|invalid())?;
    let value=response_json(response).await?;
    let access=value["access_token"].as_str().filter(|s|!s.is_empty()&&s.len()<8192).ok_or_else(invalid)?.to_owned();
    let refresh=value["refresh_token"].as_str().filter(|s|!s.is_empty()&&s.len()<8192).map(str::to_owned).or(old_refresh);
    let ttl=value["expires_in"].as_u64().unwrap_or(3600).clamp(60,86400);
    Ok(Token{access,refresh,expires:Instant::now()+Duration::from_secs(ttl.saturating_sub(30))})
}

enum Backend{OAuth{client:String,token:Mutex<Token>},YoutubeCookie(Arc<ytmusic::YtMusic>)}
#[derive(uniffi::Object)]
pub struct ServiceAccount {provider:PublicProvider,backend:Backend,name:String,
    pages:Mutex<Vec<(AccountBrowse,String,Option<String>,Instant,AccountPage)>>,
    feed:Mutex<Option<(Instant,Vec<AccountShelf>)>>,
    refresh:tokio::sync::Mutex<()>,
    revision:std::sync::atomic::AtomicU64,
}

#[derive(Clone,Copy,Debug,PartialEq,Eq,uniffi::Enum)]
pub enum AccountBrowse {Favorites,Playlists,Search,PlaylistItems,Albums,AlbumItems}
#[derive(Clone,uniffi::Record)]
pub struct AccountPage {pub items:Vec<ServiceLink>,pub next:Option<String>}

fn link(raw:String,title:&str,subtitle:&str)->Option<ServiceLink>{
    let mut item=parse_service_link(raw).ok()?;
    item.title=title.chars().take(512).collect();item.subtitle=subtitle.chars().take(512).collect();Some(item)
}
/// Only public provider artwork hosts; never attach a session token or cookie.
fn public_artwork(raw:&str)->Option<String>{
    let url=Url::parse(raw).ok()?;
    let host=url.host_str()?;
    let permitted=["ytimg.com","googleusercontent.com","ggpht.com","scdn.co","spotifycdn.com"]
        .iter().any(|domain|host==*domain||host.ends_with(&format!(".{domain}")));
    (permitted&&url.scheme()=="https"&&url.username().is_empty()&&url.password().is_none()
        &&url.port().is_none()&&raw.len()<=2048).then(||url.to_string())
}
/// Bounded, credential-free cover download for the native thumbnail views.
#[uniffi::export]
pub fn service_artwork(address:String)->Result<Vec<u8>,CoreError>{
    let address=public_artwork(&address).ok_or_else(invalid)?;
    subsonic::runtime()?.block_on(async {
        let mut response=subsonic::secure_http()?.get(address).send().await.map_err(|_|fail("Artwork unavailable."))?
            .error_for_status().map_err(|_|fail("Artwork unavailable."))?;
        const MAX:usize=2*1024*1024;
        if response.content_length().is_some_and(|n|n>MAX as u64){return Err(fail("Artwork too large."));}
        let mut bytes=Vec::new();
        while let Some(chunk)=response.chunk().await.map_err(|_|fail("Artwork unavailable."))?{
            if chunk.len()>MAX.saturating_sub(bytes.len()){return Err(fail("Artwork too large."));}
            bytes.extend_from_slice(&chunk);
        }
        Ok(bytes)
    })
}
fn with_art(mut item:ServiceLink,raw:Option<&str>)->ServiceLink{
    item.artwork_url=raw.and_then(public_artwork);item
}
fn yt_album(row:ytmusic::Album)->Option<ServiceLink>{
    let id=row.playlist_id?;
    let item=youtube_playlist(&id,&row.title,&row.artists.iter().map(|a|a.name.as_str()).collect::<Vec<_>>().join(", "))?;
    Some(with_art(item,row.thumbnails.first().map(|t|t.url.as_str())))
}
fn yt_playlist(row:ytmusic::Playlist)->Option<ServiceLink>{
    let item=youtube_playlist(&row.id,&row.title,row.author.as_deref().unwrap_or(""))?;
    Some(with_art(item,row.thumbnails.first().map(|t|t.url.as_str())))
}
fn spotify_album(row:&Value)->Option<ServiceLink>{
    let id=row["id"].as_str()?;
    let artists=row["artists"].as_array().map(|a|a.iter().filter_map(|x|x["name"].as_str()).collect::<Vec<_>>().join(", ")).unwrap_or_default();
    Some(with_art(link(format!("spotify:album:{id}"),row["name"].as_str()?,&artists)?,row["images"][0]["url"].as_str()))
}

#[derive(Clone,uniffi::Record)]
pub struct AccountShelf {pub title:String,pub items:Vec<ServiceLink>}

fn youtube_home(value:&Value)->Vec<AccountShelf>{
    use ytmusic::parse;
    let mut shelves=Vec::new();
    for shelf in parse::find_renderers(value,"musicCarouselShelfRenderer").into_iter().take(20){
        let title=shelf["header"]["musicCarouselShelfBasicHeaderRenderer"]["title"]["runs"][0]["text"].as_str().unwrap_or("Discover");
        if title=="Music videos for you"{continue;}
        let Some(contents)=shelf["contents"].as_array() else{continue};
        let mut items=Vec::new();
        for node in contents.iter().take(24){
            let item=parse::two_row_playlist(node).and_then(yt_playlist)
                .or_else(||parse::two_row_album(node).and_then(yt_album))
                .or_else(||parse::list_item_track(node).and_then(youtube_track))
                .or_else(||{
                    let r=&node["musicTwoRowItemRenderer"];
                    let id=r["thumbnailOverlay"]["musicItemThumbnailOverlayRenderer"]["content"]["musicPlayButtonRenderer"]["playNavigationEndpoint"]["watchEndpoint"]["videoId"].as_str()
                        .or_else(||r["navigationEndpoint"]["watchEndpoint"]["videoId"].as_str())?;
                    let title=r["title"]["runs"][0]["text"].as_str()?;
                    let subtitle=r["subtitle"]["runs"].as_array().map(|runs|runs.iter().filter_map(|v|v["text"].as_str()).collect::<String>()).unwrap_or_default();
                    let art=parse::thumbnails(r);
                    Some(with_art(link(format!("https://www.youtube.com/watch?v={id}"),title,&subtitle)?,art.first().map(|t|t.url.as_str())))
                });
            if let Some(item)=item{
                if !items.iter().any(|old:&ServiceLink|old.id==item.id&&old.kind==item.kind){items.push(item);}
            }
        }
        if !items.is_empty(){shelves.push(AccountShelf{title:title.chars().take(160).collect(),items});}
    }
    // Match the desktop's leading shelves while keeping provider order otherwise.
    shelves.sort_by_key(|s|match s.title.as_str(){"Listen again"=>0,"From your library"=>1,"Recaps"=>2,"Quick picks"=>3,_=>4});
    shelves
}
fn youtube_track(row:ytmusic::Track)->Option<ServiceLink>{
    if !row.available{return None;}
    Some(with_art(link(format!("https://www.youtube.com/watch?v={}",row.video_id?),&row.title,&row.artists.iter().map(|a|a.name.as_str()).collect::<Vec<_>>().join(", "))?,row.thumbnails.first().map(|t|t.url.as_str())))
}
fn youtube_playlist(id:&str,title:&str,subtitle:&str)->Option<ServiceLink>{
    link(format!("https://www.youtube.com/playlist?list={id}"),title,subtitle)
}
fn spotify_track(row:&Value)->Option<ServiceLink>{
    if row["is_local"].as_bool()==Some(true)||row["type"].as_str().is_some_and(|kind|kind!="track"){return None;}
    let id=row["id"].as_str()?;
    let artists=row["artists"].as_array().map(|rows|rows.iter().filter_map(|a|a["name"].as_str()).collect::<Vec<_>>().join(", ")).unwrap_or_default();
    Some(with_art(link(format!("spotify:track:{id}"),row["name"].as_str()?,&artists)?,row["album"]["images"][0]["url"].as_str()))
}
fn offset(cursor:Option<&str>)->Result<usize,CoreError>{
    let n=match cursor{Some(c)=>c.parse::<usize>().map_err(|_|invalid())?,None=>0};
    if n>10000{return Err(invalid());}Ok(n)
}
fn local_page(items:Vec<ServiceLink>,start:usize)->AccountPage{
    let next=(items.len()>start+PAGE&&start+PAGE<=10000).then(||(start+PAGE).to_string());
    AccountPage{items:items.into_iter().skip(start).take(PAGE).collect(),next}
}
async fn get_json(provider:PublicProvider,token:&str,path:&str,query:&[(&str,&str)])->Result<Value,CoreError>{
    let base=if provider==PublicProvider::Spotify{"https://api.spotify.com/v1/"}else{"https://www.googleapis.com/youtube/v3/"};
    let mut url=Url::parse(&format!("{base}{path}")).map_err(|_|invalid())?;
    url.query_pairs_mut().extend_pairs(query.iter().copied());
    let response=subsonic::secure_http()?.get(url).bearer_auth(token).send().await.map_err(|_|fail("Could not connect to provider."))?;
    response_json(response).await
}
impl ServiceAccount {
    fn authorized(provider:PublicProvider,client:String,token:Token)->Result<Arc<Self>,CoreError>{
        let name=subsonic::runtime()?.block_on(async{
            let data=if provider==PublicProvider::Spotify {
                get_json(provider,&token.access,"me",&[]).await?
            } else { get_json(provider,&token.access,"channels",&[("mine","true"),("part","snippet")]).await? };
            let name=if provider==PublicProvider::Spotify{data["display_name"].as_str().or(data["id"].as_str())}
                else{data["items"][0]["snippet"]["title"].as_str()};
            name.filter(|n|!n.is_empty()).map(str::to_owned).ok_or_else(||fail("No authorized music account was found."))
        })?;
        Ok(Arc::new(Self{provider,name,backend:Backend::OAuth{client,token:Mutex::new(token)},pages:Mutex::new(Vec::new()),feed:Mutex::new(None),refresh:tokio::sync::Mutex::new(()),revision:std::sync::atomic::AtomicU64::new(0)}))
    }
    async fn access(&self)->Result<String,CoreError>{
        let Backend::OAuth{client,token}= &self.backend else{return Err(invalid())};
        let old=token.lock().unwrap_or_else(|e|e.into_inner()).clone();
        if Instant::now()<old.expires{return Ok(old.access);}
        // A newly opened home/library page may overlap a previous request.
        // Serialize refresh-token rotation and recheck after taking the lock.
        let _refresh=self.refresh.lock().await;
        let old=token.lock().unwrap_or_else(|e|e.into_inner()).clone();
        if Instant::now()<old.expires{return Ok(old.access);}
        let refresh=old.refresh.ok_or_else(||fail("Authorization expired. Sign in again."))?;
        let endpoint=if self.provider==PublicProvider::Spotify{"https://accounts.spotify.com/api/token"}else{"https://oauth2.googleapis.com/token"};
        let fresh=exchange(endpoint,&[("grant_type","refresh_token"),("refresh_token",&refresh),("client_id",client)],Some(refresh.clone())).await?;
        let value=fresh.access.clone();*token.lock().unwrap_or_else(|e|e.into_inner())=fresh;Ok(value)
    }
    async fn browse_oauth(&self,kind:AccountBrowse,query:&str,parent:&str,cursor:Option<&str>)->Result<AccountPage,CoreError>{
        let token=self.access().await?;
        if self.provider==PublicProvider::Spotify {
            let start=offset(cursor)?;
            let start_text=start.to_string();
            // Personal API search supports at most 10 results per request.
            let limit=if kind==AccountBrowse::Search{10}else{PAGE};
            let limit_text=limit.to_string();
            let mut parameters=vec![("limit",limit_text.as_str()),("offset",start_text.as_str())];
            let path=match kind{
                AccountBrowse::Favorites=>"me/tracks".into(),
                AccountBrowse::Playlists=>"me/playlists".into(),
                AccountBrowse::Albums=>"me/albums".into(),
                AccountBrowse::AlbumItems=>{
                    let item=parse_service_link(format!("spotify:album:{parent}"))?;
                    format!("albums/{}/tracks",item.id)
                },
                AccountBrowse::Search=>{parameters.extend([("type","track"),("q",query)]);"search".into()},
                AccountBrowse::PlaylistItems=>{
                    let item=parse_service_link(format!("spotify:playlist:{parent}"))?;
                    format!("playlists/{}/items",item.id)
                }
            };
            let data=get_json(self.provider,&token,&path,&parameters).await?;
            let page=if kind==AccountBrowse::Search{&data["tracks"]}else{&data};
            let rows=page["items"].as_array().ok_or_else(||fail("Provider returned no library page."))?;
            let items=rows.iter().take(limit).filter_map(|row|{
                match kind{
                    AccountBrowse::Playlists=>Some(with_art(link(format!("spotify:playlist:{}",row["id"].as_str()?),row["name"].as_str()?,row["owner"]["display_name"].as_str().unwrap_or(""))?,row["images"][0]["url"].as_str())),
                    AccountBrowse::Albums=>spotify_album(&row["album"]),
                    AccountBrowse::AlbumItems=>spotify_track(row),
                    AccountBrowse::Favorites=>spotify_track(&row["track"]),
                    AccountBrowse::PlaylistItems=>spotify_track(row.get("item").or_else(||row.get("track")).unwrap_or(&Value::Null)),
                    AccountBrowse::Search=>spotify_track(row),
                }
            }).collect();
            let next=(page["next"].is_string()&&start+limit<=10000).then(||(start+limit).to_string());
            return Ok(AccountPage{items,next});
        }
        // YouTube Data API has no saved music-albums collection.
        if matches!(kind,AccountBrowse::Albums|AccountBrowse::AlbumItems){return Ok(AccountPage{items:vec![],next:None});}
        let mut parameters=vec![("part","snippet"),("maxResults","50")];
        if let Some(cursor)=cursor{
            if cursor.len()>1024{return Err(invalid());}parameters.push(("pageToken",cursor));
        }
        let path=match kind{
            AccountBrowse::Favorites=>{parameters.push(("myRating","like"));"videos"},
            AccountBrowse::Playlists=>{parameters.push(("mine","true"));"playlists"},
            AccountBrowse::Search=>{parameters.extend([("q",query),("type","video")]);"search"},
            AccountBrowse::PlaylistItems=>{
                parse_service_link(format!("https://www.youtube.com/playlist?list={parent}"))?;
                parameters.push(("playlistId",parent));"playlistItems"
            },
            AccountBrowse::Albums|AccountBrowse::AlbumItems=>return Ok(AccountPage{items:vec![],next:None}),
        };
        let data=get_json(self.provider,&token,path,&parameters).await?;
        let rows=data["items"].as_array().ok_or_else(||fail("Provider returned no library page."))?;
        let items=rows.iter().take(PAGE).filter_map(|row|{
            let title=row["snippet"]["title"].as_str()?;
            let author=row["snippet"]["channelTitle"].as_str().unwrap_or("");
            let artwork=row["snippet"]["thumbnails"]["medium"]["url"].as_str().or_else(||row["snippet"]["thumbnails"]["default"]["url"].as_str());
            if kind==AccountBrowse::Playlists{return Some(with_art(youtube_playlist(row["id"].as_str()?,title,author)?,artwork));}
            let id=match kind{
                AccountBrowse::Search=>row["id"]["videoId"].as_str(),
                AccountBrowse::PlaylistItems=>row["snippet"]["resourceId"]["videoId"].as_str(),
                _=>row["id"].as_str()
            }?;
            Some(with_art(link(format!("https://www.youtube.com/watch?v={id}"),title,author)?,artwork))
        }).collect();
        Ok(AccountPage{items,next:data["nextPageToken"].as_str().map(str::to_owned)})
    }
}
#[uniffi::export]
impl ServiceAccount {
    pub fn supports_youtube_playback(&self)->bool{
        matches!(&self.backend,Backend::YoutubeCookie(_))
    }
    pub fn open_youtube_audio(&self, id:String, directory:String)->Result<Arc<crate::youtube_audio::YoutubeAudio>,CoreError>{
        let item=parse_service_link(format!("https://www.youtube.com/watch?v={id}"))?;
        if item.id!=id||item.kind!="video"{return Err(invalid());}
        let Backend::YoutubeCookie(api)=&self.backend else{
            return Err(fail("Connect a YouTube Music Cookie account for native playback. Google Data API authorization only provides metadata."));
        };
        crate::youtube_audio::YoutubeAudio::open(api.clone(),&id,&directory)
    }
    pub fn account_name(&self)->String{self.name.clone()}
    // Only the long-lived refresh credential is exported for the host's
    // opt-in encrypted account store. Access tokens are never exported.
    pub fn refresh_credential(&self)->Option<String>{
        if let Backend::OAuth{token,..}=&self.backend {
            token.lock().unwrap_or_else(|e|e.into_inner()).refresh.clone()
        }else{None}
    }
    pub fn browse(&self,kind:AccountBrowse,query:String,parent:String,cursor:Option<String>)->Result<AccountPage,CoreError>{
        if query.len()>512||parent.len()>128||cursor.as_ref().is_some_and(|c|c.len()>1024){return Err(invalid());}
        if kind!=AccountBrowse::Search{
            if let Some((_,_,_,_,page))=self.pages.lock().unwrap_or_else(|e|e.into_inner()).iter().find(|(k,p,c,t,_)|
                *k==kind&&p==&parent&&c==&cursor&&t.elapsed()<Duration::from_secs(120)){
                return Ok(page.clone());
            }
        }
        let revision=self.revision.load(std::sync::atomic::Ordering::Relaxed);
        let page=subsonic::runtime()?.block_on(async{
            match &self.backend{
                Backend::OAuth{..}=>self.browse_oauth(kind,&query,&parent,cursor.as_deref()).await,
                Backend::YoutubeCookie(api)=>{
                    let start=offset(cursor.as_deref())?;
                    if kind==AccountBrowse::PlaylistItems{
                        parse_service_link(format!("https://www.youtube.com/playlist?list={parent}"))?;
                    }
                    let operation=async{
                        let items=match kind{
                            AccountBrowse::Favorites=>api.liked_songs().await.map_err(|_|fail("YouTube Music rejected the session. Sign in again."))?.into_iter().filter_map(youtube_track).collect(),
                            AccountBrowse::Playlists=>api.library_playlists().await.map_err(|_|fail("YouTube Music rejected the session. Sign in again."))?.into_iter().filter_map(yt_playlist).collect(),
                            AccountBrowse::Albums=>api.library_albums().await.map_err(|_|fail("YouTube Music could not load saved albums."))?.into_iter().filter_map(yt_album).collect(),
                            AccountBrowse::AlbumItems=>Vec::new(),
                            AccountBrowse::Search=>api.search_songs_with(&query,false).await.map_err(|_|fail("YouTube Music rejected the session. Sign in again."))?.into_iter().filter_map(youtube_track).collect(),
                            AccountBrowse::PlaylistItems=>api.playlist(&parent).await.map_err(|_|fail("YouTube Music rejected the session. Sign in again."))?.tracks.into_iter().filter_map(youtube_track).collect(),
                        };
                        Ok::<_,CoreError>(local_page(items,start))
                    };
                    tokio::time::timeout(Duration::from_secs(25),operation).await.map_err(|_|fail("YouTube Music timed out."))?
                }
            }
        })?;
        if kind!=AccountBrowse::Search{
            let mut pages=self.pages.lock().unwrap_or_else(|e|e.into_inner());
            if revision!=self.revision.load(std::sync::atomic::Ordering::Relaxed){return Ok(page);}
            pages.retain(|(k,p,c,t,_)|t.elapsed()<Duration::from_secs(120)&&!(*k==kind&&p==&parent&&c==&cursor));
            if pages.len()>=24{pages.remove(0);}
            pages.push((kind,parent,cursor,Instant::now(),page.clone()));
        }
        Ok(page)
    }

    /// First provider feed page, kept separate from saved library sections.
    pub fn home_feed(&self)->Result<Vec<AccountShelf>,CoreError>{
        if let Some((_,shelves))=self.feed.lock().unwrap_or_else(|e|e.into_inner()).as_ref().filter(|(t,_)|t.elapsed()<Duration::from_secs(120)){
            return Ok(shelves.clone());
        }
        let revision=self.revision.load(std::sync::atomic::Ordering::Relaxed);
        let shelves=subsonic::runtime()?.block_on(async{
            match &self.backend{
                Backend::YoutubeCookie(api)=>{
                    let value=tokio::time::timeout(Duration::from_secs(25),api.execute("browse",ytmusic::Client::Music,serde_json::json!({"browseId":"FEmusic_home"})))
                        .await.map_err(|_|fail("YouTube Music feed timed out."))?
                        .map_err(|_|fail("YouTube Music could not load its home feed."))?;
                    Ok::<_,CoreError>(youtube_home(&value))
                },
                Backend::OAuth{..} if self.provider==PublicProvider::Spotify=>{
                    let token=self.access().await?;
                    let value=get_json(self.provider,&token,"me/player/recently-played",&[("limit","20")]).await?;
                    let mut seen=std::collections::HashSet::new();
                    let items=value["items"].as_array().into_iter().flatten().filter_map(|row|spotify_track(&row["track"]))
                        .filter(|row|seen.insert(row.id.clone())).collect::<Vec<_>>();
                    Ok(if items.is_empty(){vec![]}else{vec![AccountShelf{title:"Recently played".into(),items}]})
                },
                _=>Ok(vec![]),
            }
        })?;
        let mut cache=self.feed.lock().unwrap_or_else(|e|e.into_inner());
        if revision==self.revision.load(std::sync::atomic::Ordering::Relaxed){
            *cache=Some((Instant::now(),shelves.clone()));
        }
        Ok(shelves)
    }

    pub fn refresh_library(&self){
        self.revision.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
        self.pages.lock().unwrap_or_else(|e|e.into_inner()).clear();
        *self.feed.lock().unwrap_or_else(|e|e.into_inner())=None;
    }
}
/// Restore an explicitly remembered OAuth account; the host supplies its
/// Keychain/Keystore-protected refresh token. No embedded client secret.
#[uniffi::export]
pub fn restore_service_authorization(provider:PublicProvider,client_id:String,refresh_token:String)->Result<Arc<ServiceAccount>,CoreError>{
    if !valid_client(provider,&client_id)||refresh_token.is_empty()||refresh_token.len()>8192
        ||refresh_token.chars().any(char::is_whitespace){return Err(invalid());}
    let endpoint=if provider==PublicProvider::Spotify{"https://accounts.spotify.com/api/token"}else{"https://oauth2.googleapis.com/token"};
    let token=subsonic::runtime()?.block_on(exchange(endpoint,
        &[("grant_type","refresh_token"),("client_id",&client_id),("refresh_token",&refresh_token)],Some(refresh_token.clone())))?;
    ServiceAccount::authorized(provider,client_id,token)
}

// Android's official Google Identity AuthorizationClient supplies a short-lived
// token; this app never asks for a Google password or reads browser cookies.
#[uniffi::export]
pub fn connect_google_access_token(access_token:String)->Result<Arc<ServiceAccount>,CoreError>{
    if access_token.is_empty()||access_token.len()>8192||access_token.chars().any(char::is_whitespace){return Err(invalid());}
    ServiceAccount::authorized(PublicProvider::Youtube,String::new(),Token{access:access_token,refresh:None,expires:Instant::now()+Duration::from_secs(3500)})
}

fn normalize_cookie(input:&str)->Result<String,CoreError>{
    if input.len()>32768||input.chars().any(char::is_control){return Err(fail("Invalid Cookie header."));}
    let pairs:Vec<_>=input.split(';').map(str::trim).filter(|p|p.split_once('=').is_some_and(|(k,v)|!k.is_empty()&&!v.is_empty()&&!p.contains(char::is_whitespace))).collect();
    if !pairs.iter().any(|p|p.split_once('=').is_some_and(|(k,_)|matches!(k,"SAPISID"|"__Secure-3PAPISID"))){
        return Err(fail("The Cookie header is not from a signed-in YouTube Music session."));
    }
    Ok(pairs.join("; "))
}
#[uniffi::export]
pub fn connect_youtube_cookie(cookie:String,account_index:u32)->Result<Arc<ServiceAccount>,CoreError>{
    if account_index>7{return Err(invalid());}
    let cookie=normalize_cookie(&cookie)?;
    let _=rustls::crypto::ring::default_provider().install_default();
    let api=ytmusic::YtMusic::with_cookies(cookie).as_user(account_index as usize);
    let profile=subsonic::runtime()?.block_on(async{
        tokio::time::timeout(Duration::from_secs(25),api.profile()).await
    }).map_err(|_|fail("YouTube Music login timed out."))?.map_err(|_|fail("YouTube Music did not accept the Cookie header."))?;
    if profile.name.is_empty(){return Err(invalid());}
    Ok(Arc::new(ServiceAccount{provider:PublicProvider::Youtube,backend:Backend::YoutubeCookie(Arc::new(api)),name:profile.name,pages:Mutex::new(Vec::new()),feed:Mutex::new(None),refresh:tokio::sync::Mutex::new(()),revision:std::sync::atomic::AtomicU64::new(0)}))
}

#[cfg(test)]
mod tests{
    use super::*;
    #[test]fn home_parser_preserves_shelf_and_rejects_invalid_ids(){
        let card=|id:&str|serde_json::json!({"musicTwoRowItemRenderer":{
            "title":{"runs":[{"text":"Example"}]},
            "subtitle":{"runs":[{"text":"Artist"}]},
            "navigationEndpoint":{"watchEndpoint":{"videoId":id}}
        }});
        let value=serde_json::json!({"musicCarouselShelfRenderer":{
            "header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"Quick picks"}]}}},
            "contents":[card("abcdefghijk"),card("abcdefghijk"),card("bad")]
        }});
        let shelves=youtube_home(&value);
        assert_eq!(shelves.len(),1);
        assert_eq!(shelves[0].title,"Quick picks");
        assert_eq!(shelves[0].items.len(),1);
        assert_eq!(shelves[0].items[0].id,"abcdefghijk");
        assert!(public_artwork("https://i.ytimg.com/example.jpg").is_some());
        assert!(public_artwork("https://ytimg.com.evil.example/image").is_none());
    }
    #[test]fn callbacks_reject_wrong_origin_state_duplicate_and_errors(){
        assert_eq!(callback_code("sonora-mobile://account/spotify?state=ok&code=test",SPOTIFY_REDIRECT,"ok").unwrap(),"test");
        for raw in ["sonora-mobile://account/other?state=ok&code=test","sonora-mobile://account/spotify?state=no&code=test","sonora-mobile://account/spotify?state=ok&code=a&code=b","sonora-mobile://account/spotify?state=ok&error=denied"]{assert!(callback_code(raw,SPOTIFY_REDIRECT,"ok").is_err());}
    }
    #[test]fn cookie_validation_does_not_accept_unsigned_or_header_injection(){
        assert_eq!(normalize_cookie("PREF=abc;  SAPISID=fake").unwrap(),"PREF=abc; SAPISID=fake");
        assert!(normalize_cookie("PREF=abc").is_err());
        assert!(normalize_cookie("SAPISID=fake\r\nInjected: header").is_err());
    }
    #[test]fn oauth_uses_pkce_and_no_secret(){
        let auth=begin_service_authorization(PublicProvider::Spotify,"a".repeat(32)).unwrap();
        let url=Url::parse(&auth.authorization_url()).unwrap();
        assert_eq!(url.host_str(),Some("accounts.spotify.com"));
        assert!(url.query_pairs().any(|(k,v)|k=="code_challenge_method"&&v=="S256"));
        assert!(!url.as_str().contains("client_secret"));
        assert!(!url.as_str().contains(auth.verifier.lock().unwrap().as_deref().unwrap()));
    }
}
