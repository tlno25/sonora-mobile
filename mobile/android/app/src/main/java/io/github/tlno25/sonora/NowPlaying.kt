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
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            Column(Modifier.fillMaxSize().padding(20.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onClose, modifier = Modifier.testTag("close-player")) { SonoraIcon(R.drawable.sonora_chevron_left, "Close") }
                    Text(stringResource(R.string.sonora_now_playing_0906b), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f).testTag("expanded-player"))
                    TransportButton(R.drawable.sonora_list_music, "Queue", onClick = onShowQueue)
                }
                Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(14.dp)) {
                if (!showLyrics) {
                    CoverArtwork(artwork, Modifier.widthIn(max = 420.dp).fillMaxWidth().aspectRatio(1f))
                } else if (synced.isNotEmpty()) {
                    LazyColumn(Modifier.fillMaxWidth().height(210.dp), state = listState,
                        verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        itemsIndexed(synced) { index, line ->
                            TextButton(onClick = { onSeek(line.startMs.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()) }) {
                                Text(line.text, color = if (index == active) MaterialTheme.colorScheme.primary
                                    else MaterialTheme.colorScheme.onSurfaceVariant,
                                    style = if (index == active) MaterialTheme.typography.titleMedium else MaterialTheme.typography.bodyMedium)
                            }
                        }
                    }
                } else {
                    LazyColumn(Modifier.fillMaxWidth().heightIn(min = 80.dp, max = 210.dp)) {
                        item { Text(details?.plain?.takeIf { it.isNotBlank() } ?: "No lyrics available.") }
                    }
                }
                if (showLyrics) {
                    if (onlineBusy) LinearProgressIndicator(Modifier.fillMaxWidth())
                    onlineStatus?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                    TextButton(enabled = !onlineBusy, onClick = { confirmLookup = true }) { Text(stringResource(R.string.sonora_find_lyrics_online_ca3fe)) }
                }
                Text(item.mediaMetadata.title?.toString() ?: "Audio", style = MaterialTheme.typography.titleLarge)
                Text(item.mediaMetadata.artist?.toString().orEmpty(), style = MaterialTheme.typography.bodyMedium)
                Slider(value = (dragging ?: position.toFloat()).coerceIn(0f, duration.coerceAtLeast(1).toFloat()),
                    onValueChange = { dragging = it }, onValueChangeFinished = {
                        dragging?.let { onSeek(it.toLong()) }; dragging = null
                    }, valueRange = 0f..duration.coerceAtLeast(1).toFloat(), enabled = duration > 0)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text(formatTime(dragging?.toLong() ?: position))
                    Text(formatTime(duration))
                }
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    TransportButton(R.drawable.sonora_skip_back, "Previous", onClick = onPrevious)
                    FilledIconButton(onClick = onPlayPause, modifier = Modifier.size(56.dp)) {
                        SonoraIcon(if (playing) R.drawable.sonora_pause_filled else R.drawable.sonora_play_filled,
                            if (playing) "Pause" else "Play", Modifier.size(28.dp))
                    }
                    TransportButton(R.drawable.sonora_skip_forward, "Next", hasNext, onNext)
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) {
                    FilterChip(selected = shuffle, onClick = onShuffle, label = { Text(stringResource(R.string.sonora_shuffle_317cb)) })
                    FilterChip(selected = repeat != Player.REPEAT_MODE_OFF, onClick = onRepeat, label = {
                        Text(when (repeat) { Player.REPEAT_MODE_ONE -> "Repeat one"; Player.REPEAT_MODE_ALL -> "Repeat all"; else -> "Repeat off" })
                    })
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    TextButton(onClick = { showLyrics = !showLyrics }) { Text(if (showLyrics) "Artwork" else "Lyrics") }
                    if (showLyrics && !item.mediaId.startsWith("remote:")) TextButton(onClick = onImportLyrics) { Text(stringResource(R.string.sonora_import_lyrics_70f35)) }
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
