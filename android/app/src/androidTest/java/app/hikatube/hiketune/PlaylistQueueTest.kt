package app.hikatube.hiketune

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class PlaylistQueueTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val video = Video("Abc_123-456", "First video", "Test channel", null, null)
    private val attempts = AtomicInteger()
    private val finishAdd = CountDownLatch(1)
    @Volatile private var payload = ""

    private inner class Reply(address: String) : HttpURLConnection(URL(address)) {
        private val body = ByteArrayOutputStream()
        private val response by lazy {
            when (url.path) {
                "/healthz" -> 200 to """{"status":"ok"}"""
                "/readyz" -> 200 to """{"status":"ready"}"""
                "/api/v1/config" -> 200 to """{"capabilities":{"downloads":true,"youtube_downloads":true}}"""
                "/api/v1/playlists/fixture/items" -> 200 to """{"items":[${video.savedMetadata()}]}"""
                "/api/v1/queue" -> if (requestMethod == "GET") 200 to """{"items":[]}""" else {
                    require(requestMethod == "POST")
                    payload = body.toString("UTF-8")
                    if (attempts.incrementAndGet() == 1) 503 to "{}" else {
                        check(finishAdd.await(15, TimeUnit.SECONDS))
                        200 to """{"id":"item","video_id":"${video.id}","title":"First video","status":"queued"}"""
                    }
                }
                else -> 404 to "{}"
            }
        }
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getOutputStream() = body
        override fun getResponseCode() = response.first
        override fun getInputStream() = response.second.byteInputStream()
    }

    @Test fun oneTapAddsFromThePlaylistAndAllowsRetryAfterFailure() {
        val base = compose.activity.application
        val directory = File(base.cacheDir, "playlist-queue-${UUID.randomUUID()}").apply { mkdirs() }
        val app = object : Application() {
            init { attachBaseContext(base) }
            override fun getNoBackupFilesDir() = directory
            override fun getSharedPreferences(name: String, mode: Int) = base.getSharedPreferences("queue-test-$name", mode)
        }
        lateinit var model: HikeTuneModel
        try {
            compose.runOnUiThread {
                model = HikeTuneModel(app) { connection, _ -> BackendApi(connection) { Reply(it) } }
                model.connect("https://queue.example", "fixture")
            }
            compose.waitUntil(10_000) { model.config != null && !model.busy }
            compose.setContent {
                CompositionLocalProvider(LocalYouTubeAuthorization provides { _, _ -> error("Unexpected Google sign-in") }) {
                    PlaylistContents(model, model.catalogApi!!, "fixture", "My playlist", null) { fail("Unexpected navigation") }
                }
            }
            val add = compose.onNodeWithText("Add to queue")
            compose.waitUntil(10_000) { compose.onAllNodesWithText("Add to queue").fetchSemanticsNodes().isNotEmpty() }
            add.performScrollTo().assertIsEnabled().performClick()
            compose.waitUntil(10_000) { model.message != null && model.addingVideoIds.isEmpty() }
            compose.runOnIdle {
                assertEquals(1, attempts.get())
                assertNull(model.watch)
                assertTrue(model.queue.isEmpty())
                model.dismissMessage()
            }
            add.assertIsEnabled().performClick()
            compose.onNodeWithText("Adding…").assertIsNotEnabled()
            compose.runOnIdle { model.addVideoToQueue(video) }
            finishAdd.countDown()
            compose.waitUntil(10_000) { model.queue.any { it.videoId == video.id } }
            compose.onNodeWithText("In queue").assertIsNotEnabled()
            compose.onNodeWithText("First video").assertExists()
            compose.runOnIdle {
                model.addVideoToQueue(video)
                assertEquals(video.id, model.queue.single().videoId)
                assertEquals(2, attempts.get())
                assertNull(model.watch)
                assertNull(model.message)
            }
            val sent = JSONObject(payload)
            assertEquals("https://www.youtube.com/watch?v=${video.id}", sent.getString("url"))
            assertTrue(sent.getBoolean("download_requested"))
        } finally {
            finishAdd.countDown()
            directory.deleteRecursively()
        }
    }
}
