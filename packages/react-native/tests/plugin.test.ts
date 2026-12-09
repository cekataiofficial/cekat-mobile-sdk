import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { AndroidConfig, compileModsAsync, withAndroidManifest, withDangerousMod, withFinalizedMod, withXcodeProject, XML, type ExportedConfig } from 'expo/config-plugins';
import withBuildProperties from 'expo-build-properties';
import withCekatPush from '../plugin/src/withCekatPush';
import { BACKUP_FILE, mergeBackupRules, mergeExtraPods, mergeGradleBlock, mergePushManifest, PUSH_SERVICE, rejectMessagingOwners, removeGradleBlock, removeLegacyPodfileDelivery, resolveCoreSources, validateConfiguration, type XmlNode } from '../plugin/src/merge';

const configuration = { baseUrl: 'https://push.example.test/v1', appKey: 'app', sdkKey: 'sdk', android: { smallNotificationIcon: 'ic_push' } };

test('configuration metadata/icon/channel boundaries reject invalid native bootstrap', () => {
  assert.equal(validateConfiguration(configuration).android?.defaultChannelId, 'cekat_default');
  assert.throws(() => validateConfiguration({ ...configuration, eventMetadataKeys: ['duplicate', 'duplicate'] }), /16 unique/);
  assert.throws(() => validateConfiguration({ ...configuration, eventMetadataKeys: Array.from({ length: 17 }, (_, index) => `key${index}`) }), /16 unique/);
  assert.throws(() => validateConfiguration({ ...configuration, android: { smallNotificationIcon: '123' } }), /resource name/);
  assert.throws(() => validateConfiguration({ ...configuration, sdkKey: (() => 'runtime-key') as unknown as string }), /serializable/);
  assert.throws(() => validateConfiguration({ ...configuration, android: { smallNotificationIcon: 'ic_push', channels: [{ id: 'orders', name: 'Orders' }], defaultChannelId: 'other' } }), /reference a configured/);
  assert.throws(() => validateConfiguration({ ...configuration, disableTrackDeviceInfo: 'true' as unknown as boolean }), /must be a boolean/);
  for (const key of ['analyticsEnabled', 'attributionEnabled', 'automaticPageTrackingEnabled'] as const) {
    assert.throws(() => validateConfiguration({ ...configuration, [key]: 'false' }), /must be a boolean/);
    assert.equal(validateConfiguration(configuration)[key], true);
    assert.equal(validateConfiguration({ ...configuration, [key]: false })[key], false);
  }
});

test('backup exclusions preserve host include/exclude and transfer settings idempotently', () => {
  const extraction: XmlNode = { 'data-extraction-rules': {
    'cloud-backup': [{ $: { disableIfNoEncryptionCapabilities: 'true' }, include: [{ $: { domain: 'file', path: 'host-files' } }], exclude: [{ $: { domain: 'database', path: 'private.db' } }] }],
    'device-transfer': [{ include: [{ $: { domain: 'file', path: 'settings' } }] }],
  } };
  const before = structuredClone(extraction);
  mergeBackupRules(extraction, true);
  mergeBackupRules(extraction, true);
  const root = extraction['data-extraction-rules']!;
  assert.deepEqual(root['cloud-backup']![0].include, before['data-extraction-rules']!['cloud-backup']![0].include);
  assert.equal(root['cloud-backup']![0].$?.disableIfNoEncryptionCapabilities, 'true');
  assert.deepEqual(root['cloud-backup']![0].exclude, [{ $: { domain: 'database', path: 'private.db' } }, { $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
  assert.deepEqual(root['device-transfer']![0].exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
  const legacy: XmlNode = { 'full-backup-content': { include: [{ $: { domain: 'file', path: 'host' } }] } };
  mergeBackupRules(legacy, false);
  assert.deepEqual(legacy['full-backup-content']?.exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
});

test('one messaging owner and unrelated services are preserved', () => {
  const application: XmlNode = { $: { 'android:usesCleartextTraffic': 'false' }, service: [{ $: { 'android:name': 'host.UnrelatedService' } }] };
  const emptyParsedRoot = { 'full-backup-content': '' } as unknown as XmlNode;
  assert.deepEqual(mergeBackupRules(emptyParsedRoot, false)['full-backup-content']?.exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
  mergePushManifest(application);
  mergePushManifest(application);
  assert.equal(application.service?.length, 2);
  assert.equal(application.$?.['android:usesCleartextTraffic'], 'false');
  assert.equal(application.service?.[1].$?.['android:name'], PUSH_SERVICE);
  const conflicting: XmlNode = { service: [{ $: { 'android:name': 'host.Messaging' }, 'intent-filter': [{ action: [{ $: { 'android:name': 'com.google.firebase.MESSAGING_EVENT' } }] }] }] };
  assert.throws(() => mergePushManifest(conflicting), /another Android/);
});

test('extra pods retain host dependencies, local paths and modular header compatibility', () => {
  const host = [{ name: 'HostPod', path: '../host', configurations: ['Release'] }];
  const merged = mergeExtraPods(JSON.stringify(host), '../../../');
  const parsed = JSON.parse(merged);
  assert.deepEqual(parsed[0], host[0]);
  assert.deepEqual(parsed.find((pod: { name: string }) => pod.name === 'CekatMobile'), { name: 'CekatMobile', path: '../../../' });
  assert.equal(parsed.find((pod: { name: string }) => pod.name === 'FirebaseMessaging').modular_headers, true);
  assert.equal(mergeExtraPods(merged, '../../../'), merged);
  assert.throws(() => mergeExtraPods(merged, '../different-core'), /different source/);
  const hostFirebase = [{ name: 'FirebaseCore', configurations: ['Debug'] }];
  assert.deepEqual(JSON.parse(mergeExtraPods(JSON.stringify(hostFirebase), '../../../'))[0], { ...hostFirebase[0], modular_headers: true });
});

test('Podfile delivery block from earlier versions is removed and the host Podfile is kept', () => {
  const source = "require 'json'\ntarget 'Host' do\n  use_expo_modules!\nend\n";
  assert.equal(removeLegacyPodfileDelivery(source), source);
  const legacy = `# @generated begin cekat-push-ios-delivery\nENV['CEKAT_IOS_FIREBASE'] = '1'\n# @generated end cekat-push-ios-delivery\n${source}`;
  assert.equal(removeLegacyPodfileDelivery(legacy), source);
  assert.throws(() => removeLegacyPodfileDelivery('# @generated begin cekat-push-ios-delivery\n'), /malformed/);
});

test('Gradle block replacement does not touch existing host configuration', () => {
  const source = "pluginManagement { repositories { google() } }\nrootProject.name = 'Host'\n";
  const merged = mergeGradleBlock(source, 'cekat-push-core', 'includeBuild(file("../../android"))');
  assert.ok(merged.startsWith(source));
  assert.equal(mergeGradleBlock(merged, 'cekat-push-core', 'includeBuild(file("../../android"))'), merged);
  assert.throws(() => mergeGradleBlock('// @generated begin cekat-push-core\n', 'cekat-push-core', 'new'), /malformed/);
});

test('published packages use the bundled iOS core and Maven Central; a surrounding checkout wins', () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'cekat-plugin-'));
  try {
    const project = path.join(directory, 'app');
    const packageRoot = path.join(project, 'node_modules/@cekatai/react-native-push');
    fs.mkdirSync(packageRoot, { recursive: true });
    assert.throws(() => resolveCoreSources(project, packageRoot), /bundled iOS core \(ios-core\/\) is missing/);
    const bundled = path.join(packageRoot, 'ios-core');
    fs.mkdirSync(path.join(bundled, 'ios/Sources/CekatMobile'), { recursive: true });
    fs.writeFileSync(path.join(bundled, 'CekatMobile.podspec'), 'Pod::Spec.new');
    assert.deepEqual(resolveCoreSources(project, packageRoot), { ios: fs.realpathSync(bundled) });

    const repository = path.join(directory, 'sdk');
    const inRepository = path.join(repository, 'packages/react-native');
    fs.mkdirSync(path.join(inRepository, 'ios-core/ios/Sources/CekatMobile'), { recursive: true });
    fs.writeFileSync(path.join(inRepository, 'ios-core/CekatMobile.podspec'), 'Pod::Spec.new');
    fs.mkdirSync(path.join(repository, 'android'), { recursive: true });
    fs.mkdirSync(path.join(repository, 'ios/Sources/CekatMobile'), { recursive: true });
    fs.writeFileSync(path.join(repository, 'CekatMobile.podspec'), 'Pod::Spec.new');
    fs.writeFileSync(path.join(repository, 'android/settings.gradle.kts'), '');
    const real = fs.realpathSync(repository);
    assert.deepEqual(resolveCoreSources(project, inRepository), { ios: real, android: path.join(real, 'android/cekat-mobile') });
  } finally { fs.rmSync(directory, { recursive: true, force: true }); }
});

test('the source core Gradle block is removed when the app switches to Maven Central', () => {
  const settings = 'include(":app")\n';
  const merged = mergeGradleBlock(settings, 'cekat-push-core', 'include(":cekat-mobile-core")');
  assert.equal(removeGradleBlock(merged, 'cekat-push-core'), settings);
  assert.equal(removeGradleBlock(settings, 'cekat-push-core'), settings);
  assert.throws(() => removeGradleBlock('// @generated begin cekat-push-core\n', 'cekat-push-core'), /malformed/);
});

test('local checkout resolution requires real native sources and competitors fail clearly', () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'cekat-plugin-'));
  try {
    const project = path.join(directory, 'app');
    const core = path.join(directory, 'core');
    fs.mkdirSync(project);
    fs.mkdirSync(path.join(core, 'android'), { recursive: true });
    fs.mkdirSync(path.join(core, 'ios/Sources/CekatMobile'), { recursive: true });
    assert.throws(() => resolveCoreSources(project, project, '../core'), /not a Cekat Mobile SDK checkout/);
    fs.writeFileSync(path.join(core, 'CekatMobile.podspec'), 'Pod::Spec.new');
    fs.writeFileSync(path.join(core, 'android/settings.gradle.kts'), 'include(":cekat-mobile")');
    const real = fs.realpathSync(core);
    assert.deepEqual(resolveCoreSources(project, project, '../core'), { ios: real, android: path.join(real, 'android/cekat-mobile') });
    fs.writeFileSync(path.join(project, 'package.json'), JSON.stringify({ dependencies: { 'expo-notifications': '~58.0.0' } }));
    assert.throws(() => rejectMessagingOwners({}, project), /another messaging owner/);
  } finally { fs.rmSync(directory, { recursive: true, force: true }); }
});

interface ExpoProjectFixture { directory: string; project: string; core: string; config: ExportedConfig }

function createExpoProject(): ExpoProjectFixture {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'cekat-expo-plugin-'));
  const project = path.join(directory, 'app');
  const core = path.join(directory, 'core');
  fs.mkdirSync(path.join(project, 'android/app/src/main/res/drawable'), { recursive: true });
  fs.mkdirSync(path.join(project, 'ios'), { recursive: true });
  fs.mkdirSync(path.join(core, 'android'), { recursive: true });
  fs.mkdirSync(path.join(core, 'ios/Sources/CekatMobile'), { recursive: true });
  fs.writeFileSync(path.join(core, 'CekatMobile.podspec'), 'Pod::Spec.new');
  fs.writeFileSync(path.join(core, 'android/settings.gradle.kts'), '');
  fs.writeFileSync(path.join(project, 'package.json'), '{}');
  fs.writeFileSync(path.join(project, 'android/app/src/main/res/drawable/ic_push.xml'), '<vector/>');
  fs.writeFileSync(path.join(project, 'android/app/src/main/AndroidManifest.xml'), '<manifest xmlns:android="http://schemas.android.com/apk/res/android"><application android:name=".MainApplication" android:allowBackup="true"/></manifest>');
  return { directory, project, core, config: {
    name: 'Host', slug: 'host', platforms: ['android', 'ios'],
    android: { package: 'test.host', googleServicesFile: './google-services.json' },
    ios: { bundleIdentifier: 'test.host', googleServicesFile: './GoogleService-Info.plist' },
    _internal: { projectRoot: project },
  } };
}

test('EAS extension metadata is registered early without disturbing host or other extensions', () => {
  const fixture = createExpoProject();
  try {
    const hostExtension = { targetName: 'Share', bundleIdentifier: 'test.host.share', entitlements: { 'keychain-access-groups': ['group'] } };
    const source = { extra: { unrelated: 'keep', eas: { projectId: 'project', build: { experimental: { ios: { appExtensions: [hostExtension] } } } } } };
    let config = withCekatPush({ ...fixture.config, ...source }, { corePath: '../core', configuration, apsEnvironment: 'development' });
    const expected = { targetName: 'CekatNotificationService', bundleIdentifier: 'test.host.CekatNotificationService' };
    assert.deepEqual(config.extra?.eas.build.experimental.ios.appExtensions, [hostExtension, expected]);
    assert.equal(config.extra?.unrelated, 'keep');
    assert.equal(config.extra?.eas.projectId, 'project');
    config = withCekatPush(config, { corePath: '../core', configuration, apsEnvironment: 'development' });
    assert.deepEqual(config.extra?.eas.build.experimental.ios.appExtensions, [hostExtension, expected]);
    for (const conflicting of [
      { targetName: expected.targetName, bundleIdentifier: 'test.host.old' },
      { targetName: 'Other', bundleIdentifier: expected.bundleIdentifier },
      { ...expected, entitlements: { 'aps-environment': 'production' } },
    ]) {
      assert.throws(() => withCekatPush({ ...fixture.config, mods: undefined, extra: { eas: { build: { experimental: { ios: { appExtensions: [conflicting] } } } } } }, { corePath: '../core', configuration, apsEnvironment: 'development' }), /conflicting.*EAS/);
    }
    for (const bundleIdentifier of ['', '$(PRODUCT_BUNDLE_IDENTIFIER)', 'test..host']) {
      assert.throws(() => withCekatPush({ ...fixture.config, mods: undefined, ios: { bundleIdentifier } }, { corePath: '../core', configuration, apsEnvironment: 'development' }), /explicit iOS bundle identifier/);
    }
    const androidOnly = withCekatPush({ ...fixture.config, mods: undefined, platforms: ['android'], ios: undefined }, { corePath: '../core', configuration });
    assert.equal(androidOnly.extra?.eas?.build?.experimental?.ios?.appExtensions, undefined);
    assert.equal(androidOnly.mods?.ios?.finalized, undefined);
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

function prepareRichExtensionFixture(fixture: ExpoProjectFixture): { project: string; log: string } {
  const project = path.join(fixture.project, 'ios/Host.xcodeproj');
  const script = path.join(fixture.core, 'scripts/cekat_rich_notifications.rb');
  const bin = path.join(fixture.directory, 'bin');
  const log = path.join(fixture.directory, 'invocations.jsonl');
  fs.mkdirSync(project, { recursive: true });
  fs.mkdirSync(path.dirname(script), { recursive: true });
  fs.mkdirSync(bin);
  // The real Expo xcodeproj provider parses and rewrites this project before finalized.
  fs.writeFileSync(path.join(project, 'project.pbxproj'), '// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {}; rootObject = 000000000000000000000001; }\n');
  fs.writeFileSync(script, `require 'json'
module CekatRichNotifications
  def self.install(project_path:, sdk_root:, expected_bundle_id:, host_target:)
    options = { script: __FILE__, project: project_path, core: sdk_root, bundleIdentifier: expected_bundle_id, hostTarget: host_target }
    podfile = ENV.fetch('CEKAT_TEST_PODFILE')
    seen = { args: JSON.parse(ENV.fetch('CEKAT_TEST_ARGS')), options: options, input: File.read(File.join(project_path, 'project.pbxproj')), cwd: Dir.pwd, mode: File.stat(podfile).mode & 0777 }
    File.open(ENV.fetch('CEKAT_TEST_LOG'), 'a') { |file| file.puts(JSON.generate(seen)) }
    raise 'installer rejected host conflict' if File.exist?(ENV.fetch('CEKAT_TEST_FAILURE'))
    require 'fileutils'
    output = File.join(File.dirname(project_path), 'CekatNotificationService')
    FileUtils.mkdir_p(output)
    File.write(File.join(output, 'generated.txt'), sdk_root)
  end
end
`);
  fs.writeFileSync(path.join(bin, 'pod'), `#!${process.execPath}\n` + `
const child = require('node:child_process');
const args = process.argv.slice(2);
if (args[0] !== 'ipc' || args[1] !== 'podfile-json' || args.length !== 3) throw new Error('invalid invocation');
const result = child.spawnSync('ruby', ['-e', 'load ARGV.fetch(0)', args[2]], {
  encoding: 'utf8', env: { ...process.env, CEKAT_TEST_ARGS: JSON.stringify(args), CEKAT_TEST_PODFILE: args[2], CEKAT_TEST_LOG: ${JSON.stringify(log)}, CEKAT_TEST_FAILURE: ${JSON.stringify(path.join(fixture.directory, 'fail'))} },
});
if (result.error) throw result.error;
process.stdout.write(result.stdout);
process.stderr.write(result.stderr);
process.exit(result.status ?? 1);
`);
  fs.chmodSync(path.join(bin, 'pod'), 0o755);
  return { project, log };
}

test('iOS installer runs after written Xcode and finalized mods, repeats cleanly and reports CocoaPods failures', async () => {
  const fixture = createExpoProject();
  const originalPath = process.env.PATH;
  try {
    const native = prepareRichExtensionFixture(fixture);
    process.env.PATH = `${path.join(fixture.directory, 'bin')}${path.delimiter}${originalPath ?? ''}`;
    for (const hostFirst of [true, false]) {
      let config: ExportedConfig = { ...fixture.config, mods: undefined };
      const hostPlugin = (input: ExportedConfig): ExportedConfig => {
        input = withXcodeProject(input, mod => {
          mod.modResults.hash.project.objectVersion = 57;
          return mod;
        });
        return withFinalizedMod(input, ['ios', async mod => {
          const file = path.join(native.project, 'project.pbxproj');
          const project = fs.readFileSync(file, 'utf8');
          assert.match(project, /objectVersion = 57;/);
          fs.writeFileSync(file, project.replace('objectVersion = 57;', 'objectVersion = 58;'));
          return mod;
        }]);
      };
      const cekat = (input: ExportedConfig) => withCekatPush(input, { corePath: '../core', configuration, apsEnvironment: 'development', iosHostTarget: 'Host' });
      config = hostFirst ? cekat(hostPlugin(config)) : hostPlugin(cekat(config));
      config.mods!.ios = { xcodeproj: config.mods!.ios!.xcodeproj, finalized: config.mods!.ios!.finalized };
      await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios'] });
    }
    const invocations = fs.readFileSync(native.log, 'utf8').trim().split('\n').map(line => JSON.parse(line));
    assert.equal(invocations.length, 2);
    for (const invocation of invocations) {
      assert.match(invocation.input, /objectVersion = 58;/);
      assert.deepEqual(invocation.options, { script: path.join(fs.realpathSync(fixture.core), 'scripts/cekat_rich_notifications.rb'), project: fs.realpathSync(native.project), core: fs.realpathSync(fixture.core), bundleIdentifier: 'test.host', hostTarget: 'Host' });
      assert.equal(invocation.cwd, fs.realpathSync(fixture.project));
      assert.equal(invocation.mode, 0o600);
      assert.equal(fs.existsSync(path.dirname(invocation.args[2])), false);
    }
    assert.equal(fs.readFileSync(path.join(fixture.project, 'ios/CekatNotificationService/generated.txt'), 'utf8'), fs.realpathSync(fixture.core));
    fs.rmSync(path.join(fixture.project, 'ios/CekatNotificationService'), { recursive: true });
    const clean = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, apsEnvironment: 'development' });
    clean.mods!.ios = { finalized: clean.mods!.ios!.finalized };
    await compileModsAsync(clean, { projectRoot: fixture.project, platforms: ['ios'] });
    assert.equal(fs.existsSync(path.join(fixture.project, 'ios/CekatNotificationService/generated.txt')), true);
    fs.writeFileSync(path.join(fixture.directory, 'fail'), '');
    const failing = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, apsEnvironment: 'development' });
    failing.mods!.ios = { finalized: failing.mods!.ios!.finalized };
    await assert.rejects(compileModsAsync(failing, { projectRoot: fixture.project, platforms: ['ios'] }), /installer rejected host conflict/);
    const last = JSON.parse(fs.readFileSync(native.log, 'utf8').trim().split('\n').pop()!);
    assert.equal(fs.existsSync(path.dirname(last.args[2])), false);
  } finally {
    process.env.PATH = originalPath;
    fs.rmSync(fixture.directory, { recursive: true, force: true });
  }
});

test('iOS installer refuses missing SDK script and ambiguous native projects', async () => {
  const fixture = createExpoProject();
  try {
    const native = prepareRichExtensionFixture(fixture);
    fs.rmSync(path.join(fixture.core, 'scripts/cekat_rich_notifications.rb'));
    let config = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, apsEnvironment: 'development' });
    config.mods!.ios = { finalized: config.mods!.ios!.finalized };
    await assert.rejects(compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios'] }), /installer not found/);
    const second = path.join(fixture.project, 'ios/Other.xcodeproj');
    fs.mkdirSync(second);
    fs.copyFileSync(path.join(native.project, 'project.pbxproj'), path.join(second, 'project.pbxproj'));
    config = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, apsEnvironment: 'development' });
    config.mods!.ios = { finalized: config.mods!.ios!.finalized };
    await assert.rejects(compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios'] }), /multiple iOS Xcode projects/);
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

test('APNs prebuild needs no Firebase configuration, keeps idle Firebase quiet and configures the signed environment', async () => {
  for (const apsEnvironment of ['development', 'production'] as const) {
    const fixture = createExpoProject();
    try {
      fixture.config.ios = { bundleIdentifier: 'test.host' };
      fs.writeFileSync(path.join(fixture.project, 'ios/Podfile'), "require 'json'\ntarget 'Host' do\n  use_expo_modules!\nend\n");
      const config = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, iosDelivery: 'apns', apsEnvironment });
      const ios = config.mods!.ios!;
      config.mods!.ios = { infoPlist: ios.infoPlist, entitlements: ios.entitlements };
      const introspected = await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios'], introspect: true });
      assert.equal(introspected._internal!.modResults.ios.infoPlist.CekatAPNsEnvironment, apsEnvironment === 'development' ? 'sandbox' : 'production');
      assert.equal(introspected._internal!.modResults.ios.infoPlist.FirebaseAppDelegateProxyEnabled, false);
      assert.equal(introspected._internal!.modResults.ios.infoPlist.FirebaseMessagingAutoInitEnabled, false);
      assert.equal(introspected._internal!.modResults.ios.entitlements['aps-environment'], apsEnvironment);
      const podConfig = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, iosDelivery: 'apns', apsEnvironment });
      podConfig.mods!.ios = { podfile: podConfig.mods!.ios!.podfile, podfileProperties: podConfig.mods!.ios!.podfileProperties };
      await compileModsAsync(podConfig, { projectRoot: fixture.project, platforms: ['ios'] });
      assert.equal(fs.readFileSync(path.join(fixture.project, 'ios/Podfile'), 'utf8'), "require 'json'\ntarget 'Host' do\n  use_expo_modules!\nend\n");
      const properties = JSON.parse(fs.readFileSync(path.join(fixture.project, 'ios/Podfile.properties.json'), 'utf8'));
      const pods = JSON.parse(properties['apple.extraPods']);
      assert.deepEqual(pods[0], { name: 'CekatMobile', path: '../../core' });
      assert.equal(pods.find((pod: { name: string }) => pod.name === 'FirebaseMessaging').modular_headers, true);
    } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
  }
});

test('FCM prebuild disables Firebase swizzling and both delivery modes keep Firebase pod compatibility', async () => {
  const fixture = createExpoProject();
  try {
    fs.writeFileSync(path.join(fixture.project, 'ios/Podfile'), "require 'json'\ntarget 'Host' do\n  use_expo_modules!\nend\n");
    const fcm = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, iosDelivery: 'fcm', apsEnvironment: 'development' });
    const ios = fcm.mods!.ios!;
    fcm.mods!.ios = { infoPlist: ios.infoPlist };
    const introspected = await compileModsAsync(fcm, { projectRoot: fixture.project, platforms: ['ios'], introspect: true });
    assert.equal(introspected._internal!.modResults.ios.infoPlist.FirebaseAppDelegateProxyEnabled, false);
    assert.equal(introspected._internal!.modResults.ios.infoPlist.FirebaseMessagingAutoInitEnabled, undefined);
    assert.equal(introspected._internal!.modResults.ios.infoPlist.CekatAPNsEnvironment, 'sandbox');
    const podConfig = withCekatPush({ ...fixture.config, mods: undefined }, { corePath: '../core', configuration, iosDelivery: 'fcm', apsEnvironment: 'development' });
    podConfig.mods!.ios = { podfile: podConfig.mods!.ios!.podfile, podfileProperties: podConfig.mods!.ios!.podfileProperties };
    await compileModsAsync(podConfig, { projectRoot: fixture.project, platforms: ['ios'] });
    assert.equal(fs.readFileSync(path.join(fixture.project, 'ios/Podfile'), 'utf8'), "require 'json'\ntarget 'Host' do\n  use_expo_modules!\nend\n");
    let properties = JSON.parse(fs.readFileSync(path.join(fixture.project, 'ios/Podfile.properties.json'), 'utf8'));
    assert.equal(JSON.parse(properties['apple.extraPods']).find((pod: { name: string }) => pod.name === 'FirebaseMessaging').modular_headers, true);
    const apns = withCekatPush({ ...fixture.config, mods: undefined, ios: { bundleIdentifier: 'test.host' } }, { corePath: '../core', configuration, apsEnvironment: 'development' });
    apns.mods!.ios = { podfile: apns.mods!.ios!.podfile, podfileProperties: apns.mods!.ios!.podfileProperties };
    await compileModsAsync(apns, { projectRoot: fixture.project, platforms: ['ios'] });
    assert.equal(fs.readFileSync(path.join(fixture.project, 'ios/Podfile'), 'utf8'), "require 'json'\ntarget 'Host' do\n  use_expo_modules!\nend\n");
    properties = JSON.parse(fs.readFileSync(path.join(fixture.project, 'ios/Podfile.properties.json'), 'utf8'));
    assert.equal(JSON.parse(properties['apple.extraPods']).find((pod: { name: string }) => pod.name === 'FirebaseMessaging').modular_headers, true);
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

test('iOS and Android provider requirements are independently enforced', () => {
  const fixture = createExpoProject();
  try {
    const noIosFirebase = { ...fixture.config, ios: { bundleIdentifier: 'test.host' } };
    assert.throws(() => withCekatPush(noIosFirebase, { corePath: '../core', configuration }), /apsEnvironment/);
    assert.throws(() => withCekatPush(noIosFirebase, { corePath: '../core', configuration, iosDelivery: 'fcm' }), /ios.googleServicesFile/);
    assert.throws(() => withCekatPush({ ...noIosFirebase, android: { package: 'test.host' } }, { corePath: '../core', configuration, apsEnvironment: 'development' }), /android.googleServicesFile/);
    assert.throws(() => withCekatPush(noIosFirebase, { corePath: '../core', configuration, iosDelivery: 'other' as 'apns' }), /iosDelivery/);
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

test('tracking-only prebuild needs no push setup and leaves messaging to the host', async () => {
  const fixture = createExpoProject();
  try {
    const trackingOnly = { baseUrl: 'https://push.example.test/v1', appKey: 'app', sdkKey: 'sdk', pushEnabled: false };
    // No Firebase files, no apsEnvironment, no Android icon, and another messaging library is installed.
    fs.writeFileSync(path.join(fixture.project, 'package.json'), JSON.stringify({ dependencies: { 'expo-notifications': '*' } }));
    const host = { ...fixture.config, android: { package: 'test.host' }, ios: { bundleIdentifier: 'test.host' }, plugins: ['expo-notifications'] };
    // With push on, the same host is refused: Cekat would compete with expo-notifications for delivery.
    assert.throws(() => withCekatPush({ ...host, mods: undefined }, { corePath: '../core', configuration }), /another messaging owner/);
    const config = withCekatPush({ ...host, mods: undefined }, { corePath: '../core', configuration: trackingOnly });
    const ios = config.mods!.ios!;
    const android = config.mods!.android!;
    assert.equal(ios.entitlements, undefined);
    config.mods!.ios = { infoPlist: ios.infoPlist };
    config.mods!.android = { strings: android.strings, manifest: android.manifest };
    const result = await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios', 'android'], introspect: true });
    const infoPlist = result._internal!.modResults.ios.infoPlist;
    assert.equal(infoPlist.CekatPushConfiguration.pushEnabled, false);
    assert.equal(infoPlist.CekatAPNsEnvironment, undefined);
    assert.equal(infoPlist.FirebaseAppDelegateProxyEnabled, undefined);
    assert.equal(infoPlist.UIBackgroundModes, undefined);
    const entry = result._internal!.modResults.android.strings.resources.string.find((item: { $: { name: string } }) => item.$.name === 'cekat_push_configuration');
    const bootstrap = JSON.parse(XML.unescapeAndroidString(entry._));
    assert.equal(bootstrap.pushEnabled, false);
    assert.equal(bootstrap.android, undefined);
    const manifest = result._internal!.modResults.android.manifest;
    const services = AndroidConfig.Manifest.getMainApplicationOrThrow(manifest).service ?? [];
    assert.deepEqual(services.filter(service => service.$['android:name'] === PUSH_SERVICE).map(service => service.$['tools:node']), ['remove']);
    assert.equal(manifest.manifest.$['xmlns:tools'], 'http://schemas.android.com/tools');
    const permissions = (manifest.manifest['uses-permission'] ?? []).map(item => item.$['android:name']);
    assert.ok(permissions.includes('android.permission.INTERNET'));
    assert.ok(!permissions.includes('android.permission.POST_NOTIFICATIONS'));
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

test('conflicting explicit APNs environment and entitlements fail before prebuild', async () => {
  for (const ios of [
    { bundleIdentifier: 'test.host', entitlements: { 'aps-environment': 'production' } },
    { bundleIdentifier: 'test.host', infoPlist: { CekatAPNsEnvironment: 'production' } },
  ]) {
    const fixture = createExpoProject();
    try {
      const config = withCekatPush({ ...fixture.config, ios }, { corePath: '../core', configuration, apsEnvironment: 'development' });
      const mods = config.mods!.ios!;
      config.mods!.ios = { infoPlist: mods.infoPlist, entitlements: mods.entitlements };
      await assert.rejects(compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios'], introspect: true }), /conflicting/);
    } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
  }
});


test('native bootstrap configuration retains device privacy option on both platforms', async () => {
  for (const setting of [undefined, false, true]) {
    const fixture = createExpoProject();
    try {
      const options = setting === undefined ? configuration : { ...configuration, disableTrackDeviceInfo: setting, analyticsEnabled: setting, attributionEnabled: setting, automaticPageTrackingEnabled: setting };
      const config = withCekatPush(fixture.config, { corePath: '../core', configuration: options, iosDelivery: 'fcm' });
      config.mods!.ios = { infoPlist: config.mods!.ios!.infoPlist };
      config.mods!.android = { strings: config.mods!.android!.strings };
      const result = await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios', 'android'], introspect: true });
      const infoPlist = result._internal!.modResults.ios.infoPlist;
      const resources = result._internal!.modResults.android.strings.resources;
      const entry = resources.string.find((item: { $: { name: string } }) => item.$.name === 'cekat_push_configuration');
      const android = JSON.parse(XML.unescapeAndroidString(entry._));
      assert.equal(infoPlist.CekatPushConfiguration.disableTrackDeviceInfo, setting ?? false);
      assert.equal(android.disableTrackDeviceInfo, setting ?? false);
      for (const key of ['analyticsEnabled', 'attributionEnabled', 'automaticPageTrackingEnabled']) {
        assert.equal(infoPlist.CekatPushConfiguration[key], setting ?? true);
        assert.equal(android[key], setting ?? true);
      }
      assert.equal(android.android.smallNotificationIcon, 'ic_push');
    } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
  }
});

test('real expo-build-properties and Cekat retain configured and existing pods in either plugin order', async () => {
  for (const buildPropertiesFirst of [true, false]) {
    const fixture = createExpoProject();
    try {
      const existing = { name: 'ExistingPod', path: '../existing' };
      const host = { name: 'HostPod', path: '../host', configurations: ['Release'] };
      fs.writeFileSync(path.join(fixture.project, 'ios/Podfile.properties.json'), JSON.stringify({ 'apple.extraPods': JSON.stringify([existing]), 'host.setting': 'retained' }));
      let config = fixture.config;
      const build = () => withBuildProperties(config, { ios: { extraPods: [host] } });
      const cekat = () => withCekatPush(config, { corePath: '../core', configuration, iosDelivery: 'fcm' });
      if (buildPropertiesFirst) { config = build(); config = cekat(); }
      else { config = cekat(); config = build(); }
      // Run the real Expo provider and plugin mods without requiring an Xcode project.
      config.mods!.ios = { podfileProperties: config.mods!.ios!.podfileProperties };
      await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['ios'] });
      const properties = JSON.parse(fs.readFileSync(path.join(fixture.project, 'ios/Podfile.properties.json'), 'utf8'));
      const pods = JSON.parse(properties['apple.extraPods']);
      assert.deepEqual(pods.find((pod: { name: string }) => pod.name === existing.name), existing);
      assert.deepEqual(pods.find((pod: { name: string }) => pod.name === host.name), host);
      assert.deepEqual(pods.find((pod: { name: string }) => pod.name === 'CekatMobile'), { name: 'CekatMobile', path: '../../core' });
      assert.equal(pods.find((pod: { name: string }) => pod.name === 'FirebaseMessaging').modular_headers, true);
      assert.equal(properties['host.setting'], 'retained');
    } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
  }
});

test('native dependency paths remain relative when project or platform roots use symlinks', async () => {
  const fixture = createExpoProject();
  try {
    const projectLink = path.join(fixture.directory, 'app-link');
    fs.symlinkSync(fixture.project, projectLink, 'dir');
    fs.renameSync(path.join(fixture.project, 'ios'), path.join(fixture.project, 'ios-real'));
    fs.symlinkSync('ios-real', path.join(fixture.project, 'ios'), 'dir');
    fs.renameSync(path.join(fixture.project, 'android'), path.join(fixture.project, 'android-real'));
    fs.symlinkSync('android-real', path.join(fixture.project, 'android'), 'dir');
    fs.writeFileSync(path.join(fixture.project, 'android/settings.gradle'), "rootProject.name = 'Host'\n");
    const config = withCekatPush({ ...fixture.config, _internal: { projectRoot: projectLink } }, { corePath: '../core', configuration, iosDelivery: 'fcm' });
    config.mods!.ios = { podfileProperties: config.mods!.ios!.podfileProperties };
    config.mods!.android = { settingsGradle: config.mods!.android!.settingsGradle };
    await compileModsAsync(config, { projectRoot: projectLink, platforms: ['ios', 'android'] });
    const properties = JSON.parse(fs.readFileSync(path.join(fixture.project, 'ios/Podfile.properties.json'), 'utf8'));
    const pod = JSON.parse(properties['apple.extraPods']).find((entry: { name: string }) => entry.name === 'CekatMobile');
    assert.equal(pod.path, '../../core');
    assert.match(fs.readFileSync(path.join(fixture.project, 'android/settings.gradle'), 'utf8'), /\.\.\/\.\.\/core\/android\/cekat-mobile/);
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

test('backup rules use the final manifest and the XML written by other plugins in either order', async () => {
  for (const hostFirst of [true, false]) {
    const fixture = createExpoProject();
    try {
      const xmlDirectory = path.join(fixture.project, 'android/app/src/main/res/xml');
      const hostPlugin = (config: ExportedConfig): ExportedConfig => {
        config = withAndroidManifest(config, mod => {
          const application = AndroidConfig.Manifest.getMainApplicationOrThrow(mod.modResults);
          application.$['android:fullBackupContent'] = '@xml/host_backup';
          application.$['android:dataExtractionRules'] = '@xml/host_extraction';
          application.$['android:usesCleartextTraffic'] = 'false';
          return mod;
        });
        config = withDangerousMod(config, ['android', async mod => {
          await fs.promises.mkdir(xmlDirectory, { recursive: true });
          await fs.promises.writeFile(path.join(xmlDirectory, 'host_backup.xml'), '<full-backup-content><include domain="file" path="host"/></full-backup-content>');
          await fs.promises.mkdir(path.join(fixture.project, 'android/app/src/main/res/xml-v31'), { recursive: true });
          await fs.promises.writeFile(path.join(fixture.project, 'android/app/src/main/res/xml-v31/host_backup.xml'), '<full-backup-content><include domain="database" path="qualified.db"/></full-backup-content>');
          await fs.promises.writeFile(path.join(xmlDirectory, 'host_extraction.xml'), '<data-extraction-rules><cloud-backup disableIfNoEncryptionCapabilities="true"><include domain="file" path="host"/></cloud-backup><device-transfer><include domain="file" path="transfer"/></device-transfer></data-extraction-rules>');
          return mod;
        }]);
        return withFinalizedMod(config, ['android', async mod => {
          const file = path.join(xmlDirectory, 'host_backup.xml');
          const document = await XML.readXMLAsync({ path: file }) as unknown as XmlNode;
          document['full-backup-content']!.exclude = [{ $: { domain: 'database', path: 'host.db' } }];
          await XML.writeXMLAsync({ path: file, xml: document });
          return mod;
        }]);
      };
      let config = fixture.config;
      if (hostFirst) { config = hostPlugin(config); config = withCekatPush(config, { corePath: '../core', configuration, iosDelivery: 'fcm' }); }
      else { config = withCekatPush(config, { corePath: '../core', configuration, iosDelivery: 'fcm' }); config = hostPlugin(config); }
      const android = config.mods!.android!;
      config.mods!.android = { dangerous: android.dangerous, manifest: android.manifest, finalized: android.finalized };
      await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['android'] });
      const manifest = await AndroidConfig.Manifest.readAndroidManifestAsync(path.join(fixture.project, 'android/app/src/main/AndroidManifest.xml'));
      const application = AndroidConfig.Manifest.getMainApplicationOrThrow(manifest);
      assert.equal(application.$['android:fullBackupContent'], '@xml/host_backup');
      assert.equal(application.$['android:dataExtractionRules'], '@xml/host_extraction');
      assert.equal(application.$['android:usesCleartextTraffic'], 'false');
      const backup = await XML.readXMLAsync({ path: path.join(xmlDirectory, 'host_backup.xml') }) as unknown as XmlNode;
      assert.deepEqual(backup['full-backup-content']!.include, [{ $: { domain: 'file', path: 'host' } }]);
      assert.deepEqual(backup['full-backup-content']!.exclude, [{ $: { domain: 'database', path: 'host.db' } }, { $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
      const qualified = await XML.readXMLAsync({ path: path.join(fixture.project, 'android/app/src/main/res/xml-v31/host_backup.xml') }) as unknown as XmlNode;
      assert.deepEqual(qualified['full-backup-content']!.include, [{ $: { domain: 'database', path: 'qualified.db' } }]);
      assert.deepEqual(qualified['full-backup-content']!.exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
      const extraction = await XML.readXMLAsync({ path: path.join(xmlDirectory, 'host_extraction.xml') }) as unknown as XmlNode;
      const cloud = extraction['data-extraction-rules']!['cloud-backup']![0];
      const transfer = extraction['data-extraction-rules']!['device-transfer']![0];
      assert.equal(cloud.$?.disableIfNoEncryptionCapabilities, 'true');
      assert.deepEqual(cloud.include, [{ $: { domain: 'file', path: 'host' } }]);
      assert.deepEqual(transfer.include, [{ $: { domain: 'file', path: 'transfer' } }]);
      for (const rules of [cloud, transfer]) assert.deepEqual(rules.exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
    } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
  }
});

test('final manifest backup disable flags remain authoritative', async () => {
  for (const attributes of [
    { 'android:allowBackup': 'false' },
    { 'android:fullBackupContent': 'false', 'android:dataExtractionRules': 'false' },
  ]) {
    const fixture = createExpoProject();
    try {
      let config = withCekatPush(fixture.config, { corePath: '../core', configuration, iosDelivery: 'fcm' });
      config = withAndroidManifest(config, mod => {
        Object.assign(AndroidConfig.Manifest.getMainApplicationOrThrow(mod.modResults).$, attributes);
        return mod;
      });
      const android = config.mods!.android!;
      config.mods!.android = { dangerous: android.dangerous, manifest: android.manifest, finalized: android.finalized };
      await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['android'] });
      const manifest = await AndroidConfig.Manifest.readAndroidManifestAsync(path.join(fixture.project, 'android/app/src/main/AndroidManifest.xml'));
      const application = AndroidConfig.Manifest.getMainApplicationOrThrow(manifest);
      for (const [key, value] of Object.entries(attributes)) assert.equal(application.$[key], value);
      assert.equal(fs.existsSync(path.join(fixture.project, 'android/app/src/main/res/xml')), false);
    } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
  }
});

test('disabling one backup format leaves the other protected', async () => {
  const fixture = createExpoProject();
  try {
    let config = withCekatPush(fixture.config, { corePath: '../core', configuration, iosDelivery: 'fcm' });
    config = withAndroidManifest(config, mod => {
      AndroidConfig.Manifest.getMainApplicationOrThrow(mod.modResults).$['android:fullBackupContent'] = 'false';
      return mod;
    });
    const android = config.mods!.android!;
    config.mods!.android = { dangerous: android.dangerous, manifest: android.manifest, finalized: android.finalized };
    await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['android'] });
    const manifest = await AndroidConfig.Manifest.readAndroidManifestAsync(path.join(fixture.project, 'android/app/src/main/AndroidManifest.xml'));
    const application = AndroidConfig.Manifest.getMainApplicationOrThrow(manifest);
    assert.equal(application.$['android:fullBackupContent'], 'false');
    assert.equal(application.$['android:dataExtractionRules'], '@xml/cekat_push_data_extraction_rules');
    assert.equal(fs.existsSync(path.join(fixture.project, 'android/app/src/main/res/xml/cekat_push_backup_rules.xml')), false);
    const extraction = await XML.readXMLAsync({ path: path.join(fixture.project, 'android/app/src/main/res/xml/cekat_push_data_extraction_rules.xml') }) as unknown as XmlNode;
    for (const key of ['cloud-backup', 'device-transfer'] as const) {
      assert.deepEqual(extraction['data-extraction-rules']![key]![0].exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
    }
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});

test('generated backup resources merge existing XML and remain idempotent across prebuilds', async () => {
  const fixture = createExpoProject();
  try {
    const xmlDirectory = path.join(fixture.project, 'android/app/src/main/res/xml');
    fs.mkdirSync(xmlDirectory, { recursive: true });
    fs.writeFileSync(path.join(xmlDirectory, 'cekat_push_backup_rules.xml'), '<full-backup-content><include domain="file" path="host"/></full-backup-content>');
    for (let pass = 0; pass < 2; pass++) {
      const freshConfig: ExportedConfig = { ...fixture.config, mods: undefined };
      const config = withCekatPush(freshConfig, { corePath: '../core', configuration, iosDelivery: 'fcm' });
      const android = config.mods!.android!;
      config.mods!.android = { dangerous: android.dangerous, manifest: android.manifest, finalized: android.finalized };
      await compileModsAsync(config, { projectRoot: fixture.project, platforms: ['android'] });
    }
    const manifest = await AndroidConfig.Manifest.readAndroidManifestAsync(path.join(fixture.project, 'android/app/src/main/AndroidManifest.xml'));
    const application = AndroidConfig.Manifest.getMainApplicationOrThrow(manifest);
    assert.equal(application.$['android:fullBackupContent'], '@xml/cekat_push_backup_rules');
    assert.equal(application.$['android:dataExtractionRules'], '@xml/cekat_push_data_extraction_rules');
    const backup = await XML.readXMLAsync({ path: path.join(xmlDirectory, 'cekat_push_backup_rules.xml') }) as unknown as XmlNode;
    assert.deepEqual(backup['full-backup-content']!.include, [{ $: { domain: 'file', path: 'host' } }]);
    assert.deepEqual(backup['full-backup-content']!.exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
    const extraction = await XML.readXMLAsync({ path: path.join(xmlDirectory, 'cekat_push_data_extraction_rules.xml') }) as unknown as XmlNode;
    for (const key of ['cloud-backup', 'device-transfer'] as const) {
      assert.deepEqual(extraction['data-extraction-rules']![key]![0].exclude, [{ $: { domain: 'sharedpref', path: BACKUP_FILE } }]);
    }
  } finally { fs.rmSync(fixture.directory, { recursive: true, force: true }); }
});
