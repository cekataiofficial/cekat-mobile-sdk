import { useEffect, useRef } from 'react';
import { CekatPush } from './index';
import { activeRouteKey, navigationError, routeChanged, routeTemplate, type NavigationTrackingOptions, type RouteVisit, type RouterState } from './navigation';

// This optional entry point is the only module which resolves expo-router.
interface RouterHooks {
  useSegments(): readonly string[];
  useRootNavigationState(): RouterState | undefined;
}


/** Call once in the root layout. Page names are file templates, not resolved URLs. */
export function useExpoRouterTracking(options: NavigationTrackingOptions = {}): void {
  const { useSegments, useRootNavigationState } = require('expo-router') as RouterHooks;
  const segments = useSegments();
  const state = useRootNavigationState();
  const routeKey = activeRouteKey(state);
  const template = routeTemplate(segments);
  const previous = useRef<RouteVisit | undefined>(undefined);
  const onError = useRef(options.onError ?? navigationError);
  onError.current = options.onError ?? navigationError;

  useEffect(() => {
    const subscription = CekatPush.acquireFrameworkNavigation(error => onError.current(error));
    return () => { subscription.remove(); };
  }, []);
  useEffect(() => {
    const next = routeChanged(previous.current, routeKey, template);
    if (!next) return;
    previous.current = next;
    void CekatPush.trackPage(template).catch(error => { try { onError.current(error); } catch { console.error('CekatPush: navigation error handler failed'); } });
  }, [routeKey, template]);
}
