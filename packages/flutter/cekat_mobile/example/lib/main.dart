import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:cekat_mobile/cekat_mobile.dart';
import 'package:flutter/material.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ExampleApp());
}

class ExampleApp extends StatefulWidget {
  const ExampleApp({super.key, this.baseUrl = const String.fromEnvironment('CEKAT_BASE_URL'), this.appKey = const String.fromEnvironment('CEKAT_APP_KEY'), this.sdkKey = const String.fromEnvironment('CEKAT_SDK_KEY')});
  final String baseUrl, appKey, sdkKey;
  @override State<ExampleApp> createState() => _ExampleAppState();
}

class _ExampleAppState extends State<ExampleApp> {
  CekatNavigationTracker? tracker;
  NavigatorObserver? observer;
  String? error;
  bool starting = false;

  Future<void> start() async {
    if (starting) return;
    setState(() { starting = true; error = null; });
    try {
      if ([widget.baseUrl, widget.appKey, widget.sdkKey].any((value) => value.isEmpty)) {
        throw StateError('Provide CEKAT_BASE_URL, CEKAT_APP_KEY and CEKAT_SDK_KEY with --dart-define.');
      }
      final initialState = await CekatPush.instance.initialize(CekatPushConfiguration(
        baseUrl: widget.baseUrl, appKey: widget.appKey, sdkKey: widget.sdkKey,
        automaticPageTrackingEnabled: false,
        android: CekatAndroidConfiguration(smallNotificationIcon: 'ic_cekat_notification'),
      ));
      if (initialState.initialization != InitializationStatus.ready) {
        throw StateError('SDK initialization failed: ${initialState.error?.code ?? initialState.initialization.name}');
      }
      final navigation = CekatPush.instance.navigationTracker(routeName: (route) => switch (route.settings.name) {
        '/' => 'home',
        '/details' => 'details',
        _ => null,
      });
      if (!await navigation.ready) {
        await navigation.dispose();
        throw StateError('Native navigation tracking could not be activated.');
      }
      if (!mounted) { await navigation.dispose(); return; }
      setState(() { tracker = navigation; observer = navigation.observer(); });
    } catch (value) { if (mounted) setState(() => error = '$value'); }
    finally { if (mounted) setState(() => starting = false); }
  }

  @override void dispose() { unawaited(CekatPush.instance.detach()); super.dispose(); }
  @override Widget build(BuildContext context) {
    if (observer == null) {
      return MaterialApp(key: const ValueKey('startup'), home: Scaffold(body: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (error != null) Text(error!),
        ElevatedButton(onPressed: starting ? null : start, child: const Text('Initialize and start')),
      ]))));
    }
    return MaterialApp(
      key: const ValueKey('initialized'),
      navigatorObservers: [observer!],
      initialRoute: '/',
      routes: {
        '/': (_) => const PushExample(),
        '/details': (_) => Scaffold(appBar: AppBar(title: const Text('Details')), body: const Center(child: Text('A tracked named route'))),
      },
    );
  }
}
class PushExample extends StatefulWidget {
  const PushExample({super.key});
  @override State<PushExample> createState() => _PushExampleState();
}
class _PushExampleState extends State<PushExample> with WidgetsBindingObserver {
  final push = CekatPush.instance;
  final identity = TextEditingController();
  final displayName = TextEditingController();
  final email = TextEditingController();
  final phone = TextEditingController();
  final session = TextEditingController();
  final category = TextEditingController(text: 'marketing');
  final metadata = TextEditingController(text: '{}');
  final log = <String>[];
  final subscriptions = <StreamSubscription<Object?>>[];
  bool enabled = true;
  CekatPushState? state;
  static const tokenUrl = String.fromEnvironment('CEKAT_IDENTITY_TOKEN_URL');
  static const invalidationUrl = String.fromEnvironment('CEKAT_IDENTITY_INVALIDATION_URL');
  @override void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    subscriptions.add(push.states.listen((value) { if (mounted) setState(() => state = value); }));
    subscriptions.add(push.notificationOpens.listen((open) => record('Open: ${open.payload.data}, category=${open.payload.category}, deepLink=${open.payload.deepLink}, action=${open.actionIdentifier}. Host must authorize navigation.')));
    subscriptions.add(push.errors.listen((error) => record('Callback error: $error')));
  }
  void record(String text) { if (mounted) setState(() { log.insert(0, text); if (log.length > 40) log.removeLast(); }); }
  Future<void> run(Future<Object?> Function() operation) async {
    try { final result = await operation(); record(result is CekatPushState ? 'State: ${result.initialization.name}, ${result.association.name}, error=${result.error?.code}' : '$result'); }
    catch (error) { record('Error: $error'); }
  }
  // This example contract is YOUR authenticated backend, never a Cekat endpoint.
  // Capture account + session before registering handlers; an old async reply
  // cannot read credentials entered for the replacement account.
  Future<String?> backend(String url, String account, String credential, {required bool invalidate}) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || credential.isEmpty) throw StateError('Configure HTTPS identity endpoints and enter a real authenticated host session.');
    final client = HttpClient();
    try {
      final request = await client.postUrl(uri);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $credential');
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'identityIdentifier': account}));
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) throw StateError('Host identity endpoint HTTP ${response.statusCode}');
      if (invalidate) { await response.drain<void>(); return null; }
      final body = jsonDecode(await utf8.decoder.bind(response).join()) as Map<String, dynamic>;
      final token = body['identityToken'];
      if (token is! String || token.isEmpty) throw StateError('Host endpoint must return a nonempty identityToken');
      return token;
    } finally { client.close(force: true); }
  }
  Future<CekatPushState> verified() {
    final account = identity.text;
    final credential = session.text;
    return push.identifyVerified(identityIdentifier: account,
      identityToken: () async => (await backend(tokenUrl, account, credential, invalidate: false))!,
      invalidateIdentityToken: () async { await backend(invalidationUrl, account, credential, invalidate: true); });
  }
  @override void didChangeAppLifecycleState(AppLifecycleState lifecycle) { if (lifecycle == AppLifecycleState.resumed) unawaited(run(push.refresh)); }
  @override void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final subscription in subscriptions) { unawaited(subscription.cancel()); }
    for (final controller in [identity, displayName, email, phone, session, category, metadata]) { controller.dispose(); }
    super.dispose();
  }
  @override Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Cekat native push')),
    body: ListView(padding: const EdgeInsets.all(16), children: [
      const Text('Real backend and push delivery credentials required. Android uses Firebase; iOS can use Firebase or direct APNs. Notification opens do not navigate automatically.'),
      if (state != null) Text('Installation ${state!.installationId}\nApp ${state!.appId}\nInit ${state!.initialization.name}; provider ${state!.provider.name}\nAssociation ${state!.association.name}; sync ${state!.sync.name}\nAuthorization ${state!.authorization.name}; display ${state!.displayCapability.name}\nChannels ${state!.channelStates}; preferences v${state!.preferenceVersion}\nObserved ${state!.observedAt}\nError ${state!.error?.code} / ${state!.error?.operation} / HTTP ${state!.error?.httpStatus} / native ${state!.error?.nativeCode}'),
      Wrap(spacing: 8, children: [button('State', push.getState), button('Refresh', push.refresh), button('Permission', push.requestNotificationPermission)]),
      Wrap(spacing: 8, children: [
        ElevatedButton(onPressed: () => Navigator.of(context).pushNamed('/details'), child: const Text('Open details')),
        button('Track event', () => push.trackEvent('example_action', {'source': 'example'})),
        button('Track manual page', () => push.trackPage('manual_example')),
        button('Disable analytics', () => push.setAnalyticsEnabled(false)),
        button('Enable analytics', () => push.setAnalyticsEnabled(true)),
        button('Disable attribution', () => push.setAttributionEnabled(false)),
        button('Enable attribution', () => push.setAttributionEnabled(true)),
      ]),
      TextField(controller: identity, decoration: const InputDecoration(labelText: 'Identity identifier')),
      TextField(controller: displayName, decoration: const InputDecoration(labelText: 'Asserted display name')),
      TextField(controller: email, decoration: const InputDecoration(labelText: 'Asserted email (optional)')),
      TextField(controller: phone, decoration: const InputDecoration(labelText: 'Asserted phone (optional)')),
      TextField(controller: session, obscureText: true, decoration: const InputDecoration(labelText: 'Authenticated host session (memory only)')),
      Wrap(spacing: 8, children: [button('Asserted login', () => push.identify(CekatIdentity(displayName: displayName.text, email: email.text.isEmpty ? null : email.text, phone: phone.text.isEmpty ? null : phone.text))), button('Verified login', verified), button('Logout', () async { final result = await push.logout(); session.clear(); return result; }), button('Unregister', push.unregister)]),
      TextField(controller: category, decoration: const InputDecoration(labelText: 'Preference category')),
      SwitchListTile(title: const Text('Category enabled'), value: enabled, onChanged: (v) => setState(() => enabled = v)),
      button('Set preferences', () => push.setPreferences({category.text: enabled})),
      TextField(controller: metadata, decoration: const InputDecoration(labelText: 'Action metadata JSON string map')),
      button('Report action', () => push.reportAction(Map<String, String>.from(jsonDecode(metadata.text) as Map))),
      for (final entry in log) Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(entry)),
    ]),
  );
  Widget button(String label, Future<Object?> Function() operation) => ElevatedButton(onPressed: () => run(operation), child: Text(label));
}
