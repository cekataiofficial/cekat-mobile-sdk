package ai.cekat.expo.push

import ai.cekat.mobile.bridge.CekatPushAdapter
import ai.cekat.mobile.bridge.CekatPushAdapterException
import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.functions.Coroutine
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class CekatPushModule : Module() {
  private var ownerId: String? = null
  private var attachedAdapter: CekatPushAdapter? = null
  private val adapter: CekatPushAdapter
    get() = CekatPushAdapter.getInstance(requireNotNull(appContext.reactContext) { "cekat_runtime_unavailable" })

  private suspend fun <T> bridge(block: suspend () -> T): T = try {
    block()
  } catch (error: CekatPushAdapterException) {
    throw CodedException(error.code, "Cekat push bridge: ${error.code}", null)
  }

  override fun definition() = ModuleDefinition {
    Name("CekatPush")
    Events("onPushEvent")

    AsyncFunction("attach") Coroutine { owner: String -> bridge {
      withContext(Dispatchers.Main.immediate) {
        val generation = adapter.attach(owner) { event -> sendEvent("onPushEvent", event) }
        ownerId = owner
        attachedAdapter = adapter
        generation
      }
    } }
    AsyncFunction("detach") Coroutine { owner: String -> bridge {
      withContext(Dispatchers.Main.immediate) {
        adapter.detach(owner)
        if (ownerId == owner) { ownerId = null; attachedAdapter = null }
      }
    } }
    AsyncFunction("initialize") Coroutine { configuration: Map<String, Any?> -> bridge { adapter.initialize(configuration) } }
    AsyncFunction("identify") Coroutine { identity: Map<String, Any?> -> bridge { adapter.identify(identity) } }
    AsyncFunction("identifyVerified") Coroutine { identityIdentifier: String -> bridge { adapter.identifyVerified(identityIdentifier) } }
    AsyncFunction("logout") Coroutine { -> bridge { adapter.logout() } }
    AsyncFunction("unregister") Coroutine { -> bridge { adapter.unregister() } }
    AsyncFunction("refresh") Coroutine { -> bridge { adapter.refresh() } }
    AsyncFunction("getState") Coroutine { -> bridge { adapter.getState() } }
    AsyncFunction("setPreferences") Coroutine { categories: Map<String, Boolean> -> bridge { adapter.setPreferences(categories) } }
    AsyncFunction("reportAction") Coroutine { metadata: Map<String, String> -> bridge { adapter.reportAction(metadata) } }
    AsyncFunction("trackEvent") Coroutine { eventName: String, properties: Map<String, String> -> bridge { adapter.trackEvent(eventName, properties) } }
    AsyncFunction("trackPage") Coroutine { pageName: String -> bridge { adapter.trackPage(pageName) } }
    AsyncFunction("setAnalyticsEnabled") Coroutine { enabled: Boolean -> bridge { adapter.setAnalyticsEnabled(enabled) } }
    AsyncFunction("setAttributionEnabled") Coroutine { enabled: Boolean -> bridge { adapter.setAttributionEnabled(enabled) } }
    AsyncFunction("setFrameworkNavigationActive") Coroutine { active: Boolean -> bridge { adapter.setFrameworkNavigationActive(active) } }
    AsyncFunction("requestNotificationPermission") Coroutine { -> bridge {
      adapter.requestNotificationPermission(requireNotNull(appContext.currentActivity) { "cekat_activity_unavailable" })
    } }
    AsyncFunction("resolveIdentityRequest") Coroutine { requestId: String, generation: String, token: String?, error: Boolean -> bridge {
      adapter.resolveIdentityRequest(requestId, generation, token, error)
    } }
    OnDestroy {
      ownerId?.let { attachedAdapter?.detach(it) }
      ownerId = null
      attachedAdapter = null
    }
  }
}
