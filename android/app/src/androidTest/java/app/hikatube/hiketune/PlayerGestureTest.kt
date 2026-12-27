package app.hikatube.hiketune

import android.net.Uri
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performTouchInput
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/** Exercises the production touch surface with a real decoder and a synthetic 40-second clip. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlayerGestureTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private lateinit var player: ExoPlayer
    private lateinit var clip: File

    @After fun cleanUp() {
        if (::player.isInitialized) compose.runOnUiThread { player.release() }
        if (::clip.isInitialized) clip.delete()
    }

    @Test fun spatialTapsControlPlayingAndPausedVideoWithoutAimingAtButtons() {
        clip = File.createTempFile("gesture-", ".mp4", compose.activity.cacheDir)
        InstrumentationRegistry.getInstrumentation().context.assets.open("gesture-test.mp4").use { source ->
            clip.outputStream().use { source.copyTo(it) }
        }
        val rendered = AtomicBoolean()
        val toggles = mutableListOf<Boolean>()
        val seeks = mutableListOf<Long>()
        compose.runOnUiThread {
            player = ExoPlayer.Builder(compose.activity)
                .setSeekForwardIncrementMs(10_000).setSeekBackIncrementMs(10_000).build()
            player.addListener(object : Player.Listener {
                override fun onPositionDiscontinuity(oldPosition: Player.PositionInfo, newPosition: Player.PositionInfo, reason: Int) {
                    if (reason == Player.DISCONTINUITY_REASON_SEEK) seeks += newPosition.positionMs - oldPosition.positionMs
                }
                override fun onRenderedFirstFrame() { rendered.set(true) }
                override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) { toggles += playWhenReady }
            })
            player.setMediaItem(MediaItem.fromUri(Uri.fromFile(clip)), 14_000)
            player.prepare()
        }
        compose.setContent { WatchVideoSurface(player, Modifier.fillMaxSize()) }
        compose.waitUntil(15_000) { rendered.get() }
        val video = compose.onNodeWithTag("video-gestures")

        // A hand ray can drift across the center between pinches.
        video.performTouchInput {
            click(Offset(width * .48f, height * .6f))
            advanceEventTime(105)
            click(Offset(width * .58f, height * .42f))
        }
        compose.runOnIdle {
            assertEquals(24_000, player.currentPosition, 200)
            assertFalse(player.playWhenReady)
            assertTrue("Double tap toggled pause/play", toggles.isEmpty())
        }

        video.performTouchInput { click(Offset(width * .93f, height * .12f)) }
        compose.waitUntil(5_000) { compose.runOnUiThread { player.isPlaying } }
        video.performTouchInput {
            click(Offset(width * .12f, height * .7f))
            advanceEventTime(120)
            click(Offset(width * .4f, height * .3f))
        }
        compose.runOnIdle {
            // Playback continues while instrumentation schedules taps. Measure the seek itself.
            assertEquals(2, seeks.size)
            assertEquals(10_000, seeks.first(), 100)
            assertEquals(-10_000, seeks.last(), 100)
            assertTrue(player.playWhenReady)
            assertEquals(listOf(true), toggles)
        }
        video.performTouchInput { click(Offset(width * .04f, height * .1f)) }
        compose.waitUntil(5_000) { compose.runOnUiThread { !player.playWhenReady } }
        compose.runOnIdle { assertEquals(listOf(true, false), toggles) }
    }

    private fun assertEquals(expected: Long, actual: Long, tolerance: Long) {
        assertTrue("Expected $expected ms ± $tolerance ms, got $actual ms", kotlin.math.abs(actual - expected) <= tolerance)
    }
}
