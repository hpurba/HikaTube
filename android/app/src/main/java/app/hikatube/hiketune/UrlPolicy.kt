package app.hikatube.hiketune

import java.net.URI

object UrlPolicy {
    fun origin(raw: String): String {
        val uri = try { URI(raw.trim()) } catch (_: Exception) { throw IllegalArgumentException("Enter a complete HTTPS backend origin.") }
        require(uri.scheme.equals("https", true) && !uri.host.isNullOrBlank() &&
            uri.rawUserInfo == null && uri.rawQuery == null && uri.rawFragment == null &&
            (uri.rawPath.isNullOrEmpty() || uri.rawPath == "/") &&
            (uri.port == -1 || uri.port in 1..65535)) {
            "Use an HTTPS origin with no login, path, query or fragment."
        }
        return URI("https", null, uri.host.lowercase(), if (uri.port == 443) -1 else uri.port, null, null, null).toASCIIString()
    }

    fun https(raw: String): URI {
        val uri = try { URI(raw) } catch (_: Exception) { throw IllegalArgumentException("Invalid secure URL.") }
        require(uri.scheme == "https" && !uri.host.isNullOrBlank() && uri.rawUserInfo == null && uri.rawFragment == null) { "A secure URL is required." }
        return uri
    }

    fun ticket(raw: String, backendOrigin: String, id: String, expiresAt: String, now: Long = System.currentTimeMillis()): String =
        signedMedia(raw, backendOrigin, "/api/v1/queue/${segment(id)}/stream", expiresAt, now)

    internal fun signedMedia(raw: String, backendOrigin: String, expectedPath: String, expiresAt: String,
                             now: Long = System.currentTimeMillis()): String {
        val uri = https(raw)
        require(origin("https://${uri.rawAuthority}") == backendOrigin &&
            uri.rawPath == expectedPath &&
            Retention.parse(expiresAt)?.let { it > now + 5_000 } == true) {
            "The backend returned an invalid, expired or different-origin media link. Check its public base URL."
        }
        val fields = uri.rawQuery.orEmpty().split('&').map { it.substringBefore('=') to it.substringAfter('=', "") }
        require(fields.map { it.first }.sorted() == listOf("expires", "signature")) { "Invalid signed media link." }
        val query = fields.toMap()
        require(query["signature"]?.matches(Regex("[0-9a-f]{64}")) == true &&
            query["expires"]?.toLongOrNull()?.let { seconds ->
                seconds == java.time.Instant.parse(expiresAt).epochSecond && seconds > now / 1000 + 5
            } == true) { "Invalid signed media link." }
        return raw
    }

    fun segment(value: String): String = java.net.URLEncoder.encode(value, "UTF-8").replace("+", "%20")
}
