package app.hikatube.hiketune

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import kotlin.coroutines.coroutineContext

class ApiFailure(val status: Int? = null, val needsYouTubeAccount: Boolean = false, val googleUnauthorized: Boolean = false) : IOException(
    if (googleUnauthorized) "YouTube access expired or is missing. Reconnect your YouTube account in Connection."
    else if (needsYouTubeAccount) "Sign in to YouTube in Connection to load comments." else when (status) {
    401 -> "Backend token rejected. Check Connection settings."
    403 -> "The backend does not permit this action."
    404 -> "This item is no longer available."
    409 -> "The item is not ready or its state changed. Refresh and try again."
    422 -> "The backend rejected this input. Check the URL and allowed media hosts."
    503 -> "This feature or backend dependency is unavailable. Check readiness and backend capabilities."
    null -> "Connection failed. Check Wi-Fi, the HTTPS address, certificate and Mac availability."
    else -> "Backend request failed (HTTP $status)."
})

/** Each client is bound to one backend origin. Media and queue requests use no Google credentials. */
class BackendApi(val connection: Connection, private val account: YouTubeSession? = null, private val open: (String) -> HttpURLConnection = ::secureConnection) {
    internal fun accountRevision(): Long? = account?.revision()

    suspend fun request(path: String, method: String = "GET", body: JSONObject? = null, authenticated: Boolean = true,
                        useAccount: Boolean = true, expectedAccount: Long? = accountRevision()): JSONObject = withContext(Dispatchers.IO) {
        require(path.startsWith("/api/v1/") || path in listOf("/healthz", "/readyz"))
        val scoped = authenticated && useAccount && usesYouTubeAccount(path)
        val session = account?.takeIf { scoped }
        val google = if (session != null && expectedAccount != null) {
            try { session.token(expectedAccount) }
            catch (e: IllegalArgumentException) {
                // A stale provider grant must not prevent independent backend authentication.
                if (path == "/api/v1/config") null else throw e
            }
        } else null
        coroutineContext.ensureActive()
        val c = open(connection.origin + path)
        try {
            c.requestMethod = method
            c.setRequestProperty("Accept", "application/json")
            if (authenticated) c.setRequestProperty("Authorization", "Bearer ${connection.token}")
            google?.let { c.setRequestProperty("X-YouTube-Access-Token", it) }
            if (expectedAccount != null) session?.requireCurrent(expectedAccount)
            if (body != null) {
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/json")
                c.outputStream.use { it.write(body.toString().toByteArray()) }
            }
            coroutineContext.ensureActive()
            if (c.responseCode !in 200..299) {
                val needsAccount = !useAccount && c.responseCode == 503 && runCatching {
                    val bytes = c.errorStream?.use { it.readNBytesCompat(8192) }
                    bytes != null && JSONObject(String(bytes, Charsets.UTF_8)).optJSONObject("detail")?.optString("code") == "youtube_public_key_unavailable"
                }.getOrDefault(false)
                val googleUnauthorized = c.responseCode == 401 && scoped && path != "/api/v1/config" &&
                    !c.getHeaderField("WWW-Authenticate").orEmpty().startsWith("Bearer", ignoreCase = true)
                if (googleUnauthorized && google != null && expectedAccount != null) session?.reject(expectedAccount, google)
                throw ApiFailure(c.responseCode, needsAccount, googleUnauthorized)
            }
            if (c.responseCode == 204) JSONObject() else {
                val bytes = c.inputStream.use { it.readNBytesCompat(4 * 1024 * 1024) }
                coroutineContext.ensureActive()
                if (expectedAccount != null) session?.requireCurrent(expectedAccount)
                JSONObject(String(bytes, Charsets.UTF_8))
            }
        } catch (e: IllegalArgumentException) { throw e }
        catch (e: ApiFailure) { throw e }
        catch (e: kotlinx.coroutines.CancellationException) { throw e }
        catch (_: Exception) { throw ApiFailure() }
        finally { c.disconnect() }
    }

    suspend fun test(status: (String) -> Unit = {}): BackendConfig {
        require(request("/healthz", authenticated = false).optString("status") == "ok") { "Backend health check failed." }
        status("Health OK • checking readiness…")
        require(request("/readyz", authenticated = false).optString("status") == "ready") { "Backend is not ready." }
        status("Health and readiness OK • checking token…")
        return BackendConfig.decode(request("/api/v1/config"))
    }
    suspend fun queue(): List<QueueItem> = request("/api/v1/queue").getJSONArray("items").list(QueueItem::decode)
    suspend fun item(id: String) = QueueItem.decode(request("/api/v1/queue/${UrlPolicy.segment(id)}"))
    suspend fun browse(query: String, next: String?): VideoPage {
        val page = next?.let { "&page_token=${UrlPolicy.segment(it)}" }.orEmpty()
        val path = if (query.isBlank()) "/api/v1/feed?source=popular$page" else "/api/v1/search?q=${UrlPolicy.segment(query)}$page"
        return VideoPage.decode(request(path))
    }
    suspend fun add(url: String) = QueueItem.decode(request("/api/v1/queue", "POST", JSONObject().put("url", url).put("download_requested", true)))
    suspend fun retry(id: String) { request("/api/v1/queue/${UrlPolicy.segment(id)}/retry", "POST", JSONObject()) }
    suspend fun delete(id: String) { request("/api/v1/queue/${UrlPolicy.segment(id)}", "DELETE") }
    suspend fun reorder(ids: List<String>): List<QueueItem> = request("/api/v1/queue/order", "PUT",
        JSONObject().put("ordered_ids", JSONArray(ids))).getJSONArray("items").list(QueueItem::decode)
    suspend fun stream(id: String): String {
        val j = request("/api/v1/queue/${UrlPolicy.segment(id)}/stream-url", "POST", JSONObject())
        return UrlPolicy.ticket(j.getString("url"), connection.origin, id, j.getString("expires_at"))
    }
    suspend fun overview(id: String, generate: Boolean = false) = Overview.decode(request("/api/v1/queue/${UrlPolicy.segment(id)}/overview", if (generate) "POST" else "GET", if (generate) JSONObject() else null))
    suspend fun comments(id: String, next: String?, order: String = "relevance"): Comments {
        require(order == "relevance" || order == "time") { "Invalid comment order." }
        val path = videoRoute(id) + "/comments" + pageQuery(next, "order" to order)
        val data = try { request(path, useAccount = false) }
        catch (error: ApiFailure) {
            if (!error.needsYouTubeAccount || account?.accountName == null) throw error
            request(path)
        }
        return Comments(data.getJSONArray("items").list(Comment::decode), data.text("next_page_token"))
    }
    suspend fun playback(id: String, event: String, at: Long): QueueItem = QueueItem.decode(request(
        "/api/v1/queue/${UrlPolicy.segment(id)}/playback", "POST", JSONObject().put("event", event).put("occurred_at", java.time.Instant.ofEpochMilli(at).toString())))
}

internal fun secureConnection(url: String): HttpURLConnection {
    UrlPolicy.https(url)
    return (URL(url).openConnection() as HttpURLConnection).apply {
        instanceFollowRedirects = false
        connectTimeout = 15_000
        readTimeout = 15_000
        useCaches = false
        setRequestProperty("Cache-Control", "no-store")
    }
}

internal fun java.io.InputStream.readNBytesCompat(limit: Int): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(16 * 1024)
    while (true) {
        val n = read(buffer)
        if (n == -1) break
        if (out.size() + n > limit) throw IOException("Response exceeded size limit.")
        out.write(buffer, 0, n)
    }
    return out.toByteArray()
}


internal fun usesYouTubeAccount(path: String): Boolean {
    val parts = path.substringBefore('?').removePrefix("/api/v1/").split('/')
    return when (parts.firstOrNull()) {
        "recommendations", "search", "feed", "playlists", "channels", "config" -> true
        "videos" -> parts.last() != "preview"
        "experimental" -> parts.getOrNull(1) == "youtube"
        else -> false
    }
}
