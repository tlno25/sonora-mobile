package io.github.tlno25.sonora

import android.net.Uri
import android.graphics.Bitmap
import android.content.ComponentName
import android.os.Bundle
import android.provider.OpenableColumns
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.ui.res.stringResource
import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.draw.rotate
import com.google.common.util.concurrent.ListenableFuture
import io.github.tlno25.sonora.core.LocalTrack
import io.github.tlno25.sonora.core.listFavoriteIds
import io.github.tlno25.sonora.core.setFavorite
import io.github.tlno25.sonora.core.deleteLocalTrack
import io.github.tlno25.sonora.core.renamePlaylist
import io.github.tlno25.sonora.core.movePlaylistTrack
import io.github.tlno25.sonora.core.TrackDetails
import io.github.tlno25.sonora.core.localTrackDetails
import io.github.tlno25.sonora.core.lookupOnlineLyrics
import io.github.tlno25.sonora.core.saveLocalLyrics
import io.github.tlno25.sonora.core.LocalPlaylist
import io.github.tlno25.sonora.core.listPlaylists
import io.github.tlno25.sonora.core.createPlaylist
import io.github.tlno25.sonora.core.addPlaylistTrack
import io.github.tlno25.sonora.core.removePlaylistTrack
import io.github.tlno25.sonora.core.deletePlaylist
import io.github.tlno25.sonora.core.importLocalTrack
import io.github.tlno25.sonora.core.initializeLibrary
import io.github.tlno25.sonora.core.listLocalTracks
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class MainActivity : ComponentActivity() {
    private lateinit var controllerFuture: ListenableFuture<MediaController>
    private lateinit var player: MediaController
    private var connectionError by mutableStateOf<String?>(null)
    private var connected by mutableStateOf(false)
    private var appearance by mutableStateOf("System")
    private var iconPack by mutableStateOf("lucide")
    private var adaptiveTheme by mutableStateOf(false)
    private var replayGain by mutableStateOf(false)
    private var currentTheme by mutableStateOf<io.github.tlno25.sonora.core.ArtworkTheme?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        appearance = getPreferences(MODE_PRIVATE).getString("appearance", "System") ?: "System"
        iconPack = getPreferences(MODE_PRIVATE).getString("iconPack", "lucide") ?: "lucide"
        adaptiveTheme = getPreferences(MODE_PRIVATE).getBoolean("adaptiveTheme", false)
        replayGain = getSharedPreferences("audio", MODE_PRIVATE).getBoolean("replayGain", false)
        controllerFuture = MediaController.Builder(this, SessionToken(this, ComponentName(this, PlaybackService::class.java))).buildAsync()
        controllerFuture.addListener({
            try {
                player = controllerFuture.get()
                connected = true
            } catch (e: Exception) { connectionError = e.localizedMessage ?: "Playback service unavailable" }
        }, ContextCompat.getMainExecutor(this))
        setContent {
            SonoraTheme(appearance, currentTheme.takeIf { adaptiveTheme }, iconPack) {
                val lightBars = MaterialTheme.colorScheme.background.luminance() > 0.5f
                SideEffect {
                    WindowCompat.getInsetsController(window, window.decorView).apply {
                        isAppearanceLightStatusBars = lightBars
                        isAppearanceLightNavigationBars = lightBars
                    }
                }
                if (connected) Library()
                else Box(Modifier.fillMaxSize(), contentAlignment = androidx.compose.ui.Alignment.Center) {
                    connectionError?.let { Text(it) } ?: CircularProgressIndicator()
                }
            }
        }
    }

    private fun playTrack(tracks: List<LocalTrack>, selected: LocalTrack) {
        val index = tracks.indexOfFirst { it.id == selected.id }
        if (index < 0) return
        player.setMediaItems(tracks.map { it.mediaItem() }, index, 0L)
        player.prepare()
        player.play()
    }

    private suspend fun importAudio(uri: Uri): LocalTrack = withContext(Dispatchers.IO) {
        val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        } ?: "Audio"
        val temp = File.createTempFile("audio-", ".tmp", cacheDir)
        try {
            val input = contentResolver.openInputStream(uri) ?: error("Cannot open the audio file")
            input.use { stream -> temp.outputStream().use { stream.copyTo(it) } }
            importLocalTrack(filesDir.absolutePath, temp.absolutePath, name)
        } finally { temp.delete() }
    }

    @Composable
    private fun Library() {
        val scope = rememberCoroutineScope()
        val recents by PlaybackPersistence.recentIds.collectAsState()
        var confirmClearHistory by remember { mutableStateOf(false) }
        var tracks by remember { mutableStateOf<List<LocalTrack>>(emptyList()) }
        var editingFavorites by remember { mutableStateOf(false) }
        var favorites by remember { mutableStateOf<Set<String>>(emptySet()) }
        var browse by remember { mutableStateOf("Home") }
        val pageHistory = remember { mutableStateListOf<String>() }
        LaunchedEffect(Unit) {
            launch { ServiceAccounts.restore(applicationContext, io.github.tlno25.sonora.core.PublicProvider.YOUTUBE) }
            launch { ServiceAccounts.restore(applicationContext, io.github.tlno25.sonora.core.PublicProvider.SPOTIFY) }
        }
        var source by remember { mutableStateOf<io.github.tlno25.sonora.core.PublicProvider?>(null) }
        var localOnly by remember { mutableStateOf(false) }
        val connectedProviders = ServiceAccounts.sessions.keys.sortedBy { it.name }
        LaunchedEffect(connectedProviders) { if (source?.let { it !in connectedProviders } == true) source = null }
        val includeLocal = source == null
        val streamProviders = connectedProviders.filter { !localOnly && (source == null || source == it) }
        var group by remember { mutableStateOf<Pair<String, String>?>(null) }
        var editingPlaylists by remember { mutableStateOf(false) }
        var playlists by remember { mutableStateOf<List<LocalPlaylist>>(emptyList()) }
        val remote = remember { RemoteLibrary.shared(applicationContext) }
        var showRemote by remember { mutableStateOf(false) }
        var showServices by remember { mutableStateOf(false) }
        var accountProvider by remember { mutableStateOf<io.github.tlno25.sonora.core.PublicProvider?>(null) }
        var serviceLink by remember { mutableStateOf<io.github.tlno25.sonora.core.ServiceLink?>(null) }
        var showRadio by remember { mutableStateOf(false) }
        var showSettings by remember { mutableStateOf(false) }
        var showPresets by remember { mutableStateOf(false) }
        val presets = remember { io.github.tlno25.sonora.core.themePresets() }
        var filter by remember { mutableStateOf("") }
        var selectedPlaylist by remember { mutableStateOf<String?>(null) }
        var newPlaylist by remember { mutableStateOf(false) }
        var playlistName by remember { mutableStateOf("") }
        var playlistTrack by remember { mutableStateOf<LocalTrack?>(null) }
        var renamingPlaylist by remember { mutableStateOf<LocalPlaylist?>(null) }
        var deletingTrack by remember { mutableStateOf<LocalTrack?>(null) }
        var removePlaylist by remember { mutableStateOf<LocalPlaylist?>(null) }
        var current by remember { mutableStateOf(player.currentMediaItem) }
        var playing by remember { mutableStateOf(player.playWhenReady && player.playbackState != Player.STATE_ENDED) }
        val spotifyPlayer = remember { SpotifyRemote(this@MainActivity) }
        var spotifyLink by remember { mutableStateOf<io.github.tlno25.sonora.core.ServiceLink?>(null) }
        var spotifyExpanded by remember { mutableStateOf(false) }
        var handoffError by remember { mutableStateOf<String?>(null) }
        fun closeSpotify() {
            spotifyPlayer.pause()
            if (spotifyPlayer.busy) spotifyPlayer.disconnect()
            spotifyLink = null; spotifyExpanded = false
        }
        fun openStreaming(link: io.github.tlno25.sonora.core.ServiceLink, context: List<io.github.tlno25.sonora.core.ServiceLink> = emptyList()) {
            handoffError = null
            if (link.provider == io.github.tlno25.sonora.core.PublicProvider.SPOTIFY) {
                if (spotifyPlayer.busy) return
                player.pause()
                playing = false
                spotifyLink = link
                val client = getSharedPreferences("spotify_remote", MODE_PRIVATE).getString("clientId", "").orEmpty()
                spotifyPlayer.connect(client, link) { player.pause() }
            } else {
                val account = ServiceAccounts.sessions[io.github.tlno25.sonora.core.PublicProvider.YOUTUBE]
                if (account == null || !account.supportsYoutubePlayback()) {
                    handoffError = "Connect a YouTube Music Cookie account first."
                    accountProvider = io.github.tlno25.sonora.core.PublicProvider.YOUTUBE
                    return
                }
                closeSpotify()
                val rows = (if (context.isNotEmpty()) context else listOf(link))
                    .filter { it.provider == io.github.tlno25.sonora.core.PublicProvider.YOUTUBE && it.kind == "video" }
                    .distinctBy { it.id }
                if (rows.isEmpty()) {
                    handoffError = "Open the collection and select a song."
                    return
                }
                val entries = rows.map { row ->
                    val id = "remote:youtube:" + java.util.UUID.randomUUID()
                    val address = Uri.Builder().scheme("sonora-youtube").authority("track").appendPath(id).build()
                    val item = MediaItem.Builder().setMediaId(id)
                        .setMediaMetadata(androidx.media3.common.MediaMetadata.Builder()
                            .setTitle(row.title).setArtist(row.subtitle).build()).build()
                    item to RemotePlaybackRegistry.Source(address, youtube = RemotePlaybackRegistry.YoutubeSource(account, row))
                }
                RemotePlaybackRegistry.install(entries.associate { it.first.mediaId to it.second })
                player.setMediaItems(entries.map { it.first }, rows.indexOfFirst { it.id == link.id }.coerceAtLeast(0), 0L)
                player.prepare()
                player.play()
            }
        }
        LaunchedEffect(playing) {
            if (playing && spotifyLink != null) closeSpotify()
        }
        val youtubeAccount = ServiceAccounts.sessions[io.github.tlno25.sonora.core.PublicProvider.YOUTUBE]
        LaunchedEffect(youtubeAccount) {
            val id = player.currentMediaItem?.mediaId ?: return@LaunchedEffect
            if (id.startsWith("remote:youtube:") && RemotePlaybackRegistry.youtube(id)?.account !== youtubeAccount) {
                player.stop()
                player.clearMediaItems()
                RemotePlaybackRegistry.clear()
            }
        }
        DisposableEffect(spotifyPlayer) {
            val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
                if (event == androidx.lifecycle.Lifecycle.Event.ON_STOP && spotifyPlayer.connected) spotifyPlayer.disconnect()
            }
            lifecycle.addObserver(observer)
            onDispose { lifecycle.removeObserver(observer); spotifyPlayer.disconnect() }
        }

        var loading by remember { mutableStateOf(true) }
        var failure by remember { mutableStateOf<String?>(null) }
        var position by remember { mutableLongStateOf(0) }
        var duration by remember { mutableLongStateOf(0) }
        var seeking by remember { mutableStateOf(false) }
        var expanded by remember { mutableStateOf(false) }
        var showQueue by remember { mutableStateOf(false) }
        var showQueueSidebar by remember { mutableStateOf(false) }
        var queueRows by remember { mutableStateOf(player.queueIndices().map { QueueRow(it, player.getMediaItemAt(it)) }) }
        var queueSelected by remember { mutableIntStateOf(player.currentMediaItemIndex) }
        var trackMenu by remember { mutableStateOf<String?>(null) }
        fun updateQueue() {
            queueRows = player.queueIndices().map { QueueRow(it, player.getMediaItemAt(it)) }
            queueSelected = player.currentMediaItemIndex
        }
        fun enqueue(track: LocalTrack, next: Boolean) {
            if (player.mediaItemCount == 0) {
                player.setMediaItem(track.mediaItem())
                player.prepare()
                return
            }
            if (player.shuffleModeEnabled || player.currentMediaItem?.mediaId?.startsWith("remote:") == true) return
            val existing = (0 until player.mediaItemCount).firstOrNull { player.getMediaItemAt(it).mediaId == track.id }
            val selected = player.currentMediaItemIndex
            if (existing == selected) return
            if (existing != null) {
                val target = if (next) selected + (if (existing < selected) 0 else 1) else player.mediaItemCount - 1
                if (target != existing) player.moveMediaItem(existing, target)
            } else {
                player.addMediaItem(if (next) selected + 1 else player.mediaItemCount, track.mediaItem())
            }
        }

        var shuffle by remember { mutableStateOf(player.shuffleModeEnabled) }
        var repeat by remember { mutableIntStateOf(player.repeatMode) }
        var hasNext by remember { mutableStateOf(player.hasNextMediaItem()) }
        var details by remember { mutableStateOf<TrackDetails?>(null) }
        var artwork by remember { mutableStateOf<Bitmap?>(null) }
        var detailRevision by remember { mutableIntStateOf(0) }
        var onlineBusy by remember { mutableStateOf(false) }
        var onlineDetails by remember(current?.mediaId) { mutableStateOf<TrackDetails?>(null) }
        var onlineStatus by remember(current?.mediaId) { mutableStateOf<String?>(null) }
        var lyricTarget by remember { mutableStateOf<String?>(null) }

        LaunchedEffect(current?.mediaId, detailRevision) {
            details = null
            artwork = null
            val id = current?.mediaId ?: return@LaunchedEffect
            try {
                val result = withContext(Dispatchers.IO) {
                    val data = if (id.startsWith("remote:")) RemotePlaybackRegistry.details(id)
                        else localTrackDetails(filesDir.absolutePath, id)
                    data to data?.let { decodeCover(it.artwork) }
                }
                details = result.first
                artwork = result.second
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { /* Missing metadata must not prevent playback. */ }
        }
        LaunchedEffect(artwork, adaptiveTheme) {
            val cover = artwork
            currentTheme = if (adaptiveTheme && cover != null) withContext(Dispatchers.Default) { coverTheme(cover) } else null
        }
        val openLyrics = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
            val id = lyricTarget
            lyricTarget = null
            if (uri != null && id != null) scope.launch {
                try {
                    withContext(Dispatchers.IO) {
                        val temp = File.createTempFile("lyrics-", ".tmp", cacheDir)
                        try {
                            val input = contentResolver.openInputStream(uri) ?: error("Cannot open lyrics")
                            input.use { stream -> temp.outputStream().use { output ->
                                val buffer = ByteArray(8192)
                                var total = 0
                                while (true) {
                                    val count = stream.read(buffer)
                                    if (count < 0) break
                                    total += count
                                    check(total <= 256 * 1024) { "Lyrics file is too large" }
                                    output.write(buffer, 0, count)
                                }
                            } }
                            saveLocalLyrics(filesDir.absolutePath, id, temp.absolutePath)
                        } finally { temp.delete() }
                    }
                    onlineDetails = null
                    onlineStatus = null
                    detailRevision++
                } catch (e: CancellationException) { throw e }
                catch (e: Exception) { failure = e.localizedMessage ?: "Lyrics import failed" }
            }
        }
        fun togglePlayback() {
            if (player.playWhenReady && player.playbackState != Player.STATE_ENDED) player.pause()
            else {
                if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
                player.play()
            }
        }


        LaunchedEffect(Unit) {
            try {
                tracks = withContext(Dispatchers.IO) {
                    check(initializeLibrary(filesDir.absolutePath) == 1uL)
                    listLocalTracks(filesDir.absolutePath)
                }
                playlists = withContext(Dispatchers.IO) { listPlaylists(filesDir.absolutePath) }
                favorites = withContext(Dispatchers.IO) { listFavoriteIds(filesDir.absolutePath).toSet() }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { failure = e.localizedMessage ?: "Cannot open the library" }
            finally { loading = false }
        }
        DisposableEffect(player) {
            val listener = object : Player.Listener {
                override fun onEvents(source: Player, events: Player.Events) {
                    shuffle = source.shuffleModeEnabled
                    repeat = source.repeatMode
                    hasNext = source.hasNextMediaItem()
                    playing = source.playWhenReady && source.playbackState != Player.STATE_ENDED
                    if (events.containsAny(Player.EVENT_TIMELINE_CHANGED, Player.EVENT_MEDIA_ITEM_TRANSITION,
                            Player.EVENT_SHUFFLE_MODE_ENABLED_CHANGED, Player.EVENT_POSITION_DISCONTINUITY)) updateQueue()
                }
                override fun onMediaItemTransition(item: MediaItem?, reason: Int) { current = item }
                override fun onPlayerError(error: androidx.media3.common.PlaybackException) {
                    failure = if (player.currentMediaItem?.mediaId?.startsWith("remote:youtube:") == true) "YouTube Music playback failed. Check the Cookie account and track availability."
                    else if (player.currentMediaItem?.mediaId?.startsWith("remote:") == true) "Server playback failed" else error.localizedMessage ?: "Playback failed"
                }
            }
            player.addListener(listener)
            updateQueue()
            onDispose { player.removeListener(listener) }
        }
        LaunchedEffect(player) {
            while (true) {
                duration = player.duration.coerceAtLeast(0)
                if (!seeking) position = player.currentPosition.coerceAtLeast(0)
                delay(250)
            }
        }
        val open = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
            if (uris.isNotEmpty() && !loading) scope.launch {
                loading = true
                failure = null
                var failures = 0
                var first: LocalTrack? = null
                try {
                    for (uri in uris.distinct()) {
                        try {
                            val track = importAudio(uri)
                            if (first == null) first = track
                        } catch (e: CancellationException) { throw e }
                        catch (_: Exception) { failures++ }
                    }
                    tracks = withContext(Dispatchers.IO) { listLocalTracks(filesDir.absolutePath) }
                    if (player.mediaItemCount == 0) first?.let { playTrack(tracks, it) }
                    if (failures > 0) failure = "$failures file(s) could not be imported."
                } catch (e: CancellationException) { throw e }
                catch (e: Exception) { failure = e.localizedMessage ?: "Import failed" }
                finally { loading = false }
            }
        }
        fun toggleFavorite(track: LocalTrack) {
            if (editingFavorites) return
            editingFavorites = true
            val desired = track.id !in favorites
            scope.launch {
                try {
                    favorites = withContext(Dispatchers.IO) {
                        setFavorite(filesDir.absolutePath, track.id, desired)
                        listFavoriteIds(filesDir.absolutePath).toSet()
                    }
                } catch (e: CancellationException) { throw e }
                catch (_: Exception) { failure = "Could not update favorites" }
                finally { editingFavorites = false }
            }
        }
        fun changePlaylists(action: () -> Unit) {
            if (editingPlaylists || loading) return
            editingPlaylists = true
            scope.launch {
                try {
                    playlists = withContext(Dispatchers.IO) { action(); listPlaylists(filesDir.absolutePath) }
                } catch (e: CancellationException) { throw e }
                catch (e: Exception) { failure = e.localizedMessage ?: "Playlist update failed" }
                finally { editingPlaylists = false }
            }
        }
        fun deleteTrack(track: LocalTrack) {
            if (loading || editingPlaylists || editingFavorites || (0 until player.mediaItemCount).any { player.getMediaItemAt(it).mediaId == track.id }) {
                failure = "Remove the song from the playback queue before deleting it."
                return
            }
            loading = true
            scope.launch {
                try {
                    withContext(Dispatchers.IO) { deleteLocalTrack(filesDir.absolutePath, track.id) }
                } catch (e: CancellationException) { throw e }
                catch (_: Exception) { failure = "Could not fully remove the imported file." }
                finally {
                    try {
                        val refreshed = withContext(Dispatchers.IO) {
                            Triple(listLocalTracks(filesDir.absolutePath), listPlaylists(filesDir.absolutePath), listFavoriteIds(filesDir.absolutePath).toSet())
                        }
                        tracks = refreshed.first
                        playlists = refreshed.second
                        favorites = refreshed.third
                    } catch (e: CancellationException) { throw e }
                    catch (_: Exception) { failure = "Could not refresh the library." }
                    finally { loading = false }
                }
            }
        }
        fun groupKey(track: LocalTrack): Pair<String, String> =
            if (browse == "Albums") (track.album.ifBlank { "Unknown album" } to track.albumArtist.ifBlank { "Unknown artist" })
            else (track.artist.ifBlank { "Unknown artist" } to "")
        val visibleTracks = remember(tracks, playlists, selectedPlaylist, filter, browse, group, favorites, recents) {
            val selected = playlists.firstOrNull { it.id == selectedPlaylist }
            val byId = tracks.associateBy { it.id }
            val ordered = if (browse == "Recents") recents.mapNotNull { byId[it] } else if (selected == null) tracks else selected.trackIds.mapNotNull { byId[it] }
            val filtered = ordered.filter { track ->
                (browse != "Favorites" || track.id in favorites) &&
                (group == null || groupKey(track) == group) &&
                (filter.isBlank() || listOf(track.title, track.artist, track.album, track.albumArtist).any { it.contains(filter.trim(), ignoreCase = true) })
            }
            if (browse == "Albums" && group != null) filtered.sortedWith(
                compareBy<LocalTrack> { it.discNumber }.thenBy { it.trackNumber.takeIf { n -> n > 0u } ?: UInt.MAX_VALUE }.thenBy { it.title.lowercase() }
            ) else filtered
        }
        val groups = remember(visibleTracks, browse) {
            visibleTracks.groupBy { groupKey(it) }.entries.sortedBy { it.key.first.lowercase() }
        }
        val showingGroups = selectedPlaylist == null && group == null && (browse == "Albums" || browse == "Artists")
        val albumShelves = remember(tracks) {
            tracks.filter { it.album.isNotBlank() }.groupBy { it.album to it.albumArtist.ifBlank { "Unknown artist" } }
                .entries.sortedBy { it.key.first.lowercase() }.take(12)
        }
        val recentTracks = remember(tracks, recents) {
            val byId = tracks.associateBy { it.id }
            recents.mapNotNull { byId[it] }.take(6)
        }
        fun navigate(page: String) {
            if (browse != page) {
                pageHistory.add(browse)
                if (pageHistory.size > 32) pageHistory.removeAt(0)
            }
            selectedPlaylist = null
            group = null
            browse = page
            if (page !in listOf("Home","Search","Songs","Favorites","Albums","Playlists")) {
                source = null; localOnly = false
            }
            if (page != "Search") filter = ""
        }
        fun backPage() {
            if (selectedPlaylist != null || group != null) {
                selectedPlaylist = null; group = null; filter = ""
            } else if (pageHistory.isNotEmpty()) {
                browse = pageHistory.removeAt(pageHistory.lastIndex)
                filter = ""; source = null; localOnly = false
            }
        }
        val canGoBack = pageHistory.isNotEmpty() || selectedPlaylist != null || group != null
        BackHandler(enabled = canGoBack && !showServices && accountProvider == null && !showRemote && !showSettings && !expanded && !showQueue) { backPage() }
        val listState = key(browse, selectedPlaylist, group) { rememberLazyListState() }
        val libraryPage = browse !in listOf("Home", "Search", "Services", "Recents")
        val navItems = listOf("Home" to R.drawable.sonora_house, "Search" to R.drawable.sonora_search, "Recents" to R.drawable.sonora_history,
            "Songs" to R.drawable.sonora_music, "Albums" to R.drawable.sonora_disc_3,
            "Artists" to R.drawable.sonora_user_round, "Favorites" to R.drawable.sonora_heart,
            "Playlists" to R.drawable.sonora_list_music, "Services" to R.drawable.sonora_radio)
        Scaffold(containerColor = MaterialTheme.colorScheme.background) { insets ->
            BoxWithConstraints(Modifier.padding(insets).fillMaxSize()) {
                val workspaceWidth = maxWidth
                val wide = workspaceWidth >= 720.dp
                val queueVisible = wide && showQueueSidebar && workspaceWidth >= 900.dp
                val contentWidth = (workspaceWidth - (if (wide) 211.dp else 0.dp) -
                    (if (queueVisible) 246.dp else 0.dp) - 32.dp).coerceAtLeast(130.dp)
                val cardColumns = ((contentWidth.value + 16f) / 146f).toInt().coerceAtLeast(1)
                val cardWidth = ((contentWidth - (16.dp * (cardColumns - 1))) / cardColumns).coerceAtMost(190.dp)
                Row(Modifier.fillMaxSize()) {
                    if (wide) {
                        Column(Modifier.width(210.dp).fillMaxHeight().testTag("wide-sidebar").background(MaterialTheme.colorScheme.surfaceContainerLowest)
                            .verticalScroll(rememberScrollState()).padding(8.dp)) {
                            Row(Modifier.padding(12.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                SonoraIcon(R.drawable.sonora_brand, modifier = Modifier.size(26.dp))
                                Text("Sonora", style = MaterialTheme.typography.titleLarge)
                            }
                            for ((label, icon) in navItems) {
                                if (label == "Songs") Text(stringResource(R.string.sonora_library_dc20b), style = MaterialTheme.typography.labelMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(12.dp, 18.dp, 12.dp, 4.dp))
                                NavigationDrawerItem(label = { Text(sonoraLabel(label)) }, selected = browse == label && selectedPlaylist == null,
                                    onClick = { navigate(label) }, icon = { SonoraIcon(icon) },
                                    shape = MaterialTheme.shapes.small, modifier = Modifier.height(44.dp).then(if (label == "Songs") Modifier.testTag("navigate-songs") else Modifier))
                            }
                            Row(Modifier.fillMaxWidth().padding(start = 12.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                Text(stringResource(R.string.sonora_playlists_dcd0a), style = MaterialTheme.typography.labelMedium, modifier = Modifier.weight(1f))
                                TransportButton(R.drawable.sonora_plus, "New playlist") { playlistName = ""; newPlaylist = true }
                            }
                            for (playlist in playlists) {
                                NavigationDrawerItem(label = { Text(playlist.name, maxLines = 1) }, selected = selectedPlaylist == playlist.id,
                                    onClick = { navigate("Songs"); source = null; selectedPlaylist = playlist.id }, icon = { SonoraIcon(R.drawable.sonora_list_music) },
                                    shape = MaterialTheme.shapes.small, modifier = Modifier.height(44.dp))
                            }
                            NavigationDrawerItem(label = { Text(stringResource(R.string.sonora_settings_74a88)) }, selected = false, onClick = { showSettings = true },
                                icon = { SonoraIcon(R.drawable.sonora_settings) }, shape = MaterialTheme.shapes.small)
                        }
                        VerticalDivider()
                    }
            Column(Modifier.weight(1f).fillMaxHeight().padding(horizontal = 16.dp)) {
                Row(Modifier.fillMaxWidth().padding(vertical = 8.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                    if (canGoBack) TransportButton(R.drawable.sonora_chevron_left, "Back") { backPage() }
                    else if (!wide) SonoraIcon(R.drawable.sonora_brand, modifier = Modifier.padding(end = 6.dp).size(24.dp))
                    Text(group?.first ?: playlists.firstOrNull { it.id == selectedPlaylist }?.name ?: sonoraLabel(browse),
                        style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f).then(if (browse == "Home") Modifier.testTag("home-heading") else Modifier), maxLines = 1)
                    TransportButton(R.drawable.sonora_panel_right_open, "Queue") {
                        if (workspaceWidth >= 900.dp) showQueueSidebar = !showQueueSidebar else showQueue = true
                    }
                    TransportButton(R.drawable.sonora_settings, "Settings") { showSettings = true }
                    TransportButton(R.drawable.sonora_plus, "Import music", enabled = !loading) { open.launch(arrayOf("audio/*")) }
                }
                if (browse == "Search" || (libraryPage && browse != "Library")) OutlinedTextField(filter, { filter = it }, modifier = Modifier.fillMaxWidth().testTag("songs-search"),
                    singleLine = true, label = { Text(stringResource(R.string.sonora_search_music_cbf6f)) }, leadingIcon = { SonoraIcon(R.drawable.sonora_search) })
                if (connectedProviders.isNotEmpty() && browse in listOf("Home","Search","Songs","Favorites","Albums","Playlists")
                    && selectedPlaylist == null && group == null) {
                    androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        item { FilterChip(selected = source == null && !localOnly, onClick = { source = null; localOnly = false }, label = { Text(stringResource(R.string.workspace_all)) }) }
                        item { FilterChip(selected = localOnly, onClick = { source = null; localOnly = true }, label = { Text(stringResource(R.string.workspace_local)) }) }
                        items(connectedProviders) { provider ->
                            FilterChip(selected = source == provider, onClick = { source = provider; localOnly = false }, label = { Text(providerName(provider)) })
                        }
                    }
                }
                group?.let { selected ->
                    TextButton(onClick = { group = null }) { Text("Back · " + selected.first) }
                }
                if (includeLocal && (browse == "Playlists" || selectedPlaylist != null)) {
                    Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        Text(stringResource(R.string.sonora_playlists_dcd0a), modifier = Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                        TransportButton(R.drawable.sonora_plus, "New playlist") { playlistName = ""; newPlaylist = true }
                    }
                    androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        items(playlists, key = { it.id }) { playlist ->
                            FilterChip(selected = selectedPlaylist == playlist.id, onClick = { navigate("Songs"); source = null; selectedPlaylist = playlist.id }, label = { Text(playlist.name) })
                        }
                    }
                }
                if (selectedPlaylist != null) Row {
                    TextButton(onClick = {
                        renamingPlaylist = playlists.firstOrNull { it.id == selectedPlaylist }
                        playlistName = renamingPlaylist?.name.orEmpty()
                    }) { Text(stringResource(R.string.sonora_rename_3064d)) }
                    TextButton(onClick = {
                        removePlaylist = playlists.firstOrNull { it.id == selectedPlaylist }
                    }) { Text(stringResource(R.string.sonora_delete_playlist_4d40b)) }
                }
                if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
                failure?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                LazyColumn(Modifier.weight(1f), state = listState) {
                    if (browse == "Library") {
                        items(navItems.filter { it.first in listOf("Songs","Albums","Artists","Favorites","Playlists","Recents") }) { (page, icon) ->
                            ListItem(headlineContent = { Text(sonoraLabel(page)) },
                                leadingContent = { SonoraIcon(icon) },
                                trailingContent = { SonoraIcon(R.drawable.sonora_chevron_left, modifier = Modifier.size(18.dp).rotate(180f)) },
                                modifier = Modifier.fillMaxWidth().then(if (page == "Songs") Modifier.testTag("navigate-songs") else Modifier).clickable { navigate(page) })
                        }
                    }
                    if (browse == "Home" && ServiceAccounts.restoring.isNotEmpty() && connectedProviders.isEmpty()) item {
                        LinearProgressIndicator(Modifier.fillMaxWidth())
                    }
                    if (browse == "Home" && ServiceAccounts.restoreFailed.isNotEmpty()) item {
                        TextButton(onClick = { showRemote = true }) { Text(stringResource(R.string.workspace_restore_failed)) }
                    }
                    if (browse == "Home" && !loading && tracks.isEmpty() && connectedProviders.isEmpty() && ServiceAccounts.restoring.isEmpty()) item {
                        Column(Modifier.padding(vertical = 18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(sonoraLabel("Import music to start listening."), color = MaterialTheme.colorScheme.onSurfaceVariant)
                            TextButton(onClick = { navigate("Services") }) { Text(stringResource(R.string.sonora_connect_a_music_service_f5946)) }
                        }
                    }
                    if (browse in listOf("Home","Songs","Favorites","Playlists","Albums","Search") && selectedPlaylist == null && group == null) {
                        items(streamProviders, key = { "streaming:" + it.name }) { provider ->
                            ServiceAccounts.sessions[provider]?.let { session ->
                                StreamingWorkspace(provider, session, browse, filter,
                                    onOpen = { link, rows -> openStreaming(link, rows) },
                                    onManage = { accountProvider = provider },
                                    onBrowse = { page -> source = provider; localOnly = false; navigate(page) })
                            }
                        }
                    }
                    if (includeLocal && browse == "Home" && tracks.isNotEmpty()) {
                        val picks = (recentTracks + tracks.take(8)).distinctBy { it.id }.take(6)
                        item {
                            Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                Text(stringResource(R.string.workspace_quick_picks), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f).testTag("home-music"))
                                TextButton(onClick = { navigate("Songs") }) { Text(stringResource(R.string.sonora_see_all_d7a8c)) }
                            }
                        }
                        items(picks, key = { "pick:" + it.id }) { track ->
                            ListItem(headlineContent = { Text(track.title, maxLines = 1) },
                                supportingContent = { Text(track.artist, maxLines = 1) },
                                leadingContent = { LocalCover(filesDir.absolutePath, track.id) },
                                trailingContent = { SonoraIcon(R.drawable.sonora_play_filled) },
                                modifier = Modifier.clickable { playTrack(picks, track) })
                        }
                    }
                    if (includeLocal && browse == "Home" && albumShelves.isNotEmpty()) {
                        item {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                Text(stringResource(R.string.sonora_albums_57bca), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                                TextButton(onClick = { navigate("Albums") }) { Text(stringResource(R.string.sonora_see_all_d7a8c)) }
                            }
                            androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                                items(albumShelves) { album ->
                                    LibraryCard(filesDir.absolutePath, album.value.first().id, album.key.first, album.key.second, 148.dp) {
                                        navigate("Albums"); group = album.key
                                    }
                                }
                            }
                        }
                    }
                    if (includeLocal && browse == "Home" && recentTracks.isNotEmpty()) {
                        item {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                Text(stringResource(R.string.sonora_recently_played_452ec), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                                TextButton(onClick = { navigate("Recents") }) { Text(stringResource(R.string.sonora_see_all_d7a8c)) }
                            }
                        }
                        items(recentTracks, key = { "recent:" + it.id }) { track ->
                            ListItem(headlineContent = { Text(track.title, maxLines = 1) },
                                supportingContent = { Text(track.artist, maxLines = 1) },
                                leadingContent = { LocalCover(filesDir.absolutePath, track.id) },
                                modifier = Modifier.clickable { playTrack(recentTracks, track) })
                        }
                    }
                    if (includeLocal && browse == "Home" && playlists.isNotEmpty()) item {
                        Text(stringResource(R.string.sonora_playlists_dcd0a), style = MaterialTheme.typography.titleLarge, modifier = Modifier.padding(top = 12.dp))
                        androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(playlists, key = { it.id }) { playlist ->
                                FilterChip(selected = false, onClick = { navigate("Songs"); source = null; selectedPlaylist = playlist.id },
                                    label = { Text(playlist.name) }, leadingIcon = { SonoraIcon(R.drawable.sonora_list_music) })
                            }
                        }
                    }
                    if (browse == "Services") item {
                        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                            Text(stringResource(R.string.sonora_streaming_a951c), style = MaterialTheme.typography.titleLarge)
                            OutlinedButton(onClick = { showServices = true }, modifier = Modifier.fillMaxWidth()) { Text("YouTube / Spotify") }
                            OutlinedButton(onClick = { showRadio = true }, modifier = Modifier.fillMaxWidth()) { Text(stringResource(R.string.radio_stations)) }
                            OutlinedButton(onClick = { showRemote = true }, modifier = Modifier.fillMaxWidth()) { Text("Subsonic · Jellyfin · Plex") }
                        }
                    }
                    if (browse == "Recents") item {
                        Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                            Text(stringResource(R.string.sonora_recently_played_452ec), modifier = Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                            TextButton(enabled = recents.isNotEmpty(), onClick = { confirmClearHistory = true }) { Text(stringResource(R.string.sonora_clear_83b12)) }
                        }
                        if (recents.isEmpty()) Text(stringResource(R.string.sonora_no_recent_local_playback_b5a43))
                    }
                    if (includeLocal && browse !in listOf("Services", "Playlists", "Home", "Library")) {
                    if (!loading && tracks.isEmpty() && streamProviders.isEmpty()) item { Text(stringResource(R.string.sonora_import_an_audio_file_to_start_listening_ddc9e), modifier = Modifier.padding(vertical = 16.dp)) }
                    if (browse == "Albums" && group != null) item {
                        Column(Modifier.padding(vertical = 14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                                LocalCover(filesDir.absolutePath, visibleTracks.firstOrNull()?.id, 112.dp)
                                Column(Modifier.weight(1f)) {
                                    Text(stringResource(R.string.sonora_album_f05e8), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
                                    Text(group?.first.orEmpty(), style = MaterialTheme.typography.headlineSmall)
                                    Text(group?.second.orEmpty(), color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    Text("${visibleTracks.size} songs", style = MaterialTheme.typography.bodySmall)
                                }
                            }
                            Button(enabled = visibleTracks.isNotEmpty(), onClick = { visibleTracks.firstOrNull()?.let { playTrack(visibleTracks,it) } }) {
                                SonoraIcon(R.drawable.sonora_play_filled, modifier = Modifier.size(18.dp)); Spacer(Modifier.width(8.dp)); Text(stringResource(R.string.sonora_play_436e6))
                            }
                        }
                    }
                    if (showingGroups) {
                        items(groups.chunked(cardColumns)) { row ->
                            Row(Modifier.fillMaxWidth().padding(vertical = 8.dp),
                                horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                                for (entry in row) {
                                    LibraryCard(filesDir.absolutePath, entry.value.firstOrNull()?.id, entry.key.first,
                                        listOf(entry.key.second, "${entry.value.size} songs").filter { it.isNotBlank() }.joinToString(" · "),
                                        cardWidth, round = browse == "Artists") { group = entry.key }
                                }
                            }
                        }
                    } else items(visibleTracks, key = { it.id }) { track ->
                        ListItem(
                            colors = ListItemDefaults.colors(containerColor = if (current?.mediaId == track.id)
                                MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.background),
                            headlineContent = { Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) { Text(track.title, maxLines = 1, modifier = Modifier.weight(1f, fill = false)); if (track.id in favorites) SonoraIcon(R.drawable.sonora_heart_filled, modifier = Modifier.padding(start = 6.dp).size(14.dp)) } },
                            supportingContent = { Text(listOf(track.artist, track.album).filter { it.isNotBlank() }.joinToString(" · ")) },
                            modifier = Modifier.clickable(enabled = !loading) { playTrack(visibleTracks, track) },
                            trailingContent = {
                                Box {
                                    Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                        val seconds = track.durationMs / 1000uL
                                        Text("%d:%02d".format((seconds / 60uL).toLong(), (seconds % 60uL).toLong()),
                                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        TransportButton(R.drawable.sonora_ellipsis, "More", enabled = !loading) { trackMenu = track.id }
                                    }
                                    DropdownMenu(expanded = trackMenu == track.id, onDismissRequest = { trackMenu = null }) {
                                        DropdownMenuItem(text = { Text(if (track.id in favorites) "Remove favorite" else "Favorite") },
                                            onClick = { trackMenu = null; toggleFavorite(track) })
                                        val canEnqueue = !shuffle && current?.mediaId?.startsWith("remote:") != true && current?.mediaId != track.id
                                        DropdownMenuItem(text = { Text(stringResource(R.string.sonora_play_next_994ff)) }, enabled = canEnqueue,
                                            onClick = { trackMenu = null; enqueue(track, true) })
                                        DropdownMenuItem(text = { Text(stringResource(R.string.sonora_add_to_queue_34b25)) }, enabled = canEnqueue,
                                            onClick = { trackMenu = null; enqueue(track, false) })
                                        if (selectedPlaylist != null) {
                                            for ((label, direction) in listOf("Move up" to -1, "Move down" to 1)) {
                                                DropdownMenuItem(text = { Text(label) }, enabled = filter.isBlank(), onClick = {
                                                    trackMenu = null
                                                    val id = selectedPlaylist ?: return@DropdownMenuItem
                                                    changePlaylists { movePlaylistTrack(filesDir.absolutePath, id, track.id, direction) }
                                                })
                                            }
                                            DropdownMenuItem(text = { Text(stringResource(R.string.sonora_remove_from_playlist_4f04f)) }, onClick = {
                                                trackMenu = null
                                                val id = selectedPlaylist ?: return@DropdownMenuItem
                                                changePlaylists { removePlaylistTrack(filesDir.absolutePath, id, track.id) }
                                            })
                                        } else {
                                            DropdownMenuItem(text = { Text(stringResource(R.string.sonora_add_to_playlist_5d020)) }, onClick = {
                                                trackMenu = null; playlistTrack = track
                                            })
                                        }
                                        DropdownMenuItem(text = { Text(stringResource(R.string.sonora_delete_imported_copy_a6e1c), color = MaterialTheme.colorScheme.error) },
                                            onClick = { trackMenu = null; deletingTrack = track })
                                    }
                                }
                            },
                            leadingContent = {
                                Box(contentAlignment = androidx.compose.ui.Alignment.Center) {
                                    LocalCover(filesDir.absolutePath, track.id)
                                    if (current?.mediaId == track.id) Surface(color = androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.48f),
                                        shape = MaterialTheme.shapes.small, modifier = Modifier.size(40.dp)) {
                                        Box(contentAlignment = androidx.compose.ui.Alignment.Center) {
                                            SonoraIcon(R.drawable.sonora_brand, tint = androidx.compose.ui.graphics.Color.White)
                                        }
                                    }
                                }
                            }
                        )
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.45f))
                    }
                    }
                }
                handoffError?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) }
                val streamingSelection = spotifyLink
                if (streamingSelection != null) {
                    SpotifyWorkspacePlayer(streamingSelection, spotifyPlayer, false,
                        onExpand = { spotifyExpanded = true }, onRetry = { openStreaming(streamingSelection) }, onDismiss = { closeSpotify() })
                } else current?.let { item ->
                    Surface(shape = MaterialTheme.shapes.large, color = MaterialTheme.colorScheme.surface,
                        modifier = Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
                        Column(Modifier.padding(horizontal = 10.dp, vertical = 4.dp)) {
                            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                Row(Modifier.weight(1f).testTag("mini-player").clickable { expanded = true }.semantics { contentDescription = "Open now playing" }, verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    CoverArtwork(artwork, Modifier.size(44.dp))
                                    Column(Modifier.weight(1f)) {
                                        Text(item.mediaMetadata.title?.toString() ?: "Audio", style = MaterialTheme.typography.titleSmall, maxLines = 1)
                                        Text(item.mediaMetadata.artist?.toString().orEmpty(), style = MaterialTheme.typography.bodySmall, maxLines = 1,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                                TransportButton(R.drawable.sonora_skip_back, "Previous") { player.seekToPrevious() }
                                TransportButton(if (playing) R.drawable.sonora_pause_filled else R.drawable.sonora_play_filled,
                                    if (playing) "Pause" else "Play") { togglePlayback() }
                                TransportButton(R.drawable.sonora_skip_forward, "Next", hasNext) { player.seekToNextMediaItem() }
                            }
                            Slider(value = position.coerceIn(0, duration).toFloat(), onValueChange = {
                                seeking = true; position = it.toLong()
                            }, onValueChangeFinished = { player.seekTo(position); seeking = false },
                                valueRange = 0f..duration.coerceAtLeast(1).toFloat(), enabled = duration > 0, modifier = Modifier.height(28.dp))
                        }
                    }
                }
                if (!wide) {
                    NavigationBar(containerColor = MaterialTheme.colorScheme.background) {
                        for ((label, icon) in listOf("Home" to R.drawable.sonora_house, "Search" to R.drawable.sonora_search,
                            "Library" to R.drawable.sonora_library_big, "Services" to R.drawable.sonora_radio)) {
                            NavigationBarItem(selected = if (label == "Library") libraryPage || browse == "Recents" else browse == label,
                                onClick = { navigate(label) },
                                modifier = if (label == "Library") Modifier.testTag("open-library") else Modifier,
                                icon = { SonoraIcon(icon) }, label = { Text(sonoraLabel(label)) })
                        }
                    }
                }
            }
                if (wide && showQueueSidebar && workspaceWidth >= 900.dp) {
                    VerticalDivider()
                    QueueSidebar(rows = queueRows, selected = queueSelected, onClose = { showQueueSidebar = false },
                        onPlay = { index -> player.seekToDefaultPosition(index); player.play() },
                        onEdit = { showQueue = true })
                }
            }
            }
        }
        if (confirmClearHistory) AlertDialog(onDismissRequest = { confirmClearHistory = false },
            title = { Text(stringResource(R.string.sonora_clear_recent_playback_328b0)) }, text = { Text(stringResource(R.string.sonora_your_music_library_is_not_affected_8d1d8)) },
            confirmButton = { TextButton(onClick = { PlaybackPersistence.clearHistory(filesDir.absolutePath); confirmClearHistory = false }) { Text(stringResource(R.string.sonora_clear_83b12)) } },
            dismissButton = { TextButton(onClick = { confirmClearHistory = false }) { Text(stringResource(R.string.sonora_cancel_19766)) } })
        if (showRadio) RadioStations(filesDir.absolutePath, onClose = { showRadio = false }, onPlay = { station ->
            val id = "remote:radio:" + java.util.UUID.randomUUID()
            RemotePlaybackRegistry.install(mapOf(id to RemotePlaybackRegistry.Source(Uri.parse(station.address))))
            val item = MediaItem.Builder().setMediaId(id)
                .setMediaMetadata(androidx.media3.common.MediaMetadata.Builder().setTitle(station.name)
                    .setArtist(getString(R.string.radio_stations)).build()).build()
            player.setMediaItems(listOf(item), 0, 0L)
            player.prepare()
            player.play()
            showRadio = false
        })
        if (spotifyExpanded) spotifyLink?.let { link ->
            androidx.compose.ui.window.Dialog(onDismissRequest = { spotifyExpanded = false },
                properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false)) {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    Column(Modifier.fillMaxSize().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        TextButton(onClick = { spotifyExpanded = false }) { Text(sonoraLabel("Now playing")) }
                        Spacer(Modifier.weight(1f))
                        SpotifyWorkspacePlayer(link, spotifyPlayer, true, onExpand = {}, onRetry = { openStreaming(link) },
                            onDismiss = { closeSpotify() })
                        Spacer(Modifier.weight(1f))
                    }
                }
            }
        }
        if (showServices) StreamingServices(lifecycleOwner = this@MainActivity,
            onClose = { showServices = false; serviceLink = null }, onOpenPlayer = { player.pause() }, initialLink = serviceLink,
            onYoutubePlay = { link -> showServices = false; serviceLink = null; openStreaming(link) })
        accountProvider?.let { provider ->
            ServiceAccountScreen(provider, this@MainActivity, onClose = { accountProvider = null },
                onLibrary = { accountProvider = null; source = provider; localOnly = false; navigate("Home") },
                onSelect = { link -> accountProvider = null; openStreaming(link) })
        }
        if (showSettings) AlertDialog(onDismissRequest = { showSettings = false }, title = { Text(stringResource(R.string.sonora_settings_74a88)) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(R.string.sonora_appearance_3907f), style = MaterialTheme.typography.titleMedium)
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        for (mode in listOf("System","Light","Dark")) FilterChip(selected = appearance == mode,
                            onClick = { appearance = mode; getPreferences(MODE_PRIVATE).edit().putString("appearance", mode).apply() },
                            label = { Text(sonoraLabel(mode)) })
                    }
                    OutlinedButton(onClick = { showPresets = true }) {
                        Text(presets.firstOrNull { "preset:" + it.id == appearance }?.name ?: "More themes")
                    }
                    Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        Text(stringResource(R.string.sonora_adaptive_artwork_theme_277f0), modifier = Modifier.weight(1f))
                        Switch(checked = adaptiveTheme && !appearance.startsWith("preset:"), enabled = !appearance.startsWith("preset:"), onCheckedChange = {
                            adaptiveTheme = it
                            getPreferences(MODE_PRIVATE).edit().putBoolean("adaptiveTheme", it).apply()
                        })
                    }
                    Text(stringResource(R.string.sonora_icon_pack), style = MaterialTheme.typography.titleMedium)
                    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        for ((key, label) in listOf("lucide" to "Lucide", "iconoir" to "Iconoir", "remix" to "Remix", "solar" to "Solar")) {
                            FilterChip(selected = iconPack == key, onClick = {
                                iconPack = key
                                getPreferences(MODE_PRIVATE).edit().putString("iconPack", key).apply()
                            }, label = { Text(label) })
                        }
                    }
                    Text(stringResource(R.string.sonora_playback_2db1d), style = MaterialTheme.typography.titleMedium)
                    Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        Text(stringResource(R.string.sonora_replaygain_normalization_930b8), modifier = Modifier.weight(1f))
                        Switch(checked = replayGain, onCheckedChange = {
                            replayGain = it
                            getSharedPreferences("audio", MODE_PRIVATE).edit().putBoolean("replayGain", it).apply()
                        })
                    }
                    Text(stringResource(R.string.sonora_uses_local_file_replaygain_tag_786dd921), style = MaterialTheme.typography.bodySmall)
                    Text(stringResource(R.string.sonora_sources_caf85), style = MaterialTheme.typography.titleMedium)
                    TextButton(onClick = { showSettings = false; showRemote = true }) { Text(stringResource(R.string.sonora_music_servers_298d4)) }
                    TextButton(onClick = { showSettings = false; showServices = true }) { Text("YouTube / Spotify") }
                }
            }, confirmButton = { TextButton(onClick = { showSettings = false }) { Text(stringResource(R.string.sonora_done_11a67)) } })
        if (showPresets) AlertDialog(onDismissRequest = { showPresets = false }, title = { Text(stringResource(R.string.sonora_sonora_themes_98120)) },
            text = {
                LazyColumn(Modifier.heightIn(max = 400.dp)) {
                    items(presets, key = { it.id }) { preset ->
                        val chosen = appearance == "preset:" + preset.id
                        ListItem(headlineContent = { Text(preset.name) }, supportingContent = { Text(preset.author) },
                            leadingContent = { Surface(color = androidx.compose.ui.graphics.Color(preset.colors.background.toLong() or 0xFF000000L),
                                shape = MaterialTheme.shapes.small, modifier = Modifier.size(32.dp)) {
                                Box(contentAlignment = androidx.compose.ui.Alignment.Center) {
                                    SonoraIcon(R.drawable.sonora_brand, tint = androidx.compose.ui.graphics.Color(preset.colors.accent.toLong() or 0xFF000000L))
                                }
                            } }, trailingContent = { RadioButton(selected = chosen, onClick = null) },
                            modifier = Modifier.clickable {
                                appearance = "preset:" + preset.id
                                getPreferences(MODE_PRIVATE).edit().putString("appearance", appearance).apply()
                                showPresets = false
                            })
                    }
                }
            }, confirmButton = { TextButton(onClick = { showPresets = false }) { Text(stringResource(R.string.sonora_done_11a67)) } })
        if (expanded && !showQueue) current?.let { item ->
            NowPlayingDialog(item, artwork, onlineDetails ?: details, position, duration, playing, shuffle, repeat, hasNext,
                onClose = { expanded = false }, onPlayPause = { togglePlayback() },
                onPrevious = { player.seekToPrevious() }, onNext = { player.seekToNextMediaItem() },
                onSeek = { player.seekTo(it.coerceIn(0, duration)) },
                onShuffle = { player.shuffleModeEnabled = !shuffle },
                onRepeat = { player.repeatMode = when (repeat) {
                    Player.REPEAT_MODE_OFF -> Player.REPEAT_MODE_ALL
                    Player.REPEAT_MODE_ALL -> Player.REPEAT_MODE_ONE
                    else -> Player.REPEAT_MODE_OFF
                } },
                onImportLyrics = { lyricTarget = item.mediaId; openLyrics.launch(arrayOf("text/*", "application/octet-stream")) },
                onShowQueue = { showQueue = true },
                onlineBusy = onlineBusy, onlineStatus = onlineStatus,
                onLookupLyrics = {
                    if (!onlineBusy) {
                        val id = item.mediaId
                        val title = item.mediaMetadata.title?.toString().orEmpty()
                        val artist = item.mediaMetadata.artist?.toString().orEmpty()
                        val album = item.mediaMetadata.albumTitle?.toString().orEmpty()
                        val length = duration.coerceAtLeast(0).toULong()
                        onlineBusy = true
                        onlineStatus = null
                        scope.launch {
                            try {
                                val result = withContext(Dispatchers.IO) { lookupOnlineLyrics(title, artist, album, length) }
                                if (player.currentMediaItem?.mediaId == id) {
                                    onlineDetails = result
                                    onlineStatus = if (result == null) "No matching lyrics found." else "Lyrics from LRCLIB"
                                }
                            } catch (e: CancellationException) { throw e }
                            catch (_: Exception) { if (player.currentMediaItem?.mediaId == id) onlineStatus = "Lyrics lookup failed." }
                            finally { onlineBusy = false }
                        }
                    }
                })
        }
        if (showQueue) QueueDialog(queueRows, queueSelected, shuffle,
            onClose = { showQueue = false },
            onPlay = { index ->
                if (index in 0 until player.mediaItemCount) {
                    player.seekToDefaultPosition(index)
                    player.play()
                }
            },
            onRemove = { index ->
                if (index in 0 until player.mediaItemCount && index != player.currentMediaItemIndex) player.removeMediaItem(index)
            },
            onMove = { from, to ->
                if (!player.shuffleModeEnabled && from > player.currentMediaItemIndex && to > player.currentMediaItemIndex
                    && from < player.mediaItemCount && to < player.mediaItemCount) player.moveMediaItem(from, to)
            },
            onStopAndClear = {
                player.stop()
                player.clearMediaItems()
                expanded = false
                showQueue = false
            },
            onClearUpcoming = {
                val order = player.queueIndices()
                val selected = order.indexOf(player.currentMediaItemIndex)
                if (selected >= 0) order.drop(selected + 1).sortedDescending().forEach { player.removeMediaItem(it) }
            })
        if (showRemote) RemoteLibraryDialog(remote, onClose = { showRemote = false },
            onAccount = { provider -> showRemote = false; accountProvider = provider },
            directory = filesDir.absolutePath, onDownloaded = { added ->
                tracks = (tracks.filterNot { it.id == added.id } + added).sortedBy { it.title.lowercase() }
            },
            onPlay = { items, index ->
                player.setMediaItems(items, index, 0L)
                player.prepare()
                player.play()
                showRemote = false
            }, onDisconnect = {
                if (player.currentMediaItem?.mediaId?.startsWith("remote:") == true) {
                    player.stop()
                    player.clearMediaItems()
                }
                RemotePlaybackRegistry.clear()
            })
        deletingTrack?.let { track ->
            AlertDialog(onDismissRequest = { deletingTrack = null },
                title = { Text(stringResource(R.string.sonora_delete_imported_copy_d606c)) },
                text = { Text("Remove " + track.title + " from the library, favorites and playlists? Your original file will not be deleted. Remove it from the playback queue first.") },
                confirmButton = { TextButton(onClick = { deletingTrack = null; deleteTrack(track) }) { Text(stringResource(R.string.sonora_delete_e2d0a)) } },
                dismissButton = { TextButton(onClick = { deletingTrack = null }) { Text(stringResource(R.string.sonora_cancel_19766)) } })
        }
        renamingPlaylist?.let { playlist ->
            AlertDialog(onDismissRequest = { renamingPlaylist = null }, title = { Text(stringResource(R.string.sonora_rename_playlist_b89f2)) },
                text = { OutlinedTextField(playlistName, { playlistName = it }, singleLine = true, label = { Text(stringResource(R.string.sonora_name_dcd1d)) }) },
                confirmButton = { TextButton(enabled = playlistName.isNotBlank() && playlistName.trim().length <= 120, onClick = {
                    val name = playlistName
                    renamingPlaylist = null
                    changePlaylists { renamePlaylist(filesDir.absolutePath, playlist.id, name) }
                }) { Text(stringResource(R.string.sonora_save_1509f)) } },
                dismissButton = { TextButton(onClick = { renamingPlaylist = null }) { Text(stringResource(R.string.sonora_cancel_19766)) } })
        }
        if (newPlaylist) AlertDialog(
            onDismissRequest = { newPlaylist = false },
            title = { Text(stringResource(R.string.sonora_new_playlist_b5db7)) },
            text = { OutlinedTextField(playlistName, { playlistName = it }, singleLine = true, label = { Text(stringResource(R.string.sonora_name_dcd1d)) }) },
            confirmButton = { TextButton(enabled = playlistName.isNotBlank() && playlistName.trim().length <= 120, onClick = {
                val name = playlistName
                newPlaylist = false
                changePlaylists { createPlaylist(filesDir.absolutePath, name) }
            }) { Text(stringResource(R.string.sonora_create_47594)) } },
            dismissButton = { TextButton(onClick = { newPlaylist = false }) { Text(stringResource(R.string.sonora_cancel_19766)) } }
        )
        playlistTrack?.let { track ->
            AlertDialog(onDismissRequest = { playlistTrack = null }, title = { Text(stringResource(R.string.sonora_add_to_playlist_5d020)) },
                text = {
                    LazyColumn {
                        items(playlists, key = { it.id }) { playlist ->
                            TextButton(onClick = {
                                playlistTrack = null
                                changePlaylists { addPlaylistTrack(filesDir.absolutePath, playlist.id, track.id) }
                            }) { Text(playlist.name) }
                        }
                        if (playlists.isEmpty()) item { Text(stringResource(R.string.sonora_create_a_playlist_first_3f544)) }
                    }
                }, confirmButton = { TextButton(onClick = { playlistTrack = null }) { Text(stringResource(R.string.sonora_close_7d9eb)) } })
        }
        removePlaylist?.let { playlist ->
            AlertDialog(onDismissRequest = { removePlaylist = null }, title = { Text(stringResource(R.string.sonora_delete_playlist_f255f)) },
                text = { Text(stringResource(R.string.sonora_songs_will_remain_in_your_library_da626)) },
                confirmButton = { TextButton(onClick = {
                    selectedPlaylist = null
                    removePlaylist = null
                    changePlaylists { deletePlaylist(filesDir.absolutePath, playlist.id) }
                }) { Text(stringResource(R.string.sonora_delete_e2d0a)) } },
                dismissButton = { TextButton(onClick = { removePlaylist = null }) { Text(stringResource(R.string.sonora_cancel_19766)) } })
        }
    }

    override fun onDestroy() { MediaController.releaseFuture(controllerFuture); super.onDestroy() }
}
