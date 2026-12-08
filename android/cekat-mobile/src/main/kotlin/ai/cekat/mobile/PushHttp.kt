package ai.cekat.mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.util.UUID
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import org.json.JSONObject

internal data class PushHttpResponse(val status: Int, val body: String)
internal class PushFailure(val pushError: PushError, val retryable: Boolean = false, val responseBody: String? = null) : Exception(pushError.code.name)
internal fun interface PushHttpTransport {
    suspend fun execute(method: String, url: String, headers: Map<String, String>, body: String?,
        isCurrent: () -> Boolean): PushHttpResponse
}
internal class UrlConnectionPushTransport : PushHttpTransport {
    override suspend fun execute(method: String, url: String, headers: Map<String, String>, body: String?,
        isCurrent: () -> Boolean): PushHttpResponse = suspendCancellableCoroutine { continuation ->
        val connectionRef = AtomicReference<HttpURLConnection?>()
        val worker = CoroutineScope(Dispatchers.IO).launch {
            try {
                currentCoroutineContext().ensureActive()
                if (!isCurrent()) throw CancellationException("identity changed")
                val connection = URI(url).toURL().openConnection() as HttpURLConnection
                connectionRef.set(connection)
                currentCoroutineContext().ensureActive()
                if (!isCurrent()) throw CancellationException("identity changed")
                connection.requestMethod = method
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 5_000
                connection.readTimeout = 5_000
                connection.setRequestProperty("Accept", "application/json")
                connection.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                headers.forEach { (key, value) -> connection.setRequestProperty(key, value) }
                if (body != null) {
                    connection.doOutput = true
                    val bytes = body.toByteArray(Charsets.UTF_8)
                    connection.setFixedLengthStreamingMode(bytes.size)
                    currentCoroutineContext().ensureActive()
                    if (!isCurrent()) throw CancellationException("identity changed")
                    connection.outputStream.use { it.write(bytes) }
                }
                currentCoroutineContext().ensureActive()
                if (!isCurrent()) throw CancellationException("identity changed")
                val status = connection.responseCode
                val input = if (status < 400) connection.inputStream else connection.errorStream
                val response = input?.use {
                    val bytes = ByteArrayOutputStream()
                    val buffer = ByteArray(4096)
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        if (!isCurrent()) throw CancellationException("identity changed")
                        val count = it.read(buffer)
                        if (count < 0) break
                        if (bytes.size() + count > 65_536) throw PushFailure(PushError(PushErrorCode.INVALID_RESPONSE, "http", status))
                        bytes.write(buffer, 0, count)
                    }
                    bytes.toString("UTF-8")
                } ?: ""
                val result = PushHttpResponse(status, response)
                currentCoroutineContext().ensureActive()
                continuation.resume(result)
            } catch (error: CancellationException) {
                continuation.cancel(error)
            } catch (error: IOException) {
                continuation.resumeWithException(PushFailure(PushError(PushErrorCode.NETWORK, "http"), retryable = true))
            } catch (error: Exception) {
                continuation.resumeWithException(error)
            } finally { connectionRef.getAndSet(null)?.disconnect() }
        }
        continuation.invokeOnCancellation {
            worker.cancel()
            connectionRef.getAndSet(null)?.let { connection ->
                CoroutineScope(Dispatchers.IO).launch { connection.disconnect() }
            }
        }
    }
}
internal fun apiRoot(config: PushClientConfiguration): String {
    val uri = URI(config.baseUrl)
    val path = (uri.rawPath ?: "").trimEnd('/')
    val versioned = if (path.substringAfterLast('/') == "v1") path else "$path/v1"
    return "${uri.scheme}://${uri.rawAuthority}$versioned/sdk/apps"
}
internal fun successData(response: PushHttpResponse, operation: String): JSONObject {
    try {
        val json = JSONObject(response.body)
        require(json.getBoolean("success"))
        return json.getJSONObject("data")
    } catch (_: Exception) { throw PushFailure(PushError(PushErrorCode.INVALID_RESPONSE, operation, response.status), responseBody = response.body) }
}
internal fun validUuid(value: String): String {
    require(value.matches(Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")))
    require(UUID.fromString(value) != UUID(0, 0))
    return value
}
internal fun responseCode(response: PushHttpResponse): String? = try {
    JSONObject(response.body).getJSONObject("data").getString("code")
} catch (_: Exception) { null }
internal fun isStalePreferenceFailure(error: PushFailure): Boolean =
    error.pushError.httpStatus == 409 && error.responseBody?.let {
        responseCode(PushHttpResponse(409, it)) == "stale_preference_version"
    } == true
internal fun httpFailure(status: Int, operation: String, responseBody: String): PushFailure = PushFailure(
    PushError(when (status) {
        401, 403 -> PushErrorCode.AUTHENTICATION
        409 -> PushErrorCode.CONFLICT
        else -> PushErrorCode.SERVER
    }, operation, status), retryable = status == 429 || status in 500..599, responseBody = responseBody,
)
