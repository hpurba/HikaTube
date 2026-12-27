package app.hikatube.hiketune

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection

/** Validate response framing before exposing any bytes to Media3. Returns available bytes. */
internal object MediaResponse {
    fun length(status: Int, position: Long, requestedLength: Long, range: String?, contentLength: String?): Long {
        fun invalid(): Nothing = throw IOException("Invalid media response.")
        val declared = contentLength?.let {
            if (!it.matches(Regex("[0-9]+"))) invalid()
            it.toLongOrNull() ?: invalid()
        }
        val available = when (status) {
            200 -> {
                if (position != 0L) invalid()
                declared ?: -1L
            }
            206 -> {
                val match = range?.let { Regex("bytes ([0-9]+)-([0-9]+)/([0-9]+)", RegexOption.IGNORE_CASE).matchEntire(it) } ?: invalid()
                val (start, end, total) = match.groupValues.drop(1).map { it.toLongOrNull() ?: invalid() }
                if (start != position || end < start || total <= end) invalid()
                val size = end - start + 1 // total > end prevents overflow.
                if (declared != null && declared != size) invalid()
                size
            }
            else -> invalid()
        }
        return if (requestedLength == -1L) available else if (available == -1L) requestedLength else minOf(requestedLength, available)
    }
}

/** Range-capable Media3 HTTP source. Rejects all redirects; never carries bearer headers. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class SignedMediaSource : BaseDataSource(true) {
    private var connection: HttpURLConnection? = null
    private var input: InputStream? = null
    private var current: Uri? = null
    private var started = false
    private var remaining = C.LENGTH_UNSET.toLong()
    override fun open(dataSpec: DataSpec): Long {
        transferInitializing(dataSpec)
        try {
            require(dataSpec.httpMethod == DataSpec.HTTP_METHOD_GET)
            val c = secureConnection(dataSpec.uri.toString())
            connection = c
            c.setRequestProperty("Accept-Encoding", "identity")
            if (dataSpec.position > 0 || dataSpec.length != C.LENGTH_UNSET.toLong()) {
                val end = if (dataSpec.length == C.LENGTH_UNSET.toLong()) "" else Math.addExact(dataSpec.position, dataSpec.length - 1).toString()
                c.setRequestProperty("Range", "bytes=${dataSpec.position}-$end")
            }
            remaining = MediaResponse.length(c.responseCode, dataSpec.position, dataSpec.length,
                c.getHeaderField("Content-Range"), c.getHeaderField("Content-Length"))
            input = c.inputStream
            current = dataSpec.uri
            started = true
            transferStarted(dataSpec)
            return remaining
        } catch (_: Exception) {
            close()
            throw IOException("Media could not be opened. Retry playback or check the connection.")
        }
    }
    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (remaining == 0L) return C.RESULT_END_OF_INPUT
        val count = if (remaining >= 0) minOf(length.toLong(), remaining).toInt() else length
        val n = try { input?.read(buffer, offset, count) ?: -1 } catch (_: Exception) { throw IOException("Media transfer interrupted. Retry playback.") }
        if (n == -1) {
            if (remaining > 0) throw IOException("Media ended before the response was complete.")
            return C.RESULT_END_OF_INPUT
        }
        if (remaining >= 0) remaining -= n
        bytesTransferred(n)
        return n
    }
    override fun getUri(): Uri? = current
    override fun close() {
        try { input?.close() } finally {
            input = null; connection?.disconnect(); connection = null; current = null
            if (started) { started = false; transferEnded() }
        }
    }
    class Factory : DataSource.Factory { override fun createDataSource(): DataSource = SignedMediaSource() }
}
