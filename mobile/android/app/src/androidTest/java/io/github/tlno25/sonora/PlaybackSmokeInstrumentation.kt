package io.github.tlno25.sonora

import android.app.Activity
import android.app.Instrumentation
import android.content.ComponentName
import android.content.Intent
import android.os.Bundle
import android.graphics.Bitmap
import android.view.accessibility.AccessibilityNodeInfo
import android.os.SystemClock
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import io.github.tlno25.sonora.core.PlaybackSnapshot
import io.github.tlno25.sonora.core.importLocalTrack
import io.github.tlno25.sonora.core.loadPlaybackSnapshot
import io.github.tlno25.sonora.core.savePlaybackSnapshot
import io.github.tlno25.sonora.core.setFavorite
import io.github.tlno25.sonora.core.listFavoriteIds
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.math.sin

/** Runs only on the isolated CI emulator. Exercises the real app/service and Rust JNI. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlaybackSmokeInstrumentation : Instrumentation() {
    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        start()
    }

    override fun onStart() {
        try {
            playbackSmoke()
            finish(Activity.RESULT_OK, Bundle().apply { putString("stream", "\nSONORA_PLAYBACK_SMOKE_OK\n") })
        } catch (error: Throwable) {
            finish(Activity.RESULT_CANCELED, Bundle().apply {
                putString("stream", "\nSONORA_PLAYBACK_SMOKE_FAILED: ${error.stackTraceToString()}\n")
            })
        }
    }

    private fun <T> main(action: () -> T): T {
        val result = AtomicReference<Result<T>>()
        runOnMainSync { result.set(runCatching(action)) }
        return result.get().getOrThrow()
    }

    private fun until(description: String, timeout: Long = 15_000, condition: () -> Boolean) {
        val start = SystemClock.elapsedRealtime()
        while (!condition()) {
            check(SystemClock.elapsedRealtime() - start < timeout) { "Timed out: $description" }
            SystemClock.sleep(80)
        }
    }

    private fun makeWave(file: File) {
        val rate = 16_000
        val count = rate * 12
        val pcmBytes = count * 2
        val buffer = ByteBuffer.allocate(44 + pcmBytes).order(ByteOrder.LITTLE_ENDIAN)
        buffer.put("RIFF".toByteArray()).putInt(36 + pcmBytes).put("WAVEfmt ".toByteArray())
            .putInt(16).putShort(1).putShort(1).putInt(rate).putInt(rate * 2)
            .putShort(2).putShort(16).put("data".toByteArray()).putInt(pcmBytes)
        for (index in 0 until count) {
            buffer.putShort((sin(2 * Math.PI * 440 * index / rate) * 512).toInt().toShort())
        }
        file.writeBytes(buffer.array())
    }

    private fun findLabel(label: String): AccessibilityNodeInfo? {
        val root = uiAutomation.rootInActiveWindow ?: return null
        return root.findAccessibilityNodeInfosByText(label).firstOrNull {
            it.text?.toString() == label || it.contentDescription?.toString() == label
        }
    }

    private fun clickLabel(label: String) {
        until("visible control: $label") { findLabel(label) != null }
        var node = findLabel(label)
        while (node != null) {
            if (node.isClickable && node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return
            node = node.parent
        }
        error("Could not activate $label")
    }

    private fun capture(name: String) {
        waitForIdleSync()
        // Let the final navigation/Compose animation settle before sampling the real surface.
        SystemClock.sleep(350)
        val image = checkNotNull(uiAutomation.takeScreenshot()) { "Screenshot unavailable" }
        val folder = File(targetContext.filesDir, "ci-screenshots").apply { mkdirs() }
        try {
            File(folder, "$name.png").outputStream().use { stream ->
                check(image.compress(Bitmap.CompressFormat.PNG, 100, stream))
            }
        } finally { image.recycle() }
    }

    private fun playbackSmoke() {
        val color = byteArrayOf(40, 180.toByte(), 220.toByte(), 255.toByte())
        val pixels = ByteArray(64 * 64 * 4) { i -> color[i % 4] }
        val colors = checkNotNull(io.github.tlno25.sonora.core.artworkTheme(pixels))
        check(colors.dark.accent != colors.light.accent)
        val link = io.github.tlno25.sonora.core.parseServiceLink("spotify:track:0123456789012345678901")
        check(link.provider == io.github.tlno25.sonora.core.PublicProvider.SPOTIFY)
        val context = targetContext
        val directory = context.filesDir.absolutePath
        val wave = File(context.cacheDir, "ci-tone.wav")
        makeWave(wave)
        val first = importLocalTrack(directory, wave.absolutePath, "First.wav")
        val second = importLocalTrack(directory, wave.absolutePath, "Second.wav")
        check(first.durationMs in 11_900uL..12_100uL) { "Native metadata duration incorrect" }
        setFavorite(directory, first.id, true)
        check(first.id in listFavoriteIds(directory))
        savePlaybackSnapshot(directory, PlaybackSnapshot(
            trackIds = listOf(first.id, second.id), shuffleOrder = listOf(second.id, first.id),
            selectedId = second.id, positionMs = 2000uL, shuffle = true, repeatMode = 1.toUByte()
        ))
        val activity = startActivitySync(Intent(Intent.ACTION_MAIN).apply {
            component = ComponentName(context, MainActivity::class.java)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        })
        val future = main {
            MediaController.Builder(context, SessionToken(context, ComponentName(context, PlaybackService::class.java))).buildAsync()
        }
        try {
            val controller = future.get(20, TimeUnit.SECONDS)
            until("restore queue and native decoder readiness") {
                main {
                    controller.mediaItemCount == 2 && controller.currentMediaItem?.mediaId == second.id &&
                        controller.playbackState == Player.STATE_READY && abs(controller.currentPosition - 2000) < 500
                }
            }
            until("home screen") { findLabel("Your music") != null }
            capture("home")
            clickLabel("Library")
            until("songs screen") { uiAutomation.rootInActiveWindow?.findAccessibilityNodeInfosByText("First")?.isNotEmpty() == true }
            capture("songs")
            clickLabel("Open now playing")
            until("expanded player") { findLabel("Now playing") != null }
            capture("now-playing")
            clickLabel("Close")
            main {
                check(!controller.playWhenReady) { "Restore must not autoplay" }
                check(controller.shuffleModeEnabled)
                check(controller.repeatMode == Player.REPEAT_MODE_ALL)
                check(controller.duration in 11_900L..12_100L)
                controller.play()
            }
            until("audio clock advances") { main { controller.isPlaying && controller.currentPosition > 2400 } }
            main { controller.pause() }
            until("pause") { main { !controller.isPlaying && !controller.playWhenReady } }
            main { controller.seekTo(6000) }
            until("seek") { main { abs(controller.currentPosition - 6000) < 500 } }
            until("persist seek") {
                loadPlaybackSnapshot(directory)?.let { it.selectedId == second.id && it.positionMs in 5500uL..6500uL } == true
            }
            main {
                controller.seekToDefaultPosition(0)
                controller.play()
            }
            until("switch track") { main { controller.currentMediaItem?.mediaId == first.id && controller.isPlaying } }
            main {
                controller.pause()
                controller.stop()
                controller.clearMediaItems()
            }
            until("clear saved queue") { loadPlaybackSnapshot(directory) == null }
        } finally {
            main {
                MediaController.releaseFuture(future)
                activity.finish()
            }
        }
    }
}
