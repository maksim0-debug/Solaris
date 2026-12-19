import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solaris/models/api_permissions_config.dart';
import 'package:solaris/models/local_ipc_server_state.dart';
import 'package:solaris/models/rfc7807_error.dart';
import 'package:solaris/models/settings_state.dart';
import 'package:solaris/models/sleep_session.dart';
import 'package:solaris/models/webhook_config.dart';
import 'package:solaris/providers.dart';
import 'package:solaris/providers/sleep_provider.dart';
import 'package:solaris/services/api_app_overrides_handler.dart';
import 'package:solaris/services/api_control_handler.dart';
import 'package:solaris/services/api_monitors_handler.dart';
import 'package:solaris/services/api_permissions_checker.dart';
import 'package:solaris/services/api_router.dart';
import 'package:solaris/services/api_status_handler.dart';

class LocalIpcService extends Notifier<LocalIpcServerState> {
  HttpServer? _server;
  int? _activeConfiguredPort;
  InternetAddress? _activeBindAddress;
  Future<void> _lifecycleQueue = Future<void>.value();
  bool _isDisposed = false;
  late final ApiRouter _router;
  late final ApiStatusHandler _statusHandler;
  late final ApiControlHandler _controlHandler;
  late final ApiMonitorsHandler _monitorsHandler;
  late final ApiAppOverridesHandler _appOverridesHandler;

  ApiRouter get router => _router;

  Future<T> _runSerialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _lifecycleQueue = _lifecycleQueue.then((_) async {
      try {
        final result = await action();
        if (!completer.isCompleted) {
          completer.complete(result);
        }
      } catch (e, st) {
        if (!completer.isCompleted) {
          completer.completeError(e, st);
        }
      }
    });
    return completer.future;
  }

  @override
  LocalIpcServerState build() {
    _router = ApiRouter();
    _statusHandler = ApiStatusHandler(ref.container);
    _controlHandler = ApiControlHandler(ref.container);
    _monitorsHandler = ApiMonitorsHandler(ref.container);
    _appOverridesHandler = ApiAppOverridesHandler(ref.container);

    _setupRouter();

    ref.listen<AsyncValue<Map<String, SettingsState>>>(settingsProvider, (
      previous,
      next,
    ) {
      next.whenData((settingsMap) {
        Future.microtask(() async {
          if (!ref.mounted) return;
          final settings = settingsMap['all'];
          final prevSettings = previous?.value?['all'];
          if (settings != null) {
            final isApiEnabled = settings.isApiServerEnabled;
            final isSleepEnabled = settings.isSleepIpcServerEnabled;
            final lanEnabled = settings.isApiLanAccessEnabled;

            _router.apiKeys = settings.apiKeys;
            _router.requireLocalToken = settings.requireLocalToken;
            _router.isLanEnabled = lanEnabled;
            _router.isApiServerEnabled = isApiEnabled;
            _router.isSleepIpcServerEnabled = isSleepEnabled;

            final prevApiEnabled = prevSettings?.isApiServerEnabled ?? false;
            if (!isApiEnabled && prevApiEnabled) {
              try {
                ref
                    .read(webSocketServiceProvider)
                    .closeAll(
                      code: 1001,
                      reason: 'Solaris Control API Disabled',
                    );
              } catch (_) {}
              try {
                ref.read(webhookServiceProvider.notifier).pauseQueue();
              } catch (_) {}
            } else if (isApiEnabled && !prevApiEnabled) {
              try {
                ref.read(webhookServiceProvider.notifier).resumeQueue();
              } catch (_) {}
            }

            if (!ref.mounted || _isDisposed) return;
            await _runSerialized(() async {
              if (!ref.mounted || _isDisposed) return;
              final latestSettings =
                  ref.read(settingsProvider).asData?.value['all'] ??
                  ref.read(settingsProvider).value?['all'] ??
                  settings;
              final latestShouldRun =
                  latestSettings.isApiServerEnabled ||
                  latestSettings.isSleepIpcServerEnabled;
              final latestPort = latestSettings.apiServerPort;
              final latestLan = latestSettings.isApiLanAccessEnabled;
              final desiredAddress = latestLan
                  ? InternetAddress.anyIPv4
                  : InternetAddress.loopbackIPv4;

              if (latestShouldRun) {
                if (!state.isRunning) {
                  await _startInternal();
                } else if (_activeConfiguredPort != latestPort ||
                    _activeBindAddress != desiredAddress) {
                  await _stopInternal();
                  if (!ref.mounted || _isDisposed) return;
                  await _startInternal();
                }
              } else {
                if (state.isRunning) {
                  await _stopInternal();
                }
              }
            });
          }
        });
      });
    }, fireImmediately: true);

    ref.onDispose(() {
      _isDisposed = true;
      _server?.close(force: true);
      _server = null;
      _activeConfiguredPort = null;
      _activeBindAddress = null;
    });

    return const LocalIpcServerState(isRunning: false);
  }

  void _setupRouter() {
    _router.onKeyUsed = (keyId) =>
        ref.read(settingsProvider.notifier).touchApiKeyLastUsed(keyId);

    // 1. Register Middlewares
    _router.use((HttpRequest req) => securityHeadersMiddleware(req));
    _router.use((HttpRequest req) => payloadSizeGuardMiddleware(req));
    _router.use((HttpRequest req) => contentTypeGuardMiddleware(req));
    _router.use((HttpRequest req) => hostHeaderValidationMiddleware(req));
    _router.use((HttpRequest req) => corsMiddleware(req, _router));
    _router.use((HttpRequest req) => subsystemGuardMiddleware(req, _router));
    _router.use((HttpRequest req) => authMiddleware(req, _router));
    _router.use((HttpRequest req) => rateLimiterMiddleware(req));

    // 2. Register Phase 1 Status & Read-Only Routes
    _router.get(
      '/api/v1/health',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleHealth(req, params),
    );
    _router.get(
      '/api/v1/status',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleStatus(req, params),
    );
    _router.get(
      '/api/v1/solar',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleSolar(req, params),
    );
    _router.get(
      '/api/v1/presets',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handlePresets(req, params),
    );
    _router.get(
      '/api/v1/monitors',
      (HttpRequest req, Map<String, String> params) =>
          _monitorsHandler.handleGetMonitors(req, params),
    );
    _router.get(
      '/api/v1/monitors/:slug',
      (HttpRequest req, Map<String, String> params) =>
          _monitorsHandler.handleGetMonitorBySlug(req, params),
    );
    _router.get(
      '/api/v1/sleep/sessions',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleSleepSessions(req, params),
    );
    _router.get(
      '/api/sleep/sessions',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleSleepSessions(req, params),
    );
    _router.get(
      '/api/v1/docs',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleDocs(req, params),
    );
    _router.get(
      '/api/v1/openapi.json',
      (HttpRequest req, Map<String, String> params) =>
          _statusHandler.handleOpenApiJson(req, params),
    );

    // 3. Register Phase 2 Control & Per-Monitor Endpoints
    _router.post(
      '/api/v1/control',
      (HttpRequest req, Map<String, String> params) =>
          _controlHandler.handleControl(req, params),
    );
    _router.post(
      '/api/v1/monitors/:slug/brightness',
      (HttpRequest req, Map<String, String> params) =>
          _monitorsHandler.handleSetMonitorBrightness(req, params),
    );
    _router.post(
      '/api/v1/monitors/:slug/temperature',
      (HttpRequest req, Map<String, String> params) =>
          _monitorsHandler.handleSetMonitorTemperature(req, params),
    );
    _router.post(
      '/api/v1/monitors/:slug/game-mode',
      (HttpRequest req, Map<String, String> params) =>
          _monitorsHandler.handleSetMonitorGameMode(req, params),
    );

    // Per-App Overrides Endpoints
    _router.get(
      '/api/v1/app-overrides',
      (HttpRequest req, Map<String, String> params) =>
          _appOverridesHandler.handleGetAppOverrides(req, params),
    );
    _router.get(
      '/api/v1/app-overrides/active',
      (HttpRequest req, Map<String, String> params) =>
          _appOverridesHandler.handleGetActiveOverride(req, params),
    );
    _router.post(
      '/api/v1/app-overrides',
      (HttpRequest req, Map<String, String> params) =>
          _appOverridesHandler.handleCreateOrUpdateAppOverride(req, params),
    );
    _router.post(
      '/api/v1/app-overrides/reset-builtin',
      (HttpRequest req, Map<String, String> params) =>
          _appOverridesHandler.handleResetBuiltInAppOverrides(req, params),
    );
    _router.delete(
      '/api/v1/app-overrides/:exe',
      (HttpRequest req, Map<String, String> params) =>
          _appOverridesHandler.handleDeleteAppOverride(req, params),
    );

    // 4. Register Phase 4 Webhook Management Endpoints
    _router.get(
      '/api/v1/webhooks',
      (HttpRequest req, Map<String, String> params) =>
          _handleGetWebhooks(req, params),
    );
    _router.post(
      '/api/v1/webhooks',
      (HttpRequest req, Map<String, String> params) =>
          _handleCreateWebhook(req, params),
    );
    _router.delete(
      '/api/v1/webhooks/:id',
      (HttpRequest req, Map<String, String> params) =>
          _handleDeleteWebhook(req, params),
    );
    _router.post(
      '/api/v1/webhooks/:id/test',
      (HttpRequest req, Map<String, String> params) =>
          _handleTestWebhook(req, params),
    );
    _router.get(
      '/api/v1/webhooks/events',
      (HttpRequest req, Map<String, String> params) =>
          _handleGetWebhookEvents(req, params),
    );
    _router.get(
      '/api/v1/webhooks/dlq',
      (HttpRequest req, Map<String, String> params) =>
          _handleGetDLQ(req, params),
    );
    _router.post(
      '/api/v1/webhooks/dlq/retry',
      (HttpRequest req, Map<String, String> params) =>
          _handleRetryDLQ(req, params),
    );

    // 5. Register Sleep Endpoints (Prefixed & Legacy Aliases)
    _router.post(
      '/api/sleep/sessions',
      (HttpRequest req, Map<String, String> params) =>
          _handleSleepSessions(req),
    );
    _router.post(
      '/api/v1/sleep/sessions',
      (HttpRequest req, Map<String, String> params) =>
          _handleSleepSessions(req),
    );
    _router.post(
      '/api/sleep/status',
      (HttpRequest req, Map<String, String> params) => _handleSleepStatus(req),
    );
    _router.post(
      '/api/v1/sleep/status',
      (HttpRequest req, Map<String, String> params) => _handleSleepStatus(req),
    );
    _router.get(
      '/api/sleep/status',
      (HttpRequest req, Map<String, String> params) => _handleGetStatus(req),
    );
    _router.get(
      '/api/v1/sleep/status',
      (HttpRequest req, Map<String, String> params) => _handleGetStatus(req),
    );
  }

  /// Starts the HTTP server on configured port with transient retry before auto-fallback.
  Future<void> start() => _runSerialized(_startInternal);

  Future<void> _startInternal() async {
    if (_isDisposed || !ref.mounted || state.isRunning) return;

    HttpServer? boundServer;

    try {
      final settingsMap =
          ref.read(settingsProvider).asData?.value ??
          ref.read(settingsProvider).value ??
          await ref.read(settingsProvider.future);

      if (_isDisposed || !ref.mounted) {
        return;
      }

      final globalSettings = settingsMap?['all'];
      final isControlEnabled = globalSettings?.isApiServerEnabled ?? false;
      final isSleepEnabled = globalSettings?.isSleepIpcServerEnabled ?? false;

      // Verify that at least one subsystem is enabled before binding port
      if (!isControlEnabled && !isSleepEnabled) {
        return;
      }

      state = state.copyWith(isRunning: false, error: null, failedPort: null);

      final configuredPort = globalSettings?.apiServerPort ?? 45321;
      final isLanEnabled = globalSettings?.isApiLanAccessEnabled ?? false;

      final bindAddress = isLanEnabled
          ? InternetAddress.anyIPv4
          : InternetAddress.loopbackIPv4;

      int targetPort = configuredPort;

      // Retry configuredPort briefly before falling back, so transient Windows
      // TCP socket teardown after sleep/restart does not cause unnecessary port drift.
      for (int attempt = 0; attempt < 3; attempt++) {
        try {
          boundServer = await HttpServer.bind(bindAddress, configuredPort);
          targetPort = configuredPort;
          break;
        } on SocketException {
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            if (_isDisposed || !ref.mounted) return;
          }
        }
      }

      if (boundServer == null) {
        for (int offset = 1; offset <= 9; offset++) {
          final currentPort = configuredPort + offset;
          try {
            boundServer = await HttpServer.bind(bindAddress, currentPort);
            targetPort = currentPort;
            break;
          } on SocketException catch (e) {
            if (offset == 9) {
              debugPrint(
                'LocalIpcService: Failed to bind to any port in range $configuredPort..${configuredPort + 9}: $e',
              );
              if (!_isDisposed && ref.mounted) {
                state = state.copyWith(
                  isRunning: false,
                  error: 'Failed to bind port: ${e.message}',
                  failedPort: configuredPort,
                );
              }
              return;
            }
          }
        }
      }

      // Handle race condition: check if server still should run after async bind
      if (_isDisposed || !ref.mounted) {
        try {
          await boundServer?.close(force: true);
        } catch (_) {}
        return;
      }

      final currentSettings =
          ref.read(settingsProvider).asData?.value['all'] ??
          ref.read(settingsProvider).value?['all'];
      final stillShouldRun =
          (currentSettings?.isApiServerEnabled ?? false) ||
          (currentSettings?.isSleepIpcServerEnabled ?? false);

      if (!stillShouldRun) {
        try {
          await boundServer?.close(force: true);
        } catch (_) {}
        return;
      }

      _server = boundServer;
      _server?.autoCompress = true;
      _activeConfiguredPort = configuredPort;
      _activeBindAddress = bindAddress;

      _listen();

      // If Control API is enabled, resume outbound webhook queue delivery
      final isCurrentControlEnabled =
          currentSettings?.isApiServerEnabled ?? false;
      if (isCurrentControlEnabled && ref.mounted) {
        try {
          ref.read(webhookServiceProvider.notifier).resumeQueue();
        } catch (_) {}
      }

      state = state.copyWith(
        isRunning: true,
        port: targetPort,
        error: null,
        failedPort: null,
      );
      debugPrint(
        'LocalIpcService: Server bound and listening at http://${bindAddress.address}:$targetPort',
      );
    } catch (e, st) {
      debugPrint('LocalIpcService: Start error: $e\n$st');
      try {
        await boundServer?.close(force: true);
      } catch (_) {}
      if (!_isDisposed && ref.mounted) {
        state = state.copyWith(
          isRunning: false,
          error: 'Failed to start server: $e',
        );
      }
    }
  }

  void _listen() {
    // Ensure WindowsPowerListener is instantiated
    ref.read(windowsPowerListenerProvider);

    _server?.listen((HttpRequest request) async {
      try {
        // WebSocket Upgrade Check for /api/v1/ws
        if (WebSocketTransformer.isUpgradeRequest(request) &&
            normalizeApiPath(request.uri.path) == '/api/v1/ws') {
          final settingsMap = ref.read(settingsProvider).value;
          final globalSettings = settingsMap?['all'];
          final isApiEnabled =
              globalSettings?.isApiServerEnabled ?? _router.isApiServerEnabled;
          if (!isApiEnabled) {
            final error = Rfc7807Error(
              type: 'https://solaris.local/errors/service-disabled',
              title: 'Solaris Control API Disabled',
              status: HttpStatus.serviceUnavailable,
              detail: 'Solaris Control API is currently disabled in settings.',
              instance: request.uri.path,
            );
            ApiRouter.sendRfc7807(request, error);
            return;
          }

          final isLanEnabled =
              globalSettings?.isApiLanAccessEnabled ?? _router.isLanEnabled;

          await ref
              .read(webSocketServiceProvider)
              .handleUpgrade(
                request,
                router: _router,
                isLanEnabled: isLanEnabled,
              );
          return;
        }

        final handled = await _router.handle(request);
        if (!handled) {
          _sendResponse(request, HttpStatus.notFound, {
            'error': 'Not Found',
            'available_endpoints': [
              'GET /api/v1/status',
              'GET /api/v1/health',
              'GET /api/v1/monitors',
              'GET /api/v1/presets',
              'GET /api/v1/solar',
              'POST /api/v1/control',
              'GET /api/v1/sleep/status',
              'POST /api/v1/sleep/status',
              'GET /api/v1/sleep/sessions',
              'POST /api/v1/sleep/sessions',
              'GET /api/sleep/status',
              'POST /api/sleep/status',
              'GET /api/sleep/sessions',
              'POST /api/sleep/sessions',
              'GET /api/v1/webhooks',
              'POST /api/v1/webhooks',
              'ws://host:port/api/v1/ws',
              'GET /api/v1/docs',
              'GET /api/v1/openapi.json',
            ],
          });
        }
      } catch (e, st) {
        debugPrint('Error handling IPC request: $e\n$st');
        _sendResponse(request, HttpStatus.internalServerError, {
          'error': 'Internal Server Error',
          'detail': e.toString(),
        });
      }
    });
  }

  Future<void> stop() => _runSerialized(_stopInternal);

  Future<void> _stopInternal() async {
    if (_server != null) {
      final s = _server!;
      _server = null;
      _activeConfiguredPort = null;
      _activeBindAddress = null;

      // 1. Close all active WebSocket clients gracefully with code 1001 (Going Away)
      try {
        ref
            .read(webSocketServiceProvider)
            .closeAll(code: 1001, reason: 'Solaris API Server Stopping');
      } catch (_) {}

      // 2. Pause Webhook delivery queue
      try {
        ref.read(webhookServiceProvider.notifier).pauseQueue();
      } catch (_) {}

      // 3. Close HTTP Server (short grace period, then force so port frees immediately)
      try {
        await s
            .close(force: false)
            .timeout(
              const Duration(milliseconds: 500),
              onTimeout: () => s.close(force: true),
            );
      } catch (_) {}

      debugPrint('LocalIpcService: Gracefully stopped API server.');
    }
    if (!_isDisposed && ref.mounted) {
      state = const LocalIpcServerState(isRunning: false);
    }
  }

  Future<void> restartServer() => _runSerialized(() async {
    await _stopInternal();
    if (!_isDisposed && ref.mounted) {
      await _startInternal();
    }
  });

  ApiPermissionsConfig _getPermissions([HttpRequest? request]) {
    if (request != null && request.attachedPermissions != null) {
      return request.attachedPermissions!;
    }
    final settingsMap =
        ref.read(settingsProvider).value ??
        ref.read(settingsProvider).asData?.value;
    final globalSettings = settingsMap?['all'];
    return globalSettings?.apiPermissions ?? const ApiPermissionsConfig();
  }

  Future<void> _handleSleepSessions(HttpRequest request) async {
    final permissions = _getPermissions(request);
    final check = ApiPermissionsChecker.checkAction(
      permissions,
      'push_sleep_status',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, check)) return;

    try {
      final String content = await utf8.decoder.bind(request).join();
      final dynamic body = jsonDecode(content);

      if (body is List) {
        final sessions = body
            .map((e) => SleepSession.fromJson(e as Map<String, dynamic>))
            .toList();
        await ref.read(sleepProvider.notifier).updateSessionsFromIpc(sessions);
        _sendResponse(request, HttpStatus.ok, {'status': 'success'});
      } else {
        _sendResponse(request, HttpStatus.badRequest, {
          'error': 'Invalid format. Expected array of sessions.',
        });
      }
    } catch (e) {
      _sendResponse(request, HttpStatus.badRequest, {
        'error': 'Failed to parse JSON: $e',
      });
    }
  }

  Future<void> _handleSleepStatus(HttpRequest request) async {
    final permissions = _getPermissions(request);
    final check = ApiPermissionsChecker.checkAction(
      permissions,
      'push_sleep_status',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, check)) return;

    try {
      final String content = await utf8.decoder.bind(request).join();
      final dynamic body = jsonDecode(content);

      if (body is Map<String, dynamic> && body.containsKey('is_sleeping')) {
        final bool isSleeping = body['is_sleeping'] as bool;
        ref.read(sleepProvider.notifier).updatePushedSleepStatus(isSleeping);
        _sendResponse(request, HttpStatus.ok, {'status': 'success'});
      } else {
        _sendResponse(request, HttpStatus.badRequest, {
          'error': 'Invalid format. Expected object with is_sleeping.',
        });
      }
    } catch (e) {
      _sendResponse(request, HttpStatus.badRequest, {
        'error': 'Failed to parse JSON: $e',
      });
    }
  }

  Future<void> _handleGetStatus(HttpRequest request) async {
    final permissions = _getPermissions(request);
    final readCheck = ApiPermissionsChecker.checkReadFlag(
      permissions.allowReadSleep,
      'sleep',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, readCheck)) {
      return;
    }

    final sleepState = ref.read(sleepProvider);

    _sendResponse(request, HttpStatus.ok, {
      'status': 'success',
      'is_sleeping': sleepState.isCurrentlySleeping,
      'sessions_count': sleepState.sessions.length,
      'last_fetch': sleepState.lastFetchTime?.toIso8601String(),
    });
  }

  Future<void> _handleGetWebhooks(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final catCheck = ApiPermissionsChecker.checkCategory(
      permissions,
      ApiActionCategory.system,
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, catCheck)) {
      return;
    }

    final settingsMap = ref.read(settingsProvider).value;
    final webhooks = settingsMap?['all']?.webhooks ?? [];
    _sendResponse(request, HttpStatus.ok, {
      'total': webhooks.length,
      'webhooks': webhooks.map((w) => w.toJson()).toList(),
    });
  }

  Future<void> _handleCreateWebhook(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final check = ApiPermissionsChecker.checkAction(
      permissions,
      'manage_webhooks',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, check)) return;

    try {
      final content = await utf8.decoder.bind(request).join();
      final Map<String, dynamic> json =
          jsonDecode(content) as Map<String, dynamic>;

      final url = json['url'] as String?;
      if (url == null ||
          url.isEmpty ||
          Uri.tryParse(url)?.hasAbsolutePath != true) {
        _sendResponse(request, HttpStatus.badRequest, {
          'error': 'validation_error',
          'message': 'Valid absolute URL is required',
        });
        return;
      }

      final String id =
          json['id'] as String? ??
          'wh_${DateTime.now().millisecondsSinceEpoch}';
      final eventsList =
          (json['events'] as List<dynamic>?)
              ?.map((e) => WebhookEventType.fromString(e.toString()))
              .whereType<WebhookEventType>()
              .toSet() ??
          <WebhookEventType>{};

      Map<String, String>? customHeaders;
      final rawHeaders = json['custom_headers'] ?? json['headers'];
      if (rawHeaders != null && rawHeaders is Map) {
        customHeaders = rawHeaders.map(
          (k, v) => MapEntry(k.toString(), v.toString()),
        );
      }

      final webhook = WebhookConfig(
        id: id,
        url: url,
        name: json['name'] as String?,
        events: eventsList.isEmpty
            ? WebhookEventType.values.toSet()
            : eventsList,
        isEnabled: json['isEnabled'] as bool? ?? true,
        secretKey: json['secretKey'] as String?,
        customHeaders: customHeaders,
      );

      ref.read(settingsProvider.notifier).addWebhook(webhook);
      _sendResponse(request, HttpStatus.created, {
        'status': 'created',
        'webhook': webhook.toJson(),
      });
    } catch (e) {
      _sendResponse(request, HttpStatus.badRequest, {
        'error': 'invalid_json',
        'message': e.toString(),
      });
    }
  }

  Future<void> _handleDeleteWebhook(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final check = ApiPermissionsChecker.checkAction(
      permissions,
      'manage_webhooks',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, check)) return;

    final id = params['id'];
    if (id == null || id.isEmpty) {
      _sendResponse(request, HttpStatus.badRequest, {
        'error': 'Missing webhook id',
      });
      return;
    }
    ref.read(settingsProvider.notifier).deleteWebhook(id);
    _sendResponse(request, HttpStatus.ok, {'status': 'ok', 'deleted_id': id});
  }

  Future<void> _handleTestWebhook(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final check = ApiPermissionsChecker.checkAction(
      permissions,
      'manage_webhooks',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, check)) return;

    final id = params['id'];
    if (id == null || id.isEmpty) {
      _sendResponse(request, HttpStatus.badRequest, {
        'error': 'Missing webhook id',
      });
      return;
    }
    final success = await ref
        .read(webhookServiceProvider.notifier)
        .sendTestPing(id);
    _sendResponse(request, success ? HttpStatus.ok : HttpStatus.badGateway, {
      'status': success ? 'ok' : 'failed',
      'ping_delivered': success,
    });
  }

  Future<void> _handleGetWebhookEvents(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final catCheck = ApiPermissionsChecker.checkCategory(
      permissions,
      ApiActionCategory.system,
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, catCheck)) {
      return;
    }

    final events = WebhookEventType.values
        .map((e) => {'type': e.name, 'wire_name': e.wireName})
        .toList();
    _sendResponse(request, HttpStatus.ok, {'events': events});
  }

  Future<void> _handleGetDLQ(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final catCheck = ApiPermissionsChecker.checkCategory(
      permissions,
      ApiActionCategory.system,
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, catCheck)) {
      return;
    }

    final dlq = await ref.read(webhookServiceProvider.notifier).getDLQEntries();
    _sendResponse(request, HttpStatus.ok, {
      'total': dlq.length,
      'dlq': dlq.map((e) => e.toJson()).toList(),
    });
  }

  Future<void> _handleRetryDLQ(
    HttpRequest request,
    Map<String, String> params,
  ) async {
    final permissions = _getPermissions(request);
    final check = ApiPermissionsChecker.checkAction(
      permissions,
      'manage_webhooks',
    );
    if (await ApiPermissionsChecker.sendRfc7807IfDenied(request, check)) return;

    final retriedCount = await ref
        .read(webhookServiceProvider.notifier)
        .retryDLQTransactions();
    _sendResponse(request, HttpStatus.ok, {
      'status': 'ok',
      'retried_count': retriedCount,
      'message': 'DLQ retry initiated',
    });
  }

  void _sendResponse(
    HttpRequest request,
    int statusCode,
    Map<String, dynamic> data,
  ) {
    try {
      request.response
        ..statusCode = statusCode
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(data));
      request.response.close();
    } catch (_) {
      // Safely ignore if headers were already sent or client disconnected
    }
  }
}
