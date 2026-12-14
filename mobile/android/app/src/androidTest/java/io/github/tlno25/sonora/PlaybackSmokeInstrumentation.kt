package io.github.tlno25.sonora

import android.content.ComponentName
import android.content.Intent
import android.graphics.Bitmap
import android.os.SystemClock
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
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
@RunWith(AndroidJUnit4::class)
class PlaybackSmokeInstrumentation {
    @get:Rule val compose = createEmptyComposeRule()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val targetContext get() = instrumentation.targetContext

    private fun <T> main(action: () -> T): T {
        val result = AtomicReference<Result<T>>()
        instrumentation.runOnMainSync { result.set(runCatching(action)) }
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

    private fun awaitTag(tag: String) {
        compose.waitUntil(30_000) {
            compose.onAllNodesWithTag(tag, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithTag(tag, useUnmergedTree = true).assertIsDisplayed()
    }

    private fun capture(name: String) {
        compose.waitForIdle()
        val image = checkNotNull(instrumentation.uiAutomation.takeScreenshot()) { "Screenshot unavailable" }
        val folder = File(targetContext.filesDir, "ci-screenshots").apply { mkdirs() }
        try {
            File(folder, "$name.png").outputStream().use { stream ->
                check(image.compress(Bitmap.CompressFormat.PNG, 100, stream))
            }
        } finally { image.recycle() }
    }

    @Test
    fun playbackSmoke() {
        val color = byteArrayOf(40, 180.toByte(), 220.toByte(), 255.toByte())
        val pixels = ByteArray(64 * 64 * 4) { i -> color[i % 4] }
        val colors = checkNotNull(io.github.tlno25.sonora.core.artworkTheme(pixels))
        check(colors.dark.accent != colors.light.accent)
        val link = io.github.tlno25.sonora.core.parseServiceLink("spotify:track:0123456789012345678901")
        check(link.provider == io.github.tlno25.sonora.core.PublicProvider.SPOTIFY)
        val auth = io.github.tlno25.sonora.core.beginServiceAuthorization(
            io.github.tlno25.sonora.core.PublicProvider.SPOTIFY, "a".repeat(32))
        check(auth.callbackScheme() == "sonora-mobile")
        val pending = ServiceAccounts.Pending(auth, "a".repeat(32), false)
        val state = checkNotNull(android.net.Uri.parse(auth.authorizationUrl()).getQueryParameter("state"))
        val valid = android.net.Uri.parse("sonora-mobile://account/spotify?code=fake&state=$state")
        check(pending.accepts(valid))
        check(!pending.accepts(android.net.Uri.parse("sonora-mobile://account/spotify?state=wrong&code=fake")))
        check(!pending.accepts(android.net.Uri.parse("sonora-mobile://account/other?state=$state&code=fake")))
        check(!pending.accepts(android.net.Uri.parse("sonora-mobile://account/spotify?state=$state&state=$state&code=fake")))
        check(android.net.Uri.parse(auth.authorizationUrl()).getQueryParameter("code_challenge_method") == "S256")
        check(runCatching { auth.finish("sonora-mobile://account/spotify?state=wrong&code=fake") }.isFailure)
        check(runCatching { io.github.tlno25.sonora.core.connectYoutubeCookie("PREF=fake",0u) }.isFailure)
        val context = targetContext
        val slot = "ci_cookie_roundtrip"
        val credential = ServerCredentials("", "0", "test-only-cookie-value", "youtube-cookie")
        val credentials = ServerCredentialStore(context, slot)
        try {
            credentials.forget()
            credentials.save(credential)
            val restored = ServerCredentialStore(context, slot)
            check(restored.hasSaved() && restored.read() == credential)
            restored.forget()
            check(ServerCredentialStore(context, slot).read() == null)
        } finally { credentials.forget() }
        val japanese = android.content.res.Configuration(context.resources.configuration).apply { setLocale(java.util.Locale.JAPANESE) }
        val ja = context.createConfigurationContext(japanese)
        check(ja.getString(R.string.sonora_settings_74a88) == "設定")
        check(ja.getString(R.string.sonora_library_dc20b) == "ライブラリ")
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
        val startup = SystemClock.elapsedRealtime()
        val scenario = ActivityScenario.launch<MainActivity>(Intent(Intent.ACTION_MAIN).apply {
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
            awaitTag("home-heading")
            awaitTag("home-music")
            val tablet = InstrumentationRegistry.getArguments().getString("sonoraLayout") == "tablet"
            if (tablet) awaitTag("wide-sidebar")
            android.util.Log.i("SonoraSmoke", "Home ready in ${SystemClock.elapsedRealtime() - startup} ms (CI emulator)")
            capture("home")
            // Use Compose's own semantics tree rather than Android's merged
            // AccessibilityNodeInfo text lookup, which is not a UI test contract.
            if (!tablet) {
                compose.onNodeWithTag("open-library").performClick()
                awaitTag("navigate-songs")
                capture("library")
            }
            compose.onNodeWithTag("navigate-songs").performClick()
            awaitTag("songs-search")
            compose.waitUntil(30_000) {
                compose.onAllNodesWithText("First", substring = true).fetchSemanticsNodes().isNotEmpty()
            }
            capture("songs")
            compose.onNodeWithTag("mini-player").performClick()
            awaitTag("expanded-player")
            compose.onNodeWithTag("expanded-play-pause").assertIsDisplayed()
            capture("now-playing")
            compose.onNodeWithTag("close-player").performClick()
            awaitTag("songs-search")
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
            // Exercise the app-owned MediaSession path with common compressed formats,
            // not merely the Rust metadata reader. The test APK carries generated tones.
            for (extension in listOf("mp3", "m4a", "flac", "opus")) {
                val file = File(context.cacheDir, "codec.$extension")
                instrumentation.context.assets.open("tone.$extension").use { input ->
                    file.outputStream().use { output -> input.copyTo(output) }
                }
                try {
                    val track = importLocalTrack(directory, file.absolutePath, "Codec.$extension")
                    check(track.durationMs in 3800uL..4300uL) { "$extension metadata duration" }
                    // A MediaController submits asynchronous commands to the service.
                    // Do not overlap decoder teardown with preparation of the next format.
                    main {
                        controller.pause()
                        controller.stop()
                        controller.clearMediaItems()
                        controller.repeatMode = Player.REPEAT_MODE_OFF
                        controller.shuffleModeEnabled = false
                    }
                    until("$extension previous queue released") {
                        main { controller.mediaItemCount == 0 && controller.playbackState == Player.STATE_IDLE &&
                            !controller.playWhenReady && !controller.isPlaying &&
                            controller.repeatMode == Player.REPEAT_MODE_OFF && !controller.shuffleModeEnabled }
                    }
                    main { controller.setMediaItem(track.mediaItem()) }
                    // MediaSession resolves media IDs asynchronously. Wait for the
                    // accepted item before dispatching prepare and play commands.
                    until("$extension item accepted", timeout = 15_000) {
                        main { controller.currentMediaItem?.mediaId == track.id && controller.mediaItemCount == 1 }
                    }
                    main { controller.prepare(); controller.play() }
                    try {
                        until("$extension decoder clock", timeout = 30_000) {
                            main {
                                controller.playerError?.let { throw IllegalStateException("$extension playback: ${it.errorCodeName}", it) }
                                controller.currentMediaItem?.mediaId == track.id &&
                                    controller.playbackState == Player.STATE_READY && controller.isPlaying && controller.currentPosition >= 200
                            }
                        }
                    } finally {
                        main {
                            android.util.Log.i("SonoraSmoke", "$extension state=${controller.playbackState}, playWhenReady=${controller.playWhenReady}, playing=${controller.isPlaying}, suppression=${controller.playbackSuppressionReason}, position=${controller.currentPosition}, buffered=${controller.bufferedPosition}, error=${controller.playerError?.errorCodeName}")
                        }
                    }
                    main { controller.pause(); controller.stop(); controller.clearMediaItems() }
                    until("$extension queue cleared") {
                        main { controller.mediaItemCount == 0 && controller.playbackState == Player.STATE_IDLE && !controller.playWhenReady }
                    }
                } finally { file.delete() }
            }
        } catch (error: Throwable) {
            runCatching { compose.onRoot(useUnmergedTree = true).printToLog("SonoraSmoke") }
            runCatching { capture("failure") }
            throw error
        } finally {
            main { MediaController.releaseFuture(future) }
            scenario.close()
        }
    }
}
