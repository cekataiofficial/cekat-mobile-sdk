package ai.cekat.mobile

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** Nonexported proxy: the host's contextual call, never SDK initialization, presents the prompt. */
class CekatNotificationPermissionActivity : Activity() {
    private var requestId: String? = null
    private var resultDelivered = false
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        requestId = savedInstanceState?.getString("request_id") ?: intent.getStringExtra("request_id")
        if (requestId == null || !PermissionRequests.contains(requestId!!)) { finish(); return }
        if (Build.VERSION.SDK_INT < 33) { complete(PermissionResult.NOT_REQUIRED); return }
        if (savedInstanceState == null) requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
    }
    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("request_id", requestId)
        super.onSaveInstanceState(outState)
    }
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1) complete(if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
            PermissionResult.GRANTED else PermissionResult.DENIED)
    }
    private fun complete(result: PermissionResult) {
        resultDelivered = true
        requestId?.let { PermissionRequests.complete(it, result) }
        finish()
    }
    override fun onDestroy() {
        if (!isChangingConfigurations && !resultDelivered) requestId?.let { PermissionRequests.complete(it, PermissionResult.DENIED) }
        super.onDestroy()
    }
}

internal object PermissionRequests {
    private val requests = mutableMapOf<String, CompletableDeferred<PermissionResult>>()
    @Synchronized fun contains(id: String) = requests.containsKey(id)
    @Synchronized fun complete(id: String, result: PermissionResult) { requests.remove(id)?.complete(result) }
    suspend fun request(activity: Activity): PermissionResult {
        val id = UUID.randomUUID().toString()
        val result = CompletableDeferred<PermissionResult>()
        synchronized(this) { requests[id] = result }
        try {
            withContext(Dispatchers.Main.immediate) {
                check(!activity.isFinishing && !activity.isDestroyed) { "permission host Activity is not active" }
                activity.startActivity(Intent(activity, CekatNotificationPermissionActivity::class.java).putExtra("request_id", id))
            }
            return withTimeoutOrNull(120_000) { result.await() } ?: PermissionResult.DENIED
        } finally { synchronized(this) { requests.remove(id) } }
    }
}
