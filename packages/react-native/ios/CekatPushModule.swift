import CekatMobile
import ExpoModulesCore
import Foundation

public final class CekatPushModule: Module {
  private var ownerId: String?
  private let ownerLock = NSLock()

  @MainActor
  private func complete(_ promise: Promise, operation: @escaping @MainActor () async throws -> Any?) {
    Task { @MainActor in
      do { promise.resolve(try await operation()) }
      catch {
        let code = (error as? CekatPushAdapterError)?.code ?? "bridge_operation_failed"
        promise.reject(code, "Cekat push bridge: \(code)")
      }
    }
  }

  public func definition() -> ModuleDefinition {
    Name("CekatPush")
    Events("onPushEvent")

    AsyncFunction("attach") { (owner: String) in
      try MainActor.assumeIsolated {
        let generation = try CekatPushAdapter.shared.attach(ownerId: owner) { [weak self] event in
          self?.sendEvent("onPushEvent", event)
        }
        self.ownerLock.withLock { self.ownerId = owner }
        return generation
      }
    }.runOnQueue(.main)
    AsyncFunction("detach") { (owner: String) in
      MainActor.assumeIsolated {
        CekatPushAdapter.shared.detach(ownerId: owner)
        self.ownerLock.withLock { if self.ownerId == owner { self.ownerId = nil } }
      }
    }.runOnQueue(.main)
    AsyncFunction("initialize") { (configuration: [String: Any], promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.initialize(configuration) } }
    }.runOnQueue(.main)
    AsyncFunction("identify") { (identity: [String: Any], promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.identify(identity) } }
    }.runOnQueue(.main)
    AsyncFunction("identifyVerified") { (identityIdentifier: String, promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.identifyVerified(identityIdentifier: identityIdentifier) } }
    }.runOnQueue(.main)
    AsyncFunction("logout") { (promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.logout() } }
    }.runOnQueue(.main)
    AsyncFunction("unregister") { (promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.unregister() } }
    }.runOnQueue(.main)
    AsyncFunction("refresh") { (promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.refresh() } }
    }.runOnQueue(.main)
    AsyncFunction("getState") { (promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.getState() } }
    }.runOnQueue(.main)
    AsyncFunction("setPreferences") { (categories: [String: Any], promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.setPreferences(categories) } }
    }.runOnQueue(.main)
    AsyncFunction("reportAction") { (metadata: [String: Any], promise: Promise) in
      MainActor.assumeIsolated {
        self.complete(promise) { try await CekatPushAdapter.shared.reportAction(metadata: metadata); return nil }
      }
    }.runOnQueue(.main)
    AsyncFunction("trackEvent") { (eventName: String, properties: [String: Any], promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.trackEvent(name: eventName, properties: properties); return nil } }
    }.runOnQueue(.main)
    AsyncFunction("trackPage") { (pageName: String, promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.trackPage(pageName: pageName); return nil } }
    }.runOnQueue(.main)
    AsyncFunction("setAnalyticsEnabled") { (enabled: Bool, promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.setAnalyticsEnabled(enabled); return nil } }
    }.runOnQueue(.main)
    AsyncFunction("setAttributionEnabled") { (enabled: Bool, promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.setAttributionEnabled(enabled); return nil } }
    }.runOnQueue(.main)
    AsyncFunction("setFrameworkNavigationActive") { (active: Bool, promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.setFrameworkNavigationActive(active: active); return nil } }
    }.runOnQueue(.main)
    AsyncFunction("requestNotificationPermission") { (promise: Promise) in
      MainActor.assumeIsolated { self.complete(promise) { try await CekatPushAdapter.shared.requestNotificationPermission() } }
    }.runOnQueue(.main)
    AsyncFunction("resolveIdentityRequest") { (requestId: String, generation: String, token: String?, error: Bool, promise: Promise) in
      MainActor.assumeIsolated {
        self.complete(promise) {
          try await CekatPushAdapter.shared.resolveIdentityRequest(requestId: requestId, generation: generation, token: token, error: error)
          return nil
        }
      }
    }.runOnQueue(.main)
    OnDestroy {
      let owner = self.ownerLock.withLock { () -> String? in
        defer { self.ownerId = nil }
        return self.ownerId
      }
      Task { @MainActor in
        if let owner { CekatPushAdapter.shared.detach(ownerId: owner) }
      }
    }
  }
}
