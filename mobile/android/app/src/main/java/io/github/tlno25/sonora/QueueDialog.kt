package io.github.tlno25.sonora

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
        title = { Text("Playing queue") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (shuffle) Text("Shuffled playback order. Turn shuffle off to reorder manually.",
                    style = MaterialTheme.typography.bodySmall)
                if (rows.isEmpty()) Text("The queue is empty.")
                LazyColumn(Modifier.fillMaxWidth().heightIn(max = 360.dp)) {
                    itemsIndexed(rows, key = { _, row -> row.item.mediaId + ":" + row.index }) { index, row ->
                        Column(Modifier.fillMaxWidth()) {
                            TextButton(onClick = { onPlay(row.index) }) {
                                Column(Modifier.fillMaxWidth()) {
                                    if (row.index == selected) Text("Now playing", color = MaterialTheme.colorScheme.primary,
                                        style = MaterialTheme.typography.labelSmall)
                                    Text(row.item.mediaMetadata.title?.toString() ?: "Audio", maxLines = 1)
                                    Text(row.item.mediaMetadata.artist?.toString().orEmpty(), maxLines = 1,
                                        style = MaterialTheme.typography.bodySmall)
                                }
                            }
                            if (row.index != selected) {
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                                    TextButton(enabled = !shuffle && index > active + 1,
                                        onClick = { onMove(row.index, rows[index - 1].index) }) { Text("Up") }
                                    TextButton(enabled = !shuffle && index > active && index < rows.lastIndex,
                                        onClick = { onMove(row.index, rows[index + 1].index) }) { Text("Down") }
                                    TextButton(onClick = { onRemove(row.index) }) { Text("Remove") }
                                }
                            }
                            HorizontalDivider()
                        }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text("Done") } },
        dismissButton = {
            Column {
                TextButton(enabled = active >= 0 && active < rows.lastIndex, onClick = onClearUpcoming) { Text("Clear upcoming") }
                TextButton(enabled = rows.isNotEmpty(), onClick = { confirmClear = true }) { Text("Stop and clear") }
            }
        }
    )
    if (confirmClear) AlertDialog(
        onDismissRequest = { confirmClear = false },
        title = { Text("Stop playback and clear queue?") },
        text = { Text("Songs will remain in your library.") },
        confirmButton = { TextButton(onClick = { confirmClear = false; onStopAndClear() }) { Text("Clear") } },
        dismissButton = { TextButton(onClick = { confirmClear = false }) { Text("Cancel") } }
    )
}

@Composable
internal fun QueueSidebar(rows: List<QueueRow>, selected: Int, onClose: () -> Unit,
    onPlay: (Int) -> Unit, onEdit: () -> Unit) {
    Surface(Modifier.width(245.dp).fillMaxHeight(), color = MaterialTheme.colorScheme.surfaceContainerLowest) {
        Column(Modifier.padding(8.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                Text("Queue", modifier = Modifier.weight(1f).padding(start = 8.dp), style = MaterialTheme.typography.titleMedium)
                TextButton(onClick = onEdit) { Text("Edit") }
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
