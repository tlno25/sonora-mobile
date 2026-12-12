package io.github.tlno25.sonora

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/** The original Sonora card grid, scaled to native mobile layout units. */
@Composable
internal fun LibraryCard(directory: String, id: String?, title: String, subtitle: String, width: Dp,
    round: Boolean = false, onClick: () -> Unit) {
    Column(Modifier.width(width).clip(MaterialTheme.shapes.small).clickable(onClick = onClick),
        verticalArrangement = Arrangement.spacedBy(4.dp)) {
        LocalCover(directory, id, width, Modifier.fillMaxWidth().aspectRatio(1f)
            .then(if (round) Modifier.clip(CircleShape) else Modifier))
        Text(title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (subtitle.isNotBlank()) Text(subtitle, style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}
