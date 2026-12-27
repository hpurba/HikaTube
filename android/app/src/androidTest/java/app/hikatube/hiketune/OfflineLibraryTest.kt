package app.hikatube.hiketune

import android.content.Context
import android.content.ContextWrapper
import androidx.test.core.app.ApplicationProvider
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.ByteArrayInputStream
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import java.util.UUID

class OfflineLibraryTest {
    private lateinit var root: File
    private lateinit var context: Context
    private val origin = "https://backend.example"
    private val item = QueueItem("q1", "local_abc", "Private video", null, null, "ready", 1.0, null, "Saved overview", null, null, null)
    @Before fun setUp() {
        val app = ApplicationProvider.getApplicationContext<Context>()
        root = File(app.cacheDir, "offline-test-${UUID.randomUUID()}").apply { mkdirs() }
        context = object : ContextWrapper(app) { override fun getNoBackupFilesDir() = root }
    }
    @After fun tearDown() { root.deleteRecursively() }

    private fun seed(): SavedVideo {
        val id = UUID.randomUUID().toString()
        val dir = File(root, "offline").apply { mkdirs() }
        File(dir, "$id.mp4").writeBytes(byteArrayOf(0, 0, 0, 12, 102, 116, 121, 112, 105, 115, 111, 109))
        val row = JSONObject().put("file_id", id).put("origin", origin).put("bytes", 12)
            .put("item", JSONObject().put("id", item.id).put("video_id", item.videoId).put("title", item.title).put("status", "ready").put("overview", item.overview))
        File(dir, "library.json").writeText(JSONObject().put("version", 1).put("videos", JSONArray().put(row)).put("events", JSONArray()).toString())
        return SavedVideo(id, origin, item, 12)
    }

    @Test fun savedMediaAndClocksSurviveReopenAndAcknowledgement() {
        seed()
        val now = System.currentTimeMillis()
        val store = OfflineLibrary(context)
        store.record(origin, item, "started", now)
        store.record(origin, item, "finished", now + 1_000)
        store.events(origin).forEach(store::acknowledged)
        val reopened = OfflineLibrary(context)
        val saved = reopened.all().single()
        assertNull(saved.metadata) // Older manifests contain only the queue item.
        assertEquals(now + 1_000 + Retention.FINISH_WINDOW, saved.item.deadline)
        reopened.record(origin, item, "started", now + 500_000)
        reopened.reconcile(origin, item.copy(firstStarted = now + 800_000, deleteAfter = now + Retention.START_WINDOW))
        assertEquals(saved.item.deadline, reopened.all().single().item.deadline)
        assertEquals("Saved overview", saved.item.overview)
        assertEquals(0, reopened.eventCount())
        assertTrue(reopened.events("https://other.example").isEmpty())
    }

    @Test fun failedEventWriteCanBeRetriedWithoutAnInMemoryRetentionClock() {
        val store = OfflineLibrary(context)
        val media = File(root, "offline")
        val backup = File(root, "working-library")
        assertTrue(media.renameTo(backup))
        assertTrue(media.createNewFile()) // Simulate an unavailable private library directory.
        assertTrue(runCatching { store.record(origin, item, "started") }.isFailure)
        assertEquals(0, store.eventCount())
        assertNull(store.deadline(origin, item))
        assertTrue(media.delete())
        assertTrue(backup.renameTo(media))
        store.record(origin, item, "started")
        assertEquals("started", OfflineLibrary(context).events(origin).single().event)
    }

    @Test fun streamObservationsRemainAfterAcknowledgementWithoutLocalCopy() {
        val now = System.currentTimeMillis()
        val store = OfflineLibrary(context)
        store.record(origin, item, "started", now)
        store.events(origin).forEach(store::acknowledged)
        assertEquals(now + Retention.START_WINDOW, OfflineLibrary(context).deadline(origin, item))
        assertNull(store.deadline("https://other.example", item))
    }

    @Test fun earlierServerDeadlineIsDurableEvenBeforeASaveCompletes() {
        val at = System.currentTimeMillis() + 60_000
        val store = OfflineLibrary(context)
        store.reconcile(origin, item.copy(deleteAfter = at))
        store.reconcile(origin, item.copy(deleteAfter = at + Retention.START_WINDOW))
        assertEquals(at, OfflineLibrary(context).deadline(origin, item))
        assertNull(store.deadline("https://other.example", item))
    }

    @Test fun expiredMediaIsBlockedAndDeletedAndPartialFilesArePruned() {
        val saved = seed()
        File(root, "offline/interrupted.part").writeText("partial")
        val store = OfflineLibrary(context)
        assertFalse(File(root, "offline/interrupted.part").exists())
        store.record(origin, item, "started", System.currentTimeMillis() - Retention.START_WINDOW - 1)
        assertTrue(store.all().isEmpty())
        assertFalse(store.file(saved).exists())
        assertEquals(1, store.eventCount())
    }

    @Test fun atomicBackupIsRecoveredBeforeOrphanCleanup() {
        val saved = seed()
        val manifest = File(root, "offline/library.json")
        assertTrue(manifest.renameTo(File(root, "offline/library.json.bak")))
        val store = OfflineLibrary(context)
        assertEquals(saved.fileId, store.all().single().fileId)
        assertTrue(store.file(saved).exists())
        store.remove(store.all().single())
        assertTrue(OfflineLibrary(context).all().isEmpty())
        assertFalse(store.file(saved).exists())
    }
    private val mp4Header = byteArrayOf(0, 0, 0, 12, 102, 116, 121, 112, 105, 115, 111, 109)
    private class Response(url: String, private val bytes: ByteArray, private val length: Long = bytes.size.toLong()) : HttpURLConnection(URL(url)) {
        var disconnected = false
        override fun connect() {}
        override fun disconnect() { disconnected = true }
        override fun usingProxy() = false
        override fun getResponseCode() = 200
        override fun getContentType() = "video/mp4"
        override fun getHeaderFieldLong(name: String?, default: Long) = if (name == "Content-Length") length else default
        override fun getInputStream() = ByteArrayInputStream(bytes)
        override fun getOutputStream() = java.io.ByteArrayOutputStream()
    }
    private fun transferApi(videoId: String? = null): BackendApi = BackendApi(Connection(origin, "private-test-token")) { url ->
        val json = if (url.endsWith("/stream-url")) {
            val seconds = System.currentTimeMillis() / 1000 + 600
            JSONObject().put("url", "$origin/api/v1/queue/q1/stream?expires=$seconds&signature=${"a".repeat(64)}")
                .put("expires_at", java.time.Instant.ofEpochSecond(seconds).toString())
        } else if (videoId != null && url.endsWith("/videos/$videoId")) {
            JSONObject().put("id", videoId).put("title", "Offline title").put("channel", "Example")
                .put("description", "Offline description").put("published_at", "2026-01-02T00:00:00Z")
                .put("published_time_text", "11 months ago").put("view_count", 42).put("duration_seconds", 90)
                .put("thumbnail_url", "https://example.com/private-image")
        } else JSONObject().put("id", item.id).put("video_id", videoId).put("title", item.title).put("status", "ready")
        Response(url, json.toString().toByteArray())
    }

    @Test fun explicitSaveCompletesPrivatelyWithoutBearerOnMediaAndPersists() = runBlocking {
        val responses = mutableListOf<Response>()
        val store = OfflineLibrary(context) { url -> Response(url, mp4Header).also { responses.add(it) } }
        var observedBytes = 0L
        val saved = store.save(transferApi(), item) { count, _ -> observedBytes = count }
        assertEquals(12L, observedBytes)
        assertTrue(store.file(saved).isFile)
        assertEquals(saved.fileId, OfflineLibrary(context).all().single().fileId)
        assertNull(responses.single().getRequestProperty("Authorization"))
        assertTrue(responses.single().disconnected)
        val manifest = File(root, "offline/library.json").readText()
        assertFalse(manifest.contains("private-test-token"))
        assertFalse(manifest.contains("signature="))
        assertFalse(manifest.contains("thumbnail_url"))
    }

    @Test fun catalogMetadataIsAvailableAfterOfflineRelaunch() = runBlocking {
        val videoId = "Abc_123-456"
        val store = OfflineLibrary(context) { url -> Response(url, mp4Header) }
        store.save(transferApi(videoId), item.copy(videoId = videoId)) { _, _ -> }
        val record = OfflineLibrary(context).all().single()
        val details = requireNotNull(record.metadata)
        assertEquals("Offline title", record.item.title)
        assertEquals("Example", record.item.channel)
        assertEquals("Offline description", details.description)
        assertEquals("2026-01-02T00:00:00Z", details.publishedAt)
        assertEquals("11 months ago", details.publishedTimeText)
        assertEquals(42L, details.views)
        assertEquals(90L, record.item.durationSeconds)
        assertNull(details.thumbnail)
        assertFalse(File(root, "offline/library.json").readText().contains("private-image"))
    }

    @Test fun cancelledAndIncompleteSavesNeverPublishMedia() = runBlocking {
        val store = OfflineLibrary(context) { url -> Response(url, mp4Header) }
        val transfer = launch(start = CoroutineStart.LAZY) {
            store.save(transferApi(), item) { _, _ -> cancel() }
        }
        transfer.start(); transfer.join()
        assertTrue(transfer.isCancelled)
        assertTrue(store.all().isEmpty())
        assertTrue(File(root, "offline").listFiles().orEmpty().none { it.extension in listOf("part", "mp4") })
        val broken = OfflineLibrary(context) { url -> Response(url, mp4Header, 24) }
        try { broken.save(transferApi(), item) { _, _ -> }; fail("Expected truncated transfer failure") }
        catch (_: IllegalArgumentException) { /* Expected: 12 bytes cannot satisfy a 24-byte body. */ }
        assertTrue(broken.all().isEmpty())
        assertTrue(File(root, "offline").listFiles().orEmpty().none { it.extension in listOf("part", "mp4") })
    }

}
