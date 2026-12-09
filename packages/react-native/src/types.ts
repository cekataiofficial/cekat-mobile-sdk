export interface PushConfiguration {
  baseUrl: string;
  appKey: string;
  sdkKey: string;
  eventMetadataKeys?: readonly string[];
  /** Omit device ID, manufacturer, model and type from push registrations. Defaults to false. */
  disableTrackDeviceInfo?: boolean;
  /** Activity collection is enabled by default. Configure before native bootstrap. */
  analyticsEnabled?: boolean;
  /** Install attribution collection is enabled by default. Configure before native bootstrap. */
  attributionEnabled?: boolean;
  /** Native host screen tracking is enabled by default. Disable when a JS router owns page tracking. */
  automaticPageTrackingEnabled?: boolean;
  /**
   * Set false to use the SDK for event tracking only: no Firebase/APNs setup, notification icon or
   * notification handling is needed. Defaults to true. Turning it on later enrolls the same installation.
   */
  pushEnabled?: boolean;
  /** Android notification settings; used only when push is enabled. */
  android?: {
    smallNotificationIcon: string;
    launchActivityClassName?: string;
    channels?: readonly { id: string; name: string }[];
    defaultChannelId?: string;
    notificationColor?: number;
  };
}

/** Asserted identity requires displayName and at least one email or E.164 phone. */
export type PushIdentity = { displayName: string } & (
  | { email: string; phone?: string }
  | { email?: string; phone: string }
);

/** Callbacks obtain business-signed tokens through the host's authenticated backend. */
export interface VerifiedIdentityProvider {
  readonly identityIdentifier: string;
  identityToken(): Promise<string>;
  invalidateIdentityToken(): Promise<void>;
}

export interface PushError {
  code: string;
  operation: string;
  httpStatus: number | null;
  nativeCode: string | null;
}
export interface PushState {
  installationId: string | null;
  appId: string | null;
  preferenceVersion: number;
  initialization: 'uninitialized' | 'ready' | 'failed' | 'closed';
  provider: 'unavailable' | 'waiting_for_apns' | 'fetching' | 'ready' | 'failed';
  association: 'anonymous' | 'pending' | 'identified' | 'unregistered' | 'failed';
  sync: 'idle' | 'syncing' | 'synced' | 'failed';
  authorization: 'not_determined' | 'authorized' | 'denied' | 'provisional' | 'restricted';
  displayCapability: 'enabled' | 'app_disabled' | 'channel_disabled' | 'permission_denied' | 'unknown';
  channelStates: Readonly<Record<string, 'enabled' | 'disabled' | 'unknown'>>;
  observedAt: string | null;
  error: PushError | null;
}
export interface NotificationPayload {
  data: Readonly<Record<string, string>>;
  category: string | null;
  /** Raw, untrusted value. Host must authorize any navigation. */
  deepLink: string | null;
}
export interface NotificationOpen {
  payload: NotificationPayload;
  actionIdentifier: string | null;
}
export type NotificationPermission = 'granted' | 'denied' | 'not_required';
export interface PushSubscription { remove(): void }
