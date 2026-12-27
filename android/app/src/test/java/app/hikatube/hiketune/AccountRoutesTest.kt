package app.hikatube.hiketune

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AccountRoutesTest {
    @Test fun providerTokensAreRestrictedToCatalogAndAccountRequests() {
        for (path in listOf("recommendations", "feed?source=subscriptions", "playlists/pl/items",
            "channels/uc/subscription", "videos/v/comments", "experimental/youtube/subscriptions")) {
            assertTrue(path, usesYouTubeAccount("/api/v1/$path"))
        }
        for (path in listOf("/healthz", "/readyz", "/api/v1/queue", "/api/v1/queue/q/stream-url",
            "/api/v1/queue/q/playback", "/api/v1/videos/v/preview", "/api/v1/previews/v/stream")) {
            assertFalse(path, usesYouTubeAccount(path))
        }
    }
}
