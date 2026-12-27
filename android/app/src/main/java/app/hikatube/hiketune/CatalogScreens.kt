@file:OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
package app.hikatube.hiketune

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.text.NumberFormat
import kotlin.math.abs

internal class PageState<T>(val id: (T) -> String) {
    var items by mutableStateOf(emptyList<T>())
    var request by mutableIntStateOf(0)
    var more = false
    var next by mutableStateOf<String?>(null)
    var error by mutableStateOf<String?>(null)
    var notice by mutableStateOf<String?>(null)
    var empty by mutableStateOf<String?>(null)
    var expired by mutableStateOf(false)
    var loading by mutableStateOf(true)
    val seen = mutableSetOf<String>()
    fun fetch(append: Boolean) {
        more = append
        loading = true
        error = null
        request++
    }
}

@Composable
internal fun <T> paged(id: (T) -> String, load: suspend (String?) -> CatalogPage<T>): PageState<T> {
    val state = remember { PageState(id) }
    val loader by rememberUpdatedState(load)
    LaunchedEffect(state.request) {
        val token = if (state.more) state.next else null
        try {
            val page = loader(token)
            if (token == null) state.seen.clear() else state.seen.add(token)
            state.items = ((if (token == null) emptyList() else state.items) + page.items).distinctBy(state.id)
            state.next = page.next?.takeIf { it.isNotBlank() && it !in state.seen }
            state.notice = page.note
            state.empty = page.empty
            state.expired = false
        } catch (e: CancellationException) { throw e }
        catch (e: Exception) {
            state.expired = e is ApiFailure && e.status == 410
            state.error = if (state.expired) "This page has expired. Refresh to continue." else catalogError(e)
        } finally { state.loading = false }
    }
    return state
}

private fun catalogError(error: Exception) = when (error) {
    is ApiFailure, is IllegalArgumentException -> error.message ?: "The request failed."
    else -> "Could not load this content. Check the connection and try again."
}

@Composable
internal fun PageFooter(page: PageState<*>, empty: String = "No videos available.") {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        when {
            page.loading -> LinearProgressIndicator(Modifier.fillMaxWidth())
            page.error != null -> {
                Text(page.error.orEmpty())
                OutlinedButton(onClick = { page.fetch(!page.expired && page.more) }) { Text(if (page.expired) "Refresh" else "Retry") }
            }
            else -> {
                if (page.items.isEmpty() && page.next == null) Text(page.empty ?: empty)
                if (page.next != null) OutlinedButton(onClick = { page.fetch(true) }) { Text("Show more") }
            }
        }
    }
}

@Composable
internal fun BrowseScreen(model: HikeTuneModel) {
    val context = LocalContext.current
    val prefs = remember { context.getSharedPreferences("browse", Context.MODE_PRIVATE) }
    val api = model.catalogApi
    val authorize = LocalYouTubeAuthorization.current
    val keyboard = LocalSoftwareKeyboardController.current
    var source by rememberSaveable { mutableStateOf(FeedSource.FOR_YOU) }
    var query by rememberSaveable { mutableStateOf("") }
    var term by rememberSaveable { mutableStateOf("") }
    var official by remember { mutableStateOf(prefs.getBoolean("official", false)) }
    var mode by remember { mutableStateOf(PreviewMode.entries.find { it.name == prefs.getString("previews", null) } ?: PreviewMode.WIFI) }
    var options by remember { mutableStateOf(false) }
    val network = networkAllowsPreview(mode) && LocalWindowInfo.current.isWindowFocused
    LaunchedEffect(query) { delay(420); term = query.trim() }
    if (api == null) {
        Text("Open Connection to connect your HikaTube backend.", Modifier.padding(16.dp))
        return
    }
    val signedIn = model.googleSignedIn
    val needsSignIn = term.isEmpty() && source == FeedSource.SUBSCRIPTIONS && !signedIn
    val tryTV = model.config?.supports("experimental_home_feed") == true && !official
    val session = remember(api, model.accountGeneration, source, term, tryTV) { FeedRequest(api, source, term, tryTV) }
    Column(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedTextField(query, { query = it.take(200) }, singleLine = true, label = { Text("Search YouTube") },
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { term = query.trim(); keyboard?.hide() }),
            modifier = Modifier.fillMaxWidth())
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            FeedSource.entries.forEach { feed ->
                FilterChip(selected = term.isBlank() && source == feed, onClick = {
                    source = feed; query = ""; term = ""; keyboard?.hide()
                }, label = { Text(feed.label) })
            }
            TextButton(onClick = { options = true }) { Text("Feed options") }
        }
        if (needsSignIn) {
            Text("Sign in to see uploads from your YouTube subscriptions.")
            Button(onClick = { authorize(false) {} }) { Text("Sign in to YouTube") }
        } else if (model.config == null) {
            Text(model.connectionStatus)
            OutlinedButton(onClick = model::testConnection, enabled = !model.busy) { Text("Test connection") }
        } else key(session) {
            val page = paged(Video::id, session::page)
            val scroll = rememberLazyListState()
            val center by remember(scroll) { derivedStateOf {
                val layout = scroll.layoutInfo
                val mid = (layout.viewportStartOffset + layout.viewportEndOffset) / 2
                layout.visibleItemsInfo.filter { row ->
                    val visible = minOf(row.offset + row.size, layout.viewportEndOffset) - maxOf(row.offset, layout.viewportStartOffset)
                    row.key is String && row.size > 0 && visible.toFloat() / row.size >= .65f
                }.minByOrNull { abs(it.offset + it.size / 2 - mid) }?.key
            } }
            LazyColumn(state = scroll, verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
                item {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(if (term.isBlank()) source.label else "Search results", Modifier.weight(1f),
                            style = MaterialTheme.typography.titleLarge)
                        TextButton(onClick = { page.fetch(false) }, enabled = !page.loading) { Text("Refresh") }
                    }
                    page.notice?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                }
                items(page.items, key = Video::id) { video ->
                    CatalogCard(model, video, preview = !options && network && center == video.id && model.player == null)
                }
                item { PageFooter(page, if (term.isBlank()) "No videos available." else "No results. Try another title or channel.") }
            }
        }
    }
    if (options) AlertDialog(onDismissRequest = { options = false }, title = { Text("Feed options") }, text = {
        Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("Muted previews", style = MaterialTheme.typography.titleMedium)
            PreviewMode.entries.forEach { choice ->
                Row(Modifier.fillMaxWidth().clickable {
                    mode = choice; prefs.edit().putString("previews", choice.name).apply()
                }.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(selected = choice == mode, onClick = null); Spacer(Modifier.width(12.dp)); Text(choice.label)
                }
            }
            Row(Modifier.fillMaxWidth().clickable {
                official = !official; prefs.edit().putBoolean("official", official).apply()
            }.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                Checkbox(checked = official, onCheckedChange = null); Spacer(Modifier.width(12.dp)); Text("Use official subscriptions feed")
            }
            Text("For you uses playback in your Mac library and your signed-in subscriptions.", style = MaterialTheme.typography.bodySmall)
        }
    }, confirmButton = { TextButton(onClick = { options = false }) { Text("Done") } },
        dismissButton = { TextButton(onClick = { externalVideo(context, "https://www.youtube.com/", false) }) { Text("Open YouTube Home") } })
}

private fun externalVideo(context: Context, url: String, share: Boolean) {
    val intent = if (share) Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
        type = "text/plain"; putExtra(Intent.EXTRA_TEXT, url)
    }, "Share video") else Intent(Intent.ACTION_VIEW, Uri.parse(url))
    try { context.startActivity(intent) }
    catch (_: ActivityNotFoundException) { Toast.makeText(context, "No app is available for this action.", Toast.LENGTH_SHORT).show() }
}

@Composable
internal fun CatalogCard(model: HikeTuneModel, video: Video, preview: Boolean = false, onWatch: () -> Unit = {},
    showChannel: Boolean = true, showQueueButton: Boolean = false) {
    var menu by remember(video.id) { mutableStateOf(false) }
    var channel by remember(video.id) { mutableStateOf(false) }
    val context = LocalContext.current
    val queued = model.queue.any { it.videoId == video.id }
    val adding = video.id in model.addingVideoIds
    val queueLabel = when {
        queued -> "In queue"
        adding -> "Adding…"
        else -> "Add to queue"
    }
    val canAdd = validVideoId(video.id) && !queued && !adding
    Card(onClick = { onWatch(); model.openVideo(video) }, modifier = Modifier.fillMaxWidth()) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val wide = maxWidth >= 540.dp
            val image: @Composable () -> Unit = {
                Box((if (wide) Modifier.width(196.dp) else Modifier.fillMaxWidth()).aspectRatio(16f / 9f)
                    .background(MaterialTheme.colorScheme.surfaceVariant)) {
                    CatalogImage(video.thumbnail, Modifier.matchParentSize())
                    if (preview && !channel && !menu) model.catalogApi?.let { MutedPreview(it, video.id, Modifier.matchParentSize()) }
                    video.duration?.takeIf { it > 0 }?.let { seconds ->
                        val hours = seconds / 3600
                        val time = if (hours > 0) "%d:%02d:%02d".format(hours, seconds / 60 % 60, seconds % 60)
                            else "%d:%02d".format(seconds / 60, seconds % 60)
                        Text(time, Modifier.align(Alignment.BottomEnd).padding(6.dp).background(Color.Black.copy(alpha = .8f))
                            .padding(horizontal = 5.dp), color = Color.White, style = MaterialTheme.typography.labelMedium)
                    }
                }
            }
            val information: @Composable () -> Unit = {
                Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Text(video.title, style = MaterialTheme.typography.titleMedium, maxLines = 3, overflow = TextOverflow.Ellipsis)
                    val meta = listOfNotNull(video.channel.takeIf { it.isNotBlank() },
                        video.views?.let { NumberFormat.getIntegerInstance().format(it) + " views" }, video.published)
                    if (meta.isNotEmpty()) Text(meta.joinToString(" · "), style = MaterialTheme.typography.bodySmall)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        TextButton(onClick = { onWatch(); model.openVideo(video) }) { Text("Watch") }
                        if (showQueueButton) OutlinedButton(
                            onClick = { model.addVideoToQueue(video) }, enabled = canAdd,
                            modifier = Modifier.heightIn(min = 56.dp)
                        ) { Text(queueLabel) }
                        if (showChannel && video.channelId != null) TextButton(onClick = { channel = true }) { Text("Channel") }
                        Box {
                            TextButton(onClick = { menu = true }) { Text("More") }
                            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                                val url = "https://www.youtube.com/watch?v=" + UrlPolicy.segment(video.id)
                                if (!showQueueButton) DropdownMenuItem(text = { Text(queueLabel) }, enabled = canAdd,
                                    onClick = { menu = false; model.addVideoToQueue(video) })
                                DropdownMenuItem(text = { Text("Open in YouTube") }, onClick = { menu = false; externalVideo(context, url, false) })
                                DropdownMenuItem(text = { Text("Share video") }, onClick = { menu = false; externalVideo(context, url, true) })
                            }
                        }
                        SaveToPlaylist(model, video.id)
                    }
                }
            }
            if (wide) Row(verticalAlignment = Alignment.CenterVertically) { image(); Box(Modifier.weight(1f)) { information() } }
            else Column { image(); information() }
        }
    }
    if (channel) video.channelId?.let { ChannelDialog(model, it) { channel = false } }
}

@Composable
private fun CatalogDialog(title: String, close: () -> Unit, content: @Composable () -> Unit) {
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize()) {
            Column(Modifier.safeDrawingPadding().fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(title, Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                    TextButton(onClick = close) { Text("Close") }
                }
                content()
            }
        }
    }
}

@Composable
private fun ChannelDialog(model: HikeTuneModel, id: String, close: () -> Unit) {
    val api = model.catalogApi ?: return
    val route = channelRoute(id)
    val authorize = LocalYouTubeAuthorization.current
    val scope = rememberCoroutineScope()
    val generation = model.accountGeneration
    var order by rememberSaveable(id) { mutableStateOf("recent") }
    var headerRevision by remember { mutableIntStateOf(0) }
    var subscriptionRevision by remember { mutableIntStateOf(0) }
    var details by remember(api, id) { mutableStateOf<ChannelInfo?>(null) }
    var detailsError by remember(api, id) { mutableStateOf<String?>(null) }
    var subscribed by remember(api, id, generation) { mutableStateOf<Boolean?>(null) }
    var subscriptionError by remember(api, id, generation) { mutableStateOf<String?>(null) }
    var writing by remember(api, id, generation) { mutableStateOf(false) }
    var confirm by remember(api, id, generation) { mutableStateOf(false) }
    var about by rememberSaveable(id) { mutableStateOf(false) }
    LaunchedEffect(api, id, generation, headerRevision) {
        try { details = ChannelInfo.decode(api.request(route)); detailsError = null }
        catch (e: CancellationException) { throw e }
        catch (e: Exception) { detailsError = catalogError(e) }
    }
    LaunchedEffect(api, id, generation, subscriptionRevision) {
        if (model.googleSignedIn) {
            try { subscribed = api.request("$route/subscription").getBoolean("subscribed"); subscriptionError = null }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { subscriptionError = catalogError(e) }
        }
    }
    fun changeSubscription(add: Boolean) {
        authorize(true) {
            if (model.catalogApi === api && model.accountGeneration == generation && model.googleSignedIn) {
                val accountRevision = api.accountRevision()
                scope.launch {
                    writing = true
                    try {
                        subscribed = api.request("$route/subscription", if (add) "POST" else "DELETE",
                            expectedAccount = accountRevision).getBoolean("subscribed")
                        subscriptionError = null
                    } catch (e: CancellationException) { throw e }
                    catch (e: Exception) { subscriptionError = catalogError(e) }
                    finally { writing = false }
                }
            }
        }
    }
    CatalogDialog("Channel", close) {
        key(api, generation, id, order) {
            val page = paged(Video::id) { next ->
                VideoPage.decode(api.request("$route/videos" + pageQuery(next, "order" to order))).asCatalog()
            }
            LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
                item {
                    details?.let { channel ->
                        channel.banner?.let { CatalogImage(it, Modifier.fillMaxWidth().height(110.dp)) }
                        Row(Modifier.padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                            channel.avatar?.let { CatalogImage(it, Modifier.size(64.dp)); Spacer(Modifier.width(12.dp)) }
                            Column {
                                Text(channel.title, style = MaterialTheme.typography.titleLarge)
                                Text(listOfNotNull(channel.handle,
                                    channel.subscribers?.let { NumberFormat.getIntegerInstance().format(it) + " subscribers" },
                                    channel.count?.let { "$it videos" }).joinToString(" · "), style = MaterialTheme.typography.bodySmall)
                            }
                        }
                        if (!channel.description.isNullOrBlank()) {
                            TextButton(onClick = { about = !about }) { Text(if (about) "Hide description" else "About this channel") }
                            if (about) Text(channel.description)
                        }
                    }
                    detailsError?.let { Text(it); TextButton(onClick = { headerRevision++ }) { Text("Retry channel details") } }
                    if (!model.googleSignedIn) Button(onClick = { authorize(false) {} }) { Text("Sign in to subscribe") }
                    else if (subscribed != null) Button(enabled = !writing, onClick = {
                        if (subscribed == true) confirm = true else changeSubscription(true)
                    }) { Text(if (subscribed == true) "Subscribed" else "Subscribe") }
                    subscriptionError?.let {
                        Text(it)
                        OutlinedButton(onClick = { subscriptionRevision++ }) { Text("Check subscription") }
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        listOf("recent" to "Recent", "popular" to "Popular").forEach { (value, label) ->
                            FilterChip(selected = order == value, onClick = { order = value }, label = { Text(label) })
                        }
                    }
                }
                items(page.items, key = Video::id) { CatalogCard(model, it, onWatch = close, showChannel = false) }
                item { PageFooter(page) }
            }
        }
    }
    if (confirm) AlertDialog(onDismissRequest = { confirm = false }, title = { Text("Unsubscribe from this channel?") },
        text = { Text(details?.title.orEmpty()) },
        confirmButton = { TextButton(onClick = { confirm = false; changeSubscription(false) }) { Text("Unsubscribe") } },
        dismissButton = { TextButton(onClick = { confirm = false }) { Text("Cancel") } })
}

@Composable
internal fun VideoInfo(video: Video, offline: Boolean) {
    var description by rememberSaveable(video.id) { mutableStateOf(false) }
    val published = if (offline) video.publishedAt?.take(10) ?: video.published else video.published
    val line = listOfNotNull(video.channel.takeIf { it.isNotBlank() }, published,
        video.views?.let { NumberFormat.getIntegerInstance().format(it) + " views" }).joinToString(" · ")
    if (line.isNotBlank()) Text(line)
    if (!video.description.isNullOrBlank()) {
        TextButton(onClick = { description = !description }) { Text(if (description) "Hide description" else "Description") }
        if (description) Text(video.description)
    }
}

@Composable
internal fun WatchCatalog(model: HikeTuneModel, id: String, savedMetadata: Video? = null) {
    val api = model.catalogApi ?: return
    val context = LocalContext.current
    val route = videoRoute(id)
    var video by remember { mutableStateOf<Video?>(null) }
    var revision by remember { mutableIntStateOf(0) }
    var failure by remember { mutableStateOf<String?>(null) }
    var dialog by rememberSaveable(id) { mutableStateOf<String?>(null) }
    LaunchedEffect(api, id, revision) {
        try { video = Video.decode(api.request(route)); failure = null }
        catch (e: CancellationException) { throw e }
        catch (e: Exception) { failure = catalogError(e) }
    }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        (video ?: savedMetadata)?.let { VideoInfo(it, offline = video == null) }
        failure?.let { Text(it); TextButton(onClick = { revision++ }) { Text("Retry video details") } }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (video?.channelId != null) OutlinedButton(onClick = { dialog = "channel" }) { Text("Channel") }
            OutlinedButton(onClick = { dialog = "comments" }) { Text("Comments") }
            OutlinedButton(onClick = { dialog = "suggestions" }) { Text("Suggested videos") }
            SaveToPlaylist(model, id)
            TextButton(onClick = { externalVideo(context, "https://www.youtube.com/watch?v=$id", true) }) { Text("Share") }
            TextButton(onClick = { externalVideo(context, "https://www.youtube.com/watch?v=$id", false) }) { Text("Open in YouTube") }
        }
    }
    when (dialog) {
        "channel" -> video?.channelId?.let { ChannelDialog(model, it) { dialog = null } }
        "comments" -> CatalogDialog("Comments", { dialog = null }) {
            var order by rememberSaveable { mutableStateOf("relevance") }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                listOf("relevance" to "Top", "time" to "Newest").forEach { (value, label) ->
                    FilterChip(selected = value == order, onClick = { order = value }, label = { Text(label) })
                }
            }
            key(order) {
                val page = paged(Comment::id) { next ->
                    val comments = api.comments(id, next, order)
                    CatalogPage(comments.items, comments.next)
                }
                LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
                    items(page.items, key = Comment::id) { comment ->
                        var expanded by rememberSaveable(comment.id) { mutableStateOf(false) }
                        var truncated by remember(comment.id) { mutableStateOf(false) }
                        Column {
                            Text(listOfNotNull(comment.author, comment.published).joinToString(" · "), style = MaterialTheme.typography.titleSmall)
                            Text(comment.text, maxLines = if (expanded) Int.MAX_VALUE else 5, overflow = TextOverflow.Ellipsis,
                                onTextLayout = { if (!expanded) truncated = it.hasVisualOverflow })
                            if (expanded || truncated) {
                                TextButton(onClick = { expanded = !expanded }) { Text(if (expanded) "Show less" else "Read more") }
                            }
                        }
                    }
                    item { PageFooter(page, "No comments yet.") }
                }
            }
        }
        "suggestions" -> CatalogDialog("Suggested videos", { dialog = null }) {
            val page = paged(Video::id) { next ->
                val result = VideoPage.decode(api.request("$route/suggestions" + pageQuery(next)))
                CatalogPage(result.items.filter { it.id != id }, result.next)
            }
            LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
                items(page.items, key = Video::id) { CatalogCard(model, it, onWatch = { dialog = null }) }
                item { PageFooter(page) }
            }
        }
    }
}

@Composable
internal fun TranscriptEditor(model: HikeTuneModel, id: String) {
    val api = model.catalogApi ?: return
    val scope = rememberCoroutineScope()
    var open by rememberSaveable(api.connection.origin, id) { mutableStateOf(false) }
    // Transcript text can exceed saved-instance limits; hold edits only in memory.
    var draft by remember(api, id) { mutableStateOf("") }
    var saving by remember(api, id) { mutableStateOf(false) }
    var message by remember(api, id) { mutableStateOf<String?>(null) }
    OutlinedButton(onClick = { open = true }) { Text("Add your own transcript") }
    if (open) AlertDialog(onDismissRequest = { if (!saving) open = false },
        title = { Text("Add transcript") }, text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Paste a transcript you have permission to use. Your Mac stores it and sends it to the configured overview provider.")
                OutlinedTextField(draft, { draft = it.take(1_000_000) }, modifier = Modifier.fillMaxWidth(),
                    label = { Text("Transcript") }, minLines = 3, maxLines = 6, enabled = !saving)
                message?.let { Text(it) }
            }
        }, confirmButton = {
            Button(enabled = !saving && draft.isNotBlank() && model.overview?.status !in listOf("queued", "generating"), onClick = {
                saving = true
                scope.launch {
                    try {
                        api.request("$CATALOG/queue/${UrlPolicy.segment(id)}/transcript", "POST", JSONObject().put("text", draft.trim()))
                        if (model.catalogApi === api && model.watch?.item?.id == id) {
                            draft = ""; message = null; open = false
                            model.loadOverview(model.config?.supports("overviews") == true)
                        }
                    } catch (e: CancellationException) { throw e }
                    catch (e: Exception) { message = catalogError(e) }
                    finally { saving = false }
                }
            }) { Text(if (saving) "Saving…" else "Save transcript") }
        }, dismissButton = { TextButton(onClick = { open = false }, enabled = !saving) { Text("Cancel") } })
}
