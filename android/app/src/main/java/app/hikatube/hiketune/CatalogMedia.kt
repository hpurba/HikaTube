@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
package app.hikatube.hiketune

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.PowerManager
import android.provider.Settings
import android.util.LruCache
import android.view.TextureView
import androidx.compose.foundation.Image
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

private val thumbnails = object : LruCache<String, Bitmap>(12 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap) = value.allocationByteCount
}

@Composable
internal fun CatalogImage(url: String?, modifier: Modifier) {
    key(url) {
        val bitmap by produceState<Bitmap?>(initialValue = if (url == null) null else thumbnails.get(url), url) {
            if (url == null || value != null) return@produceState
            value = withContext(Dispatchers.IO) {
                try {
                    val c = secureConnection(url)
                    try {
                        if (c.responseCode != 200) return@withContext null
                        val bytes = c.inputStream.use { it.readNBytesCompat(3 * 1024 * 1024) }
                        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
                        if (opts.outWidth <= 0 || opts.outHeight <= 0) return@withContext null
                        opts.inJustDecodeBounds = false
                        while (opts.outWidth / opts.inSampleSize.coerceAtLeast(1) > 1024 ||
                            opts.outHeight / opts.inSampleSize.coerceAtLeast(1) > 1024) {
                            opts.inSampleSize = opts.inSampleSize.coerceAtLeast(1) * 2
                        }
                        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)?.also { thumbnails.put(url, it) }
                    } finally { c.disconnect() }
                } catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
            }
        }
        bitmap?.let { Image(it.asImageBitmap(), null, modifier, contentScale = ContentScale.Crop) }
    }
}

internal enum class PreviewMode(val label: String) { WIFI("Wi-Fi only"), ALWAYS("Always"), OFF("Off") }

@Composable
internal fun networkAllowsPreview(mode: PreviewMode): Boolean {
    val context = LocalContext.current.applicationContext
    val manager = remember(context) { context.getSystemService(ConnectivityManager::class.java) }
    fun allowed(): Boolean {
        if (mode == PreviewMode.OFF || context.getSystemService(PowerManager::class.java).isPowerSaveMode) return false
        if (Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f) return false
        val net = manager.getNetworkCapabilities(manager.activeNetwork) ?: return false
        if (manager.restrictBackgroundStatus == ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED) return false
        return net.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            (mode == PreviewMode.ALWAYS || net.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) && !manager.isActiveNetworkMetered)
    }
    var enabled by remember(context, mode) { mutableStateOf(false) }
    DisposableEffect(context, mode) {
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) { enabled = allowed() }
            override fun onLost(network: Network) { enabled = false }
        }
        val registered = runCatching {
            manager.registerDefaultNetworkCallback(callback, android.os.Handler(context.mainLooper))
            true
        }.getOrDefault(false)
        enabled = registered && runCatching { allowed() }.getOrDefault(false)
        onDispose { if (registered) manager.unregisterNetworkCallback(callback) }
    }
    return enabled
}

@Composable
internal fun MutedPreview(api: BackendApi, id: String, modifier: Modifier) {
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var engine by remember(api, id) { mutableStateOf<ExoPlayer?>(null) }
    var rendered by remember(api, id) { mutableStateOf(false) }
    LaunchedEffect(api, id, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            delay(850)
            var player: ExoPlayer? = null
            try {
                val ticket = api.preview(id)
                player = ExoPlayer.Builder(context).setMediaSourceFactory(DefaultMediaSourceFactory(SignedMediaSource.Factory())).build()
                player.volume = 0f
                player.repeatMode = Player.REPEAT_MODE_ONE
                player.addListener(object : Player.Listener {
                    override fun onRenderedFirstFrame() { rendered = true }
                    override fun onPlayerError(error: androidx.media3.common.PlaybackException) { rendered = false }
                })
                player.setMediaItem(MediaItem.fromUri(ticket))
                player.prepare()
                player.playWhenReady = true
                engine = player
                awaitCancellation()
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { /* Keep the static thumbnail when the provider cannot preview a video. */ }
            finally { engine = null; rendered = false; player?.release() }
        }
    }
    engine?.let { player ->
        AndroidView(factory = { TextureView(it).also(player::setVideoTextureView) },
            modifier = modifier, update = { it.alpha = if (rendered) 1f else 0f })
    }
}
