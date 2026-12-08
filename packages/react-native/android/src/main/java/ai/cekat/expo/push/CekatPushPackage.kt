package ai.cekat.expo.push

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.util.Log
import ai.cekat.mobile.bridge.CekatPushAdapter
import ai.cekat.mobile.bridge.CekatPushAdapterException
import expo.modules.core.interfaces.ApplicationLifecycleListener
import expo.modules.core.interfaces.Package
import expo.modules.core.interfaces.ReactActivityLifecycleListener
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/** Autolinked by Expo; runs before JS exists and never closes the process client. */
class CekatPushPackage : Package {
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

  override fun createApplicationLifecycleListeners(context: Context): List<ApplicationLifecycleListener> =
    listOf(object : ApplicationLifecycleListener {
      override fun onCreate(application: Application) {
        scope.launch {
          try { CekatPushAdapter.getInstance(application).initializeFromResources() }
          catch (error: CekatPushAdapterException) { Log.e("CekatPush", "Native bootstrap failed: ${error.code}") }
        }
      }
    })

  override fun createReactActivityLifecycleListeners(activityContext: Context): List<ReactActivityLifecycleListener> {
    val adapter = CekatPushAdapter.getInstance(activityContext)
    return listOf(object : ReactActivityLifecycleListener {
      override fun onCreate(activity: Activity, savedInstanceState: Bundle?) {
        activity.intent?.let { adapter.handleLaunchIntent(it) }
      }
      override fun onNewIntent(intent: Intent?): Boolean {
        intent?.let { adapter.handleLaunchIntent(it) }
        return false
      }
      override fun onResume(activity: Activity) {
        scope.launch {
          try { adapter.refresh() }
          catch (error: CekatPushAdapterException) { Log.e("CekatPush", "Native refresh failed: ${error.code}") }
        }
      }
    })
  }
}
