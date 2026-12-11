package io.github.tlno25.sonora

import android.net.Uri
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
import androidx.media3.common.AudioAttributes
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import io.github.tlno25.sonora.core.LocalTrack
import io.github.tlno25.sonora.core.importLocalTrack
import io.github.tlno25.sonora.core.initializeLibrary
import io.github.tlno25.sonora.core.listLocalTracks
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : ComponentActivity() {
    private lateinit var player: ExoPlayer
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        player = ExoPlayer.Builder(this).build().apply {
            setAudioAttributes(AudioAttributes.DEFAULT, true)
            setHandleAudioBecomingNoisy(true)
        }
        setContent { MaterialTheme { Library() } }
    }

    private fun playTrack(tracks: List<LocalTrack>, selected: LocalTrack) {
        val index = tracks.indexOfFirst { it.id == selected.id }
        if (index < 0) return
        player.setMediaItems(tracks.map {
            MediaItem.Builder().setMediaId(it.id).setUri(Uri.fromFile(File(it.path)))
                .setMediaMetadata(MediaMetadata.Builder().setTitle(it.title).setArtist(it.artist).build())
                .build()
        }, index, 0L)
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
        var current by remember { mutableStateOf(player.currentMediaItem) }
        var playing by remember { mutableStateOf(player.isPlaying) }
        var loading by remember { mutableStateOf(true) }
        var failure by remember { mutableStateOf<String?>(null) }
        var position by remember { mutableLongStateOf(0) }
        var duration by remember { mutableLongStateOf(0) }
        var seeking by remember { mutableStateOf(false) }

        LaunchedEffect(Unit) {
            try {
                tracks = withContext(Dispatchers.IO) {
                    check(initializeLibrary(filesDir.absolutePath) == 1uL)
                    listLocalTracks(filesDir.absolutePath)
                }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { failure = e.localizedMessage ?: "Cannot open the library" }
            finally { loading = false }
        }
        DisposableEffect(player) {
            val listener = object : Player.Listener {
                override fun onIsPlayingChanged(isPlaying: Boolean) { playing = isPlaying }
                override fun onMediaItemTransition(item: MediaItem?, reason: Int) { current = item }
                override fun onPlayerError(error: androidx.media3.common.PlaybackException) {
                    failure = error.localizedMessage ?: "Playback failed"
                }
            }
            player.addListener(listener)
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
        Scaffold { insets ->
            Column(Modifier.padding(insets).fillMaxSize().padding(horizontal = 20.dp)) {
                Row(Modifier.fillMaxWidth().padding(vertical = 12.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("Library", style = MaterialTheme.typography.headlineLarge)
                    Button(enabled = !loading, onClick = { open.launch(arrayOf("audio/*")) }) { Text("Import") }
                }
                if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
                failure?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                if (!loading && tracks.isEmpty()) Text("Import an audio file to start listening.", modifier = Modifier.padding(vertical = 16.dp))
                LazyColumn(Modifier.weight(1f)) {
                    items(tracks, key = { it.id }) { track ->
                        ListItem(
                            headlineContent = { Text(track.title) },
                            supportingContent = { Text(listOf(track.artist, track.album).filter { it.isNotBlank() }.joinToString(" · ")) },
                            modifier = Modifier.clickable { playTrack(tracks, track) },
                            leadingContent = { if (current?.mediaId == track.id) Text("♪") }
                        )
                    }
                }
                current?.let { item ->
                    HorizontalDivider()
                    Text(item.mediaMetadata.title?.toString() ?: "Audio", style = MaterialTheme.typography.titleMedium, modifier = Modifier.padding(top = 12.dp))
                    Slider(value = position.coerceIn(0, duration).toFloat(), onValueChange = {
                        seeking = true
                        position = it.toLong()
                    }, onValueChangeFinished = {
                        player.seekTo(position)
                        seeking = false
                    }, valueRange = 0f..duration.coerceAtLeast(1).toFloat(), enabled = duration > 0)
                    Row(Modifier.fillMaxWidth().padding(bottom = 12.dp), horizontalArrangement = Arrangement.SpaceEvenly) {
                        TextButton(onClick = { player.seekToPrevious() }) { Text("Previous") }
                        Button(onClick = {
                            if (player.isPlaying) player.pause() else {
                                if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
                                player.play()
                            }
                        }) { Text(if (playing) "Pause" else "Play") }
                        TextButton(enabled = player.hasNextMediaItem(), onClick = { player.seekToNextMediaItem() }) { Text("Next") }
                    }
                }
            }
        }
    }

    override fun onDestroy() { player.release(); super.onDestroy() }
}
