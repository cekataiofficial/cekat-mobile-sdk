import assert from 'node:assert/strict';
import test from 'node:test';
import { setImmediate } from 'node:timers/promises';
import { PushRuntime, type NativePushModule } from '../src/runtime';
import { stateFromWire } from '../src/wire';
import { activeRouteKey, observeReactNavigation, routeChanged, routeTemplate, type ReactNavigationRef } from '../src/navigation';
import type { PushState } from '../src/types';

const initial: PushState = {
  installationId: 'installation-a', appId: 'app', preferenceVersion: 0,
  initialization: 'ready', provider: 'ready', association: 'anonymous', sync: 'synced',
  authorization: 'authorized', displayCapability: 'enabled', channelStates: {}, observedAt: null, error: null,
};
class TestNative implements NativePushModule {
  listener?: (event: unknown) => void;
  attached = false;
  providerRequest = Promise.withResolvers<void>();
  replies: { requestId: string; token: string | null; error: boolean }[] = [];
  onReply?: (reply: { requestId: string; token: string | null; error: boolean }) => void;
  generation = '1';
  addListener(_name: 'onPushEvent', listener: (event: unknown) => void) {
    this.listener = listener;
    return { remove: () => { this.listener = undefined; } };
  }
  async attach(): Promise<string> { assert.ok(this.listener, 'listener must exist before native attach'); this.attached = true; return this.generation; }
  async detach() { this.attached = false; }
  async initialize() { return initial; }
  async identify(): Promise<unknown> { return initial; }
  async identifyVerified(identityIdentifier: string) {
    this.generation = String(Number(this.generation) + 1);
    assert.ok(this.attached);
    this.emit('identityTokenRequested', { requestId: 'token-1', generation: this.generation, identityIdentifier });
    this.providerRequest.resolve();
    return initial;
  }
  async logout() { return initial; }
  async unregister() { return initial; }
  async refresh() { return initial; }
  async getState() { return initial; }
  async setPreferences() { return initial; }
  async trackEvent(_name: string, _properties: Readonly<Record<string, string>>) {}
  async trackPage(_name: string) {}
  async setAnalyticsEnabled(_enabled: boolean) {}
  async setAttributionEnabled(_enabled: boolean) {}
  async setFrameworkNavigationActive(_active: boolean) {}
  async reportAction() {}
  async requestNotificationPermission() { return 'granted' as const; }
  async resolveIdentityRequest(requestId: string, _generation: string, token: string | null, error: boolean) {
    const reply = { requestId, token, error };
    this.replies.push(reply);
    this.onReply?.(reply);
  }
  emit(type: string, data: unknown) { this.listener?.({ type, data, generation: this.generation }); }
}

test('activity commands and independent controls reach the native adapter', async () => {
  const native = new TestNative();
  const calls: unknown[] = [];
  native.trackEvent = async (name, properties) => { calls.push(['event', name, properties]); };
  native.trackPage = async name => { calls.push(['page', name]); };
  native.setAnalyticsEnabled = async enabled => { calls.push(['analytics', enabled]); };
  native.setAttributionEnabled = async enabled => { calls.push(['attribution', enabled]); };
  const push = new PushRuntime(native);
  await push.trackEvent('purchase', { source: 'app' });
  await push.trackEvent('empty');
  await push.trackPage('Checkout');
  await push.setAnalyticsEnabled(false);
  await push.setAttributionEnabled(true);
  assert.deepEqual(calls, [['event', 'purchase', { source: 'app' }], ['event', 'empty', {}], ['page', 'Checkout'], ['analytics', false], ['attribution', true]]);
});

test('activity does not enter native during account replacement', async () => {
  const native = new TestNative();
  const replacement = Promise.withResolvers<unknown>();
  let events = 0;
  native.identify = () => replacement.promise;
  native.trackEvent = async () => { events++; };
  native.trackPage = async () => { events++; };
  const push = new PushRuntime(native);
  const identity = push.identify({ displayName: 'Jane', email: 'jane@example.test' });
  await assert.rejects(push.trackEvent('checkout'), /identity_operation_cancelled/);
  await assert.rejects(push.trackPage('Checkout'), /identity_operation_cancelled/);
  replacement.resolve(initial);
  await identity;
  assert.equal(events, 0);
});

test('navigation observes ready and leaf transitions, deduplicating repeated state', async () => {
  const native = new TestNative();
  const pages: string[] = [];
  const active: boolean[] = [];
  native.trackPage = async name => { pages.push(name); };
  native.setFrameworkNavigationActive = async value => { active.push(value); };
  const push = new PushRuntime(native);
  const listeners = new Map<string, () => void>();
  let ready = false;
  let route = { key: 'home-1', name: 'Home' };
  const ref: ReactNavigationRef = {
    isReady: () => ready,
    getCurrentRoute: () => route,
    addListener: (event, callback) => { listeners.set(event, callback); return () => { listeners.delete(event); }; },
  };
  const subscription = observeReactNavigation(push, ref);
  ready = true;
  listeners.get('ready')!();
  await setImmediate();
  listeners.get('state')!();
  route = { key: 'details-1', name: 'Details' };
  listeners.get('state')!();
  await setImmediate();
  subscription.remove();
  subscription.remove();
  await setImmediate();
  assert.deepEqual(pages, ['Home', 'Details']);
  assert.deepEqual(active, [true, false]);
  assert.equal(listeners.size, 0);
  assert.equal(activeRouteKey({ index: 1, routes: [{ key: 'inactive' }, { key: 'tabs', state: { index: 1, routes: [{ key: 'first' }, { key: 'leaf' }] } }] }), JSON.stringify(['tabs', 'leaf']));
  assert.equal(routeTemplate(['(tabs)', 'profile', '[id]']), '/(tabs)/profile/[id]');
  assert.equal(routeTemplate([]), '/');
  const first = routeChanged(undefined, 'leaf', '/profile/[id]');
  assert.deepEqual(first, { key: 'leaf', template: '/profile/[id]' });
  assert.equal(routeChanged(first, 'leaf', '/profile/[id]'), undefined);
  assert.deepEqual(routeChanged(first, 'next', '/profile/[id]'), { key: 'next', template: '/profile/[id]' });
  assert.deepEqual(routeChanged(first, 'leaf', '/settings'), { key: 'leaf', template: '/settings' });
  assert.equal(routeChanged(first, undefined, '/settings'), undefined);
});

test('navigation attached after readiness tracks the current route once', async () => {
  const native = new TestNative();
  const pages: string[] = [];
  native.trackPage = async page => { pages.push(page); };
  const ref: ReactNavigationRef = {
    isReady: () => true,
    getCurrentRoute: () => ({ key: 'current', name: 'Current' }),
    addListener: () => () => {},
  };
  const subscription = observeReactNavigation(new PushRuntime(native), ref);
  await setImmediate();
  assert.deepEqual(pages, ['Current']);
  subscription.remove();
});

test('multiple framework observers do not release each other suppression', async () => {
  const native = new TestNative();
  const active: boolean[] = [];
  native.setFrameworkNavigationActive = async value => { active.push(value); };
  const push = new PushRuntime(native);
  const first = push.acquireFrameworkNavigation(() => {});
  const second = push.acquireFrameworkNavigation(() => {});
  await setImmediate();
  first.remove();
  await setImmediate();
  assert.deepEqual(active, [true]);
  second.remove();
  await setImmediate();
  assert.deepEqual(active, [true, false]);
});

test('framework suppression attaches across a concurrent identity transition', async () => {
  const native = new TestNative();
  const active: boolean[] = [];
  native.setFrameworkNavigationActive = async value => { active.push(value); };
  const push = new PushRuntime(native);
  const tracking = push.acquireFrameworkNavigation(() => {});
  await push.identify({ displayName: 'Jane', email: 'jane@example.test' });
  await setImmediate();
  assert.deepEqual(active, [true]);
  tracking.remove();
  await setImmediate();
  assert.deepEqual(active, [true, false]);
});

test('detach prevents queued framework activation from reattaching an old owner', async () => {
  const native = new TestNative();
  const active: boolean[] = [];
  native.setFrameworkNavigationActive = async value => { active.push(value); };
  const push = new PushRuntime(native);
  const tracking = push.acquireFrameworkNavigation(() => {});
  await push.detach();
  tracking.remove();
  await setImmediate();
  assert.deepEqual(active, []);
  assert.equal(native.attached, false);
});

test('pending navigation page is not rebound across an identity transition', async () => {
  const native = new TestNative();
  const suppression = Promise.withResolvers<void>();
  let pages = 0;
  native.setFrameworkNavigationActive = async enabled => { if (enabled) await suppression.promise; };
  native.trackPage = async () => { pages++; };
  const push = new PushRuntime(native);
  const tracking = push.acquireFrameworkNavigation(() => {});
  const page = push.trackPage('OldAccountPage');
  const rejected = assert.rejects(page, /identity_operation_cancelled|runtime_operation_cancelled/);
  await push.identify({ displayName: 'Jane', email: 'jane@example.test' });
  suppression.resolve();
  await rejected;
  assert.equal(pages, 0);
  tracking.remove();
});

test('verified provider is installed before native starts token request', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  let calls = 0;
  const reply = Promise.withResolvers<void>();
  native.onReply = () => reply.resolve();
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { calls++; return 'signed-token'; }, async invalidateIdentityToken() {} });
  await reply.promise;
  assert.equal(calls, 1);
  assert.deepEqual(native.replies, [{ requestId: 'token-1', token: 'signed-token', error: false }]);
});

test('old async token completion is never sent after account replacement or logout', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const token = Promise.withResolvers<string>();
  await push.identifyVerified({ identityIdentifier: 'account-a', identityToken: () => token.promise, async invalidateIdentityToken() {} });
  await native.providerRequest.promise;
  await push.logout();
  token.resolve('old-account-token');
  await setImmediate();
  assert.deepEqual(native.replies, []);
});

test('invalidate acknowledgment waits for asynchronous host cache invalidation', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const invalidation = Promise.withResolvers<void>();
  const ack = Promise.withResolvers<void>();
  native.onReply = reply => { if (reply.requestId === 'invalidate-1') ack.resolve(); };
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { return 'first-token'; }, invalidateIdentityToken: () => invalidation.promise });
  native.emit('identityTokenInvalidated', { requestId: 'invalidate-1', generation: '1', identityIdentifier: 'account-a' });
  await setImmediate();
  assert.ok(!native.replies.some(reply => reply.requestId === 'invalidate-1'));
  invalidation.resolve();
  await ack.promise;
  assert.deepEqual(native.replies.find(reply => reply.requestId === 'invalidate-1'), { requestId: 'invalidate-1', token: null, error: false });
});

test('cold opens queue32 in order; generation replacement drops previous account', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.initialize({ baseUrl: 'https://push.example.test', appKey: 'app', sdkKey: 'sdk' });
  for (let index = 0; index < 35; index++) native.emit('notificationOpen', { payload: { data: { index: String(index) }, category: null, deepLink: 'mailto:user@example.test' }, actionIdentifier: null });
  const received: string[] = [];
  const subscription = await push.subscribeNotificationOpens(open => received.push(open.payload.data.index));
  assert.deepEqual(received, Array.from({ length: 32 }, (_, index) => String(index + 3)));
  subscription.remove();
  native.emit('notificationOpen', { payload: { data: { index: 'old' }, category: null, deepLink: null }, actionIdentifier: null });
  native.generation = '2';
  native.emit('state', initial);
  await push.subscribeNotificationOpens(open => received.push(open.payload.data.index));
  assert.ok(!received.includes('old'));
});

test('native error distinctions and JS safe preference boundaries survive mapping', () => {
  const error = { code: 'logout_failed', operation: 'logout', httpStatus: 503, nativeCode: null };
  assert.deepEqual(stateFromWire({ ...initial, preferenceVersion: Number.MAX_SAFE_INTEGER, error }).error, error);
  assert.throws(() => stateFromWire({ ...initial, preferenceVersion: Number.MAX_SAFE_INTEGER + 1 }), /invalid_native_response/);
  assert.throws(() => stateFromWire({ ...initial, authorization: 'always_allowed' }), /invalid_native_response/);
});

test('remote revocation can renew the captured account but old pending replies are dropped', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const original = Promise.withResolvers<string>();
  const revoked = Promise.withResolvers<void>();
  let calls = 0;
  await push.identifyVerified({
    identityIdentifier: 'account-a',
    identityToken: () => ++calls === 1 ? original.promise : Promise.resolve('revocation-token'),
    async invalidateIdentityToken() {},
  });
  native.onReply = reply => { if (reply.requestId === 'revoke-token') revoked.resolve(); };
  native.logout = async () => {
    native.generation = '3';
    native.emit('identityTokenRequested', { requestId: 'revoke-token', generation: '2', identityIdentifier: 'account-a' });
    await revoked.promise;
    return initial;
  };
  await push.logout();
  original.resolve('old-pending-token');
  await setImmediate();
  assert.deepEqual(native.replies, [{ requestId: 'revoke-token', token: 'revocation-token', error: false }]);
});

test('detach gates concurrent reconnect without dropping the new routing listener', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  const detached = Promise.withResolvers<void>();
  native.detach = async () => { await detached.promise; native.attached = false; };
  const detachment = push.detach();
  const received: string[] = [];
  const subscription = push.subscribeNotificationOpens(open => received.push(open.payload.data.id));
  detached.resolve();
  await detachment;
  await subscription;
  native.emit('notificationOpen', { payload: { data: { id: 'after-detach' }, category: null, deepLink: null }, actionIdentifier: null });
  assert.deepEqual(received, ['after-detach']);
  assert.equal(native.attached, true);
});

test('failed native unregister retains captured provider while enrollment remains', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { return 'same-account-token'; }, async invalidateIdentityToken() {} });
  native.unregister = async () => ({ ...initial, association: 'identified', error: { code: 'remote_failed', operation: 'unregister', httpStatus: 503, nativeCode: null } });
  const state = await push.unregister();
  assert.equal(state.association, 'identified');
  const renewed = Promise.withResolvers<void>();
  native.onReply = reply => { if (reply.requestId === 'after-failed-unregister') renewed.resolve(); };
  native.emit('identityTokenRequested', { requestId: 'after-failed-unregister', generation: '3', identityIdentifier: 'account-a' });
  await renewed.promise;
  assert.deepEqual(native.replies.at(-1), { requestId: 'after-failed-unregister', token: 'same-account-token', error: false });
});

test('successful push unregister retains verified renewal provider until logout', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { return 'same-account-token'; }, async invalidateIdentityToken() {} });
  native.unregister = async () => ({ ...initial, association: 'unregistered' });
  const state = await push.unregister();
  assert.equal(state.association, 'unregistered');
  const renewed = Promise.withResolvers<void>();
  native.onReply = reply => { if (reply.requestId === 'after-unregister') renewed.resolve(); };
  native.emit('identityTokenRequested', { requestId: 'after-unregister', generation: native.generation, identityIdentifier: 'account-a' });
  await renewed.promise;
  assert.deepEqual(native.replies.at(-1), { requestId: 'after-unregister', token: 'same-account-token', error: false });

  await push.logout();
  native.generation = '3';
  const afterLogout = Promise.withResolvers<void>();
  native.onReply = reply => { if (reply.requestId === 'after-logout') afterLogout.resolve(); };
  native.emit('identityTokenRequested', { requestId: 'after-logout', generation: native.generation, identityIdentifier: 'account-a' });
  await afterLogout.promise;
  assert.deepEqual(native.replies.at(-1), { requestId: 'after-logout', token: null, error: true });
});

const open = (id: string) => ({ payload: { data: { id }, category: null, deepLink: null }, actionIdentifier: null });

test('reentrant identity replacement stops delivering old queued opens', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  native.emit('notificationOpen', open('first'));
  native.emit('notificationOpen', open('stale'));
  const received: string[] = [];
  let replacement: Promise<PushState> | undefined;
  const subscription = await push.subscribeNotificationOpens(event => {
    received.push(event.payload.data.id);
    if (event.payload.data.id === 'first') replacement = push.identify({ displayName: 'New', email: 'new@example.test' });
  });
  await replacement;
  assert.deepEqual(received, ['first']);
  subscription.remove();
});

test('reentrant detach stops delivering old queued opens', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  native.emit('notificationOpen', open('first'));
  native.emit('notificationOpen', open('stale'));
  const received: string[] = [];
  let detachment: Promise<void> | undefined;
  await assert.rejects(push.subscribeNotificationOpens(event => {
    received.push(event.payload.data.id);
    detachment = push.detach();
  }), /runtime_detached/);
  await detachment;
  assert.deepEqual(received, ['first']);
});

test('new-generation opens received during an identity command are retained', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  native.emit('state', initial);
  native.emit('notificationOpen', open('old'));
  native.identify = async () => {
    native.emit('notificationOpen', open('old-during-command'));
    native.generation = '2';
    native.emit('state', { ...initial, association: 'pending' });
    native.emit('notificationOpen', open('new'));
    return { ...initial, association: 'identified' };
  };
  await push.identify({ displayName: 'New', email: 'new@example.test' });
  const received: string[] = [];
  await push.subscribeNotificationOpens(event => received.push(event.payload.data.id));
  assert.deepEqual(received, ['new']);
});

test('association status changes in the same generation retain queued opens', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  native.emit('state', initial);
  native.emit('notificationOpen', open('retained'));
  native.emit('state', { ...initial, association: 'pending' });
  native.emit('state', { ...initial, association: 'identified' });
  const received: string[] = [];
  await push.subscribeNotificationOpens(event => received.push(event.payload.data.id));
  assert.deepEqual(received, ['retained']);
});

test('invalid identities leave the existing verified provider and in-flight work untouched', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const token = Promise.withResolvers<string>();
  await push.identifyVerified({ identityIdentifier: 'account-a', identityToken: () => token.promise, async invalidateIdentityToken() {} });
  await assert.rejects(push.identify({ displayName: ' ', email: 'a@example.test' }), /invalid_identity/);
  await assert.rejects(push.identify({ displayName: 'A', email: ' ' }), /invalid_identity/);
  await assert.rejects(push.identify({ displayName: 'A', email: 'valid@example.test', phone: ' ' }), /invalid_identity/);
  await assert.rejects(push.identifyVerified({ identityIdentifier: 'account\n', async identityToken() { return 'bad'; }, async invalidateIdentityToken() {} }), /invalid_identity_provider/);
  const reply = Promise.withResolvers<void>();
  native.onReply = () => reply.resolve();
  token.resolve('still-valid');
  await reply.promise;
  assert.deepEqual(native.replies, [{ requestId: 'token-1', token: 'still-valid', error: false }]);
});

test('native pre-transition rejection restores provider without sending old pending replies', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const first = Promise.withResolvers<string>();
  let calls = 0;
  await push.identifyVerified({ identityIdentifier: 'account-a', identityToken: () => ++calls === 1 ? first.promise : Promise.resolve('restored'), async invalidateIdentityToken() {} });
  native.identify = async () => { throw Object.assign(new Error('invalid identity'), { code: 'invalid_identity' }); };
  await assert.rejects(push.identify({ displayName: 'A', email: 'valid@example.test' }), /invalid identity/);
  first.resolve('stale');
  await setImmediate();
  assert.deepEqual(native.replies, []);
  const reply = Promise.withResolvers<void>();
  native.onReply = () => reply.resolve();
  native.emit('identityTokenRequested', { requestId: 'restored', generation: '2', identityIdentifier: 'account-a' });
  await reply.promise;
  assert.deepEqual(native.replies, [{ requestId: 'restored', token: 'restored', error: false }]);
});

test('a superseded identity rejection cannot restore an earlier provider', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { return 'old'; }, async invalidateIdentityToken() {} });
  const pending = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  native.identify = async () => { started.resolve(); return pending.promise; };
  const first = push.identify({ displayName: 'A', email: 'a@example.test' });
  await started.promise;
  const second = push.identifyVerified({ identityIdentifier: 'account-b', async identityToken() { return 'new'; }, async invalidateIdentityToken() {} });
  pending.reject(Object.assign(new Error('invalid identity'), { code: 'invalid_identity' }));
  await assert.rejects(first, /invalid identity/);
  await second;
  const reply = Promise.withResolvers<void>();
  native.onReply = value => { if (value.requestId === 'new-request') reply.resolve(); };
  native.emit('identityTokenRequested', { requestId: 'new-request', generation: '2', identityIdentifier: 'account-b' });
  await reply.promise;
  assert.deepEqual(native.replies.at(-1), { requestId: 'new-request', token: 'new', error: false });
});

test('failed replacement attach keeps the old provider and cancels its pending reply', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const oldToken = Promise.withResolvers<string>();
  let calls = 0;
  await push.identifyVerified({ identityIdentifier: 'account-a', identityToken: () => ++calls === 1 ? oldToken.promise : Promise.resolve('renewed'), async invalidateIdentityToken() {} });
  native.attach = async () => { throw new Error('attach failed'); };
  await assert.rejects(push.identify({ displayName: 'New', email: 'new@example.test' }), /attach failed/);
  oldToken.resolve('stale');
  await setImmediate();
  assert.deepEqual(native.replies, []);
  const reply = Promise.withResolvers<void>();
  native.onReply = () => reply.resolve();
  native.emit('identityTokenRequested', { requestId: 'renewed', generation: '2', identityIdentifier: 'account-a' });
  await reply.promise;
  assert.deepEqual(native.replies, [{ requestId: 'renewed', token: 'renewed', error: false }]);
});

test('new identity operation cancels a previous in-flight successful result', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const pending = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  native.identify = async () => { started.resolve(); return pending.promise; };
  const first = push.identify({ displayName: 'First', email: 'first@example.test' });
  await started.promise;
  const second = push.identifyVerified({ identityIdentifier: 'account-b', async identityToken() { return 'new'; }, async invalidateIdentityToken() {} });
  pending.resolve(initial);
  await assert.rejects(first, /identity_operation_cancelled/);
  await second;
});

test('reentrant identity change stops the current open reaching other listeners', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const received: string[] = [];
  let replacement: Promise<PushState> | undefined;
  await push.subscribeNotificationOpens(() => { replacement = push.identify({ displayName: 'New', email: 'new@example.test' }); });
  await push.subscribeNotificationOpens(event => received.push(event.payload.data.id));
  native.emit('notificationOpen', open('old'));
  await replacement;
  assert.deepEqual(received, []);
});

test('a superseded failed attach cannot discard the previous provider', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { return 'retained'; }, async invalidateIdentityToken() {} });
  const firstAttach = Promise.withResolvers<void>();
  const attachStarted = Promise.withResolvers<void>();
  let attachments = 0;
  native.attach = async () => {
    if (++attachments === 1) { attachStarted.resolve(); await firstAttach.promise; return native.generation; }
    throw new Error('attach failed');
  };
  const first = push.identify({ displayName: 'First', email: 'first@example.test' });
  await attachStarted.promise;
  const second = push.identify({ displayName: 'Second', email: 'second@example.test' });
  firstAttach.resolve();
  await assert.rejects(first, /identity_operation_cancelled/);
  await assert.rejects(second, /attach failed/);
  const reply = Promise.withResolvers<void>();
  native.onReply = () => reply.resolve();
  native.emit('identityTokenRequested', { requestId: 'retained', generation: '2', identityIdentifier: 'account-a' });
  await reply.promise;
  assert.deepEqual(native.replies.at(-1), { requestId: 'retained', token: 'retained', error: false });
});

test('delayed attach events cannot impersonate the new identity generation', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  const received: string[] = [];
  const pending = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  native.identify = async () => { started.resolve(); return pending.promise; };
  const operation = push.identify({ displayName: 'New', email: 'new@example.test' });
  await started.promise;
  native.emit('state', initial);
  native.emit('notificationOpen', open('delayed-old'));
  native.generation = '2';
  native.emit('notificationOpen', open('current'));
  native.generation = '1';
  native.emit('notificationOpen', open('late-old'));
  native.generation = '2';
  pending.resolve(initial);
  await operation;
  await push.subscribeNotificationOpens(event => received.push(event.payload.data.id));
  assert.deepEqual(received, ['current']);
});

test('new identity cancels native token work and waits before entering native', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const firstStarted = Promise.withResolvers<void>();
  const cancellation = Promise.withResolvers<void>();
  let attachCount = 0;
  const originalAttach = native.attach.bind(native);
  native.attach = async () => {
    const generation = await originalAttach();
    if (++attachCount === 3) cancellation.resolve();
    return generation;
  };
  const order: string[] = [];
  native.identify = async () => {
    order.push('first-start');
    firstStarted.resolve();
    await cancellation.promise;
    order.push('first-end');
    return initial;
  };
  native.logout = async () => { order.push('logout'); return initial; };
  const first = push.identify({ displayName: 'A', email: 'a@example.test' });
  await firstStarted.promise;
  const second = push.logout();
  await assert.rejects(first, /identity_operation_cancelled/);
  await second;
  assert.deepEqual(order, ['first-start', 'first-end', 'logout']);
});

test('queued superseded commands never enter native', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  const held = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  const order: string[] = [];
  native.identify = async () => { order.push('identify'); started.resolve(); return held.promise; };
  native.logout = async () => { order.push('logout'); return initial; };
  native.unregister = async () => { order.push('unregister'); return initial; };
  const first = push.identify({ displayName: 'A', email: 'a@example.test' });
  await started.promise;
  const second = push.logout();
  const third = push.unregister();
  const secondRejected = assert.rejects(second, /identity_operation_cancelled/);
  held.resolve(initial);
  await assert.rejects(first, /identity_operation_cancelled/);
  await secondRejected;
  await third;
  assert.deepEqual(order, ['identify', 'unregister']);
});

test('acknowledged attach generation retires an earlier delayed event', async () => {
  const native = new TestNative();
  native.generation = '2';
  const push = new PushRuntime(native);
  const received: string[] = [];
  const pending = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  native.identify = async () => { started.resolve(); return pending.promise; };
  const operation = push.identify({ displayName: 'New', email: 'new@example.test' });
  await started.promise;
  native.emit('state', initial);
  native.emit('notificationOpen', open('delayed-attach'));
  native.generation = '3';
  native.emit('notificationOpen', open('new-account'));
  pending.resolve(initial);
  await operation;
  await push.subscribeNotificationOpens(event => received.push(event.payload.data.id));
  assert.deepEqual(received, ['new-account']);
});

test('revocation uses the committed account after a superseded identity is rejected', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.identifyVerified({ identityIdentifier: 'account-a', async identityToken() { return 'token-a'; }, async invalidateIdentityToken() {} });
  const pending = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  native.identifyVerified = async () => { started.resolve(); return pending.promise as Promise<PushState>; };
  const first = push.identifyVerified({ identityIdentifier: 'account-b', async identityToken() { return 'token-b'; }, async invalidateIdentityToken() {} });
  await started.promise;
  const reply = Promise.withResolvers<void>();
  native.onReply = value => { if (value.requestId === 'revoke') reply.resolve(); };
  native.logout = async () => {
    native.generation = '3';
    native.emit('identityTokenRequested', { requestId: 'revoke', generation: '3', identityIdentifier: 'account-a' });
    await reply.promise;
    return initial;
  };
  const revocation = push.logout();
  pending.reject(Object.assign(new Error('invalid identity'), { code: 'invalid_identity' }));
  await assert.rejects(first, /invalid identity/);
  await revocation;
  assert.deepEqual(native.replies.at(-1), { requestId: 'revoke', token: 'token-a', error: false });
});

test('retired-generation token requests receive a failure without invoking the provider', async () => {
  const native = new TestNative();
  const push = new PushRuntime(native);
  await push.getState();
  const pending = Promise.withResolvers<unknown>();
  const started = Promise.withResolvers<void>();
  native.identify = async () => { started.resolve(); return pending.promise; };
  const operation = push.identify({ displayName: 'New', email: 'new@example.test' });
  await started.promise;
  native.emit('identityTokenRequested', { requestId: 'late-old', generation: 'old-request', identityIdentifier: 'old' });
  assert.deepEqual(native.replies, [{ requestId: 'late-old', token: null, error: true }]);
  pending.resolve(initial);
  await operation;
});
