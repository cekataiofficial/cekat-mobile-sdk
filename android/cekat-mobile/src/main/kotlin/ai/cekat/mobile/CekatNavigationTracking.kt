package ai.cekat.mobile

import androidx.navigation.NavController
import java.io.Closeable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch

/**
 * Tracks stable AndroidX Navigation routes, including Navigation Compose routes. Attach on the
 * main thread and close when the NavController is no longer used. Arguments are never reported.
 */
fun PushClient.trackNavigation(controller: NavController, scope: CoroutineScope): Closeable {
    var lastRoute: String? = null
    val listener = NavController.OnDestinationChangedListener { _, destination, _ ->
        val route = destination.route ?: try {
            controller.context.resources.getResourceEntryName(destination.id)
        } catch (_: Exception) { null }
        if (!route.isNullOrBlank() && route != lastRoute) {
            lastRoute = route
            // Tracking is best-effort: an uninitialized client or an oversized route must not crash the host.
            scope.launch {
                try { trackPage(route) }
                catch (error: CancellationException) { throw error }
                catch (_: Exception) { }
            }
        }
    }
    scope.launch(start = CoroutineStart.UNDISPATCHED) { setFrameworkNavigationActive(true) }
    controller.addOnDestinationChangedListener(listener)
    return Closeable {
        controller.removeOnDestinationChangedListener(listener)
        scope.launch(start = CoroutineStart.UNDISPATCHED) { setFrameworkNavigationActive(false) }
    }
}
