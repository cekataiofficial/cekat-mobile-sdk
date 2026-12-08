import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(PigeonOptions(
  dartOut: 'lib/src/bridge.g.dart',
  kotlinOut: 'android/src/main/kotlin/ai/cekat/flutter/Bridge.g.kt',
  kotlinOptions: KotlinOptions(package: 'ai.cekat.flutter'),
  swiftOut: 'ios/cekat_mobile/Sources/cekat_mobile/Bridge.g.swift',
))
@HostApi()
abstract class CekatHostApi {
  @async
  Map<String, Object?> invoke(String command, Map<String, Object?> arguments);
}

@FlutterApi()
abstract class CekatFlutterApi {
  void onEvent(Map<String, Object?> event);
}
