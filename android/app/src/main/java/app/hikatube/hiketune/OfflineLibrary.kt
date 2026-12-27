package app.hikatube.hiketune

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.util.LruCache
import android.util.AtomicFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID
import kotlin.coroutines.coroutineContext

data class SavedVideo(val fileId: String, val origin: String, val item: QueueItem, val bytes: Long, val metadata: Video? = null) {
    val key get() = "$origin|${item.id}"
    val expired get() = item.deadline?.let { System.currentTimeMillis() >= it } == true
}
data class PlaybackRecord(val origin: String, val id: String, val event: String, val at: Long)
data class KnownDeadline(val origin: String, val id: String, val at: Long)

/** Completed files and a credential-free manifest live in noBackupFilesDir, never shared storage. */
class OfflineLibrary(context: Context, private val open: (String) -> java.net.HttpURLConnection = ::secureConnection) {
    private val directory = File(context.noBackupFilesDir, "offline").apply { mkdirs() }
    private val manifest = AtomicFile(File(directory, "library.json"))
    private val posterLock = Mutex()
    private val posters = object : LruCache<String, Bitmap>(6 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
    }
    private var records = mutableListOf<SavedVideo>()
    private var outbox = mutableListOf<PlaybackRecord>()
    // Local retention times, independently durable from original timestamps in the sync outbox.
    // Invalid observations use the time of recording here, never recalculated on retry/reopen.
    private var observations = mutableListOf<PlaybackRecord>()
    private var deadlines = mutableListOf<KnownDeadline>()
    init {
        if (manifest.baseFile.exists() || File(manifest.baseFile.path + ".bak").exists()) {
            val j = JSONObject(String(manifest.readFully(), Charsets.UTF_8))
            require(j.getInt("version") == 1)
            records = j.getJSONArray("videos").list { row ->
                val id = UUID.fromString(row.getString("file_id")).toString()
                SavedVideo(id, UrlPolicy.origin(row.getString("origin")), QueueItem.decode(row.getJSONObject("item")), row.getLong("bytes"),
                    row.optJSONObject("metadata")?.let(Video::decode))
            }.toMutableList()
            outbox = j.optJSONArray("events")?.list { row ->
                val event = row.getString("event"); require(event in listOf("started", "finished"))
                PlaybackRecord(UrlPolicy.origin(row.getString("origin")), row.getString("id"), event, row.getLong("at"))
            }?.toMutableList() ?: mutableListOf()
            observations = j.optJSONArray("observations")?.list { row ->
                val event = row.getString("event"); require(event in listOf("started", "finished"))
                PlaybackRecord(UrlPolicy.origin(row.getString("origin")), row.getString("id"), event, row.getLong("at"))
            }?.toMutableList() ?: outbox.toMutableList()
            deadlines = j.optJSONArray("deadlines")?.list { row ->
                KnownDeadline(UrlPolicy.origin(row.getString("origin")), row.getString("id"), row.getLong("at"))
            }?.toMutableList() ?: mutableListOf()
        }
        val known = records.map { "${it.fileId}.mp4" }.toSet()
        directory.listFiles()?.filter { it.extension == "part" || (it.extension == "mp4" && it.name !in known) }?.forEach { it.delete() }
        prune()
    }
    @Synchronized fun all(): List<SavedVideo> { prune(); return records.filterNot { it.expired } }
    @Synchronized fun events(origin: String) = outbox.filter { it.origin == origin }
    @Synchronized fun eventCount() = outbox.size
    @Synchronized fun acknowledged(event: PlaybackRecord) {
        val previous = outbox.toMutableList()
        outbox.remove(event)
        try { persist() } catch (e: Exception) { outbox = previous; throw e }
    }
    @Synchronized private fun effective(origin: String, item: QueueItem): QueueItem {
        val events = observations.filter { it.origin == origin && it.id == item.id }
        val saved = records.find { it.origin == origin && it.item.id == item.id }?.item
        return item.copy(
            createdAt = item.createdAt ?: saved?.createdAt,
            firstStarted = listOfNotNull(item.firstStarted, saved?.firstStarted, events.minOfOrNull { it.at }).minOrNull(),
            finished = listOfNotNull(item.finished, saved?.finished, events.filter { it.event == "finished" }.minOfOrNull { it.at }).minOrNull(),
            deleteAfter = listOfNotNull(item.deleteAfter, saved?.deleteAfter,
                deadlines.find { it.origin == origin && it.id == item.id }?.at).minOrNull())
    }
    @Synchronized fun deadline(origin: String, item: QueueItem) = effective(origin, item).deadline
    fun file(saved: SavedVideo) = File(directory, "${UUID.fromString(saved.fileId)}.mp4")
    suspend fun poster(saved: SavedVideo): Bitmap? = withContext(Dispatchers.IO) {
        posterLock.withLock {
            if (saved.expired || !file(saved).isFile) return@withLock null
            posters.get(saved.fileId)?.let { return@withLock it }
            val reader = MediaMetadataRetriever()
            try {
                reader.setDataSource(file(saved).absolutePath)
                reader.getScaledFrameAtTime(-1, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 320, 180)?.also {
                    posters.put(saved.fileId, it)
                }
            } catch (_: RuntimeException) { null }
            finally { runCatching { reader.release() } }
        }
    }
    @Synchronized fun find(origin: String, id: String) = all().find { it.origin == origin && it.item.id == id }
    @Synchronized fun remove(saved: SavedVideo) {
        check(!file(saved).exists() || file(saved).delete()) { "Could not remove private media." }
        records.removeAll { it.key == saved.key }
        posters.remove(saved.fileId)
        persist()
    }
    @Synchronized fun prune() {
        val obsolete = records.filter { it.expired || !file(it).isFile }
        val removed = obsolete.filter { !file(it).exists() || file(it).delete() }
        if (removed.isNotEmpty()) { records.removeAll(removed.toSet()); persist() }
    }
    @Synchronized fun reconcile(origin: String, item: QueueItem) {
        val oldDeadline = deadlines.find { it.origin == origin && it.id == item.id }
        val newDeadline = Retention.earliest(oldDeadline?.at, item.deadline)
        val deadlineChanged = newDeadline != null && newDeadline != oldDeadline?.at
        if (deadlineChanged) {
            oldDeadline?.let { deadlines.remove(it) }
            deadlines.add(KnownDeadline(origin, item.id, newDeadline!!))
        }
        val previous = records.toList()
        records = records.map { saved ->
            if (saved.origin != origin || saved.item.id != item.id) saved else saved.copy(item = effective(origin, saved.item.copy(
                createdAt = item.createdAt ?: saved.item.createdAt,
                firstStarted = Retention.earliest(saved.item.firstStarted, item.firstStarted),
                finished = Retention.earliest(saved.item.finished, item.finished),
                deleteAfter = Retention.earliest(saved.item.deleteAfter, item.deleteAfter))))
        }.toMutableList()
        prune()
        if (previous != records || deadlineChanged) persist()
    }
    @Synchronized fun cacheOverview(origin: String, id: String, summary: String) {
        records = records.map { if (it.origin == origin && it.item.id == id) it.copy(item = it.item.copy(overview = summary)) else it }.toMutableList()
        persist()
    }
    @Synchronized fun record(origin: String, item: QueueItem, event: String, at: Long = System.currentTimeMillis(), now: Long = System.currentTimeMillis()) {
        require(event in listOf("started", "finished"))
        val createdAt = item.createdAt ?: records.find { it.origin == origin && it.item.id == item.id }?.item?.createdAt
        val localAt = Retention.localObservation(at, createdAt, now)
        val observation = PlaybackRecord(origin, item.id, event, localAt)
        val old = observations.find { it.origin == origin && it.id == item.id && it.event == event }
        if (old != null && old.at <= localAt) return
        val previousObservations = observations
        val previousRecords = records
        val previousOutbox = outbox
        observations = (observations.filterNot { it == old } + observation).toMutableList()
        records = records.map { saved ->
            if (saved.origin != origin || saved.item.id != item.id) saved else saved.copy(item = saved.item.copy(
                firstStarted = Retention.earliest(saved.item.firstStarted, localAt),
                finished = if (event == "finished") Retention.earliest(saved.item.finished, localAt) else saved.item.finished))
        }.toMutableList()
        outbox = (outbox + PlaybackRecord(origin, item.id, event, at)).toMutableList()
        try { persist() } catch (e: Exception) {
            observations = previousObservations
            records = previousRecords
            outbox = previousOutbox
            throw e
        }
    }

    suspend fun save(api: BackendApi, original: QueueItem, accountRevision: Long? = api.accountRevision(),
                     progress: (Long, Long?) -> Unit): SavedVideo = withContext(Dispatchers.IO) {
        // Refresh retention/readiness immediately before the explicit transfer, never when rendering rows.
        val item = effective(api.connection.origin, api.item(original.id)).let { it.copy(overview = it.overview ?: original.overview) }
        reconcile(api.connection.origin, item)
        require(item.ready && item.deadline?.let { it > System.currentTimeMillis() } != false) { "Video is not ready or has expired." }
        val metadata = item.videoId?.takeIf(::validVideoId)?.let { videoId ->
            try {
                Video.decode(api.request(videoRoute(videoId), expectedAccount = accountRevision))
                    .takeIf { it.id == videoId }?.copy(thumbnail = null)
            } catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (_: Exception) { null } // Provider metadata is optional for a prepared file.
        }
        val url = api.stream(item.id)
        val id = UUID.randomUUID().toString()
        val partial = File(directory, "$id.part")
        val complete = File(directory, "$id.mp4")
        val c = open(url)
        try {
            if (c.responseCode != 200 || c.contentType?.substringBefore(';') != "video/mp4") throw IOException("Offline transfer was rejected.")
            val total = c.getHeaderFieldLong("Content-Length", -1).takeIf { it > 0 }
            val ceiling = 8L * 1024 * 1024 * 1024
            require(total == null || total <= ceiling) { "This video exceeds the 8 GiB offline limit." }
            val required = total ?: 64L * 1024 * 1024
            require(directory.usableSpace > required + 512L * 1024 * 1024) { "Not enough private storage for this video." }
            var count = 0L
            var lastUpdate = 0L
            c.inputStream.use { input ->
                partial.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        coroutineContext.ensureActive()
                        val n = input.read(buffer)
                        if (n == -1) break
                        coroutineContext.ensureActive()
                        require(deadline(api.connection.origin, item)?.let { System.currentTimeMillis() < it } != false) { "This video reached its removal time." }
                        count += n
                        require(count <= ceiling && directory.usableSpace > 512L * 1024 * 1024) { "Offline storage limit reached." }
                        output.write(buffer, 0, n)
                        val now = System.currentTimeMillis()
                        if (now - lastUpdate >= 250) { progress(count, total); lastUpdate = now }
                    }
                    output.fd.sync()
                }
            }
            coroutineContext.ensureActive()
            require(count > 0 && (total == null || count == total)) { "The download was incomplete. Retry saving it." }
            val header = partial.inputStream().use { it.readNBytesCompatHeader() }
            require(header.size == 12 && String(header.copyOfRange(4, 8), Charsets.US_ASCII) == "ftyp") { "The backend did not return an MP4 video." }
            require(partial.renameTo(complete)) { "Could not publish the completed video." }
            val details = item.copy(thumbnail = null, title = metadata?.title?.ifBlank { item.title } ?: item.title,
                channel = metadata?.channel?.takeIf { it.isNotBlank() } ?: item.channel,
                durationSeconds = metadata?.duration ?: item.durationSeconds)
            var saved = SavedVideo(id, api.connection.origin, details, count, metadata)
            val transferContext = coroutineContext
            synchronized(this@OfflineLibrary) {
                transferContext.ensureActive()
                saved = saved.copy(item = effective(api.connection.origin, saved.item))
                require(!saved.expired) { "This video reached its removal time." }
                val previous = records
                records = (previous.filterNot { it.key == saved.key } + saved).toMutableList()
                try { persist() }
                catch (e: Exception) { records = previous; throw e }
                previous.filter { it.key == saved.key }.forEach { file(it).delete(); posters.remove(it.fileId) }
            }
            saved
        } finally {
            c.disconnect(); partial.delete()
            synchronized(this@OfflineLibrary) { if (records.none { it.fileId == id }) complete.delete() }
        }
    }

    private fun java.io.InputStream.readNBytesCompatHeader(): ByteArray {
        val header = ByteArray(12); var offset = 0
        while (offset < 12) { val n = read(header, offset, 12 - offset); if (n < 0) break; offset += n }
        return header.copyOf(offset)
    }

    private fun persist() {
        val rows = JSONArray()
        records.forEach { saved ->
            val item = saved.item
            fun iso(time: Long?) = time?.let { java.time.Instant.ofEpochMilli(it).toString() } ?: JSONObject.NULL
            val j = JSONObject().put("id", item.id).put("video_id", item.videoId).put("title", item.title)
                .put("channel", item.channel).put("status", "ready").put("progress", 1)
                .put("duration_seconds", item.durationSeconds)
                .put("overview", item.overview).put("first_started_at", iso(item.firstStarted))
                .put("finished_at", iso(item.finished)).put("delete_after", iso(item.deleteAfter)).put("created_at", iso(item.createdAt))
            rows.put(JSONObject().put("file_id", saved.fileId).put("origin", saved.origin).put("item", j).put("bytes", saved.bytes)
                .put("metadata", saved.metadata?.savedMetadata()))
        }
        val events = JSONArray()
        outbox.forEach { events.put(JSONObject().put("origin", it.origin).put("id", it.id).put("event", it.event).put("at", it.at)) }
        val clocks = JSONArray()
        observations.forEach { clocks.put(JSONObject().put("origin", it.origin).put("id", it.id).put("event", it.event).put("at", it.at)) }
        val known = JSONArray()
        deadlines.forEach { known.put(JSONObject().put("origin", it.origin).put("id", it.id).put("at", it.at)) }
        val bytes = JSONObject().put("version", 1).put("videos", rows).put("events", events).put("observations", clocks).put("deadlines", known).toString().toByteArray()
        val out = manifest.startWrite()
        try { out.write(bytes); manifest.finishWrite(out) } catch (e: Exception) { manifest.failWrite(out); throw e }
    }
}
