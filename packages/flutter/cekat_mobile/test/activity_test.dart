import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:cekat_mobile/cekat_mobile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final push = CekatPush.instance;
  final calls = <List<Object?>>[];

  setUp(() {
    calls.clear();
    messenger.setMockMessageHandler(channel.name, (message) {
      final call = List<Object?>.from(channel.codec.decodeMessage(message) as List);
      calls.add(call);
      return SynchronousFuture(channel.codec.encodeMessage([<String, Object?>{}]));
    });
  });
  tearDown(() async {
    await push.detach();
    messenger.setMockDecodedMessageHandler<Object?>(channel, null);
  });

  test('typed commands and bootstrap configuration reach the native bridge', () async {
    const config = CekatPushConfiguration(baseUrl: 'https://example.com', appKey: 'app', sdkKey: 'sdk');
    expect(config.toMap()['analyticsEnabled'], true);
    expect(config.toMap()['attributionEnabled'], true);
    expect(config.toMap()['automaticPageTrackingEnabled'], true);
    const disabled = CekatPushConfiguration(baseUrl: 'https://example.com', appKey: 'app', sdkKey: 'sdk', analyticsEnabled: false, attributionEnabled: false, automaticPageTrackingEnabled: false, disableTrackDeviceInfo: true);
    expect(disabled.toMap(), containsPair('analyticsEnabled', false));
    expect(disabled.toMap(), containsPair('attributionEnabled', false));
    expect(disabled.toMap(), containsPair('automaticPageTrackingEnabled', false));
    expect(disabled.toMap(), containsPair('disableTrackDeviceInfo', true));
    await push.trackEvent('checkout', {'source': 'cart'});
    await push.trackPage('home');
    await push.setAnalyticsEnabled(false);
    await push.setAttributionEnabled(false);
    expect(calls.skip(1), [
      ['trackEvent', {'eventName': 'checkout', 'properties': {'source': 'cart'}}],
      ['trackPage', {'pageName': 'home'}],
      ['setAnalyticsEnabled', {'enabled': false}],
      ['setAttributionEnabled', {'enabled': false}],
    ]);
  });

  testWidgets('navigator tracks initial, push, pop, replacement and explicit unnamed mappings', (tester) async {
    final tracker = push.navigationTracker(routeName: (route) {
      if (route.settings.arguments == 'mapped') return 'unnamed';
      return switch (route.settings.name) { '/' => 'home', '/details' => 'details', '/replacement' => 'replacement', _ => null };
    });
    try {
    await tester.pump();
    expect(await tracker.ready, true);
    expect(() => push.navigationTracker(routeName: (_) => null), throwsStateError);
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: key,
      navigatorObservers: [tracker.observer()],
      onGenerateRoute: (settings) => MaterialPageRoute<void>(settings: settings, builder: (_) => const Scaffold(body: Text('screen'))),
    ));
    await tester.pumpAndSettle();
    void expectPages(List<String> expected) => expect(calls.where((call) => call[0] == 'trackPage').map((call) => (call[1] as Map)['pageName']).toList(), expected);
    expectPages(['home']);
    key.currentState!.pushNamed('/details');
    await tester.pumpAndSettle();
    expectPages(['home', 'details']);
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expectPages(['home', 'details', 'home']);
    key.currentState!.pushReplacementNamed('/replacement');
    await tester.pumpAndSettle();
    expectPages(['home', 'details', 'home', 'replacement']);
    key.currentState!.push(MaterialPageRoute<void>(settings: const RouteSettings(arguments: 'mapped'), builder: (_) => const Scaffold()));
    await tester.pumpAndSettle();
    expectPages(['home', 'details', 'home', 'replacement', 'unnamed']);
    key.currentState!.push(MaterialPageRoute<void>(settings: const RouteSettings(name: '/users/private-id?token=secret'), builder: (_) => const Scaffold()));
    await tester.pumpAndSettle();
    expectPages(['home', 'details', 'home', 'replacement', 'unnamed']);
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expectPages(['home', 'details', 'home', 'replacement', 'unnamed']);
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expectPages(['home', 'details', 'home', 'replacement', 'unnamed', 'replacement']);
    } finally {
    final disposal = tracker.dispose();
    await tester.pump();
    await disposal;
    expect(calls.last, ['setFrameworkNavigationActive', {'active': false}]);
    final detach = push.detach();
    await tester.pump();
    await detach;
    }
  });

  testWidgets('multiple navigator observers share tracking and nested initial route wins', (tester) async {
    final tracker = push.navigationTracker(routeName: (route) => route.settings.name == 'outer' ? 'outer' : route.settings.name == 'nested' ? 'nested' : null);
    try {
    await tester.pump();
    expect(await tracker.ready, true);
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [tracker.observer()],
      onGenerateRoute: (_) => MaterialPageRoute<void>(settings: const RouteSettings(name: 'outer'), builder: (_) => Navigator(
        observers: [tracker.observer()],
        onGenerateRoute: (_) => MaterialPageRoute<void>(settings: const RouteSettings(name: 'nested'), builder: (_) => const Scaffold()),
      )),
    ));
    await tester.pumpAndSettle();
    final pages = calls.where((call) => call[0] == 'trackPage').map((call) => (call[1] as Map)['pageName']).toList();
    expect(pages.last, 'nested');
    expect(pages.where((page) => page == 'nested').length, 1);
    } finally {
    final disposal = tracker.dispose();
    await tester.pump();
    await disposal;
    final detach = push.detach();
    await tester.pump();
    await detach;
    }
  });
  testWidgets('preloaded inactive branch emits only when activated', (tester) async {
    final tracker = push.navigationTracker(routeName: (route) => switch (route.settings.name) { '/first' => 'first', '/second' => 'second', _ => null });
    try {
    await tester.pump();
    expect(await tracker.ready, true);
    final first = tracker.observer(active: false);
    final second = tracker.observer(active: false);
    final secondKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(home: Row(children: [
      Expanded(child: Navigator(observers: [first], onGenerateRoute: (_) => MaterialPageRoute<void>(settings: const RouteSettings(name: '/first'), builder: (_) => const Scaffold()))),
      Expanded(child: Offstage(offstage: true, child: SizedBox(width: 200, height: 200, child: Navigator(key: secondKey, observers: [second], onGenerateRoute: (_) => MaterialPageRoute<void>(settings: const RouteSettings(name: '/second'), builder: (_) => const Scaffold()))))),
    ])));
    first.setActive(true);
    await tester.pumpAndSettle();
    List<Object?> pages() => calls.where((call) => call[0] == 'trackPage').map((call) => (call[1] as Map)['pageName']).toList();
    expect(pages(), ['first']);
    secondKey.currentState!.push(MaterialPageRoute<void>(settings: const RouteSettings(name: '/second'), builder: (_) => const Scaffold()));
    await tester.pumpAndSettle();
    expect(pages(), ['first']);
    first.setActive(false);
    second.setActive(true);
    await tester.pumpAndSettle();
    expect(pages(), ['first', 'second']);
    second.setActive(false);
    first.setActive(true);
    await tester.pumpAndSettle();
    expect(pages(), ['first', 'second', 'first']);
    } finally {
    final disposal = tracker.dispose();
    await tester.pump();
    await disposal;
    final detach = push.detach();
    await tester.pump();
    await detach;
    }
  });


  test('detach waits for activation and disables suppression without a deadlock', () async {
    final gate = Completer<void>();
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final call = List<Object?>.from(message! as List);
      calls.add(call);
      if (call[0] == 'setFrameworkNavigationActive' && (call[1] as Map)['active'] == true) await gate.future;
      return [<String, Object?>{}];
    });
    final tracker = push.navigationTracker(routeName: (_) => null);
    await Future<void>.delayed(Duration.zero);
    final detached = push.detach();
    gate.complete();
    await detached;
    expect(await tracker.ready, true);
    expect(calls.map((call) => call[0]), ['attach', 'setFrameworkNavigationActive', 'setFrameworkNavigationActive', 'detach']);
    expect((calls[2][1] as Map)['active'], false);
  });
  testWidgets('identity transition drops queued page before native activation completes', (tester) async {
    final gate = Completer<void>();
    final active = Completer<void>();
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final call = List<Object?>.from(message! as List);
      calls.add(call);
      if (call[0] == 'setFrameworkNavigationActive' && (call[1] as Map)['active'] == true) {
        active.complete();
        await gate.future;
      }
      if (call[0] == 'logout') return [<String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'anonymous', 'sync': 'idle', 'authorization': 'denied', 'displayCapability': 'unknown', 'channelStates': <String, Object?>{}}];
      return [<String, Object?>{}];
    });
    final tracker = push.navigationTracker(routeName: (_) => 'home');
    try {
      await tester.pumpWidget(MaterialApp(navigatorObservers: [tracker.observer()], home: const Scaffold()));
      expect(active.isCompleted, true);
      final logout = push.logout();
      await tester.pump();
      await logout;
      gate.complete();
      await tester.pumpAndSettle();
      expect(calls.where((call) => call[0] == 'trackPage'), isEmpty);
    } finally {
      if (!gate.isCompleted) gate.complete();
      final disposal = tracker.dispose();
      await tester.pump();
      await disposal;
      final detach = push.detach();
      await tester.pump();
      await detach;
    }
  });

  testWidgets('disabling analytics drops queued observer pages', (tester) async {
    final gate = Completer<void>();
    final active = Completer<void>();
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final call = List<Object?>.from(message! as List);
      calls.add(call);
      if (call[0] == 'setFrameworkNavigationActive' && (call[1] as Map)['active'] == true) {
        active.complete();
        await gate.future;
      }
      return [<String, Object?>{}];
    });
    final tracker = push.navigationTracker(routeName: (_) => 'home');
    try {
      await tester.pumpWidget(MaterialApp(navigatorObservers: [tracker.observer()], home: const Scaffold()));
      expect(active.isCompleted, true);
      final disable = push.setAnalyticsEnabled(false);
      await tester.pump();
      await disable;
      gate.complete();
      await tester.pumpAndSettle();
      expect(calls.where((call) => call[0] == 'trackPage'), isEmpty);
    } finally {
      if (!gate.isCompleted) gate.complete();
      final disposal = tracker.dispose();
      await tester.pump();
      await disposal;
      final detach = push.detach();
      await tester.pump();
      await detach;
    }
  });

  test('analytics toggle supersedes activity waiting for attach', () async {
    final attached = Completer<void>();
    final gate = Completer<void>();
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final call = List<Object?>.from(message! as List);
      calls.add(call);
      if (call[0] == 'attach') { attached.complete(); await gate.future; }
      return [<String, Object?>{}];
    });
    final event = push.trackEvent('checkout');
    final rejected = expectLater(event, throwsStateError);
    await attached.future;
    final disabled = push.setAnalyticsEnabled(false);
    gate.complete();
    await rejected;
    await disabled;
    expect(calls.where((call) => call[0] == 'trackEvent'), isEmpty);
  });

  test('failed navigation activation reaches error stream and never emits pages', () async {
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final call = List<Object?>.from(message! as List);
      calls.add(call);
      if (call[0] == 'setFrameworkNavigationActive') return ['unavailable', 'failed', null];
      return [<String, Object?>{}];
    });
    final error = push.errors.first;
    final tracker = push.navigationTracker(routeName: (_) => 'home');
    expect(await tracker.ready, false);
    expect(await error, isA<PlatformException>());
    await tracker.dispose();
    expect(calls.where((call) => call[0] == 'trackPage'), isEmpty);
  });

}
