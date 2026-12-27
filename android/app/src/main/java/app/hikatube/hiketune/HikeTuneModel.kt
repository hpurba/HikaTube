package app.hikatube.hiketune

import android.app.Application
import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.UUID

data class Transfer(val attempt: String, val title: String, val bytes: Long = 0, val total: Long? = null, val state: String = "Waiting", val error: String? = null)
data class Watch(val origin: String, val item: QueueItem, val saved: SavedVideo? = null)

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class HikeTuneModel internal constructor(
    application: Application,
    private val createApi: (Connection, YouTubeSession) -> BackendApi
) : AndroidViewModel(application) {
    constructor(application: Application) : this(application, { connection, session -> BackendApi(connection, session) })

    private val googlePrefs = application.getSharedPreferences("youtube-account", 0)
    internal var accountGeneration by mutableStateOf(0)
        private set
    internal var googleSignedIn by mutableStateOf(false)
        private set
    internal var playlistTarget by mutableStateOf<String?>(null)
    internal var googleSession: YouTubeSession? = null
        private set

    private fun backend(connection: Connection): BackendApi {
        val account = googlePrefs.takeIf { it.getString("origin", "") == connection.origin }?.getString("account", null)
        val session = YouTubeSession(getApplication(), account)
        googleSession?.close()
        googleSession = session
        googleSignedIn = account != null
        accountGeneration++
        return createApi(connection, session)
    }

    internal fun acceptGoogle(session: YouTubeSession, name: String, token: String, write: Boolean) {
        require(session === googleSession && configured)
        if (session.accountName != name) accountGeneration++
        session.accept(name, token, write)
        googlePrefs.edit().putString("origin", origin).putString("account", name).apply()
        googleSignedIn = true
    }

    internal fun signOutGoogle() {
        playlistTarget = null
        googlePrefs.edit().clear().apply()
        googleSession?.clear()
        accountGeneration++
        googleSignedIn = false
    }

    internal fun notice(text: String) { message = text }

    private val credentials = CredentialStore(application)
    private var library: OfflineLibrary? = null
    private var api by mutableStateOf<BackendApi?>(null)
    internal val catalogApi: BackendApi? get() = api
    private val sessionJobs = mutableSetOf<Job>()
    private val transferJobs = mutableMapOf<String, Job>()
    private val downloadLock = Mutex()
    private val syncLock = Mutex()
    private val queueLock = Mutex()
    var reordering by mutableStateOf(false); private set
    private var polling: Job? = null
    private var monitoring: Job? = null
    private var visible = false
    private var playbackAttempt = UUID.randomUUID()
    var origin by mutableStateOf(""); private set
    var configured by mutableStateOf(false); private set
    var config by mutableStateOf<BackendConfig?>(null); private set
    var message by mutableStateOf<String?>(null); private set
    var connectionStatus by mutableStateOf("Not tested"); private set
    var busy by mutableStateOf(false); private set
    var queue by mutableStateOf(emptyList<QueueItem>()); private set
    internal var addingVideoIds by mutableStateOf(emptySet<String>()); private set
    private var watchGeneration = 0
    var offline by mutableStateOf(emptyList<SavedVideo>()); private set
    var transfers by mutableStateOf(emptyMap<String, Transfer>()); private set
    var watch by mutableStateOf<Watch?>(null); private set
    var overview by mutableStateOf<Overview?>(null); private set
    var player by mutableStateOf<ExoPlayer?>(null); private set
    var playerError by mutableStateOf<String?>(null); private set
    var playerLoading by mutableStateOf(false); private set
    var minimized by mutableStateOf(false); private set
    var fullscreen by mutableStateOf(false)
    var autoplayNext by mutableStateOf(true)
    var advancing by mutableStateOf(false); private set
    private var upcoming by mutableStateOf(emptyList<String>())
    val hasNext get() = upcoming.isNotEmpty()
    private var systemPlayback: SystemPlayback? = null
    private var playbackSpeed = 1f
    private var orderCaptured = false
    var pendingEvents by mutableStateOf(0); private set
    var syncStatus by mutableStateOf(""); private set

    init {
        try { library = OfflineLibrary(application); refreshOffline() }
        catch (_: Exception) { message = "The offline library could not be read. Offline changes are disabled to protect existing files." }
        try {
            credentials.read()?.let { connection -> origin = connection.origin; configured = true; api = backend(connection) }
        } catch (e: Exception) { message = e.message }
    }

    fun dismissMessage() { message = null }
    fun retrySync() { launchSession { syncEvents(it) } }
    private fun launchSession(block: suspend (BackendApi) -> Unit): Job? {
        val expected = api ?: return null
        val job = viewModelScope.launch {
            try { block(expected) }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { if (api === expected) message = safeMessage(e) }
        }
        sessionJobs.add(job)
        job.invokeOnCompletion { sessionJobs.remove(job) }
        return job
    }
    private fun safeMessage(e: Exception) = when (e) {
        is ApiFailure -> e.message ?: "Request failed."
        is IllegalArgumentException -> e.message ?: "Invalid input."
        else -> "This action could not finish. Check the connection or available storage and retry."
    }
    fun connect(server: String, token: String) {
        try {
            val cleanOrigin = UrlPolicy.origin(server)
            val cleanToken = token.trim()
            require(cleanToken.isNotEmpty() && cleanToken.length <= 8192 && cleanToken.none { it.isISOControl() || it.isWhitespace() }) { "Enter the existing backend bearer token without spaces." }
            val connection = Connection(cleanOrigin, cleanToken)
            credentials.save(connection)
            resetSession()
            api = backend(connection); origin = cleanOrigin; configured = true
            connectionStatus = "Saved securely. Test the connection."
            testConnection()
        } catch (e: Exception) { message = safeMessage(e) }
    }
    fun forget() {
        signOutGoogle(); googleSession?.close(); googleSession = null
        credentials.clear(); resetSession(); api = null; origin = ""; configured = false; connectionStatus = "Not connected"
    }
    private fun resetSession() {
        playlistTarget = null
        polling?.cancel(); polling = null
        sessionJobs.toList().forEach { it.cancel() }; sessionJobs.clear()
        cancelTransfers(); transferJobs.clear(); transfers = emptyMap(); closeWatch()
        config = null; queue = emptyList(); addingVideoIds = emptySet()
        reordering = false; busy = false; syncStatus = ""
    }
    fun testConnection() {
        if (busy || api == null) return
        busy = true
        launchSession { expected ->
            try {
                connectionStatus = "Testing health, readiness and authentication…"
                val result = expected.test { if (api === expected) connectionStatus = it }
                if (api === expected) {
                    config = result; connectionStatus = "Connected • backend ready • token accepted"
                    refreshQueue(expected); startPolling(); syncEvents(expected)
                }
            } catch (e: Exception) {
                if (api === expected) connectionStatus = if (e is CancellationException) "Test cancelled" else safeMessage(e)
                throw e
            } finally { if (api === expected) busy = false }
        }
    }
    fun foreground() {
        visible = true
        refreshOffline()
        if (configured && config == null) testConnection() else startPolling()
        if (watch?.item?.ready == true && player == null && !playerLoading && playerError == null) preparePlayer()
    }
    fun background() {
        visible = false
        polling?.cancel(); polling = null
        if (!PlaybackService.canContinue) {
            playbackAttempt = UUID.randomUUID(); playerLoading = false
            player?.pause()
        }
    }
    private fun startPolling() {
        if (!visible || polling?.isActive == true || api == null) return
        polling = launchSession { expected ->
            while (true) {
                try { refreshQueue(expected); syncEvents(expected) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { if (api === expected) connectionStatus = "Backend unavailable • offline copies remain playable" }
                refreshOffline()
                delay(4_000)
            }
        }
    }
    fun refresh() { launchSession { refreshQueue(it) } }
    private suspend fun refreshQueue(expected: BackendApi) {
        val observedWatch = watchGeneration
        val items = queueLock.withLock {
            val updated = expected.queue()
            if (api !== expected) return
            queue = updated
            updated
        }
        withContext(Dispatchers.IO) { items.forEach { library?.reconcile(expected.connection.origin, it) } }
        if (api !== expected) return
        if (config != null && connectionStatus.startsWith("Backend unavailable")) connectionStatus = "Connected"
        val current = watch
        if (current != null && observedWatch == watchGeneration && current.origin == expected.connection.origin && current.saved == null) {
            val latest = queue.find { it.id == current.item.id }
            if (latest == null) { closeWatch(); message = "This queue item was removed or expired." }
            else {
                watch = current.copy(item = latest)
                if (latest.ready && player == null && !playerLoading && playerError == null) preparePlayer()
            }
        }
        val metadataWatch = watch
        val generation = watchGeneration
        if (metadataWatch != null && metadataWatch.origin == expected.connection.origin && overview?.status in listOf("queued", "generating")) {
            val updated = expected.overview(metadataWatch.item.id)
            if (watchGeneration == generation && api === expected) {
                overview = updated
                updated.summary?.let { library?.cacheOverview(expected.connection.origin, metadataWatch.item.id, it) }
            }
        }
        refreshOffline()
    }
    fun addSource(url: String, openWhenAdded: Boolean = false): Job? {
        if (!configured) { message = "Connect to your Mac before adding a video."; return null }
        val generation = watchGeneration
        return launchSession { expected ->
            require(config?.supports("downloads") == true) { "Backend downloads are disabled." }
            require(url.trim().length <= 2048) { "Media URLs are limited to 2048 characters." }
            val source = UrlPolicy.https(url.trim())
            val youtube = source.host.lowercase() in setOf("youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "www.youtu.be")
            require(if (youtube) config?.supports("youtube_downloads") == true else config?.supports("direct_downloads") == true && source.host.lowercase() in config!!.hosts) { "This source is not enabled by backend policy. Check Connection for allowed hosts." }
            require(youtube || source.rawQuery == null) { "Use a stable public media URL without query credentials or signed tokens." }
            val item = queueLock.withLock {
                val added = expected.add(source.toString())
                if (api === expected && queue.none { it.id == added.id }) queue = listOf(added) + queue
                added
            }
            if (api === expected) {
                if (openWhenAdded) {
                    refreshQueue(expected)
                    if (api === expected && watchGeneration == generation) openWatch(item)
                } else android.widget.Toast.makeText(getApplication<Application>(), "Added to queue", android.widget.Toast.LENGTH_SHORT).show()
            }
        }
    }
    internal fun addVideoToQueue(video: Video) {
        if (!validVideoId(video.id) || video.id in addingVideoIds || queue.any { it.videoId == video.id }) return
        val expected = api
        val job = addSource("https://www.youtube.com/watch?v=${UrlPolicy.segment(video.id)}") ?: return
        addingVideoIds += video.id
        job.invokeOnCompletion { if (api === expected) addingVideoIds -= video.id }
    }
    fun openVideo(video: Video) {
        offline.find { it.origin == origin && it.item.videoId == video.id && !it.expired && library?.file(it)?.isFile == true }
            ?.let { openWatch(it.item, it); return }
        queue.find { it.videoId == video.id }?.let { openWatch(it); return }
        if (config?.supports("youtube_downloads") != true) { message = "Native acquisition of this catalog video is disabled by the backend. Ready library videos remain playable."; return }
        addSource("https://www.youtube.com/watch?v=${UrlPolicy.segment(video.id)}", openWhenAdded = true)
    }
    fun retry(item: QueueItem) { launchSession { it.retry(item.id); refreshQueue(it) } }
    fun moveToBottom(item: QueueItem) = move(item, queue.lastIndex - queue.indexOfFirst { it.id == item.id })

    fun move(item: QueueItem, offset: Int) {
        if (reordering || offset == 0 || api == null) return
        val ids = queue.map { it.id }.toMutableList()
        val from = ids.indexOf(item.id)
        if (from < 0 || from + offset !in ids.indices) return
        ids.add(from + offset, ids.removeAt(from))
        reordering = true
        launchSession { expected ->
            try {
                queueLock.withLock {
                    val updated = expected.reorder(ids)
                    if (api === expected) queue = updated
                }
            } finally { if (api === expected) reordering = false }
        }
    }
    fun delete(item: QueueItem) {
        launchSession { expected ->
            expected.delete(item.id)
            if (api === expected) {
                val active = watch
                if (active?.origin == expected.connection.origin && active.item.id == item.id && active.saved == null) closeWatch()
                refreshQueue(expected)
            }
        }
    }
    fun openWatch(item: QueueItem, saved: SavedVideo? = null) = startWatch(item, saved, false)

    private fun startWatch(item: QueueItem, saved: SavedVideo?, continuing: Boolean) {
        clearWatch(continuing)
        if (saved != null && (saved.expired || library?.file(saved)?.isFile != true)) {
            PlaybackService.clear(getApplication())
            refreshOffline(); message = "This offline copy expired or is missing."
            return
        }
        watch = Watch(saved?.origin ?: origin, item, saved)
        overview = item.overview?.let { Overview("ready", it, null) }
        if (item.ready) preparePlayer(continuing)
        if (saved == null) loadOverview(config?.supports("overviews") == true && item.overview == null)
    }
    fun minimizeWatch() {
        if (player == null && !playerLoading) closeWatch()
        else { minimized = true; fullscreen = false }
    }

    fun expandWatch() { minimized = false }

    fun playNext(automatic: Boolean = false) {
        val current = watch ?: return
        if (advancing || upcoming.isEmpty() || (automatic && !autoplayNext)) return
        val generation = watchGeneration
        advancing = true
        viewModelScope.launch {
            try {
                while (upcoming.isNotEmpty() && watchGeneration == generation) {
                    val id = upcoming.first()
                    val saved = library?.find(current.origin, id)
                    val expected = api?.takeIf { it.connection.origin == current.origin }
                    val item = saved?.item ?: if (expected == null) null else try {
                        expected.item(id)
                    } catch (e: ApiFailure) {
                        if (e.status != 404) throw e
                        null
                    }
                    if (watchGeneration != generation || (automatic && (!autoplayNext || (!visible && !PlaybackService.canContinue)))) return@launch
                    upcoming = upcoming.drop(1)
                    if (item == null || !item.ready || item.deadline?.let { it <= System.currentTimeMillis() } == true) continue
                    val remaining = upcoming
                    val wasFullscreen = fullscreen
                    val wasMinimized = minimized
                    val speed = player?.playbackParameters?.speed ?: playbackSpeed
                    startWatch(item, saved, true)
                    if (watch != null) {
                        upcoming = remaining
                        orderCaptured = true
                        fullscreen = wasFullscreen
                        minimized = wasMinimized
                        playbackSpeed = speed
                        player?.setPlaybackSpeed(speed)
                    }
                    return@launch
                }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) { if (watchGeneration == generation) message = safeMessage(e) }
            finally { if (watchGeneration == generation) advancing = false }
        }
    }

    fun closeWatch() = clearWatch(false)

    private fun clearWatch(continuing: Boolean) {
        fullscreen = false; minimized = false; advancing = false
        upcoming = emptyList(); orderCaptured = false; playbackSpeed = 1f
        watchGeneration++
        playbackAttempt = UUID.randomUUID(); monitoring?.cancel(); monitoring = null
        releasePlayer(continuing); watch = null; playerLoading = false; playerError = null
        overview = null
    }
    fun loadOverview(generate: Boolean) {
        val current = watch ?: return
        val generation = watchGeneration
        if (api?.connection?.origin != current.origin) return
        launchSession { expected ->
            if (generate) require(config?.supports("overviews") == true) { "Overview generation is disabled on this backend." }
            val result = expected.overview(current.item.id, generate)
            if (watchGeneration == generation && watch?.origin == current.origin && api === expected) {
                overview = result
                result.summary?.let { library?.cacheOverview(current.origin, current.item.id, it) }
            }
        }
    }
    fun saveOffline(item: QueueItem) {
        val expected = api ?: return
        val store = library ?: run { message = "Offline storage is unavailable."; return }
        val key = "${expected.connection.origin}|${item.id}"
        if (transferJobs[key]?.isActive == true || store.find(expected.connection.origin, item.id) != null) return
        val attempt = UUID.randomUUID().toString()
        val accountRevision = expected.accountRevision()
        transfers = transfers + (key to Transfer(attempt, item.title))
        val job = launchSession {
            try {
                downloadLock.withLock {
                    transfers = transfers + (key to Transfer(attempt, item.title, state = "Saving"))
                    val withOverview = item.copy(overview = if (watch?.item?.id == item.id) overview?.summary ?: item.overview else item.overview)
                    store.save(expected, withOverview, accountRevision) { count, total ->
                        viewModelScope.launch {
                            if (api === expected && transfers[key]?.attempt == attempt && transfers[key]?.state != "Cancelling")
                                transfers = transfers + (key to Transfer(attempt, item.title, count, total, "Saving"))
                        }
                    }
                    if (api === expected) { transfers = transfers - key; refreshOffline() }
                }
            } catch (e: CancellationException) {
                if (transfers[key]?.attempt == attempt) transfers = transfers - key
                refreshOffline(); throw e
            } catch (e: Exception) {
                if (api === expected && transfers[key]?.attempt == attempt) transfers = transfers + (key to Transfer(attempt, item.title, state = "Failed", error = safeMessage(e)))
            }
        }
        if (job != null) {
            transferJobs[key] = job
            job.invokeOnCompletion { if (transferJobs[key] === job) transferJobs.remove(key) }
        }
    }
    fun cancelSave(key: String) {
        transfers[key]?.let { transfers = transfers + (key to it.copy(state = "Cancelling")) }
        transferJobs[key]?.cancel()
    }
    fun dismissTransfer(key: String) { if (transfers[key]?.state == "Failed") transfers = transfers - key }
    private fun cancelTransfers() { transferJobs.keys.toList().forEach(::cancelSave) }
    internal suspend fun poster(saved: SavedVideo) = library?.poster(saved)

    fun removeOffline(saved: SavedVideo) {
        try {
            library?.remove(saved)
            if (watch?.saved?.key == saved.key) closeWatch()
            refreshOffline()
        } catch (_: Exception) { message = "Could not remove the offline copy." }
    }
    private fun refreshOffline() {
        try { offline = library?.all().orEmpty(); pendingEvents = library?.eventCount() ?: 0 }
        catch (_: Exception) { message = "Offline storage could not be refreshed." }
    }

    fun preparePlayer() = preparePlayer(false)

    private fun preparePlayer(continuing: Boolean) {
        val current = watch ?: return
        if (!current.item.ready) return
        if (library == null) { playerError = "Playback activity storage is unavailable. Existing private files have been preserved; repair app storage before playing."; return }
        val attempt = UUID.randomUUID(); playbackAttempt = attempt
        playerLoading = true; playerError = null
        val previousPosition = player?.currentPosition?.coerceAtLeast(0) ?: 0
        player?.let { playbackSpeed = it.playbackParameters.speed }
        releasePlayer(continuing); monitoring?.cancel()
        viewModelScope.launch {
            try {
                require(library?.deadline(current.origin, current.item)?.let { it > System.currentTimeMillis() } != false) { "This video reached its automatic removal time." }
                val local = current.saved ?: library?.find(current.origin, current.item.id)
                val uri = if (local != null) {
                    require(!local.expired && library?.file(local)?.isFile == true) { "Offline copy expired or is missing." }
                    UriCompat.file(library!!.file(local))
                } else {
                    val expected = api ?: throw IllegalStateException()
                    require(expected.connection.origin == current.origin)
                    expected.stream(current.item.id)
                }
                if ((!visible && !(continuing && PlaybackService.canContinue)) || watch?.origin != current.origin || watch?.item?.id != current.item.id || playbackAttempt != attempt) return@launch
                if (local != null) {
                    watch = current.copy(item = local.item, saved = local)
                    overview = local.item.overview?.let { Overview("ready", it, null) }
                }
                if (!orderCaptured) {
                    val remote = if (origin == current.origin) queue.filter { it.ready }.map { it.id } else emptyList()
                    val privateCopies = offline.filter { it.origin == current.origin && !it.expired }.map { it.item.id }
                    upcoming = PlaybackOrder.after(current.item.id, remote + privateCopies)
                    orderCaptured = true
                }
                val factory = DefaultDataSource.Factory(getApplication(), SignedMediaSource.Factory())
                val created = ExoPlayer.Builder(getApplication<Application>())
                    .setAudioAttributes(androidx.media3.common.AudioAttributes.DEFAULT, true)
                    .setHandleAudioBecomingNoisy(true)
                    .setWakeMode(androidx.media3.common.C.WAKE_MODE_LOCAL)
                    .setSeekBackIncrementMs(10_000).setSeekForwardIncrementMs(10_000)
                    .setMediaSourceFactory(DefaultMediaSourceFactory(factory)).build()
                val tracker = PlaybackTracker()
                created.addListener(object : Player.Listener {
                    override fun onPlayerError(error: PlaybackException) { if (player === created) playerError = "Playback stopped. Retry for a fresh media link, or use a completed offline copy." }
                    override fun onPositionDiscontinuity(oldPosition: Player.PositionInfo, newPosition: Player.PositionInfo, reason: Int) { tracker.jumped() }
                    override fun onIsPlayingChanged(isPlaying: Boolean) {
                        if (player === created && isPlaying && tracker.sample(created.currentPosition, SystemClock.elapsedRealtime(), true, created.playbackParameters.speed)) report(current, "started")
                    }
                    override fun onPlaybackStateChanged(state: Int) {
                        if (player === created && state == Player.STATE_ENDED) {
                            val now = SystemClock.elapsedRealtime()
                            // Include the final rendered interval, including clips shorter than a polling tick.
                            if (tracker.sample(created.currentPosition, now, true, created.playbackParameters.speed)) report(current, "started")
                            if (tracker.ended(created.currentPosition, created.duration, now, created.playbackParameters.speed)) {
                                val recorded = report(current, "finished")
                                if (recorded && (visible || PlaybackService.canContinue) && autoplayNext) viewModelScope.launch {
                                    if (player === created) playNext(automatic = true)
                                }
                            }
                        }
                    }
                })
                player = created
                systemPlayback = SystemPlayback(getApplication(), created, current.item.title, hasNext) { playNext() }
                created.setMediaItem(MediaItem.fromUri(uri), previousPosition)
                created.setPlaybackSpeed(playbackSpeed)
                created.prepare(); created.playWhenReady = true
                monitoring = viewModelScope.launch {
                    while (player === created) {
                        val latest = watch?.item ?: current.item
                        val deadline = Retention.earliest(library?.deadline(current.origin, latest), latest.deadline)
                        if (deadline?.let { it <= System.currentTimeMillis() } == true || (local != null && library?.find(current.origin, current.item.id) == null)) {
                            releasePlayer()
                            fullscreen = false; minimized = false
                            playerError = "This video reached its automatic removal time."
                            refreshOffline(); break
                        }
                        if (tracker.sample(created.currentPosition, SystemClock.elapsedRealtime(), created.isPlaying, created.playbackParameters.speed)) report(current, "started")
                        delay(250)
                    }
                }
            } catch (e: Exception) {
                if (playbackAttempt == attempt) {
                    releasePlayer()
                    playerError = safeMessage(e)
                }
            }
            finally { if (playbackAttempt == attempt) playerLoading = false }
        }
    }
    private fun report(current: Watch, event: String): Boolean {
        try {
            val store = library ?: throw IllegalStateException()
            store.record(current.origin, current.item, event); refreshOffline()
            if (watch?.origin == current.origin && watch?.item?.id == current.item.id) {
                val latest = store.find(current.origin, current.item.id)?.item
                watch = watch?.let { it.copy(item = latest ?: it.item.copy(deleteAfter = store.deadline(current.origin, it.item))) }
            }
        }
        catch (_: Exception) {
            releasePlayer()
            fullscreen = false; minimized = false
            playerError = "Playback activity could not be saved. Free up device storage, then retry playback."
            return false
        }
        val expected = api?.takeIf { it.connection.origin == current.origin } ?: return true
        launchSession { syncEvents(expected) }
        return true
    }
    private suspend fun syncEvents(expected: BackendApi) = syncLock.withLock {
        val store = library ?: return@withLock
        val blockedIds = mutableSetOf<String>()
        for (event in store.events(expected.connection.origin)) {
            if (event.id in blockedIds) continue
            if (api !== expected) return@withLock
            try {
                val updated = expected.playback(event.id, event.event, event.at)
                store.reconcile(event.origin, updated); store.acknowledged(event)
            } catch (e: ApiFailure) {
                when (e.status) {
                    404 -> store.acknowledged(event)
                    409, 422 -> {
                        blockedIds += event.id
                        syncStatus = if (e.status == 422) "Check the device clock; the backend rejected the observation time." else e.message.orEmpty()
                    }
                    else -> { syncStatus = e.message.orEmpty(); throw e }
                }
            } finally { refreshOffline() }
        }
        if (blockedIds.isEmpty()) syncStatus = ""
    }
    private fun releasePlayer(continuing: Boolean = false) {
        systemPlayback?.release()
        if (!continuing) PlaybackService.clear(getApplication())
        systemPlayback = null
        player?.release()
        player = null
    }

    override fun onCleared() { releasePlayer() }
}

private object UriCompat { fun file(file: java.io.File): String = android.net.Uri.fromFile(file).toString() }
