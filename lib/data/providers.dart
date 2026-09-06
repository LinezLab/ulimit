import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/native/permissions_channel.dart';
import 'db/app_database.dart';
import 'db/tables.dart';
import 'permissions_providers.dart';
import 'screen_time_filter.dart';
import 'usage_merge.dart';
import 'usage_tracker.dart';

/// Single DB instance for the app's lifetime. `keepAlive` so switching
/// tabs doesn't tear down and reopen the SQLite connection — that
/// reopen cost is exactly the kind of jank a "don't make it lag"
/// requirement is about.
final databaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

DateTime startOfDay(DateTime d) => DateTime(d.year, d.month, d.day);

/// Re-evaluation tick for time-derived state (restriction expiry,
/// countdowns). 15s cadence: frequent enough that "Blocked until 8:00 PM"
/// flips to allowed within a quarter minute of expiry, cheap enough
/// that it's invisible in battery stats. Expiry is ALWAYS evaluated
/// against real timestamps at read time — this tick only refreshes UI,
/// it is never the authority.
final evaluationTickProvider = StreamProvider<void>((ref) {
  return Stream<void>.periodic(const Duration(seconds: 15));
});

/// Singleton settings row.
final ulimitSettingsProvider = StreamProvider<UlimitSetting>((ref) {
  final db = ref.watch(databaseProvider);
  return db.select(db.ulimitSettings).watchSingle();
});

/// Immersive-browsing toggle: true hides the floating nav pill entirely.
final hideNavBarProvider = StreamProvider<bool>((ref) {
  final db = ref.watch(databaseProvider);
  return db.select(db.ulimitSettings).watchSingle().map((s) => s.hideNavBar);
});

/// Bottom scroll inset for tab screens. With the floating pill visible
/// content needs ~110px of clearance so the last row never hides
/// behind it; in "Hide Nav Bar" immersive mode 16px is plenty.
const double navBarPillInset = 110;
const double navBarHiddenInset = 16;

class SettingsController {
  SettingsController(this._db);
  final AppDatabase _db;

  Future<void> setBiometricProtection(bool v) =>
      _update(UlimitSettingsCompanion(biometricProtection: Value(v)));
  Future<void> setHapticsEnabled(bool v) =>
      _update(UlimitSettingsCompanion(hapticsEnabled: Value(v)));

  /// Hides the floating nav pill entirely — immersive browsing mode.
  /// The scroll auto-hide still applies when this is false.
  Future<void> setHideNavBar(bool v) =>
      _update(UlimitSettingsCompanion(hideNavBar: Value(v)));
  Future<void> setPauseNotificationsDuringFocus(bool v) =>
      _update(UlimitSettingsCompanion(pauseNotificationsDuringFocus: Value(v)));
  Future<void> setDefaultFocusMinutes(int v) =>
      _update(UlimitSettingsCompanion(defaultFocusMinutes: Value(v)));
  Future<void> setVpnEnabled(bool v) =>
      _update(UlimitSettingsCompanion(vpnEnabled: Value(v)));

  /// Tile Appearance: 'system' | 'dark' | 'white'.
  Future<void> setThemeMode(String v) =>
      _update(UlimitSettingsCompanion(themeMode: Value(v)));

  /// Android system-level Focus Session indicator.
  Future<void> setFocusIndicatorEnabled(bool v) =>
      _update(UlimitSettingsCompanion(focusIndicatorEnabled: Value(v)));

  /// Custom floating focus-session pill (overlay capsule with the live
  /// rolling remaining time; tap opens the mini control panel).
  /// Persisted in the legacy `rollingNumberMode` column — the old
  /// "rolling number display" setting was removed and nothing reads it
  /// anymore, so the repurpose needs no migration.
  Future<void> setFloatingPillEnabled(bool v) =>
      _update(UlimitSettingsCompanion(rollingNumberMode: Value(v)));

  /// Marks the permissions onboarding as completed — the cold-start gate
  /// uses this to show a compact "re-enable after update" screen rather
  /// than the full onboarding wizard when Android resets privileged
  /// access after an app update.
  Future<void> setPermissionsOnboardingCompleted(bool v) =>
      _update(UlimitSettingsCompanion(permissionsOnboardingCompleted: Value(v)));

  /// When true, focus session tags render in their own color; when
  /// false, the monochrome chip style is used everywhere.
  Future<void> setColoredSessionTags(bool v) =>
      _update(UlimitSettingsCompanion(coloredSessionTags: Value(v)));

  Future<void> _update(UlimitSettingsCompanion c) async {
    await _ensureRow();
    await (_db.update(_db.ulimitSettings)..where((t) => t.id.equals(1))).write(c);
  }

  Future<void> _ensureRow() async {
    final rows = await _db.select(_db.ulimitSettings).get();
    if (rows.isEmpty) {
      await _db.into(_db.ulimitSettings).insert(UlimitSettingsCompanion.insert());
    }
  }
}

final settingsControllerProvider = Provider<SettingsController>(
  (ref) => SettingsController(ref.watch(databaseProvider)),
);

/// User-configurable daily screen-time budget (minutes).
final dailyBudgetProvider = StreamProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  return db.select(db.profile).watchSingleOrNull().map((row) => row?.dailyBudgetMinutes ?? 240);
});

/// Tile Appearance selection: 'system' | 'dark' | 'white'.
final themeModeProvider = StreamProvider<String>((ref) {
  final db = ref.watch(databaseProvider);
  return db.select(db.ulimitSettings).watchSingle().map((s) => s.themeMode);
});

/// Live today screen time in seconds: the persisted per-day merged
/// total plus the un-committed part of the current foreground session.
///
/// The current session needs care to avoid double-counting: the 30s OS
/// sync continuously commits the ongoing session into the row's
/// `os_foreground_seconds`, so only the part of the session the OS has
/// NOT yet committed may be added on top. The tracker snapshots the OS
/// column at session start; per tick we subtract (osNow − osAtStart)
/// from the raw pending time. When the OS has already committed the
/// whole session nothing extra is added — matching Digital Wellbeing
/// instead of showing DW + session length (the old bug).
///
/// Battery-aware cadence: 1s while the app is foreground (the counter
/// must feel live), 5s while it is backgrounded (keep-alive tabs still
/// hold the subscription; a 1s tick there is pure drain), and the timer
/// is cancelled entirely when nothing is listening.
final liveScreenTimeSecondsProvider = StreamProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  late final StreamController<int> controller;
  Timer? timer;

  Future<int> compute() async {
    final today = startOfDay(DateTime.now());
    final rows = await (db.select(db.appUsage)..where((t) => t.day.equals(today))).get();

    final foreground = UsageTracker.liveForeground.value;
    // Screen time counts opened apps only — launcher/system-UI/Ulimit
    // rows never enter the total (see screen_time_filter).
    var base = 0;
    AppUsageData? fgRow;
    for (final r in rows) {
      if (isExcludedFromScreenTime(r.packageName)) continue;
      if (foreground != null && r.packageName == foreground.package) fgRow = r;
      base += r.effectiveSeconds;
    }
    if (foreground == null || isExcludedFromScreenTime(foreground.package)) return base;

    // Pending is hard-capped at 15 minutes: it bridges only the OS's
    // aggregation lag. When events stop (service killed, app frozen)
    // a larger pending value would be pure phantom time — the exact
    // multi-hour over-count class this rewrite removes.
    final pending = ((DateTime.now().millisecondsSinceEpoch - foreground.sinceMillis) / 1000)
        .floor()
        .clamp(0, 15 * 60)
        .toInt();
    final osAtStart = foreground.osSecondsAtSessionStart;
    if (osAtStart == null) return base; // snapshot read pending — don't guess
    final osNow = fgRow?.osForegroundSeconds ?? 0;
    // How much of THIS session the OS sync has already committed.
    final committedDuringSession = (osNow - osAtStart).clamp(0, pending);
    return base + pending - committedDuringSession;
  }

  Future<void> tick() async {
    if (controller.isClosed) return;
    try {
      controller.add(await compute());
    } catch (_) {
      // DB read raced a dispose — the next tick retries.
    }
  }

  // 1s foreground / 5s background throttling.
  bool appBackgrounded = false;
  _AppLifecycleObserver? lifecycleObserver;
  void armTicker() {
    timer?.cancel();
    final cadence = appBackgrounded
        ? const Duration(seconds: 5)
        : const Duration(seconds: 1);
    timer = Timer.periodic(cadence, (_) => tick());
  }

  controller = StreamController<int>(
    onListen: () {
      tick();
      armTicker();
      // Pause the fast tick while backgrounded — keep-alive tabs keep
      // the subscription alive even when the app is not in view.
      lifecycleObserver =
          _AppLifecycleObserver((state) {
        appBackgrounded = state != AppLifecycleState.resumed;
        armTicker();
      });
      WidgetsBinding.instance.addObserver(lifecycleObserver!);
    },
    onCancel: () {
      timer?.cancel();
      final observer = lifecycleObserver;
      if (observer != null) {
        WidgetsBinding.instance.removeObserver(observer);
        lifecycleObserver = null;
      }
    },
  );
  ref.onDispose(() {
    timer?.cancel();
    final observer = lifecycleObserver;
    if (observer != null) {
      WidgetsBinding.instance.removeObserver(observer);
      lifecycleObserver = null;
    }
    controller.close();
  });
  return controller.stream;
});

/// Just the un-committed pending screen time of the current foreground
/// app (raw elapsed seconds since the last tracker event, minus the
/// part the OS sync already committed during this session), ticking at
/// the same adaptive cadence. Used to make the weekly line graph's
/// today point live without polluting the persisted totals.
final livePendingScreenTimeProvider = StreamProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  late final StreamController<int> controller;
  Timer? timer;
  bool backgrounded = false;
  _AppLifecycleObserver? observer;

  Future<int> compute() async {
    final foreground = UsageTracker.liveForeground.value;
    if (foreground == null || isExcludedFromScreenTime(foreground.package)) return 0;
    final pending = ((DateTime.now().millisecondsSinceEpoch - foreground.sinceMillis) / 1000)
        .floor()
        .clamp(0, 15 * 60)
        .toInt();
    final osAtStart = foreground.osSecondsAtSessionStart;
    if (osAtStart == null) return 0; // snapshot read pending — don't guess
    final today = startOfDay(DateTime.now());
    final row = await (db.select(db.appUsage)
          ..where((t) => t.day.equals(today) & t.packageName.equals(foreground.package)))
        .getSingleOrNull();
    final osNow = row?.osForegroundSeconds ?? 0;
    final committed = (osNow - osAtStart).clamp(0, pending);
    return pending - committed;
  }

  Future<void> tick() async {
    if (controller.isClosed) return;
    try {
      controller.add(await compute());
    } catch (_) {
      // DB read raced a dispose — the next tick retries.
    }
  }

  void armTicker() {
    timer?.cancel();
    timer = Timer.periodic(
      backgrounded ? const Duration(seconds: 5) : const Duration(seconds: 1),
      (_) => tick(),
    );
  }

  controller = StreamController<int>(
    onListen: () {
      tick();
      armTicker();
      observer = _AppLifecycleObserver((state) {
        backgrounded = state != AppLifecycleState.resumed;
        armTicker();
      });
      WidgetsBinding.instance.addObserver(observer!);
    },
    onCancel: () {
      timer?.cancel();
      final o = observer;
      if (o != null) WidgetsBinding.instance.removeObserver(o);
    },
  );
  ref.onDispose(() {
    timer?.cancel();
    final o = observer;
    if (o != null) WidgetsBinding.instance.removeObserver(o);
    controller.close();
  });
  return controller.stream;
});

/// Lifecycle observer shim so the provider can re-arm its tick cadence
/// without being a WidgetsBindingObserver itself.
class _AppLifecycleObserver extends WidgetsBindingObserver {
  _AppLifecycleObserver(this._onChange);
  final void Function(AppLifecycleState) _onChange;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _onChange(state);
}

Future<void> setDailyBudget(AppDatabase db, int minutes) async {
  final existing = await db.select(db.profile).get();
  if (existing.isEmpty) {
    await db.into(db.profile).insert(ProfileCompanion(dailyBudgetMinutes: Value(minutes)));
  } else {
    await (db.update(db.profile)..where((t) => t.id.equals(existing.first.id)))
        .write(ProfileCompanion(dailyBudgetMinutes: Value(minutes)));
  }
}

/// Today's total foreground time across all tracked apps, as a live
/// stream — Drift's .watch() pushes updates only when the underlying
/// rows change, so the ring on Home updates in real time without
/// polling. Ulimit's own foreground is excluded (like Digital
/// Wellbeing): time spent configuring the app is not "screen time".
final todayScreenTimeProvider = StreamProvider<Duration>((ref) {
  final db = ref.watch(databaseProvider);
  final startOfDay_ = startOfDay(DateTime.now());

  final query = db.select(db.appUsage)..where((t) => t.day.equals(startOfDay_));

  return query.watch().map(
        (rows) => Duration(
          seconds: rows
              .where((r) => !isExcludedFromScreenTime(r.packageName))
              .fold(0, (sum, r) => sum + r.effectiveSeconds),
        ),
      );
});

/// Today's per-package usage — the input the restriction engine and the
/// Limits screen share, so a bar and the enforcement decision can never
/// disagree about "used". Ulimit's own foreground is excluded (its limit
/// is not part of the wellbeing budget).
final todayUsageByPackageProvider = StreamProvider<Map<String, int>>((ref) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final query = db.select(db.appUsage)..where((t) => t.day.equals(today));
  return query.watch().map(
        (rows) => {
          for (final r in rows)
            if (!isExcludedFromScreenTime(r.packageName))
              r.packageName: r.effectiveSeconds,
        },
      );
});

/// Debounced mirror of [todayUsageByPackageProvider] for UI consumers.
///
/// The raw usage stream emits on every tracked app switch (each
/// foreground upsert) — cheap for a number, but the restriction engine
/// re-evaluates ALL policy state in response, and on low-end hardware
/// that per-switch burst is the stutter. A limit crossing is
/// minute-granularity logic; 2s of coalescing is invisible: a burst of
/// 10 switches → ONE engine evaluation, not 10. The first emission
/// passes through immediately (cold start never waits), every later one
/// is coalesced.
final todayUsageByPackageDebouncedProvider =
    StreamProvider<Map<String, int>>((ref) {
  final raw = ref.watch(todayUsageByPackageProvider.stream);
  late final StreamController<Map<String, int>> controller;
  Timer? debounce;
  Map<String, int>? latest;
  var first = true;

  controller = StreamController<Map<String, int>>(
    onListen: () {
      final sub = raw.listen((usage) {
        latest = usage;
        if (first) {
          // Leading edge: the app must show truth immediately.
          first = false;
          debounce?.cancel();
          controller.add(usage);
          return;
        }
        // Trailing coalesce: restart the 2s quiet-window timer; emit
        // only when the stream has been still for 2 seconds.
        debounce?.cancel();
        debounce = Timer(const Duration(seconds: 2), () {
          if (!controller.isClosed && latest != null) controller.add(latest!);
        });
      });
      sub.onError((_) {});
      sub.onDone(() => controller.close());
      ref.onDispose(() {
        debounce?.cancel();
        controller.close();
      });
    },
    onCancel: () => debounce?.cancel(),
  );
  return controller.stream;
});

/// Last 7 days of total foreground time, oldest first — feeds Home's
/// weekly trend chart. One bucket pass instead of 7 separate day lookups.
final weeklyScreenTimeProvider = StreamProvider<List<Duration>>((ref) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final start = today.subtract(const Duration(days: 6));

  final query = db.select(db.appUsage)..where((t) => t.day.isBiggerOrEqualValue(start));

  return query.watch().map(
        (rows) => bucketByDay(rows.map((r) => (r.day, r.effectiveSeconds)), start),
      );
});

/// Per-package usage aggregated across the last 7 days (today + 6
/// back) — the Screen Time detail page's "Last 7 days" window. Mirrors
/// todayUsageByPackageProvider's shape so the same row widgets consume
/// either window.
final windowUsageByPackageProvider = StreamProvider<Map<String, int>>((ref) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final start = today.subtract(const Duration(days: 6));

  final query = db.select(db.appUsage)..where((t) => t.day.isBiggerOrEqualValue(start));

  return query.watch().map(
        (rows) => {
          for (final r in rows)
            if (!isExcludedFromScreenTime(r.packageName))
              r.packageName: r.effectiveSeconds,
        },
      );
});

/// One app's per-day foreground seconds over the last 7 days,
/// oldest→newest (len-7, day 0 = 6 days ago … day 6 = today). Feeds the
/// per-app weekly usage chart.
final appWeeklyUsageProvider =
    StreamProvider.family<List<int>, String>((ref, packageName) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final start = today.subtract(const Duration(days: 6));

  final query = db.select(db.appUsage)
    ..where((t) =>
        t.day.isBiggerOrEqualValue(start) & t.packageName.equals(packageName));

  return query.watch().map((rows) {
    final byDay = <DateTime, int>{
      for (var i = 0; i <= 6; i++)
        startOfDay(start.add(Duration(days: i))): 0
    };
    for (final r in rows) {
      final d = startOfDay(r.day.toLocal());
      byDay[d] = (byDay[d] ?? 0) + r.effectiveSeconds;
    }
    return List.generate(7, (i) {
      final day = start.add(Duration(days: i));
      return byDay[day] ?? 0;
    });
  });
});

/// One app's total seconds across the prior week (days 13→7 ago) —
/// the "vs last week" delta baseline for the per-app weekly card.
final appPreviousWeekUsageProvider =
    StreamProvider.family<int, String>((ref, packageName) {
  final db = ref.watch(databaseProvider);
  final start = startOfDay(DateTime.now()).subtract(const Duration(days: 13));
  final end = startOfDay(DateTime.now()).subtract(const Duration(days: 6));

  final query = db.select(db.appUsage)
    ..where((t) =>
        t.day.isBiggerOrEqualValue(start) &
        t.day.isSmallerThanValue(end) &
        t.packageName.equals(packageName));

  return query.watch().map(
        (rows) => rows.fold<int>(0, (sum, r) => sum + r.effectiveSeconds),
      );
});

/// Today's per-app seconds for one package (excludes Ulimit).
final appTodayUsageProvider = StreamProvider.family<int, String>((ref, packageName) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final query = db.select(db.appUsage)
    ..where((t) => t.day.equals(today) & t.packageName.equals(packageName));
  return query.watch().map(
        (rows) => rows.fold(0, (sum, r) => sum + r.effectiveSeconds),
      );
});

/// Total device screen time for ONE calender day (local). Backs the
/// Screen Time page's date-strip top card.
final dayScreenTimeProvider = StreamProvider.family<Duration, DateTime>((ref, day) {
  final db = ref.watch(databaseProvider);
  final start = startOfDay(day);
  final query = db.select(db.appUsage)..where((t) => t.day.equals(start));
  return query.watch().map((rows) => Duration(
        seconds: rows
            .where((r) => !isExcludedFromScreenTime(r.packageName))
            .fold(0, (sum, r) => sum + r.effectiveSeconds),
      ));
});

/// Per-package usage for ONE calendar day (local) — the Screen Time
/// app list under the selected date.
final dayUsageByPackageProvider =
    StreamProvider.family<Map<String, int>, DateTime>((ref, day) {
  final db = ref.watch(databaseProvider);
  final start = startOfDay(day);
  final query = db.select(db.appUsage)..where((t) => t.day.equals(start));
  return query.watch().map((rows) => {
        for (final r in rows)
          if (!isExcludedFromScreenTime(r.packageName)) r.packageName: r.effectiveSeconds,
      });
});

/// One app's per-day foreground seconds for the last [days] days,
/// oldest→newest (index 0 = days-1 ago … last = today). Feeds the app
/// info page's full-day history bar graph.
final appDayHistoryProvider =
    StreamProvider.family<(List<int>, int), String>((ref, packageName) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final start = today.subtract(const Duration(days: 89)); // 90 days
  final query = db.select(db.appUsage)
    ..where((t) =>
        t.day.isBiggerOrEqualValue(start) & t.packageName.equals(packageName));
  return query.watch().map((rows) {
    final byDay = <DateTime, int>{};
    for (final r in rows) {
      byDay.update(startOfDay(r.day.toLocal()), (v) => v + r.effectiveSeconds,
          ifAbsent: () => r.effectiveSeconds);
    }
    final list = <int>[];
    var total = 0;
    for (var i = 0; i < 90; i++) {
      final day = start.add(Duration(days: i));
      final v = byDay[day] ?? 0;
      list.add(v);
      total += v;
    }
    return (list, total);
  });
});

/// Today's 24 per-hour foreground-second buckets for one app (native
/// UsageEvents attribution). Index 0 = 00:00–00:59 … 23 = 23:00–23:59.
final hourlyUsageProvider =
    FutureProvider.family<List<int>, String>((ref, packageName) async {
  ref.watch(permissionsRefreshTickProvider);
  return NativePermissions.fetchAppHourlyUsage(packageName);
});

/// One app's per-hour foreground buckets for a specific calendar day
/// (UsageEvents retention ~7-10 days; older days return zeros).
final appDayHourlyUsageProvider =
    FutureProvider.family<List<int>, (String, DateTime)>((ref, args) async {
  ref.watch(permissionsRefreshTickProvider);
  final (packageName, day) = args;
  final midnight = startOfDay(day);
  return NativePermissions.fetchAppHourlyUsageForDay(
      packageName, midnight.millisecondsSinceEpoch);
});

/// Today's device-wide per-hour foreground buckets (all apps summed,
/// Ulimit + launcher excluded) — the Screen Time "Today" hourly bars.
final deviceHourlyUsageProvider = FutureProvider<List<int>>((ref) async {
  ref.watch(permissionsRefreshTickProvider);
  return NativePermissions.fetchDeviceHourlyUsage();
});

/// Device-wide per-hour foreground buckets for a specific calendar day
/// (UsageEvents retention ~7-10 days — older dates return zeros, and
/// the DB-backed per-day pages cover those).
final dayHourlyUsageProvider =
    FutureProvider.family<List<int>, DateTime>((ref, day) async {
  ref.watch(permissionsRefreshTickProvider);
  final midnight = startOfDay(day);
  return NativePermissions.fetchDayHourlyUsage(midnight.millisecondsSinceEpoch);
});

/// Last 7 days of completed-focus-session time, oldest first. Falls
/// back to `plannedSeconds` for a session with no `endedAt` yet (in
/// progress) so an active session doesn't read as zero minutes.
final weeklyFocusTimeProvider = StreamProvider<List<Duration>>((ref) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());
  final start = today.subtract(const Duration(days: 6));

  final query = db.select(db.focusSessions)
    ..where((t) => t.completed.equals(true) & t.startedAt.isBiggerOrEqualValue(start));

  return query.watch().map((rows) {
    final entries = rows.map((r) {
      // Untimed sessions (plannedSeconds = -1) measure actual elapsed
      // time; a completed timed session measures start → end.
      final seconds = r.endedAt != null
          ? r.endedAt!.difference(r.startedAt).inSeconds
          : (r.plannedSeconds > 0 ? r.plannedSeconds : 0);
      return (r.startedAt, seconds);
    });
    return bucketByDay(entries, start);
  });
});

/// Count of focus sessions completed so far today — feeds both Home's
/// "N sessions" pill and Focus's session dot row.
final todaysCompletedSessionsProvider = StreamProvider<int>((ref) {
  final db = ref.watch(databaseProvider);
  final start = startOfDay(DateTime.now());
  final end = start.add(const Duration(days: 1));

  final query = db.select(db.focusSessions)
    ..where((t) =>
        t.completed.equals(true) & t.startedAt.isBiggerOrEqualValue(start) & t.startedAt.isSmallerThanValue(end));

  return query.watch().map((rows) => rows.length);
});

/// Turns a stream of (day, seconds) rows into a fixed 7-slot list
/// starting at [start], zero-filling any day with no rows.
List<Duration> bucketByDay(Iterable<(DateTime, int)> entries, DateTime start) {
  final byDay = <DateTime, int>{for (var i = 0; i <= 6; i++) startOfDay(start.add(Duration(days: i))): 0};
  for (final (day, seconds) in entries) {
    // Drift reads DateTimeColumn as a UTC DateTime (from unix seconds).
    // The DB stores the LOCAL midnight's absolute instant, so to bucket
    // by the user's calendar day we must convert back to local first —
    // otherwise the map key (local midnight) never matches a UTC date
    // and the weekly chart renders empty/sub-zero in every non-UTC zone.
    final d = startOfDay(day.toLocal());
    byDay[d] = (byDay[d] ?? 0) + seconds;
  }
  final orderedDays = byDay.keys.toList()..sort();
  return [for (final d in orderedDays) Duration(seconds: byDay[d]!)];
}

/// One restriction group with today's live usage joined in. `used` is
/// the shared pool across members — the same number the engine checks.
class RestrictionGroupView {
  const RestrictionGroupView({
    required this.id,
    required this.name,
    required this.usedSeconds,
    required this.limitSeconds,
    required this.invincible,
    required this.packageNames,
  });

  final int id;
  final String name;
  final int usedSeconds;
  final int limitSeconds;
  final bool invincible;
  final List<String> packageNames;
}

final restrictionGroupsProvider = StreamProvider<List<RestrictionGroupView>>((ref) {
  final db = ref.watch(databaseProvider);
  final today = startOfDay(DateTime.now());

  final query = db.customSelect(
    '''
    SELECT rg.id AS group_id, rg.name AS name, rg.daily_limit_seconds AS daily_limit_seconds,
           rg.invincible AS invincible, rga.package_name AS package_name,
           $mergedUsageSecondsSql AS pkg_seconds
    FROM restriction_groups rg
    LEFT JOIN restriction_group_apps rga ON rga.group_id = rg.id
    LEFT JOIN app_usage usage ON usage.package_name = rga.package_name AND usage.day = ?
    ORDER BY rg.id
    ''',
    variables: [Variable.withDateTime(today)],
    readsFrom: {db.restrictionGroups, db.restrictionGroupApps, db.appUsage},
  );

  return query.watch().map((rows) {
    final byGroup = <int, _MutableGroup>{};
    final order = <int>[];

    for (final row in rows) {
      final id = row.read<int>('group_id');
      final group = byGroup.putIfAbsent(id, () {
        order.add(id);
        return _MutableGroup(
          name: row.read<String>('name'),
          limitSeconds: row.read<int>('daily_limit_seconds'),
          invincible: row.read<bool>('invincible'),
        );
      });

      final pkg = row.readNullable<String>('package_name');
      if (pkg != null) {
        group.packageNames.add(pkg);
        group.usedSeconds += row.read<int>('pkg_seconds');
      }
    }

    return [for (final id in order) byGroup[id]!.toView(id)];
  });
});

class _MutableGroup {
  _MutableGroup({required this.name, required this.limitSeconds, required this.invincible});
  final String name;
  final int limitSeconds;
  final bool invincible;
  int usedSeconds = 0;
  final List<String> packageNames = [];

  RestrictionGroupView toView(int id) => RestrictionGroupView(
        id: id,
        name: name,
        usedSeconds: usedSeconds,
        limitSeconds: limitSeconds,
        invincible: invincible,
        packageNames: packageNames,
      );
}

/// The single [BedtimeSchedule] row (singleton) — null until first edit.
final bedtimeScheduleProvider = StreamProvider<BedtimeScheduleData?>((ref) {
  final db = ref.watch(databaseProvider);
  final query = db.select(db.bedtimeSchedule)..limit(1);
  return query.watch().map((rows) => rows.isEmpty ? null : rows.first);
});

extension BedtimeScheduleActions on AppDatabase {
  Future<BedtimeScheduleData> _ensureBedtimeRow() async {
    final existing = await (select(bedtimeSchedule)..limit(1)).getSingleOrNull();
    if (existing != null) return existing;
    final id = await into(bedtimeSchedule).insert(
      BedtimeScheduleCompanion.insert(startTime: '22:30', endTime: '06:30'),
    );
    return (select(bedtimeSchedule)..where((t) => t.id.equals(id))).getSingle();
  }

  Future<void> setBedtimeEnabled(bool value) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(enabled: Value(value)));
  }

  Future<void> setBedtimeTimes(String start, String end) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(
      startTime: Value(start),
      endTime: Value(end),
    ));
  }

  Future<void> setDndEnabled(bool value) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(dndEnabled: Value(value)));
  }

  Future<void> setPauseApps(bool value) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(pauseApps: Value(value)));
  }

  Future<void> setGrayscale(bool value) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(grayscale: Value(value)));
  }

  Future<void> setBedtimeInternet(bool value) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(blockInternet: Value(value)));
  }

  Future<void> setBedtimeApps(List<String> packages) async {
    await _ensureBedtimeRow();
    await update(bedtimeSchedule).write(BedtimeScheduleCompanion(
      selectedApps: Value(packages),
    ));
  }
}

/// Daily pickup counts for the last 7 days, oldest→newest.
final weeklyPickupsProvider = StreamProvider<List<int>>((ref) {
  final db = ref.watch(databaseProvider);
  final start = startOfDay(DateTime.now().subtract(const Duration(days: 6)));

  final query = db.select(db.pickupsLog)..where((t) => t.day.isBiggerOrEqualValue(start));

  return query.watch().map((rows) {
    final byDay = {for (final r in rows) r.day: r.count};
    return List.generate(7, (i) {
      final day = start.add(Duration(days: i));
      return byDay[day] ?? 0;
    });
  });
});
