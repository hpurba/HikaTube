package app.hikatube.hiketune

import java.time.Instant

object Retention {
    const val START_WINDOW = 48 * 60 * 60 * 1000L
    const val FINISH_WINDOW = 60 * 60 * 1000L
    // Match backend db.record_playback; keep rejected observations unchanged for sync.
    fun localObservation(at: Long, createdAt: Long?, now: Long): Long =
        if (at > now + 5 * 60 * 1000L || (createdAt != null && at < createdAt - 5_000L)) now else at
    fun parse(value: String?): Long? = value?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() }
    fun deadline(start: Long?, finish: Long?, server: Long?): Long? = listOfNotNull(start?.plus(START_WINDOW), finish?.plus(FINISH_WINDOW), server).minOrNull()
    fun earliest(a: Long?, b: Long?): Long? = listOfNotNull(a, b).minOrNull()
}
