typedef WireMap = Map<String, Object?>;

int _preferenceVersion(Object? value) {
  if (value is! int || value < 0 || value > 9007199254740991) {
    throw FormatException('Invalid native preferenceVersion');
  }
  return value;
}
Map<String, Object?> _map(Object? value) => Map<String, Object?>.from(value as Map);
T _enum<T extends Enum>(List<T> values, Object? value) => values.firstWhere(
  (e) => e.name == (value as String).replaceAllMapped(RegExp(r'_([a-z])'), (m) => m[1]!.toUpperCase()),
);

enum InitializationStatus { uninitialized, ready, failed, closed }
enum ProviderStatus { unavailable, waitingForApns, fetching, ready, failed }
enum AssociationStatus { anonymous, pending, identified, unregistered, failed }
enum SyncStatus { idle, syncing, synced, failed }
enum AuthorizationStatus { notDetermined, authorized, denied, provisional, restricted }
enum DisplayCapability { enabled, appDisabled, channelDisabled, permissionDenied, unknown }
enum ChannelStatus { enabled, disabled, unknown }
enum NotificationPermission { granted, denied, notRequired }

class CekatPushError {
  final String code, operation;
  final int? httpStatus;
  final String? nativeCode;
  const CekatPushError({required this.code, required this.operation, this.httpStatus, this.nativeCode});
  factory CekatPushError.fromMap(WireMap m) => CekatPushError(code: m['code'] as String, operation: m['operation'] as String, httpStatus: m['httpStatus'] as int?, nativeCode: m['nativeCode'] as String?);
}

class CekatPushState {
  final String? installationId, appId, observedAt;
  final int preferenceVersion;
  final InitializationStatus initialization;
  final ProviderStatus provider;
  final AssociationStatus association;
  final SyncStatus sync;
  final AuthorizationStatus authorization;
  final DisplayCapability displayCapability;
  final Map<String, ChannelStatus> channelStates;
  final CekatPushError? error;
  CekatPushState.fromMap(WireMap m)
      : installationId = m['installationId'] as String?, appId = m['appId'] as String?, observedAt = m['observedAt'] as String?,
        preferenceVersion = _preferenceVersion(m['preferenceVersion']),
        initialization = _enum(InitializationStatus.values, m['initialization']),
        provider = _enum(ProviderStatus.values, m['provider']),
        association = _enum(AssociationStatus.values, m['association']),
        sync = _enum(SyncStatus.values, m['sync']),
        authorization = _enum(AuthorizationStatus.values, m['authorization']),
        displayCapability = _enum(DisplayCapability.values, m['displayCapability']),
        channelStates = Map.unmodifiable(_map(m['channelStates']).map((k, v) => MapEntry(k, _enum(ChannelStatus.values, v)))),
        error = m['error'] == null ? null : CekatPushError.fromMap(_map(m['error']));
}

class CekatNotificationPayload {
  final Map<String, String> data;
  final String? category, deepLink;
  CekatNotificationPayload.fromMap(WireMap m)
      : data = Map.unmodifiable(Map<String, String>.from(m['data'] as Map)), category = m['category'] as String?, deepLink = m['deepLink'] as String?;
}
class CekatNotificationOpen {
  final CekatNotificationPayload payload;
  final String? actionIdentifier;
  CekatNotificationOpen.fromMap(WireMap m) : payload = CekatNotificationPayload.fromMap(_map(m['payload'])), actionIdentifier = m['actionIdentifier'] as String?;
}

class CekatAndroidChannel {
  final String id, name;
  const CekatAndroidChannel({required this.id, required this.name});
  WireMap toMap() => {'id': id, 'name': name};
}
class CekatAndroidConfiguration {
  final String smallNotificationIcon;
  final String? launchActivityClassName;
  final List<CekatAndroidChannel> channels;
  final String defaultChannelId;
  final int? notificationColor;
  const CekatAndroidConfiguration({required this.smallNotificationIcon, this.launchActivityClassName, this.channels = const [CekatAndroidChannel(id: 'cekat_default', name: 'Notifications')], this.defaultChannelId = 'cekat_default', this.notificationColor});
  WireMap toMap() => {'smallNotificationIcon': smallNotificationIcon, 'launchActivityClassName': launchActivityClassName, 'channels': channels.map((c) => c.toMap()).toList(), 'defaultChannelId': defaultChannelId, 'notificationColor': notificationColor};
}
class CekatPushConfiguration {
  final String baseUrl, appKey, sdkKey;
  final List<String> eventMetadataKeys;
  /// Omit device ID, manufacturer, model and type from push registrations. Defaults to false.
  final bool disableTrackDeviceInfo;
  /// Enable anonymous and identified activity tracking. Defaults to true.
  final bool analyticsEnabled;
  /// Enable install attribution capture. Defaults to true.
  final bool attributionEnabled;
  /// Enable native host page tracking. Disable when Flutter owns navigation.
  final bool automaticPageTrackingEnabled;
  /// Set false to use the SDK for event tracking only: no Firebase/APNs setup, notification icon or
  /// notification handling is needed. Turning it on later enrolls the same installation for push.
  final bool pushEnabled;
  /// Android notification settings; used only when [pushEnabled] is true.
  final CekatAndroidConfiguration? android;
  const CekatPushConfiguration({required this.baseUrl, required this.appKey, required this.sdkKey, this.eventMetadataKeys = const [], this.disableTrackDeviceInfo = false, this.analyticsEnabled = true, this.attributionEnabled = true, this.automaticPageTrackingEnabled = true, this.pushEnabled = true, this.android});
  WireMap toMap() => {'baseUrl': baseUrl, 'appKey': appKey, 'sdkKey': sdkKey, 'eventMetadataKeys': eventMetadataKeys, 'disableTrackDeviceInfo': disableTrackDeviceInfo, 'analyticsEnabled': analyticsEnabled, 'attributionEnabled': attributionEnabled, 'automaticPageTrackingEnabled': automaticPageTrackingEnabled, 'pushEnabled': pushEnabled, if (android != null) 'android': android!.toMap()};
}

class CekatIdentity {
  final String displayName;
  final String? email, phone;
  const CekatIdentity({required this.displayName, this.email, this.phone});
  WireMap toMap() => {'displayName': displayName, if (email != null) 'email': email, if (phone != null) 'phone': phone};
}
