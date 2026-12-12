package io.github.tlno25.sonora

import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import androidx.media3.common.MediaItem
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import java.io.File
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService

/** Owns the playback lifecycle independently from the activity. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlaybackService : MediaSessionService() {
    private var session: MediaSession? = null
    private var persistence: PlaybackPersistence? = null

    override fun onCreate() {
        super.onCreate()
        val player = ExoPlayer.Builder(this).build().apply {
            setAudioAttributes(AudioAttributes.DEFAULT, true)
            setHandleAudioBecomingNoisy(true)
            setWakeMode(C.WAKE_MODE_LOCAL)
        }
        persistence = PlaybackPersistence(applicationContext, player)
        val launch = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        session = MediaSession.Builder(this, player)
            .setSessionActivity(launch)
            .setCallback(object : MediaSession.Callback {
                override fun onAddMediaItems(mediaSession: MediaSession, controller: MediaSession.ControllerInfo,
                    mediaItems: List<MediaItem>): ListenableFuture<List<MediaItem>> {
                    // Never accept arbitrary URIs from another controller. Only resolve app-owned files.
                    val root = File(filesDir, "Music")
                    val resolved = mediaItems.mapNotNull { item ->
                        if (item.mediaId.startsWith("remote:")) {
                            if (controller.packageName != packageName) return@mapNotNull null
                            val uri = RemotePlaybackRegistry.resolve(item.mediaId) ?: return@mapNotNull null
                            return@mapNotNull item.buildUpon().setUri(uri).build()
                        }
                        if (!item.mediaId.matches(Regex("[0-9a-f]{32}"))) return@mapNotNull null
                        val directory = File(root, item.mediaId)
                        val source = directory.listFiles()?.filter { it.isFile }?.sortedBy { it.name }?.firstOrNull()
                            ?: return@mapNotNull null
                        item.buildUpon().setUri(Uri.fromFile(source)).build()
                    }
                    return if (resolved.size == mediaItems.size) Futures.immediateFuture(resolved)
                    else Futures.immediateFailedFuture(IllegalArgumentException("Track is not in the library"))
                }
            }).build()
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? =
        session.takeIf { controllerInfo.packageName == packageName || controllerInfo.isTrusted }

    override fun onDestroy() {
        persistence?.close()
        persistence = null
        session?.let { it.player.release(); it.release() }
        session = null
        super.onDestroy()
    }
}
