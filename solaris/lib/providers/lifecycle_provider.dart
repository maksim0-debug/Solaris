import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum AppVisibilityState { visible, minimized, hidden }

/// Abstraction over native window state queries and actions so lifecycle
/// synchronization can be verified deterministically in unit tests.
abstract class WindowVisibilityProbe {
  Future<bool> isVisible();
  Future<bool> isMinimized();
  Future<bool> isPreventClose();
  Future<void> hide();
  void trimMemory();
}

class AppLifecycleNotifier extends Notifier<AppVisibilityState> {
  @override
  AppVisibilityState build() {
    final args = ref.watch(startupArgsProvider);
    if (args.contains('--tray')) {
      return AppVisibilityState.hidden;
    }
    if (args.contains('--minimized')) {
      return AppVisibilityState.minimized;
    }
    return AppVisibilityState.visible;
  }

  void setVisible() => state = AppVisibilityState.visible;
  void setMinimized() => state = AppVisibilityState.minimized;
  void setHidden() => state = AppVisibilityState.hidden;

  bool get isVisible => state == AppVisibilityState.visible;
}

final appLifecycleProvider =
    NotifierProvider<AppLifecycleNotifier, AppVisibilityState>(
      AppLifecycleNotifier.new,
    );

final startupArgsProvider = Provider<List<String>>((_) => []);

/// Coordinates OS window events and Flutter engine lifecycle notifications
/// with [appLifecycleProvider] while preventing stale async probes from
/// resurrecting the UI subtree when the window is hidden in the tray or
/// minimized to the taskbar.
class WindowLifecycleCoordinator {
  WindowLifecycleCoordinator({
    required this.container,
    required this.probe,
  });

  final ProviderContainer container;
  final WindowVisibilityProbe probe;
  int _syncGeneration = 0;

  /// Handles close interception (`X` button -> hide to tray).
  Future<void> handleWindowClose() async {
    final isPreventClose = await probe.isPreventClose();
    if (!isPreventClose) return;
    _syncGeneration++;
    container.read(appLifecycleProvider.notifier).setHidden();
    await probe.hide();
    probe.trimMemory();
  }

  /// Handles explicit window minimize events.
  void handleWindowMinimize() {
    _syncGeneration++;
    container.read(appLifecycleProvider.notifier).setMinimized();
    probe.trimMemory();
  }

  /// Handles window restore events after verifying the OS window is genuinely
  /// visible and not minimized.
  Future<void> handleWindowRestore() =>
      _syncFromWindowState(allowSetVisible: true, trimIfNotVisible: true);

  /// Handles window focus events after verifying the OS window is genuinely
  /// visible and not minimized.
  Future<void> handleWindowFocus() =>
      _syncFromWindowState(allowSetVisible: true, trimIfNotVisible: true);

  /// Handles focus loss (`Alt+Tab`, `Win+D`, taskbar minimize, or tray hide).
  /// Keeps `visible` intact when the window simply lost focus while remaining
  /// visible on screen (e.g. on a secondary display).
  Future<void> handleWindowBlur() =>
      _syncFromWindowState(allowSetVisible: false, trimIfNotVisible: true);

  /// Handles Flutter engine [AppLifecycleState] transitions.
  Future<void> handleAppLifecycleState(AppLifecycleState state) async {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      probe.trimMemory();
      await _syncFromWindowState(
        allowSetVisible: false,
        trimIfNotVisible: false,
      );
    } else if (state == AppLifecycleState.resumed) {
      await _syncFromWindowState(
        allowSetVisible: true,
        trimIfNotVisible: true,
      );
    }
  }

  Future<void> _syncFromWindowState({
    required bool allowSetVisible,
    required bool trimIfNotVisible,
  }) async {
    final gen = ++_syncGeneration;
    try {
      final isVisible = await probe.isVisible();
      if (gen != _syncGeneration) return;
      if (!isVisible) {
        if (trimIfNotVisible) {
          probe.trimMemory();
        }
        container.read(appLifecycleProvider.notifier).setHidden();
        return;
      }

      final isMinimized = await probe.isMinimized();
      if (gen != _syncGeneration) return;
      if (isMinimized) {
        if (trimIfNotVisible) {
          probe.trimMemory();
        }
        container.read(appLifecycleProvider.notifier).setMinimized();
        return;
      }

      if (allowSetVisible) {
        container.read(appLifecycleProvider.notifier).setVisible();
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('🪟 [Window Debug] Lifecycle state sync failed: $e');
      }
    }
  }
}
