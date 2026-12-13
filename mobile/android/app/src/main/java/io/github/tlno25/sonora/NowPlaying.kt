package io.github.tlno25.sonora

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.ui.res.stringResource
import androidx.compose.foundation.Image
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.window.DialogWindowProvider
import androidx.compose.ui.graphics.luminance
import androidx.core.view.WindowCompat
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import io.github.tlno25.sonora.core.TrackDetails

@Composable
internal fun CoverArtwork(bitmap: Bitmap?, modifier: Modifier = Modifier) {
    Surface(modifier = modifier, shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surfaceVariant) {
        if (bitmap != null) Image(bitmap.asImageBitmap(), contentDescription = "Album artwork",
            contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            SonoraIcon(R.drawable.sonora_music, modifier = Modifier.size(24.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

internal fun decodeCover(bytes: ByteArray, maxPixels: Int = 1024): Bitmap? {
    if (bytes.isEmpty()) return null
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / sample > maxPixels) sample *= 2
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
}

@Composable
internal fun NowPlayingDialog(item: MediaItem, artwork: Bitmap?, details: TrackDetails?,
    position: Long, duration: Long, playing: Boolean, shuffle: Boolean, repeat: Int, hasNext: Boolean,
    onClose: () -> Unit, onPlayPause: () -> Unit, onPrevious: () -> Unit, onNext: () -> Unit,
    onSeek: (Long) -> Unit, onShuffle: () -> Unit, onRepeat: () -> Unit, onImportLyrics: () -> Unit, onShowQueue: () -> Unit, onlineBusy: Boolean, onlineStatus: String?, onLookupLyrics: () -> Unit) {
    var showLyrics by remember { mutableStateOf(false) }
    var confirmLookup by remember { mutableStateOf(false) }
    var dragging by remember(item.mediaId) { mutableStateOf<Float?>(null) }
    val synced = details?.synced.orEmpty()
    val active = synced.indexOfLast { it.startMs <= position.coerceAtLeast(0).toULong() }
    val listState = rememberLazyListState()
    LaunchedEffect(item.mediaId, showLyrics, active) {
        if (showLyrics && active >= 0) listState.animateScrollToItem(active)
    }
    val isRadio = item.mediaId.startsWith("remote:radio:")
    val display: @Composable (Modifier, Boolean) -> Unit = { modifier, lyricsVisible ->
        BoxWithConstraints(modifier, contentAlignment = Alignment.Center) {
            val side = minOf(maxWidth, maxHeight, 420.dp)
            if (!lyricsVisible || isRadio) {
                CoverArtwork(artwork, Modifier.size(side.coerceAtLeast(0.dp)))
            } else {
                Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (synced.isNotEmpty()) {
                        LazyColumn(Modifier.weight(1f).fillMaxWidth(), state = listState,
                            verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            itemsIndexed(synced) { index, line ->
                                TextButton(onClick = { onSeek(line.startMs.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()) }) {
                                    Text(line.text, color = if (index == active) MaterialTheme.colorScheme.primary
                                        else MaterialTheme.colorScheme.onSurfaceVariant,
                                        style = if (index == active) MaterialTheme.typography.titleLarge else MaterialTheme.typography.bodyLarge)
                                }
                            }
                        }
                    } else {
                        LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                            item { Text(details?.plain?.takeIf { it.isNotBlank() } ?: "No lyrics available.") }
                        }
                    }
                    if (onlineBusy) LinearProgressIndicator(Modifier.fillMaxWidth())
                    onlineStatus?.let { Text(it, style = MaterialTheme.typography.bodySmall, maxLines = 2) }
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) {
                        TextButton(enabled = !onlineBusy, onClick = { confirmLookup = true }) {
                            Text(stringResource(R.string.sonora_find_lyrics_online_ca3fe), maxLines = 2)
                        }
                        if (!item.mediaId.startsWith("remote:")) {
                            TextButton(onClick = onImportLyrics) {
                                Text(stringResource(R.string.sonora_import_lyrics_70f35), maxLines = 2)
                            }
                        }
                    }
                }
            }
        }
    }
    val controls: @Composable (Modifier) -> Unit = { modifier ->
        Column(modifier, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(item.mediaMetadata.title?.toString() ?: "Audio", style = MaterialTheme.typography.titleLarge,
                maxLines = 2, overflow = TextOverflow.Ellipsis)
            item.mediaMetadata.artist?.toString()?.takeIf { it.isNotBlank() }?.let {
                Text(it, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            if (!isRadio) {
                Slider(value = (dragging ?: position.toFloat()).coerceIn(0f, duration.coerceAtLeast(1).toFloat()),
                    onValueChange = { dragging = it }, onValueChangeFinished = {
                        dragging?.let { onSeek(it.toLong()) }; dragging = null
                    }, valueRange = 0f..duration.coerceAtLeast(1).toFloat(), enabled = duration > 0)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(formatTime(dragging?.toLong() ?: position), style = MaterialTheme.typography.bodySmall)
                    Text(formatTime(duration), style = MaterialTheme.typography.bodySmall)
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
                TransportButton(R.drawable.sonora_skip_back, "Previous", enabled = !isRadio, onClick = onPrevious)
                FilledIconButton(onClick = onPlayPause, modifier = Modifier.size(56.dp).testTag("expanded-play-pause")) {
                    SonoraIcon(if (playing) R.drawable.sonora_pause_filled else R.drawable.sonora_play_filled,
                        if (playing) "Pause" else "Play", Modifier.size(28.dp))
                }
                TransportButton(R.drawable.sonora_skip_forward, "Next", hasNext && !isRadio, onNext)
            }
            if (!isRadio) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically) {
                IconToggleButton(checked = shuffle, onCheckedChange = { onShuffle() }) {
                    SonoraIcon(R.drawable.sonora_shuffle, "Shuffle",
                        tint = if (shuffle) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
                }
                TextButton(onClick = { showLyrics = !showLyrics }) { Text(if (showLyrics) "Artwork" else "Lyrics") }
                IconToggleButton(checked = repeat != Player.REPEAT_MODE_OFF, onCheckedChange = { onRepeat() }) {
                    SonoraIcon(if (repeat == Player.REPEAT_MODE_ONE) R.drawable.sonora_repeat_one else R.drawable.sonora_repeat,
                        when (repeat) { Player.REPEAT_MODE_ONE -> "Repeat one"; Player.REPEAT_MODE_ALL -> "Repeat all"; else -> "Repeat off" },
                        tint = if (repeat != Player.REPEAT_MODE_OFF) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val view = LocalView.current
        val lightBars = MaterialTheme.colorScheme.background.luminance() > 0.5f
        SideEffect {
            (view.parent as? DialogWindowProvider)?.window?.let { window ->
                WindowCompat.getInsetsController(window, view).apply {
                    isAppearanceLightStatusBars = lightBars
                    isAppearanceLightNavigationBars = lightBars
                }
            }
        }
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().padding(horizontal = 20.dp, vertical = 8.dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onClose, modifier = Modifier.testTag("close-player")) { SonoraIcon(R.drawable.sonora_chevron_left, "Close") }
                    Text(stringResource(R.string.sonora_now_playing_0906b), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f).testTag("expanded-player"))
                    TransportButton(R.drawable.sonora_list_music, "Queue", onClick = onShowQueue)
                }
                BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
                    if (maxWidth >= 560.dp && maxWidth > maxHeight) {
                        Row(Modifier.fillMaxSize(), horizontalArrangement = Arrangement.spacedBy(20.dp),
                            verticalAlignment = Alignment.CenterVertically) {
                            display(Modifier.weight(1f).fillMaxHeight(), showLyrics)
                            controls(Modifier.weight(1f).verticalScroll(rememberScrollState()))
                        }
                    } else {
                        Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            display(Modifier.weight(1f).fillMaxWidth(), showLyrics)
                            controls(Modifier.widthIn(max = 460.dp).fillMaxWidth())
                        }
                    }
                }
            }
        }
    }
    if (confirmLookup) AlertDialog(
        onDismissRequest = { confirmLookup = false },
        title = { Text(stringResource(R.string.sonora_find_lyrics_with_lrclib_93144)) },
        text = { Text(stringResource(R.string.sonora_the_song_title_artist_album_an_388b7e50)) },
        confirmButton = { TextButton(onClick = { confirmLookup = false; onLookupLyrics() }) { Text(stringResource(R.string.sonora_search_49c26)) } },
        dismissButton = { TextButton(onClick = { confirmLookup = false }) { Text(stringResource(R.string.sonora_cancel_19766)) } }
    )
}

private fun formatTime(ms: Long): String {
    val seconds = ms.coerceAtLeast(0) / 1000
    return "%d:%02d".format(seconds / 60, seconds % 60)
}
