package ai.cekat.mobile

import android.content.Context
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerStateListener
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine
import org.json.JSONObject

internal sealed interface ReferrerResult {
    data class Captured(val payload: JSONObject) : ReferrerResult
    data class Terminal(val status: String, val code: String) : ReferrerResult
    data object Retry : ReferrerResult
}

internal fun interface InstallReferrerSource { suspend fun capture(): ReferrerResult }

/** The Play response is forwarded verbatim; in particular Meta's encrypted data is not decoded. */
internal class PlayInstallReferrerSource(private val context: Context) : InstallReferrerSource {
    override suspend fun capture(): ReferrerResult = suspendCancellableCoroutine { continuation ->
        val client = InstallReferrerClient.newBuilder(context).build()
        val finished = AtomicBoolean(false)
        continuation.invokeOnCancellation { if (finished.compareAndSet(false, true)) client.endConnection() }
        fun finish(result: ReferrerResult) {
            if (!finished.compareAndSet(false, true)) return
            client.endConnection()
            if (continuation.isActive) continuation.resume(result)
        }
        try {
            client.startConnection(object : InstallReferrerStateListener {
                override fun onInstallReferrerSetupFinished(responseCode: Int) {
                    when (responseCode) {
                        InstallReferrerClient.InstallReferrerResponse.OK -> try {
                            val details = client.installReferrer
                            finish(ReferrerResult.Captured(JSONObject().put("referrer", details.installReferrer)
                                .put("referrer_click_timestamp_seconds", details.referrerClickTimestampSeconds)
                                .put("install_begin_timestamp_seconds", details.installBeginTimestampSeconds)))
                        } catch (_: Exception) { finish(ReferrerResult.Retry) }
                        InstallReferrerClient.InstallReferrerResponse.FEATURE_NOT_SUPPORTED ->
                            finish(ReferrerResult.Terminal("unavailable", "feature_not_supported"))
                        InstallReferrerClient.InstallReferrerResponse.DEVELOPER_ERROR ->
                            finish(ReferrerResult.Terminal("error", "developer_error"))
                        else -> finish(ReferrerResult.Retry)
                    }
                }
                override fun onInstallReferrerServiceDisconnected() { finish(ReferrerResult.Retry) }
            })
        } catch (_: Exception) { finish(ReferrerResult.Retry) }
    }
}
