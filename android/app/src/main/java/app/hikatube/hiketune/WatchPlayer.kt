@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package app.hikatube.hiketune

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaRouter2
import android.os.Build
import android.provider.Settings
import android.view.KeyEvent
import android.view.View
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.AbsoluteAlignment
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import java.util.Locale

internal tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}

private fun active(player: Player) = player.playWhenReady && player.playbackState != Player.STATE_ENDED

private fun toggle(player: Player): String {
    if (active(player)) {
        player.pause()
        return "Paused"
    }
    if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
    player.play()
    return "Playing"
}

private fun clock(ms: Long): String {
    val sec = ms.coerceAtLeast(0) / 1000
    return if (sec >= 3600) String.format(Locale.ROOT, "%d:%02d:%02d", sec / 3600, sec / 60 % 60, sec % 60)
        else String.format(Locale.ROOT, "%d:%02d", sec / 60, sec % 60)
}

private fun skip(player: Player, forward: Boolean): String {
    if (!player.isCurrentMediaItemSeekable) return "Seeking unavailable"
    if (forward) player.seekForward() else player.seekBack()
    return (if (forward) "+10 s" else "−10 s") + "   " + clock(player.currentPosition)
}

@Composable
private fun playingState(player: Player): Boolean {
    var playing by remember(player) { mutableStateOf(active(player)) }
    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onEvents(source: Player, events: Player.Events) { playing = active(source) }
        }
        player.addListener(listener)
        onDispose { player.removeListener(listener) }
    }
    return playing
}

/** One detector owns the entire picture so hand jitter across the center cannot fire two single taps. */
@Composable
internal fun WatchVideoSurface(player: Player, modifier: Modifier = Modifier, interactive: Boolean = true) {
    val activity = LocalContext.current.findActivity() as? MainActivity
    val surfaceId = remember(player, interactive) { Any() }
    DisposableEffect(activity, player, surfaceId) {
        val listener = object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) { activity?.refreshPicture() }
        }
        player.addListener(listener)
        onDispose {
            player.removeListener(listener)
            activity?.pictureSource(surfaceId, null)
        }
    }
    var feedback by remember(player) { mutableStateOf("") }
    var feedbackVersion by remember(player) { mutableIntStateOf(0) }
    fun notify(text: String) { feedback = text; feedbackVersion++ }
    LaunchedEffect(feedbackVersion) { if (feedbackVersion > 0) { delay(1000); feedback = "" } }
    Box(modifier.background(Color.Black).onGloballyPositioned { coordinates ->
        if (interactive && activity != null) {
            val bounds = coordinates.boundsInWindow()
            activity.pictureSource(surfaceId, android.graphics.Rect(bounds.left.toInt(), bounds.top.toInt(),
                bounds.right.toInt(), bounds.bottom.toInt()).takeUnless { it.isEmpty })
        }
    }, contentAlignment = Alignment.Center) {
        // Bind only after the previous host releases its surface when moving into or out of fullscreen.
        AndroidView(
            factory = { context -> PlayerView(context).apply {
                useController = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                isFocusable = false
                setShowBuffering(PlayerView.SHOW_BUFFERING_WHEN_PLAYING)
                setEnableComposeSurfaceSyncWorkaround(true)
            } },
            update = { it.player = player }, onReset = null, onRelease = { it.player = null },
            modifier = Modifier.fillMaxSize()
        )
        if (interactive) {
            Box(Modifier.fillMaxSize().testTag("video-gestures").semantics {
                contentDescription = "Video playback"
                onClick("Play or pause") { notify(toggle(player)); true }
                customActions = listOf(
                    CustomAccessibilityAction("Rewind 10 seconds") { notify(skip(player, false)); true },
                    CustomAccessibilityAction("Forward 10 seconds") { notify(skip(player, true)); true }
                )
            }.onKeyEvent {
                val key = it.nativeKeyEvent
                when (key.keyCode) {
                    KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_SPACE, KeyEvent.KEYCODE_DPAD_CENTER,
                    KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                        if (key.action == KeyEvent.ACTION_UP) notify(toggle(player))
                        true
                    }
                    KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_MEDIA_REWIND,
                    KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> {
                        if (key.action == KeyEvent.ACTION_UP) notify(skip(player,
                            key.keyCode == KeyEvent.KEYCODE_DPAD_RIGHT || key.keyCode == KeyEvent.KEYCODE_MEDIA_FAST_FORWARD))
                        true
                    }
                    else -> false
                }
            }.focusable().pointerInput(player) {
                detectTapGestures(
                    onTap = { notify(toggle(player)) },
                    onDoubleTap = { position -> notify(skip(player, position.x >= size.width / 2f)) }
                )
            })
            if (feedback.isNotBlank()) Text(feedback,
                Modifier.background(Color.Black.copy(alpha = 0.82f), RoundedCornerShape(20.dp)).padding(horizontal = 18.dp, vertical = 9.dp),
                color = Color.White, style = MaterialTheme.typography.titleMedium)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun PlaybackControls(model: HikeTuneModel, player: Player) {
    val playing = playingState(player)
    var position by remember(player) { mutableLongStateOf(player.currentPosition) }
    var duration by remember(player) { mutableLongStateOf(player.duration) }
    var seekable by remember(player) { mutableStateOf(player.isCurrentMediaItemSeekable) }
    var dragging by remember(player) { mutableStateOf<Float?>(null) }
    LaunchedEffect(player) {
        while (true) {
            position = player.currentPosition
            duration = player.duration
            seekable = player.isCurrentMediaItemSeekable
            delay(250)
        }
    }
    Column(Modifier.fillMaxWidth()) {
        if (duration > 0) Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(clock(dragging?.let { (it * duration).toLong() } ?: position), style = MaterialTheme.typography.labelLarge)
            Slider(value = dragging ?: (position.toDouble() / duration).toFloat().coerceIn(0f, 1f),
                onValueChange = { dragging = it }, onValueChangeFinished = {
                    dragging?.let { player.seekTo((duration * it).toLong()) }
                    dragging = null
                }, enabled = seekable, modifier = Modifier.weight(1f).padding(horizontal = 10.dp).heightIn(min = 52.dp)
                    .semantics { contentDescription = "Playback position" })
            Text(clock(duration), style = MaterialTheme.typography.labelLarge)
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            OutlinedButton(onClick = { skip(player, false) }, enabled = seekable, modifier = Modifier.heightIn(min = 56.dp)) { Text("−10 s") }
            Button(onClick = { toggle(player) }, modifier = Modifier.heightIn(min = 56.dp)) { Text(if (playing) "Pause" else "Play") }
            OutlinedButton(onClick = { skip(player, true) }, enabled = seekable, modifier = Modifier.heightIn(min = 56.dp)) { Text("+10 s") }
            OutlinedButton(onClick = { model.fullscreen = !model.fullscreen }, modifier = Modifier.heightIn(min = 56.dp)) {
                Text(if (model.fullscreen) "Exit full screen" else "Full screen")
            }
            PlaybackSpeedAndOptions(model, player)
        }
        if (!model.fullscreen) Text("Tap anywhere to play or pause. Double-tap the left or right half to skip 10 seconds.",
            Modifier.padding(top = 8.dp), style = MaterialTheme.typography.bodySmall)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun PlaybackSpeedAndOptions(model: HikeTuneModel, player: Player) {
    val activity = LocalContext.current.findActivity() as? MainActivity
    var speed by remember(player) { mutableFloatStateOf(player.playbackParameters.speed) }
    var options by remember(player) { mutableStateOf(false) }
    var changingSpeed by remember(player) { mutableStateOf(false) }
    DisposableEffect(player) {
        val listener = object : Player.Listener {
            override fun onPlaybackParametersChanged(playbackParameters: PlaybackParameters) {
                speed = playbackParameters.speed
            }
        }
        player.addListener(listener)
        onDispose { player.removeListener(listener) }
    }

    // Keep the shortcuts beside Options when the transport controls wrap on smaller panels.
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        for (rate in 1..2) {
            val current = speed == rate.toFloat()
            val colors = if (current) ButtonDefaults.filledTonalButtonColors() else ButtonDefaults.outlinedButtonColors()
            OutlinedButton(
                onClick = { player.setPlaybackSpeed(rate.toFloat()) },
                modifier = Modifier.heightIn(min = 56.dp).semantics { selected = current },
                colors = colors
            ) { Text("${rate}×") }
        }
        Box {
            OutlinedButton(onClick = { options = true }, modifier = Modifier.heightIn(min = 56.dp)) { Text("Options") }
            DropdownMenu(expanded = options, onDismissRequest = { options = false }) {
                DropdownMenuItem(text = { Text("Playback speed · ${speed}×") },
                    onClick = { options = false; changingSpeed = true })
                if (model.hasNext) {
                    DropdownMenuItem(text = { Text("Play next video") }, enabled = !model.advancing,
                        onClick = { options = false; model.playNext() })
                    DropdownMenuItem(text = { Text("Autoplay next · " + if (model.autoplayNext) "On" else "Off") },
                        onClick = { model.autoplayNext = !model.autoplayNext; options = false })
                }
                if (activity != null) DropdownMenuItem(text = { Text("Audio output") }, onClick = {
                    options = false
                    val shown = Build.VERSION.SDK_INT >= 34 && MediaRouter2.getInstance(activity).showSystemOutputSwitcher()
                    if (!shown) {
                        val action = if (Build.VERSION.SDK_INT >= 29) Settings.Panel.ACTION_VOLUME else Settings.ACTION_SOUND_SETTINGS
                        try { activity.startActivity(Intent(action)) } catch (_: android.content.ActivityNotFoundException) {
                            Toast.makeText(activity, "Manage audio output in device settings.", Toast.LENGTH_SHORT).show()
                        }
                    }
                })
                if (activity?.packageManager?.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) == true) {
                    DropdownMenuItem(text = { Text("Picture-in-picture") }, onClick = {
                        options = false
                        if (!activity.enterVideoPicture()) Toast.makeText(activity, "Picture-in-picture is unavailable.", Toast.LENGTH_SHORT).show()
                    })
                }
            }
            DropdownMenu(expanded = changingSpeed, onDismissRequest = { changingSpeed = false }) {
                (2..20).forEach { step ->
                    val rate = step / 4f
                    DropdownMenuItem(text = { Text("${rate}×") }, onClick = { player.setPlaybackSpeed(rate); changingSpeed = false })
                }
            }
        }
    }
}

@Composable
internal fun PlaybackPanel(model: HikeTuneModel, player: Player) {
    val fullscreen = model.fullscreen
    var controlsVisible by rememberSaveable(fullscreen, model.watch?.item?.id) { mutableStateOf(!fullscreen) }
    val viewport = if (fullscreen) Modifier.fillMaxSize()
        else Modifier.fillMaxWidth().heightIn(max = 420.dp).aspectRatio(16f / 9f)
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Box(viewport) {
            WatchVideoSurface(player, Modifier.fillMaxSize())
            val safeEdges = if (fullscreen) Modifier.navigationBarsPadding() else Modifier
            Column(
                Modifier.align(AbsoluteAlignment.BottomRight).then(safeEdges).padding(8.dp),
                horizontalAlignment = AbsoluteAlignment.Right,
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                if (fullscreen && controlsVisible) {
                    Surface(modifier = Modifier.weight(1f, fill = false), color = Color(0xF0202228), shape = RoundedCornerShape(16.dp)) {
                        Box(Modifier.verticalScroll(rememberScrollState()).padding(12.dp)) { PlaybackControls(model, player) }
                    }
                }
                FilledTonalButton(onClick = { controlsVisible = !controlsVisible }, modifier = Modifier.heightIn(min = 56.dp)) {
                    Text(if (controlsVisible) "Hide controls" else "Controls")
                }
            }
        }
        if (!fullscreen && controlsVisible) PlaybackControls(model, player)
    }
}

@Composable
internal fun ExpandedPlayback(model: HikeTuneModel, picture: Boolean) {
    val activity = LocalContext.current.findActivity()
    DisposableEffect(activity, picture) {
        val controller = activity?.let { WindowCompat.getInsetsController(it.window, it.window.decorView) }
        if (!picture) {
            controller?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller?.hide(WindowInsetsCompat.Type.systemBars())
        }
        onDispose { if (!picture) controller?.show(WindowInsetsCompat.Type.systemBars()) }
    }
    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        val player = model.player
        if (player != null) {
            if (picture) WatchVideoSurface(player, Modifier.fillMaxSize(), interactive = false)
            else PlaybackPanel(model, player)
        } else if (!picture) Column(horizontalAlignment = Alignment.CenterHorizontally) {
            if (model.playerLoading) CircularProgressIndicator()
            model.playerError?.let { Text(it, color = Color.White) }
            TextButton(onClick = { model.fullscreen = false }) { Text("Back to video") }
        }
    }
}

@Composable
internal fun CompactPlayback(model: HikeTuneModel) {
    val current = model.watch ?: return
    val player = model.player
    Surface(tonalElevation = 8.dp) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(current.item.title, Modifier.weight(1f).clickable(onClickLabel = "Expand video", onClick = model::expandWatch)
                .padding(12.dp), maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleSmall)
            if (player != null) {
                val playing = playingState(player)
                TextButton(onClick = { toggle(player) }, modifier = Modifier.heightIn(min = 56.dp)) { Text(if (playing) "Pause" else "Play") }
            }
            TextButton(onClick = model::closeWatch, modifier = Modifier.heightIn(min = 56.dp)) { Text("Close") }
        }
    }
}
