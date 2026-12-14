package io.github.tlno25.sonora

import android.content.Intent
import android.net.Uri
import android.webkit.WebView
import android.webkit.WebViewClient
import android.webkit.WebResourceRequest
import androidx.compose.ui.res.stringResource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import io.github.tlno25.sonora.core.PublicProvider
import io.github.tlno25.sonora.core.ServiceLink
import io.github.tlno25.sonora.core.parseServiceLink
import io.github.tlno25.sonora.core.searchYoutube
import io.github.tlno25.sonora.core.searchYoutubePlaylists
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun StreamingServices(lifecycleOwner: LifecycleOwner, onClose: () -> Unit, onOpenPlayer: () -> Unit, initialLink: ServiceLink? = null, onYoutubePlay: (ServiceLink) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var input by remember { mutableStateOf("") }
    var query by remember { mutableStateOf("") }
    var key by remember { mutableStateOf("") }
    var results by remember { mutableStateOf<List<ServiceLink>>(emptyList()) }
    var selected by remember { mutableStateOf(initialLink) }
    var busy by remember { mutableStateOf(false) }
    var searchPlaylists by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    fun external(url: String) {
        runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
            .onFailure { error = "No app can open this link." }
    }
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(stringResource(R.string.sonora_streaming_services_df1b4), style = MaterialTheme.typography.headlineSmall)
                    TextButton(onClick = { if (selected != null) selected = null else onClose() }) {
                        Text(if (selected != null) "Back" else "Done")
                    }
                }
                val link = selected
                if (link != null) {
                    Text(link.title, style = MaterialTheme.typography.titleLarge)
                    if (link.subtitle.isNotBlank()) Text(link.subtitle)
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        if (link.provider == PublicProvider.YOUTUBE) {
                            Button(onClick = { onYoutubePlay(link) }) { Text(sonoraLabel("Play")) }
                            Text("YouTube Music uses the Sonora player. Connect a Cookie account in Music servers.", style = MaterialTheme.typography.bodySmall)
                        } else {
                            var preview by remember(link.id) { mutableStateOf(false) }
                            if (preview) EmbeddedService(link, lifecycleOwner, Modifier.fillMaxWidth().height(380.dp))
                            TextButton(onClick = { preview = !preview }) { Text(if (preview) "Close preview" else "Open Spotify embed") }
                            if (!preview) SpotifyRemoteControls(link, lifecycleOwner, onOpenPlayer)
                        }
                        Button(onClick = { external(link.canonicalUrl) }) { Text(stringResource(R.string.sonora_open_in_official_app_or_browser_6bb97)) }
                        Text(stringResource(R.string.sonora_playback_uses_the_provider_s_o_9be589e2), style = MaterialTheme.typography.bodySmall)
                    }
                } else {
                    Text("YouTube / YouTube Music · Spotify", style = MaterialTheme.typography.titleMedium)
                    OutlinedTextField(input, { input = it }, label = { Text(stringResource(R.string.sonora_paste_a_youtube_or_spotify_link_b596d)) }, singleLine = true, modifier = Modifier.fillMaxWidth())
                    Button(enabled = input.isNotBlank(), onClick = {
                        try { selected = parseServiceLink(input); error = null; onOpenPlayer() }
                        catch (_: Exception) { error = "Enter a valid YouTube or Spotify link." }
                    }) { Text(stringResource(R.string.sonora_open_player_9dace)) }
                    HorizontalDivider()
                    Text(stringResource(R.string.sonora_youtube_search_b96bf), style = MaterialTheme.typography.titleMedium)
                    OutlinedTextField(key, { key = it }, label = { Text(stringResource(R.string.sonora_your_youtube_data_api_key_optional_89315)) },
                        singleLine = true, visualTransformation = PasswordVisualTransformation(), modifier = Modifier.fillMaxWidth())
                    OutlinedTextField(query, { query = it }, label = { Text(stringResource(R.string.sonora_search_music_cbf6f)) }, singleLine = true, modifier = Modifier.fillMaxWidth())
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilterChip(selected = !searchPlaylists, enabled = !busy, onClick = { searchPlaylists = false }, label = { Text(stringResource(R.string.sonora_videos_c9a96)) })
                        FilterChip(selected = searchPlaylists, enabled = !busy, onClick = { searchPlaylists = true }, label = { Text(stringResource(R.string.sonora_playlists_dcd0a)) })
                    }
                    Row {
                        Button(enabled = !busy && key.isNotBlank() && query.isNotBlank(), onClick = {
                            busy = true; error = null
                            val q = query; val secret = key; val playlists = searchPlaylists
                            scope.launch {
                                try { results = withContext(Dispatchers.IO) { if (playlists) searchYoutubePlaylists(q, secret) else searchYoutube(q, secret) } }
                                catch (e: CancellationException) { throw e }
                                catch (_: Exception) { error = "Search failed. Check API key and quota." }
                                finally { busy = false }
                            }
                        }) { Text(stringResource(R.string.sonora_search_youtube_24c0f)) }
                        TextButton(enabled = query.isNotBlank(), onClick = {
                            onOpenPlayer()
                            external("https://open.spotify.com/search/" + Uri.encode(query))
                        }) { Text(stringResource(R.string.sonora_search_spotify_98412)) }
                    }
                    TextButton(enabled = query.isNotBlank(), onClick = {
                        onOpenPlayer()
                        external("https://music.youtube.com/search?q=" + Uri.encode(query))
                    }) { Text(stringResource(R.string.sonora_search_youtube_music_in_browser_f131f)) }
                    if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                    LazyColumn(Modifier.weight(1f)) {
                        items(results, key = { it.id }) { result ->
                            TextButton(onClick = { selected = result; onOpenPlayer() }) {
                                Column(Modifier.fillMaxWidth()) {
                                    Text(result.title); Text(result.subtitle, style = MaterialTheme.typography.bodySmall)
                                }
                            }
                        }
                    }
                }
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        }
    }
}

@Composable
private fun EmbeddedService(link: ServiceLink, owner: LifecycleOwner, modifier: Modifier) {
    val context = LocalContext.current
    val web = remember(link.embedUrl) {
        WebView(context).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.mediaPlaybackRequiresUserGesture = true
            settings.allowFileAccess = false
            settings.allowContentAccess = false
            settings.mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                    if (!request.isForMainFrame) return false
                    val uri = request.url
                    return uri.scheme != "https" || uri.host !in setOf("www.youtube.com", "open.spotify.com")
                }
            }
            loadUrl(link.embedUrl, mapOf("Referer" to "https://${context.packageName}"))
        }
    }
    DisposableEffect(web, owner) {
        var suspended = false
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                suspended = true
                web.onPause()
                web.loadUrl("about:blank")
            }
            if (event == Lifecycle.Event.ON_RESUME && suspended) {
                suspended = false
                web.onResume()
                web.loadUrl(link.embedUrl, mapOf("Referer" to "https://${context.packageName}"))
            }
        }
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            web.stopLoading()
            web.loadUrl("about:blank")
            web.destroy()
        }
    }
    key(link.embedUrl) { AndroidView(factory = { web }, modifier = modifier) }
}
