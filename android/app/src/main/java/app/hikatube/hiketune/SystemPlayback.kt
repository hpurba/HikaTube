package app.hikatube.hiketune

import android.content.Context
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import androidx.media3.common.Player

/** Android uses the same transport session for headset buttons and picture-in-picture controls. */
internal class SystemPlayback(
    private val context: Context,
    private val player: Player,
    val title: String,
    private val hasNext: Boolean,
    onNext: () -> Unit
) : Player.Listener {
    companion object {
        var current: SystemPlayback? = null
            private set
    }
    private val session = MediaSession(context, "HikaTube")
    val token get() = session.sessionToken
    val ongoing get() = player.playWhenReady && player.playbackState != Player.STATE_ENDED && player.playerError == null
    val transport get() = session.controller.transportControls

    init {
        session.setCallback(object : MediaSession.Callback() {
            override fun onPlay() {
                if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
                player.play()
            }
            override fun onPause() = player.pause()
            override fun onFastForward() = player.seekForward()
            override fun onRewind() = player.seekBack()
            override fun onSeekTo(pos: Long) = player.seekTo(pos)
            override fun onSkipToNext() = onNext()
        })
        current = this
        player.addListener(this)
        session.isActive = true
        updateMetadata()
        updateState()
    }

    override fun onEvents(player: Player, events: Player.Events) {
        if (events.contains(Player.EVENT_TIMELINE_CHANGED)) updateMetadata()
        updateState()
        if (events.containsAny(Player.EVENT_PLAY_WHEN_READY_CHANGED, Player.EVENT_PLAYBACK_STATE_CHANGED, Player.EVENT_PLAYER_ERROR))
            PlaybackService.update(context, this)
    }

    private fun updateMetadata() {
        val metadata = MediaMetadata.Builder().putString(MediaMetadata.METADATA_KEY_TITLE, title)
        if (player.duration > 0) metadata.putLong(MediaMetadata.METADATA_KEY_DURATION, player.duration)
        session.setMetadata(metadata.build())
    }

    private fun updateState() {
        val state = when {
            player.playerError != null -> PlaybackState.STATE_ERROR
            player.playbackState == Player.STATE_ENDED -> PlaybackState.STATE_STOPPED
            player.playbackState == Player.STATE_BUFFERING -> PlaybackState.STATE_BUFFERING
            player.isPlaying -> PlaybackState.STATE_PLAYING
            else -> PlaybackState.STATE_PAUSED
        }
        var actions = PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE
        if (player.isCurrentMediaItemSeekable) {
            actions = actions or PlaybackState.ACTION_FAST_FORWARD or PlaybackState.ACTION_REWIND or PlaybackState.ACTION_SEEK_TO
        }
        if (hasNext) actions = actions or PlaybackState.ACTION_SKIP_TO_NEXT
        session.setPlaybackState(PlaybackState.Builder().setActions(actions)
            .setState(state, player.currentPosition, if (player.isPlaying) player.playbackParameters.speed else 0f).build())
    }

    fun release() {
        if (current === this) current = null
        session.isActive = false
        player.removeListener(this)
        session.release()
    }
}
