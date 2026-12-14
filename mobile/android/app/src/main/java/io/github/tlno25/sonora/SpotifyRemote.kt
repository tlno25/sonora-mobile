package io.github.tlno25.sonora

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.compose.ui.res.stringResource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.clickable
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import com.spotify.android.appremote.api.ConnectionParams
import com.spotify.android.appremote.api.Connector
import com.spotify.android.appremote.api.SpotifyAppRemote
import com.spotify.protocol.client.Subscription
import com.spotify.protocol.types.PlayerState
import io.github.tlno25.sonora.core.PublicProvider
import io.github.tlno25.sonora.core.ServiceLink

/**
 * The official App Remote SDK controls the installed Spotify app. No access tokens,
 * web login credentials or media URLs pass through the native local playback engine.
 */
internal class SpotifyRemote(private val context: Context) {
    private var remote: SpotifyAppRemote? = null
    private var subscription: Subscription<PlayerState>? = null
    private val main = Handler(Looper.getMainLooper())
    private var generation = 0
    var busy by mutableStateOf(false); private set
    var connected by mutableStateOf(false); private set
    var state by mutableStateOf<PlayerState?>(null); private set
    var message by mutableStateOf<String?>(null); private set

    fun connect(client: String, link: ServiceLink, onPlayback: () -> Unit) {
        if (busy) return
        if (connected && remote != null) {
            onPlayback()
            remote?.playerApi?.play("spotify:${link.kind}:${link.id}")?.setErrorCallback {
                main.post { message = "Spotify could not play this item. Check your account and restrictions." }
            }
            return
        }
        if (!client.matches(Regex("[0-9a-fA-F]{32}"))) {
            message = "Enter your registered Spotify Client ID."
            return
        }
        if (!SpotifyAppRemote.isSpotifyInstalled(context)) {
            message = "Install the Spotify app and sign in first."
            return
        }
        disconnect()
        val id = ++generation
        busy = true
        message = null
        val params = ConnectionParams.Builder(client)
            .setRedirectUri("sonora-mobile://spotify-callback")
            .showAuthView(true)
            .build()
        SpotifyAppRemote.connect(context, params, object : Connector.ConnectionListener {
            override fun onConnected(value: SpotifyAppRemote) {
                main.post {
                    if (id != generation) {
                        SpotifyAppRemote.disconnect(value)
                        return@post
                    }
                    remote = value
                    connected = true
                    busy = false
                    subscription = value.playerApi.subscribeToPlayerState().also { sub ->
                        sub.setEventCallback { updated -> main.post { if (id == generation) state = updated } }
                        sub.setErrorCallback { main.post { if (id == generation) message = "Spotify state is unavailable." } }
                    }
                    // A user explicitly requested this link; the provider enforces entitlement.
                    onPlayback()
                    value.playerApi.play("spotify:${link.kind}:${link.id}").setErrorCallback {
                        main.post { if (id == generation) message = "Spotify could not play this item. Check your account and restrictions." }
                    }
                }
            }
            override fun onFailure(error: Throwable) {
                main.post {
                    if (id == generation) {
                        disconnect()
                        message = "Spotify connection failed. Check your Client ID, app signature and redirect URI."
                    }
                }
            }
        })
        main.postDelayed({
            if (id == generation && busy) {
                disconnect()
                message = "Spotify connection timed out. Try again."
            }
        }, 60_000)
    }

    fun pause() {
        remote?.playerApi?.pause()?.setErrorCallback { main.post { message = "Spotify rejected the playback action." } }
    }
    fun seek(position: Long) {
        if (state?.playbackRestrictions?.canSeek != true) return
        remote?.playerApi?.seekTo(position)?.setErrorCallback { main.post { message = "Spotify rejected the seek." } }
    }
    fun toggle() {
        val player = remote?.playerApi ?: return
        val snapshot = state ?: return
        val result = if (snapshot.isPaused) player.resume() else player.pause()
        result.setErrorCallback { main.post { message = "Spotify rejected the playback action." } }
    }
    fun next() {
        if (state?.playbackRestrictions?.canSkipNext != true) return
        remote?.playerApi?.skipNext()?.setErrorCallback { main.post { message = "Spotify rejected the playback action." } }
    }
    fun previous() {
        if (state?.playbackRestrictions?.canSkipPrev != true) return
        remote?.playerApi?.skipPrevious()?.setErrorCallback { main.post { message = "Spotify rejected the playback action." } }
    }
    fun disconnect() {
        generation++
        subscription?.cancel()
        subscription = null
        remote?.let { SpotifyAppRemote.disconnect(it) }
        remote = null
        busy = false
        connected = false
        state = null
    }
}

@Composable
internal fun SpotifyRemoteControls(link: ServiceLink, lifecycleOwner: LifecycleOwner, onPlayback: () -> Unit) {
    if (link.provider != PublicProvider.SPOTIFY) return
    val context = LocalContext.current
    val prefs = remember { context.getSharedPreferences("spotify_remote", Context.MODE_PRIVATE) }
    var client by remember { mutableStateOf(prefs.getString("clientId", "").orEmpty()) }
    val remote = remember(link.id) { SpotifyRemote((lifecycleOwner as? Context) ?: context) }
    DisposableEffect(remote, lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            // Authorization itself may open Spotify while connecting. Do not cancel
            // that attempt; disconnect an already established foreground controller.
            if (event == Lifecycle.Event.ON_STOP && remote.connected) remote.disconnect()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            remote.disconnect()
        }
    }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        HorizontalDivider()
        Text("Spotify App Remote", fontWeight = FontWeight.SemiBold)
        Text(stringResource(R.string.sonora_play_with_the_installed_spotif_c578b1b1),
            style = MaterialTheme.typography.bodySmall)
        if (!remote.connected) {
            OutlinedTextField(client, { client = it.trim() }, label = { Text("Spotify Client ID") }, singleLine = true,
                modifier = Modifier.fillMaxWidth(), enabled = !remote.busy)
            Text("Redirect URI: sonora-mobile://spotify-callback", style = MaterialTheme.typography.bodySmall)
            Button(enabled = !remote.busy && client.length == 32, onClick = {
                prefs.edit().putString("clientId", client).apply()
                remote.connect(client, link, onPlayback)
            }) { Text(if (remote.busy) "Connecting…" else "Connect and play on Spotify") }
            if (remote.busy) TextButton(onClick = { remote.disconnect() }) { Text(stringResource(R.string.sonora_cancel_19766)) }
        } else {
            remote.state?.let { state ->
                Text(state.track?.name.orEmpty(), style = MaterialTheme.typography.titleMedium)
                Text(state.track?.artist?.name.orEmpty(), color = MaterialTheme.colorScheme.onSurfaceVariant)
                val duration = state.track?.duration ?: 0L
                if (duration > 0) LinearProgressIndicator(progress = {
                    (state.playbackPosition.toDouble() / duration).toFloat().coerceIn(0f,1f)
                }, modifier = Modifier.fillMaxWidth())
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                    TransportButton(R.drawable.sonora_skip_back, "Previous", state.playbackRestrictions?.canSkipPrev == true) { remote.previous() }
                    TransportButton(if (state.isPaused) R.drawable.sonora_play_filled else R.drawable.sonora_pause_filled,
                        if (state.isPaused) "Play" else "Pause") { remote.toggle() }
                    TransportButton(R.drawable.sonora_skip_forward, "Next", state.playbackRestrictions?.canSkipNext == true) { remote.next() }
                }
            }
            TextButton(onClick = { remote.disconnect() }) { Text(stringResource(R.string.sonora_disconnect_controller_72582)) }
        }
        remote.message?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) }
    }
}


@Composable
internal fun SpotifyWorkspacePlayer(
    link: ServiceLink, remote: SpotifyRemote, expanded: Boolean, onExpand: () -> Unit,
    onRetry: () -> Unit, onDismiss: () -> Unit
) {
    val state = remote.state
    val duration = state?.track?.duration ?: 0L
    val title = state?.track?.name ?: link.title
    val artist = state?.track?.artist?.name ?: link.subtitle
    val coverMatches = state == null || state.track?.uri == "spotify:${link.kind}:${link.id}"
    var drag by remember(link.id) { mutableStateOf<Float?>(null) }
    var position by remember(state) { mutableLongStateOf(state?.playbackPosition ?: 0L) }
    LaunchedEffect(state) {
        if (state != null && !state.isPaused) {
            while (true) {
                kotlinx.coroutines.delay(250)
                position = (position + 250L).coerceAtMost(duration)
            }
        }
    }
    Surface(shape = MaterialTheme.shapes.large, color = MaterialTheme.colorScheme.surface,
        modifier = Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (expanded) {
                Text("Spotify", style = MaterialTheme.typography.labelMedium)
                if (coverMatches) StreamCover(link, 144) else CoverArtwork(null, Modifier.size(144.dp))
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (!expanded) {
                    if (coverMatches) StreamCover(link, 44) else CoverArtwork(null, Modifier.size(44.dp))
                }
                Column(Modifier.weight(1f).padding(horizontal = 8.dp).clickable { onExpand() }) {
                    Text(title, style = MaterialTheme.typography.titleSmall, maxLines = 1)
                    Text(listOf(artist, "Spotify").filter { it.isNotBlank() }.joinToString(" · "),
                        style = MaterialTheme.typography.bodySmall, maxLines = 1, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (remote.connected && state != null) {
                    TransportButton(R.drawable.sonora_skip_back, "Previous", state.playbackRestrictions?.canSkipPrev == true) { remote.previous() }
                    TransportButton(if (state.isPaused) R.drawable.sonora_play_filled else R.drawable.sonora_pause_filled,
                        if (state.isPaused) "Play" else "Pause") { remote.toggle() }
                    TransportButton(R.drawable.sonora_skip_forward, "Next", state.playbackRestrictions?.canSkipNext == true) { remote.next() }
                } else if (remote.busy) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                } else {
                    TextButton(onClick = onRetry) { Text(sonoraLabel("Play")) }
                }
                TextButton(onClick = onDismiss) { Text("×") }
            }
            if (duration > 0) {
                Slider(value = drag ?: position.toFloat().coerceIn(0f, duration.toFloat()),
                    onValueChange = { drag = it },
                    onValueChangeFinished = { drag?.let { remote.seek(it.toLong()) }; drag = null },
                    valueRange = 0f..duration.toFloat(),
                    enabled = state?.playbackRestrictions?.canSeek == true, modifier = Modifier.height(28.dp))
            }
            remote.message?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error) }
        }
    }
}
