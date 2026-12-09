import 'package:cekat_mobile/cekat_mobile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('state retains platform distinctions and sanitized error fields', () {
    final state = CekatPushState.fromMap({
      'installationId': 'installation', 'appId': 'host', 'preferenceVersion': 9007199254740991,
      'initialization': 'failed', 'provider': 'waiting_for_apns', 'association': 'pending', 'sync': 'failed',
      'authorization': 'provisional', 'displayCapability': 'channel_disabled',
      'channelStates': {'marketing': 'disabled', 'general': 'unknown'}, 'observedAt': '2026-10-27T00:00:00Z',
      'error': {'code': 'transport_failed', 'operation': 'identify', 'httpStatus': 401, 'nativeCode': 'unauthorized'},
    });
    expect(state.provider, ProviderStatus.waitingForApns);
    expect(state.authorization, AuthorizationStatus.provisional);
    expect(state.displayCapability, DisplayCapability.channelDisabled);
    expect(state.channelStates['marketing'], ChannelStatus.disabled);
    expect(state.preferenceVersion, 9007199254740991);
    expect(state.error!.httpStatus, 401);
    expect(state.error!.nativeCode, 'unauthorized');
    expect(() => state.channelStates['other'] = ChannelStatus.enabled, throwsUnsupportedError);
  });
  test('configuration sends pushEnabled, defaulting to push on', () {
    const push = CekatPushConfiguration(baseUrl: 'https://api.example.com', appKey: 'app', sdkKey: 'sdk');
    expect(push.toMap()['pushEnabled'], true);
    const trackingOnly = CekatPushConfiguration(baseUrl: 'https://api.example.com', appKey: 'app', sdkKey: 'sdk', pushEnabled: false);
    expect(trackingOnly.toMap()['pushEnabled'], false);
    expect(trackingOnly.toMap().containsKey('android'), false);
  });
  test('preference version overflow fails instead of truncating', () {
    expect(() => CekatPushState.fromMap({'installationId': null, 'appId': null, 'observedAt': null, 'preferenceVersion': 9007199254740992}), throwsFormatException);
  });
  test('open preserves untrusted raw deep link and action without navigation', () {
    final open = CekatNotificationOpen.fromMap({'payload': {'data': {'route': 'account'}, 'category': 'marketing', 'deepLink': 'untrusted:raw path'}, 'actionIdentifier': 'reply'});
    expect(open.payload.deepLink, 'untrusted:raw path');
    expect(open.actionIdentifier, 'reply');
    expect(open.payload.category, 'marketing');
    expect(open.payload.data['route'], 'account');
    expect(() => open.payload.data['route'] = 'mutated', throwsUnsupportedError);
  });
}
