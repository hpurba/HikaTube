package app.hikatube.hiketune

import org.junit.Assert.*
import org.junit.Test
import java.io.IOException

class MediaResponseTest {
    @Test fun correctPartialResponsesUseTheirValidatedLength() {
        assertEquals(100L, MediaResponse.length(206, 100, -1, "bytes 100-199/200", "100"))
        assertEquals(100L, MediaResponse.length(206, 100, -1, "bytes 100-199/200", null))
        assertEquals(50L, MediaResponse.length(206, 100, 50, "bytes 100-199/200", "100"))
        assertEquals(100L, MediaResponse.length(206, 100, 200, "bytes 100-199/200", "100"))
        assertEquals(10L, MediaResponse.length(206, 0, -1, "bytes 0-9/100", "10"))
    }

    @Test fun mismatchedStartsAreRejectedIncludingPositionZero() {
        assertThrows(IOException::class.java) { MediaResponse.length(206, 100, -1, "bytes 0-99/200", "100") }
        assertThrows(IOException::class.java) { MediaResponse.length(206, 0, -1, "bytes 100-199/200", "100") }
    }

    @Test fun missingMalformedAndInvalidRangesAreRejected() {
        for (range in listOf(null, "", "garbage", "bytes */200", "bytes 0-9/*", "items 0-9/100",
            "bytes 0-9/100 trailing", "bytes -1-9/100", "bytes 0-9/0", "bytes 0-9/9",
            "bytes 0-9223372036854775807/9223372036854775808")) {
            assertThrows(IOException::class.java) { MediaResponse.length(206, 0, -1, range, null) }
        }
        assertThrows(IOException::class.java) { MediaResponse.length(206, 10, -1, "bytes 10-9/100", null) }
    }

    @Test fun inconsistentOrMalformedContentLengthsAreRejected() {
        for (length in listOf("99", "101", "-1", "not a number", "", "9223372036854775808")) {
            assertThrows(IOException::class.java) { MediaResponse.length(206, 100, -1, "bytes 100-199/200", length) }
        }
    }

    @Test fun onlyFullResponsesAtPositionZeroAreSafe() {
        assertEquals(200L, MediaResponse.length(200, 0, -1, null, "200"))
        assertEquals(50L, MediaResponse.length(200, 0, 50, null, "200"))
        assertEquals(-1L, MediaResponse.length(200, 0, -1, null, null))
        assertThrows(IOException::class.java) { MediaResponse.length(200, 100, -1, null, "200") }
        for (status in listOf(204, 301, 302, 403, 416, 500)) {
            assertThrows(IOException::class.java) { MediaResponse.length(status, 0, -1, "bytes 0-9/100", "10") }
        }
    }
}
