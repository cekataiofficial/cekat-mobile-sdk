import fs from 'node:fs';
import path from 'node:path';
import type { PushConfiguration } from '../../build/types';

export interface XmlNode {
  $?: Record<string, string>;
  service?: XmlNode[];
  'intent-filter'?: XmlNode[];
  action?: XmlNode[];
  exclude?: XmlNode[];
  'full-backup-content'?: XmlNode;
  'data-extraction-rules'?: XmlNode;
  'cloud-backup'?: XmlNode[];
  'device-transfer'?: XmlNode[];
  [key: string]: unknown;
}
export const PUSH_SERVICE = 'ai.cekat.mobile.CekatFirebaseMessagingService';
// The SDK's preferences file keeps its original dev.cekat name so existing installations survive upgrades.
export const BACKUP_FILE = 'dev.cekat.mobile.push.xml';

export function validateConfiguration(configuration: PushConfiguration): PushConfiguration {
  if (!configuration || typeof configuration !== 'object' || Array.isArray(configuration)) throw new Error('CekatPush: configuration is required.');
  const pending: { value: unknown; ancestors: readonly object[] }[] = [{ value: configuration, ancestors: [] }];
  while (pending.length) {
    const { value, ancestors } = pending.pop()!;
    if (value === undefined || typeof value === 'function' || typeof value === 'symbol' || typeof value === 'bigint') throw new Error('CekatPush: configuration must contain serializable values only; runtime token providers do not belong in app config.');
    if (typeof value === 'number' && !Number.isFinite(value)) throw new Error('CekatPush: configuration contains a nonfinite number.');
    if (value && typeof value === 'object') {
      if (ancestors.includes(value)) throw new Error('CekatPush: configuration cannot contain circular object references.');
      const nextAncestors = [...ancestors, value];
      for (const child of Object.values(value)) pending.push({ value: child, ancestors: nextAncestors });
    }
  }
  for (const key of ['baseUrl', 'appKey', 'sdkKey'] as const) {
    if (typeof configuration[key] !== 'string' || !configuration[key].trim()) throw new Error(`CekatPush: configuration.${key} is required.`);
  }
  const url = new URL(configuration.baseUrl);
  if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password || url.search || url.hash) throw new Error('CekatPush: baseUrl must be a plain HTTP(S) URL.');
  const keys = configuration.eventMetadataKeys ?? [];
  if (!Array.isArray(keys) || keys.length > 16 || new Set(keys).size !== keys.length || keys.some(key => typeof key !== 'string' || !key.trim())) throw new Error('CekatPush: eventMetadataKeys requires at most 16 unique nonempty strings.');
  if (configuration.disableTrackDeviceInfo !== undefined && typeof configuration.disableTrackDeviceInfo !== 'boolean') throw new Error('CekatPush: disableTrackDeviceInfo must be a boolean.');
  for (const key of ['analyticsEnabled', 'attributionEnabled', 'automaticPageTrackingEnabled', 'pushEnabled'] as const) {
    if (configuration[key] !== undefined && typeof configuration[key] !== 'boolean') throw new Error(`CekatPush: ${key} must be a boolean.`);
  }
  const android = configuration.android;
  if (android) {
    if (!/^[a-z][a-z0-9_]*$/.test(android.smallNotificationIcon)) throw new Error('CekatPush: Android smallNotificationIcon must be a resource name, not an ID or file path.');
    const channels = android.channels ?? [{ id: 'cekat_default', name: 'Notifications' }];
    if (!Array.isArray(channels) || channels.length === 0 || channels.some(channel => !channel || typeof channel.id !== 'string' || !channel.id.trim() || typeof channel.name !== 'string' || !channel.name.trim()) || new Set(channels.map(channel => channel.id)).size !== channels.length) throw new Error('CekatPush: Android channels must have unique nonempty IDs and names.');
    if (!channels.some(channel => channel.id === (android.defaultChannelId ?? 'cekat_default'))) throw new Error('CekatPush: defaultChannelId must reference a configured channel.');
    if (android.notificationColor !== undefined && (!Number.isInteger(android.notificationColor) || android.notificationColor < -2147483648 || android.notificationColor > 2147483647)) throw new Error('CekatPush: notificationColor must be a signed 32-bit ARGB integer.');
  }
  // Only wire fields; caller functions/unknown fields are never written into a native config.
  return {
    baseUrl: configuration.baseUrl, appKey: configuration.appKey, sdkKey: configuration.sdkKey,
    eventMetadataKeys: [...keys],
    disableTrackDeviceInfo: configuration.disableTrackDeviceInfo ?? false,
    analyticsEnabled: configuration.analyticsEnabled ?? true,
    attributionEnabled: configuration.attributionEnabled ?? true,
    automaticPageTrackingEnabled: configuration.automaticPageTrackingEnabled ?? true,
    pushEnabled: configuration.pushEnabled ?? true,
    ...(android ? { android: {
      smallNotificationIcon: android.smallNotificationIcon,
      ...(android.launchActivityClassName ? { launchActivityClassName: android.launchActivityClassName } : {}),
      channels: android.channels ?? [{ id: 'cekat_default', name: 'Notifications' }],
      defaultChannelId: android.defaultChannelId ?? 'cekat_default',
      ...(android.notificationColor !== undefined ? { notificationColor: android.notificationColor } : {}),
    } } : {}),
  };
}

export interface CoreSources {
  /** Directory with CekatMobile.podspec, ios/Sources and scripts/: the package's bundled ios-core/ or an SDK checkout. */
  ios: string;
  /** The checkout's android/cekat-mobile module. Unset when the app resolves ai.cekat:cekat-mobile from Maven Central. */
  android?: string;
}

const hasIosCore = (directory: string) => fs.existsSync(path.join(directory, 'CekatMobile.podspec')) && fs.existsSync(path.join(directory, 'ios', 'Sources', 'CekatMobile'));
const isCheckout = (directory: string) => hasIosCore(directory) && fs.existsSync(path.join(directory, 'android', 'settings.gradle.kts'));

function checkoutSources(directory: string): CoreSources {
  const root = fs.realpathSync(directory);
  return { ios: root, android: path.join(root, 'android', 'cekat-mobile') };
}

/**
 * The published package builds iOS from its bundled ios-core/ and Android from Maven Central.
 * An SDK checkout (corePath, or the repository this package sits in) supplies both from source instead.
 */
export function resolveCoreSources(projectRoot: string, packageRoot: string, configured?: string): CoreSources {
  if (configured) {
    const checkout = path.resolve(projectRoot, configured);
    if (!isCheckout(checkout)) throw new Error(`CekatPush: corePath ${configured} is not a Cekat Mobile SDK checkout (CekatMobile.podspec, android/ and ios/ not found).`);
    return checkoutSources(checkout);
  }
  const repository = path.resolve(packageRoot, '../..');
  if (isCheckout(repository)) return checkoutSources(repository);
  const bundled = path.join(packageRoot, 'ios-core');
  if (hasIosCore(bundled)) return { ios: fs.realpathSync(bundled) };
  throw new Error('CekatPush: the bundled iOS core (ios-core/) is missing from this package. Reinstall @cekatai/react-native-push, or set corePath to a Cekat Mobile SDK checkout.');
}

export function rejectMessagingOwners(config: { plugins?: unknown[] }, projectRoot: string): void {
  const competitors = ['expo-notifications', '@react-native-firebase/messaging'];
  const manifestFile = path.join(projectRoot, 'package.json');
  const manifest = fs.existsSync(manifestFile) ? JSON.parse(fs.readFileSync(manifestFile, 'utf8')) : {};
  const installed = { ...manifest.dependencies, ...manifest.devDependencies, ...manifest.optionalDependencies };
  for (const name of competitors) {
    if (name in installed || (config.plugins ?? []).some(plugin => (Array.isArray(plugin) ? plugin[0] : plugin) === name)) {
      throw new Error(`CekatPush: ${name} is another messaging owner. Remove it and use only Cekat native messaging, or integrate a single host-owned native forwarding service manually; automatic prebuild refuses competing owners.`);
    }
  }
}

export function mergePushManifest(application: XmlNode): void {
  const services: XmlNode[] = application.service ?? [];
  const owners = services.filter(service => service.$?.['tools:node'] !== 'remove' && (service['intent-filter'] ?? []).some((filter: XmlNode) => (filter.action ?? []).some((action: XmlNode) => action.$?.['android:name'] === 'com.google.firebase.MESSAGING_EVENT')));
  if (owners.some(service => service.$?.['android:name'] !== PUSH_SERVICE)) throw new Error('CekatPush: another Android MESSAGING_EVENT service already owns delivery. Integrate forwarding manually rather than installing two services.');
  const current = services.find(service => service.$?.['android:name'] === PUSH_SERVICE);
  if (current?.$?.['tools:node'] === 'remove') throw new Error('CekatPush: the host removes the Cekat messaging service. If it was left by an earlier pushEnabled: false build, run `npx expo prebuild --clean`; otherwise use manual native integration instead of this plugin.');
  if (current) {
    current.$ = { ...current.$, 'android:exported': 'false' };
    if (!owners.includes(current)) current['intent-filter'] = [...(current['intent-filter'] ?? []), { action: [{ $: { 'android:name': 'com.google.firebase.MESSAGING_EVENT' } }] }];
  } else application.service = [...services, { $: { 'android:name': PUSH_SERVICE, 'android:exported': 'false' }, 'intent-filter': [{ action: [{ $: { 'android:name': 'com.google.firebase.MESSAGING_EVENT' } }] }] }];
}

/** Tracking-only builds remove Cekat's FCM service so another messaging library can own delivery. */
export function removePushService(application: XmlNode): void {
  const services: XmlNode[] = application.service ?? [];
  application.service = [...services.filter(service => service.$?.['android:name'] !== PUSH_SERVICE),
    { $: { 'android:name': PUSH_SERVICE, 'tools:node': 'remove' } }];
}

export function mergeBackupRules(document: XmlNode, extraction: boolean): XmlNode {
  const exclude = (rules: XmlNode): void => {
    const exclusions: XmlNode[] = rules.exclude ?? [];
    if (!exclusions.some(item => item.$?.domain === 'sharedpref' && item.$?.path === BACKUP_FILE)) rules.exclude = [...exclusions, { $: { domain: 'sharedpref', path: BACKUP_FILE } }];
  };
  const rootName = extraction ? 'data-extraction-rules' : 'full-backup-content';
  const rawRoot: unknown = document[rootName];
  if (rawRoot === '') document[rootName] = {};
  if (extraction) {
    const root = document['data-extraction-rules'];
    if (!root || typeof root !== 'object') throw new Error('CekatPush: expected data-extraction-rules XML root.');
    for (const key of ['cloud-backup', 'device-transfer'] as const) {
      root[key] ??= [{}];
      if (!Array.isArray(root[key])) throw new Error('CekatPush: backup sections must be XML nodes.');
      for (const [index, rules] of (root[key] ?? []).entries()) {
        if ((rules as unknown) === '') root[key]![index] = {};
        exclude(root[key]![index]);
      }
    }
  } else {
    const root = document['full-backup-content'];
    if (!root || typeof root !== 'object') throw new Error('CekatPush: expected full-backup-content XML root.');
    exclude(root);
  }
  return document;
}

export function mergeExtraPods(serialized: string | undefined, corePath: string, ...earlierSources: (string | undefined)[]): string {
  const pods: Array<Record<string, unknown> & { name: string }> = [];
  const indices = new Map<string, number>();
  // Later mods take precedence for the same pod, while unrelated host pods survive.
  for (const source of [...earlierSources, serialized]) {
    const entries = source ? JSON.parse(source) : [];
    if (!Array.isArray(entries) || entries.some(pod => !pod || typeof pod !== 'object' || typeof pod.name !== 'string')) throw new Error('CekatPush: apple.extraPods must be a JSON array of named pod dependencies.');
    for (const pod of entries) {
      if (pod.name === 'CekatMobile' && (pod.path !== corePath || pod.git || pod.podspec || pod.source)) throw new Error('CekatPush: apple.extraPods already declares CekatMobile from a different source.');
      const index = indices.get(pod.name);
      if (index === undefined) { indices.set(pod.name, pods.length); pods.push(pod); }
      else pods[index] = pod;
    }
  }
  if (!indices.has('CekatMobile')) pods.push({ name: 'CekatMobile', path: corePath });
  // CekatMobile always depends on Firebase Messaging. Its Swift pods need modular headers when
  // CocoaPods uses static libraries.
  for (const name of ['FirebaseCore', 'FirebaseCoreInternal', 'FirebaseMessaging', 'GoogleUtilities']) {
    const pod = pods.find((entry: { name: string }) => entry.name === name);
    if (pod) pod.modular_headers = true;
    else pods.push({ name, modular_headers: true, cekatGenerated: true });
  }
  return JSON.stringify(pods);
}

/** Remove the Podfile block that earlier versions wrote to switch Firebase on; CekatMobile now always includes it. */
export function removeLegacyPodfileDelivery(source: string): string {
  const start = '# @generated begin cekat-push-ios-delivery';
  const end = '# @generated end cekat-push-ios-delivery';
  const startIndex = source.indexOf(start);
  const endIndex = source.indexOf(end);
  if ((startIndex < 0) !== (endIndex < 0) || (startIndex >= 0 && endIndex < startIndex)) throw new Error('CekatPush: malformed ios delivery Podfile block.');
  if (startIndex < 0) return source;
  return `${source.slice(0, startIndex)}${source.slice(endIndex + end.length).replace(/^\r?\n/, '')}`;
}

/** Replace only our marked Gradle block; preserve all host content. */
export function removeGradleBlock(source: string, name: string): string {
  const start = `// @generated begin ${name}`;
  const end = `// @generated end ${name}`;
  const startIndex = source.indexOf(start);
  const endIndex = source.indexOf(end);
  if ((startIndex < 0) !== (endIndex < 0) || (startIndex >= 0 && endIndex < startIndex)) throw new Error(`CekatPush: malformed ${name} generated block.`);
  if (startIndex < 0) return source;
  return `${source.slice(0, startIndex).trimEnd()}\n${source.slice(endIndex + end.length).replace(/^\r?\n/, '')}`;
}

export function mergeGradleBlock(source: string, name: string, body: string): string {
  const start = `// @generated begin ${name}`;
  const end = `// @generated end ${name}`;
  const startIndex = source.indexOf(start);
  const endIndex = source.indexOf(end);
  if ((startIndex < 0) !== (endIndex < 0) || (startIndex >= 0 && endIndex < startIndex)) throw new Error(`CekatPush: malformed ${name} generated block.`);
  const block = `${start}\n${body}\n${end}\n`;
  if (startIndex < 0) return `${source.trimEnd()}\n\n${block}`;
  return `${source.slice(0, startIndex)}${block}${source.slice(endIndex + end.length).replace(/^\r?\n/, '')}`;
}
