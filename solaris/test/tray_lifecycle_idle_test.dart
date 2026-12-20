import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:solaris/providers/lifecycle_provider.dart';

class _FakeWindowVisibilityProbe implements WindowVisibilityProbe {
  _FakeWindowVisibilityProbe({
    this.visible = true,
    this.minimized = false,
    this.preventClose = true,
  });

  bool visible;
  bool minimized;
  bool preventClose;
  int hideCalls = 0;
  int trimCalls = 0;
  Completer<bool>? pendingIsVisible;

  @override
  Future<bool> isVisible() {
    if (pendingIsVisible != null) {
      return pendingIsVisible!.future;
    }
    return Future<bool>.value(visible);
  }

  @override
  Future<bool> isMinimized() => Future<bool>.value(minimized);

  @override
  Future<bool> isPreventClose() => Future<bool>.value(preventClose);

  @override
  Future<void> hide() async {
    hideCalls++;
    visible = false;
  }

  @override
  void trimMemory() {
    trimCalls++;
  }
}

class _SpinningTickerWidget extends StatefulWidget {
  const _SpinningTickerWidget({required this.onTick});
  final VoidCallback onTick;

  @override
  State<_SpinningTickerWidget> createState() => _SpinningTickerWidgetState();
}

class _SpinningTickerWidgetState extends State<_SpinningTickerWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 200),
        )..addListener(() {
          widget.onTick();
        });
    _controller.repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _controller,
      child: const SizedBox(width: 10, height: 10),
    );
  }
}

void main() {
  group('AppLifecycleNotifier startup args (BDD)', () {
    test(
      'Given --tray startup arg, When appLifecycleProvider initializes, Then visibility is hidden',
      () {
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(['--tray'])],
        );
        addTearDown(container.dispose);

        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.hidden,
          reason:
              'Launching with --tray must start detached in hidden state to prevent hidden GPU/CPU render loops',
        );
      },
    );

    test(
      'Given --minimized startup arg, When appLifecycleProvider initializes, Then visibility is minimized',
      () {
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(['--minimized'])],
        );
        addTearDown(container.dispose);

        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.minimized,
        );
      },
    );

    test(
      'Given no tray/minimized startup args, When appLifecycleProvider initializes, Then visibility is visible',
      () {
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(const [])],
        );
        addTearDown(container.dispose);

        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.visible,
        );
      },
    );
  });

  group('WindowLifecycleCoordinator state synchronization (BDD)', () {
    test(
      'Given window hidden in tray, When spurious AppLifecycleState.resumed or focus fires, Then state stays hidden',
      () async {
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(['--tray'])],
        );
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: false,
          minimized: false,
        );
        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        await coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);

        await coordinator.handleWindowFocus();
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);

        await coordinator.handleWindowRestore();
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);
        expect(probe.trimCalls, greaterThanOrEqualTo(1));
      },
    );

    test(
      'Given window minimized to taskbar, When spurious AppLifecycleState.resumed fires, Then state stays minimized',
      () async {
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(['--minimized'])],
        );
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: true,
          minimized: true,
        );
        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        await coordinator.handleAppLifecycleState(AppLifecycleState.resumed);
        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.minimized,
        );

        await coordinator.handleWindowFocus();
        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.minimized,
        );
      },
    );

    test(
      'Given state drifted to visible while OS window is hidden, When inactive/hidden/blur fires, Then coordinator self-heals to hidden',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: false,
          minimized: false,
        );
        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.visible,
        );

        await coordinator.handleAppLifecycleState(AppLifecycleState.hidden);
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);

        container.read(appLifecycleProvider.notifier).setVisible();
        await coordinator.handleWindowBlur();
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);
      },
    );

    test(
      'Given window is visible on desktop and loses focus (not minimized), When blur fires, Then visibility stays visible',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: true,
          minimized: false,
        );
        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        await coordinator.handleWindowBlur();
        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.visible,
        );
        expect(probe.trimCalls, 0);
      },
    );

    test(
      'Given window is closed with preventClose=true, When handleWindowClose runs, Then state becomes hidden and window hides & trims memory',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: true,
          minimized: false,
          preventClose: true,
        );
        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        await coordinator.handleWindowClose();
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);
        expect(probe.hideCalls, 1);
        expect(probe.trimCalls, 1);
        expect(probe.visible, isFalse);
      },
    );

    test(
      'Given an in-flight focus probe resolves after handleWindowClose, Then stale probe is discarded and state remains hidden',
      () async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: true,
          minimized: false,
        );
        final staleFocusCheck = Completer<bool>();
        probe.pendingIsVisible = staleFocusCheck;

        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        final focusFuture = coordinator.handleWindowFocus();

        // Window closes to tray before the earlier isVisible() call resolves.
        await coordinator.handleWindowClose();
        expect(container.read(appLifecycleProvider), AppVisibilityState.hidden);

        // Now the stale probe resolves claiming the window was visible.
        staleFocusCheck.complete(true);
        await focusFuture;

        expect(
          container.read(appLifecycleProvider),
          AppVisibilityState.hidden,
          reason:
              'Stale async window visibility probe must never overwrite a newer hide transition',
        );
      },
    );
  });

  group('WindowLifecycleCoordinator property-based invariants (PBT)', () {
    test(
      'Randomized OS state and event sequences never leave appLifecycleProvider visible while hidden or minimized',
      () async {
        final rng = Random(42069);
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(['--tray'])],
        );
        addTearDown(container.dispose);
        final probe = _FakeWindowVisibilityProbe(
          visible: false,
          minimized: false,
        );
        final coordinator = WindowLifecycleCoordinator(
          container: container,
          probe: probe,
        );

        for (var i = 0; i < 250; i++) {
          final mode = rng.nextInt(3);
          if (mode == 0) {
            // Hidden in tray
            probe.visible = false;
            probe.minimized = false;
          } else if (mode == 1) {
            // Minimized to taskbar
            probe.visible = true;
            probe.minimized = true;
          } else {
            // Shown on desktop
            probe.visible = true;
            probe.minimized = false;
          }

          final event = rng.nextInt(8);
          switch (event) {
            case 0:
              await coordinator.handleWindowFocus();
            case 1:
              await coordinator.handleWindowRestore();
            case 2:
              await coordinator.handleWindowBlur();
            case 3:
              await coordinator.handleAppLifecycleState(
                AppLifecycleState.resumed,
              );
            case 4:
              await coordinator.handleAppLifecycleState(
                AppLifecycleState.hidden,
              );
            case 5:
              await coordinator.handleAppLifecycleState(
                AppLifecycleState.paused,
              );
            case 6:
              await coordinator.handleAppLifecycleState(
                AppLifecycleState.inactive,
              );
            case 7:
              await coordinator.handleWindowClose();
          }

          final actual = container.read(appLifecycleProvider);
          if (!probe.visible) {
            expect(
              actual,
              AppVisibilityState.hidden,
              reason: 'Step $i (event=$event): hidden OS window must be hidden',
            );
          } else if (probe.minimized) {
            expect(
              actual,
              AppVisibilityState.minimized,
              reason:
                  'Step $i (event=$event): minimized OS window must be minimized',
            );
          }
        }
      },
    );
  });

  group('Global TickerMode guard (Widget test)', () {
    testWidgets(
      'TickerMode tied to appLifecycleProvider halts all animations when hidden/minimized and resumes when visible',
      (tester) async {
        var tickCount = 0;
        final container = ProviderContainer(
          overrides: [startupArgsProvider.overrideWithValue(['--tray'])],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: Consumer(
              builder: (context, ref, _) {
                final isVisible = ref.watch(
                  appLifecycleProvider.select(
                    (s) => s == AppVisibilityState.visible,
                  ),
                );
                return MaterialApp(
                  builder: (context, child) => TickerMode(
                    enabled: isVisible,
                    child: child ?? const SizedBox.shrink(),
                  ),
                  home: _SpinningTickerWidget(onTick: () => tickCount++),
                );
              },
            ),
          ),
        );

        // Started with --tray -> hidden -> 0 animation ticks across 500ms.
        await tester.pump(const Duration(milliseconds: 500));
        expect(tickCount, 0);

        // User opens window from tray -> visible -> animations tick normally.
        container.read(appLifecycleProvider.notifier).setVisible();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final ticksWhileVisible = tickCount;
        expect(ticksWhileVisible, greaterThan(0));

        // User minimizes window -> ticks stop completely.
        container.read(appLifecycleProvider.notifier).setMinimized();
        await tester.pump();
        final ticksAtMinimize = tickCount;
        await tester.pump(const Duration(milliseconds: 500));
        expect(tickCount, ticksAtMinimize);
      },
    );
  });
}
