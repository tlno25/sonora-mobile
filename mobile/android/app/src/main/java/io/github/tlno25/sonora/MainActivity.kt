package io.github.tlno25.sonora

import android.net.Uri
import android.graphics.Bitmap
import android.content.ComponentName
import android.os.Bundle
import android.provider.OpenableColumns
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import androidx.core.content.ContextCompat
import com.google.common.util.concurrent.ListenableFuture
import io.github.tlno25.sonora.core.LocalTrack
import io.github.tlno25.sonora.core.TrackDetails
import io.github.tlno25.sonora.core.localTrackDetails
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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        controllerFuture = MediaController.Builder(this, SessionToken(this, ComponentName(this, PlaybackService::class.java))).buildAsync()
        controllerFuture.addListener({
            try {
                player = controllerFuture.get()
                connected = true
            } catch (e: Exception) { connectionError = e.localizedMessage ?: "Playback service unavailable" }
        }, ContextCompat.getMainExecutor(this))
        setContent {
            MaterialTheme {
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
        var tracks by remember { mutableStateOf<List<LocalTrack>>(emptyList()) }
        var playlists by remember { mutableStateOf<List<LocalPlaylist>>(emptyList()) }
        val remote = remember { RemoteLibrary.shared(applicationContext) }
        var showRemote by remember { mutableStateOf(false) }
        var filter by remember { mutableStateOf("") }
        var selectedPlaylist by remember { mutableStateOf<String?>(null) }
        var newPlaylist by remember { mutableStateOf(false) }
        var playlistName by remember { mutableStateOf("") }
        var playlistTrack by remember { mutableStateOf<LocalTrack?>(null) }
        var removePlaylist by remember { mutableStateOf<LocalPlaylist?>(null) }
        var current by remember { mutableStateOf(player.currentMediaItem) }
        var playing by remember { mutableStateOf(player.playWhenReady && player.playbackState != Player.STATE_ENDED) }
        var loading by remember { mutableStateOf(true) }
        var failure by remember { mutableStateOf<String?>(null) }
        var position by remember { mutableLongStateOf(0) }
        var duration by remember { mutableLongStateOf(0) }
        var seeking by remember { mutableStateOf(false) }
        var expanded by remember { mutableStateOf(false) }
        var showQueue by remember { mutableStateOf(false) }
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
                    failure = if (player.currentMediaItem?.mediaId?.startsWith("remote:") == true) "Server playback failed" else error.localizedMessage ?: "Playback failed"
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
        val open = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
            if (uri != null && !loading) scope.launch {
                loading = true
                failure = null
                try {
                    val track = importAudio(uri)
                    tracks = withContext(Dispatchers.IO) { listLocalTracks(filesDir.absolutePath) }
                    playTrack(tracks, track)
                } catch (e: CancellationException) { throw e }
                catch (e: Exception) { failure = e.localizedMessage ?: "Import failed" }
                finally { loading = false }
            }
        }
        fun changePlaylists(action: () -> Unit) {
            scope.launch {
                try {
                    playlists = withContext(Dispatchers.IO) { action(); listPlaylists(filesDir.absolutePath) }
                } catch (e: CancellationException) { throw e }
                catch (e: Exception) { failure = e.localizedMessage ?: "Playlist update failed" }
            }
        }
        val visibleTracks = remember(tracks, playlists, selectedPlaylist, filter) {
            val selected = playlists.firstOrNull { it.id == selectedPlaylist }
            val ordered = if (selected == null) tracks else selected.trackIds.mapNotNull { id -> tracks.firstOrNull { it.id == id } }
            ordered.filter { track -> filter.isBlank() || listOf(track.title, track.artist, track.album).any { it.contains(filter.trim(), ignoreCase = true) } }
        }
        Scaffold { insets ->
            Column(Modifier.padding(insets).fillMaxSize().padding(horizontal = 20.dp)) {
                Row(Modifier.fillMaxWidth().padding(vertical = 12.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("Library", style = MaterialTheme.typography.headlineLarge)
                    Row {
                        TextButton(onClick = { showRemote = true }) { Text("Server") }
                        Button(enabled = !loading, onClick = { open.launch(arrayOf("audio/*")) }) { Text("Import") }
                    }
                }
                OutlinedTextField(filter, { filter = it }, modifier = Modifier.fillMaxWidth(), singleLine = true, label = { Text("Search music") })
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    TextButton(onClick = { selectedPlaylist = null }) { Text("All songs") }
                    TextButton(onClick = { playlistName = ""; newPlaylist = true }) { Text("New playlist") }
                }
                if (playlists.isNotEmpty()) {
                    androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        items(playlists, key = { it.id }) { playlist ->
                            FilterChip(selected = selectedPlaylist == playlist.id, onClick = { selectedPlaylist = playlist.id }, label = { Text(playlist.name) })
                        }
                    }
                }
                if (selectedPlaylist != null) TextButton(onClick = {
                    removePlaylist = playlists.firstOrNull { it.id == selectedPlaylist }
                }) { Text("Delete playlist") }
                if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
                failure?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                if (!loading && tracks.isEmpty()) Text("Import an audio file to start listening.", modifier = Modifier.padding(vertical = 16.dp))
                LazyColumn(Modifier.weight(1f)) {
                    items(visibleTracks, key = { it.id }) { track ->
                        ListItem(
                            headlineContent = { Text(track.title) },
                            supportingContent = { Text(listOf(track.artist, track.album).filter { it.isNotBlank() }.joinToString(" · ")) },
                            modifier = Modifier.clickable { playTrack(visibleTracks, track) },
                            trailingContent = {
                                Box {
                                    TextButton(onClick = { trackMenu = track.id }) { Text("More") }
                                    DropdownMenu(expanded = trackMenu == track.id, onDismissRequest = { trackMenu = null }) {
                                        val canEnqueue = !shuffle && current?.mediaId?.startsWith("remote:") != true && current?.mediaId != track.id
                                        DropdownMenuItem(text = { Text("Play next") }, enabled = canEnqueue,
                                            onClick = { trackMenu = null; enqueue(track, true) })
                                        DropdownMenuItem(text = { Text("Add to queue") }, enabled = canEnqueue,
                                            onClick = { trackMenu = null; enqueue(track, false) })
                                        if (selectedPlaylist != null) {
                                            DropdownMenuItem(text = { Text("Remove from playlist") }, onClick = {
                                                trackMenu = null
                                                val id = selectedPlaylist ?: return@DropdownMenuItem
                                                changePlaylists { removePlaylistTrack(filesDir.absolutePath, id, track.id) }
                                            })
                                        } else {
                                            DropdownMenuItem(text = { Text("Add to playlist") }, onClick = {
                                                trackMenu = null; playlistTrack = track
                                            })
                                        }
                                    }
                                }
                            },
                            leadingContent = { if (current?.mediaId == track.id) Text("♪") }
                        )
                    }
                }
                current?.let { item ->
                    HorizontalDivider()
                    Row(Modifier.fillMaxWidth().clickable { expanded = true }.padding(top = 12.dp),
                        verticalAlignment = androidx.compose.ui.Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        CoverArtwork(artwork, Modifier.size(48.dp))
                        Column(Modifier.weight(1f)) {
                            Text(item.mediaMetadata.title?.toString() ?: "Audio", style = MaterialTheme.typography.titleMedium, maxLines = 1)
                            Text(item.mediaMetadata.artist?.toString().orEmpty(), style = MaterialTheme.typography.bodySmall, maxLines = 1)
                        }
                        TextButton(onClick = { expanded = true }) { Text("Open") }
                    }
                    Slider(value = position.coerceIn(0, duration).toFloat(), onValueChange = {
                        seeking = true
                        position = it.toLong()
                    }, onValueChangeFinished = {
                        player.seekTo(position)
                        seeking = false
                    }, valueRange = 0f..duration.coerceAtLeast(1).toFloat(), enabled = duration > 0)
                    Row(Modifier.fillMaxWidth().padding(bottom = 12.dp), horizontalArrangement = Arrangement.SpaceEvenly) {
                        TextButton(onClick = { player.seekToPrevious() }) { Text("Previous") }
                        Button(onClick = { togglePlayback() }) { Text(if (playing) "Pause" else "Play") }
                        TextButton(enabled = hasNext, onClick = { player.seekToNextMediaItem() }) { Text("Next") }
                    }
                }
            }
        }
        if (expanded && !showQueue) current?.let { item ->
            NowPlayingDialog(item, artwork, details, position, duration, playing, shuffle, repeat, hasNext,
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
                onShowQueue = { showQueue = true })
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
            onClearUpcoming = {
                val order = player.queueIndices()
                val selected = order.indexOf(player.currentMediaItemIndex)
                if (selected >= 0) order.drop(selected + 1).sortedDescending().forEach { player.removeMediaItem(it) }
            })
        if (showRemote) RemoteLibraryDialog(remote, onClose = { showRemote = false },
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
        if (newPlaylist) AlertDialog(
            onDismissRequest = { newPlaylist = false },
            title = { Text("New playlist") },
            text = { OutlinedTextField(playlistName, { playlistName = it }, singleLine = true, label = { Text("Name") }) },
            confirmButton = { TextButton(enabled = playlistName.isNotBlank() && playlistName.trim().length <= 120, onClick = {
                val name = playlistName
                newPlaylist = false
                changePlaylists { createPlaylist(filesDir.absolutePath, name) }
            }) { Text("Create") } },
            dismissButton = { TextButton(onClick = { newPlaylist = false }) { Text("Cancel") } }
        )
        playlistTrack?.let { track ->
            AlertDialog(onDismissRequest = { playlistTrack = null }, title = { Text("Add to playlist") },
                text = {
                    LazyColumn {
                        items(playlists, key = { it.id }) { playlist ->
                            TextButton(onClick = {
                                playlistTrack = null
                                changePlaylists { addPlaylistTrack(filesDir.absolutePath, playlist.id, track.id) }
                            }) { Text(playlist.name) }
                        }
                        if (playlists.isEmpty()) item { Text("Create a playlist first.") }
                    }
                }, confirmButton = { TextButton(onClick = { playlistTrack = null }) { Text("Close") } })
        }
        removePlaylist?.let { playlist ->
            AlertDialog(onDismissRequest = { removePlaylist = null }, title = { Text("Delete playlist?") },
                text = { Text("Songs will remain in your library.") },
                confirmButton = { TextButton(onClick = {
                    selectedPlaylist = null
                    removePlaylist = null
                    changePlaylists { deletePlaylist(filesDir.absolutePath, playlist.id) }
                }) { Text("Delete") } },
                dismissButton = { TextButton(onClick = { removePlaylist = null }) { Text("Cancel") } })
        }
    }

    override fun onDestroy() { MediaController.releaseFuture(controllerFuture); super.onDestroy() }
}
