package app.hikatube.hiketune

import android.accounts.Account
import android.app.Activity
import android.content.Context
import android.os.SystemClock
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.foundation.layout.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.ClearTokenRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Tasks
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.util.concurrent.TimeUnit

private const val READ = "https://www.googleapis.com/auth/youtube.readonly"
private const val WRITE = "https://www.googleapis.com/auth/youtube.force-ssl"

private fun googleScopes(write: Boolean): List<Scope> {
    val scopes = mutableListOf(Scope("openid"), Scope("https://www.googleapis.com/auth/userinfo.email"), Scope(READ))
    if (write) scopes.add(Scope(WRITE))
    return scopes
}

private fun requestFor(name: String?, write: Boolean): AuthorizationRequest =
    AuthorizationRequest.builder().setRequestedScopes(googleScopes(write)).apply {
        name?.let { setAccount(Account(it, "com.google")) }
    }.build()

/** Short-lived access tokens are kept in memory, scoped to this backend and selected account. */
class YouTubeSession(private val context: Context, name: String?) {
    @Volatile var accountName: String? = name
        private set
    private var closed = false
    private var identityRevision = 0L
    private var tokenRevision = 0L
    private var access: String? = null
    private var issuedAt = 0L
    private var canWrite = false

    @Synchronized fun accept(name: String, token: String, write: Boolean) {
        check(!closed)
        if (accountName != name) identityRevision++
        tokenRevision++
        accountName = name
        access = token
        issuedAt = SystemClock.elapsedRealtime()
        canWrite = write
    }

    @Synchronized fun clear() {
        identityRevision++
        tokenRevision++
        accountName = null
        access = null
        canWrite = false
    }

    @Synchronized fun close() { closed = true; clear() }

    @Synchronized internal fun revision() = identityRevision

    @Synchronized internal fun requireCurrent(expected: Long) {
        require(!closed && expected == identityRevision) { "Your account or connection changed. Try again." }
    }

    internal fun reject(expected: Long, rejected: String) {
        synchronized(this) {
            if (closed || expected != identityRevision || access != rejected) return
            access = null
            tokenRevision++
        }
        // GIS maintains its own token cache. Clear the rejected token before a manual retry.
        runCatching {
            val request = ClearTokenRequest.builder().setToken(rejected).build()
            Tasks.await(Identity.getAuthorizationClient(context).clearToken(request), 5, TimeUnit.SECONDS)
        }
    }

    internal fun token(expected: Long): String? {
        val name: String
        val write: Boolean
        val issuedRevision: Long
        synchronized(this) {
            requireCurrent(expected)
            issuedRevision = tokenRevision
            name = accountName ?: return null
            if (access != null && SystemClock.elapsedRealtime() - issuedAt < 40 * 60_000L) return access
            write = canWrite
        }
        val result = try {
            Tasks.await(Identity.getAuthorizationClient(context).authorize(requestFor(name, write)), 25, TimeUnit.SECONDS)
        } catch (_: Exception) {
            throw IllegalArgumentException("Google access expired. Reconnect your YouTube account in Connection.")
        }
        val token = result.accessToken
        synchronized(this) {
            requireCurrent(expected)
            // A concurrent read refresh must not overwrite an incremental write grant.
            if (tokenRevision != issuedRevision) {
                return requireNotNull(access) { "YouTube access changed. Retry the request." }
            }
            require(!result.hasResolution() && token != null && READ in result.grantedScopes &&
                (!write || WRITE in result.grantedScopes)) { "Reconnect your YouTube account in Connection." }
            accept(name, token, WRITE in result.grantedScopes)
            return token
        }
    }
}

internal val LocalYouTubeAuthorization = staticCompositionLocalOf<(Boolean, () -> Unit) -> Unit> {
    error("Account authorization is unavailable")
}

private class PendingConsent(val session: YouTubeSession, val generation: Int, val write: Boolean, val onSuccess: () -> Unit)

@Composable
internal fun YouTubeAuthorization(model: HikeTuneModel, content: @Composable () -> Unit) {
    val context = LocalContext.current
    val client = remember(context) { Identity.getAuthorizationClient(context) }
    var pending by remember { mutableStateOf<PendingConsent?>(null) }

    val scope = rememberCoroutineScope()
    fun finish(result: AuthorizationResult, consent: PendingConsent) {
        if (model.googleSession !== consent.session || model.accountGeneration != consent.generation) { pending = null; return }
        val token = result.accessToken
        if (token.isNullOrBlank() || READ !in result.grantedScopes ||
            (consent.write && WRITE !in result.grantedScopes)) {
            pending = null
            model.notice("Google did not grant the requested YouTube access.")
            return
        }
        scope.launch {
            try {
                // GIS returns the grant. Google's UserInfo endpoint identifies its selected account.
                val name = withContext(Dispatchers.IO) {
                    val c = secureConnection("https://openidconnect.googleapis.com/v1/userinfo")
                    try {
                        c.setRequestProperty("Authorization", "Bearer $token")
                        require(c.responseCode == 200)
                        JSONObject(String(c.inputStream.use { it.readNBytesCompat(32_768) }, Charsets.UTF_8))
                            .getString("email").also { require(it.isNotBlank()) }
                    } finally { c.disconnect() }
                }
                if (pending !== consent || model.googleSession !== consent.session || model.accountGeneration != consent.generation) return@launch
                if (consent.session.accountName != null && consent.session.accountName != name) {
                    model.notice("The Google account changed. Sign out and choose the account again.")
                } else {
                    model.acceptGoogle(consent.session, name, token, WRITE in result.grantedScopes)
                    consent.onSuccess()
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { model.notice("Google could not confirm the account. Reconnect and try again.") }
            finally { if (pending === consent) pending = null }
        }
    }
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { result ->
        val consent = pending ?: return@rememberLauncherForActivityResult
        if (result.resultCode == Activity.RESULT_OK && consent.session === model.googleSession) {
            try { finish(client.getAuthorizationResultFromIntent(result.data), consent) }
            catch (_: Exception) { pending = null; model.notice("Google sign-in could not finish. Try again in Connection.") }
        } else pending = null
    }
    val authorize: (Boolean, () -> Unit) -> Unit = { write, action ->
        val session = model.googleSession
        if (model.config == null || session == null) model.notice("Save and test your backend connection first.")
        else if (pending == null) {
            val consent = PendingConsent(session, model.accountGeneration, write, action)
            pending = consent
            client.authorize(requestFor(session.accountName, write)).addOnSuccessListener { result ->
                if (pending === consent && model.googleSession === session) {
                    val resolution = result.pendingIntent
                    if (result.hasResolution() && resolution != null)
                        launcher.launch(IntentSenderRequest.Builder(resolution).build())
                    else finish(result, consent)
                } else if (pending === consent) pending = null
            }.addOnFailureListener {
                if (pending === consent) {
                    pending = null
                    model.notice("Google sign-in is unavailable. Check Google Play services and the Google account on this device.")
                }
            }
        }
    }
    DisposableEffect(Unit) { onDispose { pending = null } }
    CompositionLocalProvider(LocalYouTubeAuthorization provides authorize, content = content)
}

@Composable
internal fun YouTubeAccountSettings(model: HikeTuneModel) {
    val authorize = LocalYouTubeAuthorization.current
    val context = LocalContext.current
    val name = model.googleSession?.accountName
    var revoke by remember { mutableStateOf(false) }
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text("YouTube account", style = MaterialTheme.typography.titleMedium)
        if (model.googleSignedIn && name != null) {
            Text(name)
            TextButton(onClick = model::signOutGoogle) { Text("Sign out") }
            TextButton(onClick = { revoke = true }) { Text("Disconnect Google account") }
        } else Text("Connect to browse subscriptions and playlists.")
        OutlinedButton(onClick = { authorize(false) { model.testConnection() } }) {
            Text(if (model.googleSignedIn) "Reconnect YouTube" else "Sign in with Google")
        }
    }
    if (revoke && name != null) AlertDialog(onDismissRequest = { revoke = false },
        title = { Text("Disconnect YouTube?") }, text = { Text("Revoke HikaTube’s Google permissions for $name.") },
        confirmButton = { TextButton(onClick = {
            revoke = false
            val session = model.googleSession
            val generation = model.accountGeneration
            val request = RevokeAccessRequest.builder().setAccount(Account(name, "com.google"))
                .setScopes(googleScopes(write = true)).build()
            Identity.getAuthorizationClient(context).revokeAccess(request)
                .addOnSuccessListener {
                    if (model.googleSession === session && model.accountGeneration == generation && session?.accountName == name)
                        model.signOutGoogle()
                }
                .addOnFailureListener {
                    if (model.googleSession === session && model.accountGeneration == generation)
                        model.notice("Google could not revoke access. Check the connection and retry.")
                }
        }) { Text("Disconnect") } },
        dismissButton = { TextButton(onClick = { revoke = false }) { Text("Cancel") } })
}
