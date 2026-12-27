package app.hikatube.hiketune

import org.json.JSONObject

private val videoIdPattern = Regex("[A-Za-z0-9_-]{11}")
private val channelIdPattern = Regex("UC[A-Za-z0-9_-]{22}")
internal fun validVideoId(id: String) = videoIdPattern.matches(id)
internal fun validChannelId(id: String) = channelIdPattern.matches(id)
internal const val CATALOG = "/api/v1"
internal enum class FeedSource(val label: String) { FOR_YOU("For you"), SUBSCRIPTIONS("Subscriptions"), POPULAR("Popular") }

internal data class CatalogPage<T>(val items: List<T>, val next: String?, val note: String? = null, val empty: String? = null)
internal data class ChannelInfo(val title: String, val description: String?, val avatar: String?, val banner: String?,
    val handle: String?, val subscribers: Long?, val count: Long?) {
    companion object {
        fun decode(json: JSONObject) = ChannelInfo(json.getString("title"), json.text("description"), json.text("thumbnail_url"),
            json.text("banner_url"), json.text("custom_url"), json.text("subscriber_count")?.toLongOrNull(),
            json.text("video_count")?.toLongOrNull())
    }
}
internal fun VideoPage.asCatalog() = CatalogPage(items, next)
internal fun pageQuery(token: String?, vararg fields: Pair<String, String>): String {
    val params = fields.toList() + listOfNotNull(token?.let { "page_token" to it })
    return if (params.isEmpty()) "" else params.joinToString("&", prefix = "?") { (name, value) -> name + "=" + UrlPolicy.segment(value) }
}
internal fun videoRoute(id: String): String {
    require(validVideoId(id)) { "Invalid YouTube video ID." }
    return "$CATALOG/videos/$id"
}
internal fun channelRoute(id: String): String {
    require(validChannelId(id)) { "Invalid YouTube channel ID." }
    return "$CATALOG/channels/$id"
}

internal class FeedRequest(private val api: BackendApi, private val source: FeedSource, private val term: String,
    private val tryTV: Boolean) {
    private var useTV = tryTV
    suspend fun page(next: String?): CatalogPage<Video> {
        if (term.isNotBlank() || source == FeedSource.POPULAR) return api.browse(term, next).asCatalog()
        val body = JSONObject().apply { if (next != null) put("page_token", next) }
        if (source == FeedSource.FOR_YOU) {
            val json = api.request("$CATALOG/recommendations", "POST", body)
            require(json.text("source") == "hikatube_recommendations") { "Unexpected recommendation source. Refresh the feed." }
            val empty = when {
                json.optBoolean("partial") -> "Some recommendation sources could not load. Try refreshing."
                json.text("empty_reason") == "no_unwatched_results" -> "You’re all caught up."
                else -> "Your For you feed builds as you watch. Search or open Popular to find a video."
            }
            return VideoPage.decode(json).asCatalog().copy(note = json.text("notice"), empty = empty)
        }
        if (next == null) useTV = tryTV
        if (useTV) {
            try {
                return VideoPage.decode(api.request("$CATALOG/experimental/youtube/subscriptions", "POST", body))
                    .asCatalog().copy(note = "Subscriptions ordered by YouTube TV.")
            } catch (e: ApiFailure) {
                val fallback = e.status in listOf(403, 404, 422, 429) || (e.status ?: 0) in 500..599
                if (next != null || !fallback) throw e
                useTV = false
            }
        }
        return VideoPage.decode(api.request("$CATALOG/feed" + pageQuery(next, "source" to "subscriptions")))
            .asCatalog().copy(note = "Recent uploads from your subscribed channels.")
    }
}

internal suspend fun BackendApi.preview(id: String): String {
    val json = request(videoRoute(id) + "/preview", "POST", JSONObject())
    val raw = json.getString("url")
    val path = UrlPolicy.https(raw).rawPath
    val prepared = Regex("/api/v1/queue/([0-9a-fA-F-]{36})/stream").matchEntire(path)
    val expected = if (prepared != null) path else "/api/v1/previews/$id/stream"
    return UrlPolicy.signedMedia(raw, connection.origin, expected, json.getString("expires_at"))
}
