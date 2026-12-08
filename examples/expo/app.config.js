function required(name) {
  const value = process.env[name];
  if (!value) throw new Error(`Cekat Expo example: set ${name}. Use your real Pushapp and provider credentials; there is no demo backend.`);
  return value;
}
const configuration = {
  baseUrl: required('CEKAT_BASE_URL'),
  appKey: required('CEKAT_APP_KEY'),
  sdkKey: required('CEKAT_SDK_KEY'),
  eventMetadataKeys: ['order_number'],
  // Both controls default to true; set false here to disable collection from native startup.
  analyticsEnabled: true,
  attributionEnabled: true,
  android: {
    smallNotificationIcon: 'ic_cekat_notification',
    channels: [{ id: 'orders', name: 'Orders' }, { id: 'promotions', name: 'Promotions' }],
    defaultChannelId: 'orders',
  },
};
const applicationId = process.env.CEKAT_APPLICATION_ID || 'ai.cekat.expoexample';
// Build-time dependencies must match the backend's ios_delivery selection.
const iosDelivery = process.env.CEKAT_IOS_DELIVERY || 'apns';
module.exports = {
  expo: {
    name: 'Cekat Push Example', slug: 'cekat-push-example', version: '0.1.0',
    platforms: ['ios', 'android'],
    ios: {
      bundleIdentifier: applicationId,
      ...(iosDelivery === 'fcm' ? { googleServicesFile: required('CEKAT_IOS_GOOGLE_SERVICES_FILE') } : {}),
      infoPlist: configuration.baseUrl.startsWith('http://127.0.0.1') || configuration.baseUrl.startsWith('http://localhost')
        ? { NSAppTransportSecurity: { NSAllowsLocalNetworking: true } } : {},
    },
    android: { package: applicationId, googleServicesFile: required('CEKAT_ANDROID_GOOGLE_SERVICES_FILE') },
    plugins: [
      ['@cekatai/react-native-push', {
        corePath: '../..', configuration,
        iosDelivery,
        androidNotificationIcon: './assets/ic_notification.xml',
        apsEnvironment: required('CEKAT_APS_ENVIRONMENT'),
      }],
      ['./plugins/withLoopbackDebug', { baseUrl: configuration.baseUrl }],
    ],
    extra: { cekatConfiguration: configuration, iosDelivery, identityTokenUrl: process.env.CEKAT_IDENTITY_TOKEN_URL || null },
  },
};
