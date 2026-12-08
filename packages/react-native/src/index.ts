import { requireNativeModule } from 'expo-modules-core';
import { PushRuntime, type NativePushModule } from './runtime';
import { observeReactNavigation, type NavigationTrackingOptions, type ReactNavigationRef } from './navigation';
import type { PushSubscription } from './types';

/** Requires a custom development/production build. Expo Go is not supported. */
export const CekatPush = new PushRuntime(requireNativeModule<NativePushModule>('CekatPush'));
export { CekatPushBridgeError } from './wire';
/** Attach once to a NavigationContainer ref; remove when the container is disposed. */
export function trackReactNavigation(ref: ReactNavigationRef, options?: NavigationTrackingOptions): PushSubscription {
  return observeReactNavigation(CekatPush, ref, options);
}
export type { ReactNavigationRef, NavigationTrackingOptions } from './navigation';
export type { PushConfiguration, PushIdentity, VerifiedIdentityProvider, PushState, PushError, NotificationPayload, NotificationOpen, NotificationPermission, PushSubscription } from './types';
