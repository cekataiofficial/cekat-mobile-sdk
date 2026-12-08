import 'dart:async';
import 'package:cekat_mobile/cekat_mobile.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('provider exists before identify and stale credentials never cross accounts', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const codec = StandardMessageCodec();
    const host = 'dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke';
    const events = 'dev.flutter.pigeon.cekat_mobile.CekatFlutterApi.onEvent';
    final replies = <Map<Object?, Object?>>[];
    final first = Completer<String>();
    final eventErrors = CekatPush.instance.errors.listen((_) {});
    Future<void> emit(Map<String, Object?> event) async {
      final done = Completer<void>();
      messenger.handlePlatformMessage(events, codec.encodeMessage([event]), (_) => done.complete());
      await done.future;
    }
    messenger.setMockDecodedMessageHandler<Object?>(const BasicMessageChannel<Object?>(host, codec), (message) async {
      final args = message! as List<Object?>;
      final command = args[0];
      final map = args[1]! as Map<Object?, Object?>;
      if (command == 'identifyVerified') {
        final account = map['identityIdentifier'];
        await emit({'type': 'identityTokenRequested', 'data': {'identityIdentifier': account, 'requestId': account, 'generation': '1'}});
        return [<String, Object?>{
          'installationId': null, 'appId': null, 'observedAt': null, 'preferenceVersion': 0,
          'initialization': 'ready', 'provider': 'ready', 'association': 'pending', 'sync': 'idle',
          'authorization': 'not_determined', 'displayCapability': 'unknown', 'channelStates': <String, Object?>{}, 'error': null,
        }];
      }
      if (command == 'resolveIdentityRequest') replies.add(Map<Object?, Object?>.from(map));
      return [<String, Object?>{}];
    });
    try {
      await CekatPush.instance.identifyVerified(identityIdentifier: 'old', identityToken: () => first.future, invalidateIdentityToken: () async {});
      await CekatPush.instance.identifyVerified(identityIdentifier: 'new', identityToken: () async => 'new-token', invalidateIdentityToken: () async {});
      first.complete('old-token');
      await Future<void>.delayed(Duration.zero);
      final old = replies.singleWhere((reply) => reply['requestId'] == 'old');
      final current = replies.singleWhere((reply) => reply['requestId'] == 'new');
      expect(old['error'], true);
      expect(old['token'], isNull);
      expect(current['error'], false);
      expect(current['token'], 'new-token');
    } finally {
      await CekatPush.instance.detach();
      await eventErrors.cancel();
      messenger.setMockDecodedMessageHandler<Object?>(const BasicMessageChannel<Object?>(host, codec), null);
    }
  });
  test('logout while attach awaits prevents stale verified submission', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final attached = Completer<void>();
    final release = Completer<void>();
    final commands = <Object?>[];
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final command = (message! as List)[0];
      commands.add(command);
      if (command == 'attach') { attached.complete(); await release.future; }
      if (command == 'logout') return [<String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'anonymous', 'sync': 'idle', 'authorization': 'denied', 'displayCapability': 'permission_denied', 'channelStates': <String, Object?>{}}];
      return [<String, Object?>{}];
    });
    try {
      final old = CekatPush.instance.identifyVerified(identityIdentifier: 'old', identityToken: () async => 'must-not-be-requested', invalidateIdentityToken: () async {});
      final assertion = expectLater(old, throwsStateError);
      await attached.future;
      final logout = CekatPush.instance.logout();
      release.complete();
      await assertion;
      await logout;
      expect(commands, isNot(contains('identifyVerified')));
    } finally { await CekatPush.instance.detach(); messenger.setMockDecodedMessageHandler<Object?>(channel, null); }
  });
  test('late open subscriber gets bounded FIFO, identity transition clears pending', () async {
    final push = CekatPush.instance;
    for (var i = 0; i < 35; i++) {
      push.onEvent({'type': 'notificationOpen', 'data': {'payload': {'data': {'index': '$i'}, 'category': null, 'deepLink': null}, 'actionIdentifier': null}});
    }
    final received = <String>[];
    final subscription = push.notificationOpens.listen((open) => received.add(open.payload.data['index']!));
    await Future<void>.delayed(Duration.zero);
    expect(received, List.generate(32, (i) => '${i + 3}'));
    await subscription.cancel();
    push.onEvent({'type': 'notificationOpen', 'data': {'payload': {'data': {'index': 'stale'}, 'category': null, 'deepLink': null}, 'actionIdentifier': null}});
    await push.detach();
    final after = push.notificationOpens.listen((open) => received.add(open.payload.data['index']!));
    await Future<void>.delayed(Duration.zero);
    expect(received, isNot(contains('stale')));
    await after.cancel();
  });
  test('revocation retains captured provider for session renewal then clears it', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final tokenReply = Completer<Map<Object?, Object?>>();
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'idle', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    var requests = 0;
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      if (args[0] == 'identifyVerified') return [state];
      if (args[0] == 'logout') {
        CekatPush.instance.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'revoke', 'generation': 'revoke-generation', 'identityIdentifier': 'account'}});
        await tokenReply.future;
        return [<String, Object?>{...state, 'association': 'anonymous'}];
      }
      if (args[0] == 'resolveIdentityRequest') tokenReply.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await CekatPush.instance.identifyVerified(identityIdentifier: 'account', identityToken: () async { requests++; return 'renewed-host-token'; }, invalidateIdentityToken: () async {});
      await CekatPush.instance.logout();
      expect(requests, 1);
      expect((await tokenReply.future)['token'], 'renewed-host-token');
      expect((await tokenReply.future)['error'], false);
    } finally { await CekatPush.instance.detach(); messenger.setMockDecodedMessageHandler<Object?>(channel, null); }
  });
  test('failed unregister retains provider for retained native enrollment', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final reply = Completer<Map<Object?, Object?>>();
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'failed', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}, 'error': {'code': 'transport_failed', 'operation': 'unregister', 'httpStatus': 503, 'nativeCode': null}};
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      if (args[0] == 'identifyVerified' || args[0] == 'unregister') return [state];
      if (args[0] == 'resolveIdentityRequest') reply.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await CekatPush.instance.identifyVerified(identityIdentifier: 'account', identityToken: () async => 'retained-host-token', invalidateIdentityToken: () async {});
      final failed = await CekatPush.instance.unregister();
      expect(failed.error!.httpStatus, 503);
      CekatPush.instance.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'retained', 'generation': 'retained-generation', 'identityIdentifier': 'account'}});
      expect((await reply.future)['token'], 'retained-host-token');
      expect((await reply.future)['error'], false);
    } finally { await CekatPush.instance.detach(); messenger.setMockDecodedMessageHandler<Object?>(channel, null); }
  });
  test('successful unregister retains verified provider for analytics session renewal', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final reply = Completer<Map<Object?, Object?>>();
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'synced', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      if (args[0] == 'identifyVerified') return [state];
      if (args[0] == 'unregister') return [<String, Object?>{...state, 'association': 'unregistered'}];
      if (args[0] == 'resolveIdentityRequest') reply.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await CekatPush.instance.identifyVerified(identityIdentifier: 'account', identityToken: () async => 'analytics-renewal-token', invalidateIdentityToken: () async {});
      expect((await CekatPush.instance.unregister()).association, AssociationStatus.unregistered);
      CekatPush.instance.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'analytics-renewal', 'generation': 'current', 'identityIdentifier': 'account'}});
      final result = await reply.future;
      expect(result['token'], 'analytics-renewal-token');
      expect(result['error'], false);
    } finally { await CekatPush.instance.detach(); messenger.setMockDecodedMessageHandler<Object?>(channel, null); }
  });
  test('identity and lifecycle transitions stop an active queued-open flush', () async {
    final push = CekatPush.instance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'anonymous', 'sync': 'idle', 'authorization': 'denied', 'displayCapability': 'permission_denied', 'channelStates': <String, Object?>{}};
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final command = (message! as List)[0];
      return [command == 'identify' || command == 'identifyVerified' || command == 'logout' ? state : <String, Object?>{}];
    });
    void open(String index, [String? generation]) => push.onEvent({
      'type': 'notificationOpen', if (generation != null) 'generation': generation,
      'data': {'payload': {'data': {'index': index}, 'category': null, 'deepLink': null}, 'actionIdentifier': null},
    });
    try {
      for (final transition in ['identify', 'identifyVerified', 'logout', 'detach', 'generation']) {
        open('first');
        open('old');
        final received = <String>[];
        Future<void>? operation;
        final subscription = push.notificationOpens.listen((event) {
          received.add(event.payload.data['index']!);
          if (received.length == 1) {
            switch (transition) {
              case 'identify': operation = push.identify(const CekatIdentity(displayName: 'New', email: 'new@example.com')).then((_) {});
              case 'logout': operation = push.logout().then((_) {});
              case 'identifyVerified': operation = push.identifyVerified(identityIdentifier: 'new', identityToken: () async => 'token', invalidateIdentityToken: () async {}).then((_) {});
              case 'detach': operation = push.detach();
              case 'generation': open('new', 'changed-generation');
            }
          }
        });
        await Future<void>.delayed(Duration.zero);
        if (operation != null) await operation;
        expect(received, transition == 'generation' ? ['first', 'new'] : ['first'], reason: transition);
        await subscription.cancel();
        await push.detach();
      }
    } finally {
      await push.detach();
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    }
  });
  test('native identity validation restores provider without reviving stale replies', () async {
    final push = CekatPush.instance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'idle', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    final replies = <String, Completer<Map<Object?, Object?>>>{};
    final stale = Completer<String>();
    var tokenCalls = 0;
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      final command = args[0];
      final data = args[1] as Map;
      if (command == 'identify') return ['invalid_argument', 'Invalid identity', null];
      if (command == 'identifyVerified' && data['identityIdentifier'] == 'rejected') return ['invalid_identity', 'Invalid identity', null];
      if (command == 'identifyVerified') return [state];
      if (command == 'resolveIdentityRequest') replies[data['requestId']]!.complete(Map<Object?, Object?>.from(data));
      return [<String, Object?>{}];
    });
    void request(String id) {
      replies[id] = Completer<Map<Object?, Object?>>();
      push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': id, 'generation': 'native', 'identityIdentifier': 'account'}});
    }
    try {
      await push.identifyVerified(identityIdentifier: 'account', identityToken: () { tokenCalls++; return tokenCalls == 1 ? stale.future : Future.value('retained-token'); }, invalidateIdentityToken: () async {});
      request('stale');
      await expectLater(push.identify(const CekatIdentity(displayName: 'Name', email: 'name@example.com')), throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_argument')));
      stale.complete('stale-token');
      final staleReply = await replies['stale']!.future;
      expect(staleReply['error'], true);
      expect(staleReply['token'], isNull);
      request('after-identify');
      expect((await replies['after-identify']!.future)['token'], 'retained-token');
      await expectLater(push.identifyVerified(identityIdentifier: 'rejected', identityToken: () async => 'wrong-token', invalidateIdentityToken: () async {}), throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_identity')));
      request('after-verified');
      final retained = await replies['after-verified']!.future;
      expect(retained['error'], false);
      expect(retained['token'], 'retained-token');
    } finally {
      await push.detach();
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    }
  });
  test('late validation error cannot restore a superseded provider', () async {
    final push = CekatPush.instance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'idle', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    final invalidStarted = Completer<void>();
    final finishInvalid = Completer<void>();
    final reply = Completer<Map<Object?, Object?>>();
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      if (args[0] == 'identify') {
        invalidStarted.complete();
        await finishInvalid.future;
        return ['invalid_identity', 'Invalid identity', null];
      }
      if (args[0] == 'identifyVerified') return [state];
      if (args[0] == 'resolveIdentityRequest') reply.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await push.identifyVerified(identityIdentifier: 'old', identityToken: () async => 'old-token', invalidateIdentityToken: () async {});
      final invalid = push.identify(const CekatIdentity(displayName: 'Name', email: 'name@example.com'));
      final invalidResult = expectLater(invalid, throwsA(isA<PlatformException>()));
      await invalidStarted.future;
      await push.identifyVerified(identityIdentifier: 'new', identityToken: () async => 'new-token', invalidateIdentityToken: () async {});
      finishInvalid.complete();
      await invalidResult;
      push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'current', 'generation': 'native', 'identityIdentifier': 'new'}});
      expect((await reply.future)['token'], 'new-token');
    } finally {
      await push.detach();
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    }
  });
  test('rejected verified candidate cannot answer after provider restoration', () async {
    final push = CekatPush.instance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'idle', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    final candidateToken = Completer<String>();
    final replies = <String, Completer<Map<Object?, Object?>>>{};
    var verifiedCalls = 0;
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      if (args[0] == 'identifyVerified') {
        if (++verifiedCalls == 1) return [state];
        replies['candidate'] = Completer<Map<Object?, Object?>>();
        push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'candidate', 'generation': 'native', 'identityIdentifier': 'account'}});
        return ['invalid_identity', 'Invalid identity', null];
      }
      if (args[0] == 'resolveIdentityRequest') replies[(args[1] as Map)['requestId']]!.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await push.identifyVerified(identityIdentifier: 'account', identityToken: () async => 'old-token', invalidateIdentityToken: () async {});
      await expectLater(push.identifyVerified(identityIdentifier: 'account', identityToken: () => candidateToken.future, invalidateIdentityToken: () async {}), throwsA(isA<PlatformException>()));
      candidateToken.complete('candidate-token');
      final candidate = await replies['candidate']!.future;
      expect(candidate['error'], true);
      expect(candidate['token'], isNull);
      replies['restored'] = Completer<Map<Object?, Object?>>();
      push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'restored', 'generation': 'native', 'identityIdentifier': 'account'}});
      expect((await replies['restored']!.future)['token'], 'old-token');
    } finally {
      await push.detach();
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    }
  });
  test('invalid identities leave current provider and in-flight token untouched', () async {
    final push = CekatPush.instance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'idle', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    final token = Completer<String>();
    final reply = Completer<Map<Object?, Object?>>();
    final commands = <Object?>[];
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      commands.add(args[0]);
      if (args[0] == 'identifyVerified') return [state];
      if (args[0] == 'resolveIdentityRequest') reply.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await push.identifyVerified(identityIdentifier: 'account', identityToken: () => token.future, invalidateIdentityToken: () async {});
      push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'current', 'generation': 'native', 'identityIdentifier': 'account'}});
      for (final identity in [
        const CekatIdentity(displayName: '  ', email: 'a@example.com'),
        const CekatIdentity(displayName: 'Name'),
        const CekatIdentity(displayName: 'Name', email: ' ', phone: '123'),
        const CekatIdentity(displayName: 'Name', email: 'a@example.com', phone: '\t'),
      ]) {
        await expectLater(push.identify(identity), throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_identity')));
      }
      for (final identifier in ['', '  ', 'account\u0000', 'account\u0085']) {
        await expectLater(push.identifyVerified(identityIdentifier: identifier, identityToken: () async => 'wrong', invalidateIdentityToken: () async {}), throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'invalid_identity')));
      }
      token.complete('current-token');
      final result = await reply.future;
      expect(result['error'], false);
      expect(result['token'], 'current-token');
      expect(commands.where((command) => command == 'identifyVerified').length, 1);
      expect(commands, isNot(contains('identify')));
    } finally {
      await push.detach();
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    }
  });
  test('failed attach restores previous provider without reviving old replies', () async {
    final push = CekatPush.instance;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>('dev.flutter.pigeon.cekat_mobile.CekatHostApi.invoke', StandardMessageCodec());
    final state = <String, Object?>{'preferenceVersion': 0, 'initialization': 'ready', 'provider': 'ready', 'association': 'identified', 'sync': 'idle', 'authorization': 'authorized', 'displayCapability': 'enabled', 'channelStates': <String, Object?>{}};
    final attachStarted = Completer<void>();
    final rejectAttach = Completer<void>();
    final candidateToken = Completer<String>();
    final detachStarted = Completer<void>();
    final finishDetach = Completer<void>();
    final replies = <String, Completer<Map<Object?, Object?>>>{};
    var attempts = 0;
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      final args = message! as List;
      if (args[0] == 'attach') {
        attempts++;
        if (attempts == 2) {
          attachStarted.complete();
          await rejectAttach.future;
          return ['bridge_unavailable', 'Attach failed', null];
        }
      }
      if (args[0] == 'detach' && !detachStarted.isCompleted) { detachStarted.complete(); await finishDetach.future; }
      if (args[0] == 'identifyVerified' || args[0] == 'getState') return [state];
      if (args[0] == 'resolveIdentityRequest') replies[(args[1] as Map)['requestId']]!.complete(Map<Object?, Object?>.from(args[1] as Map));
      return [<String, Object?>{}];
    });
    try {
      await push.getState();
      final detaching = push.detach();
      await detachStarted.future;
      final old = push.identifyVerified(identityIdentifier: 'old', identityToken: () async => 'old-token', invalidateIdentityToken: () async {});
      final oldResult = expectLater(old, throwsA(anyOf(isA<StateError>(), isA<PlatformException>())));
      final candidate = push.identifyVerified(identityIdentifier: 'candidate', identityToken: () => candidateToken.future, invalidateIdentityToken: () async {});
      final candidateResult = expectLater(candidate, throwsA(isA<PlatformException>()));
      finishDetach.complete();
      await detaching;
      await attachStarted.future;
      replies['stale'] = Completer<Map<Object?, Object?>>();
      push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'stale', 'generation': 'native', 'identityIdentifier': 'candidate'}});
      rejectAttach.complete();
      await candidateResult;
      await oldResult;
      candidateToken.complete('candidate-token');
      final stale = await replies['stale']!.future;
      expect(stale['error'], true);
      expect(stale['token'], isNull);
      replies['after'] = Completer<Map<Object?, Object?>>();
      push.onEvent({'type': 'identityTokenRequested', 'data': {'requestId': 'after', 'generation': 'native', 'identityIdentifier': 'old'}});
      expect((await replies['after']!.future)['token'], 'old-token');
    } finally {
      await push.detach();
      messenger.setMockDecodedMessageHandler<Object?>(channel, null);
    }
  });
}
