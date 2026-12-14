package io.github.tlno25.sonora

import android.content.Context
import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.TransferListener
import io.github.tlno25.sonora.core.YoutubeAudio
import java.io.IOException

/** All stream access stays in the authenticated Rust provider. Media3 gets
 * ordinary seekable bytes, not an exported provider URL or a WebView. */
@UnstableApi
internal class YoutubeDataSource(private val context: Context) : BaseDataSource(true) {
    private var audio: YoutubeAudio? = null
    private var address: Uri? = null
    private var position = 0L
    private var remaining = 0L
    private var started = false

    override fun open(dataSpec: DataSpec): Long {
        transferInitializing(dataSpec)
        val id = dataSpec.uri.lastPathSegment ?: throw IOException("Missing stream ID")
        val source = RemotePlaybackRegistry.youtube(id) ?: throw IOException("Stream is no longer available")
        try {
            val stream = source.account.openYoutubeAudio(source.link.id, context.cacheDir.absolutePath)
            audio = stream
            val size = stream.totalBytes().toLong()
            if (dataSpec.position < 0 || dataSpec.position > size) throw IOException("Invalid stream position")
            position = dataSpec.position
            remaining = if (dataSpec.length == C.LENGTH_UNSET.toLong()) size - position else minOf(dataSpec.length, size - position)
            address = dataSpec.uri
            started = true
            transferStarted(dataSpec)
            return remaining
        } catch (error: Exception) {
            close()
            throw IOException("YouTube Music playback could not be started. Check the Cookie account and track availability.", error)
        }
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        val requested = minOf(length.toLong(), remaining, 256L * 1024).toInt()
        val bytes = try {
            checkNotNull(audio).readAt(position.toULong(), requested.toUInt())
        } catch (error: Exception) { throw IOException("YouTube Music stream interrupted", error) }
        if (bytes.isEmpty() || bytes.size > requested) throw IOException("Unexpected end of audio")
        bytes.copyInto(buffer, offset)
        position += bytes.size
        remaining -= bytes.size
        bytesTransferred(bytes.size)
        return bytes.size
    }

    override fun getUri(): Uri? = address
    override fun close() {
        audio?.destroy()
        audio = null
        address = null
        remaining = 0
        if (started) { started = false; transferEnded() }
    }
}

/** Dispatch only our opaque app-owned scheme to the provider, preserving
 * Media3's original local file and HTTPS handling for other sources. */
@UnstableApi
internal class SonoraDataSourceFactory(private val context: Context) : DataSource.Factory {
    override fun createDataSource(): DataSource = object : DataSource {
        private val listeners = mutableListOf<TransferListener>()
        private var delegate: DataSource? = null
        override fun addTransferListener(transferListener: TransferListener) {
            listeners.add(transferListener)
            delegate?.addTransferListener(transferListener)
        }
        override fun open(dataSpec: DataSpec): Long {
            check(delegate == null)
            val source = if (dataSpec.uri.scheme == "sonora-youtube") YoutubeDataSource(context)
                else DefaultDataSource.Factory(context).createDataSource()
            listeners.forEach(source::addTransferListener)
            delegate = source
            return source.open(dataSpec)
        }
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
            checkNotNull(delegate).read(buffer, offset, length)
        override fun getUri(): Uri? = delegate?.uri
        override fun getResponseHeaders(): Map<String, List<String>> = delegate?.responseHeaders.orEmpty()
        override fun close() { try { delegate?.close() } finally { delegate = null } }
    }
}
