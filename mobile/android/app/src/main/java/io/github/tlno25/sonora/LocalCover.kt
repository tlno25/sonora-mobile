package io.github.tlno25.sonora

import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.runtime.*
import androidx.compose.foundation.layout.size
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.github.tlno25.sonora.core.localArtwork
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.CancellationException

private data class Thumbnail(val image: Bitmap?)
private val thumbs = object : LruCache<String, Thumbnail>(16 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Thumbnail): Int = value.image?.allocationByteCount ?: 64
}
private val artworkDispatcher = Dispatchers.IO.limitedParallelism(2)

@Composable internal fun LocalCover(directory: String, id: String?, size: Dp = 40.dp, modifier: Modifier = Modifier.size(size)) {
    val pixels = (size.value * 3).toInt().coerceIn(96, 384)
    val cacheKey = "$directory:$id:$pixels"
    var bitmap by remember(cacheKey) { mutableStateOf<Bitmap?>(thumbs.get(cacheKey)?.image) }
    LaunchedEffect(cacheKey) {
        if (id != null) {
            try {
                bitmap = withContext(artworkDispatcher) {
                    val cached = thumbs.get(cacheKey)
                    if (cached != null) cached.image else run {
                        val decoded = decodeCover(localArtwork(directory, id), pixels)
                        thumbs.put(cacheKey, Thumbnail(decoded))
                        decoded
                    }
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { /* Missing artwork is normal. */ }
        }
    }
    CoverArtwork(bitmap, modifier)
}
