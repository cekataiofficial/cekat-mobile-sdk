package ai.cekat.mobile

import android.app.Activity
import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import java.lang.ref.WeakReference

/** Records only the currently resumed Activity, so late SDK initialization can report its page. */
internal object CekatActivityTracker : Application.ActivityLifecycleCallbacks {
    @Volatile private var resumed = WeakReference<Activity>(null)
    fun current(): Activity? = resumed.get()
    override fun onActivityResumed(activity: Activity) {
        if (activity !is CekatNotificationPermissionActivity) resumed = WeakReference(activity)
    }
    override fun onActivityPaused(activity: Activity) { if (resumed.get() === activity) resumed = WeakReference(null) }
    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
    override fun onActivityStarted(activity: Activity) = Unit
    override fun onActivityStopped(activity: Activity) = Unit
    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
    override fun onActivityDestroyed(activity: Activity) { if (resumed.get() === activity) resumed = WeakReference(null) }
}

/** Installs the in-memory lifecycle observer without starting collection or network access. */
class CekatActivityTrackerProvider : ContentProvider() {
    override fun onCreate(): Boolean {
        (context?.applicationContext as? Application)?.registerActivityLifecycleCallbacks(CekatActivityTracker)
        return true
    }
    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
