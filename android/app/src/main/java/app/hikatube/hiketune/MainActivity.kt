@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package app.hikatube.hiketune

import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.graphics.Rect
import android.os.Bundle
import android.util.Rational
import androidx.activity.viewModels
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter

class MainActivity : ComponentActivity() {
    private val playback: HikeTuneModel by viewModels()
    internal var inPicture by mutableStateOf(false)
        private set

    private var videoBounds: Rect? = null
    private var videoHost: Any? = null

    internal fun pictureSource(host: Any, bounds: Rect?) {
        if (bounds == null && videoHost !== host) return
        if (bounds == videoBounds && videoHost === host) return
        videoHost = if (bounds != null) host else null
        videoBounds = bounds
        refreshPicture()
    }

    private fun pictureParams(): PictureInPictureParams {
        val video = playback.player?.videoSize
        val aspect = if (video != null && video.width > 0 && video.height > 0)
            (video.width.toFloat() * video.pixelWidthHeightRatio / video.height).coerceIn(.42f, 2.38f)
        else 16f / 9
        return PictureInPictureParams.Builder().apply {
            setAspectRatio(Rational((aspect * 1000).toInt(), 1000))
            videoBounds?.let { setSourceRectHint(it) }
            if (Build.VERSION.SDK_INT >= 31)
                setAutoEnterEnabled(videoBounds != null && playback.player?.isPlaying == true)
        }.build()
    }

    internal fun refreshPicture() {
        if (!isFinishing && !inPicture && packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE))
            setPictureInPictureParams(pictureParams())
    }

    internal fun enterVideoPicture(): Boolean {
        if (playback.player == null || isFinishing || !packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) return false
        return try { enterPictureInPictureMode(pictureParams()) }
        catch (_: IllegalStateException) { false }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (Build.VERSION.SDK_INT < 31 && videoBounds != null && playback.player?.isPlaying == true) enterVideoPicture()
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        inPicture = isInPictureInPictureMode
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        inPicture = isInPictureInPictureMode
        setContent { YouTubeAuthorization(playback) { HiketuneApp(playback) } }
    }
}

private val tabIcons = listOf(R.drawable.nav_browse, R.drawable.nav_queue, R.drawable.nav_library, R.drawable.nav_connection)
private val tabs = listOf("Browse", "Queue", "Library", "Connection")

@Composable
fun HiketuneApp(model: HikeTuneModel = viewModel()) {
    var tab by rememberSaveable { mutableIntStateOf(if (model.configured) 0 else 3) }
    val tabState = key(model.origin, model.accountGeneration) { rememberSaveableStateHolder() }
    var deletion by remember(model.origin) { mutableStateOf<QueueItem?>(null) }
    var removal by remember { mutableStateOf<SavedVideo?>(null) }
    val detailOpen = model.watch != null && !model.minimized
    val inPicture = (androidx.compose.ui.platform.LocalContext.current.findActivity() as? MainActivity)?.inPicture == true
    val context = androidx.compose.ui.platform.LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, model) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> model.foreground()
                Lifecycle.Event.ON_STOP -> model.background()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) model.foreground()
        onDispose { lifecycle.removeObserver(observer) }
    }
    MaterialTheme(colorScheme = darkColorScheme(primary = Color(0xFFFF938B), onPrimary = Color(0xFF4A1112), primaryContainer = Color(0xFF792C2A), secondaryContainer = Color(0xFF492A2B), background = Color(0xFF101114), surface = Color(0xFF15161A))) {
        if (inPicture || model.fullscreen) {
            ExpandedPlayback(model, inPicture)
        } else Surface(Modifier.fillMaxSize()) {
            BoxWithConstraints(Modifier.fillMaxSize().safeDrawingPadding()) {
                val wide = maxWidth >= 700.dp
                Row(Modifier.fillMaxSize()) {
                    if (wide) NavigationRail {
                        tabs.forEachIndexed { index, name ->
                            NavigationRailItem(selected = tab == index && !detailOpen,
                                onClick = { model.minimizeWatch(); tab = index },
                                icon = { Icon(painterResource(tabIcons[index]), contentDescription = null) }, label = { Text(name) })
                        }
                    }
                    Column(Modifier.weight(1f)) {
                        Row(Modifier.fillMaxWidth().padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text("HikaTube", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
                            if (model.config?.supports("downloads") == true) {
                                TextButton(onClick = {
                                    val clipboard = context.getSystemService(android.content.ClipboardManager::class.java)
                                    val clip = runCatching { clipboard.primaryClip }.getOrNull()
                                    val entry = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)
                                    val link = (entry?.text?.toString() ?: entry?.uri?.toString()).orEmpty().trim()
                                    if (link.isBlank()) model.notice("Copy a video URL, then tap Paste to queue.")
                                    else model.addSource(link)
                                }) { Text("Paste to queue") }
                            }
                            if (detailOpen) TextButton(onClick = model::minimizeWatch) { Text("Back") }
                        }
                        if (model.pendingEvents > 0) Text(
                            "${model.pendingEvents} playback events waiting to sync. Keep HikaTube open with the original backend connected. ${model.syncStatus}",
                            Modifier.padding(horizontal = 16.dp), color = MaterialTheme.colorScheme.primary)
                        model.message?.let { message ->
                            Card(Modifier.fillMaxWidth().padding(12.dp)) {
                                Text(message, Modifier.padding(12.dp))
                                TextButton(onClick = model::dismissMessage) { Text("Dismiss") }
                            }
                        }
                        Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.TopCenter) {
                            Box(Modifier.widthIn(max = 1100.dp).fillMaxSize()) {
                                if (detailOpen) WatchScreen(model, { deletion = it }, { removal = it })
                                else tabState.SaveableStateProvider(tab) { when (tab) {
                                    0 -> BrowseScreen(model)
                                    1 -> QueueScreen(model) { deletion = it }
                                    2 -> LibraryScreen(model) { removal = it }
                                    else -> ConnectionScreen(model)
                                } }
                            }
                        }
                        if (model.minimized && model.watch != null) CompactPlayback(model)
                        if (!wide) NavigationBar {
                            tabs.forEachIndexed { index, name ->
                                NavigationBarItem(selected = tab == index && !detailOpen,
                                    onClick = { model.minimizeWatch(); tab = index },
                                    icon = { Icon(painterResource(tabIcons[index]), contentDescription = null) }, label = { Text(name) })
                            }
                        }
                    }
                }
            }
            model.playlistTarget?.let { videoId -> PlaylistPicker(model, videoId) { model.playlistTarget = null } }
            deletion?.let { item ->
                AlertDialog(onDismissRequest = { deletion = null }, title = { Text("Delete from backend?") },
                    text = { Text("Remove ${item.title}, its prepared media, transcript and overview from the backend. Separate offline copies keep their existing deadline.") },
                    confirmButton = { TextButton(onClick = { model.delete(item); deletion = null }) { Text("Delete") } },
                    dismissButton = { TextButton(onClick = { deletion = null }) { Text("Cancel") } })
            }
            removal?.let { saved ->
                AlertDialog(onDismissRequest = { removal = null }, title = { Text("Remove offline copy?") },
                    text = { Text("Remove ${saved.item.title} from this device's private library.") },
                    confirmButton = { TextButton(onClick = { model.removeOffline(saved); removal = null }) { Text("Remove") } },
                    dismissButton = { TextButton(onClick = { removal = null }) { Text("Cancel") } })
            }
        }
    }
    BackHandler(enabled = !inPicture && (model.fullscreen || detailOpen)) {
        if (model.fullscreen) model.fullscreen = false else model.minimizeWatch()
    }
}

@Composable
private fun ConnectionScreen(model: HikeTuneModel) {
    var server by rememberSaveable(model.origin) { mutableStateOf(model.origin) }
    // Credentials stay in memory only while editing; never in saved instance state.
    var token by remember { mutableStateOf("") }
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
        item { Text("Backend connection", style = MaterialTheme.typography.titleLarge) }
        item { Text("Enter the HTTPS address and API token for your HikaTube server.") }
        item { OutlinedTextField(server, { server = it }, label = { Text("Backend HTTPS URL") },
            placeholder = { Text("https://video.example.org") }, singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false), modifier = Modifier.fillMaxWidth()) }
        item { OutlinedTextField(token, { token = it }, label = { Text("API token") }, singleLine = true,
            visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false), modifier = Modifier.fillMaxWidth()) }
        item { Button(onClick = { model.connect(server, token); token = "" }, enabled = server.isNotBlank() && token.isNotBlank() && !model.busy) { Text("Save and test") } }
        item { Text(model.connectionStatus) }
        if (model.config != null) item { YouTubeAccountSettings(model) }
        if (model.pendingEvents > 0 && model.configured) item { OutlinedButton(onClick = model::retrySync) { Text("Retry playback activity sync") } }
        if (model.configured) item { Actions {
            OutlinedButton(onClick = model::testConnection, enabled = !model.busy) { Text("Test again") }
            TextButton(onClick = { token = ""; model.forget() }) { Text("Forget connection") }
        } }
        item { Text("Your API token is stored encrypted on this device.") }
        model.config?.let { config ->
            item { Text("Enabled backend capabilities: ${config.capabilities.sorted().joinToString()}") }
            item { Text("Permitted direct media hosts: ${config.hosts.joinToString().ifBlank { "none" }}") }
            items(config.notices) { Text(it) }
        }

    }
}

@Composable
private fun QueueScreen(model: HikeTuneModel, delete: (QueueItem) -> Unit) {
    var source by remember { mutableStateOf("") }
    var adding by rememberSaveable { mutableStateOf(false) }
    var filter by rememberSaveable { mutableStateOf("All") }
    val items = model.queue.filter {
        when (filter) {
            "Ready" -> it.ready
            "Preparing" -> it.status == "queued" || it.status == "downloading"
            "Failed" -> it.status == "failed"
            "Watched" -> it.firstStarted != null || it.finished != null
            else -> true
        }
    }
    if (adding) AlertDialog(onDismissRequest = { adding = false }, title = { Text("Add to queue") },
        text = { OutlinedTextField(source, { source = it.take(2048) }, label = { Text("Video URL") }, singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false), modifier = Modifier.fillMaxWidth()) },
        confirmButton = { Button(onClick = { model.addSource(source); adding = false }, enabled = source.isNotBlank()) { Text("Add to queue") } },
        dismissButton = { TextButton(onClick = { adding = false }) { Text("Cancel") } })
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
        item { Text("Queue", style = MaterialTheme.typography.titleLarge) }
        item { Actions {
            Button(onClick = { adding = true }, enabled = model.config?.supports("downloads") == true) { Text("Add video") }
            OutlinedButton(onClick = model::refresh, enabled = model.configured) { Text("Refresh queue") }
        } }
        item { Actions {
            listOf("All", "Ready", "Preparing", "Failed", "Watched").forEach { label ->
                FilterChip(selected = filter == label, onClick = { filter = label }, label = { Text(label) })
            }
        } }
        if (items.isEmpty()) item { Text(when {
            !model.configured -> "Connect to your Mac to open its queue."
            filter == "All" -> "Your queue is empty."
            else -> "No videos match this filter."
        }) }
        items(items, key = { it.id }) { item -> VideoCard(item) {
            var expanded by rememberSaveable(item.id) { mutableStateOf(false) }
            Actions {
                Button(onClick = { model.openWatch(item) }) { Text(if (item.ready) "Play" else "Details") }
                if (item.status == "failed") OutlinedButton(onClick = { model.retry(item) }) { Text("Retry download") }
                if (item.ready) SaveButton(model, item)
                OutlinedButton(onClick = { expanded = !expanded }) { Text(if (expanded) "Fewer actions" else "More actions") }
            }
            if (expanded) Actions {
                if (filter == "All" && model.queue.size > 1) {
                    val last = item.id == model.queue.last().id
                    OutlinedButton(onClick = { model.move(item, -1) }, enabled = !model.reordering && item.id != model.queue.first().id) { Text("Move up") }
                    OutlinedButton(onClick = { model.move(item, 1) }, enabled = !model.reordering && !last) { Text("Move down") }
                    OutlinedButton(onClick = { model.moveToBottom(item) }, enabled = !model.reordering && !last) { Text("Move to bottom") }
                }
                item.videoId?.let { SaveToPlaylist(model, it) }
                TextButton(onClick = { delete(item) }) { Text("Delete from Mac") }
            }
        } }
    }
}

@Composable
internal fun OfflineScreen(model: HikeTuneModel, remove: (SavedVideo) -> Unit) {
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
        item { Text("Offline library", style = MaterialTheme.typography.titleLarge) }
        if (model.offline.isNotEmpty()) item { Text("${model.offline.size} saved · ${size(model.offline.sumOf { it.bytes })} on this device") }
        items(model.transfers.toList(), key = { it.first }) { (key, transfer) -> Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(transfer.title, style = MaterialTheme.typography.titleMedium)
                Text("${transfer.state} • ${size(transfer.bytes)}${transfer.total?.let { " / ${size(it)}" }.orEmpty()}")
                if (transfer.state == "Saving") {
                    val total = transfer.total
                    if (total != null) LinearProgressIndicator(progress = { (transfer.bytes.toFloat() / total).coerceIn(0f, 1f) }, modifier = Modifier.fillMaxWidth())
                    else LinearProgressIndicator(Modifier.fillMaxWidth())
                }
                transfer.error?.let { Text(it) }
                if (transfer.state == "Failed") {
                    model.queue.find { "${model.origin}|${it.id}" == key }?.let { item -> OutlinedButton(onClick = { model.saveOffline(item) }) { Text("Retry save") } }
                    TextButton(onClick = { model.dismissTransfer(key) }) { Text("Dismiss transfer") }
                } else TextButton(onClick = { model.cancelSave(key) }) { Text("Cancel save") }
            }
        } }
        if (model.offline.isEmpty()) item { Text("No completed offline copies.") }
        items(model.offline, key = { it.key }) { saved -> VideoCard(saved.item, artwork = {
            val poster by produceState<android.graphics.Bitmap?>(null, saved.fileId) { value = model.poster(saved) }
            poster?.let { Image(it.asImageBitmap(), null, Modifier.size(112.dp, 64.dp), contentScale = ContentScale.Crop) }
        }) {
            Text("${size(saved.bytes)} • ${saved.origin}")
            Actions {
                Button(onClick = { model.openWatch(saved.item, saved) }) { Text("Play offline") }
                TextButton(onClick = { remove(saved) }) { Text("Remove from device") }
            }
        } }
        item { Text("Played downloads expire 48 hours after you start watching or one hour after you finish, whichever comes first.") }
    }
}

@Composable
private fun VideoCard(item: QueueItem, artwork: @Composable () -> Unit = {
    CatalogImage(item.thumbnail, Modifier.size(112.dp, 64.dp))
}, content: @Composable ColumnScope.() -> Unit) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                artwork()
                Column(Modifier.weight(1f)) {
                    Text(item.title, style = MaterialTheme.typography.titleMedium)
                    item.channel?.let { Text(it) }
                    item.durationSeconds?.let { Text(android.text.format.DateUtils.formatElapsedTime(it)) }
                }
            }
            Text(when (item.status) {
                "ready" -> "Ready to play"
                "queued" -> "Queued"
                "downloading" -> "Preparing · ${(item.progress * 100).toInt()}%"
                "failed" -> "Download failed"
                else -> item.status
            })
            if (item.status in listOf("queued", "downloading")) LinearProgressIndicator(progress = { item.progress.toFloat() }, modifier = Modifier.fillMaxWidth())
            if (item.status == "downloading" && item.downloadedBytes != null)
                Text(size(item.downloadedBytes) + (item.totalBytes?.let { " / ${size(it)}" } ?: " downloaded"))
            item.error?.let { Text(it) }
            if (item.deadline != null) Text(deadlineText(item.deadline))
            content()
        }
    }
}

@Composable
private fun SaveButton(model: HikeTuneModel, item: QueueItem) {
    val key = "${model.origin}|${item.id}"
    val saved = model.offline.any { it.key == key }
    val active = model.transfers[key]?.state?.let { it != "Failed" } == true
    OutlinedButton(onClick = { model.saveOffline(item) }, enabled = !saved && !active) { Text(if (saved) "Saved offline" else if (active) "Save ${model.transfers[key]?.state}" else "Save offline") }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun Actions(content: @Composable () -> Unit) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) { content() }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
@Composable
private fun WatchScreen(model: HikeTuneModel, delete: (QueueItem) -> Unit, remove: (SavedVideo) -> Unit) {
    val watch = model.watch ?: return
    var spoilers by rememberSaveable(watch.origin, watch.item.id) { mutableStateOf(false) }
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
        item { Text(watch.item.title, style = MaterialTheme.typography.titleLarge) }
        item { Text(if (watch.saved != null) "Playing private offline copy" else "Backend • ${watch.item.status}") }
        item { Text(deadlineText(watch.item.deadline)) }
        if (model.playerLoading) item { LinearProgressIndicator(Modifier.fillMaxWidth()) }
        model.player?.let { player ->
            item { PlaybackPanel(model, player) }
        }
        model.playerError?.let { error -> item { Text(error) } }
        item { Actions {
            if (watch.item.ready) OutlinedButton(onClick = model::preparePlayer) { Text("Retry playback") }
            if (watch.saved == null && watch.item.ready) SaveButton(model, watch.item)
            if (watch.saved != null) TextButton(onClick = { remove(watch.saved) }) { Text("Remove from device") }
            else TextButton(onClick = { delete(watch.item) }) { Text("Delete from backend") }
        } }
        item { TextButton(onClick = { spoilers = !spoilers }) { Text(if (spoilers) "Hide spoiler overview" else "Reveal spoiler overview") } }
        if (spoilers) {
            item { Text("AI output includes spoilers and may contain errors.") }
            item { Text(model.overview?.let { it.summary ?: "${it.status}: ${it.error.orEmpty()}" } ?: "No saved overview available.") }
            if (model.configured && model.origin == watch.origin) item { Actions {
                OutlinedButton(onClick = { model.loadOverview(false) }) { Text("Refresh overview") }
                Button(onClick = { model.loadOverview(true) }, enabled = model.config?.supports("overviews") == true) { Text("Request / retry overview") }
            } }
        }
        if (model.configured && model.origin == watch.origin) {
            if (spoilers && model.config?.supports("manual_transcripts") == true)
                item { TranscriptEditor(model, watch.item.id) }
            watch.item.videoId?.takeIf { validVideoId(it) }?.let { id ->
                item { key(model.catalogApi, model.accountGeneration, id) { WatchCatalog(model, id, watch.saved?.metadata) } }
            }
        } else watch.saved?.metadata?.let { video ->
            item { VideoInfo(video, offline = true) }
        }
    }
}

private fun size(bytes: Long): String = "%.1f MiB".format(bytes / (1024.0 * 1024.0))
private fun deadlineText(at: Long?): String = at?.let {
    "Removes ${DateTimeFormatter.ofPattern("MMM d, HH:mm z").withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(it))}"
} ?: "Unplayed • no scheduled removal"
