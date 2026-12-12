package io.github.tlno25.sonora

import android.net.Uri
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import io.github.tlno25.sonora.core.RemoteTrack
import io.github.tlno25.sonora.core.SubsonicSession
import io.github.tlno25.sonora.core.connectSubsonic
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID

/** Maps opaque queue IDs to signed stream URLs within the app process only. */
internal object RemotePlaybackRegistry {
    private var sources: Map<String, Uri> = emptyMap()
    @Synchronized fun install(entries: Map<String, Uri>) { sources = entries.toMap() }
    @Synchronized fun resolve(id: String): Uri? = sources[id]
    @Synchronized fun clear() { sources = emptyMap() }
}

internal class RemoteLibrary {
    var server by mutableStateOf("")
    var username by mutableStateOf("")
    var password by mutableStateOf("")
    var query by mutableStateOf("")
    var session by mutableStateOf<SubsonicSession?>(null)
    var tracks by mutableStateOf<List<RemoteTrack>>(emptyList())
    var busy by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)

    suspend fun connect() {
        val address = server
        val user = username
        val secret = password
        password = ""
        session = withContext(Dispatchers.IO) { connectSubsonic(address, user, secret) }
    }

    suspend fun search() {
        val active = session ?: return
        val text = query
        tracks = withContext(Dispatchers.IO) { active.search(text) }
    }

    suspend fun prepare(): List<MediaItem> {
        val active = checkNotNull(session) { "Server is disconnected" }
        val rows = tracks
        val entries = withContext(Dispatchers.IO) {
            rows.map { track ->
                val id = "remote:" + UUID.randomUUID().toString()
                val uri = Uri.parse(active.streamUrl(track.id))
                check(uri.scheme == "https") { "Invalid stream address" }
                val item = MediaItem.Builder().setMediaId(id)
                    .setMediaMetadata(MediaMetadata.Builder().setTitle(track.title)
                        .setArtist(track.artist).setAlbumTitle(track.album).build()).build()
                item to uri
            }
        }
        RemotePlaybackRegistry.install(entries.associate { it.first.mediaId to it.second })
        return entries.map { it.first }
    }

    fun disconnect() {
        session = null
        tracks = emptyList()
        password = ""
        error = null
    }
}

@Composable
internal fun RemoteLibraryDialog(model: RemoteLibrary, onClose: () -> Unit,
    onPlay: (List<MediaItem>, Int) -> Unit, onDisconnect: () -> Unit) {
    val scope = rememberCoroutineScope()
    fun run(action: suspend () -> Unit) {
        if (model.busy) return
        model.busy = true
        model.error = null
        scope.launch {
            try { action() }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { model.error = "Request failed. Check your server, credentials and connection." }
            finally { model.busy = false }
        }
    }
    AlertDialog(
        onDismissRequest = { if (!model.busy) onClose() },
        title = { Text("Subsonic / Navidrome") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (model.session == null) {
                    Text("Connect to your own HTTPS music server. Credentials are kept in memory for this session only.")
                    OutlinedTextField(model.server, { model.server = it }, enabled = !model.busy,
                        singleLine = true, label = { Text("https://server.example") })
                    OutlinedTextField(model.username, { model.username = it }, enabled = !model.busy,
                        singleLine = true, label = { Text("Username") })
                    OutlinedTextField(model.password, { model.password = it }, enabled = !model.busy,
                        singleLine = true, visualTransformation = PasswordVisualTransformation(), label = { Text("Password") })
                    Button(enabled = !model.busy && model.server.isNotBlank() && model.username.isNotBlank() && model.password.isNotEmpty(),
                        onClick = { run { model.connect() } }) { Text("Connect") }
                } else {
                    OutlinedTextField(model.query, { model.query = it }, enabled = !model.busy,
                        singleLine = true, label = { Text("Search server") })
                    Button(enabled = !model.busy && model.query.isNotBlank(), onClick = { run { model.search() } }) { Text("Search") }
                    LazyColumn(Modifier.heightIn(max = 300.dp)) {
                        itemsIndexed(model.tracks) { index, track ->
                            TextButton(enabled = !model.busy, onClick = {
                                run { onPlay(model.prepare(), index) }
                            }) {
                                Column(Modifier.fillMaxWidth()) {
                                    Text(track.title)
                                    Text(listOf(track.artist, track.album).filter { it.isNotBlank() }.joinToString(" · "),
                                        style = MaterialTheme.typography.bodySmall)
                                }
                            }
                        }
                    }
                }
                if (model.busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                model.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = { TextButton(enabled = !model.busy, onClick = onClose) { Text("Close") } },
        dismissButton = {
            if (model.session != null) TextButton(enabled = !model.busy, onClick = {
                model.disconnect()
                onDisconnect()
            }) { Text("Disconnect") }
        }
    )
}
