import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'db/app_database.dart';
import 'providers.dart';
import 'screen_time_filter.dart';
import 'usage_merge.dart';

/// The in-memory usage cache.
///
/// ONE windowed SQLite stream (the last [usageCacheWindowDays] days of
/// app_usage) feeds bucketed snapshots that every aggregate in the app
/// derives from: per-day totals, per-package maps, weekly buckets, the
/// live ticker, the doomscroll counters. Before this, every screen ran
/// its own `.watch()` query and re-folded all rows in Dart on every
/// emission, and the live 1s ticker re-read all of today's rows from
/// SQLite every second.
///
/// The cache is always fresh — it IS the stream, bucketed once — so
/// consumers get synchronous map reads with zero per-screen query
/// fan-out. Navigating the 90-day date strip becomes a map lookup.
///
/// Window size: 90 days covers the Screen Time date strip; app_usage
/// holds one row per (package, day) so 90 days is a few hundred rows —
/// trivial memory for the smoothness gained.
const int usageCacheWindowDays = 90;

/// Today's local midnight, re-anchored exactly once per day.
///
/// Providers used to call `startOfDay(DateTime.now())` on every
/// rebuild — cheap per call, but it leaks midnight-crossing bugs (a
/// page kept open over 00:00 keeps querying yesterday) and recomputes
/// everywhere. Watching this provider means the whole cache re-anchors
/// in one place at midnight, and every derived number rolls over
/// together.
final todayKeyProvider = StateProvider<DateTime>((ref) {
  _scheduleMidnightFlip(ref);
  return startOfDay(DateTime.now());
});

void _scheduleMidnightFlip(Ref ref) {
  final now = DateTime.now();
  final next = DateTime(now.year, now.month, now.day + 1);
  Timer(next.difference(now), () {
    // The container may be disposed by the time this fires.
    try {
      ref.read(todayKeyProvider.notifier).state = startOfDay(DateTime.now());
    } catch (_) {}
    _scheduleMidnightFlip(ref);
  });
}

/// The cache's single source: all app_usage rows inside the window.
/// ONE stream, ONE query — everything below is an in-memory projection
/// that re-emits only when the underlying table actually changes.
final usageWindowRowsProvider = StreamProvider<List<AppUsageData>>((ref) {
  final db = ref.watch(databaseProvider);
  final today = ref.watch(todayKeyProvider);
  final start = today.subtract(Duration(days: usageCacheWindowDays - 1));

  final query = db.select(db.appUsage)
    ..where((t) => t.day.isBiggerOrEqualValue(start));

  return query.watch();
});

/// Rows bucketed by local calendar day — the cache's core map.
/// (Drift reads DateTimeColumn as UTC; `.toLocal()` re-anchors before
/// bucketing — the same convention as every existing provider.)
final usageRowsByDayProvider =
    StreamProvider<Map<DateTime, List<AppUsageData>>>((ref) {
  return ref.watch(usageWindowRowsProvider.stream).map((rows) {
    final today = ref.watch(todayKeyProvider);
    final map = <DateTime, List<AppUsageData>>{};
    for (final r in rows) {
      final day = startOfDay(r.day.toLocal());
      map.putIfAbsent(day, () => []).add(r);
    }
    // Guarantee slots for the whole window so consumers never
    // null-check for days that simply had no usage yet.
    for (var i = 0; i < usageCacheWindowDays; i++) {
      map.putIfAbsent(today.subtract(Duration(days: i)), () => const []);
    }
    return map;
  });
});

/// Per-day total screen time in seconds (excludes launcher/system/
/// Ulimit rows). Screen Time's date strip, Home cards, the weekly
/// trend chart and the doomscroll aggregates all read this map
/// instead of each running their own query.
final dayTotalsCacheProvider = StreamProvider<Map<DateTime, int>>((ref) {
  return ref.watch(usageRowsByDayProvider.stream).map((byDay) {
    return {
      for (final entry in byDay.entries)
        entry.key: entry.value
            .where((r) => !isExcludedFromScreenTime(r.packageName))
            .fold(0, (sum, r) => sum + r.effectiveSeconds),
    };
  });
});

/// Per-day per-package seconds — the Screen Time app list's data and
/// the base for every per-package weekly/90-day series.
final dayPackageSecondsCacheProvider =
    StreamProvider<Map<DateTime, Map<String, int>>>((ref) {
  return ref.watch(usageRowsByDayProvider.stream).map((byDay) {
    return {
      for (final entry in byDay.entries)
        entry.key: {
          for (final r in entry.value)
            if (!isExcludedFromScreenTime(r.packageName))
              r.packageName: r.effectiveSeconds,
        },
    };
  });
});

/// Raw rows for ONE day (today's cache slot) — for consumers that need
/// more than seconds totals (the live ticker's os/tracker split).
/// Use [startOfDay] on the argument; family equality is on the value.
final todayRowsForTickerProvider = Provider<List<AppUsageData>>((ref) {
  final rows = ref.watch(usageRowsByDayProvider).valueOrNull;
  final today = ref.watch(todayKeyProvider);
  return rows?[today] ?? const [];
});
