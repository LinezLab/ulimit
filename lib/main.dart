import 'package:flutter/material.dart';
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/crash/crash_collector.dart';
import 'core/native/enforcement_channel.dart';
import 'core/router/app_router.dart';
import 'core/router/back_button_dispatcher.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/tokens.dart';
import 'data/apps_repository.dart';
import 'data/focus_indicator.dart';
import 'data/permissions_providers.dart';
import 'data/providers.dart';
import 'data/restriction_providers.dart';
import 'data/usage_tracker.dart';
import 'data/usage_stats_sync.dart';
import 'data/website_providers.dart';
import 'features/onboarding/permissions_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  // Crash collection starts before anything else — an error thrown
  // during startup itself is exactly the kind of crash that is hardest
  // to reproduce without a trace.
  unawaited(CrashCollector.initialize());

  // Warm-start navigation: the Focus sheet's "Open Ulimit" pushes a
  // route through here into the live GoRouter.
  NavBridge.install();

  // Release builds render build exceptions as BLANK widgets — which
  // looks like "the screen is empty". Surface the actual error text
  // (monochrome card) so any breakage is visible and reportable, and
  // keep it flowing into the crash collector.
  ErrorWidget.builder = (details) {
    final summary = details.exceptionAsString();
    return Container(
      color: Colors.black,
      padding: const EdgeInsets.all(16),
      alignment: Alignment.center,
      child: SingleChildScrollView(
        child: SelectableText(
          'UI error — please report:\n$summary',
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
    );
  };

  runApp(const ProviderScope(child: UlimitApp()));
}

/// Entry point for the headless Flutter engine the Focus-indicator
/// foreground service creates when the app process is dead and the user
/// taps Pause/Resume/End in the system UI. Registers the platform
/// channels against a private ProviderContainer — no UI, no router.
@pragma('vm:entry-point')
Future<void> backgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  final container = ProviderContainer();
  unawaited(CrashCollector.initialize());

  EnforcementChannel.setFocusActionHandler((action) async {
    await container.read(focusIndicatorSyncProvider).handleAction(action);
  });
  // Seed the enforcement snapshot from the database so restrictions and
  // the indicator reflect persisted state without the UI engine.
  await container.read(enforcementSyncProvider).push();
  await container.read(focusIndicatorSyncProvider).sync();
}

class UlimitApp extends ConsumerStatefulWidget {
  const UlimitApp({super.key});

  @override
  ConsumerState<UlimitApp> createState() => _UlimitAppState();
}

class _UlimitAppState extends ConsumerState<UlimitApp> with WidgetsBindingObserver {
  UsageTracker? _tracker;
  bool _nativeSynced = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // System-UI Pause/Resume/End actions (from the Focus indicator
    // notification) route through the same FocusController used by the
    // in-app buttons.
    EnforcementChannel.setFocusActionHandler((action) async {
      await ref.read(focusIndicatorSyncProvider).handleAction(action);
    });

    // Pre-warm every tab's expensive providers at BOOT, not on first
    // visit. PageView builds tabs lazily, so without this the first tap
    // on Settings/Bedtime/Limits pays the cost of the permission channel
    // round-trips, the app catalog fetch (hundreds of icons over the
    // channel) and the weekly/engine aggregates — a multi-second freeze
    // mid-gesture on low-end devices. Warming during the launch frame
    // makes the first visit to ANY tab instant.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Cold start from the Focus sheet: land on the screen it asked
      // for (warm starts arrive via the "navigate" push instead).
      unawaited(NavBridge.consumeColdStartRoute());
      ref.read(allPermissionsProvider);
      ref.read(appsCatalogProvider);
      ref.read(ulimitSettingsProvider);
      ref.read(hideNavBarProvider);
      ref.read(themeModeProvider);
      ref.read(todayScreenTimeProvider);
      ref.read(todayUsageByPackageDebouncedProvider);
      ref.read(weeklyScreenTimeProvider);
      ref.read(restrictionDecisionsProvider);
      ref.read(permissionsOnboardingCompletedProvider);
      ref.read(focusIndicatorEnabledProvider);
      // Limits-tab data sources: the app_usage JOIN and the group
      // queries are resolved at boot so the first Limits visit never
      // pays their cold-start cost.
      ref.read(appLimitsProvider);
      ref.read(restrictionGroupsProvider);
      // Manual/internet/website rule sets feed Restrictions, Internet
      // and Notifications detail screens — warmed so those pushes are
      // instant too.
      ref.read(manualRestrictionsProvider);
      ref.read(internetBlocksProvider);
      ref.read(customWebsiteRulesProvider);
      // UsageStats sync: authoritative per-app screen times for the
      // dashboard charts (optional — only runs when usage access is
      // granted). Fires on boot, on resume, and every 30s.
      UsageStatsSyncCoordinator.instance.start(ref);
      // Block-list source migrated (HaGeZi → StevenBlack): drop rows
      // whose category no longer exists in the new catalog.
      ref.read(blockListRepositoryProvider).purgeOrphanedCategories();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tracker?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Re-sync the native enforcement snapshot on every resume: the
    // accessibility service may have (re)started while the app was
    // away, and it must never run on a stale or missing snapshot.
    if (state == AppLifecycleState.resumed) {
      if (_nativeSynced) {
        ref.read(enforcementSyncProvider).push();
        ref.read(focusIndicatorSyncProvider).sync();
      }
    }
  }

  @override
  void didChangePlatformBrightness() {
    // System mode follows the OS: re-sync the static palette the
    // painters/icons read, then rebuild.
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _tracker ??= UsageTracker(
      ref.read(databaseProvider),
      // The accessibility service announces itself (sentinel event) the
      // instant it connects: push a fresh policy snapshot so native ALWAYS
      // has the latest restrictions — even if the service was enabled
      // outside the normal app flow (OS settings / recovery screen).
      onAccessibilityReady: () => ref.read(enforcementSyncProvider).push(),
    )..start();

    // Onboarding is complete once the user taps Continue, even if some
    // permissions were skipped. Permissions are never a hard gate; they
    // can be granted later from Settings → App permissions.
    final onboardingCompleted =
        ref.watch(permissionsOnboardingCompletedProvider).valueOrNull ?? false;
    final themeMode = _resolveThemeMode(ref.watch(themeModeProvider).valueOrNull ?? 'system');

    // Sync the static palette (CustomPainters, the accessibility-driven
    // overlay chrome and other non-Theme readers resolve colors from
    // AppColors, not Theme.of) BEFORE building, so even the first frame
    // of a newly selected appearance is consistent.
    AppColors.use(themeMode == ThemeMode.light ? Brightness.light : Brightness.dark);

    // The only gate is the first-run onboarding: it stops blocking the
    // app as soon as the user presses Continue, whether or not they
    // granted every permission. Permissions remain optional and are
    // managed from Settings → App permissions.
    if (!onboardingCompleted) {
      return MaterialApp(
        title: 'Ulimit',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: themeMode,
        home: PermissionsScreen(
          onContinue: () {
            ref.read(settingsControllerProvider).setPermissionsOnboardingCompleted(true);
          },
        ),
      );
    }

    // Once inside the app: keep the native enforcement snapshot in sync
    // with every policy change for the whole process lifetime.
    if (!_nativeSynced) {
      _nativeSynced = true;
      // Trigger lazily on first frame so DB streams are ready.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(enforcementSyncProvider).push();
        ref.read(focusIndicatorSyncProvider).sync();
      });
    }

    return MaterialApp.router(
      title: 'Ulimit',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: themeMode,
      // Delegate wiring (not routerConfig) so our guarded
      // backButtonDispatcher sits between the system back press and
      // go_router, preventing the cold-start navigator null crash.
      routerDelegate: appRouter.routerDelegate,
      routeInformationProvider: appRouter.routeInformationProvider,
      routeInformationParser: appRouter.routeInformationParser,
      backButtonDispatcher: UlimitBackButtonDispatcher(appRouter),
    );
  }

  /// 'system' | 'dark' | 'white' → Flutter ThemeMode.
  ThemeMode _resolveThemeMode(String setting) {
    switch (setting) {
      case 'dark':
        return ThemeMode.dark;
      case 'white':
        return ThemeMode.light;
      default:
        return ThemeMode.system;
    }
  }
}

/// Bridge for launching INTO a specific screen from Android system UI.
///
/// The Focus Session popup's "Open Ulimit" button (and any future
/// route-carrying intent) targets [MainActivity], which forwards the
/// go_router location here over a dedicated channel. The engine-alive
/// case calls [GoRouter.go] directly; a cold start is consumed once on
/// the first frame. Keeping this out of the widget tree means a system
/// tap can land anywhere without reconstructing the app.
class NavBridge {
  static const _channel = MethodChannel('com.ulimit.app/nav');

  static void install() {
    _channel.setMethodCallHandler((call) async {
      final route = call.method == 'navigate'
          ? call.arguments as String?
          : null;
      if (route != null) _go(route);
    });
  }

  /// Pull the cold-start route (if the Activity was created by a
  /// route-carrying intent) once the router tree is ready.
  static Future<void> consumeColdStartRoute() async {
    try {
      final route = await _channel.invokeMethod<String>('getInitialRoute');
      if (route != null) _go(route);
    } catch (_) {
      // No native reply yet / handler missing — silently fine.
    }
  }

  static void _go(String route) {
    if (route.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      appRouter.go(route);
    });
  }
}
