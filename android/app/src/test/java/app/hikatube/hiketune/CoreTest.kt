package app.hikatube.hiketune

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.time.Instant

class CoreTest {
    @Test fun originsAreCredentialSafe() {
        assertEquals("https://example.com", UrlPolicy.origin(" HTTPS://EXAMPLE.com:443/ "))
        assertEquals("https://example.com:8443", UrlPolicy.origin("https://example.com:8443"))
        listOf("http://example.com", "https://user:secret@example.com", "https://example.com/api", "https://example.com?token=x", "https://example.com#x", "https://example.com:0", "file:///tmp/video").forEach {
            assertThrows(IllegalArgumentException::class.java) { UrlPolicy.origin(it) }
        }
        assertEquals("a%2Fb%20%26%3F", UrlPolicy.segment("a/b &?"))
    }

    @Test fun ticketsRequireExactOriginPathAndFreshness() {
        val now = 1_700_000_000_000L
        val expiry = Instant.ofEpochMilli(now + 60_000).toString()
        val signature = "a".repeat(64)
        val url = "https://example.com/api/v1/queue/abc/stream?expires=1700000060&signature=$signature"
        assertEquals(url, UrlPolicy.ticket(url, "https://example.com", "abc", expiry, now))
        listOf(url.replace("example.com", "evil.example"), url.replace("/abc/", "/other/"), url + "&token=secret", url.replace("signature=$signature", "signature=$signature&signature=again"), url.replace("expires=1700000060", "expires=1"), url.replace("signature=$signature", "signature="), url.replace("https:", "http:"), url + "#fragment").forEach {
            assertThrows(IllegalArgumentException::class.java) { UrlPolicy.ticket(it, "https://example.com", "abc", expiry, now) }
        }
        assertThrows(IllegalArgumentException::class.java) { UrlPolicy.ticket(url, "https://example.com", "abc", Instant.ofEpochMilli(now + 1_000).toString(), now) }
    }

    @Test fun earliestRetentionWinsAcrossReplaysAndServerChanges() {
        assertNull(Retention.deadline(null, null, null))
        assertEquals(1_000L + Retention.START_WINDOW, Retention.deadline(1_000, null, null))
        assertEquals(2_000L + Retention.FINISH_WINDOW, Retention.deadline(1_000, 2_000, null))
        assertEquals(1_500L, Retention.deadline(1_000, 2_000, 1_500))
        assertEquals(100L, Retention.earliest(100, 200))
        assertEquals(100L, Retention.earliest(null, 100))
        assertEquals(0L, Retention.parse("1970-01-01T00:00:00Z"))
        assertNull(Retention.parse("not a timestamp"))
    }

    @Test fun rejectedObservationTimesUseLocalNowOnlyForRetention() {
        val now = 1_700_000_000_000L
        val created = now - 10_000
        assertEquals(now, Retention.localObservation(created - 5_001, created, now))
        assertEquals(created - 5_000, Retention.localObservation(created - 5_000, created, now))
        assertEquals(now, Retention.localObservation(now + 300_001, created, now))
        assertEquals(now + 300_000, Retention.localObservation(now + 300_000, created, now))
        // Delayed delivery is valid; there is no age limit measured from now.
        val old = now - Retention.START_WINDOW * 2
        assertEquals(old, Retention.localObservation(old, old - 1_000, now))
        assertEquals(now, Retention.localObservation(now + 300_001, null, now))
        val local = Retention.localObservation(created - Retention.START_WINDOW, created, now)
        assertEquals(now + 1_000, Retention.deadline(local, local, now + 1_000))
    }

    @Test fun seeksAndBufferingNeverArmPlaybackRetention() {
        val tracker = PlaybackTracker()
        assertFalse(tracker.sample(0, 0, false))
        assertFalse(tracker.sample(0, 500, true))
        assertFalse(tracker.sample(0, 1_000, true))
        tracker.jumped()
        assertFalse(tracker.sample(90_000, 1_500, true))
        assertFalse(tracker.ended(100_000, 100_000, 1_600))
        assertTrue(tracker.sample(90_500, 2_000, true))
        assertFalse(tracker.sample(91_000, 2_500, true))
        tracker.jumped()
        assertFalse(tracker.ended(100_000, 100_000, 3_000))
    }

    @Test fun naturalCompletionAndFastPlaybackReportOnce() {
        val tracker = PlaybackTracker()
        assertFalse(tracker.sample(0, 0, true, 5f))
        assertTrue(tracker.sample(2_500, 500, true, 5f))
        assertTrue(tracker.ended(3_000, 3_000, 600, 5f))
        assertFalse(tracker.ended(3_000, 3_000, 601, 5f))
    }

    @Test fun nextPlaybackUsesOnlyFollowingReadyItems() {
        val order = listOf("one", "two", "one", "three", "two")
        assertEquals(listOf("three"), PlaybackOrder.after("two", order))
        assertEquals(emptyList<String>(), PlaybackOrder.after("three", order))
        assertEquals(listOf("one", "two", "three"), PlaybackOrder.after("outside", order))
    }

    @Test fun finalRenderedIntervalHandlesShortClipsButNotASeekToEnd() {
        val tracker = PlaybackTracker()
        assertFalse(tracker.sample(0, 0, true))
        assertTrue(tracker.sample(100, 100, true))
        assertTrue(tracker.ended(100, 100, 100))
        val seek = PlaybackTracker()
        seek.sample(0, 0, true)
        seek.jumped()
        assertFalse(seek.sample(100, 100, true))
        assertFalse(seek.ended(100, 100, 100))
    }

    @Test fun actualBackendQueueAndNullableFieldsDecode() {
        val item = QueueItem.decode(JSONObject("""{"id":"q1","video_id":"local_abc","title":"Imported video","channel":null,"thumbnail_url":null,"status":"downloading","progress":0.42,"error":null,"overview":null,"first_started_at":null,"finished_at":null,"delete_after":null}"""))
        assertFalse(item.ready)
        assertNull(item.deadline)
        assertNull(item.channel)
        assertEquals(0.42, item.progress, 0.001)
        val ready = QueueItem.decode(JSONObject("""{"id":"q1","title":"Ready","status":"ready","progress":8,"created_at":"2025-12-31T00:00:00Z","first_started_at":"2026-01-01T00:00:00Z","delete_after":"2026-01-02T00:00:00Z"}"""))
        assertTrue(ready.ready)
        assertEquals(Retention.parse("2025-12-31T00:00:00Z"), ready.createdAt)
        assertNull(item.createdAt)
        assertEquals(1.0, ready.progress, 0.0)
        assertEquals(Retention.parse("2026-01-02T00:00:00Z"), ready.deadline)
    }

    @Test fun catalogCommentsAndCapabilitiesMatchBackendSchema() {
        val page = VideoPage.decode(JSONObject("""{"items":[{"id":"abcdefghijk","title":"Title","channel":"Channel","thumbnail_url":"https://i.ytimg.com/x","description":"Text"}],"next_page_token":"page2"}"""))
        assertEquals("Channel", page.items.single().channel)
        assertEquals("page2", page.next)
        val comment = Comment.decode(JSONObject("""{"id":"c1","author":"Author","text":"Plain text","like_count":2,"published_at":null}"""))
        assertEquals("Plain text", comment.text)
        val config = BackendConfig.decode(JSONObject("""{"capabilities":{"downloads":true,"youtube_browse":false,"overviews":true},"notices":["Spoilers"],"download_sources":{"allowed_hosts":["media.example.com"]}}"""))
        assertTrue(config.supports("downloads"))
        assertFalse(config.supports("youtube_browse"))
        assertFalse(config.supports("unknown_future_feature"))
        assertEquals(listOf("media.example.com"), config.hosts)
        assertEquals("Spoilers", config.notices.single())
    }
}
