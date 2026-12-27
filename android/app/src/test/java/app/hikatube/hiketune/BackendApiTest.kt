package app.hikatube.hiketune

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL

class BackendApiTest {
    private class Response(url: String, val code: Int = 200, val json: String = "{}", val authChallenge: String? = null) : HttpURLConnection(URL(url)) {
        val body = ByteArrayOutputStream()
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getResponseCode() = code
        override fun getHeaderField(name: String?) = if (name.equals("WWW-Authenticate", ignoreCase = true)) authChallenge else null
        override fun getInputStream() = ByteArrayInputStream(json.toByteArray())
        override fun getOutputStream() = body
    }

    @Test fun healthAndReadinessArePublicButConfigUsesOnlyBackendToken() = runBlocking {
        val requests = mutableListOf<Response>()
        val api = BackendApi(Connection("https://backend.example", "test-token")) { url ->
            Response(url, json = when (URL(url).path) {
                "/healthz" -> """{"status":"ok"}"""
                "/readyz" -> """{"status":"ready"}"""
                else -> """{"capabilities":{},"notices":[]}"""
            }).also { requests.add(it) }
        }
        api.test()
        assertEquals(listOf("/healthz", "/readyz", "/api/v1/config"), requests.map { it.url.path })
        assertNull(requests[0].getRequestProperty("Authorization"))
        assertNull(requests[1].getRequestProperty("Authorization"))
        assertEquals("Bearer test-token", requests[2].getRequestProperty("Authorization"))
    }

    @Test fun explicitSaveUsesActualQueuePayloadAndEncodedSearch() = runBlocking {
        val requests = mutableListOf<Response>()
        val api = BackendApi(Connection("https://backend.example", "test-token")) { url ->
            Response(url, json = if (URL(url).path == "/api/v1/search") """{"items":[],"next_page_token":null}""" else """{"id":"q1","title":"Video","status":"queued"}""").also { requests.add(it) }
        }
        api.add("https://media.example/movie.mp4")
        val payload = org.json.JSONObject(requests[0].body.toString("UTF-8"))
        assertEquals("POST", requests[0].requestMethod)
        assertTrue(payload.getBoolean("download_requested"))
        assertFalse(payload.has("permission_confirmed"))
        api.browse("a & b", "p+1")
        assertEquals("https://backend.example/api/v1/search?q=a%20%26%20b&page_token=p%2B1", requests[1].url.toString())
    }

    @Test fun redirectAndAuthFailuresAreSanitized() = runBlocking {
        for (code in listOf(302, 401, 403, 503)) {
            val api = BackendApi(Connection("https://backend.example", "secret")) { Response(it, code, "secret signed url must never be shown") }
            try { api.queue(); fail("Expected failure") } catch (e: ApiFailure) {
                assertEquals(code, e.status)
                assertFalse(e.message.orEmpty().contains("secret"))
            }
        }
    }

    @Test fun playlistPagesEncodeOpaqueIdsAndSaveToTheChosenPlaylist() = runBlocking {
        val requests = mutableListOf<Response>()
        val api = BackendApi(Connection("https://backend.example", "test-token")) { url ->
            val json = if (URL(url).path == "/api/v1/playlists")
                """{"items":[{"id":"PL ID","title":"Clips","item_count":2}],"next_page_token":"next+"}"""
            else """{"items":[]}"""
            Response(url, json = json).also(requests::add)
        }
        val page = api.accountPlaylists("token+1")
        assertEquals("Clips", page.items.single().title)
        assertEquals(2, page.items.single().count)
        assertEquals("next+", page.next)
        assertTrue(requests.last().url.toString().endsWith("playlists?page_token=token%2B1"))
        api.playlistVideos(page.items.single().id, "more?")
        assertTrue(requests.last().url.toString().endsWith("playlists/PL%20ID/items?page_token=more%3F"))
        api.saveToPlaylist("PL ID", "Abc_123-456")
        assertEquals("POST", requests.last().requestMethod)
        assertTrue(requests.last().url.toString().endsWith("playlists/PL%20ID/items"))
        assertEquals("Abc_123-456", org.json.JSONObject(requests.last().body.toString("UTF-8")).getString("video_id"))
    }

    @Test fun unauthorizedYouTubeAndBackendTokensHaveDistinctRecoveryPaths() = runBlocking {
        suspend fun rejected(path: String, challenge: String?): ApiFailure {
            val api = BackendApi(Connection("https://backend.example", "private-token")) {
                Response(it, 401, authChallenge = challenge)
            }
            return try {
                api.request(path)
                throw AssertionError("Expected the request to fail")
            } catch (e: ApiFailure) { e }
        }
        assertTrue(rejected("/api/v1/playlists", null).googleUnauthorized)
        assertTrue(rejected("/api/v1/channels/UC123/subscription", null).message.orEmpty().contains("YouTube"))
        assertFalse(rejected("/api/v1/playlists", "Bearer").googleUnauthorized)
        assertFalse(rejected("/api/v1/playlists", "bearer realm=HikaTube").googleUnauthorized)
        assertFalse(rejected("/api/v1/queue", null).googleUnauthorized)
        assertFalse(rejected("/api/v1/config", null).googleUnauthorized)
    }

    @Test fun readinessFailureDoesNotSendCredentialsOrContinueToConfig() = runBlocking {
        val requests = mutableListOf<Response>()
        val api = BackendApi(Connection("https://backend.example", "test-token")) { url ->
            Response(url, if (url.endsWith("/readyz")) 503 else 200, """{"status":"ok"}""").also { requests.add(it) }
        }
        try { api.test(); fail("Expected readiness failure") } catch (e: ApiFailure) { assertEquals(503, e.status) }
        assertEquals(2, requests.size)
        assertTrue(requests.all { it.getRequestProperty("Authorization") == null })
    }

    @Test fun reorderingAndPlaybackUseExactBackendFieldsAndOriginalTimestamp() = runBlocking {
        val requests = mutableListOf<Response>()
        val api = BackendApi(Connection("https://backend.example", "test-token")) { url ->
            Response(url, json = if (url.endsWith("/order")) """{"items":[]}""" else """{"id":"q1","title":"Video","status":"ready"}""").also { requests.add(it) }
        }
        api.reorder(listOf("q2", "q1"))
        assertEquals("PUT", requests[0].requestMethod)
        assertEquals("q2", org.json.JSONObject(requests[0].body.toString("UTF-8")).getJSONArray("ordered_ids").getString(0))
        api.playback("q1", "started", 1_700_000_000_000L)
        val event = org.json.JSONObject(requests[1].body.toString("UTF-8"))
        assertEquals("started", event.getString("event"))
        assertEquals("2023-11-14T22:13:20Z", event.getString("occurred_at"))
    }
}
