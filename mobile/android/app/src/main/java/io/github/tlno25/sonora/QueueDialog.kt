package io.github.tlno25.sonora

import androidx.compose.ui.res.stringResource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.clickable
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.media3.common.MediaItem

internal data class QueueRow(val index: Int, val item: MediaItem)

@Composable
internal fun QueueDialog(rows: List<QueueRow>, selected: Int, shuffle: Boolean,
    onClose: () -> Unit, onPlay: (Int) -> Unit, onRemove: (Int) -> Unit,
    onMove: (Int, Int) -> Unit, onClearUpcoming: () -> Unit, onStopAndClear: () -> Unit) {
    var confirmClear by remember { mutableStateOf(false) }
    val active = rows.indexOfFirst { it.index == selected }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.sonora_playing_queue_8597e)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (shuffle) Text(stringResource(R.string.sonora_shuffled_playback_order_turn_s_c3d70a60),
                    style = MaterialTheme.typography.bodySmall)
                if (rows.isEmpty()) Text(stringResource(R.string.sonora_the_queue_is_empty_e2e65))
                LazyColumn(Modifier.fillMaxWidth().heightIn(max = 360.dp)) {
                    itemsIndexed(rows, key = { _, row -> row.item.mediaId + ":" + row.index }) { index, row ->
                        Column(Modifier.fillMaxWidth()) {
                            TextButton(onClick = { onPlay(row.index) }) {
                                Column(Modifier.fillMaxWidth()) {
                                    if (row.index == selected) Text(stringResource(R.string.sonora_now_playing_0906b), color = MaterialTheme.colorScheme.primary,
                                        style = MaterialTheme.typography.labelSmall)
                                    Text(row.item.mediaMetadata.title?.toString() ?: "Audio", maxLines = 1)
                                    Text(row.item.mediaMetadata.artist?.toString().orEmpty(), maxLines = 1,
                                        style = MaterialTheme.typography.bodySmall)
                                }
                            }
                            if (row.index != selected) {
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                                    TextButton(enabled = !shuffle && index > active + 1,
                                        onClick = { onMove(row.index, rows[index - 1].index) }) { Text(stringResource(R.string.sonora_up_55490)) }
                                    TextButton(enabled = !shuffle && index > active && index < rows.lastIndex,
                                        onClick = { onMove(row.index, rows[index + 1].index) }) { Text(stringResource(R.string.sonora_down_b86d1)) }
                                    TextButton(onClick = { onRemove(row.index) }) { Text(stringResource(R.string.sonora_remove_c3812)) }
                                }
                            }
                            HorizontalDivider()
                        }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.sonora_done_11a67)) } },
        dismissButton = {
            Column {
                TextButton(enabled = active >= 0 && active < rows.lastIndex, onClick = onClearUpcoming) { Text(stringResource(R.string.sonora_clear_upcoming_7b29c)) }
                TextButton(enabled = rows.isNotEmpty(), onClick = { confirmClear = true }) { Text(stringResource(R.string.sonora_stop_and_clear_4b794)) }
            }
        }
    )
    if (confirmClear) AlertDialog(
        onDismissRequest = { confirmClear = false },
        title = { Text(stringResource(R.string.sonora_stop_playback_and_clear_queue_a7c5c)) },
        text = { Text(stringResource(R.string.sonora_songs_will_remain_in_your_library_da626)) },
        confirmButton = { TextButton(onClick = { confirmClear = false; onStopAndClear() }) { Text(stringResource(R.string.sonora_clear_83b12)) } },
        dismissButton = { TextButton(onClick = { confirmClear = false }) { Text(stringResource(R.string.sonora_cancel_19766)) } }
    )
}

@Composable
internal fun QueueSidebar(rows: List<QueueRow>, selected: Int, onClose: () -> Unit,
    onPlay: (Int) -> Unit, onEdit: () -> Unit) {
    Surface(Modifier.width(245.dp).fillMaxHeight(), color = MaterialTheme.colorScheme.surfaceContainerLowest) {
        Column(Modifier.padding(8.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text(stringResource(R.string.sonora_queue_3b2fe), modifier = Modifier.weight(1f).padding(start = 8.dp), style = MaterialTheme.typography.titleMedium)
                TextButton(onClick = onEdit) { Text(stringResource(R.string.sonora_edit_464c4)) }
                TransportButton(R.drawable.sonora_panel_right_open, "Close queue", onClick = onClose)
            }
            val active = rows.indexOfFirst { it.index == selected }
            LazyColumn(Modifier.fillMaxWidth().weight(1f)) {
                itemsIndexed(rows, key = { _, row -> row.item.mediaId + ":" + row.index }) { index, row ->
                    if (index == active || (active >= 0 && index == active + 1)) Text(
                        if (index == active) "Now playing" else "Up next",
                        modifier = Modifier.padding(8.dp), style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    ListItem(
                        colors = ListItemDefaults.colors(containerColor = if (row.index == selected)
                            MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surfaceContainerLowest),
                        leadingContent = { SonoraIcon(if (row.index == selected) R.drawable.sonora_brand else R.drawable.sonora_music) },
                        headlineContent = { Text(row.item.mediaMetadata.title?.toString() ?: "Audio", maxLines = 1) },
                        supportingContent = { Text(row.item.mediaMetadata.artist?.toString().orEmpty(), maxLines = 1) },
                        modifier = Modifier.padding(vertical = 2.dp).then(Modifier.clickable { onPlay(row.index) })
                    )
                }
            }
        }
    }
}
