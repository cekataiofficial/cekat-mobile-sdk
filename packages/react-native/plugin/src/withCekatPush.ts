import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import {
  AndroidConfig, IOSConfig, XML, withAndroidManifest, withAppBuildGradle, withBaseMod, withDangerousMod, withEntitlementsPlist,
  withInfoPlist, withPodfile, withSettingsGradle, withStringsXml,
  type ConfigPlugin,
} from 'expo/config-plugins';
import type { PushConfiguration } from '../../build/types';
import { mergeBackupRules, mergeExtraPods, mergeGradleBlock, mergePushManifest, removeGradleBlock, removeLegacyPodfileDelivery, rejectMessagingOwners, removePushService, resolveCoreSources, validateConfiguration, type XmlNode } from './merge';

export interface CekatPushPluginProps {
  /**
   * Cekat Mobile SDK checkout root (android/, ios/, CekatMobile.podspec) to build the native core from source.
   * By default iOS uses the core bundled in this package and Android resolves it from Maven Central.
   */
  corePath?: string;
  configuration: PushConfiguration;
  /** A real host notification icon: monochrome transparent PNG or Android vector XML. */
  androidNotificationIcon?: string;
  /** iOS delivery the native project is configured for. Must match the backend ios_delivery; defaults to APNs. */
  iosDelivery?: 'apns' | 'fcm';
  /** Must match the signed aps-environment; required for APNs delivery. */
  apsEnvironment?: 'development' | 'production';
  /** Select the application target if the Xcode project contains more than one. */
  iosHostTarget?: string;
}

async function configureBackup(platformRoot: string, application: XmlNode, attribute: string, extraction: boolean): Promise<void> {
  if (application.$?.['android:allowBackup'] === 'false' || application.$?.[attribute] === 'false') return;
  const current = application.$?.[attribute];
  const generatedName = extraction ? 'cekat_push_data_extraction_rules' : 'cekat_push_backup_rules';
  let name = generatedName;
  if (current) {
    const match = /^@xml\/([a-z][a-z0-9_]*)$/.exec(current);
    if (!match) throw new Error(`CekatPush: unsupported ${attribute} reference; use a local @xml resource or disable backup.`);
    name = match[1];
  }
  const resources = path.join(platformRoot, 'app/src/main/res');
  const directories = fs.existsSync(resources) ? await fs.promises.readdir(resources, { withFileTypes: true }) : [];
  const files = directories.filter(entry => entry.isDirectory() && /^xml(-|$)/.test(entry.name))
    .map(entry => path.join(resources, entry.name, `${name}.xml`)).filter(file => fs.existsSync(file));
  if (current && files.length === 0) throw new Error(`CekatPush: existing backup resource ${current} not found. Provide its XML in app/src/main/res/xml.`);
  if (!current) {
    const defaultFile = path.join(resources, 'xml', `${name}.xml`);
    if (!files.includes(defaultFile)) files.push(defaultFile);
    application.$ = { ...application.$, [attribute]: `@xml/${name}` };
  }
  for (const file of files) {
    const document = fs.existsSync(file)
      ? await XML.readXMLAsync({ path: file }) as unknown as XmlNode
      : extraction ? { 'data-extraction-rules': {} } : { 'full-backup-content': {} };
    await fs.promises.mkdir(path.dirname(file), { recursive: true });
    await XML.writeXMLAsync({ path: file, xml: mergeBackupRules(document, extraction) });
  }
}

function canonicalPlatformRoot(platformRoot: string, projectRoot: string): string {
  // Native directories exist during prebuild; introspection may run before they are generated.
  return fs.existsSync(platformRoot)
    ? fs.realpathSync(platformRoot)
    : path.resolve(fs.realpathSync(projectRoot), path.relative(projectRoot, platformRoot));
}

const execFileAsync = promisify(execFile);
const extensionTarget = 'CekatNotificationService';

function metadataObject(value: unknown, name: string): Record<string, unknown> {
  if (value === undefined) return {};
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error(`CekatPush: ${name} must be an object.`);
  return value as Record<string, unknown>;
}

function registerExtensionCredentials(config: Parameters<ConfigPlugin>[0], bundleIdentifier: string): void {
  const extra = metadataObject(config.extra, 'extra');
  const eas = metadataObject(extra.eas, 'extra.eas');
  const build = metadataObject(eas.build, 'extra.eas.build');
  const experimental = metadataObject(build.experimental, 'extra.eas.build.experimental');
  const ios = metadataObject(experimental.ios, 'extra.eas.build.experimental.ios');
  const entries = ios.appExtensions ?? [];
  if (!Array.isArray(entries)) throw new Error('CekatPush: extra.eas.build.experimental.ios.appExtensions must be an array.');
  const extensionBundle = `${bundleIdentifier}.${extensionTarget}`;
  let matching = false;
  for (const entry of entries) {
    const item = metadataObject(entry, 'appExtensions entry');
    if (item.targetName !== extensionTarget && item.bundleIdentifier !== extensionBundle) continue;
    if (matching || item.targetName !== extensionTarget || item.bundleIdentifier !== extensionBundle ||
        (item.entitlements !== undefined && Object.keys(metadataObject(item.entitlements, 'extension entitlements')).length !== 0)) {
      throw new Error('CekatPush: conflicting CekatNotificationService EAS app extension metadata; the extension needs its own matching bundle identifier and no entitlements.');
    }
    matching = true;
  }
  config.extra = { ...extra, eas: { ...eas, build: { ...build, experimental: { ...experimental, ios: {
    ...ios, appExtensions: matching ? entries : [...entries, { targetName: extensionTarget, bundleIdentifier: extensionBundle }],
  } } } } };
}

async function installRichNotificationExtension(projectRoot: string, core: string, bundleIdentifier: string, hostTarget?: string): Promise<void> {
  let projects: string[];
  try {
    projects = IOSConfig.Paths.getAllPBXProjectPaths(projectRoot);
  } catch {
    throw new Error('CekatPush: no iOS Xcode project found after prebuild. A single host .xcodeproj under ios/ is required.');
  }
  if (projects.length !== 1) throw new Error('CekatPush: multiple iOS Xcode projects are unsupported by automatic prebuild; use a single host .xcodeproj.');
  const project = fs.realpathSync(path.dirname(projects[0]));
  const script = path.join(core, 'scripts', 'cekat_rich_notifications.rb');
  if (!fs.existsSync(script)) throw new Error(`CekatPush: rich notification installer not found at ${script}. Reinstall the package, or point corePath at a complete SDK checkout.`);
  // CocoaPods can use a different Ruby and isolated gem home from `ruby` on
  // PATH. Evaluate an isolated temporary Podfile in the same environment as pod.
  const temporaryDirectory = await fs.promises.mkdtemp(path.join(os.tmpdir(), 'cekat-rich-notifications-'));
  const podfile = path.join(temporaryDirectory, 'Podfile');
  const args = Buffer.from(JSON.stringify({ script, project, core, bundleIdentifier, hostTarget: hostTarget ?? null })).toString('base64');
  try {
    await fs.promises.writeFile(podfile, `require 'json'\nrequire 'base64'\noptions = JSON.parse(Base64.strict_decode64('${args}'))\nrequire options.fetch('script')\nCekatRichNotifications.install(project_path: options.fetch('project'), sdk_root: options.fetch('core'), expected_bundle_id: options.fetch('bundleIdentifier'), host_target: options['hostTarget'])\n`, { mode: 0o600 });
    await execFileAsync('pod', ['ipc', 'podfile-json', podfile], { cwd: projectRoot });
  } catch (error) {
    const failure = error as NodeJS.ErrnoException & { stderr?: string; stdout?: string };
    const detail = [failure.stderr?.trim(), failure.stdout?.trim()].filter(Boolean).join('\n') || failure.message;
    throw new Error(`CekatPush: failed to install the iOS rich notification extension. CocoaPods with xcodeproj is required; install CocoaPods and ensure pod is on PATH. ${detail}`);
  } finally {
    await fs.promises.rm(temporaryDirectory, { recursive: true, force: true });
  }
}

const withCekatPush: ConfigPlugin<CekatPushPluginProps> = (config, props) => {
  const projectRoot = config._internal?.projectRoot;
  if (!projectRoot) throw new Error('CekatPush: config plugin requires an Expo project root.');
  const configuration = validateConfiguration(props?.configuration);
  // Tracking-only builds need no push setup and leave messaging to the host's own libraries.
  const push = configuration.pushEnabled !== false;
  if (push) rejectMessagingOwners(config, projectRoot);
  const sources = resolveCoreSources(projectRoot, path.resolve(__dirname, '../..'), props.corePath);
  const core = sources.ios;
  const iosDelivery = props.iosDelivery ?? 'apns';
  if (iosDelivery !== 'apns' && iosDelivery !== 'fcm') throw new Error('CekatPush: iosDelivery must be apns or fcm.');
  if (props.apsEnvironment !== undefined && !['development', 'production'].includes(props.apsEnvironment)) throw new Error('CekatPush: apsEnvironment must be development or production.');
  if (push && config.platforms?.includes('ios') !== false && iosDelivery === 'apns' && !props.apsEnvironment) throw new Error('CekatPush: set apsEnvironment to match the signed iOS entitlement for APNs delivery.');
  if (push && config.platforms?.includes('android') !== false && !configuration.android) throw new Error('CekatPush: configuration.android.smallNotificationIcon is required for Android.');
  if (push && config.platforms?.includes('android') !== false && !config.android?.googleServicesFile) throw new Error('CekatPush: set Expo android.googleServicesFile to your real Firebase google-services.json.');
  if (push && config.platforms?.includes('ios') !== false && iosDelivery === 'fcm' && !config.ios?.googleServicesFile) throw new Error('CekatPush: set Expo ios.googleServicesFile to your real Firebase GoogleService-Info.plist for FCM.');
  if (push && config.platforms?.includes('ios') !== false) {
    const bundleIdentifier = config.ios?.bundleIdentifier;
    if (!bundleIdentifier || !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(bundleIdentifier)) {
      throw new Error('CekatPush: set ios.bundleIdentifier to an explicit iOS bundle identifier for extension signing; Xcode variables are not supported in Expo config.');
    }
    if (props.iosHostTarget !== undefined && (typeof props.iosHostTarget !== 'string' || !props.iosHostTarget.trim())) throw new Error('CekatPush: iosHostTarget must be a nonempty Xcode application target name.');
    registerExtensionCredentials(config, bundleIdentifier);
    // The provider for xcodeproj writes before finalized. Wait for all finalized
    // mods too, so the Ruby installer reads their completed project changes.
    config = withBaseMod(config, {
      platform: 'ios', mod: 'finalized',
      async action({ modRequest, ...mod }) {
        const { nextMod, ...request } = modRequest;
        if (!nextMod) throw new Error('CekatPush: missing iOS finalized mod.');
        const result = await nextMod({ ...mod, modRequest: request });
        await installRichNotificationExtension(request.projectRoot, core, bundleIdentifier, props.iosHostTarget);
        return result;
      },
    });
  }
  // The SDK needs API 24+ and iOS 16.4+. Never lower a host's deployment target.
  config = withInfoPlist(config, mod => {
    // A tracking-only build leaves Firebase and remote-notification settings to the host.
    if (push && iosDelivery === 'fcm') {
      if (mod.modResults.FirebaseAppDelegateProxyEnabled === true) throw new Error('CekatPush: FirebaseAppDelegateProxyEnabled must be false; Cekat installs explicit lifecycle forwarding.');
      mod.modResults.FirebaseAppDelegateProxyEnabled = false;
    } else if (push) {
      // Firebase Messaging is always linked. If the app starts Firebase for another product, keep
      // Messaging from swizzling the app delegate and generating FCM tokens; explicit values win.
      mod.modResults.FirebaseAppDelegateProxyEnabled ??= false;
      mod.modResults.FirebaseMessagingAutoInitEnabled ??= false;
    }
    if (push && props.apsEnvironment) {
      const apnsEnvironment = props.apsEnvironment === 'development' ? 'sandbox' : 'production';
      if (mod.modResults.CekatAPNsEnvironment !== undefined && mod.modResults.CekatAPNsEnvironment !== apnsEnvironment) throw new Error('CekatPush: conflicting CekatAPNsEnvironment in Info.plist.');
      mod.modResults.CekatAPNsEnvironment = apnsEnvironment;
    }
    mod.modResults.CekatPushConfiguration = {
      baseUrl: configuration.baseUrl,
      appKey: configuration.appKey,
      sdkKey: configuration.sdkKey,
      eventMetadataKeys: [...(configuration.eventMetadataKeys ?? [])],
      disableTrackDeviceInfo: configuration.disableTrackDeviceInfo ?? false,
      analyticsEnabled: configuration.analyticsEnabled ?? true,
      attributionEnabled: configuration.attributionEnabled ?? true,
      automaticPageTrackingEnabled: configuration.automaticPageTrackingEnabled ?? true,
      pushEnabled: push,
    };
    if (!push) return mod;
    const modes = mod.modResults.UIBackgroundModes ?? [];
    if (!Array.isArray(modes)) throw new Error('CekatPush: UIBackgroundModes must be an array.');
    mod.modResults.UIBackgroundModes = [...new Set([...modes, 'remote-notification'])];
    return mod;
  });
  if (push) config = withEntitlementsPlist(config, mod => {
    const current = mod.modResults['aps-environment'];
    if (current && props.apsEnvironment && current !== props.apsEnvironment) throw new Error('CekatPush: conflicting aps-environment entitlement.');
    mod.modResults['aps-environment'] = current ?? props.apsEnvironment ?? 'production';
    return mod;
  });
  config = withPodfile(config, mod => {
    if (mod.modResults.language !== 'rb') throw new Error('CekatPush: expected a Ruby Podfile.');
    mod.modResults.contents = removeLegacyPodfileDelivery(mod.modResults.contents);
    return mod;
  });
  config = withBaseMod<Record<string, string>>(config, {
    platform: 'ios', mod: 'podfileProperties',
    async action({ modRequest, ...mod }) {
      // A later-registered pod mod can replace the provider's value before this wrapper runs.
      // The provider hasn't written yet, so the file still contains its original input.
      const propertiesFile = path.join(modRequest.platformProjectRoot, 'Podfile.properties.json');
      const originalProperties = fs.existsSync(propertiesFile)
        ? JSON.parse(await fs.promises.readFile(propertiesFile, 'utf8')) as Record<string, string>
        : {};
      const initialPods = mod.modResults['apple.extraPods'];
      const { nextMod, ...request } = modRequest;
      if (!nextMod) throw new Error('CekatPush: missing Podfile properties mod.');
      const result = await nextMod({ ...mod, modRequest: request });
      const relativeCore = path.relative(canonicalPlatformRoot(request.platformProjectRoot, request.projectRoot), core).split(path.sep).join('/');
      result.modResults['apple.extraPods'] = mergeExtraPods(result.modResults['apple.extraPods'], relativeCore, originalProperties['apple.extraPods'], initialPods);
      const deployment = result.modResults['ios.deploymentTarget'];
      if (!deployment || Number.parseFloat(deployment) < 16.4) result.modResults['ios.deploymentTarget'] = '16.4';
      return result;
    },
  });
  config = withStringsXml(config, mod => {
    mod.modResults = AndroidConfig.Strings.setStringItem([{ $: { name: 'cekat_push_configuration', translatable: 'false' }, _: XML.escapeAndroidString(JSON.stringify(configuration)) }], mod.modResults);
    return mod;
  });
  config = withDangerousMod(config, ['android', async mod => {
    const android = configuration.android;
    if (push && android) {
      const resources = path.join(mod.modRequest.platformProjectRoot, 'app/src/main/res');
      if (props.androidNotificationIcon) {
        const iconFile = path.resolve(projectRoot, props.androidNotificationIcon);
        const extension = path.extname(iconFile).toLowerCase();
        if (!['.png', '.xml'].includes(extension) || !fs.existsSync(iconFile)) throw new Error('CekatPush: androidNotificationIcon must be an existing PNG or Android vector XML file.');
        if (extension === '.xml') {
          const icon = await XML.readXMLAsync({ path: iconFile });
          if (!icon.vector) throw new Error('CekatPush: XML notification icon must be an Android vector drawable.');
        } else {
          const bytes = await fs.promises.readFile(iconFile);
          if (!bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) throw new Error('CekatPush: notification PNG has an invalid header.');
        }
        await fs.promises.mkdir(path.join(resources, 'drawable'), { recursive: true });
        await fs.promises.copyFile(iconFile, path.join(resources, 'drawable', `${android.smallNotificationIcon}${extension}`));
      } else {
        const directories = fs.existsSync(resources) ? await fs.promises.readdir(resources) : [];
        let found = false;
        for (const directory of directories.filter(name => /^(drawable|mipmap)(-|$)/.test(name))) {
          const files = await fs.promises.readdir(path.join(resources, directory));
          if (files.some(file => file === `${android.smallNotificationIcon}.xml` || file === `${android.smallNotificationIcon}.png` || file === `${android.smallNotificationIcon}.webp`)) found = true;
        }
        if (!found) throw new Error(`CekatPush: host drawable/mipmap ${android.smallNotificationIcon} not found. Set androidNotificationIcon to a real monochrome notification icon.`);
      }
    }
    return mod;
  }]);
  config = withAndroidManifest(config, mod => {
    const manifest = mod.modResults.manifest;
    const application = AndroidConfig.Manifest.getMainApplicationOrThrow(mod.modResults);
    // Expo's XML object is structurally compatible with the typed merge boundary.
    if (push) mergePushManifest(application as unknown as XmlNode);
    else {
      AndroidConfig.Manifest.ensureToolsAvailable(mod.modResults);
      removePushService(application as unknown as XmlNode);
    }
    manifest['uses-permission'] ??= [];
    for (const permission of push ? ['android.permission.INTERNET', 'android.permission.POST_NOTIFICATIONS'] : ['android.permission.INTERNET']) {
      if (!manifest['uses-permission'].some(item => item.$['android:name'] === permission)) manifest['uses-permission'].push({ $: { 'android:name': permission } });
    }
    return mod;
  });
  // Finalized runs after manifest and all ordinary resource mods, so read their actual output.
  config = withBaseMod(config, {
    platform: 'android', mod: 'finalized',
    async action({ modRequest, ...mod }) {
      const { nextMod, ...request } = modRequest;
      if (!nextMod) throw new Error('CekatPush: missing Android finalized mod.');
      const result = await nextMod({ ...mod, modRequest: request });
      const manifestFile = path.join(request.platformProjectRoot, 'app/src/main/AndroidManifest.xml');
      const nativeManifest = await AndroidConfig.Manifest.readAndroidManifestAsync(manifestFile);
      const application = AndroidConfig.Manifest.getMainApplicationOrThrow(nativeManifest);
      await configureBackup(request.platformProjectRoot, application as unknown as XmlNode, 'android:fullBackupContent', false);
      await configureBackup(request.platformProjectRoot, application as unknown as XmlNode, 'android:dataExtractionRules', true);
      await AndroidConfig.Manifest.writeAndroidManifestAsync(manifestFile, nativeManifest);
      return result;
    },
  });
  config = withSettingsGradle(config, mod => {
    // A source checkout replaces the Maven Central core; android/build.gradle picks :cekat-mobile-core when present.
    if (!sources.android) {
      mod.modResults.contents = removeGradleBlock(mod.modResults.contents, 'cekat-push-core');
      return mod;
    }
    const relativeAndroid = path.relative(canonicalPlatformRoot(mod.modRequest.platformProjectRoot, mod.modRequest.projectRoot), sources.android).split(path.sep).join('/');
    const literal = JSON.stringify(relativeAndroid);
    const body = mod.modResults.language === 'kt'
      ? `include(":cekat-mobile-core")\nproject(":cekat-mobile-core").projectDir = file(${literal})`
      : `include ':cekat-mobile-core'\nproject(':cekat-mobile-core').projectDir = new File(settingsDir, ${literal})`;
    mod.modResults.contents = mergeGradleBlock(mod.modResults.contents, 'cekat-push-core', body);
    return mod;
  });
  config = withAppBuildGradle(config, mod => {
    const body = mod.modResults.language === 'kt'
      ? 'android { compileOptions { isCoreLibraryDesugaringEnabled = true } }\ndependencies { coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5") }'
      : "android { compileOptions { coreLibraryDesugaringEnabled true } }\ndependencies { coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:2.1.5' }";
    mod.modResults.contents = mergeGradleBlock(mod.modResults.contents, 'cekat-push-desugaring', body);
    return mod;
  });
  return config;
};
export default withCekatPush;
