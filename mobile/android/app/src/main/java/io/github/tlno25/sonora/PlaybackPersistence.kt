package io.github.tlno25.sonora

import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ShuffleOrder
import io.github.tlno25.sonora.core.LocalTrack
import io.github.tlno25.sonora.core.PlaybackSnapshot
import io.github.tlno25.sonora.core.listLocalTracks
import io.github.tlno25.sonora.core.loadPlaybackSnapshot
import io.github.tlno25.sonora.core.savePlaybackSnapshot
import io.github.tlno25.sonora.core.listRecentIds
import io.github.tlno25.sonora.core.recordRecent
import io.github.tlno25.sonora.core.clearRecents
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File
import java.util.concurrent.Executors

internal fun LocalTrack.mediaItem(): MediaItem =
    MediaItem.Builder().setMediaId(id).setMediaMetadata(
        MediaMetadata.Builder().setTitle(title).setArtist(artist).setAlbumTitle(album)
            .setExtras(Bundle().apply { putInt("sonora.gain_milli", gainMilli.toInt().coerceIn(0, 1000)) }).build()
    ).build()

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun Player.queueIndices(): List<Int> {
    val count = mediaItemCount
    if (!shuffleModeEnabled || currentTimeline.windowCount != count) return (0 until count).toList()
    val timeline = currentTimeline
    val result = ArrayList<Int>(count)
    var index = timeline.getFirstWindowIndex(true)
    while (index != C.INDEX_UNSET && result.size < count) {
        result.add(index)
        index = timeline.getNextWindowIndex(index, Player.REPEAT_MODE_OFF, true)
    }
    return if (result.size == count && result.toSet().size == count) result else (0 until count).toList()
}

/** The service, rather than the activity, owns restoration and periodic saves. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class PlaybackPersistence(context: Context, private val player: ExoPlayer) : Player.Listener {
    private val directory = context.filesDir.absolutePath
    // Serialize writes and reads even across service recreation.
    companion object {
        private val executor = Executors.newSingleThreadExecutor()
        private val history = MutableStateFlow<List<String>>(emptyList())
        val recentIds = history.asStateFlow()
        fun clearHistory(directory: String) {
            executor.execute { runCatching { clearRecents(directory) }.onSuccess { history.value = emptyList() } }
        }
    }
    private val handler = Handler(Looper.getMainLooper())
    private var ready = false
    private var lastRecent: String? = null
    private var touched = false
    private var closed = false
    private var submitted = false
    private var last: PlaybackSnapshot? = null
    private val tick = object : Runnable {
        override fun run() {
            if (closed) return
            if (player.isPlaying) persist()
            handler.postDelayed(this, 10_000L)
        }
    }

    init {
        player.addListener(this)
        executor.execute {
            runCatching { listRecentIds(directory) }.onSuccess { history.value = it }
            val result = runCatching {
                val snapshot = loadPlaybackSnapshot(directory)
                if (snapshot == null) null
                else snapshot to listLocalTracks(directory).associateBy { it.id }
            }
            val saved = result.getOrNull()
            handler.post {
                if (!closed) {
                    if (!touched && player.mediaItemCount == 0 && saved != null) {
                        val (state, tracks) = saved
                        val ids = state.trackIds.filter { tracks.containsKey(it) }
                        val items = ids.mapNotNull { id ->
                            tracks[id]?.let { track ->
                                track.mediaItem().buildUpon().setUri(Uri.fromFile(File(track.path))).build()
                            }
                        }
                        if (items.isNotEmpty()) {
                            val selected = ids.indexOf(state.selectedId).coerceAtLeast(0)
                            val limit = tracks[ids[selected]]?.durationMs?.takeIf { it > 0uL }
                                ?.let { it - 1uL } ?: Long.MAX_VALUE.toULong()
                            val start = if (ids[selected] == state.selectedId)
                                state.positionMs.coerceAtMost(limit.coerceAtMost(Long.MAX_VALUE.toULong())).toLong() else 0L
                            player.setMediaItems(items, selected, start)
                            if (state.shuffle) {
                                val indices = ids.withIndex().associate { it.value to it.index }
                                val order = state.shuffleOrder.mapNotNull { indices[it] }
                                if (order.size == items.size) player.setShuffleOrder(
                                    ShuffleOrder.DefaultShuffleOrder(order.toIntArray(), System.nanoTime())
                                )
                            }
                            player.repeatMode = when (state.repeatMode.toInt()) {
                                1 -> Player.REPEAT_MODE_ALL
                                2 -> Player.REPEAT_MODE_ONE
                                else -> Player.REPEAT_MODE_OFF
                            }
                            player.shuffleModeEnabled = state.shuffle
                            player.playWhenReady = false
                            player.prepare()
                        }
                    }
                    ready = true
                    if (result.isSuccess || touched) persist()
                    else { submitted = true; last = null }
                    handler.postDelayed(tick, 10_000L)
                }
            }
        }
    }

    override fun onEvents(player: Player, events: Player.Events) {
        if (player.isPlaying) {
            val id = player.currentMediaItem?.mediaId
            if (id != null && id != lastRecent) {
                lastRecent = id
                if (id.matches(Regex("[0-9a-f]{32}"))) executor.execute {
                    runCatching { recordRecent(directory, id) }.onSuccess { history.value = it }
                }
            }
        }
        if (player.mediaItemCount == 0) lastRecent = null
        if (events.contains(Player.EVENT_TIMELINE_CHANGED) && player.mediaItemCount > 0) touched = true
        if (events.containsAny(Player.EVENT_TIMELINE_CHANGED, Player.EVENT_MEDIA_ITEM_TRANSITION,
                Player.EVENT_POSITION_DISCONTINUITY, Player.EVENT_PLAY_WHEN_READY_CHANGED,
                Player.EVENT_REPEAT_MODE_CHANGED, Player.EVENT_SHUFFLE_MODE_ENABLED_CHANGED,
                Player.EVENT_PLAYBACK_STATE_CHANGED)) persist()
    }

    private fun capture(): PlaybackSnapshot? {
        val count = player.mediaItemCount
        if (count !in 1..10_000) return null
        val ids = (0 until count).map { player.getMediaItemAt(it).mediaId }
        val localId = Regex("[0-9a-f]{32}")
        if (ids.any { !localId.matches(it) } || ids.toSet().size != count) return null
        val selected = player.currentMediaItem?.mediaId ?: return null
        if (selected !in ids) return null
        return PlaybackSnapshot(
            trackIds = ids,
            shuffleOrder = if (player.shuffleModeEnabled) player.queueIndices().map { ids[it] } else emptyList(),
            selectedId = selected,
            positionMs = player.currentPosition.coerceAtLeast(0).toULong(),
            shuffle = player.shuffleModeEnabled,
            repeatMode = when (player.repeatMode) {
                Player.REPEAT_MODE_ALL -> 1.toUByte()
                Player.REPEAT_MODE_ONE -> 2.toUByte()
                else -> 0.toUByte()
            }
        )
    }

    private fun persist() {
        if (closed || (!ready && !touched)) return
        val state = capture()
        if (submitted && last == state) return
        last = state
        submitted = true
        executor.execute {
            try { savePlaybackSnapshot(directory, state) }
            catch (_: Exception) {
                // Retry a failed write on the next meaningful event or periodic checkpoint.
                handler.post { if (!closed && last == state) submitted = false }
            }
        }
    }

    fun close() {
        persist()
        closed = true
        handler.removeCallbacks(tick)
        player.removeListener(this)
    }
}
