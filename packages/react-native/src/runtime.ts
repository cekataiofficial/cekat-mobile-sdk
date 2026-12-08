import type { NotificationOpen, NotificationPermission, PushConfiguration, PushIdentity, PushState, PushSubscription, VerifiedIdentityProvider } from './types';
import { CekatPushBridgeError, object, openFromWire, stateFromWire, string } from './wire';

/** Internal DI boundary; the platform module and runtime regression tests use this shape. */
export interface NativePushModule {
  addListener(event: 'onPushEvent', listener: (event: unknown) => void): PushSubscription;
  attach(ownerId: string): Promise<string>;
  detach(ownerId: string): Promise<void>;
  initialize(config: PushConfiguration): Promise<unknown>;
  identify(identity: PushIdentity): Promise<unknown>;
  identifyVerified(identityIdentifier: string): Promise<unknown>;
  logout(): Promise<unknown>;
  unregister(): Promise<unknown>;
  refresh(): Promise<unknown>;
  setPreferences(categories: Readonly<Record<string, boolean>>): Promise<unknown>;
  reportAction(metadata: Readonly<Record<string, string>>): Promise<void>;
  trackEvent(eventName: string, properties: Readonly<Record<string, string>>): Promise<void>;
  trackPage(pageName: string): Promise<void>;
  setAnalyticsEnabled(enabled: boolean): Promise<void>;
  setAttributionEnabled(enabled: boolean): Promise<void>;
  setFrameworkNavigationActive(active: boolean): Promise<void>;
  requestNotificationPermission(): Promise<NotificationPermission>;
  getState(): Promise<unknown>;
  resolveIdentityRequest(requestId: string, generation: string, token: string | null, error: boolean): Promise<void>;
}
interface ProviderBinding {
  epoch: number;
  identityIdentifier: string;
  token: () => Promise<string>;
  invalidate: () => Promise<void>;
}
let ownerSequence = 0;

/** One instance owns one event sink, not the native client's process lifecycle. */
export class PushRuntime {
  private readonly ownerId = `cekat-js-${Date.now()}-${++ownerSequence}`;
  private nativeListener?: PushSubscription;
  private attachment?: Promise<void>;
  private routing: Promise<void> = Promise.resolve();
  private identityRouting: Promise<void> = Promise.resolve();
  private detaching?: Promise<void>;
  private lifecycle = 0;
  private provider?: ProviderBinding;
  private nativeProvider?: Omit<ProviderBinding, 'epoch'>;
  private epoch = 0;
  private requests = new Set<string>();
  private state?: PushState;
  private readonly stateListeners = new Set<(state: PushState) => void>();
  private readonly openListeners = new Set<(open: NotificationOpen) => void>();
  private readonly pendingOpens: NotificationOpen[] = [];
  private nativeGeneration?: string;
  private readonly retiredGenerations = new Set<string>();
  private replacingIdentity = false;
  private replacementStarted = false;
  private replacementGeneration?: string;
  private frameworkTrackers = 0;
  private frameworkRouting: Promise<void> = Promise.resolve();

  constructor(private readonly native: NativePushModule) {}

  private async connect(): Promise<void> {
    if (this.detaching) await this.detaching;
    if (!this.nativeListener) this.nativeListener = this.native.addListener('onPushEvent', event => {
      try { this.receive(event); }
      catch { console.error('CekatPush: invalid native event'); }
    });
    if (!this.attachment) this.attachment = this.attach().catch(error => {
      this.attachment = undefined;
      throw error;
    });
    return this.attachment;
  }
  private route(operation: () => Promise<void>): Promise<void> {
    const result = this.routing.then(operation);
    this.routing = result.catch(() => {});
    return result;
  }
  private attach(): Promise<void> {
    return this.route(async () => {
      const generation = string(await this.native.attach(this.ownerId));
      if (!this.retiredGenerations.has(generation) && generation !== this.nativeGeneration) {
        if (this.nativeGeneration) this.retiredGenerations.add(this.nativeGeneration);
        this.pendingOpens.length = 0;
        this.nativeGeneration = generation;
      }
    });
  }
  private async command<T>(operation: () => Promise<T>): Promise<T> {
    if (this.detaching) await this.detaching;
    const lifecycle = this.lifecycle;
    const epoch = this.epoch;
    await this.connect();
    if (lifecycle !== this.lifecycle || epoch !== this.epoch) throw new CekatPushBridgeError('runtime_operation_cancelled');
    const value = await operation();
    if (lifecycle !== this.lifecycle || epoch !== this.epoch) throw new CekatPushBridgeError('runtime_operation_cancelled');
    return value;
  }
  private cancelProvider(): number {
    this.provider = undefined;
    this.requests = new Set();
    this.pendingOpens.length = 0;
    this.replacingIdentity = true;
    this.replacementStarted = false;
    return ++this.epoch;
  }
  private async identityCommand(operation: () => Promise<unknown>, binding?: Omit<ProviderBinding, 'epoch'>, revoke?: 'logout' | 'unregister'): Promise<PushState> {
    const epoch = this.cancelProvider();
    const lifecycle = this.lifecycle;
    const prior = this.identityRouting;
    let release!: () => void;
    const settled = new Promise<void>(resolve => { release = resolve; });
    this.identityRouting = prior.then(() => settled);
    let started = false;
    let preserveProvider = revoke === 'unregister';
    try {
      await this.connect();
      if (epoch !== this.epoch) throw new CekatPushBridgeError('identity_operation_cancelled');
      // Same-owner replacement invalidates native continuations before a new account command.
      await this.attach();
      if (epoch !== this.epoch) throw new CekatPushBridgeError('identity_operation_cancelled');
      await prior;
      if (epoch !== this.epoch) throw new CekatPushBridgeError('identity_operation_cancelled');
      const currentProvider = this.nativeProvider && { ...this.nativeProvider, epoch };
      this.provider = revoke ? currentProvider : binding && { ...binding, epoch };
      if (this.nativeGeneration) this.retiredGenerations.add(this.nativeGeneration);
      this.replacementGeneration = this.nativeGeneration;
      this.replacementStarted = true;
      started = true;
      let result: unknown;
      try {
        result = await operation();
        if (lifecycle === this.lifecycle) {
          if (revoke === 'logout') this.nativeProvider = undefined;
          else if (revoke !== 'unregister') this.nativeProvider = binding;
        }
      } catch (error) {
        // These native validation failures occur before either adapter changes identity.
        if (epoch === this.epoch && this.nativeGeneration === this.replacementGeneration && error !== null && typeof error === 'object' &&
            'code' in error && (error.code === 'invalid_identity' || error.code === 'invalid_argument' || error.code === 'not_initialized' || error.code === 'runtime_unavailable')) {
          this.provider = currentProvider;
          if (this.replacementGeneration) this.retiredGenerations.delete(this.replacementGeneration);
          preserveProvider = true;
        }
        throw error;
      }
      if (epoch !== this.epoch) throw new CekatPushBridgeError('identity_operation_cancelled');
      return stateFromWire(result);
    } finally {
      if (epoch === this.epoch) {
        if (!started) this.provider = this.nativeProvider && { ...this.nativeProvider, epoch };
        else if (revoke && !preserveProvider) this.provider = undefined;
        if (revoke === 'unregister' && preserveProvider && this.nativeGeneration === this.replacementGeneration && this.replacementGeneration) {
          this.retiredGenerations.delete(this.replacementGeneration);
        }
        this.replacingIdentity = false;
        this.replacementStarted = false;
      }
      release();
    }
  }
  private receive(value: unknown): void {
    const event = object(value);
    if (typeof event.generation === 'string' && this.retiredGenerations.has(event.generation)) {
      if (event.type === 'identityTokenRequested' || event.type === 'identityTokenInvalidated') {
        const request = object(event.data);
        void this.native.resolveIdentityRequest(string(request.requestId), string(request.generation), null, true).catch(() => {});
      }
      return;
    }
    if (typeof event.generation === 'string' && event.generation !== this.nativeGeneration) {
      if (this.nativeGeneration) this.retiredGenerations.add(this.nativeGeneration);
      this.pendingOpens.length = 0;
      this.nativeGeneration = event.generation;
      if (this.replacementStarted && event.generation !== this.replacementGeneration) this.replacingIdentity = false;
    }
    switch (event.type) {
      case 'state': {
        const next = stateFromWire(event.data);
        this.state = next;
        for (const listener of this.stateListeners) {
          try { listener(next); } catch { console.error('CekatPush: state listener failed'); }
        }
        break;
      }
      case 'notificationOpen': {
        if (this.replacingIdentity) break;
        const open = openFromWire(event.data);
        if (this.openListeners.size === 0) {
          if (this.pendingOpens.length === 32) this.pendingOpens.shift();
          this.pendingOpens.push(open);
        } else {
          const epoch = this.epoch;
          const lifecycle = this.lifecycle;
          const generation = this.nativeGeneration;
          for (const listener of this.openListeners) {
            if (epoch !== this.epoch || lifecycle !== this.lifecycle || generation !== this.nativeGeneration) break;
            try { listener(open); } catch { console.error('CekatPush: notification-open listener failed'); }
          }
        }
        break;
      }
      case 'identityTokenRequested':
      case 'identityTokenInvalidated':
        void this.fulfill(event.type, event.data).catch(() => { console.error('CekatPush: invalid identity request'); });
        break;
      default: throw new CekatPushBridgeError('invalid_native_event');
    }
  }
  private async fulfill(type: string, value: unknown): Promise<void> {
    const data = object(value);
    const requestId = string(data.requestId);
    const generation = string(data.generation);
    const identityIdentifier = string(data.identityIdentifier);
    const key = `${generation}:${requestId}`;
    const binding = this.provider;
    const epoch = this.epoch;
    const requests = this.requests;
    if (requests.has(key)) return;
    requests.add(key);
    try {
      let token: string | null = null;
      let error = !binding || binding.identityIdentifier !== identityIdentifier;
      if (!error && binding) {
        try {
          if (type === 'identityTokenInvalidated') await binding.invalidate();
          else {
            token = await binding.token();
            if (typeof token !== 'string' || token.length === 0) error = true;
          }
        } catch { error = true; }
      }
      if (epoch !== this.epoch || binding !== this.provider || (binding && binding.epoch !== this.epoch)) return;
      try { await this.native.resolveIdentityRequest(requestId, generation, error ? null : token, error); }
      catch { /* Native rejects timed-out, detached or stale replies. Never retry. */ }
    } finally { requests.delete(key); }
  }

  async initialize(configuration: PushConfiguration): Promise<PushState> {
    return stateFromWire(await this.command(() => this.native.initialize(configuration)));
  }
  identify(identity: PushIdentity): Promise<PushState> {
    if (!identity || typeof identity.displayName !== 'string' || !identity.displayName.trim() ||
        (identity.email != null && (typeof identity.email !== 'string' || !identity.email.trim())) ||
        (identity.phone != null && (typeof identity.phone !== 'string' || !identity.phone.trim())) ||
        (identity.email == null && identity.phone == null)) {
      return Promise.reject(new CekatPushBridgeError('invalid_identity'));
    }
    return this.identityCommand(() => this.native.identify(identity));
  }
  identifyVerified(provider: VerifiedIdentityProvider): Promise<PushState> {
    if (!provider || typeof provider.identityIdentifier !== 'string' || !provider.identityIdentifier.trim() ||
        /[\u0000-\u001f\u007f-\u009f]/u.test(provider.identityIdentifier) ||
        typeof provider.identityToken !== 'function' || typeof provider.invalidateIdentityToken !== 'function') {
      return Promise.reject(new CekatPushBridgeError('invalid_identity_provider'));
    }
    const binding = {
      identityIdentifier: provider.identityIdentifier,
      token: provider.identityToken.bind(provider), invalidate: provider.invalidateIdentityToken.bind(provider),
    };
    return this.identityCommand(() => this.native.identifyVerified(binding.identityIdentifier), binding);
  }
  logout(): Promise<PushState> { return this.identityCommand(() => this.native.logout(), undefined, 'logout'); }
  unregister(): Promise<PushState> { return this.identityCommand(() => this.native.unregister(), undefined, 'unregister'); }
  async refresh(): Promise<PushState> {
    return stateFromWire(await this.command(() => this.native.refresh()));
  }
  async getState(): Promise<PushState> {
    return stateFromWire(await this.command(() => this.native.getState()));
  }
  async setPreferences(categories: Readonly<Record<string, boolean>>): Promise<PushState> {
    return stateFromWire(await this.command(() => this.native.setPreferences(categories)));
  }
  async reportAction(metadata: Readonly<Record<string, string>>): Promise<void> {
    await this.command(() => this.native.reportAction(metadata));
  }
  async trackEvent(eventName: string, properties: Readonly<Record<string, string>> = {}): Promise<void> {
    if (this.replacingIdentity) throw new CekatPushBridgeError('identity_operation_cancelled');
    await this.command(() => {
      if (this.replacingIdentity) throw new CekatPushBridgeError('identity_operation_cancelled');
      return this.native.trackEvent(eventName, properties);
    });
  }
  async trackPage(pageName: string): Promise<void> {
    if (this.replacingIdentity) throw new CekatPushBridgeError('identity_operation_cancelled');
    const lifecycle = this.lifecycle;
    const epoch = this.epoch;
    const routing = this.frameworkRouting;
    await this.command(async () => {
      await routing;
      if (lifecycle !== this.lifecycle || epoch !== this.epoch || this.replacingIdentity) throw new CekatPushBridgeError('identity_operation_cancelled');
      return this.native.trackPage(pageName);
    });
  }
  async setAnalyticsEnabled(enabled: boolean): Promise<void> {
    await this.command(() => this.native.setAnalyticsEnabled(enabled));
  }
  async setAttributionEnabled(enabled: boolean): Promise<void> {
    await this.command(() => this.native.setAttributionEnabled(enabled));
  }
  /** @internal Framework trackers share suppression so one unmount cannot disable another. */
  acquireFrameworkNavigation(onError: (error: unknown) => void): PushSubscription {
    const lifecycle = this.lifecycle;
    this.frameworkTrackers++;
    if (this.frameworkTrackers === 1) this.setFrameworkNavigation(true, onError);
    let removed = false;
    return { remove: () => {
      if (removed || lifecycle !== this.lifecycle) return;
      removed = true;
      if (--this.frameworkTrackers === 0) this.setFrameworkNavigation(false, onError);
    } };
  }
  private setFrameworkNavigation(active: boolean, onError: (error: unknown) => void): void {
    const lifecycle = this.lifecycle;
    this.frameworkRouting = this.frameworkRouting.then(async () => {
      if (lifecycle === this.lifecycle) {
        await this.connect();
        if (lifecycle === this.lifecycle) await this.native.setFrameworkNavigationActive(active);
      }
    }).catch(error => { try { onError(error); } catch { console.error('CekatPush: navigation error handler failed'); } });
  }
  async requestNotificationPermission(): Promise<NotificationPermission> {
    return this.command(() => this.native.requestNotificationPermission());
  }
  async subscribeState(listener: (state: PushState) => void): Promise<PushSubscription> {
    if (this.detaching) await this.detaching;
    const lifecycle = this.lifecycle;
    this.stateListeners.add(listener);
    if (this.state) {
      try { listener(this.state); } catch { console.error('CekatPush: state listener failed'); }
    }
    try {
      if (lifecycle !== this.lifecycle) throw new CekatPushBridgeError('runtime_detached');
      await this.connect();
      if (lifecycle !== this.lifecycle) throw new CekatPushBridgeError('runtime_detached');
    }
    catch (error) { this.stateListeners.delete(listener); throw error; }
    return { remove: () => { this.stateListeners.delete(listener); } };
  }
  async subscribeNotificationOpens(listener: (open: NotificationOpen) => void): Promise<PushSubscription> {
    if (this.detaching) await this.detaching;
    const lifecycle = this.lifecycle;
    const epoch = this.epoch;
    const generation = this.nativeGeneration;
    this.openListeners.add(listener);
    const pending = this.pendingOpens.splice(0);
    for (const open of pending) {
      if (lifecycle !== this.lifecycle || epoch !== this.epoch || generation !== this.nativeGeneration) break;
      try { listener(open); } catch { console.error('CekatPush: notification-open listener failed'); }
    }
    try {
      if (lifecycle !== this.lifecycle) throw new CekatPushBridgeError('runtime_detached');
      await this.connect();
      if (lifecycle !== this.lifecycle) throw new CekatPushBridgeError('runtime_detached');
    }
    catch (error) { this.openListeners.delete(listener); throw error; }
    return { remove: () => { this.openListeners.delete(listener); } };
  }
  /** Detach this JS runtime and cancel callbacks; native delivery continues. */
  detach(): Promise<void> {
    if (this.detaching) return this.detaching;
    this.lifecycle++;
    this.frameworkTrackers = 0;
    this.cancelProvider();
    this.nativeProvider = undefined;
    const detachment = this.route(() => this.native.detach(this.ownerId)).finally(() => {
      this.nativeListener?.remove();
      this.nativeListener = undefined;
      this.attachment = undefined;
      this.stateListeners.clear();
      this.openListeners.clear();
      this.state = undefined;
      this.nativeGeneration = undefined;
      this.retiredGenerations.clear();
      this.replacingIdentity = false;
      this.detaching = undefined;
    });
    this.detaching = detachment;
    return detachment;
  }
}
