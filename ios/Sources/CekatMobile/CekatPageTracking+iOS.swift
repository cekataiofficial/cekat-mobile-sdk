#if os(iOS)
import Foundation
import UIKit
import SwiftUI
import ObjectiveC.runtime

/// UIKit fallback tracking. The filter receives a controller and may return a stable,
/// non-sensitive route name, or nil to suppress it. Set before initialization.
@MainActor public enum CekatAutomaticPageTracking {
    public static var pageName: (UIViewController) -> String? = { controller in
        guard Bundle(for: type(of: controller)) == Bundle.main,
              !(controller is UINavigationController), !(controller is UITabBarController),
              !(controller is UIPageViewController), !(controller is UISplitViewController),
              !isHostingController(controller) else { return nil }
        return String(describing: type(of: controller))
    }
    private static weak var client: CekatPushClient?
    private static var installed = false
    private static let visible = NSMapTable<UIWindow, UIViewController>.weakToWeakObjects()

    private static func isHostingController(_ controller: UIViewController) -> Bool {
        var cls: AnyClass? = type(of: controller)
        while let current = cls {
            if String(reflecting: current).contains("UIHostingController") { return true }
            cls = class_getSuperclass(current)
        }
        return false
    }

    static func resetVisibility() { visible.removeAllObjects() }

    static func install(_ client: CekatPushClient) {
        self.client = client
        if !installed,
           let original = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.viewDidAppear(_:))),
           let replacement = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.cekat_viewDidAppear(_:))) {
            installed = true
            method_exchangeImplementations(original, replacement)
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            where scene.activationState == .foregroundActive {
            for window in scene.windows where !window.isHidden {
                if let root = window.rootViewController { appeared(topController(root)) }
            }
        }
    }

    private static func topController(_ controller: UIViewController) -> UIViewController {
        if let presented = controller.presentedViewController { return topController(presented) }
        if let navigation = controller as? UINavigationController, let child = navigation.visibleViewController { return topController(child) }
        if let tabs = controller as? UITabBarController, let child = tabs.selectedViewController { return topController(child) }
        return controller
    }

    static func appeared(_ controller: UIViewController) {
        guard let window = controller.viewIfLoaded?.window, !window.isHidden,
              window.windowScene?.activationState == .foregroundActive,
              controller.presentedViewController == nil,
              let name = pageName(controller), let client else { return }
        guard visible.object(forKey: window) !== controller else { return }
        visible.setObject(controller, forKey: window)
        Task { await client.trackAutomaticPage(name) }
    }
}

extension UIViewController {
    @objc fileprivate func cekat_viewDidAppear(_ animated: Bool) {
        cekat_viewDidAppear(animated)
        CekatAutomaticPageTracking.appeared(self)
    }
}

/// Call routeChanged with a stable route template whenever SwiftUI navigation changes.
@MainActor public final class CekatSwiftUINavigator {
    private let client: CekatPushClient
    private var lastPage: String?
    public init(client: CekatPushClient) { self.client = client }
    public func routeChanged(_ pageName: String) async throws {
        await client.setFrameworkNavigationActive(active: true)
        guard pageName != lastPage else { return }
        try await client.trackPage(pageName)
        lastPage = pageName
    }
    public func stop() async {
        lastPage = nil
        await client.setFrameworkNavigationActive(active: false)
    }
}

public extension View {
    /// Attach once to the navigation root. Route must be a stable template, not an identifier.
    func cekatTrackNavigation<Route: Equatable>(_ route: Route, navigator: CekatSwiftUINavigator,
                                                pageName: @escaping (Route) -> String) -> some View {
        onAppear { Task { try? await navigator.routeChanged(pageName(route)) } }
            .onChange(of: route) { value in Task { try? await navigator.routeChanged(pageName(value)) } }
            .onDisappear { Task { await navigator.stop() } }
    }
}
#endif
