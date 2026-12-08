const fs = require('node:fs/promises');
const path = require('node:path');
const { withDangerousMod } = require('expo/config-plugins');

module.exports = (config, { baseUrl }) => {
  const url = new URL(baseUrl);
  if (url.protocol !== 'http:' || !['localhost', '127.0.0.1'].includes(url.hostname)) return config;
  return withDangerousMod(config, ['android', async mod => {
    const debug = path.join(mod.modRequest.platformProjectRoot, 'app/src/debug');
    await fs.mkdir(path.join(debug, 'res/xml'), { recursive: true });
    await fs.writeFile(path.join(debug, 'res/xml/cekat_loopback_network_security.xml'), '<network-security-config><base-config cleartextTrafficPermitted="false" /><domain-config cleartextTrafficPermitted="true"><domain>localhost</domain><domain>127.0.0.1</domain></domain-config></network-security-config>\n');
    const manifestPath = path.join(debug, 'AndroidManifest.xml');
    const { AndroidConfig } = require('expo/config-plugins');
    let manifest;
    try { manifest = await AndroidConfig.Manifest.readAndroidManifestAsync(manifestPath); }
    catch (error) {
      if (error.code !== 'ENOENT') throw error;
      manifest = { manifest: { $: { 'xmlns:android': 'http://schemas.android.com/apk/res/android', 'xmlns:tools': 'http://schemas.android.com/tools' }, application: [{ $: {} }] } };
    }
    manifest.manifest.$['xmlns:tools'] = 'http://schemas.android.com/tools';
    manifest.manifest.application ??= [{ $: {} }];
    if (manifest.manifest.application.length !== 1) throw new Error('Example: expected one debug application element.');
    const app = manifest.manifest.application[0];
    app.$ ??= {};
    const current = app.$['android:networkSecurityConfig'];
    if (current && current !== '@xml/cekat_loopback_network_security') throw new Error('Example: an existing debug networkSecurityConfig conflicts with loopback HTTP. Merge it manually.');
    app.$['android:networkSecurityConfig'] = '@xml/cekat_loopback_network_security';
    const replacements = (app.$['tools:replace'] || '').split(',').map(item => item.trim()).filter(Boolean);
    app.$['tools:replace'] = [...new Set([...replacements, 'android:networkSecurityConfig'])].join(',');
    await AndroidConfig.Manifest.writeAndroidManifestAsync(manifestPath, manifest);
    return mod;
  }]);
};
