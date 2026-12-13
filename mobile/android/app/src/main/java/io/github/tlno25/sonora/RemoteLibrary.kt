package io.github.tlno25.sonora

import android.net.Uri
import android.content.Context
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
import io.github.tlno25.sonora.core.LocalTrack
import io.github.tlno25.sonora.core.BrowseKind
import io.github.tlno25.sonora.core.RemoteCollection
import io.github.tlno25.sonora.core.ServerSession
import io.github.tlno25.sonora.core.TrackDetails
import io.github.tlno25.sonora.core.connectServer
import io.github.tlno25.sonora.core.ServerKind
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID

/** Maps opaque queue IDs to signed URLs and metadata within the app process only. */
internal object RemotePlaybackRegistry {
    data class Source(val uri: Uri, val session: ServerSession, val track: RemoteTrack) {
        override fun toString() = "Source([redacted])"
    }
    private var sources: Map<String, Source> = emptyMap()
    @Synchronized fun install(entries: Map<String, Source>) { sources = entries.toMap() }
    @Synchronized fun resolve(id: String): Uri? = sources[id]?.uri
    @Synchronized private fun source(id: String) = sources[id]
    fun details(id: String): TrackDetails? = source(id)?.let { it.session.trackDetails(it.track) }
    @Synchronized fun clear() { sources = emptyMap() }
}

internal class RemoteLibrary private constructor(context: Context) {
    companion object {
        private var instance: RemoteLibrary? = null
        @Synchronized fun shared(context: Context): RemoteLibrary =
            instance ?: RemoteLibrary(context.applicationContext).also { instance = it }
    }
    private val store = ServerCredentialStore(context)
    var provider by mutableStateOf(ServerKind.SUBSONIC)
    var server by mutableStateOf("")
    var username by mutableStateOf("")
    var password by mutableStateOf("")
    var rememberAccount by mutableStateOf(false)
    var savedAccount by mutableStateOf(store.hasSaved())
        private set
    var query by mutableStateOf("")
    var session by mutableStateOf<ServerSession?>(null)
    var tracks by mutableStateOf<List<RemoteTrack>>(emptyList())
    var collections by mutableStateOf<List<RemoteCollection>>(emptyList())
        private set
    var browseKind by mutableStateOf<BrowseKind?>(null)
        private set
    var parents by mutableStateOf<List<RemoteCollection>>(emptyList())
        private set
    private var cursors by mutableStateOf(listOf(0u))
    var nextCursor by mutableStateOf<UInt?>(null)
        private set
    val hasPreviousPage get() = cursors.size > 1
    val pageNumber get() = cursors.size
    var busy by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)
    var notice by mutableStateOf<String?>(null)

    suspend fun connect() {
        val credentials = ServerCredentials(server.trim(), username, password, provider.name)
        val remember = rememberAccount
        password = ""
        val active = withContext(Dispatchers.IO) {
            connectServer(ServerKind.valueOf(credentials.provider), credentials.server, credentials.username, credentials.password)
        }
        session = active
        try {
            withContext(Dispatchers.IO) {
                if (remember) store.save(credentials) else store.forget()
            }
        } catch (e: CancellationException) { throw e }
        catch (_: Exception) { error = "Connected, but the saved account could not be updated." }
        savedAccount = store.hasSaved()
    }

    suspend fun reconnect() {
        val credentials = withContext(Dispatchers.IO) { store.read() } ?: throw IllegalStateException("No saved account")
        provider = ServerKind.valueOf(credentials.provider)
        server = credentials.server
        username = credentials.username
        rememberAccount = true
        session = withContext(Dispatchers.IO) {
            connectServer(ServerKind.valueOf(credentials.provider), credentials.server, credentials.username, credentials.password)
        }
    }

    suspend fun forgetSaved() {
        withContext(Dispatchers.IO) { store.forget() }
        savedAccount = false
        rememberAccount = false
    }

    suspend fun search() {
        val active = session ?: return
        val text = query
        val result = withContext(Dispatchers.IO) { active.search(text) }
        resetBrowse()
        tracks = result
    }

    private fun resetBrowse() {
        collections = emptyList()
        browseKind = null
        parents = emptyList()
        cursors = listOf(0u)
        nextCursor = null
    }

    private suspend fun loadPage(kind: BrowseKind, path: List<RemoteCollection>, pages: List<UInt>) {
        val active = session ?: return
        val page = withContext(Dispatchers.IO) { active.browseLibrary(kind, path.lastOrNull(), pages.last()) }
        browseKind = kind
        parents = path
        cursors = pages
        collections = page.collections
        tracks = page.tracks
        nextCursor = page.next
    }

    suspend fun browse(kind: BrowseKind) = loadPage(kind, emptyList(), listOf(0u))
    suspend fun open(collection: RemoteCollection) {
        val kind = browseKind ?: return
        loadPage(kind, parents + collection, listOf(0u))
    }
    suspend fun back() {
        val kind = browseKind ?: return
        if (parents.isNotEmpty()) loadPage(kind, parents.dropLast(1), listOf(0u))
    }
    suspend fun nextPage() {
        val kind = browseKind ?: return
        val next = nextCursor ?: return
        if (next !in cursors) loadPage(kind, parents, cursors + next)
    }
    suspend fun previousPage() {
        val kind = browseKind ?: return
        if (hasPreviousPage) loadPage(kind, parents, cursors.dropLast(1))
    }
    suspend fun favorite(track: RemoteTrack, saved: Boolean) {
        val active = session ?: return
        withContext(Dispatchers.IO) { active.setTrackFavorite(track.id, saved) }
        if (!saved && browseKind == BrowseKind.FAVORITES) {
            tracks = tracks.filterNot { it.id == track.id }
        }
    }

    suspend fun download(track: RemoteTrack, directory: String): LocalTrack {
        val active = checkNotNull(session) { "Server is disconnected" }
        return withContext(Dispatchers.IO) { active.downloadTrack(directory, track) }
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
                item to RemotePlaybackRegistry.Source(uri, active, track)
            }
        }
        RemotePlaybackRegistry.install(entries.associate { it.first.mediaId to it.second })
        return entries.map { it.first }
    }

    fun disconnect() {
        session = null
        resetBrowse()
        tracks = emptyList()
        password = ""
        error = null
        notice = null
    }
}

@Composable
internal fun RemoteLibraryDialog(model: RemoteLibrary, onClose: () -> Unit,
    onPlay: (List<MediaItem>, Int) -> Unit, onDisconnect: () -> Unit,
    directory: String, onDownloaded: (LocalTrack) -> Unit) {
    val scope = rememberCoroutineScope()
    var favoriteTarget by remember { mutableStateOf<RemoteTrack?>(null) }
    var downloadTarget by remember { mutableStateOf<RemoteTrack?>(null) }
    fun run(action: suspend () -> Unit) {
        if (model.busy) return
        model.busy = true
        model.error = null
        model.notice = null
        scope.launch {
            try { action() }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { model.error = "Request failed. Check your server, credentials and connection." }
            finally { model.busy = false }
        }
    }
    AlertDialog(
        onDismissRequest = { if (!model.busy) onClose() },
        title = { Text("Music server") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (model.session == null) {
                    Text("Connect to your own HTTPS music server.")
                    if (model.savedAccount) {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            TextButton(enabled = !model.busy, onClick = { run { model.reconnect() } }) { Text("Reconnect saved") }
                            TextButton(enabled = !model.busy, onClick = { run { model.forgetSaved() } }) { Text("Forget") }
                        }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        for (kind in ServerKind.entries) {
                            FilterChip(selected = model.provider == kind, enabled = !model.busy,
                                onClick = { model.provider = kind; model.password = "" },
                                label = { Text(when (kind) { ServerKind.SUBSONIC -> "Subsonic"; ServerKind.JELLYFIN -> "Jellyfin"; ServerKind.PLEX -> "Plex" }) })
                        }
                    }
                    OutlinedTextField(model.server, { model.server = it }, enabled = !model.busy,
                        singleLine = true, label = { Text("https://server.example") })
                    if (model.provider != ServerKind.PLEX) OutlinedTextField(model.username, { model.username = it }, enabled = !model.busy,
                        singleLine = true, label = { Text("Username") })
                    OutlinedTextField(model.password, { model.password = it }, enabled = !model.busy,
                        singleLine = true, visualTransformation = PasswordVisualTransformation(), label = { Text(if (model.provider == ServerKind.PLEX) "Plex access token" else "Password") })
                    Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        Checkbox(checked = model.rememberAccount, onCheckedChange = { model.rememberAccount = it }, enabled = !model.busy)
                        Text("Remember account on this device")
                    }
                    Button(enabled = !model.busy && model.server.isNotBlank() && (model.provider == ServerKind.PLEX || model.username.isNotBlank()) && model.password.isNotEmpty(),
                        onClick = { run { model.connect() } }) { Text("Connect") }
                } else {
                    if (model.savedAccount) TextButton(enabled = !model.busy, onClick = { run { model.forgetSaved() } }) { Text("Forget saved account") }
                    OutlinedTextField(model.query, { model.query = it }, enabled = !model.busy,
                        singleLine = true, label = { Text("Search server") })
                    Button(enabled = !model.busy && model.query.isNotBlank(), onClick = { run { model.search() } }) { Text("Search") }
                    androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        itemsIndexed(BrowseKind.entries) { _, kind ->
                            FilterChip(selected = model.browseKind == kind, enabled = !model.busy,
                                onClick = { run { model.browse(kind) } },
                                label = { Text(kind.name.lowercase().replaceFirstChar { it.uppercase() }) })
                        }
                    }
                    if (model.parents.isNotEmpty()) TextButton(enabled = !model.busy, onClick = { run { model.back() } }) {
                        Text("Back · " + model.parents.last().title, maxLines = 1)
                    }
                    if (model.browseKind != null) Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        TextButton(enabled = !model.busy && model.hasPreviousPage, onClick = { run { model.previousPage() } }) { Text("Previous") }
                        Text("Page " + model.pageNumber, modifier = Modifier.weight(1f))
                        TextButton(enabled = !model.busy && model.nextCursor != null, onClick = { run { model.nextPage() } }) { Text("Next") }
                    }
                    LazyColumn(Modifier.heightIn(max = 300.dp)) {
                        itemsIndexed(model.collections) { _, item ->
                            TextButton(enabled = !model.busy, onClick = { run { model.open(item) } }) {
                                Column(Modifier.fillMaxWidth()) {
                                    Text(item.title, maxLines = 1)
                                    if (item.subtitle.isNotBlank()) Text(item.subtitle, style = MaterialTheme.typography.bodySmall, maxLines = 1)
                                }
                            }
                        }
                        if (model.browseKind != null && model.tracks.isEmpty() && model.collections.isEmpty()) item {
                            Text("No items on this page.", style = MaterialTheme.typography.bodySmall)
                        }
                        itemsIndexed(model.tracks) { index, track ->
                            Row(verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                TextButton(enabled = !model.busy, onClick = {
                                    run { onPlay(model.prepare(), index) }
                                }, modifier = Modifier.weight(1f)) {
                                    Column(Modifier.fillMaxWidth()) {
                                        Text(track.title, maxLines = 1)
                                        Text(listOf(track.artist, track.album).filter { it.isNotBlank() }.joinToString(" · "),
                                            style = MaterialTheme.typography.bodySmall, maxLines = 1)
                                    }
                                }
                                IconButton(enabled = !model.busy, onClick = { favoriteTarget = track }) {
                                    SonoraIcon(R.drawable.sonora_ellipsis, "Track actions")
                                }
                            }
                        }
                    }
                }
                if (model.busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                model.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                model.notice?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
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
    favoriteTarget?.let { track ->
        AlertDialog(onDismissRequest = { favoriteTarget = null },
            title = { Text(track.title) },
            text = {
                Column {
                    TextButton(onClick = { favoriteTarget = null; run { model.favorite(track,true) } }) { Text("Favorite on server") }
                    TextButton(onClick = { favoriteTarget = null; run { model.favorite(track,false) } }) { Text("Remove server favorite") }
                    TextButton(onClick = { favoriteTarget = null; downloadTarget = track }) { Text("Save offline copy") }
                }
            },
            confirmButton = { TextButton(onClick = { favoriteTarget = null }) { Text("Cancel") } })
    }
    downloadTarget?.let { track ->
        AlertDialog(onDismissRequest = { downloadTarget = null },
            title = { Text("Save offline copy?") },
            text = { Text("Download this song from your personal music server into the local library. Up to 256 MiB per song. Only save music you are authorized to keep.") },
            confirmButton = { TextButton(onClick = {
                downloadTarget = null
                run {
                    val added = model.download(track, directory)
                    onDownloaded(added)
                    model.notice = "Saved to local library: " + added.title
                }
            }) { Text("Download") } },
            dismissButton = { TextButton(onClick = { downloadTarget = null }) { Text("Cancel") } })
    }
}
