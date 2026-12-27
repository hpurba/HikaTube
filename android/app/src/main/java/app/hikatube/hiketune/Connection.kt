package app.hikatube.hiketune

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Deliberately has no token-bearing toString(), equals(), or serialization helper. */
class Connection(val origin: String, val token: String)

/** AES-GCM ciphertext only, outside backups; key never leaves Android Keystore. */
class CredentialStore(context: Context) {
    private val file = AtomicFile(File(context.noBackupFilesDir, "connection.enc"))
    private val aad = "app.hikatube.hiketune.connection.v1".toByteArray()
    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey("hiketune.backend.v1", null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder("hiketune.backend.v1", KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).build())
        }.generateKey()
    }

    fun read(): Connection? {
        if (!file.baseFile.exists() && !File(file.baseFile.path + ".bak").exists()) return null
        try {
            val bytes = file.readFully()
            require(bytes.size in 29..32_768)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0, 12))); updateAAD(aad)
            }
            val json = JSONObject(String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8))
            return Connection(UrlPolicy.origin(json.getString("origin")), json.getString("token"))
        } catch (_: Exception) { throw IllegalStateException("Secure settings could not be opened. Enter the backend URL and token again.") }
    }

    fun save(connection: Connection) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key()); updateAAD(aad) }
        val json = JSONObject().put("origin", connection.origin).put("token", connection.token).toString().toByteArray()
        val bytes = cipher.iv + cipher.doFinal(json)
        val out = file.startWrite()
        try { out.write(bytes); file.finishWrite(out) } catch (e: Exception) { file.failWrite(out); throw e }
    }

    fun clear() { file.delete() }
}
