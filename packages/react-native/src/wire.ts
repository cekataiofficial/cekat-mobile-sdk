import type { NotificationOpen, PushState } from './types';

export class CekatPushBridgeError extends Error {
  constructor(public readonly code: string) {
    super(`Cekat push bridge: ${code}`);
    this.name = 'CekatPushBridgeError';
  }
}
const invalid = (): never => { throw new CekatPushBridgeError('invalid_native_response'); };
export function object(value: unknown): Record<string, unknown> {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return invalid();
  return value as Record<string, unknown>;
}
export function string(value: unknown): string {
  return typeof value === 'string' ? value : invalid();
}
function nullableString(value: unknown): string | null {
  return value === null ? null : string(value);
}
function member<T extends string>(value: unknown, allowed: readonly T[]): T {
  return typeof value === 'string' && allowed.includes(value as T) ? value as T : invalid();
}
function stringMap(value: unknown): Record<string, string> {
  return Object.fromEntries(Object.entries(object(value)).map(([key, item]) => [key, string(item)]));
}
export function stateFromWire(value: unknown): PushState {
  const s = object(value);
  if (!Number.isSafeInteger(s.preferenceVersion) || (s.preferenceVersion as number) < 0) return invalid();
  let error: PushState['error'] = null;
  if (s.error !== null) {
    const e = object(s.error);
    if (e.httpStatus !== null && (!Number.isSafeInteger(e.httpStatus) || (e.httpStatus as number) < 100 || (e.httpStatus as number) > 599)) return invalid();
    error = { code: string(e.code), operation: string(e.operation), httpStatus: e.httpStatus as number | null, nativeCode: nullableString(e.nativeCode) };
  }
  return {
    installationId: nullableString(s.installationId), appId: nullableString(s.appId),
    preferenceVersion: s.preferenceVersion as number,
    initialization: member(s.initialization, ['uninitialized', 'ready', 'failed', 'closed']),
    provider: member(s.provider, ['unavailable', 'waiting_for_apns', 'fetching', 'ready', 'failed']),
    association: member(s.association, ['anonymous', 'pending', 'identified', 'unregistered', 'failed']),
    sync: member(s.sync, ['idle', 'syncing', 'synced', 'failed']),
    authorization: member(s.authorization, ['not_determined', 'authorized', 'denied', 'provisional', 'restricted']),
    displayCapability: member(s.displayCapability, ['enabled', 'app_disabled', 'channel_disabled', 'permission_denied', 'unknown']),
    channelStates: Object.fromEntries(Object.entries(object(s.channelStates)).map(([key, item]) => [key, member(item, ['enabled', 'disabled', 'unknown'])])),
    observedAt: nullableString(s.observedAt), error,
  };
}
export function openFromWire(value: unknown): NotificationOpen {
  const event = object(value);
  const payload = object(event.payload);
  return { payload: { data: stringMap(payload.data), category: nullableString(payload.category), deepLink: nullableString(payload.deepLink) }, actionIdentifier: nullableString(event.actionIdentifier) };
}
