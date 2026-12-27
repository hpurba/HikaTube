package app.hikatube.hiketune

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.time.Instant

class CatalogTest {
    private class Reply(url: String, private val status: Int, val data: String) : HttpURLConnection(URL(url)) {
        val body = ByteArrayOutputStream()
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getResponseCode() = status
        override fun getInputStream() = ByteArrayInputStream(data.toByteArray())
        override fun getErrorStream() = ByteArrayInputStream(data.toByteArray())
        override fun getOutputStream() = body
    }
    private val connection = Connection("https://backend.example", "fixture")
    private val empty = """{"items":[],"next_page_token":null}"""

    @Test fun subscriptionFallbackKeepsOfficialContinuationUntilRefresh() = runBlocking {
        val calls = mutableListOf<String>()
        val api = BackendApi(connection) { url ->
            calls.add(url.removePrefix(connection.origin))
            when {
                url.contains("/experimental/") -> Reply(url, 503, "")
                url.contains("page_token=") -> Reply(url, 200, empty)
                else -> Reply(url, 200, """{"items":[],"next_page_token":"a & b"}""")
            }
        }
        val feed = FeedRequest(api, FeedSource.SUBSCRIPTIONS, "", true)
        assertEquals("a & b", feed.page(null).next)
        assertNull(feed.page("a & b").next)
        assertEquals(listOf("/api/v1/experimental/youtube/subscriptions", "/api/v1/feed?source=subscriptions",
            "/api/v1/feed?source=subscriptions&page_token=a%20%26%20b"), calls)
    }

    @Test fun expiredRecommendationContinuationCanOnlyRefreshItsOwnFeed() = runBlocking {
        var request: Reply? = null
        val feed = FeedRequest(BackendApi(connection) { url ->
            Reply(url, 410, "").also { request = it }
        }, FeedSource.FOR_YOU, "", false)
        try { feed.page("opaque:60"); fail("Expected expired snapshot") }
        catch (e: ApiFailure) { assertEquals(410, e.status) }
        assertEquals("/api/v1/recommendations", request!!.url.path)
        assertEquals("POST", request!!.requestMethod)
        assertEquals("opaque:60", JSONObject(request!!.body.toString("UTF-8")).getString("page_token"))
    }

    @Test fun publicCommentsKeepBackendAuthenticationAndRecognizeKeylessSignIn() = runBlocking {
        val requests = mutableListOf<Reply>()
        val api = BackendApi(connection) { url ->
            Reply(url, 503, """{"detail":{"code":"youtube_public_key_unavailable","message":"provider secret"}}""")
                .also { requests.add(it) }
        }
        try { api.comments("abcdefghijk", "token&1", "time"); fail("Expected keyless sign-in prompt") }
        catch (error: ApiFailure) {
            assertTrue(error.needsYouTubeAccount)
            assertFalse(error.message.orEmpty().contains("provider secret"))
        }
        val only = requests.single()
        assertEquals("/api/v1/videos/abcdefghijk/comments", only.url.path)
        assertEquals("order=time&page_token=token%261", only.url.query)
        assertEquals("Bearer fixture", only.getRequestProperty("Authorization"))
        assertNull(only.getRequestProperty("X-YouTube-Access-Token"))
    }

    @Test fun previewAcceptsOnlyExpectedSignedResourcesAtOriginalBackend() = runBlocking {
        val id = "abcdefghijk"
        val expires = Instant.now().plusSeconds(600)
        val query = "?expires=" + expires.epochSecond + "&signature=" + "b".repeat(64)
        suspend fun preview(host: String, path: String): String {
            val url = host + path + query
            val api = BackendApi(connection) { endpoint ->
                assertEquals(connection.origin + "/api/v1/videos/$id/preview", endpoint)
                Reply(endpoint, 200, JSONObject().put("url", url).put("expires_at", expires.toString()).toString())
            }
            return api.preview(id)
        }
        val direct = "/api/v1/previews/$id/stream"
        val prepared = "/api/v1/queue/00000000-0000-4000-8000-000000000001/stream"
        assertEquals(connection.origin + direct + query, preview(connection.origin, direct))
        assertEquals(connection.origin + prepared + query, preview(connection.origin, prepared))
        for ((host, path) in listOf(connection.origin to "/api/v1/previews/other/stream", "https://wrong.example" to direct)) {
            try { preview(host, path); fail("Expected rejection") } catch (_: IllegalArgumentException) {}
        }
    }
}
