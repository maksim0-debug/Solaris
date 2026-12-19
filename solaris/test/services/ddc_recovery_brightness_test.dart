import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solaris/models/circadian_mode.dart';
import 'package:solaris/models/current_day_phase.dart';
import 'package:solaris/models/settings_state.dart';
import 'package:solaris/models/smart_circadian_data.dart';
import 'package:solaris/models/solar_phase_model.dart';
import 'package:solaris/models/solar_phases_config.dart';
import 'package:solaris/models/solar_state.dart';
import 'package:solaris/models/temperature_state.dart';
import 'package:solaris/providers.dart';
import 'package:solaris/providers/lifecycle_provider.dart';
import 'package:solaris/providers/temperature_provider.dart';
import 'package:solaris/services/active_process_service.dart';
import 'package:solaris/services/brightness_service.dart';
import 'package:solaris/services/gaming_mode_service.dart';
import 'package:solaris/services/monitor_service.dart';
import 'package:solaris/services/storage_service.dart';
import 'package:solaris/services/weather_service.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../helpers/wait_until.dart';

class _MemoryStorage implements StorageService {
  final values = <String, String>{};

  @override
  Future<String?> load(String filename) async => values[filename];

  @override
  Future<void> save(String filename, String content) async {
    values[filename] = content;
  }

  @override
  Future<void> clear(String filename) async => values.remove(filename);
}

class _Settings extends SettingsNotifier {
  final bool autoBrightness;
  final double targetBrightness;

  _Settings({required this.autoBrightness, required this.targetBrightness});

  @override
  Future<Map<String, SettingsState>> build() async => {
    'all': SettingsState(
      isAutoBrightnessEnabled: autoBrightness,
      isSmartCircadianEnabled: false,
      isWeatherAdjustmentEnabled: false,
      circadianMode: CircadianMode.solarPhases,
      phasesConfig: SolarPhasesConfig(
        night: PhaseTarget(brightness: targetBrightness, temperature: 6500),
        sunrise: PhaseTarget(brightness: targetBrightness, temperature: 6500),
        day: PhaseTarget(brightness: targetBrightness, temperature: 6500),
        sunset: PhaseTarget(brightness: targetBrightness, temperature: 6500),
      ),
    ),
  };
}

class _Process extends ActiveProcessService {
  @override
  ActiveProcessState build() =>
      const ActiveProcessState(activeProcess: '', windowTitle: '');
}

class _Gaming extends GamingModeService {
  @override
  bool build() => false;
}

class _Weather extends WeatherNotifier {
  @override
  Future<WeatherData?> build() async => null;
}

class _Color extends ColorTemperatureEnabledNotifier {
  @override
  bool build() => false;
}

class _TemperatureSettings extends TemperatureSettingsNotifier {
  @override
  Future<Map<String, TemperatureState>> build() async => {
    'all': TemperatureState(isEnabled: false),
  };
}

class _AppVisibility extends AppLifecycleNotifier {
  @override
  AppVisibilityState build() => AppVisibilityState.minimized;
}

class _FakeMonitorService extends MonitorService {
  bool secondaryDdcSupported;
  int secondaryHardwareBrightness;
  int secondaryOverlayBrightness = 100;
  final writes = <({String device, int value, bool overlay})>[];

  _FakeMonitorService({
    required this.secondaryDdcSupported,
    required this.secondaryHardwareBrightness,
  });

  @override
  Future<List<MonitorInfo>> getConnectedMonitors() async => [
    MonitorInfo(
      id: 'DISPLAY1',
      name: 'ASUS VG259QMR5A',
      friendlyName: 'ASUS VG259QMR5A',
      deviceName: 'DISPLAY1',
      deviceIdHash: 'primary',
      isPrimary: true,
      realBrightness: 99,
      isDdcSupported: true,
    ),
    MonitorInfo(
      id: 'DISPLAY2',
      name: 'LG IPS224',
      friendlyName: 'LG IPS224',
      deviceName: 'DISPLAY2',
      deviceIdHash: 'secondary',
      isPrimary: false,
      realBrightness: secondaryDdcSupported
          ? secondaryHardwareBrightness
          : secondaryOverlayBrightness,
      isDdcSupported: secondaryDdcSupported,
    ),
  ];

  @override
  Future<bool> setBrightness(
    String deviceName,
    int brightness, {
    bool isOverlayOnly = false,
  }) async {
    writes.add((device: deviceName, value: brightness, overlay: isOverlayOnly));
    if (deviceName == 'DISPLAY2') {
      if (isOverlayOnly) {
        secondaryOverlayBrightness = brightness;
      } else {
        secondaryHardwareBrightness = brightness;
      }
    }
    return true;
  }
}

SolarState _solar() {
  final date = DateTime(2026, 12, 19);
  DateTime hour(int value) => date.add(Duration(hours: value));
  return SolarState(
    phases: SolarPhaseModel(
      sunrise: hour(7),
      sunset: hour(16),
      goldenHourMorning: hour(7),
      goldenHourMorningEnd: hour(8),
      goldenHourEvening: hour(15),
      goldenHourEveningEnd: hour(16),
      civilTwilightBegin: hour(6),
      nextDayCivilTwilightBegin: hour(6).add(const Duration(days: 1)),
      civilTwilightEnd: hour(17),
      astronomicalDawn: hour(5),
      civilDusk: hour(17),
      solarNoon: hour(12),
      astronomicalDusk: hour(18),
    ),
    currentPhase: CurrentDayPhase.zenith,
    timeUntilNextEvent: const Duration(hours: 2),
    nextEventType: SolarEventType.goldenHourEvening,
    sunElevation: 20,
    sunAzimuth: 180,
    sunZenith: 70,
    sunProgress: 0.5,
    uvIndex: 0,
    spectralIntensity: 0,
    azimuthTrend: '',
    elevationTrend: '',
    zenithTrend: '',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    tzdata.initializeTimeZones();
  });

  group('DDC/CI recovery brightness re-application', () {
    Future<({ProviderContainer container, _FakeMonitorService monitor})>
    createContainer({
      required bool autoBrightness,
      required double targetBrightness,
      required int secondaryHardwareBrightness,
      double manualBrightness = 99.0,
    }) async {
      SharedPreferences.setMockInitialValues({
        'auto_brightness_enabled': autoBrightness,
        'manual_brightness': manualBrightness,
        'last_known_brightness': targetBrightness,
      });
      final prefs = await SharedPreferences.getInstance();
      final monitor = _FakeMonitorService(
        secondaryDdcSupported: false,
        secondaryHardwareBrightness: secondaryHardwareBrightness,
      );
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          storageServiceProvider.overrideWithValue(_MemoryStorage()),
          settingsProvider.overrideWith(
            () => _Settings(
              autoBrightness: autoBrightness,
              targetBrightness: targetBrightness,
            ),
          ),
          temperatureSettingsProvider.overrideWith(_TemperatureSettings.new),
          monitorServiceProvider.overrideWithValue(monitor),
          brightnessServiceProvider.overrideWithValue(BrightnessService()),
          activeProcessServiceProvider.overrideWith(_Process.new),
          gamingModeProvider.overrideWith(_Gaming.new),
          currentWeatherProvider.overrideWith(_Weather.new),
          isColorTemperatureEnabledProvider.overrideWith(_Color.new),
          appLifecycleProvider.overrideWith(_AppVisibility.new),
          effectiveTimezoneProvider.overrideWithValue(
            tz.getLocation('Europe/Kyiv'),
          ),
          solarStateStreamProvider.overrideWith(
            (ref) => Stream.value(_solar()),
          ),
          smartCircadianAdjustmentsProvider.overrideWith(
            (ref, id) => const SmartCircadianData.neutral(),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.listen<void>(circadianAdjustmentProvider, (_, _) {});
      if (autoBrightness) {
        container.listen<AsyncValue<SolarState>>(
          solarStateStreamProvider,
          (_, _) {},
        );
      }
      await container.read(monitorListProvider.future);
      await container.read(settingsProvider.future);
      if (autoBrightness) {
        await container.read(solarStateStreamProvider.future);
      }

      await waitUntil(
        () => monitor.writes.any((w) => w.device == 'DISPLAY2' && w.overlay),
        reason: 'Initial overlay-only target must be applied to DISPLAY2',
      );
      return (container: container, monitor: monitor);
    }

    test(
      'auto-brightness re-applies target when DDC/CI returns after recheck',
      () async {
        final env = await createContainer(
          autoBrightness: true,
          targetBrightness: 99,
          secondaryHardwareBrightness: 32,
        );
        env.monitor.writes.clear();

        // User powers monitor back on and clicks "Check DDC/CI again"
        env.monitor.secondaryDdcSupported = true;
        env.container.invalidate(monitorListProvider);
        await env.container.read(monitorListProvider.future);

        await waitUntil(
          () => env.monitor.writes.any(
            (w) => w.device == 'DISPLAY2' && !w.overlay && w.value == 99,
          ),
          reason:
              'Auto-brightness target (99%) must be applied over DDC/CI after recheck',
        );

        final ddcWrites = env.monitor.writes
            .where((w) => w.device == 'DISPLAY2' && !w.overlay)
            .toList();
        expect(ddcWrites, isNotEmpty);
        expect(ddcWrites.last.value, 99);
        expect(env.monitor.secondaryHardwareBrightness, 99);
      },
    );

    test(
      'manual brightness re-applies target when DDC/CI returns after recheck',
      () async {
        final env = await createContainer(
          autoBrightness: false,
          targetBrightness: 99,
          manualBrightness: 78,
          secondaryHardwareBrightness: 32,
        );
        await waitUntil(
          () => env.monitor.secondaryOverlayBrightness == 78,
          reason: 'Initial manual brightness (78%) must be applied via overlay',
        );
        env.monitor.writes.clear();

        env.monitor.secondaryDdcSupported = true;
        env.container.invalidate(monitorListProvider);
        await env.container.read(monitorListProvider.future);

        await waitUntil(
          () => env.monitor.secondaryHardwareBrightness == 78,
          reason:
              'Manual brightness (78%) must be applied over DDC/CI after recheck',
        );

        final ddcWrites = env.monitor.writes
            .where((w) => w.device == 'DISPLAY2' && !w.overlay)
            .toList();
        expect(ddcWrites, isNotEmpty);
        expect(ddcWrites.last.value, 78);
      },
    );

    test(
      'recheck with DDC/CI still unavailable does not trigger redundant writes',
      () async {
        final env = await createContainer(
          autoBrightness: true,
          targetBrightness: 99,
          secondaryHardwareBrightness: 32,
        );
        await waitUntil(
          () => env.monitor.secondaryOverlayBrightness == 99,
          reason: 'Initial overlay target must settle before recheck',
        );
        env.monitor.writes.clear();

        env.container.invalidate(monitorListProvider);
        await env.container.read(monitorListProvider.future);
        await Future<void>.delayed(const Duration(milliseconds: 100));

        expect(
          env.monitor.writes.where((w) => w.device == 'DISPLAY2'),
          isEmpty,
        );
      },
    );
  });

  group('BrightnessService hardware desync & mode switch', () {
    test(
      'writes DDC/CI target when cached brightness matched target but hardware differs',
      () async {
        final service = BrightnessService();
        addTearDown(service.dispose);
        final hardware = _FakeMonitorService(
          secondaryDdcSupported: true,
          secondaryHardwareBrightness: 32,
        );
        final reported = <int>[];

        // Simulates stale cached value from overlay-only sync without mode flag
        service.syncHardwareBrightness('DISPLAY2', 99);

        service.applyBrightnessSmoothly(
          selection: 'DISPLAY2',
          targetValue: 99,
          monitors: [
            MonitorInfo(
              id: 'DISPLAY2',
              name: 'LG IPS224',
              friendlyName: 'LG IPS224',
              deviceName: 'DISPLAY2',
              deviceIdHash: 'secondary',
              isPrimary: false,
              realBrightness: 32,
              isDdcSupported: true,
            ),
          ],
          monitorService: hardware,
          isManual: false,
          isUIVisible: false,
          updateBrightnessCallback: (_, value) => reported.add(value),
        );

        await waitUntil(
          () => hardware.secondaryHardwareBrightness == 99,
          reason: 'Hardware at 32% must receive target 99% despite cached 99%',
        );
        expect(reported, [99]);
      },
    );

    test(
      'starts transition from observed DDC/CI hardware brightness after overlay mode',
      () async {
        final service = BrightnessService();
        addTearDown(service.dispose);
        final hardware = _FakeMonitorService(
          secondaryDdcSupported: false,
          secondaryHardwareBrightness: 32,
        );

        // First apply overlay brightness 99
        service.applyBrightnessSmoothly(
          selection: 'DISPLAY2',
          targetValue: 99,
          monitors: [
            MonitorInfo(
              id: 'DISPLAY2',
              name: 'LG IPS224',
              friendlyName: 'LG IPS224',
              deviceName: 'DISPLAY2',
              deviceIdHash: 'secondary',
              isPrimary: false,
              realBrightness: 100,
              isDdcSupported: false,
            ),
          ],
          monitorService: hardware,
          isManual: false,
          isUIVisible: false,
          updateBrightnessCallback: (_, _) {},
        );
        await waitUntil(() => hardware.secondaryOverlayBrightness == 99);
        hardware.writes.clear();

        // Now DDC/CI returns at 32% while target is 70%
        service.applyBrightnessSmoothly(
          selection: 'DISPLAY2',
          targetValue: 70,
          monitors: [
            MonitorInfo(
              id: 'DISPLAY2',
              name: 'LG IPS224',
              friendlyName: 'LG IPS224',
              deviceName: 'DISPLAY2',
              deviceIdHash: 'secondary',
              isPrimary: false,
              realBrightness: 32,
              isDdcSupported: true,
            ),
          ],
          monitorService: hardware,
          isManual: false,
          isUIVisible: true,
          updateBrightnessCallback: (_, _) {},
        );

        await waitUntil(
          () => !service.isTransitioning('DISPLAY2'),
          reason: 'Transition from observed 32% to 70% must complete',
        );
        expect(hardware.writes.first.overlay, isFalse);
        expect(hardware.writes.first.value, 33);
        expect(hardware.writes.last.value, 70);
      },
    );
  });

  group('MonitorService mode-switch cache invalidation', () {
    const channel = MethodChannel('com.solaris.monitor/names');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    test(
      'switching DDC/CI -> overlay -> DDC/CI does not skip clearing overlay',
      () async {
        final service = MonitorService();
        final calls = <Map<String, dynamic>>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setMonitorBrightness') {
            calls.add(Map<String, dynamic>.from(call.arguments as Map));
            return true;
          }
          return null;
        });
        addTearDown(() {
          service.dispose();
          messenger.setMockMethodCallHandler(channel, null);
        });

        expect(
          await service.setBrightness('DISPLAY2', 99, isOverlayOnly: false),
          isTrue,
        );
        expect(
          await service.setBrightness('DISPLAY2', 50, isOverlayOnly: true),
          isTrue,
        );
        // Hardware may still be at 99%, yet native MUST be called to clear the overlay!
        expect(
          await service.setBrightness('DISPLAY2', 99, isOverlayOnly: false),
          isTrue,
        );

        expect(calls, hasLength(3));
        expect(calls[2]['brightness'], 99);
        expect(calls[2]['isOverlayOnly'], isFalse);
      },
    );
  });
}
