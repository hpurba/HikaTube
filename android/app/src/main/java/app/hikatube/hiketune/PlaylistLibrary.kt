package app.hikatube.hiketune

import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONObject

internal data class AccountPlaylist(val id: String, val title: String, val description: String?, val count: Int?, val thumbnail: String?) {
    companion object {
        fun decode(row: JSONObject) = AccountPlaylist(row.getString("id"), row.optString("title").ifBlank { "Untitled playlist" },
            row.text("description"), if (row.isNull("item_count")) null else row.getInt("item_count"), row.text("thumbnail_url"))
    }
}

internal suspend fun BackendApi.accountPlaylists(token: String?): CatalogPage<AccountPlaylist> {
    val json = request("/api/v1/playlists" + pageQuery(token))
    return CatalogPage(json.getJSONArray("items").list(AccountPlaylist::decode), json.text("next_page_token"))
}

internal suspend fun BackendApi.playlistVideos(id: String, token: String?): CatalogPage<Video> {
    return VideoPage.decode(request("/api/v1/playlists/${UrlPolicy.segment(id)}/items" + pageQuery(token))).asCatalog()
}

internal suspend fun BackendApi.saveToPlaylist(id: String, videoId: String, expectedAccount: Long? = accountRevision()) {
    require(validVideoId(videoId)) { "Invalid YouTube video ID." }
    request("/api/v1/playlists/${UrlPolicy.segment(id)}/items", "POST", JSONObject().put("video_id", videoId), expectedAccount = expectedAccount)
}

@Composable
internal fun LibraryScreen(model: HikeTuneModel, remove: (SavedVideo) -> Unit) {
    val api = model.catalogApi
    val authorize = LocalYouTubeAuthorization.current
    var downloads by rememberSaveable { mutableStateOf(false) }
    var playlistId by rememberSaveable(model.origin, model.accountGeneration) { mutableStateOf<String?>(null) }
    var playlistTitle by rememberSaveable(model.origin, model.accountGeneration) { mutableStateOf("") }
    var description by rememberSaveable(model.origin, model.accountGeneration) { mutableStateOf<String?>(null) }
    val selected = playlistId
    BackHandler(enabled = selected != null && !downloads && (model.minimized || model.watch == null)) { playlistId = null }
    Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            FilterChip(selected = !downloads, onClick = { downloads = false }, label = { Text("Playlists") })
            FilterChip(selected = downloads, onClick = { downloads = true }, label = { Text("Downloads") })
        }
        when {
            downloads -> OfflineScreen(model, remove)
            api == null -> Text("Connect to your Mac to see your YouTube playlists.", Modifier.padding(16.dp))
            !model.googleSignedIn -> Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Your YouTube playlists", style = MaterialTheme.typography.titleLarge)
                Button(onClick = { authorize(false) {} }) { Text("Sign in with Google") }
            }
            selected != null -> key(api, model.accountGeneration, selected) {
                PlaylistContents(model, api, selected, playlistTitle, description, onBack = { playlistId = null })
            }
            else -> key(api, model.accountGeneration) {
                val pages = paged(AccountPlaylist::id, api::accountPlaylists)
                LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    item { Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                        Text("Your playlists", style = MaterialTheme.typography.titleLarge)
                        TextButton(enabled = !pages.loading, onClick = { pages.fetch(false) }) { Text("Refresh") }
                    } }
                    items(pages.items, key = { it.id }) { playlist ->
                        OutlinedCard(onClick = { playlistId = playlist.id; playlistTitle = playlist.title; description = playlist.description },
                            modifier = Modifier.fillMaxWidth()) {
                            Row(Modifier.padding(16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp),
                                verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
                                CatalogImage(playlist.thumbnail, Modifier.size(112.dp, 64.dp))
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                    Text(playlist.title, style = MaterialTheme.typography.titleMedium)
                                    playlist.count?.let { Text(if (it == 1) "1 video" else "$it videos") }
                                }
                            }
                        }
                    }
                    item { PageFooter(pages, "You have no YouTube playlists yet.") }
                }
            }
        }
    }
}

@Composable
internal fun PlaylistContents(model: HikeTuneModel, api: BackendApi, id: String, title: String, description: String?, onBack: () -> Unit) {
    val pages = paged(Video::id) { api.playlistVideos(id, it) }
    val context = LocalContext.current
    val url = "https://www.youtube.com/playlist?list=${UrlPolicy.segment(id)}"
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        item { TextButton(onClick = onBack) { Text("Back to playlists") } }
        item { Text(title, style = MaterialTheme.typography.titleLarge) }
        if (!description.isNullOrBlank()) item { Text(description) }
        item { Actions {
            OutlinedButton(onClick = {
                runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                    .onFailure { Toast.makeText(context, "No app can open this link.", Toast.LENGTH_SHORT).show() }
            }) { Text("Open in YouTube") }
            OutlinedButton(onClick = {
                context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, url), null))
            }) { Text("Share playlist") }
        } }
        items(pages.items, key = { it.id }) { CatalogCard(model, it, showQueueButton = true) }
        item { PageFooter(pages, "No videos are available in this playlist.") }
    }
}

@Composable
internal fun SaveToPlaylist(model: HikeTuneModel, videoId: String) {
    if (!validVideoId(videoId)) return
    val api = model.catalogApi ?: return
    val authorize = LocalYouTubeAuthorization.current
    OutlinedButton(onClick = {
        if (model.googleSignedIn) model.playlistTarget = videoId
        else authorize(false) { if (model.catalogApi === api) model.playlistTarget = videoId }
    }) { Text("Save to playlist") }
}

@Composable
internal fun PlaylistPicker(model: HikeTuneModel, videoId: String, close: () -> Unit) {
    val api = model.catalogApi ?: return
    if (!model.googleSignedIn) return
    val authorize = LocalYouTubeAuthorization.current
    val context = LocalContext.current
    val generation = model.accountGeneration
    key(api, generation, videoId) {
        val pages = paged(AccountPlaylist::id, api::accountPlaylists)
        var saving by remember { mutableStateOf(false) }
        var error by remember { mutableStateOf<String?>(null) }
        val scope = rememberCoroutineScope()
        AlertDialog(onDismissRequest = { if (!saving) close() }, title = { Text("Save to playlist") },
            text = { Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                LazyColumn(Modifier.heightIn(max = 360.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(pages.items, key = { it.id }) { playlist ->
                        OutlinedButton(enabled = !saving, onClick = {
                            authorize(true) {
                                if (!saving && model.catalogApi === api && model.accountGeneration == generation && model.googleSignedIn) {
                                    saving = true
                                    val accountRevision = api.accountRevision()
                                    scope.launch {
                                        try {
                                            api.saveToPlaylist(playlist.id, videoId, accountRevision)
                                            if (model.catalogApi === api && model.accountGeneration == generation) {
                                                close()
                                                Toast.makeText(context, "Saved to ${playlist.title}", Toast.LENGTH_SHORT).show()
                                            }
                                        } catch (e: CancellationException) { throw e }
                                        catch (e: Exception) { error = (e as? ApiFailure)?.message ?: "Could not save the video. Try again." }
                                        finally { saving = false }
                                    }
                                }
                            }
                        }, modifier = Modifier.fillMaxWidth()) { Text(playlist.title) }
                    }
                    item { PageFooter(pages, "Create a playlist in YouTube to save this video.") }
                }
                if (saving) LinearProgressIndicator(Modifier.fillMaxWidth())
            } }, confirmButton = { TextButton(onClick = close, enabled = !saving) { Text("Close") } })
    }
}
