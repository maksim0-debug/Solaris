import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:solaris/models/settings_state.dart';
import 'package:solaris/providers.dart';
import 'package:solaris/services/monitor_service.dart';

class _TestMonitorService extends MonitorService {
  @override
  Future<List<MonitorInfo>> getConnectedMonitors() async {
    return [
      MonitorInfo(
        id: r'\\.\DISPLAY1\Monitor0',
        name: 'Test Monitor',
        friendlyName: 'Test Display',
        deviceName: r'\\.\DISPLAY1\Monitor0',
        deviceIdHash: 'test1234',
        isPrimary: true,
        realBrightness: 80,
        realTemperature: 6500,
      ),
    ];
  }
}

class _TestSettingsNotifier extends SettingsNotifier {
  final SettingsState _initial;
  _TestSettingsNotifier(this._initial);

  @override
  Future<Map<String, SettingsState>> build() async {
    return {'all': _initial};
  }

  void pushState(SettingsState updated) {
    state = AsyncData({'all': updated});
  }
}

/// Finds a base port where [basePort .. basePort + 9] are all available.
Future<int> _findFreePortRange() async {
  for (int attempt = 0; attempt < 20; attempt++) {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final candidate = probe.port;
    await probe.close();
    if (candidate > 65000) continue;

    final sockets = <ServerSocket>[];
    bool allFree = true;
    try {
      for (int offset = 0; offset <= 9; offset++) {
        sockets.add(
          await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            candidate + offset,
          ),
        );
      }
    } catch (_) {
      allFree = false;
    } finally {
      for (final s in sockets) {
        await s.close();
      }
    }

    if (allFree) return candidate;
  }
  throw StateError('Unable to find 10 contiguous free loopback ports');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dummyPosition = Position(
    latitude: 50.4501,
    longitude: 30.5234,
    timestamp: DateTime.now(),
    accuracy: 0,
    altitude: 0,
    heading: 0,
    speed: 0,
    speedAccuracy: 0,
    altitudeAccuracy: 0,
    headingAccuracy: 0,
  );

  late ProviderContainer container;
  late _TestSettingsNotifier settingsNotifier;
  late int configuredPort;

  setUp(() async {
    HttpOverrides.global = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall methodCall) async => '.',
        );

    configuredPort = await _findFreePortRange();
    final initialSettings = SettingsState(
      isApiServerEnabled: true,
      isSleepIpcServerEnabled: true,
      isLocalIpcServerEnabled: true,
      apiServerPort: configuredPort,
      localIpcServerPort: configuredPort,
      requireLocalToken: false,
    );

    settingsNotifier = _TestSettingsNotifier(initialSettings);
    container = ProviderContainer(
      overrides: [
        locationStreamProvider.overrideWith(
          (ref) => Stream.value(dummyPosition),
        ),
        monitorServiceProvider.overrideWithValue(_TestMonitorService()),
        settingsProvider.overrideWith(() => settingsNotifier),
      ],
    );

    await container.read(settingsProvider.future);
    final ipcNotifier = container.read(localIpcServiceProvider.notifier);
    await ipcNotifier.start();
  });

  tearDown(() async {
    try {
      await container.read(localIpcServiceProvider.notifier).stop();
    } catch (_) {}
    container.dispose();
  });

  group('Sleep-Resume & Concurrent Lifecycle Port Stability', () {
    test(
      'Given running server and suspended listener, when duplicate resume events fire during bind window, server stops once and stays on configuredPort',
      () async {
        final powerListener = container.read(windowsPowerListenerProvider);
        expect(
          container.read(localIpcServiceProvider).port,
          equals(configuredPort),
        );

        await powerListener.handleSystemSuspend();
        expect(powerListener.isSuspended, isTrue);

        // Trigger the second OS wake event on the event queue right after stop()
        // finishes and start() #1 has entered HttpServer.bind().
        bool secondTriggered = false;
        Future<void>? secondResume;
        int startTransitions = 0;
        final sub = container.listen(localIpcServiceProvider, (prev, next) {
          if (prev?.isRunning == true && !next.isRunning && !secondTriggered) {
            secondTriggered = true;
            final completer = Completer<void>();
            secondResume = completer.future;
            Timer.run(() async {
              try {
                await powerListener.handleSystemResume();
              } finally {
                completer.complete();
              }
            });
          }
          if (prev?.isRunning != true && next.isRunning) {
            startTransitions++;
          }
        });

        try {
          await powerListener.handleSystemResume();
          if (secondResume != null) {
            await secondResume;
          }
        } finally {
          sub.close();
        }

        final ipcState = container.read(localIpcServiceProvider);
        expect(ipcState.isRunning, isTrue);
        expect(
          ipcState.port,
          equals(configuredPort),
          reason:
              'Server drifted to port ${ipcState.port} instead of staying on $configuredPort',
        );
        expect(
          startTransitions,
          equals(1),
          reason:
              'Duplicate OS wake events should trigger exactly one server restart, not $startTransitions',
        );
        expect(powerListener.isSuspended, isFalse);

        final client = HttpClient();
        try {
          final req = await client.getUrl(
            Uri.parse('http://127.0.0.1:$configuredPort/api/v1/health'),
          );
          final resp = await req.close();
          expect(resp.statusCode, equals(HttpStatus.ok));
          final body = jsonDecode(await resp.transform(utf8.decoder).join());
          expect(body['status'], equals('ok'));
        } finally {
          client.close(force: true);
        }
      },
    );

    test(
      'Given running server, when overlapping restartServer calls hit bind window, server stays on configuredPort',
      () async {
        final ipcNotifier = container.read(localIpcServiceProvider.notifier);

        bool overlapTriggered = false;
        Future<void>? overlapRestart;
        final sub = container.listen(localIpcServiceProvider, (prev, next) {
          if (prev?.isRunning == true && !next.isRunning && !overlapTriggered) {
            overlapTriggered = true;
            final completer = Completer<void>();
            overlapRestart = completer.future;
            Timer.run(() async {
              try {
                await ipcNotifier.restartServer();
              } finally {
                completer.complete();
              }
            });
          }
        });

        try {
          await ipcNotifier.restartServer();
          if (overlapRestart != null) {
            await overlapRestart;
          }
        } finally {
          sub.close();
        }

        final ipcState = container.read(localIpcServiceProvider);
        expect(ipcState.isRunning, isTrue);
        expect(
          ipcState.port,
          equals(configuredPort),
          reason:
              'Overlapping restartServer drifted to port ${ipcState.port} instead of $configuredPort',
        );
      },
    );

    test(
      'Given running server, when settingsProvider updates concurrently with restartServer, server stays on configuredPort',
      () async {
        final ipcNotifier = container.read(localIpcServiceProvider.notifier);
        final current = container.read(settingsProvider).value!['all']!;

        final restartFuture = ipcNotifier.restartServer();
        settingsNotifier.pushState(
          current.copyWith(requireLocalToken: !current.requireLocalToken),
        );
        await restartFuture;
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final ipcState = container.read(localIpcServiceProvider);
        expect(ipcState.isRunning, isTrue);
        expect(ipcState.port, equals(configuredPort));
      },
    );

    test(
      'Given configuredPort has a brief transient bind conflict (<150ms), start() retries configuredPort before falling back',
      () async {
        final ipcNotifier = container.read(localIpcServiceProvider.notifier);
        await ipcNotifier.stop();

        // Briefly hold configuredPort to simulate Windows socket teardown delay
        final transientSocket = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          configuredPort,
        );
        Timer(const Duration(milliseconds: 80), () async {
          await transientSocket.close();
        });

        await ipcNotifier.start();

        final ipcState = container.read(localIpcServiceProvider);
        expect(ipcState.isRunning, isTrue);
        expect(
          ipcState.port,
          equals(configuredPort),
          reason:
              'Transient bind conflict caused permanent drift to ${ipcState.port} instead of retrying $configuredPort',
        );
      },
    );
  });
}
