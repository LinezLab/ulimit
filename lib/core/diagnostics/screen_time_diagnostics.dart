import 'dart:io';

import '../constants/build_info.dart';
import '../native/permissions_channel.dart';
import '../../data/db/app_database.dart';
import '../../data/providers.dart';
import '../../data/screen_time_filter.dart';
import '../../data/doomscroll_apps.dart';
import '../../data/usage_merge.dart';
import '../../data/usage_stats_sync.dart';
import '../../data/usage_tracker.dart';
import 'diagnostics_log.dart';

/// One pass/fail verdict for the Screen Time Engine section.
class EngineCheck {
  const EngineCheck({required this.label, required this.pass, this.detail});

  final String label;
  final bool? pass; // null = pending / not applicable
  final String? detail;

  String get mark => pass == null ? '–' : (pass! ? 'OK' : 'FAIL');
}

/// A per-package comparison row: what the OS says vs what we store.
class UsageCompareRow {
  const UsageCompareRow({
    required this.package,
    required this.osSeconds,
    required this.trackerSeconds,
    required this.effectiveSeconds,
  });

  final String package;
  final int osSeconds;
  final int trackerSeconds;
  final int effectiveSeconds;

  /// OS-vs-effective gap, in seconds. A positive gap means our number
  /// is HIGHER than the OS's (the over-count class of bugs).
  int get overOs => effectiveSeconds - osSeconds;
}

/// A per-platform doomscroll row: budget as native sees it vs how many
/// feed opens each side counted today.
class DoomscrollRow {
  const DoomscrollRow({
    required this.package,
    required this.label,
    required this.enabled,
    required this.budget,
    required this.nativeOpens,
    required this.dartOpens,
  });

  final String package;
  final String label;
  final bool enabled;
  final int budget;
  final int nativeOpens;
  final int dartOpens;
}

/// The full copyable screen-time report. "Is the feature on — and is it
/// actually working?" answered per layer, plus the raw data needed to
/// debug a mismatch against the OS dashboard and the doomscroll detector.
class ScreenTimeReport {
  ScreenTimeReport({
    required this.checks,
    required this.todayRows,
    required this.lastSyncNote,
    required this.eventLog,
    required this.device,
    required this.rawEvents,
    required this.generatedAt,
    this.doomChecks = const [],
    this.doomRows = const [],
    this.doomNotes = const [],
    this.webChecks = const [],
    this.webNotes = const [],
  });

  final List<EngineCheck> checks;
  final List<UsageCompareRow> todayRows;
  final String lastSyncNote;
  final List<DiagnosticsEntry> eventLog;
  final String device;
  final List<String> rawEvents;
  final DateTime generatedAt;

  /// Doomscroll engine checks (feature on / actually working).
  final List<EngineCheck> doomChecks;

  /// Per-platform doomscroll state.
  final List<DoomscrollRow> doomRows;

  /// Free-form doomscroll state lines for the report.
  final List<String> doomNotes;

  /// Website-blocking (no-VPN chain) checks + state lines.
  final List<EngineCheck> webChecks;
  final List<String> webNotes;

  int get overCountTotal {
    var sum = 0;
    for (final r in todayRows) {
      if (r.overOs > 0) sum += r.overOs;
    }
    return sum;
  }

  String render() {
    final b = StringBuffer();
    b.writeln('=== ULIMIT SCREEN-TIME REPORT ===');
    b.writeln('generated: $generatedAt');
    b.writeln('device: $device');
    // The build stamp settles "did my fixes actually reach the device?"
    // instantly — compare `build:` against the deployed APK's CI label.
    b.writeln('app: usage engine v3 (incremental attribution, '
        'scroll-session doom, no-VPN web scan) · build $buildLabel');
    b.writeln();
    b.writeln('--- CHECKS ---');
    for (final c in checks) {
      b.write('${c.mark.padRight(4)} ${c.label}');
      if (c.detail != null && c.detail!.isNotEmpty) b.write(' — ${c.detail}');
      b.writeln();
    }
    b.writeln();
    b.writeln('--- OS SYNC ---');
    b.writeln(lastSyncNote);
    b.writeln();
    b.writeln('--- TODAY PER APP (seconds) ---');
    b.writeln('package | os | tracker | shown | over-OS');
    for (final r in todayRows) {
      b.writeln(
          '${r.package} | ${r.osSeconds} | ${r.trackerSeconds} | ${r.effectiveSeconds} | ${r.overOs > 0 ? '+${r.overOs}' : '0'}');
    }
    if (todayRows.isEmpty) b.writeln('(no rows for today)');
    b.writeln();
    b.writeln('--- OVER-COUNT VS OS (today total) ---');
    final over = overCountTotal;
    b.writeln(over > 0
        ? '+$over s — our shown total EXCEEDS the OS; paste this report to support'
        : '0 s — shown total matches the OS source');
    b.writeln();
    b.writeln('--- RAW OS EVENTS (last ${rawEvents.length}) ---');
    for (final e in rawEvents) {
      b.writeln(e);
    }
    if (rawEvents.isEmpty) b.writeln('(none — usage access not granted or no events today)');
    b.writeln();
    b.writeln('--- DOOMSCROLL ENGINE ---');
    for (final c in doomChecks) {
      b.write('${c.mark.padRight(4)} ${c.label}');
      if (c.detail != null && c.detail!.isNotEmpty) b.write(' — ${c.detail}');
      b.writeln();
    }
    b.writeln();
    b.writeln('platform | enabled | budget (scrolls/day) | native | app db');
    for (final r in doomRows) {
      b.writeln('${r.package} | ${r.enabled} | ${r.budget} | ${r.nativeOpens} | ${r.dartOpens}');
    }
    if (doomRows.isEmpty) b.writeln('(no doomscroll platforms configured)');
    for (final n in doomNotes) {
      b.writeln(n);
    }
    b.writeln();
    b.writeln('--- WEBSITE BLOCKING (no-VPN chain) ---');
    for (final c in webChecks) {
      b.write('${c.mark.padRight(4)} ${c.label}');
      if (c.detail != null && c.detail!.isNotEmpty) b.write(' — ${c.detail}');
      b.writeln();
    }
    for (final n in webNotes) {
      b.writeln(n);
    }
    b.writeln();
    b.writeln('--- EVENT LOG (last ${eventLog.length}) ---');
    for (final e in eventLog) {
      b.writeln('${e.at.toIso8601String()} $e');
    }
    if (eventLog.isEmpty) b.writeln('(empty)');
    return b.toString();
  }
}

/// Builds the report. All IO happens here so the UI only calls one
/// async function.
class ScreenTimeDiagnostics {
  ScreenTimeDiagnostics(this._db);

  final AppDatabase _db;

  Future<ScreenTimeReport> build({int rawEventLimit = 250}) async {
    final generatedAt = DateTime.now();
    final checks = <EngineCheck>[];

    // 1. Permission states ------------------------------------------------
    final usageGranted = await NativePermissions.isUsageAccessGranted();
    final accessibilityEnabled = await NativePermissions.isAccessibilityEnabled();
    checks.add(EngineCheck(
      label: 'Usage access permission',
      pass: usageGranted,
      detail: usageGranted ? 'Granted' : 'Not granted — app runs on tracker-only numbers; grant in Settings → Usage access',
    ));

    // 2. Feature on vs actually working ----------------------------------
    final native = await NativePermissions.fetchUsageDiagnostics();
    final nativeConnected = native['accessibilityConnected'] == true;
    final lastNativeEvent = (native['lastAccessibilityEventAt'] as num?)?.toInt() ?? 0;
    final lastScreenOff = (native['lastScreenOffAt'] as num?)?.toInt() ?? 0;
    final tracker = UsageTracker.instance;

    checks.add(EngineCheck(
      label: 'Accessibility service bound (native)',
      pass: nativeConnected,
      detail: nativeConnected ? 'Service instance alive' : 'Service not bound — enable in Settings → Accessibility',
    ));

    final lastDartEvent = UsageTracker.lastEventAt;
    final eventGapMin = lastDartEvent == null
        ? null
        : DateTime.now().difference(lastDartEvent).inMinutes;
    final dartReceiving = lastDartEvent != null &&
        eventGapMin! < 15 &&
        UsageTracker.eventsSeen > 0;
    checks.add(EngineCheck(
      label: 'Usage events reaching the tracker',
      pass: usageGranted == false ? null : (dartReceiving ? true : (UsageTracker.eventsSeen == 0 ? null : false)),
      detail: lastDartEvent == null
          ? 'No events since launch — switch apps once and re-open diagnostics'
          : 'Last event ${_ago(lastDartEvent)} · ${UsageTracker.eventsSeen} since launch'
              '${nativeConnected && !dartReceiving ? ' — native connected but Dart sees nothing: channel broken' : ''}',
    ));

    final screenBridgeFired = lastScreenOff > 0 || UsageTracker.lastScreenOffAt != null;
    checks.add(EngineCheck(
      label: 'Screen on/off bridge',
      pass: screenBridgeFired,
      detail: screenBridgeFired
          ? 'Screen-off seen ${_ago(UsageTracker.lastScreenOffAt ?? DateTime.fromMillisecondsSinceEpoch(lastScreenOff))}'
          : 'No screen-off observed since launch — turn the screen off/on once to verify',
    ));

    // 3. Sync state --------------------------------------------------------
    final syncOk = UsageStatsSyncState.lastSyncAt != null &&
        UsageStatsSyncState.lastError == null;
    checks.add(EngineCheck(
      label: 'OS usage sync (UsageStatsManager)',
      pass: usageGranted ? syncOk : null,
      detail: UsageStatsSyncState.lastSyncAt == null
          ? 'Never ran yet (first cycle pending)'
          : UsageStatsSyncState.lastError ??
              'Last run ${_ago(UsageStatsSyncState.lastSyncAt!)} — ${UsageStatsSyncState.lastRowsWritten} row(s)',
    ));

    // 3b. Incremental cursor — proves the events window is being
    // consumed continuously (the anti-pruning mechanism).
    final usageCursorAt = (native['usageCursorAt'] as num?)?.toInt() ?? 0;
    checks.add(EngineCheck(
      label: 'Attribution cursor advancing',
      pass: usageGranted ? (usageCursorAt > 0) : null,
      detail: usageCursorAt == 0
          ? 'No cursor yet — first sync pending'
          : 'Last consumed event ${_ago(DateTime.fromMillisecondsSinceEpoch(usageCursorAt))}'
              ' · open session: ${_nativeStr(native, 'usageOpenPkg')}',
    ));

    // 4. Session state -----------------------------------------------------
    final fg = UsageTracker.liveForeground.value;
    checks.add(EngineCheck(
      label: fg == null
          ? 'Live session — none open'
          : 'Live session — ${fg.package}',
      pass: true,
      detail: fg == null
          ? 'Screen off or no foreground app tracked'
          : 'Started ${_ago(DateTime.fromMillisecondsSinceEpoch(fg.sinceMillis))}'
              '${fg.osSecondsAtSessionStart != null ? ' · OS snapshot ${fg.osSecondsAtSessionStart}s' : ' · snapshot pending'}',
    ));

    final pendingPkg = tracker?.pendingPackage;
    final pendingAt = tracker?.pendingTimestampMillis;
    checks.add(EngineCheck(
      label: 'Attribution state',
      pass: true,
      detail: pendingPkg == null
          ? 'No open window to attribute'
          : 'Pending: $pendingPkg since ${_ago(DateTime.fromMillisecondsSinceEpoch(pendingAt!))}',
    ));

    // 5. Today's numbers vs the OS ----------------------------------------
    final today = startOfDay(DateTime.now());
    final rows = await (_db.select(_db.appUsage)..where((t) => t.day.equals(today))).get();
    final todayRows = <UsageCompareRow>[
      for (final r in rows)
        if (!isExcludedFromScreenTime(r.packageName))
          UsageCompareRow(
            package: r.packageName,
            osSeconds: r.osForegroundSeconds,
            trackerSeconds: r.foregroundSeconds,
            effectiveSeconds: r.effectiveSeconds,
          ),
    ];
    todayRows.sort((a, b) => b.effectiveSeconds.compareTo(a.effectiveSeconds));

    // 6. Raw OS event stream ----------------------------------------------
    List<String> rawLines = [];
    List<Map<String, dynamic>> rawEvents = [];
    if (usageGranted) {
      rawEvents = await NativePermissions.fetchRawUsageEventsToday(limit: rawEventLimit);
      rawLines = [
        for (final e in rawEvents)
          '${DateTime.fromMillisecondsSinceEpoch((e['t'] as num).toInt()).toIso8601String()} type=${e['type']} ${e['pkg']}',
      ];
    }

    // 7. Doomscroll engine -------------------------------------------------
    final doomChecks = <EngineCheck>[];
    final doomRows = <DoomscrollRow>[];
    final doomNotes = <String>[];

    int? nativeInt(String key) => (native[key] as num?)?.toInt();
    final doomFeeds = <String, int>{
      if (native['doomFeeds'] != null)
        for (final e in (native['doomFeeds'] as Map).entries)
          e.key.toString(): (e.value as num).toInt(),
    };
    final doomSection = [
      if (native['doomSection'] != null)
        for (final p in (native['doomSection'] as List)) p.toString(),
    ];
    final doomNativeOpens = <String, int>{
      if (native['doomNativeOpens'] != null)
        for (final e in (native['doomNativeOpens'] as Map).entries)
          e.key.toString(): (e.value as num).toInt(),
    };

    final enabledRules = doomFeeds.length;
    doomChecks.add(EngineCheck(
      label: 'Doomscroll rules pushed to native',
      pass: enabledRules > 0,
      detail: enabledRules > 0
          ? '$enabledRules enabled rule(s): ${doomFeeds.keys.join(', ')}'
          : 'No doomscroll rules enabled — toggle platforms on the Doomscroll screen',
    ));
    doomChecks.add(EngineCheck(
      label: 'Native snapshot present',
      pass: native['snapshotPresent'] == true,
      detail: native['snapshotPresent'] == true
          ? 'Detector can evaluate rules'
          : 'Detector has NO snapshot — open Ulimit once to push it',
    ));
    final focusDoomFlag = native['focusDoomscrollFlag'] == true;
    doomChecks.add(EngineCheck(
      label: 'Feed-only focus flag active',
      pass: focusDoomFlag ? true : null,
      detail: focusDoomFlag
          ? 'Every feed surface ejects while the session runs'
          : 'No feed-only focus session right now (— budget rules still '
              'apply: feeds eject once their daily open budget is used)',
    ));

    final scrollSeen = nativeInt('scrollEventsSeen') ?? 0;
    final sectionScrollSeen = nativeInt('sectionScrollEventsSeen') ?? 0;
    doomChecks.add(EngineCheck(
      label: 'Scroll events reaching the service',
      pass: nativeConnected ? (sectionScrollSeen > 0) : null,
      detail: sectionScrollSeen > 0
          ? '$sectionScrollSeen inside managed feeds '
              '(of $scrollSeen total; last in-feed scroll '
              '${_agoMs(nativeInt("lastSectionScrollAt") ?? 0)} '
              'in ${_nativeStr(native, "lastSectionScrollPkg")})'
          : scrollSeen > 0
              ? '$scrollSeen total but NONE inside a managed feed app — '
                  'open Instagram Reels / TikTok and scroll once, then '
                  're-open diagnostics'
              : 'None since launch — the subscription is forced at '
                  'service connect now; if it stays empty, toggle Ulimit '
                  'off/on in Accessibility settings (see the '
                  '"scroll-event subscription forced" check below)',
    ));

    final feedScans = nativeInt('feedScans') ?? 0;
    final surfaceHits = nativeInt('feedSurfaceHits') ?? 0;
    doomChecks.add(EngineCheck(
      label: 'Feed surface detection',
      pass: surfaceHits > 0 || sectionScrollSeen > 0,
      detail: sectionScrollSeen > 0
          ? 'Scroll-driven: $sectionScrollSeen in-feed scroll(s) — '
              'scroll sessions ARE the feed (markers are a supplement'
              '${surfaceHits > 0 ? ', $surfaceHits marker hit(s)' : ''})'
          : feedScans > 0
              ? 'No in-feed activity yet — open a Reels/Shorts feed and '
                  'scroll once'
              : 'No scans yet — open a section app (Reels/Shorts feed) once',
    ));

    final ejects = nativeInt('feedEjects') ?? 0;
    final doomOpens = nativeInt('doomOpens') ?? 0;
    doomChecks.add(EngineCheck(
      label: 'Enforcement (ejects / opens counted)',
      pass: ejects > 0 || doomOpens > 0,
      detail: '$ejects eject(s), $doomOpens live open(s) since launch'
          ' · via scroll ${nativeInt("doomOpenViaScroll") ?? 0}',
    ));

    // Event subscription override — the fix for OEMs that keep serving
    // the stale cached ServiceInfo (scroll events never arrive).
    final serviceInfoForced = native['serviceInfoForced'] == true;
    doomChecks.add(EngineCheck(
      label: 'Scroll-event subscription forced',
      pass: serviceInfoForced,
      detail: serviceInfoForced
          ? 'TYPE_VIEW_SCROLLED requested at connect (no user toggle needed)'
          : 'FAILED to set the subscription — the doomscroll cannot see '
              'scroll events; disable/re-enable Ulimit in Accessibility '
              'settings to retry',
    ));
    final scrollSessions = nativeInt('scrollSessions') ?? 0;
    doomChecks.add(EngineCheck(
      label: 'Scroll sessions grouped (600ms)',
      pass: scrollSessions > 0,
      detail: scrollSessions > 0
          ? '$scrollSessions session(s) detected — last '
              '${_agoMs(nativeInt("lastScrollSessionAt") ?? 0)}'
          : 'None yet — scroll inside TikTok/Instagram once (fling, '
              'pause ~1s, fling again = two sessions)',
    ));

    // Status-bar Focus Session pill.
    final pillRunning = native['focusPillRunning'] == true;
    final notifEnabled = native['notificationsEnabled'] != false;
    final pillError = (native['focusPillStartError'] ?? '') as String;
    final focusUntil = (native['focusUntilMillis'] as num?)?.toInt() ?? 0;
    final nowMs = (native['now'] as num?)?.toInt() ?? 0;
    final sessionActive = focusUntil > nowMs && focusUntil > 0;
    checks.add(EngineCheck(
      label: 'Focus pill (status bar)',
      pass: !sessionActive ? null : (pillRunning && notifEnabled),
      detail: !sessionActive
          ? 'No active focus session to show (start one from the Focus '
              'screen to test the pill)'
          : !notifEnabled
              ? 'Notifications are DISABLED for Ulimit at the system '
                  'level — no foreground-service notification (the '
                  'status-bar pill) can appear. Enable them in system '
                  'Settings → Apps → Ulimit'
              : pillError.isNotEmpty
                  ? 'Degraded start: $pillError'
                  : 'Foreground service running with the session active',
    ));

    // Per-platform rows: budget (native) vs both counters.
    final doomPkgs = <String>{...doomFeeds.keys, ...doomNativeOpens.keys};
    final todayRowsForDoom = rows
        .where((r) => doomPkgs.contains(r.packageName) || kDoomscrollPackages.contains(r.packageName));
    final dartOpensByPkg = {for (final r in todayRowsForDoom) r.packageName: r.openCount};
    for (final platform in kDoomscrollPlatforms) {
      final pkg = platform.packageName;
      final inDoom = doomPkgs.contains(pkg) || (dartOpensByPkg[pkg] ?? 0) > 0;
      if (!inDoom) continue;
      doomRows.add(DoomscrollRow(
        package: pkg,
        label: platform.name,
        enabled: doomSection.contains(pkg) || (doomFeeds[pkg] ?? 0) >= 0 && doomFeeds.containsKey(pkg),
        budget: doomFeeds[pkg] ?? 0,
        nativeOpens: doomNativeOpens[pkg] ?? 0,
        dartOpens: dartOpensByPkg[pkg] ?? 0,
      ));
    }
    for (final r in doomRows) {
      if (r.dartOpens != r.nativeOpens) {
        doomNotes.add('MISMATCH ${r.package}: native ${r.nativeOpens} vs DB ${r.dartOpens} '
            '(DB counts via Dart engine; native counts independently)');
      }
    }
    doomNotes.add('last feed scan: ${_agoMs(nativeInt("lastFeedScanAt") ?? 0)} '
        '(${_nativeStr(native, "lastFeedScanPkg")})');
    doomNotes.add('last marker hit: ${_agoMs(nativeInt("lastFeedSurfaceHitAt") ?? 0)}');
    doomNotes.add('last eject: ${_agoMs(nativeInt("lastFeedEjectAt") ?? 0)} '
        '(${_nativeStr(native, "lastFeedEjectPkg")})');
    doomNotes.add('gap discards (attribution): ${nativeInt("gapDiscards") ?? 0}');

    // 7b. Website blocking (no-VPN chain) ----------------------------------
    final webChecks = <EngineCheck>[];
    final webNotes = <String>[];
    final domainsCount = nativeInt('domainsCount') ?? 0;
    webChecks.add(EngineCheck(
      label: 'Blocked-domains file on device',
      pass: domainsCount > 0,
      detail: domainsCount > 0
          ? '$domainsCount domain(s) loaded by the browser scanner'
          : 'Empty — add rules on the Internet screen or enable a block '
              'list; the browser scan (and the VPN) both read this file',
    ));

    final vpnRunning = native['vpnRunning'] == true;
    webChecks.add(EngineCheck(
      label: 'VPN domain filter',
      pass: vpnRunning,
      detail: vpnRunning
          ? 'Running — DNS-level blocking active network-wide'
          : 'Not running — browser scan is the only no-VPN enforcement '
              'path (blocks by matching domains in visible page text)',
    ));

    final websiteScans = nativeInt('websiteScans') ?? 0;
    webChecks.add(EngineCheck(
      label: 'Browser text scan running',
      pass: websiteScans > 0,
      detail: websiteScans > 0
          ? '$websiteScans scan(s), last ${_agoMs(nativeInt("lastWebsiteScanAt") ?? 0)} '
              'in ${_nativeStr(native, "lastWebsiteScanPkg")}'
          : 'No scans yet — open any browser page once, then re-open '
              'diagnostics (scans fire on page content changes)',
    ));

    final websiteBlocks = nativeInt('websiteBlocks') ?? 0;
    webChecks.add(EngineCheck(
      label: 'Website blocks fired',
      pass: true,
      detail: '$websiteBlocks since launch'
          '${websiteBlocks > 0 ? ' · last: ${_nativeStr(native, "lastWebsiteBlockDomain")} '
              '${_agoMs(nativeInt("lastWebsiteBlockAt") ?? 0)}' : ''}',
    ));

    final browserPkgs = [
      if (native['browserPackages'] != null)
        for (final p in (native['browserPackages'] as List)) p.toString(),
    ];
    webChecks.add(EngineCheck(
      label: 'Browser list coverage',
      pass: browserPkgs.isNotEmpty,
      detail: browserPkgs.isNotEmpty
          ? '${browserPkgs.length} base package(s) — forks/nightlies '
              'match by prefix'
          : 'No browser packages pushed — snapshot needs a re-push',
    ));

    final internetBlocksCount = nativeInt('internetBlocksCount') ?? 0;
    webChecks.add(EngineCheck(
      label: 'Internet app-blocks (native)',
      pass: true,
      detail: '$internetBlocksCount app(s) with internet cut '
              '· adult filter: ${native['adultFilterEnabled'] == true ? 'on' : 'off'}'
              ' · VPN running: ${vpnRunning ? 'yes' : 'no'}',
    ));

    webNotes.add('domains file: ${nativeInt('domainsFileExists') == 1 ? 'present' : 'missing'} '
        '($domainsCount entries)');
    webNotes.add('last browser scan: ${_agoMs(nativeInt("lastWebsiteScanAt") ?? 0)} '
        '(${_nativeStr(native, "lastWebsiteScanPkg")})');
    webNotes.add('last website block: ${_agoMs(nativeInt("lastWebsiteBlockAt") ?? 0)} '
        '(${_nativeStr(native, "lastWebsiteBlockDomain")})');

    // 8. Device info -------------------------------------------------------
    String device;
    try {
      device = await _deviceInfo(native);
    } catch (_) {
      device = 'unknown';
    }

    final syncNote = StringBuffer();
    syncNote.writeln('last sync: ${UsageStatsSyncState.lastSyncAt?.toIso8601String() ?? 'never'}');
    syncNote.writeln('rows written last sync: ${UsageStatsSyncState.lastRowsWritten}');
    syncNote.writeln('last error: ${UsageStatsSyncState.lastError ?? 'none'}');
    syncNote.writeln('usage access granted: $usageGranted');
    syncNote.writeln('accessibility setting enabled: $accessibilityEnabled');
    syncNote.writeln('accessibility bound (native view): $nativeConnected');
    syncNote.writeln('last native event: ${lastNativeEvent == 0 ? 'never' : DateTime.fromMillisecondsSinceEpoch(lastNativeEvent).toIso8601String()}');
    syncNote.writeln('last screen-off (native): ${lastScreenOff == 0 ? 'never' : DateTime.fromMillisecondsSinceEpoch(lastScreenOff).toIso8601String()}');
    syncNote.writeln('tracker events since launch: ${UsageTracker.eventsSeen}');

    return ScreenTimeReport(
      checks: checks,
      todayRows: todayRows,
      lastSyncNote: syncNote.toString().trimRight(),
      eventLog: DiagnosticsLog.entries.take(40).toList(),
      device: device,
      rawEvents: rawLines,
      generatedAt: generatedAt,
      doomChecks: doomChecks,
      doomRows: doomRows,
      doomNotes: doomNotes,
      webChecks: webChecks,
      webNotes: webNotes,
    );
  }

  String _nativeStr(Map<String, dynamic> map, String key) {
    final v = map[key];
    return (v == null || (v is String && v.isEmpty)) ? '—' : v.toString();
  }

  String _agoMs(int millis) {
    if (millis <= 0) return 'never';
    return _ago(DateTime.fromMillisecondsSinceEpoch(millis));
  }

  Future<String> _deviceInfo(Map<String, dynamic> native) async {
    final nativeDevice = native['device'];
    final sdk = native['sdk'];
    final version = native['appVersion'];
    if (nativeDevice != null && sdk != null) {
      return '$nativeDevice · Android $sdk · app $version · tz ${DateTime.now().timeZoneName}';
    }
    // Fallback: local platform only (tests / non-Android hosts).
    if (Platform.isAndroid) return 'Android · tz ${DateTime.now().timeZoneName}';
    return Platform.operatingSystem;
  }

  String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inSeconds < 90) return '${d.inSeconds}s ago';
    if (d.inMinutes < 90) return '${d.inMinutes}m ago';
    return '${d.inHours}h ago';
  }
}
