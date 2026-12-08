import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../example/lib/main.dart' as example;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('example transitions from startup to tracked navigator', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final calls = <List<Object?>>[];
    final state = <String, Object?>{
      'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready',
      'association': 'anonymous', 'sync': 'idle', 'authorization': 'denied',
      'displayCapability': 'unknown', 'channelStates': <String, Object?>{},
    };
    messenger.setMockMessageHandler(channel.name, (message) {
      final call = List<Object?>.from(channel.codec.decodeMessage(message) as List);
      calls.add(call);
      return SynchronousFuture(channel.codec.encodeMessage([
        call[0] == 'initialize' || call[0] == 'refresh' ? state : <String, Object?>{},
      ]));
    });
    try {
      await tester.pumpWidget(const example.ExampleApp(baseUrl: 'https://example.com', appKey: 'app', sdkKey: 'sdk'));
      await tester.tap(find.text('Initialize and start'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Cekat native push'), findsOneWidget);
      expect(calls.where((call) => call[0] == 'trackPage').map((call) => (call[1] as Map)['pageName']), contains('home'));
      await tester.tap(find.text('Open details'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('A tracked named route'), findsOneWidget);
      expect(calls.where((call) => call[0] == 'trackPage').map((call) => (call[1] as Map)['pageName']), contains('details'));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      messenger.setMockMessageHandler(channel.name, null);
    }
  });
}
