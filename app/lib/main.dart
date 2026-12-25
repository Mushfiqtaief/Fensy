import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window/window.dart';
import 'package:fensy/application.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/auth/quic_presence_service.dart';
import 'package:fensy/core/engine/fensy_engine_bridge.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/plugins/plugin_manager.dart';

void main() {
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    await AppLogger.instance.initPersistentStorage();

    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      AppLogger.instance.writeCrashSync(
        'FlutterError',
        details.exception,
        details.stack,
      );
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      AppLogger.instance.writeCrashSync('PlatformDispatcher', error, stack);
      return true;
    };

    var lastSlowFrameLogMs = 0;
    SchedulerBinding.instance.addTimingsCallback((timings) {
      for (final t in timings) {
        final totalMs = t.totalSpan.inMilliseconds;
        if (totalMs >= 250) {
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastSlowFrameLogMs >= 2000) {
            lastSlowFrameLogMs = nowMs;
            AppLogger.warn(
              'Perf',
              'Slow frame (${totalMs}ms: build=${t.buildDuration.inMilliseconds}ms, raster=${t.rasterDuration.inMilliseconds}ms)',
            );
          }
          break;
        }
      }
    });

    // 1. Initialize desktop frameless window or mobile edge-to-edge
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      try {
        await desktopWindow.ensureInitialized();
        await desktopWindow.setTitleBarStyle(TitleBarStyle.hidden);
        await desktopWindow.setMinimumSize(const Size(160, 90));
        await desktopWindow.setPreventClose(true);
        desktopWindow.addListener(_DesktopWindowCloseHandler());
        unawaited(desktopWindow.show());
      } catch (_) {}
    } else if (Platform.isAndroid) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setSystemUIOverlayStyle(
        const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarDividerColor: Colors.transparent,
          systemNavigationBarContrastEnforced: false,
          systemStatusBarContrastEnforced: false,
        ),
      );
    }

    // 2. Initialize native player engine (media_kit)
    MediaKit.ensureInitialized();

    // 2. Set global HTTP proxy overrides targeting authenticated local mihomo core
    setupGlobalProxy(host: '127.0.0.1');

    // 3. Register lifecycle observer to ensure FenzyCoreService child process terminates with app
    WidgetsBinding.instance.addObserver(_AppLifecycleObserver());

    // 4. Clean up any stale daemon or QUIC presence helper from a previously killed session
    await Future.wait([
      MihomoController.killStaleProcesses(),
      QuicPresenceService.killStaleProcesses(),
    ]);

    // 5. Start the proxy core and BLOCK app start until it is running.
    //    `killStaleProcesses()` already ran above, so avoid duplicating it.
    final coreSw = Stopwatch()..start();
    final coreReady = await MihomoController.instance.start(killStale: false);
    coreSw.stop();
    AppLogger.info(
      'Startup',
      'Concord core start ready=$coreReady in ${coreSw.elapsedMilliseconds}ms',
    );
    if (!coreReady) {
      runApp(const _StartupGateRoot());
      return;
    }

    // 6. Mount native Rust engine & initialize plugin manager
    final pluginSw = Stopwatch()..start();
    FensyEngineBridge.instance.invokeSync(const {'op': 'ping'});
    await PluginManager.instance.initialize();
    pluginSw.stop();
    AppLogger.info(
      'Startup',
      'Loaded ${PluginManager.instance.sources.length} cached plugin(s) in ${pluginSw.elapsedMilliseconds}ms',
    );

    runApp(
      const ProviderScope(
        child: FensyApp(),
      ),
    );
  }, (error, stack) {
    AppLogger.instance.writeCrashSync('Zone', error, stack);
  });
}

/// Switches cleanly from the core retry gate to [FensyApp] without nesting two
/// separate [MaterialApp] roots.
class _StartupGateRoot extends StatefulWidget {
  const _StartupGateRoot();

  @override
  State<_StartupGateRoot> createState() => _StartupGateRootState();
}

class _StartupGateRootState extends State<_StartupGateRoot> {
  bool _ready = false;

  void _onCoreReady() {
    if (!mounted || _ready) return;
    setState(() => _ready = true);
  }

  @override
  Widget build(BuildContext context) {
    if (_ready) {
      return const ProviderScope(
        child: FensyApp(),
      );
    }
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: _CoreGateScreen(onReady: _onCoreReady),
    );
  }
}

class _CoreGateScreen extends StatefulWidget {
  const _CoreGateScreen({required this.onReady});

  final VoidCallback onReady;

  @override
  State<_CoreGateScreen> createState() => _CoreGateScreenState();
}

class _CoreGateScreenState extends State<_CoreGateScreen> {
  static const _maxAttempts = 3;
  int _attempt = 1;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _retry());
  }

  Future<void> _retry() async {
    if (!mounted) return;
    final ok = await MihomoController.instance.start();
    if (!mounted) return;
    if (ok) {
      FensyEngineBridge.instance.invokeSync(const {'op': 'ping'});
      await PluginManager.instance.initialize();
      if (!mounted) return;
      widget.onReady();
      return;
    }
    setState(() {
      _error = MihomoController.instance.lastError;
      _attempt++;
    });
    if (_attempt > _maxAttempts) return; // stays on the gate; Retry button available
    Future.delayed(const Duration(seconds: 3), () {
      if (mounted) _retry();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final exhausted = _attempt > _maxAttempts;
    final currentAttempt = _attempt.clamp(1, _maxAttempts);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!exhausted)
                const CircularProgressIndicator(strokeWidth: 2.4),
              const SizedBox(height: 20),
              Text(
                exhausted ? 'Core unavailable' : 'Starting core…',
                style: theme.textTheme.titleMedium,
              ),
              if (!exhausted) ...[
                const SizedBox(height: 8),
                Text(
                  'Attempt $currentAttempt/$_maxAttempts',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.error),
                ),
              ],
              if (exhausted) ...[
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: () {
                    setState(() {
                      _attempt = 1;
                      _error = null;
                    });
                    _retry();
                  },
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('Retry'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _AppLifecycleObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(MihomoController.instance.ensureHealthy().catchError((_) => false));
      QuicPresenceService.instance.ensureConnectedOnResume();
    } else if (state == AppLifecycleState.detached) {
      unawaited(QuicPresenceService.instance.stop().catchError((_) {}));
      unawaited(MihomoController.instance.stop().catchError((_) {}));
    }
  }
}

class _DesktopWindowCloseHandler with WindowListener {
  @override
  void onWindowClose() async {
    try {
      await Future.wait([
        QuicPresenceService.instance.stop(),
        MihomoController.instance.stop(),
        AppLogger.instance.flush(),
      ]).timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await desktopWindow.setPreventClose(false);
      await desktopWindow.close();
    } catch (_) {
      exit(0);
    }
  }
}
