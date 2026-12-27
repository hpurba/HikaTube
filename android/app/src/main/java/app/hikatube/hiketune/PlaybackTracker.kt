package app.hikatube.hiketune

/** Actual timeline advancement arms retention; loading, buffering and seeks do not. */
class PlaybackTracker {
    private var previous: Triple<Long, Long, Boolean>? = null
    private var confirmed: Pair<Long, Long>? = null
    var started = false; private set
    private var finished = false
    fun jumped() { previous = null; confirmed = null }
    fun sample(position: Long, elapsed: Long, playing: Boolean, speed: Float = 1f): Boolean {
        val old = previous
        previous = Triple(position, elapsed, playing)
        if (old == null || !playing || !old.third) return false
        val dt = elapsed - old.second
        val advance = position - old.first
        if (dt !in 1..3000 || advance <= 20 || advance > dt * maxOf(1f, speed) + 500) {
            if (advance < 0 || advance > 500) confirmed = null
            return false
        }
        confirmed = position to elapsed
        if (started) return false
        started = true
        return true
    }
    fun ended(position: Long, duration: Long, elapsed: Long, speed: Float = 1f): Boolean {
        val last = confirmed ?: return false
        val dt = elapsed - last.second
        if (!started || finished || duration <= 0 || position < duration - 500 || dt !in 0..3000 ||
            position - last.first !in 0..(dt * maxOf(1f, speed) + 100).toLong()) return false
        finished = true
        return true
    }
}

/** Freeze the visible ready order when playback begins. Later downloads join the next session. */
internal object PlaybackOrder {
    fun after(current: String, ready: List<String>): List<String> {
        val ordered = ready.distinct()
        return ordered.drop(ordered.indexOf(current) + 1)
    }
}
