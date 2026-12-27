package app.hikatube.hiketune

import org.json.JSONArray
import org.json.JSONObject

internal fun JSONObject.text(key: String): String? = if (isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
internal fun <T> JSONArray.list(decode: (JSONObject) -> T): List<T> = (0 until length()).map { decode(getJSONObject(it)) }

data class Video(val id: String, val title: String, val channel: String, val thumbnail: String?, val description: String?,
    val channelId: String? = null, val publishedTimeText: String? = null, val views: Long? = null, val duration: Long? = null,
    val publishedAt: String? = null) {
    val published get() = publishedTimeText ?: publishedAt?.take(10)

    /** Only display metadata is persisted. Remote image and playback URLs stay out of the manifest. */
    internal fun savedMetadata() = JSONObject().put("id", id).put("title", title).put("channel", channel)
        .put("description", description).put("channel_id", channelId).put("published_at", publishedAt)
        .put("published_time_text", publishedTimeText).put("view_count", views).put("duration_seconds", duration)

    companion object {
        fun decode(j: JSONObject) = Video(j.getString("id"), j.getString("title"), j.optString("channel"),
            j.text("thumbnail_url"), j.text("description"), j.text("channel_id")?.takeIf(::validChannelId),
            j.text("published_time_text"), j.text("view_count")?.toLongOrNull(),
            j.text("duration_seconds")?.toDoubleOrNull()?.toLong(), j.text("published_at"))
    }
}
data class VideoPage(val items: List<Video>, val next: String?) {
    companion object { fun decode(j: JSONObject) = VideoPage(j.getJSONArray("items").list(Video::decode), j.text("next_page_token")) }
}
data class QueueItem(
    val id: String, val videoId: String?, val title: String, val channel: String?, val thumbnail: String?,
    val status: String, val progress: Double, val error: String?, val overview: String?,
    val firstStarted: Long?, val finished: Long?, val deleteAfter: Long?, val createdAt: Long? = null,
    val durationSeconds: Long? = null, val downloadedBytes: Long? = null, val totalBytes: Long? = null
) {
    val ready get() = status == "ready"
    val deadline get() = Retention.deadline(firstStarted, finished, deleteAfter)
    companion object {
        fun decode(j: JSONObject) = QueueItem(j.getString("id"), j.text("video_id"), j.getString("title"), j.text("channel"),
            j.text("thumbnail_url"), j.getString("status"), j.optDouble("progress", 0.0).let { if (it.isFinite()) it.coerceIn(0.0, 1.0) else 0.0 },
            j.text("error"), j.text("overview"), Retention.parse(j.text("first_started_at")), Retention.parse(j.text("finished_at")), Retention.parse(j.text("delete_after")), Retention.parse(j.text("created_at")),
            j.optLong("duration_seconds", -1).takeIf { it > 0 }, j.optLong("downloaded_bytes", -1).takeIf { it >= 0 },
            j.optLong("total_bytes", -1).takeIf { it > 0 })
    }
}
data class Overview(val status: String, val summary: String?, val error: String?) {
    companion object { fun decode(j: JSONObject) = Overview(j.getString("status"), j.text("summary"), j.text("error")) }
}
data class Comment(val id: String, val author: String, val text: String, val published: String? = null) {
    companion object { fun decode(j: JSONObject) = Comment(j.getString("id"), j.getString("author"), j.getString("text"), j.text("published_at")?.take(10)) }
}
data class Comments(val items: List<Comment>, val next: String?)
data class BackendConfig(val capabilities: Set<String>, val notices: List<String>, val hosts: List<String>) {
    fun supports(name: String) = name in capabilities
    companion object {
        fun decode(j: JSONObject): BackendConfig {
            val caps = j.getJSONObject("capabilities")
            val notices = j.optJSONArray("notices") ?: JSONArray()
            val hosts = j.optJSONObject("download_sources")?.optJSONArray("allowed_hosts") ?: JSONArray()
            return BackendConfig(caps.keys().asSequence().filter { caps.optBoolean(it, false) }.toSet(),
                (0 until notices.length()).map(notices::getString), (0 until hosts.length()).map(hosts::getString))
        }
    }
}
