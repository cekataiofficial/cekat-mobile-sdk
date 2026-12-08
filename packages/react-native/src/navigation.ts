import type { PushSubscription } from './types';
import type { PushRuntime } from './runtime';

/** The navigation container ref's ready/state events and active leaf route. */
export interface ReactNavigationRef {
  isReady(): boolean;
  getCurrentRoute(): { key: string; name: string } | undefined;
  addListener(event: 'ready' | 'state', listener: () => void): () => void;
}
export interface NavigationTrackingOptions {
  /** Called for bridge errors; defaults to logging a sanitized message. */
  onError?: (error: unknown) => void;
}
export interface RouterState {
  index?: number;
  routes?: readonly { key?: string; name?: string; state?: RouterState }[];
}

/** @internal Extract only the active route identity, never route params or paths. */
export function activeRouteKey(state: RouterState | undefined): string | undefined {
  let current = state;
  const keys: string[] = [];
  while (current?.routes?.length) {
    const route = current.routes[current.index ?? 0];
    if (!route) break;
    const key = route.key ?? route.name;
    if (key) keys.push(key);
    current = route.state;
  }
  return keys.length ? JSON.stringify(keys) : undefined;
}

/** @internal Expo Router segments are file templates, never resolved URL parameters. */
export function routeTemplate(segments: readonly string[]): string {
  return `/${segments.join('/')}`;
}

export interface RouteVisit { key: string; template: string }

/** @internal Ignore state-only updates, but report a newly focused instance or template. */
export function routeChanged(previous: RouteVisit | undefined, key: string | undefined, template: string): RouteVisit | undefined {
  if (!key || (previous?.key === key && previous.template === template)) return undefined;
  return { key, template };
}

export const navigationError = (_error: unknown): void => { console.error('CekatPush: navigation tracking failed'); };

/** @internal Injected runtime keeps the observer independent of a native module in tests. */
export function observeReactNavigation(runtime: PushRuntime, ref: ReactNavigationRef, options: NavigationTrackingOptions = {}): PushSubscription {
  const onError = options.onError ?? navigationError;
  const suppression = runtime.acquireFrameworkNavigation(onError);
  let previousKey: string | undefined;
  let previousName: string | undefined;
  let removed = false;
  const update = () => {
    if (removed || !ref.isReady()) return;
    const route = ref.getCurrentRoute();
    if (!route || !route.name || (route.key === previousKey && route.name === previousName)) return;
    previousKey = route.key;
    previousName = route.name;
    // Route names are registered names, not params, paths, or deep-link URLs.
    void runtime.trackPage(route.name).catch(error => { try { onError(error); } catch { console.error('CekatPush: navigation error handler failed'); } });
  };
  const removeReady = ref.addListener('ready', update);
  const removeState = ref.addListener('state', update);
  update(); // Also supports attaching after NavigationContainer is already ready.
  return { remove: () => {
    if (removed) return;
    removed = true;
    removeReady();
    removeState();
    suppression.remove();
  } };
}

