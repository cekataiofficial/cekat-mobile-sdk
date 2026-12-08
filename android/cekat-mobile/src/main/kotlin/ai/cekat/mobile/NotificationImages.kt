package ai.cekat.mobile

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Future
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * Single-image support for notifications the SDK builds itself (foreground pushes and data-only pushes).
 * Limits match the iOS service extension: HTTPS only, at most 10 MiB, and any failure keeps the text
 * notification and its tap unchanged.
 */
internal object NotificationImages {
    const val MAX_BYTES = 10L * 1024 * 1024
    const val MAX_URL_LENGTH = 1024
    const val MAX_REDIRECTS = 3
    const val MAX_DIMENSION = 1024
    const val DOWNLOAD_DEADLINE_MS = 8_000L
    /** How long a message handler waits for the image so the process stays alive to post it. */
    const val AWAIT_MS = 10_000L

    /** Replaced in tests; production downloads over HTTPS. */
    @Volatile internal var loader: (URL) -> Bitmap? = ::download

    private val executor = ThreadPoolExecutor(0, 2, 30, TimeUnit.SECONDS, ArrayBlockingQueue(16)) { task ->
        Thread(task, "cekat-notification-image").apply { isDaemon = true }
    }

    /**
     * The provider's `notification.image` (what FCM shows in the background) wins, otherwise the data
     * payload's `image_url` when `layout` is `image`, the same rule as the iOS extension.
     */
    fun imageUrl(providerImage: String?, data: Map<String, String>): URL? =
        providerImage?.let(::safeUrl) ?: data["image_url"]?.takeIf { data["layout"] == "image" }?.let(::safeUrl)

    fun safeUrl(value: String): URL? {
        if (value.length > MAX_URL_LENGTH) return null
        val url = try { URL(value) } catch (_: Exception) { return null }
        return url.takeIf { it.protocol.equals("https", ignoreCase = true) && !it.host.isNullOrEmpty() && it.userInfo == null }
    }

    /** Returns null when the task cannot be queued; the caller keeps the text notification. */
    fun load(url: URL, onLoaded: (Bitmap) -> Unit): Future<*>? = try {
        executor.submit {
            val bitmap = try { loader(url) } catch (_: Exception) { null }
            if (bitmap != null) onLoaded(bitmap)
        }
    } catch (_: java.util.concurrent.RejectedExecutionException) { null }

    fun await(task: Future<*>) {
        try { task.get(AWAIT_MS, TimeUnit.MILLISECONDS) }
        catch (_: InterruptedException) { task.cancel(true); Thread.currentThread().interrupt() }
        catch (_: Exception) { task.cancel(true) }
    }

    private fun download(start: URL): Bitmap? {
        val deadline = SystemClock.elapsedRealtime() + DOWNLOAD_DEADLINE_MS
        var url = start
        repeat(MAX_REDIRECTS + 1) {
            val connection = url.openConnection() as HttpURLConnection
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 5_000; connection.readTimeout = 5_000
                val status = connection.responseCode
                if (status in 300..399) {
                    // Each hop is re-validated, so a redirect cannot downgrade to HTTP.
                    val location = connection.getHeaderField("Location") ?: return null
                    url = safeUrl(try { URL(url, location).toString() } catch (_: Exception) { return null }) ?: return null
                    return@repeat
                }
                if (status != HttpURLConnection.HTTP_OK || connection.contentLengthLong > MAX_BYTES) return null
                val bytes = connection.inputStream.use { input ->
                    val out = ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val count = input.read(buffer)
                        if (SystemClock.elapsedRealtime() > deadline) return null
                        if (count < 0) break
                        if (out.size() + count > MAX_BYTES) return null
                        out.write(buffer, 0, count)
                    }
                    out.toByteArray()
                }
                return decode(bytes)
            } finally { connection.disconnect() }
        }
        return null
    }

    internal fun decode(bytes: ByteArray): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0 || bounds.outWidth > 32_768 || bounds.outHeight > 32_768) return null
        var sample = 1
        while (bounds.outWidth / sample > MAX_DIMENSION || bounds.outHeight / sample > MAX_DIMENSION) sample *= 2
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
    }
}
