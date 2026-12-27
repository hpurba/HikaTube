package app.hikatube.hiketune

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.IBinder
import android.os.Looper

/** Keeps user-started playback alive while the picture is hidden or the device is locked. */
class PlaybackService : Service() {
    companion object {
        private const val CHANNEL = "playback"
        private const val NOTIFICATION = 21
        private var service: PlaybackService? = null
        private var starting = false
        internal val canContinue get() = starting || service != null

        internal fun update(context: Context, playback: SystemPlayback) {
            if (SystemPlayback.current !== playback) return
            service?.let { it.display(playback); return }
            if (playback.ongoing && !starting) {
                starting = true
                try { context.startForegroundService(Intent(context, PlaybackService::class.java)) }
                catch (_: IllegalStateException) { starting = false }
            }
        }

        internal fun clear(context: Context) {
            val ending = service
            service = null
            ending?.stopForeground(STOP_FOREGROUND_REMOVE)
            ending?.stopSelf()
            context.getSystemService(NotificationManager::class.java).cancel(NOTIFICATION)
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val leaveForeground = Runnable {
        if (SystemPlayback.current?.ongoing != true) {
            stopForeground(STOP_FOREGROUND_DETACH)
            stopSelf()
        }
    }

    override fun onCreate() {
        super.onCreate()
        service = this
        starting = false
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Playback", NotificationManager.IMPORTANCE_LOW))
        // Honor startForegroundService even if playback closed while Android was starting the service.
        startForeground(NOTIFICATION, notification(SystemPlayback.current))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        service = this
        starting = false
        val playback = SystemPlayback.current
        if (playback == null) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf(startId)
            return START_NOT_STICKY
        }
        when (intent?.action) {
            "play" -> playback.transport.play()
            "pause" -> playback.transport.pause()
            "rewind" -> playback.transport.rewind()
            "forward" -> playback.transport.fastForward()
        }
        display(playback)
        return START_NOT_STICKY
    }

    private fun display(playback: SystemPlayback) {
        handler.removeCallbacks(leaveForeground)
        startForeground(NOTIFICATION, notification(playback))
        if (!playback.ongoing) handler.postDelayed(leaveForeground, 60_000)
    }

    private fun notification(playback: SystemPlayback?): Notification {
        val reopen = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val builder = Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(playback?.title ?: "HikaTube")
            .setContentIntent(PendingIntent.getActivity(this, 0, reopen, PendingIntent.FLAG_IMMUTABLE))
            .setCategory(Notification.CATEGORY_TRANSPORT)
            .setShowWhen(false).setOnlyAlertOnce(true).setOngoing(playback?.ongoing == true)
        if (playback != null) {
            fun action(name: String, label: String, icon: Int) {
                val intent = Intent(this, PlaybackService::class.java).setAction(name)
                val pending = PendingIntent.getForegroundService(this, 0, intent, PendingIntent.FLAG_IMMUTABLE)
                builder.addAction(Notification.Action.Builder(android.graphics.drawable.Icon.createWithResource(this, icon), label, pending).build())
            }
            action("rewind", "Rewind 10 seconds", android.R.drawable.ic_media_rew)
            if (playback.ongoing) action("pause", "Pause", android.R.drawable.ic_media_pause)
            else action("play", "Play", android.R.drawable.ic_media_play)
            action("forward", "Forward 10 seconds", android.R.drawable.ic_media_ff)
            builder.setStyle(Notification.MediaStyle().setMediaSession(playback.token).setShowActionsInCompactView(0, 1, 2))
        }
        return builder.build()
    }

    override fun onBind(intent: Intent?): IBinder? = null
    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        if (service === this) service = null
        super.onDestroy()
    }
}
