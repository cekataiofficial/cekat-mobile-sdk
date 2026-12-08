package ai.cekat.flutter

import android.app.Activity
import android.content.Intent
import ai.cekat.mobile.bridge.CekatPushAdapter
import ai.cekat.mobile.bridge.CekatPushAdapterException
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.PluginRegistry
import kotlinx.coroutines.*
import java.util.UUID

class CekatMobilePlugin : FlutterPlugin, ActivityAware, CekatHostApi, PluginRegistry.NewIntentListener {
    private lateinit var adapter: CekatPushAdapter
    private var events: CekatFlutterApi? = null
    private var scope: CoroutineScope? = null
    private var activityBinding: ActivityPluginBinding? = null
    private val owner = "flutter-${UUID.randomUUID()}"
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        adapter = CekatPushAdapter.getInstance(binding.applicationContext)
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        events = CekatFlutterApi(binding.binaryMessenger)
        CekatHostApi.setUp(binding.binaryMessenger, this)
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        adapter.detach(owner)
        CekatHostApi.setUp(binding.binaryMessenger, null)
        events = null
        scope?.cancel()
        scope = null
    }
    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addOnNewIntentListener(this)
        adapter.handleLaunchIntent(binding.activity.intent)
    }
    override fun onDetachedFromActivityForConfigChanges() = detachActivity()
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivity() = detachActivity()
    private fun detachActivity() { activityBinding?.removeOnNewIntentListener(this); activityBinding = null }
    override fun onNewIntent(intent: Intent): Boolean { adapter.handleLaunchIntent(intent); return false }
    override fun invoke(command: String, arguments: Map<String, Any?>, callback: (Result<Map<String, Any?>>) -> Unit) {
        val currentScope = scope
        if (currentScope == null) { callback(Result.failure(FlutterError("bridge_unavailable", "Flutter engine is detached", null))); return }
        currentScope.launch {
            try {
                val result: Map<String, Any?> = when (command) {
                    "attach" -> { adapter.attach(owner) { event -> scope?.launch { events?.onEvent(event) { } } }; emptyMap() }
                    "detach" -> { adapter.detach(owner); emptyMap() }
                    "initialize" -> adapter.initialize(arguments)
                    "getState" -> adapter.getState()
                    "identify" -> adapter.identify(arguments)
                    "identifyVerified" -> adapter.identifyVerified(arguments["identityIdentifier"] as String)
                    "logout" -> adapter.logout()
                    "unregister" -> adapter.unregister()
                    "refresh" -> adapter.refresh()
                    "setPreferences" -> adapter.setPreferences(arguments)
                    "reportAction" -> { adapter.reportAction(arguments); emptyMap() }
                    "trackEvent" -> { adapter.trackEvent(arguments["eventName"] as String, (arguments["properties"] as Map<*, *>).entries.associate { (key, value) -> (key as String) to (value as String) }); emptyMap() }
                    "trackPage" -> { adapter.trackPage(arguments["pageName"] as String); emptyMap() }
                    "setAnalyticsEnabled" -> { adapter.setAnalyticsEnabled(arguments["enabled"] as Boolean); emptyMap() }
                    "setAttributionEnabled" -> { adapter.setAttributionEnabled(arguments["enabled"] as Boolean); emptyMap() }
                    "setFrameworkNavigationActive" -> { adapter.setFrameworkNavigationActive(arguments["active"] as Boolean); emptyMap() }
                    "requestNotificationPermission" -> mapOf("permission" to adapter.requestNotificationPermission(activityBinding?.activity ?: throw FlutterError("activity_unavailable", "A foreground Activity is required", null)))
                    "resolveIdentityRequest" -> { adapter.resolveIdentityRequest(arguments["requestId"] as String, arguments["generation"] as String, arguments["token"] as String?, arguments["error"] as Boolean); emptyMap() }
                    else -> throw FlutterError("unknown_command", "Unknown Cekat command", null)
                }
                callback(Result.success(result))
            } catch (error: CancellationException) { callback(Result.failure(FlutterError("bridge_detached", "Flutter engine detached", null))) }
            catch (error: CekatPushAdapterException) { callback(Result.failure(FlutterError(error.code, error.message, null))) }
            catch (error: FlutterError) { callback(Result.failure(error)) }
            catch (_: Throwable) { callback(Result.failure(FlutterError("invalid_argument", "Invalid Cekat bridge argument", null))) }
        }
    }
}
