package app.hikatube.hiketune

import android.content.Context
import android.net.Uri
import androidx.media3.datasource.DataSpec
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

/** Opt-in read-only check. The private input is provided by the operator on a test device. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class LiveBackendReadTest {
    @Test fun authenticatedCatalogQueueAndMediaRange() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val supplied = File(context.cacheDir, "live-connection.json")
        assumeTrue("No live server supplied", supplied.isFile)
        val settings = JSONObject(supplied.readText())
        val api = BackendApi(Connection(UrlPolicy.origin(settings.getString("origin")), settings.getString("token")))
        val config = api.test()
        if (config.supports("youtube_browse")) {
            assertTrue(api.browse("", null).items.isNotEmpty())
        }
        val ready = api.queue().first { it.ready }
        val media = SignedMediaSource()
        val ticket = api.stream(ready.id)
        val request = DataSpec.Builder().setUri(Uri.parse(ticket)).setPosition(4).setLength(8).build()
        try {
            assertEquals(8L, media.open(request))
            val bytes = ByteArray(8)
            var read = 0
            while (read < bytes.size) {
                val count = media.read(bytes, read, bytes.size - read)
                assertTrue(count > 0)
                read += count
            }
            assertEquals("ftyp", String(bytes, 0, 4, Charsets.US_ASCII))
        } finally { media.close() }
    }
}
