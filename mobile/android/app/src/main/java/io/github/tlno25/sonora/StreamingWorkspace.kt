package io.github.tlno25.sonora

import android.graphics.Bitmap
import android.util.LruCache
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.stringResource
import io.github.tlno25.sonora.core.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private val streamCovers = object : LruCache<String, Bitmap>(12 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
}
private val coverDispatcher = Dispatchers.IO.limitedParallelism(4)
internal fun providerName(provider: PublicProvider) = if (provider == PublicProvider.YOUTUBE) "YouTube Music" else "Spotify"

@Composable
internal fun StreamCover(link: ServiceLink, size: Int) {
    val address = link.artworkUrl
    val image by produceState<Bitmap?>(null, address) {
        value = null
        if (address != null) value = withContext(coverDispatcher) {
            streamCovers.get(address) ?: try {
                decodeCover(serviceArtwork(address), 384)?.also { streamCovers.put(address, it) }
            } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        }
    }
    CoverArtwork(image, Modifier.size(size.dp))
}

@Composable
private fun StreamRow(link: ServiceLink, onOpen: (ServiceLink) -> Unit) {
    ListItem(
        headlineContent = { Text(link.title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        supportingContent = { Text(link.subtitle, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        leadingContent = { StreamCover(link, 44) },
        trailingContent = {
            SonoraIcon(if (link.kind in listOf("playlist", "album")) R.drawable.sonora_list_music else R.drawable.sonora_play_filled)
        },
        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.background),
        modifier = Modifier.clickable { onOpen(link) }
    )
}

/** Shared workspace section. The live account is the identity of its cache;
 * never carry a previous user's media into a replacement account. */
@Composable
internal fun StreamingWorkspace(
    provider: PublicProvider, session: ServiceAccount, page: String, query: String,
    onOpen: (ServiceLink, List<ServiceLink>) -> Unit, onManage: () -> Unit, onBrowse: (String) -> Unit
) {
    var parent by remember(session, page) { mutableStateOf<ServiceLink?>(null) }
    var revision by remember(session, page) { mutableIntStateOf(0) }
    var search by remember(session, page) { mutableStateOf("") }
    var next by remember(session, page, parent, search, revision) { mutableStateOf<String?>(null) }
    var rows by remember(session, page, parent, search, revision) { mutableStateOf<List<ServiceLink>>(emptyList()) }
    var shelves by remember(session, page, parent, revision) { mutableStateOf<List<AccountShelf>>(emptyList()) }
    var busy by remember(session, page, parent, search, revision) { mutableStateOf(false) }
    var failed by remember(session, page, parent, search, revision) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val kind = when {
        parent?.kind == "album" -> AccountBrowse.ALBUM_ITEMS
        parent != null -> AccountBrowse.PLAYLIST_ITEMS
        page == "Playlists" -> AccountBrowse.PLAYLISTS
        page == "Albums" -> AccountBrowse.ALBUMS
        page == "Search" -> AccountBrowse.SEARCH
        else -> AccountBrowse.FAVORITES
    }
    val home = page == "Home" && parent == null
    fun open(link: ServiceLink, queue: List<ServiceLink> = rows) {
        if (link.kind == "playlist" || link.kind == "album") parent = link else onOpen(link, queue)
    }
    LaunchedEffect(session, page, parent, revision, search) {
        if (page == "Search" && search.isBlank() && parent == null) return@LaunchedEffect
        busy = true
        failed = false
        try {
            if (home) {
                // Show saved library shelves before requesting the longer provider feed.
                for ((label, type) in listOf("Playlists" to AccountBrowse.PLAYLISTS,
                    "Favorites" to AccountBrowse.FAVORITES, "Albums" to AccountBrowse.ALBUMS)) {
                    try {
                        val result = withContext(Dispatchers.IO) { session.browse(type, "", "", null) }
                        if (result.items.isNotEmpty()) shelves = shelves + AccountShelf(label, result.items.distinctBy { it.kind + ":" + it.id }.take(12))
                    } catch (e: CancellationException) { throw e } catch (_: Exception) { failed = true }
                }
                try {
                    val feed = withContext(Dispatchers.IO) { session.homeFeed() }
                    shelves = feed + shelves
                } catch (e: CancellationException) { throw e } catch (_: Exception) { failed = true }
            } else {
                val result = withContext(Dispatchers.IO) { session.browse(kind, search, parent?.id.orEmpty(), null) }
                rows = result.items
                next = result.next
            }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { failed = true }
        finally { busy = false }
    }
    Column(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(providerName(provider), style = MaterialTheme.typography.titleLarge)
                Text(session.accountName(), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            TextButton(onClick = onManage) { Text(stringResource(R.string.workspace_account)) }
            TextButton(enabled = !busy, onClick = { session.refreshLibrary(); revision++ }) {
                Text(stringResource(R.string.workspace_refresh))
            }
        }
        if (parent != null) {
            TextButton(onClick = { parent = null }) { Text("‹ " + parent!!.title) }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                StreamCover(parent!!, 96)
                Column(Modifier.weight(1f)) {
                    Text(parent!!.title, style = MaterialTheme.typography.titleLarge)
                    Text(parent!!.subtitle)
                    Button(enabled = provider != PublicProvider.YOUTUBE || rows.any { it.kind == "video" }, onClick = {
                        if (provider == PublicProvider.YOUTUBE) rows.firstOrNull { it.kind == "video" }?.let { onOpen(it, rows) }
                        else onOpen(parent!!, rows)
                    }) { Text(stringResource(R.string.workspace_play_collection)) }
                }
            }
        } else if (page == "Search") {
            Button(enabled = !busy && query.isNotBlank(), onClick = { search = query.trim(); revision++ }) {
                Text(stringResource(R.string.workspace_search_provider, providerName(provider)))
            }
            if (search.isNotEmpty() && search != query.trim()) Text(stringResource(R.string.workspace_previous_results, search), style = MaterialTheme.typography.bodySmall)
        }
        if (home) {
            shelves.forEach { shelf ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(sonoraLabel(shelf.title), style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
                    if (shelf.title in listOf("Playlists","Favorites","Albums"))
                        TextButton(onClick = { onBrowse(shelf.title) }) { Text(stringResource(R.string.sonora_see_all_d7a8c)) }
                }
                LazyRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    items(shelf.items.distinctBy { it.kind + ":" + it.id }, key = { it.kind + ":" + it.id }) { item ->
                        Column(Modifier.width(132.dp).clickable { open(item, shelf.items) }, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            StreamCover(item, 132)
                            Text(item.title, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleSmall)
                            Text(item.subtitle, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            }
        } else {
            val visible = if (page == "Search" || query.isBlank()) rows else rows.filter {
                it.title.contains(query, ignoreCase = true) || it.subtitle.contains(query, ignoreCase = true)
            }
            visible.forEach { row -> StreamRow(row) { open(it, visible) } }
            if (next != null) TextButton(enabled = !busy, onClick = {
                val cursor = next ?: return@TextButton
                val collection = parent
                busy = true
                scope.launch {
                    try {
                        val result = withContext(Dispatchers.IO) { session.browse(kind, search, collection?.id.orEmpty(), cursor) }
                        if (parent == collection) {
                            rows = (rows + result.items).distinctBy { it.kind + ":" + it.id }
                            next = result.next
                        }
                    } catch (e: CancellationException) { throw e } catch (_: Exception) { failed = true }
                    finally { busy = false }
                }
            }) { Text(stringResource(R.string.workspace_load_more)) }
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (failed) Text(stringResource(R.string.workspace_partial_failure), color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
        if (!busy && !failed && (if (home) shelves.isEmpty() else rows.isEmpty()) && (page != "Search" || search.isNotEmpty()))
            Text(stringResource(R.string.workspace_empty), style = MaterialTheme.typography.bodySmall)
    }
}
