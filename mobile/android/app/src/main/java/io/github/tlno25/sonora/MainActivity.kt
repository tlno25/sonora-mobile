package io.github.tlno25.sonora

import android.os.Bundle
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import io.github.tlno25.sonora.core.initializeLibrary
import io.github.tlno25.sonora.core.mobileCoreVersion
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class MainActivity : ComponentActivity() {
    private lateinit var player: ExoPlayer
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        player = ExoPlayer.Builder(this).build()
        setContent { MaterialTheme { Library() } }
    }

    @Composable
    private fun Library() {
        var track by remember { mutableStateOf<String?>(null) }
        var playing by remember { mutableStateOf(false) }
        var status by remember { mutableStateOf("Opening library…") }
        var failure by remember { mutableStateOf<String?>(null) }
        LaunchedEffect(Unit) {
            status = withContext(Dispatchers.IO) {
                try {
                    val count = initializeLibrary(filesDir.absolutePath)
                    if (count == 1uL) "Core ${mobileCoreVersion()} · Library ready" else "Library schema unavailable"
                } catch (e: Exception) { "Library unavailable: ${e.localizedMessage}" }
            }
        }
        DisposableEffect(player) {
            val listener = object : Player.Listener {
                override fun onIsPlayingChanged(isPlaying: Boolean) { playing = isPlaying }
                override fun onPlayerError(error: androidx.media3.common.PlaybackException) { failure = error.localizedMessage }
            }
            player.addListener(listener)
            onDispose { player.removeListener(listener) }
        }
        val open = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
            uri?.let {
                try {
                    val name = contentResolver.query(it, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                        if (cursor.moveToFirst()) cursor.getString(0) else null
                    } ?: "Audio file"
                    player.setMediaItem(MediaItem.fromUri(it))
                    player.prepare()
                    player.play()
                    track = name
                } catch (e: Exception) { failure = e.localizedMessage }
            }
        }
        Scaffold { insets ->
            Column(Modifier.padding(insets).padding(24.dp).fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text("Library", style = MaterialTheme.typography.headlineLarge)
                Text(status, style = MaterialTheme.typography.bodySmall)
                Button(onClick = { open.launch(arrayOf("audio/*")) }) { Text("Open audio file") }
                track?.let { title ->
                    Text(title, style = MaterialTheme.typography.titleMedium)
                    Button(onClick = { if (player.isPlaying) player.pause() else player.play() }) { Text(if (playing) "Pause" else "Play") }
                }
                failure?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        }
    }
    override fun onDestroy() { player.release(); super.onDestroy() }
}
