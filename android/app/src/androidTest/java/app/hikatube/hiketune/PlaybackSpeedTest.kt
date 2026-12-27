package app.hikatube.hiketune

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.media3.exoplayer.ExoPlayer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlaybackSpeedTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private lateinit var player: ExoPlayer

    @After fun release() {
        if (::player.isInitialized) compose.runOnUiThread { player.release() }
    }

    @Test fun visibilityButtonStaysInTheLowerRightOfTheVideo() {
        compose.runOnUiThread { player = ExoPlayer.Builder(compose.activity).build() }
        compose.setContent {
            val model: HikeTuneModel = viewModel()
            Box(Modifier.fillMaxSize()) {
                if (model.fullscreen) PlaybackPanel(model, player)
                else Box(Modifier.width(400.dp)) { PlaybackPanel(model, player) }
            }
        }

        val hide = compose.onNodeWithText("Hide controls")
        val restore = compose.onNodeWithText("Controls")
        fun checkCornerAndToggle() {
            hide.assertIsDisplayed()
            val picture = compose.onNodeWithTag("video-gestures").fetchSemanticsNode().boundsInRoot
            val button = hide.fetchSemanticsNode().boundsInRoot
            val tolerance = with(compose.density) { 50.dp.toPx() }
            assertTrue("Button must be at the right edge", picture.right - button.right in 0f..tolerance)
            assertTrue("Button must be at the bottom edge", picture.bottom - button.bottom in 0f..tolerance)

            hide.performClick()
            compose.onNodeWithText("Options").assertDoesNotExist()
            restore.assertIsDisplayed().performClick()
            compose.onNodeWithText("Options").assertIsDisplayed()
            compose.runOnIdle { assertFalse(player.playWhenReady) }
        }
        checkCornerAndToggle()
        compose.onNodeWithText("Full screen").assertIsDisplayed().performClick()
        restore.assertIsDisplayed().performClick()
        checkCornerAndToggle()
    }

    @Test fun inlineControlsCanBeReachedInAShortViewport() {
        compose.runOnUiThread { player = ExoPlayer.Builder(compose.activity).build() }
        lateinit var scroll: LazyListState
        compose.setContent {
            val model: HikeTuneModel = viewModel()
            scroll = rememberLazyListState()
            Box(Modifier.fillMaxSize()) {
                LazyColumn(Modifier.height(220.dp), state = scroll) {
                    item { PlaybackPanel(model, player) }
                }
            }
        }

        compose.runOnIdle {
            val distance = with(compose.density) { 1000.dp.toPx() }
            assertTrue(scroll.dispatchRawDelta(distance) > 0f)
        }
        compose.onNodeWithText("2×").assertIsDisplayed().performClick()
        compose.onNodeWithText("Options").assertIsDisplayed().performClick()
        compose.onNodeWithText("Playback speed · 2.0×").assertIsDisplayed()
    }

    @Test fun shortcutsAndFineSpeedMenuFollowThePlayer() {
        compose.runOnUiThread { player = ExoPlayer.Builder(compose.activity).build() }
        compose.setContent { PlaybackControls(viewModel(), player) }

        val normal = compose.onNodeWithText("1×")
        val double = compose.onNodeWithText("2×")
        normal.assertIsDisplayed().assertIsSelected()
        double.assertIsDisplayed().assertIsNotSelected().performClick()
        double.assertIsSelected()
        compose.runOnIdle {
            assertEquals(2f, player.playbackParameters.speed, 0f)
            assertFalse(player.playWhenReady)
        }

        compose.onNodeWithText("Options").performClick()
        compose.onNodeWithText("Playback speed · 2.0×").performClick()
        compose.onNodeWithText("1.25×").performScrollTo().performClick()
        normal.assertIsNotSelected()
        double.assertIsNotSelected()
        compose.runOnIdle { assertEquals(1.25f, player.playbackParameters.speed, 0f) }

        normal.performClick().assertIsSelected()
        compose.runOnIdle {
            assertEquals(1f, player.playbackParameters.speed, 0f)
            // A session controller can change the speed while playback is paused.
            player.setPlaybackSpeed(2f)
        }
        normal.assertIsNotSelected()
        double.assertIsSelected()
    }
}
