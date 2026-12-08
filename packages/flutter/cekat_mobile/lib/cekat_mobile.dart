library cekat_mobile;

import 'dart:async';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'src/bridge.g.dart';
import 'src/models.dart';
export 'src/models.dart' hide WireMap;

typedef IdentityTokenProvider = Future<String> Function();
typedef IdentityTokenInvalidator = Future<void> Function();

class _Provider {
  final String identity;
  final IdentityTokenProvider token;
  final IdentityTokenInvalidator invalidate;
  const _Provider(this.identity, this.token, this.invalidate);
}

/// One runtime connection. Native installation survives engine detach.
class CekatPush implements CekatFlutterApi {
  static final CekatPush instance = CekatPush._();
  CekatPush._() {
    _opens = StreamController<CekatNotificationOpen>.broadcast(sync: true, onListen: () {
      _flushingOpens = true;
      scheduleMicrotask(() {
        try {
          while (_opens.hasListener && _pendingOpens.isNotEmpty) {
            _opens.add(_pendingOpens.removeAt(0));
          }
        } finally { _flushingOpens = false; }
      });
    });
  }
  final _host = CekatHostApi();
  final _states = StreamController<CekatPushState>.broadcast();
  late final StreamController<CekatNotificationOpen> _opens;
  final _pendingOpens = <CekatNotificationOpen>[];
  bool _flushingOpens = false;
  String? _nativeGeneration;
  Future<void>? _detaching;
  final _errors = StreamController<Object>.broadcast();
  Future<void>? _connection;
  _Provider? _provider;
  int _providerEpoch = 0;
  CekatNavigationTracker? _navigationTracker;
  int _analyticsEpoch = 0;
  Stream<CekatPushState> get states => _states.stream;
  Stream<CekatNotificationOpen> get notificationOpens => _opens.stream;
  /// Runtime callback/decoding errors; operational SDK errors remain in state.
  Stream<Object> get errors => _errors.stream;

  Future<void> _connect() async {
    final detaching = _detaching;
    if (detaching != null) await detaching;
    await (_connection ??= _attach());
  }
  Future<void> _attach() async {
    CekatFlutterApi.setUp(this);
    try { await _host.invoke('attach', {}); }
    catch (_) { _connection = null; CekatFlutterApi.setUp(null); rethrow; }
  }
  Future<Map<String, Object?>> _call(String name, [WireMap arguments = const {}]) async {
    final epoch = _providerEpoch;
    await _connect();
    if (epoch != _providerEpoch) throw StateError('Cekat operation superseded by an identity or lifecycle transition');
    return _host.invoke(name, arguments);
  }
  Future<CekatPushState> _state(String name, [WireMap arguments = const {}]) async => CekatPushState.fromMap(await _call(name, arguments));
  Future<CekatPushState> initialize(CekatPushConfiguration configuration) => _state('initialize', configuration.toMap());
  Future<CekatPushState> getState() => _state('getState');
  Future<CekatPushState> refresh() => _state('refresh');
  Future<NotificationPermission> requestNotificationPermission() async {
    final value = (await _call('requestNotificationPermission'))['permission'];
    return switch (value) { 'granted' => NotificationPermission.granted, 'denied' => NotificationPermission.denied, 'not_required' => NotificationPermission.notRequired, _ => throw StateError('Unknown permission: $value') };
  }
  void _clearPendingOpens() { _pendingOpens.clear(); }
  void _cancelProvider() { _providerEpoch++; _provider = null; _clearPendingOpens(); }
  Future<CekatPushState> identify(CekatIdentity identity) {
    if (identity.displayName.trim().isEmpty ||
        (identity.email != null && identity.email!.trim().isEmpty) ||
        (identity.phone != null && identity.phone!.trim().isEmpty) ||
        (identity.email == null && identity.phone == null)) {
      return Future.error(PlatformException(code: 'invalid_identity', message: 'Invalid identity'));
    }
    return _identify('identify', identity.toMap(), null);
  }
  Future<CekatPushState> identifyVerified({required String identityIdentifier, required IdentityTokenProvider identityToken, required IdentityTokenInvalidator invalidateIdentityToken}) {
    if (identityIdentifier.trim().isEmpty || identityIdentifier.runes.any((c) => c <= 0x1f || (c >= 0x7f && c <= 0x9f))) {
      return Future.error(PlatformException(code: 'invalid_identity', message: 'Invalid identity'));
    }
    return _identify('identifyVerified', {'identityIdentifier': identityIdentifier}, _Provider(identityIdentifier, identityToken, invalidateIdentityToken));
  }
  Future<CekatPushState> _identify(String command, WireMap arguments, _Provider? nextProvider) async {
    final previousProvider = _provider;
    _cancelProvider();
    _provider = nextProvider;
    final epoch = _providerEpoch;
    try {
      await _connect();
    } catch (_) {
      if (epoch == _providerEpoch) {
        _providerEpoch++;
        _provider = previousProvider;
      }
      rethrow;
    }
    if (epoch != _providerEpoch) throw StateError('Cekat operation superseded by an identity or lifecycle transition');
    try {
      return CekatPushState.fromMap(await _host.invoke(command, arguments));
    } on PlatformException catch (error) {
      // These errors are raised before the native identity transition. Restore
      // the old provider, but invalidate all replies started in the meantime.
      if ((error.code == 'invalid_identity' || error.code == 'invalid_argument') && epoch == _providerEpoch) {
        _providerEpoch++;
        _provider = previousProvider;
      }
      rethrow;
    }
  }
  Future<CekatPushState> logout() => _revoke('logout');
  Future<CekatPushState> unregister() => _revoke('unregister');
  Future<CekatPushState> _revoke(String command) async {
    // Cancel replies already in flight while retaining the immutable provider
    // for session renewal. Unregister only changes push registration.
    _providerEpoch++;
    _clearPendingOpens();
    final epoch = _providerEpoch;
    final provider = _provider;
    try {
      return await _state(command);
    }
    finally {
      if (command == 'logout' && epoch == _providerEpoch && identical(provider, _provider)) _cancelProvider();
    }
  }
  Future<CekatPushState> setPreferences(Map<String, bool> categories) => _state('setPreferences', Map<String, Object?>.from(categories));
  Future<void> reportAction(Map<String, String> metadata) async { await _call('reportAction', Map<String, Object?>.from(metadata)); }
  /// Records a custom event with string-valued properties.
  Future<void> trackEvent(String eventName, [Map<String, String> properties = const {}]) async {
    await _activityCall('trackEvent', {'eventName': eventName, 'properties': Map<String, String>.of(properties)});
  }
  /// Records an explicit page view.
  Future<void> trackPage(String pageName) async { await _activityCall('trackPage', {'pageName': pageName}); }
  Future<void> _activityCall(String name, WireMap arguments) async {
    final analyticsEpoch = _analyticsEpoch;
    final providerEpoch = _providerEpoch;
    await _connect();
    if (analyticsEpoch != _analyticsEpoch || providerEpoch != _providerEpoch) {
      throw StateError('Cekat activity superseded by an analytics, identity or lifecycle transition');
    }
    await _host.invoke(name, arguments);
  }
  Future<void> setAnalyticsEnabled(bool enabled) async {
    _analyticsEpoch++;
    await _call('setAnalyticsEnabled', {'enabled': enabled});
  }
  Future<void> setAttributionEnabled(bool enabled) async { await _call('setAttributionEnabled', {'enabled': enabled}); }

  /// Creates the single routing integration for this runtime. Use one observer
  /// per Navigator, including nested navigators, from the returned tracker.
  CekatNavigationTracker navigationTracker({required CekatRouteName routeName}) {
    if (_detaching != null) throw StateError('Cannot create a navigation tracker while detaching');
    if (_navigationTracker != null) throw StateError('A Cekat navigation tracker is already active');
    return _navigationTracker = CekatNavigationTracker._(this, routeName);
  }
  /// Detaches this runtime, cancelling native token requests without closing SDK.
  Future<void> detach() {
    _cancelProvider();
    return _detaching ??= _detach().whenComplete(() { _detaching = null; });
  }
  Future<void> _detach() async {
    final tracker = _navigationTracker;
    try {
      if (tracker != null) await tracker.dispose();
    } finally {
      final connection = _connection;
      if (connection != null) {
        try { await connection; await _host.invoke('detach', {}); }
        finally { _connection = null; CekatFlutterApi.setUp(null); }
      }
    }
  }
  @override
  void onEvent(Map<String, Object?> event) {
    try {
      final data = Map<String, Object?>.from(event['data'] as Map);
      final generation = event['generation'] as String?;
      if (generation != null && generation != _nativeGeneration) {
        _clearPendingOpens();
        _nativeGeneration = generation;
      }
      switch (event['type']) {
        case 'state':
          final state = CekatPushState.fromMap(data);
          _states.add(state);
        case 'notificationOpen':
          final open = CekatNotificationOpen.fromMap(data);
          if (_opens.hasListener && !_flushingOpens) { _opens.add(open); }
          else { if (_pendingOpens.length == 32) _pendingOpens.removeAt(0); _pendingOpens.add(open); }
        case 'identityTokenRequested':
        case 'identityTokenInvalidated': unawaited(_answer(event['type'] as String, data));
        default: throw StateError('Unknown native event type');
      }
    } catch (error) { _errors.add(error); }
  }
  Future<void> _answer(String type, WireMap data) async {
    final provider = _provider;
    final epoch = _providerEpoch;
    String? token;
    var failed = false;
    try {
      if (provider == null || provider.identity != data['identityIdentifier']) throw StateError('No matching identity provider');
      if (type == 'identityTokenInvalidated') { await provider.invalidate(); }
      else { token = await provider.token(); }
    } catch (_) { failed = true; }
    // Never reply with credentials produced for a superseded account.
    if (epoch != _providerEpoch || !identical(provider, _provider)) { token = null; failed = true; }
    try {
      await _host.invoke('resolveIdentityRequest', {'requestId': data['requestId'], 'generation': data['generation'], 'token': token, 'error': failed});
    } catch (error) { _errors.add(error); }
  }
}

/// Maps only routes explicitly approved by the host to stable page names.
/// Return null for dialogs, unknown routes or routes that should not be tracked.
typedef CekatRouteName = String? Function(Route<dynamic> route);

/// Owns one or more Navigator observers and suppresses native host page views.
/// Create it once after initialization, before building the navigators, and
/// dispose it when the integration is removed.
class CekatNavigationTracker {
  CekatNavigationTracker._(this._push, this._routeName) {
    _ready = _activate().then((active) => active, onError: (Object error, StackTrace stack) {
      _push._errors.add(error);
      return false;
    });
    _pending = _ready.then((_) {});
  }
  Future<bool> _activate() async {
    await _push._connect();
    if (_disposed) return false;
    await _push._host.invoke('setFrameworkNavigationActive', {'active': true});
    return true;
  }
  final CekatPush _push;
  final CekatRouteName _routeName;
  late final Future<bool> _ready;
  late Future<void> _pending;
  Future<void>? _disposal;
  bool _disposed = false;
  Route<dynamic>? _lastRoute;
  String? _lastName;
  int? _lastEpoch;
  Route<dynamic>? _queuedRoute;
  CekatNavigatorObserver? _queuedObserver;
  String? _queuedName;
  int? _queuedEpoch;
  int? _queuedAnalyticsEpoch;
  bool _showScheduled = false;

  /// Completes with false if native navigation suppression could not start.
  /// Errors are also delivered on [CekatPush.errors].
  Future<bool> get ready => _ready;

  /// Each Navigator requires a distinct observer; all share deduplication.
  /// Set [active] false for a branch initially kept offstage.
  CekatNavigatorObserver observer({bool active = true}) {
    if (_disposed) throw StateError('Cekat navigation tracker is disposed');
    return CekatNavigatorObserver._(this, active);
  }

  void _show(CekatNavigatorObserver observer, Route<dynamic>? route) {
    if (_disposed || route == null) return;
    String? name;
    try { name = _routeName(route); }
    catch (error) { _push._errors.add(error); return; }
    if (name == null) return;
    _queuedRoute = route;
    _queuedObserver = observer;
    _queuedName = name;
    _queuedEpoch = _push._providerEpoch;
    _queuedAnalyticsEpoch = _push._analyticsEpoch;
    if (_showScheduled) return;
    _showScheduled = true;
    scheduleMicrotask(_flushShow);
  }

  void _flushShow() {
    _showScheduled = false;
    final route = _queuedRoute;
    final observer = _queuedObserver;
    final name = _queuedName;
    final epoch = _queuedEpoch;
    final analyticsEpoch = _queuedAnalyticsEpoch;
    _queuedRoute = null;
    _queuedObserver = null;
    _queuedName = null;
    _queuedEpoch = null;
    _queuedAnalyticsEpoch = null;
    if (_disposed || observer == null || !observer._active || route == null || name == null || epoch != _push._providerEpoch || analyticsEpoch != _push._analyticsEpoch) return;
    _pending = _pending.then((_) async {
      if (!await _ready || _disposed || !observer._active || epoch != _push._providerEpoch || analyticsEpoch != _push._analyticsEpoch) return;
      if (identical(route, _lastRoute) && name == _lastName && epoch == _lastEpoch) return;
      _lastRoute = route;
      _lastName = name;
      _lastEpoch = epoch;
      try { await _push._host.invoke('trackPage', {'pageName': name}); }
      catch (error) {
        if (identical(_lastRoute, route) && _lastName == name && _lastEpoch == epoch) {
          _lastRoute = null;
          _lastName = null;
          _lastEpoch = null;
        }
        _push._errors.add(error);
      }
    });
  }

  /// Stops observers and restores native page tracking as allowed by config.
  Future<void> dispose() => _disposal ??= _dispose();
  Future<void> _dispose() async {
    _disposed = true;
    try {
      await _pending;
      if (await _ready) await _push._host.invoke('setFrameworkNavigationActive', {'active': false});
    } finally {
      if (identical(_push._navigationTracker, this)) _push._navigationTracker = null;
    }
  }
}

/// An observer belongs to exactly one Navigator. For navigators that remain
/// mounted offstage (such as stateful router branches), call [setActive] when
/// the host changes the visible branch.
class CekatNavigatorObserver extends NavigatorObserver {
  CekatNavigatorObserver._(this._tracker, this._active);
  final CekatNavigationTracker _tracker;
  Route<dynamic>? _topRoute;
  bool _active;

  /// Updates visibility for a retained navigator. Activating an already
  /// mounted branch records its current top route; inactive branches only
  /// retain that route without recording it.
  void setActive(bool active) {
    if (_tracker._disposed) throw StateError('Cekat navigation tracker is disposed');
    if (_active == active) return;
    _active = active;
    if (active) _tracker._show(this, _topRoute);
  }

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    _topRoute = topRoute;
    if (_active) _tracker._show(this, topRoute);
  }
}
