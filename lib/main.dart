import 'dart:async';
import 'web_writer_guard.dart';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:file_picker/file_picker.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auto_backup.dart';
import 'book_restore_archive.dart';
import 'binary_download.dart';
import 'cloud_change_tracker.dart';
import 'cloud_backup.dart';
import 'csv_parser.dart';
import 'excel_exporter.dart';
import 'excel_parser.dart';
import 'diagnostic_export.dart';
import 'performance_probe.dart';
import 'firebase_options.dart';
import 'frame_metrics.dart';
import 'google_sheets_import.dart';
import 'in_app_browser.dart';
import 'kanji_lookup.dart';
import 'local_word_search.dart';
import 'large_local_store.dart';
import 'models.dart';
import 'navigation_trace.dart';
import 'pronunciation/pronunciation_pack_manager.dart';
import 'pronunciation/pronunciation_pack_store.dart';
import 'pronunciation/pronunciation_resolver.dart';
import 'pronunciation/pronunciation_store.dart';
import 'pronunciation/bundled_pitch_dictionary.dart';
import 'pronunciation/pitch_accent.dart';
import 'pronunciation/pitch_accent_line.dart';
import 'pronunciation/pitch_accent_resolution.dart';
import 'store.dart';
import 'study_course.dart';
import 'study_keyboard.dart';
import 'study_speech.dart';
import 'word_relations.dart';

const ink = Color(0xFF1C1C1E);
const sea = Color(0xFF34C759);
const mist = Color(0xFFF2F2F7);
const coral = Color(0xFFFF3B30);
const favoriteYellow = Color(0xFFFFB800);
const flutterSplashMinimumDuration = Duration(milliseconds: 900);
const resumeSnapshotChannel = MethodChannel('com.vocaflow.app/resume_snapshot');
const navigationDiagnosticChannel =
    MethodChannel('com.vocaflow.app/navigation_diagnostics');
const _bundledPronunciationPackAsset =
    'assets/pronunciation/vocaflow-pitch-samples.vfpitch.zip';
final defaultKanjiLookupService = KanjiLookupService();
final resumeSnapshotNavigatorObserver = _ResumeSnapshotNavigatorObserver();
final resumeRouteObserver = RouteObserver<ModalRoute<dynamic>>();
final navigationRouteObserver = _NavigationRouteObserver();

class FavoriteStarIcon extends StatelessWidget {
  const FavoriteStarIcon({super.key, required this.selected, this.size = 22});

  final bool selected;
  final double size;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: const Duration(milliseconds: 180),
        switchInCurve: Curves.easeOutBack,
        switchOutCurve: Curves.easeIn,
        transitionBuilder: (child, animation) => ScaleTransition(
          scale: Tween<double>(begin: .72, end: 1).animate(animation),
          child: child,
        ),
        child: Icon(
          selected ? Icons.star : Icons.star_border,
          key: ValueKey(selected),
          size: size,
          color: selected ? favoriteYellow : const Color(0xFF8E8E93),
        ),
      );
}

void vocaBackLog(String message) {
  debugPrint('VOCABACK $message');
  NavigationTrace.record('navigation_debug', {'message': message});
}

class _NavigationRouteObserver extends NavigatorObserver {
  String _label(Route<dynamic>? route) {
    if (route == null) return 'none';
    return route.settings.name ?? route.runtimeType.toString();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    NavigationTrace.record('navigation_route_pushed', {
      'route': _label(route),
      'routeType': route.runtimeType.toString(),
      'previousRoute': _label(previousRoute),
    });
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    NavigationTrace.record('navigation_route_popped', {
      'route': _label(route),
      'routeType': route.runtimeType.toString(),
      'previousRoute': _label(previousRoute),
      'isActive': route.isActive,
      'isCurrent': route.isCurrent,
    });
    navigationBackGate.reserveAfterRoutePop(
      route: _label(route),
      routeType: route.runtimeType.toString(),
      previousRoute: _label(previousRoute),
    );
  }
}

class _ResumeSnapshotNavigatorObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    final name = route.settings.name;
    if (name != '/' && name != '/study') {
      unawaited(deleteResumeSnapshot());
    }
  }
}

bool shuffleNewStudyQueues = true;

List<T> shuffledStudyQueue<T>(Iterable<T> items, {Random? random}) =>
    List<T>.of(items)..shuffle(random);

List<T> shuffledNextRound<T>(Iterable<T> items, T? previousLast,
    {Random? random}) {
  final shuffled = shuffledStudyQueue(items, random: random);
  if (shuffled.length <= 1 ||
      previousLast == null ||
      shuffled.first != previousLast) {
    return shuffled;
  }
  final source = random ?? Random();
  final replacement = 1 + source.nextInt(shuffled.length - 1);
  final first = shuffled.first;
  shuffled[0] = shuffled[replacement];
  shuffled[replacement] = first;
  return shuffled;
}

double _lerpDouble(num start, num end, double progress) =>
    start + (end - start) * progress.clamp(0.0, 1.0);

int reviewReinsertIndex(int remainingCards, {int? freshCards, Random? random}) {
  if (remainingCards <= 0) return 0;
  // Wrong cards return after a useful run of new cards. The fresh-card count
  // keeps a JLPT round spacious early on and naturally shortens it near the end.
  final fresh = (freshCards ?? remainingCards).clamp(0, remainingCards);
  final minimumGap = fresh >= 18
      ? min(12, remainingCards)
      : fresh >= 8
          ? min(8, remainingCards)
          : min(4, remainingCards);
  final maximumGap = fresh >= 18
      ? min(18, remainingCards)
      : fresh >= 8
          ? min(13, remainingCards)
          : min(7, remainingCards);
  return minimumGap + (random ?? Random()).nextInt(maximumGap - minimumGap + 1);
}

String? japaneseFontFamily(VocaStore store) => switch (store.japaneseFont) {
      'notoSerifJP' => 'NotoSerifJP',
      'sourceHanSerifJP' => 'SourceHanSerifJP',
      _ => null,
    };

FontWeight fontWeightFromValue(int value) => switch (value) {
      <= 400 => FontWeight.w400,
      500 => FontWeight.w500,
      600 => FontWeight.w600,
      _ => FontWeight.w700,
    };

bool isHanCharacter(String text) =>
    RegExp(r'^[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]$').hasMatch(text);

bool isBookCompleted(VocaStore store, WordBook book) {
  final count = store.sessionCount(book);
  return count > 0 && store.completedCount(book) == count;
}

var firebaseReady = false;
Future<void>? _googleSignInInitFuture;
const _googleServerClientId =
    '551902347979-55n8b79u8nrs647b8lgo5vl2lsiq0iet.apps.googleusercontent.com';

Future<void> ensureGoogleSignInInitialized() {
  return _googleSignInInitFuture ??= GoogleSignIn.instance.initialize(
    serverClientId: _googleServerClientId,
  );
}

Future<bool> initializeFirebase() async {
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
    firebaseReady = true;
  } catch (_) {
    firebaseReady = false;
  }
  return firebaseReady;
}

Future<void> captureResumeSnapshot(String target) async {
  try {
    await resumeSnapshotChannel
        .invokeMethod<void>('capture', {'target': target});
  } on Exception {
    // Snapshot capture is opportunistic and must never interrupt navigation.
  }
}

int _resumeSnapshotGeneration = 0;
void scheduleResumeSnapshotCapture(String target) {
  final generation = ++_resumeSnapshotGeneration;
  void afterFrame(Duration _) {
    if (generation != _resumeSnapshotGeneration) return;
    if (SchedulerBinding.instance.transientCallbackCount > 0) {
      WidgetsBinding.instance.addPostFrameCallback(afterFrame);
      return;
    }
    unawaited(captureResumeSnapshot(target));
  }

  WidgetsBinding.instance.addPostFrameCallback(afterFrame);
}

Future<void> deleteResumeSnapshot() async {
  _resumeSnapshotGeneration++;
  try {
    await resumeSnapshotChannel.invokeMethod<void>('delete');
  } on Exception {
    // The cache may already be absent.
  }
}

Future<void> cancelResumeSnapshotCapture() async {
  _resumeSnapshotGeneration++;
  try {
    await resumeSnapshotChannel.invokeMethod<void>('cancelCapture');
  } on Exception {
    // Other platforms do not install the Android snapshot channel.
  }
}

Future<void> notifyRestorationReady() async {
  try {
    await resumeSnapshotChannel.invokeMethod<void>('restorationReady');
  } on Exception {
    // Non-Android platforms do not install the snapshot channel.
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final firebaseInitialization = initializeFirebase();
  runApp(VocaFlowApp(firebaseInitialization: firebaseInitialization));
}

@visibleForTesting
Future<bool> waitForStartupSync(
  Future<bool> sync, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  try {
    return await sync.timeout(timeout);
  } on TimeoutException {
    return false;
  }
}

class VocaFlowApp extends StatefulWidget {
  const VocaFlowApp({
    super.key,
    this.firebaseInitialization,
    this.acquireWebWriter,
  });

  final Future<bool>? firebaseInitialization;
  @visibleForTesting
  final Future<void> Function()? acquireWebWriter;

  @override
  State<VocaFlowApp> createState() => _VocaFlowAppState();
}

class _VocaFlowAppState extends State<VocaFlowApp> {
  VocaStore? store;
  AutoBackupCoordinator? autoBackup;
  final autoBackupNotifier = ValueNotifier<AutoBackupCoordinator?>(null);
  final navigatorKey = GlobalKey<NavigatorState>();
  ActiveStudy? initialStudy;
  Object? startupError;
  var startupMessage = '저장된 학습 정보 여는 중…';
  var restorationNotified = false;
  var startupSyncReady = false;
  var cloudSetupStarted = false;
  var openedBeforeCloudSync = false;
  final Stopwatch _startupClock = Stopwatch();
  final Map<String, int> _startupPhasesMs = {};
  final List<int> _startupBuildUs = [];
  final List<int> _startupRasterUs = [];
  final List<int> _startupFrameSpanUs = [];
  final List<int> _startupVsyncGapUs = [];
  int? _lastStartupVsyncUs;
  bool _startupTimingsAttached = false;
  bool _startupSummaryRecorded = false;

  @override
  void initState() {
    super.initState();
    navigationDiagnosticChannel
        .setMethodCallHandler(_handleNavigationDiagnostic);
    _startLocalLoad();
  }

  void _startLocalLoad() {
    _startupClock
      ..reset()
      ..start();
    _startupPhasesMs.clear();
    _startupBuildUs.clear();
    _startupRasterUs.clear();
    _startupFrameSpanUs.clear();
    _startupVsyncGapUs.clear();
    _lastStartupVsyncUs = null;
    _startupSummaryRecorded = false;
    if (!_startupTimingsAttached) {
      SchedulerBinding.instance.addTimingsCallback(_collectStartupFrameTimings);
      _startupTimingsAttached = true;
    }
    unawaited(_loadLocalState().catchError((Object error, StackTrace stack) {
      debugPrint('VOCASTARTUP local load failed: $error\n$stack');
      // A failed web-writer acquisition must be a true no-op. NavigationTrace
      // may still be bound to a previous app instance in tests or embedded
      // hosts; writing through that stale tracker would mutate shared storage
      // before this instance owns the local store.
      if (store != null) {
        _recordStartupDiagnostic('startup_local_load_failed', data: {
          'elapsedMs': _startupClock.elapsedMilliseconds,
          'phasesMs': Map<String, int>.of(_startupPhasesMs),
          'errorType': error.runtimeType.toString(),
        });
      }
      _detachStartupFrameTimings();
      if (!mounted) return;
      setState(() {
        startupError = error;
        startupSyncReady = true;
      });
    }));
  }

  Future<T> _measureStartupPhase<T>(
      String name, Future<T> Function() operation) async {
    final watch = Stopwatch()..start();
    try {
      return await operation();
    } finally {
      _startupPhasesMs[name] = watch.elapsedMilliseconds;
    }
  }

  void _collectStartupFrameTimings(List<FrameTiming> timings) {
    if (startupSyncReady) return;
    // Bound memory even if remote startup recovery takes a long time. Frame
    // timings are diagnostic only and never enter the learning sync payload.
    for (final timing in timings) {
      if (_startupFrameSpanUs.length >= 2400) break;
      final vsyncUs = timing.timestampInMicroseconds(FramePhase.vsyncStart);
      final previousVsyncUs = _lastStartupVsyncUs;
      if (previousVsyncUs != null && vsyncUs > previousVsyncUs) {
        _startupVsyncGapUs.add(vsyncUs - previousVsyncUs);
      }
      _lastStartupVsyncUs = vsyncUs;
      _startupBuildUs.add(timing.buildDuration.inMicroseconds);
      _startupRasterUs.add(timing.rasterDuration.inMicroseconds);
      _startupFrameSpanUs.add(timing.totalSpan.inMicroseconds);
    }
  }

  int? _percentileMs(List<int> values, double percentile) {
    if (values.isEmpty) return null;
    final sorted = List<int>.of(values)..sort();
    final index = ((sorted.length - 1) * percentile).ceil();
    return (sorted[index] / 1000).round();
  }

  void _detachStartupFrameTimings() {
    if (!_startupTimingsAttached) return;
    SchedulerBinding.instance
        .removeTimingsCallback(_collectStartupFrameTimings);
    _startupTimingsAttached = false;
  }

  void _recordStartupPerformanceSummary() {
    if (_startupSummaryRecorded) return;
    _startupSummaryRecorded = true;
    _detachStartupFrameTimings();
    final frameBudget120HzUs = FrameMetricsWindow.frameBudget120HzUs;
    final frameBudgetUs = 16667;
    _recordStartupDiagnostic('startup_performance_summary', data: {
      'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
      'totalToInteractiveMs': _startupClock.elapsedMilliseconds,
      'phasesMs': Map<String, int>.of(_startupPhasesMs),
      'loadWarnings': store?.startupLoadWarnings ?? const [],
      'spinnerFrames': _startupFrameSpanUs.length,
      'framesOver8ms': _startupFrameSpanUs
          .where((value) => value > frameBudget120HzUs)
          .length,
      'framesOver16ms':
          _startupFrameSpanUs.where((value) => value > frameBudgetUs).length,
      'framesOver32ms': _startupFrameSpanUs
          .where((value) => value > frameBudgetUs * 2)
          .length,
      'vsyncGapsOver50ms':
          _startupVsyncGapUs.where((value) => value > 50000).length,
      'vsyncGapsOver100ms':
          _startupVsyncGapUs.where((value) => value > 100000).length,
      'buildP95Ms': _percentileMs(_startupBuildUs, .95),
      'rasterP95Ms': _percentileMs(_startupRasterUs, .95),
      'frameSpanP95Ms': _percentileMs(_startupFrameSpanUs, .95),
      'frameGapP95Ms': _percentileMs(_startupVsyncGapUs, .95),
      'frameGapMaxMs': _percentileMs(_startupVsyncGapUs, 1),
    });
  }

  void _retryLocalLoad() {
    setState(() {
      startupError = null;
      startupSyncReady = false;
      startupMessage = '저장된 학습 정보 여는 중…';
    });
    _startLocalLoad();
  }

  Future<bool> _handleNavigationDiagnostic(MethodCall call) async {
    if (call.method != 'event') return false;
    final data = Map<String, Object?>.from(call.arguments as Map? ?? const {});
    NavigationTrace.record('navigation_android_input', data);
    return true;
  }

  Future<void> _loadLocalState() async {
    // Acquire before loading ANY shared cache or starting sync. Two web tabs
    // otherwise use stale whole-journal snapshots and the same replica ID.
    await _measureStartupPhase(
        'webWriterGuard', () => (widget.acquireWebWriter ?? ensureWebWriter)());
    // Measurement builds must preserve the old install before loading or
    // migrating any learning preferences. Failure uses the startup retry UI.
    await _measureStartupPhase(
        'performanceRecovery', PerformanceProbe.instance.prepareRecovery);
    // The old XML can exceed 80MB. Move it natively before the plugin turns
    // it into Dart strings, then clean up any small remaining legacy values.
    await _measureStartupPhase(
        'largeStoreMigration', prepareLargeLocalStoreMigration);
    await _measureStartupPhase('legacyMigration', () async {
      await migrateLegacyLargeLocalValues(
          await SharedPreferences.getInstance());
    });
    final localState = _measureStartupPhase('storeLoad', VocaStore.load);
    if (kReleaseMode) {
      await Future<void>.delayed(flutterSplashMinimumDuration);
    }
    final value = await localState;
    _startupPhasesMs['localStateReady'] = _startupClock.elapsedMilliseconds;
    for (final entry in value.startupLoadPhaseMs.entries) {
      _startupPhasesMs['store.${entry.key}'] = entry.value;
    }
    if (PerformanceProbe.supported) {
      PerformanceProbe.instance.stateProvider = () => value.performanceState;
    }
    NavigationTrace.bind(value.cloudChanges);
    var active = value.activeStudy;
    if (active != null &&
        value.resolveActiveWords(active).length != active.queueIds.length) {
      active = null;
    }
    if (!mounted) return;
    setState(() {
      store = value;
      initialStudy = active;
      startupMessage = '클라우드 학습 기록 확인 중…';
    });
    final firebaseInitialization =
        widget.firebaseInitialization ?? Future<bool>.value(firebaseReady);
    // Firebase initialization may be slow or temporarily unavailable. Keep
    // the native first screen responsive too: let the locally loaded store
    // open after a short deadline, then attach the cloud coordinator when the
    // same initialization future eventually succeeds. This does not cancel
    // or skip the merge; it only moves it behind the usable local screen.
    final firebaseReadyBeforeDeadline = await _measureStartupPhase(
      'firebaseReadyWait',
      () => waitForStartupSync(
        firebaseInitialization,
        timeout: const Duration(seconds: 2),
      ),
    );
    if (!mounted) return;
    if (!firebaseReadyBeforeDeadline) {
      // Treat a cached study opened before auth/cloud setup exactly like one
      // opened before the cloud merge. A late remote session must not replace
      // the card currently in front of the learner without their choice.
      openedBeforeCloudSync = initialStudy != null;
      await _finishStartupSync();
      _recordStartupDiagnostic('startup_firebase_deferred', data: {
        'timeoutSeconds': 2,
        'platform': kIsWeb ? 'web' : 'native',
      });
      // Future.timeout does not cancel its source. Cloud sync can still start
      // once Firebase recovers, including after the learner has opened a
      // cached session and made additional local decisions.
      unawaited(firebaseInitialization.then((lateReady) async {
        if (lateReady) await _startCloudSync(value);
      }).catchError((Object _) {}));
      return;
    }
    await _startCloudSync(value);
  }

  Future<void> _startCloudSync(VocaStore value) async {
    if (!mounted || cloudSetupStarted) return;
    cloudSetupStarted = true;
    final coordinator = AutoBackupCoordinator(
      store: value,
      onChanged: () {
        if (mounted) setState(() {});
      },
    );
    final startupSyncUid = coordinator.enabled && coordinator.initialized
        ? coordinator.user?.uid
        : null;
    coordinator.start(initialMergeHandledByCallerForUid: startupSyncUid);
    autoBackup = coordinator;
    autoBackupNotifier.value = coordinator;
    await _mergeCloudBackup(coordinator);
  }

  Future<void> _mergeCloudBackup(AutoBackupCoordinator coordinator) async {
    if (!coordinator.enabled || !coordinator.initialized) {
      await _finishStartupSync();
      return;
    }
    final account = coordinator.user?.uid;
    Map<String, Object?> localFallbackState() {
      final hasDurableCache = store?.hasDurableLearningCache == true;
      final accountMatches = account != null &&
          store?.localLearningCacheBelongsTo(account) == true;
      final allowed =
          account != null && store?.canOpenCachedAppFor(account) == true;
      final blockedReason = account == null
          ? 'cloud_account_not_ready'
          : !accountMatches
              ? 'local_account_mismatch'
              : !hasDurableCache
                  ? 'local_learning_cache_incomplete'
                  : null;
      return {
        'allowed': allowed,
        'blockedReason': blockedReason,
        'hasDurableLearningCache': hasDurableCache,
        'localCacheMatchesCloudAccount': accountMatches,
        'hasValidLocalStudy': initialStudy != null,
      };
    }

    _recordStartupDiagnostic('startup_local_fallback_check',
        data: localFallbackState());
    var fallbackBlockRecorded = false;
    void openCachedApp() {
      if (!mounted || startupSyncReady) return;
      if (account == null || coordinator.user?.uid != account) {
        if (!fallbackBlockRecorded) {
          fallbackBlockRecorded = true;
          _recordStartupDiagnostic('startup_local_fallback_blocked', data: {
            'reason': account == null
                ? 'cloud_account_not_ready'
                : 'cloud_account_changed',
            ...localFallbackState(),
          });
        }
        return;
      }
      final fallbackState = localFallbackState();
      if (fallbackState['allowed'] != true) {
        if (!fallbackBlockRecorded) {
          fallbackBlockRecorded = true;
          _recordStartupDiagnostic('startup_local_fallback_blocked', data: {
            ...fallbackState,
            'reason': fallbackState['blockedReason'] ?? 'unknown',
          });
        }
        return;
      }
      final cachedStudy = initialStudy;
      openedBeforeCloudSync = cachedStudy != null;
      _recordStartupDiagnostic('startup_opened_cached_app', data: {
        'hasCachedStudy': cachedStudy != null,
      });
      unawaited(_finishStartupSync());
    }

    final cloudSyncWatch = Stopwatch()..start();
    // Give a fast cloud check a short chance to finish, then let a complete
    // cache for this exact account open the UI while cloud reconciliation
    // continues in the background. This changes only perceived startup wait;
    // it does not mark cloud state verified or weaken the cache/account gate.
    final cachedDeadline =
        Timer(const Duration(milliseconds: 500), openCachedApp);
    try {
      _recordStartupDiagnostic('startup_sync_started');
      final operation = coordinator.mergeFromCloud(
        uploadMerged: false,
        reason: '앱 시작',
        prefetchLearningHeads: true,
        onCachedLearningVerified: initialStudy == null
            ? null
            : () async {
                final active = store?.activeStudy;
                if (active == null) return;
                _recordStartupDiagnostic('startup_cached_learning_verified');
                await _finishStartupSync();
              },
      );
      final succeeded =
          kIsWeb ? await waitForStartupSync(operation) : await operation;
      if (!succeeded) openCachedApp();
      _recordStartupDiagnostic(
        succeeded ? 'startup_sync_succeeded' : 'startup_sync_incomplete',
        data: {
          if (kIsWeb && !succeeded) 'webTimeoutSeconds': 15,
        },
      );
    } catch (error) {
      openCachedApp();
      _recordStartupDiagnostic('startup_sync_failed', data: {
        'error': error.toString(),
      });
    } finally {
      cachedDeadline.cancel();
      _startupPhasesMs['cloudMergeUntilSettled'] =
          cloudSyncWatch.elapsedMilliseconds;
      _recordStartupDiagnostic('startup_cloud_merge_timing', data: {
        'elapsedMs': cloudSyncWatch.elapsedMilliseconds,
        'interactiveAlready': startupSyncReady,
        'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
      });
      await _finishStartupSync();
    }
  }

  void _recordStartupDiagnostic(String event,
      {Map<String, Object?> data = const {}}) {
    final tracker = store?.cloudChanges;
    if (tracker == null) return;
    // Diagnostics are evidence, not startup work. In particular, a browser
    // whose localStorage is full or slow must not remain on the splash screen
    // while a best-effort journal write is pending.
    unawaited(tracker
        .recordDiagnostic(event, data: data)
        .timeout(const Duration(seconds: 2))
        .catchError((Object _) {}));
  }

  Future<void> _finishStartupSync() async {
    if (!mounted || startupSyncReady) return;
    final value = store;
    final active = value?.activeStudy;
    setState(() {
      initialStudy = value != null &&
              active != null &&
              value.resolveActiveWords(active).length == active.queueIds.length
          ? active
          : null;
      startupSyncReady = true;
    });
    _recordStartupPerformanceSummary();
    if (restorationNotified) return;
    restorationNotified = true;
    await _completeInitialRestoration();
  }

  Future<void> _completeInitialRestoration() async {
    await notifyRestorationReady();
    if (!mounted || store == null) return;
    final target =
        initialStudy == null ? 'main:${store!.lastMainTab}' : 'study';
    await captureResumeSnapshot(target);
  }

  @override
  void dispose() {
    _detachStartupFrameTimings();
    autoBackup?.dispose();
    autoBackupNotifier.dispose();
    super.dispose();
  }

  ThemeData get theme {
    final base = ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: sea,
        primary: sea,
        secondary: coral,
        surface: Colors.white,
      ),
      scaffoldBackgroundColor: mist,
      fontFamily: 'Nunito',
      cardTheme: const CardThemeData(
        elevation: 0,
        color: Colors.white,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(16)),
          side: BorderSide(color: Color(0x14000000)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide.none,
        ),
      ),
    );
    final japaneseFamily = store == null ? null : japaneseFontFamily(store!);
    final fallback = japaneseFamily == null ? null : [japaneseFamily];
    return base.copyWith(
      textTheme: base.textTheme.apply(fontFamilyFallback: fallback),
      primaryTextTheme:
          base.primaryTextTheme.apply(fontFamilyFallback: fallback),
    );
  }

  @override
  Widget build(BuildContext context) {
    final loadedStore = store;
    if (startupError != null) {
      return MaterialApp(
        key: const ValueKey('startup-error-app'),
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: _StartupFailureScreen(
          onRetry: _retryLocalLoad,
          writerError: startupError is WebWriterUnavailable
              ? startupError as WebWriterUnavailable
              : null,
        ),
      );
    }
    if (loadedStore == null || !startupSyncReady) {
      return MaterialApp(
        key: const ValueKey('startup-sync-app'),
        debugShowCheckedModeBanner: false,
        theme: theme,
        home: _StartupSyncScreen(message: startupMessage),
      );
    }
    return MaterialApp(
      key: const ValueKey('ready-app'),
      navigatorKey: navigatorKey,
      debugShowCheckedModeBanner: false,
      title: 'VocaFlow',
      theme: theme,
      builder: (context, child) {
        final content = child ?? const SizedBox.shrink();
        return kIsWeb
            ? _MouseBackForwardScope(
                navigatorKey: navigatorKey,
                child: content,
              )
            : content;
      },
      navigatorObservers: [
        resumeSnapshotNavigatorObserver,
        resumeRouteObserver,
        navigationRouteObserver,
      ],
      initialRoute: initialStudy == null ? '/' : '/study',
      onGenerateRoute: (settings) {
        if (settings.name == '/study' && initialStudy != null) {
          return MaterialPageRoute(
            settings: settings,
            builder: (_) => CardStudyPage(
              store: loadedStore,
              resume: initialStudy!,
              preserveOpenStudy: openedBeforeCloudSync,
            ),
          );
        }
        return MaterialPageRoute(
            settings: settings.name == '/'
                ? settings
                : const RouteSettings(name: '/'),
            builder: (_) => MainShell(
                  store: loadedStore,
                  autoBackup: autoBackupNotifier,
                  onChanged: () => setState(() {}),
                ));
      },
    );
  }
}

class _MouseBackForwardScope extends StatefulWidget {
  const _MouseBackForwardScope({
    required this.navigatorKey,
    required this.child,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  State<_MouseBackForwardScope> createState() => _MouseBackForwardScopeState();
}

class _MouseBackForwardScopeState extends State<_MouseBackForwardScope> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'app-mouse-navigation');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _goBack() async {
    if (!navigationBackGate.accept('app_keyboard_back')) return;
    await widget.navigatorKey.currentState?.maybePop();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // Backspace is always text editing. It must never become app navigation,
    // including with a physical keyboard or a phone-mirroring keyboard.
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.browserBack ||
        event.logicalKey == LogicalKeyboardKey.goBack ||
        (event.logicalKey == LogicalKeyboardKey.arrowLeft &&
            HardwareKeyboard.instance.isAltPressed)) {
      _goBack();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) => Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _handleKeyEvent,
        child: widget.child,
      );
}

class _StartupSyncScreen extends StatelessWidget {
  const _StartupSyncScreen({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(color: sea),
          const SizedBox(height: 18),
          Text(message, style: const TextStyle(fontWeight: FontWeight.w700)),
        ]),
      ),
    );
  }
}

class _StartupFailureScreen extends StatelessWidget {
  const _StartupFailureScreen({required this.onRetry, this.writerError});

  final VoidCallback onRetry;
  final WebWriterUnavailable? writerError;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.cloud_off_rounded, color: coral, size: 42),
            const SizedBox(height: 16),
            Text(
              writerError?.title ?? '시작 정보를 불러오지 못했습니다.',
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 18),
            ),
            const SizedBox(height: 8),
            Text(
              writerError?.detail ?? '저장된 데이터는 삭제되지 않았습니다. 잠시 후 다시 시도해 주세요.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const ValueKey('retry-startup'),
              style: const ButtonStyle(splashFactory: InkRipple.splashFactory),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('다시 시도'),
            ),
          ]),
        ),
      ),
    );
  }
}

class MainShell extends StatefulWidget {
  const MainShell({
    super.key,
    required this.store,
    required this.onChanged,
    required this.autoBackup,
  });
  final VocaStore store;
  final VoidCallback onChanged;
  final ValueNotifier<AutoBackupCoordinator?> autoBackup;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> with RouteAware {
  late var index = widget.store.lastMainTab;
  ModalRoute<dynamic>? _route;

  @override
  void initState() {
    super.initState();
    widget.autoBackup.addListener(_autoBackupChanged);
    scheduleResumeSnapshotCapture('main:$index');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route == _route) return;
    if (_route != null) resumeRouteObserver.unsubscribe(this);
    _route = route;
    if (route != null) resumeRouteObserver.subscribe(this, route);
  }

  @override
  void didPopNext() {
    scheduleResumeSnapshotCapture('main:$index');
  }

  void _autoBackupChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    resumeRouteObserver.unsubscribe(this);
    widget.autoBackup.removeListener(_autoBackupChanged);
    super.dispose();
  }

  void refresh() {
    setState(() {});
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      HomePage(store: widget.store, refresh: refresh),
      DictionaryPage(store: widget.store, refresh: refresh),
      BooksPage(store: widget.store, refresh: refresh),
      SettingsPage(
          store: widget.store,
          refresh: refresh,
          autoBackup: widget.autoBackup.value),
    ];
    return Scaffold(
      body: SafeArea(child: IndexedStack(index: index, children: pages)),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: index,
        type: BottomNavigationBarType.fixed,
        showSelectedLabels: true,
        showUnselectedLabels: true,
        onTap: (value) {
          setState(() => index = value);
          unawaited(widget.store.setLastMainTab(value));
          scheduleResumeSnapshotCapture('main:$value');
        },
        backgroundColor: Colors.white,
        elevation: 0,
        selectedItemColor: sea,
        unselectedItemColor: const Color(0xFF8E8E93),
        selectedFontSize: 12,
        unselectedFontSize: 12,
        selectedLabelStyle: const TextStyle(fontWeight: FontWeight.w700),
        unselectedLabelStyle: const TextStyle(fontWeight: FontWeight.w600),
        items: const [
          BottomNavigationBarItem(
              icon: Icon(Icons.local_fire_department_outlined, size: 21),
              activeIcon: Icon(Icons.local_fire_department, size: 21),
              label: '학습'),
          BottomNavigationBarItem(
              icon: Icon(Icons.search_outlined, size: 21),
              activeIcon: Icon(Icons.search, size: 21),
              label: '검색'),
          BottomNavigationBarItem(
              icon: Icon(Icons.menu_book_outlined, size: 21),
              activeIcon: Icon(Icons.menu_book, size: 21),
              label: '단어장'),
          BottomNavigationBarItem(
              icon: Icon(Icons.settings_outlined, size: 21),
              activeIcon: Icon(Icons.settings, size: 21),
              label: '설정'),
        ],
      ),
    );
  }
}

class LegacyHomePage extends StatefulWidget {
  const LegacyHomePage({super.key, required this.store, required this.refresh});
  final VocaStore store;
  final VoidCallback refresh;

  @override
  State<LegacyHomePage> createState() => _HomePageState();
}

// Route pushes are not automatically coalesced. Keep the gate until the
// opened route is popped, including any confirmation dialog before it.
class _StudyLaunchGate {
  bool _busy = false;

  Future<void> run(Future<void> Function() launch) async {
    if (_busy) return;
    _busy = true;
    debugPrint('VocaPerf studyLaunch requested');
    NavigationTrace.record('study_launch_requested');
    try {
      await launch();
    } finally {
      _busy = false;
    }
  }
}

class _HomePageState extends State<LegacyHomePage> {
  late String selectedBookId = widget.store.quickBook.id;
  final selectedSessions = <int>{};
  final _studyLaunchGate = _StudyLaunchGate();

  WordBook get book => widget.store.books.firstWhere(
        (item) => item.id == selectedBookId,
        orElse: () => widget.store.books.first,
      );

  @override
  Widget build(BuildContext context) {
    final sessions = book.sessions(widget.store.sessionSize);
    final memorized =
        book.words.where((word) => word.state == StudyState.memorized).length;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    Text('VOCAFLOW',
                        style: TextStyle(
                            color: sea,
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 2)),
                    SizedBox(height: 3),
                    Text('오늘도 단어 정복',
                        style: TextStyle(
                            color: ink,
                            fontSize: 24,
                            fontWeight: FontWeight.w800)),
                  ])),
              _CircleStat(value: '${widget.store.streak}', label: '일 연속'),
            ]),
            const SizedBox(height: 14),
            SizedBox(
              height: 36,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: widget.store.books.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, index) {
                  final item = widget.store.books[index];
                  final selected = item.id == selectedBookId;
                  return ChoiceChip(
                    selected: selected,
                    label: Text(item.name),
                    onSelected: (_) async {
                      await widget.store.selectQuickBook(item.id);
                      setState(() {
                        selectedBookId = item.id;
                        selectedSessions.clear();
                      });
                      widget.refresh();
                    },
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            Card(
                child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(book.name,
                          style: const TextStyle(fontWeight: FontWeight.w700)),
                      Text(
                          '${book.words.isEmpty ? 0 : (memorized / book.words.length * 100).round()}%',
                          style: const TextStyle(
                              color: sea, fontWeight: FontWeight.w800)),
                    ]),
                const SizedBox(height: 9),
                LinearProgressIndicator(
                    value:
                        book.words.isEmpty ? 0 : memorized / book.words.length,
                    borderRadius: BorderRadius.circular(99)),
                const SizedBox(height: 5),
                Align(
                    alignment: Alignment.centerLeft,
                    child: Text('$memorized/${book.words.length} 외움',
                        style: const TextStyle(
                            color: Colors.black45, fontSize: 12))),
              ]),
            )),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
          child:
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            const Text('세션 선택',
                style: TextStyle(
                    color: Colors.black54, fontWeight: FontWeight.w700)),
            if (selectedSessions.isNotEmpty)
              Text('${selectedSessions.length}개 선택됨',
                  style:
                      const TextStyle(color: sea, fontWeight: FontWeight.w700)),
          ]),
        ),
        Expanded(
          child: sessions.isEmpty
              ? const Center(child: Text('단어장에서 CSV를 가져와 주세요.'))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                  itemCount: sessions.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, index) {
                    final session = sessions[index];
                    final selected = selectedSessions.contains(index);
                    return Card(
                      color: selected ? sea : Colors.white,
                      child: ListTile(
                        onTap: () => setState(() => selected
                            ? selectedSessions.remove(index)
                            : selectedSessions.add(index)),
                        leading: CircleAvatar(
                          backgroundColor: selected
                              ? Colors.white24
                              : const Color(0xFFE5E5EA),
                          foregroundColor: selected
                              ? Colors.white
                              : (session.isCompleted ? sea : Colors.black45),
                          child: Icon(session.isCompleted
                              ? Icons.check
                              : Icons.school_outlined),
                        ),
                        title: Text(session.label,
                            style: TextStyle(
                                color: selected ? Colors.white : ink,
                                fontWeight: FontWeight.w700)),
                        subtitle: Text(
                            '${session.memorizedCount}/${session.words.length} 단어',
                            style: TextStyle(
                                color: selected
                                    ? Colors.white70
                                    : Colors.black45)),
                        trailing: selected
                            ? const Icon(Icons.check_circle,
                                color: Colors.white)
                            : null,
                      ),
                    );
                  },
                ),
        ),
        if (selectedSessions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
            child: Row(children: [
              Expanded(
                  child: OutlinedButton.icon(
                      onPressed: () => _openStudy(context, true),
                      icon: const Icon(Icons.keyboard_alt_outlined),
                      label: const Text('퀴즈'))),
              const SizedBox(width: 10),
              Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                      onPressed: () => _openStudy(context, false),
                      icon: const Icon(Icons.style),
                      label: Text(selectedSessions.length > 1
                          ? '${selectedSessions.length}개 세션 합쳐서 학습'
                          : '학습 시작하기'))),
            ]),
          ),
      ],
    );
  }

  Future<void> _openStudy(BuildContext context, bool quiz) async {
    await _studyLaunchGate.run(() => _openStudyOnce(context, quiz));
  }

  Future<void> _openStudyOnce(BuildContext context, bool quiz) async {
    final indexes = selectedSessions.toList()..sort();
    final sessions = book.sessions(widget.store.sessionSize);
    final words = indexes.expand((index) => sessions[index].words).toList();
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => quiz
          ? QuizPage(
              store: widget.store,
              words: words,
              bookId: book.id,
              sessionIndexes: indexes)
          : CardStudyPage(
              store: widget.store,
              words: words,
              bookId: book.id,
              sessionIndexes: indexes),
    ));
    if (!mounted) return;
    setState(selectedSessions.clear);
    widget.refresh();
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store, required this.refresh});

  final VocaStore store;
  final VoidCallback refresh;

  @override
  State<HomePage> createState() => _ReferenceHomePageState();
}

class _ReferenceHomePageState extends State<HomePage> {
  late String selectedBookId = widget.store.quickBook.id;
  final _studyLaunchGate = _StudyLaunchGate();
  final favoriteScrollController = ScrollController();
  final selectedSessions = <int>{};
  final expandedFavoriteIds = <String>{};
  final selectedFavoriteSessions = <String, Set<int>>{};
  var multiSessionSelectionMode = false;
  final homeHeaderCollapseProgress = ValueNotifier<double>(0);

  @override
  void initState() {
    super.initState();
    favoriteScrollController.addListener(_handleFavoriteScroll);
  }

  @override
  void dispose() {
    favoriteScrollController
      ..removeListener(_handleFavoriteScroll)
      ..dispose();
    homeHeaderCollapseProgress.dispose();
    super.dispose();
  }

  void _handleFavoriteScroll() {
    final progress = favoriteScrollController.hasClients
        ? (favoriteScrollController.offset / 72).clamp(0.0, 1.0).toDouble()
        : 0.0;
    if ((progress - homeHeaderCollapseProgress.value).abs() < .005) return;
    homeHeaderCollapseProgress.value = progress;
  }

  WordBook get book => widget.store.books.firstWhere(
        (item) => item.id == selectedBookId,
        orElse: () => widget.store.books.first,
      );

  int get selectedFavoriteSessionCount => selectedFavoriteSessions.values
      .fold<int>(0, (total, indexes) => total + indexes.length);

  int get selectedFavoriteWordCount {
    var total = 0;
    for (final entry in selectedFavoriteSessions.entries) {
      final selectedBook = widget.store.books
          .where((candidate) => candidate.id == entry.key)
          .firstOrNull;
      if (selectedBook == null) continue;
      final sessions = selectedBook.sessions(widget.store.sessionSize);
      total += entry.value
          .where((index) => index >= 0 && index < sessions.length)
          .fold<int>(0, (sum, index) => sum + sessions[index].words.length);
    }
    return total;
  }

  @override
  Widget build(BuildContext context) {
    final activeNext = widget.store.activeStudy;
    final resumeBook = widget.store.books
        .where((item) => item.id == activeNext?.bookId)
        .firstOrNull;
    final book = resumeBook ?? this.book;
    final memorized =
        book.words.where((word) => word.state == StudyState.memorized).length;
    final reviewWords =
        book.words.where((word) => word.state == StudyState.review).toList();
    final wrongWords = book.words.where((word) => word.wrongCount > 0).toList()
      ..sort((a, b) {
        final wrongCompare = b.wrongCount.compareTo(a.wrongCount);
        if (wrongCompare != 0) return wrongCompare;
        final aLast = a.lastWrongAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bLast = b.lastWrongAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return bLast.compareTo(aLast);
      });
    final favoriteBooks =
        widget.store.books.where((item) => item.isFavorite).toList();

    final cumulativeCourses = cumulativeStudyCourses(book.words.length);
    StudyCourse? suggestedCourse;
    for (final course in cumulativeCourses) {
      if (widget.store.coursePassesFor(book.id, course.start, course.end) ==
          0) {
        suggestedCourse = course;
        break;
      }
    }
    suggestedCourse ??=
        cumulativeCourses.isEmpty ? null : cumulativeCourses.last;
    final progressTotal = activeNext?.total ?? book.words.length;
    final progressCount = activeNext?.memorized ?? memorized;
    final progress = progressTotal == 0
        ? 0.0
        : (progressCount / progressTotal).clamp(0.0, 1.0);
    final progressPercent = (progress * 100).round();
    final canStudy = book.words.isNotEmpty;
    Future<void> openNextStudyOnce() async {
      if (activeNext != null) {
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) =>
              CardStudyPage(store: widget.store, resume: activeNext),
        ));
      } else if (suggestedCourse != null) {
        final selectedCourse = suggestedCourse;
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => CardStudyPage(
            store: widget.store,
            words: selectedCourse.wordsFrom(book),
            bookId: book.id,
            rangeStart: selectedCourse.start,
            rangeEnd: selectedCourse.end,
            sourceMode: selectedCourse.source.name,
            useSavedResume: false,
          ),
        ));
      }
      if (!mounted) return;
      setState(() {});
      widget.refresh();
    }

    Future<void> openNextStudy() async {
      await _studyLaunchGate.run(openNextStudyOnce);
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: _WeeklyStudyBar(store: widget.store)),
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
                color: const Color(0xFFFFF7ED),
                border: Border.all(color: const Color(0xFFFED7AA)),
                borderRadius: BorderRadius.circular(99)),
            child: Row(children: [
              const Icon(Icons.local_fire_department,
                  color: Color(0xFFFB923C), size: 14),
              const SizedBox(width: 3),
              Text('${widget.store.streak}일',
                  style: const TextStyle(
                      color: Color(0xFFF97316),
                      fontSize: 12,
                      fontWeight: FontWeight.w800)),
            ]),
          ),
        ]),
        ValueListenableBuilder<double>(
          key: const ValueKey('home-study-controls'),
          valueListenable: homeHeaderCollapseProgress,
          builder: (context, collapseProgress, _) => multiSessionSelectionMode
              ? Card(
                  child: SizedBox(
                    height: 48,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Row(children: [
                        const Icon(Icons.playlist_add_check,
                            color: sea, size: 19),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('세션 선택 중',
                                  style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF8E8E93))),
                              Text(book.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w800)),
                            ],
                          ),
                        ),
                        Text('$selectedFavoriteSessionCount개 선택',
                            style: const TextStyle(
                                color: sea,
                                fontSize: 12,
                                fontWeight: FontWeight.w800)),
                      ]),
                    ),
                  ),
                )
              : Column(children: [
                  SizedBox(height: _lerpDouble(12, 8, collapseProgress)),
                  _MorphingStudySummary(
                    key: const ValueKey('home-study-summary-morph'),
                    collapseProgress: collapseProgress,
                    bookName: activeNext != null && resumeBook == null
                        ? '여러 단어장'
                        : book.name,
                    progress: progress,
                    progressPercent: progressPercent,
                    progressLabel: '$progressCount/$progressTotal 외움',
                  ),
                  SizedBox(height: _lerpDouble(8, 6, collapseProgress)),
                  _HomeActionSegmentBar(
                    collapseProgress: collapseProgress,
                    items: [
                      _HomeActionItem(
                        key: const ValueKey('home-action-review'),
                        icon: Icons.history,
                        iconColor: const Color(0xFFFB923C),
                        label: '복습',
                        value: reviewWords.isEmpty
                            ? '없음'
                            : '${reviewWords.length}개',
                        onTap: reviewWords.isEmpty
                            ? null
                            : () => _openReview(context, reviewWords),
                      ),
                      _HomeActionItem(
                        key: const ValueKey('home-action-study'),
                        icon: Icons.play_circle_outline,
                        iconColor: sea,
                        label: activeNext != null ? '이어서 하기' : '학습',
                        value: activeNext != null
                            ? (activeNext.isRangeCourse
                                ? 'No.${activeNext.rangeStart}~${activeNext.rangeEnd}'
                                : '진행 중')
                            : suggestedCourse?.rangeLabel ?? 'No.-',
                        onTap: activeNext != null || canStudy
                            ? openNextStudy
                            : null,
                      ),
                      _HomeActionItem(
                        key: const ValueKey('home-action-wrong'),
                        icon: Icons.error_outline,
                        iconColor: coral,
                        label: '오답',
                        value:
                            wrongWords.isEmpty ? '없음' : '${wrongWords.length}개',
                        onTap: wrongWords.isEmpty
                            ? null
                            : () => _studyLaunchGate.run(() async {
                                  await Navigator.of(context)
                                      .push(MaterialPageRoute(
                                    builder: (_) => CardStudyPage(
                                      store: widget.store,
                                      words: wrongWords,
                                      bookId: book.id,
                                    ),
                                  ));
                                  if (!mounted) return;
                                  setState(() {});
                                  widget.refresh();
                                }),
                      ),
                    ],
                  ),
                ]),
        ),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          height: 38,
          child: OutlinedButton.icon(
            key: const ValueKey('multi-session-study'),
            onPressed: favoriteBooks.any((item) => item.words.isNotEmpty)
                ? toggleMultiSessionSelection
                : null,
            icon: const Icon(Icons.playlist_add_check, size: 19),
            label:
                Text(multiSessionSelectionMode ? '여러 세션 선택 취소' : '여러 세션 골라 학습'),
            style: OutlinedButton.styleFrom(
              foregroundColor: ink,
              side: const BorderSide(color: Color(0xFFDADCE0)),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14)),
            ),
          ),
        ),
        const SizedBox(height: 8),
        const Text('즐겨찾기 단어장',
            style: TextStyle(
                color: Color(0xFF8E8E93),
                fontSize: 12,
                fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Expanded(
          child: favoriteBooks.isEmpty
              ? const Center(
                  child: Text(
                    '즐겨찾기한 단어장이 없습니다.\n단어장 탭에서 별표를 눌러 추가해 주세요.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF8E8E93), height: 1.5),
                  ),
                )
              : ListView.separated(
                  key: const ValueKey('favorite-books-list'),
                  controller: favoriteScrollController,
                  padding: EdgeInsets.zero,
                  itemCount: favoriteBooks.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 7),
                  itemBuilder: (_, index) {
                    final favorite = favoriteBooks[index];
                    final completedCount =
                        widget.store.completedCount(favorite);
                    final sessionCount = widget.store.sessionCount(favorite);
                    final memorizedWordCount = favorite.words
                        .where((word) => word.state == StudyState.memorized)
                        .length;
                    final expanded = expandedFavoriteIds.contains(favorite.id);
                    final favoriteSessions =
                        favorite.sessions(widget.store.sessionSize);
                    final favoriteCourses =
                        cumulativeStudyCourses(favorite.words.length);
                    final completedCourseCount = favoriteCourses
                        .where((course) =>
                            widget.store.coursePassesFor(
                                favorite.id, course.start, course.end) >
                            0)
                        .length;
                    return Card(
                      key: ValueKey('favorite-book-card-${favorite.id}'),
                      color: isBookCompleted(widget.store, favorite)
                          ? const Color(0xFFEDEDED)
                          : Colors.white,
                      child: Column(children: [
                        SizedBox(
                          height: 68,
                          child: ListTile(
                            dense: true,
                            onTap: () => setState(() => expanded
                                ? expandedFavoriteIds.remove(favorite.id)
                                : expandedFavoriteIds.add(favorite.id)),
                            leading: CircleAvatar(
                              radius: 16,
                              backgroundColor: const Color(0x1A34C759),
                              foregroundColor: sea,
                              child: const Icon(Icons.menu_book_outlined,
                                  size: 16),
                            ),
                            title: Text(favorite.name,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: ink,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w800)),
                            subtitle: Text(
                                multiSessionSelectionMode
                                    ? '$completedCount/$sessionCount 세션 완료 · $memorizedWordCount/${favorite.words.length}단어'
                                    : '$completedCourseCount/${favoriteCourses.length} 묶음세션 완료 · $memorizedWordCount/${favorite.words.length}단어',
                                style: const TextStyle(
                                    color: Color(0xFF8E8E93), fontSize: 12)),
                            trailing: IconButton(
                              key: ValueKey('favorite-sessions-${favorite.id}'),
                              tooltip: expanded ? '세션 접기' : '세션 펼치기',
                              onPressed: () => setState(() => expanded
                                  ? expandedFavoriteIds.remove(favorite.id)
                                  : expandedFavoriteIds.add(favorite.id)),
                              icon: AnimatedRotation(
                                turns: expanded ? .5 : 0,
                                duration: const Duration(milliseconds: 180),
                                child: const Icon(Icons.keyboard_arrow_down,
                                    color: Color(0xFF8E8E93), size: 20),
                              ),
                            ),
                          ),
                        ),
                        AnimatedSize(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeOutCubic,
                          alignment: Alignment.topCenter,
                          child: !expanded
                              ? const SizedBox.shrink()
                              : Column(children: [
                                  const Divider(height: 1),
                                  ...(multiSessionSelectionMode
                                      ? favoriteSessions
                                          .map((session) => Material(
                                                color: widget.store
                                                        .isSessionCompleted(
                                                            favorite.id,
                                                            session.index)
                                                    ? const Color(0xFFEDEDED)
                                                    : Colors.transparent,
                                                child: ListTile(
                                                  key: ValueKey(
                                                      'favorite-session-row-${favorite.id}-${session.index}'),
                                                  dense: true,
                                                  contentPadding:
                                                      const EdgeInsets.only(
                                                          left: 10, right: 14),
                                                  leading: Checkbox(
                                                    key: ValueKey(
                                                        'favorite-session-checkbox-${favorite.id}-${session.index}'),
                                                    value:
                                                        selectedFavoriteSessions[
                                                                    favorite.id]
                                                                ?.contains(session
                                                                    .index) ??
                                                            false,
                                                    onChanged: (_) =>
                                                        toggleFavoriteSession(
                                                            favorite, session),
                                                  ),
                                                  title: Text(session.label,
                                                      style: const TextStyle(
                                                          fontSize: 13,
                                                          fontWeight:
                                                              FontWeight.w700)),
                                                  subtitle:
                                                      _SessionProgressSubtitle(
                                                    store: widget.store,
                                                    book: favorite,
                                                    session: session,
                                                  ),
                                                  onTap: () =>
                                                      toggleFavoriteSession(
                                                          favorite, session),
                                                ),
                                              ))
                                          .toList()
                                      : favoriteCourses.map((course) {
                                          final words =
                                              course.wordsFrom(favorite);

                                          final active = widget.store
                                              .activeCourseForBook(favorite.id);
                                          final isCurrent = active
                                                      ?.rangeStart ==
                                                  course.start &&
                                              active?.rangeEnd == course.end;
                                          final recordedPasses = widget.store
                                              .coursePassesFor(favorite.id,
                                                  course.start, course.end);
                                          final passes = recordedPasses;
                                          final cumulativeMemorized = passes > 0
                                              ? words.length
                                              : isCurrent
                                                  ? active!.memorized
                                                      .clamp(0, active.total)
                                                  : 0;
                                          final currentDone = isCurrent
                                              ? (active!.memorized +
                                                      active.reviewed.length)
                                                  .clamp(0, active.total)
                                              : 0;
                                          return Material(
                                            color: isCurrent
                                                ? const Color(0xFFF0FDF4)
                                                : passes > 0
                                                    ? const Color(0xFFEDEDED)
                                                    : Colors.transparent,
                                            child: ListTile(
                                              key: ValueKey(
                                                  'favorite-${favorite.id}-course-${course.start}-${course.end}'),
                                              dense: true,
                                              contentPadding:
                                                  const EdgeInsets.only(
                                                      left: 58, right: 14),
                                              title: Row(children: [
                                                Expanded(
                                                  child: Text(
                                                    course.rangeLabel,
                                                    style: const TextStyle(
                                                        fontSize: 13,
                                                        fontWeight:
                                                            FontWeight.w700),
                                                  ),
                                                ),
                                                if (isCurrent)
                                                  const Text(
                                                    '진행중',
                                                    style: TextStyle(
                                                      color: sea,
                                                      fontSize: 11,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                    ),
                                                  ),
                                              ]),
                                              subtitle: Text(
                                                isCurrent
                                                    ? '이번 학습 $currentDone/${active!.total} · 누적 암기 $cumulativeMemorized/${words.length}'
                                                    : '총 ${words.length}개 · 누적 암기 $cumulativeMemorized/${words.length}${passes > 0 ? ' · $passes회독 완료' : ''}',
                                                style: const TextStyle(
                                                    color: Color(0xFF8E8E93),
                                                    fontSize: 12),
                                              ),
                                              trailing: Container(
                                                width: 30,
                                                height: 30,
                                                alignment: Alignment.center,
                                                decoration: const BoxDecoration(
                                                  color: Color(0x1A34C759),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: const Icon(
                                                    Icons.play_arrow_rounded,
                                                    color: sea,
                                                    size: 18),
                                              ),
                                              onTap: () => _openFavoriteCourse(
                                                  favorite, course),
                                            ),
                                          );
                                        }).toList()),
                                ]),
                        ),
                      ]),
                    );
                  },
                ),
        ),
        if (multiSessionSelectionMode)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton.icon(
                key: const ValueKey('start-multi-session-study'),
                onPressed: selectedFavoriteSessionCount == 0
                    ? null
                    : startSelectedFavoriteSessions,
                icon: const Icon(Icons.style, size: 19),
                label: Text(selectedFavoriteSessionCount == 0
                    ? '세션을 선택하세요'
                    : '$selectedFavoriteSessionCount개 세션 · $selectedFavoriteWordCount개 단어 학습'),
              ),
            ),
          ),
      ]),
    );
  }

  void toggleMultiSessionSelection() {
    setState(() {
      multiSessionSelectionMode = !multiSessionSelectionMode;
      selectedFavoriteSessions.clear();
      if (multiSessionSelectionMode) expandedFavoriteIds.clear();
    });
  }

  void toggleFavoriteSession(WordBook selectedBook, StudySession session) {
    setState(() {
      final indexes =
          selectedFavoriteSessions.putIfAbsent(selectedBook.id, () => <int>{});
      if (!indexes.add(session.index)) indexes.remove(session.index);
      if (indexes.isEmpty) selectedFavoriteSessions.remove(selectedBook.id);
    });
  }

  Future<void> startSelectedFavoriteSessions() async {
    final selections = selectedFavoriteSessions.map(
      (bookId, indexes) => MapEntry(bookId, indexes.toList()..sort()),
    );
    await _openSelections(context, selections);
    if (!mounted) return;
    setState(() {
      multiSessionSelectionMode = false;
      selectedFavoriteSessions.clear();
    });
  }

  Future<void> _openFavoriteCourse(
      WordBook favorite, StudyCourse course) async {
    await _studyLaunchGate.run(() => _openFavoriteCourseOnce(favorite, course));
  }

  Future<void> _openFavoriteCourseOnce(
      WordBook favorite, StudyCourse course) async {
    // The selected-book preference is not a prerequisite for this route: the
    // route carries its explicit book ID. Keep its durable write queued, but
    // do not make the first visible response wait behind old card writes.
    if (widget.store.quickBook.id != favorite.id) {
      unawaited(widget.store.selectQuickBook(favorite.id).catchError(
        (Object error, StackTrace stack) {
          NavigationTrace.record('study_quick_book_save_failed', {
            'bookId': favorite.id,
            'error': error.toString(),
          });
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('선택한 단어장 설정을 저장하지 못했어요. 다시 시도해 주세요.'),
            ));
          }
        },
      ));
    }
    if (!mounted) return;
    setState(() => selectedBookId = favorite.id);

    final active = widget.store.activeCourseForBook(favorite.id);
    final sameRange =
        active?.rangeStart == course.start && active?.rangeEnd == course.end;
    if (sameRange) {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => CardStudyPage(store: widget.store, resume: active),
      ));
      if (!mounted) return;
      setState(() {});
      widget.refresh();
      return;
    }

    final hasProgress = active != null &&
        (active.memorized > 0 ||
            active.reviewed.isNotEmpty ||
            active.queueIds.length < active.total);
    if (hasProgress) {
      final replace = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('현재 묶음세션을 바꿀까요?'),
          content: Text(
            '진행 중인 No.${active.rangeStart}~${active.rangeEnd} 대신 '
            '${course.rangeLabel} 학습을 시작합니다.\n\n'
            '이번 학습 진행만 초기화됩니다. 단어별 암기·복습·정답·오답 기록은 유지됩니다.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('교체'),
            ),
          ],
        ),
      );
      if (replace != true || !mounted) return;
    }

    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CardStudyPage(
        store: widget.store,
        words: course.wordsFrom(favorite),
        bookId: favorite.id,
        rangeStart: course.start,
        rangeEnd: course.end,
        sourceMode: course.source.name,
        useSavedResume: false,
      ),
    ));
    if (!mounted) return;
    setState(() {});
    widget.refresh();
  }

  Future<void> _openSelections(
      BuildContext context, Map<String, List<int>> selections) async {
    await _studyLaunchGate.run(() => _openSelectionsOnce(context, selections));
  }

  Future<void> _openSelectionsOnce(
      BuildContext context, Map<String, List<int>> selections) async {
    final words = <Word>[];
    for (final selection in selections.entries) {
      final selectedBook = widget.store.books
          .where((candidate) => candidate.id == selection.key)
          .firstOrNull;
      if (selectedBook == null) continue;
      final sessions = selectedBook.sessions(widget.store.sessionSize);
      words.addAll(selection.value
          .where((index) => index >= 0 && index < sessions.length)
          .expand((index) => sessions[index].words));
    }
    if (words.isEmpty) return;
    final singleSelection =
        selections.length == 1 ? selections.entries.single : null;
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CardStudyPage(
          store: widget.store,
          words: words,
          bookId: singleSelection?.key,
          sessionIndexes: singleSelection?.value ?? const [],
          sessionSelections: selections),
    ));
    if (!mounted) return;
    setState(selectedSessions.clear);
    widget.refresh();
  }

  Future<void> _openReview(BuildContext context, List<Word> words) async {
    await _studyLaunchGate.run(() => _openReviewOnce(context, words));
  }

  Future<void> _openReviewOnce(BuildContext context, List<Word> words) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CardStudyPage(store: widget.store, words: words),
    ));
    if (!mounted) return;
    setState(() {});
    widget.refresh();
  }
}

class _WeeklyStudyBar extends StatelessWidget {
  const _WeeklyStudyBar({required this.store});

  final VocaStore store;

  @override
  Widget build(BuildContext context) {
    final days = store.recentDayKeys();
    return SizedBox(
      height: 30,
      child: Row(children: [
        for (var index = 0; index < days.length; index++) ...[
          Expanded(
            child: _DailyStudyIndicator(
              label: index == days.length - 1
                  ? '오늘'
                  : '${days.length - index - 1}',
              status: store.dailyStudyStatus(days[index]),
              today: index == days.length - 1,
            ),
          ),
          if (index != days.length - 1) const SizedBox(width: 3),
        ],
      ]),
    );
  }
}

class _DailyStudyIndicator extends StatelessWidget {
  const _DailyStudyIndicator({
    required this.label,
    required this.status,
    required this.today,
  });

  final String label;
  final DailyStudyStatus status;
  final bool today;

  Color get color => switch (status) {
        DailyStudyStatus.completed => sea,
        DailyStudyStatus.medium => const Color(0xFFFFC107),
        DailyStudyStatus.low => coral,
        DailyStudyStatus.none => const Color(0xFFDADCE0),
      };

  @override
  Widget build(BuildContext context) => Column(children: [
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  color.withValues(alpha: .35),
                  color.withValues(
                      alpha: status == DailyStudyStatus.none ? .22 : .9),
                ],
              ),
              borderRadius: BorderRadius.circular(99),
              border:
                  today ? Border.all(color: ink.withValues(alpha: .18)) : null,
            ),
          ),
        ),
        const SizedBox(height: 2),
        Text(label,
            maxLines: 1,
            overflow: TextOverflow.clip,
            style: TextStyle(
                color: today ? ink : const Color(0xFF8E8E93),
                fontSize: 8,
                fontWeight: today ? FontWeight.w800 : FontWeight.w600)),
      ]);
}

class _MorphingStudySummary extends StatelessWidget {
  const _MorphingStudySummary({
    super.key,
    required this.collapseProgress,
    required this.bookName,
    required this.progress,
    required this.progressPercent,
    required this.progressLabel,
  });

  final double collapseProgress;
  final String bookName;
  final double progress;
  final int progressPercent;
  final String progressLabel;

  @override
  Widget build(BuildContext context) {
    final t = Curves.easeOutCubic.transform(collapseProgress.clamp(0.0, 1.0));
    final expandedOpacity = (1 - t * 1.4).clamp(0.0, 1.0);
    return Card(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          _lerpDouble(16, 13, t),
          _lerpDouble(11, 8, t),
          _lerpDouble(16, 13, t),
          _lerpDouble(10, 8, t),
        ),
        child: Column(children: [
          Row(children: [
            Opacity(
              opacity: t,
              child: const Icon(Icons.menu_book_outlined, color: sea, size: 17),
            ),
            SizedBox(width: _lerpDouble(0, 8, t)),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRect(
                    child: Align(
                      heightFactor: expandedOpacity,
                      alignment: Alignment.topCenter,
                      child: Opacity(
                        opacity: expandedOpacity,
                        child: const Text('현재 학습 단어장',
                            style: TextStyle(
                                color: Color(0xFF8E8E93),
                                fontSize: 10,
                                fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
                  SizedBox(height: _lerpDouble(1, 0, t)),
                  Text(bookName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: ink,
                          fontSize: _lerpDouble(17, 13, t),
                          fontWeight: FontWeight.w800)),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text('$progressPercent%',
                style: TextStyle(
                    color: sea,
                    fontSize: _lerpDouble(12, 12, t),
                    fontWeight: FontWeight.w800)),
            SizedBox(width: _lerpDouble(0, 8, t)),
            Opacity(
              opacity: t,
              child: Text(progressLabel,
                  style: const TextStyle(
                      color: Color(0xFF8E8E93),
                      fontSize: 11,
                      fontWeight: FontWeight.w600)),
            ),
          ]),
          ClipRect(
            child: Align(
              heightFactor: expandedOpacity,
              alignment: Alignment.topCenter,
              child: Opacity(
                opacity: expandedOpacity,
                child: Column(children: [
                  const SizedBox(height: 7),
                  LinearProgressIndicator(
                      value: progress,
                      minHeight: 6,
                      borderRadius: BorderRadius.circular(99),
                      backgroundColor: const Color(0xFFE5E5EA)),
                  const SizedBox(height: 5),
                  Align(
                      alignment: Alignment.centerLeft,
                      child: Text(progressLabel,
                          style: const TextStyle(
                              color: Color(0xFF8E8E93), fontSize: 11))),
                ]),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

class _HomeActionSegmentBar extends StatelessWidget {
  const _HomeActionSegmentBar({
    required this.items,
    required this.collapseProgress,
  });

  final List<_HomeActionItem> items;
  final double collapseProgress;

  @override
  Widget build(BuildContext context) => Card(
        child: Padding(
          padding: EdgeInsets.all(_lerpDouble(4, 3, collapseProgress)),
          child: Row(children: [
            for (var index = 0; index < items.length; index++) ...[
              Expanded(child: items[index]),
              if (index != items.length - 1)
                Container(width: 1, height: 28, color: const Color(0xFFE5E5EA)),
            ],
          ]),
        ),
      );
}

class _HomeActionItem extends StatelessWidget {
  const _HomeActionItem({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.value,
    required this.onTap,
  });

  final IconData icon;
  final Color iconColor;
  final String label;
  final String value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Opacity(
        opacity: onTap == null ? .42 : 1,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(icon, color: iconColor, size: 16),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: ink,
                          fontSize: 11,
                          fontWeight: FontWeight.w800)),
                ),
              ]),
              const SizedBox(height: 1),
              Text(value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Color(0xFF8E8E93),
                      fontSize: 10,
                      fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      );
}

class CardStudyPage extends StatefulWidget {
  const CardStudyPage(
      {super.key,
      required this.store,
      this.words,
      this.bookId,
      this.sessionIndexes = const [],
      this.sessionSelections = const {},
      this.rangeStart,
      this.rangeEnd,
      this.sourceMode,
      this.resume,
      this.useSavedResume = true,
      this.preserveOpenStudy = false,
      this.kanjiLookupService,
      this.decisionWriter});
  final VocaStore store;
  final List<Word>? words;
  final String? bookId;
  final List<int> sessionIndexes;
  final Map<String, List<int>> sessionSelections;
  final int? rangeStart;
  final int? rangeEnd;
  final String? sourceMode;
  final ActiveStudy? resume;
  final bool useSavedResume;
  final bool preserveOpenStudy;
  final KanjiLookupService? kanjiLookupService;
  final Future<void> Function(Word word, StudyState state)? decisionWriter;

  @override
  State<CardStudyPage> createState() => _CardStudyPageState();
}

class _CardStudyPageState extends State<CardStudyPage>
    with WidgetsBindingObserver, RouteAware {
  late final List<Word> queue;
  late int total;
  late final Map<Word, String> _bookIdsByWord;
  final reviewed = <String>{};
  final roundUnknown = <Word>[];
  final seenWordIds = <int>{};
  late int roundTotal;
  var roundNumber = 1;
  var roundCompleted = 0;
  final _primaryDrag = ValueNotifier<double>(0);
  final _keyboardFocusNode = FocusNode(debugLabel: 'study-keyboard');
  final _studyCardDeckController = _StudyCardDeckController();
  var _keyboardDecisionAnimating = false;
  Future<void> _persistenceChain = Future<void>.value();
  var memorized = 0;
  var revealed = false;
  Word? _pendingRevealWord;
  DateTime? _flipMeasureUntil;
  Timer? _flipMeasureTimer;
  int _flipMeasureGeneration = 0;
  int _flipFrameCount = 0;
  int _flipFramesOver8MsCount = 0;
  int _flipSlowFrameCount = 0;
  int _flipBuildMaxUs = 0;
  int _flipRasterMaxUs = 0;
  int? _flipInputToFrameUs;
  DateTime? _swipeMeasureUntil;
  Timer? _swipeMeasureTimer;
  int _swipeMeasureGeneration = 0;
  int _swipeFrameCount = 0;
  int _swipeFramesOver8MsCount = 0;
  int _swipeSlowFrameCount = 0;
  int _swipeBuildMaxUs = 0;
  int _swipeRasterMaxUs = 0;
  int? _swipeInputToFrameUs;
  static const _studyFrameSummaryInterval = Duration(seconds: 30);
  final _studyFrameMetrics = FrameMetricsWindow();
  Timer? _studyFrameSummaryTimer;
  final Stopwatch _studyFrameWindowClock = Stopwatch();
  int? _lastStudyVsyncUs;

  Map<String, Object?> _studyQueueTrace() => {
        'frontWordId': queue.firstOrNull?.id,
        'queueLength': queue.length,
        'firstQueueIds': queue.take(5).map((word) => word.id).toList(),
        'roundNumber': roundNumber,
        'roundCompleted': roundCompleted,
        'undoCount': undoHistory.length,
        'progressId': _activeStudyProgressId,
      };

  void _beginFlipFrameMeasurement(int wordId) {
    _flipMeasureTimer?.cancel();
    final generation = ++_flipMeasureGeneration;
    final started = DateTime.now();
    _flipMeasureUntil = started.add(const Duration(milliseconds: 550));
    _flipFrameCount = 0;
    _flipFramesOver8MsCount = 0;
    _flipSlowFrameCount = 0;
    _flipBuildMaxUs = 0;
    _flipRasterMaxUs = 0;
    _flipInputToFrameUs = null;
    final inputWatch = Stopwatch()..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _flipMeasureGeneration) return;
      _flipInputToFrameUs = inputWatch.elapsedMicroseconds;
    });
    _flipMeasureTimer = Timer(const Duration(milliseconds: 600), () {
      if (!mounted || generation != _flipMeasureGeneration) return;
      _flipMeasureUntil = null;
      NavigationTrace.record('study_flip_frame_timing', {
        'wordId': wordId,
        'sampleMs': DateTime.now().difference(started).inMilliseconds,
        'frameCount': _flipFrameCount,
        'framesOver8ms': _flipFramesOver8MsCount,
        'slow16ms': _flipSlowFrameCount,
        'buildMaxUs': _flipBuildMaxUs,
        'rasterMaxUs': _flipRasterMaxUs,
        'inputToFirstFrameUs': _flipInputToFrameUs,
      });
    });
  }

  void _beginSwipeFrameMeasurement(String frontId) {
    _swipeMeasureTimer?.cancel();
    final generation = ++_swipeMeasureGeneration;
    final started = DateTime.now();
    _swipeMeasureUntil = started.add(const Duration(milliseconds: 500));
    _swipeFrameCount = 0;
    _swipeFramesOver8MsCount = 0;
    _swipeSlowFrameCount = 0;
    _swipeBuildMaxUs = 0;
    _swipeRasterMaxUs = 0;
    _swipeInputToFrameUs = null;
    final inputWatch = Stopwatch()..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _swipeMeasureGeneration) return;
      _swipeInputToFrameUs = inputWatch.elapsedMicroseconds;
    });
    _swipeMeasureTimer = Timer(const Duration(milliseconds: 550), () {
      if (!mounted || generation != _swipeMeasureGeneration) return;
      _swipeMeasureUntil = null;
      NavigationTrace.record('study_swipe_frame_timing', {
        'frontId': frontId,
        'sampleMs': DateTime.now().difference(started).inMilliseconds,
        'frameCount': _swipeFrameCount,
        'framesOver8ms': _swipeFramesOver8MsCount,
        'slow16ms': _swipeSlowFrameCount,
        'buildMaxUs': _swipeBuildMaxUs,
        'rasterMaxUs': _swipeRasterMaxUs,
        'inputToFirstFrameUs': _swipeInputToFrameUs,
      });
    });
  }

  void _recordStudyFrameTimings(List<FrameTiming> frames) {
    if (frames.isEmpty) return;
    for (final frame in frames) {
      final vsyncUs = frame.timestampInMicroseconds(FramePhase.vsyncStart);
      final previousVsyncUs = _lastStudyVsyncUs;
      if (previousVsyncUs != null && vsyncUs > previousVsyncUs) {
        _studyFrameMetrics.addVsyncGap(vsyncUs - previousVsyncUs);
      }
      _lastStudyVsyncUs = vsyncUs;
      _studyFrameMetrics.addFrame(
        buildUs: frame.buildDuration.inMicroseconds,
        rasterUs: frame.rasterDuration.inMicroseconds,
        spanUs: frame.totalSpan.inMicroseconds,
      );
    }
    if (_swipeMeasureUntil case final swipeUntil?) {
      if (!DateTime.now().isAfter(swipeUntil)) {
        _swipeFrameCount += frames.length;
        _swipeFramesOver8MsCount += frames
            .where((frame) =>
                frame.totalSpan.inMicroseconds >
                FrameMetricsWindow.frameBudget120HzUs)
            .length;
        _swipeSlowFrameCount += frames
            .where((frame) =>
                frame.buildDuration.inMicroseconds > 16667 ||
                frame.rasterDuration.inMicroseconds > 16667)
            .length;
        _swipeBuildMaxUs = max(
            _swipeBuildMaxUs,
            frames
                .map((frame) => frame.buildDuration.inMicroseconds)
                .reduce(max));
        _swipeRasterMaxUs = max(
            _swipeRasterMaxUs,
            frames
                .map((frame) => frame.rasterDuration.inMicroseconds)
                .reduce(max));
      }
    }
    if (_flipMeasureUntil case final flipUntil?) {
      if (!DateTime.now().isAfter(flipUntil)) {
        _flipFrameCount += frames.length;
        _flipFramesOver8MsCount += frames
            .where((frame) =>
                frame.totalSpan.inMicroseconds >
                FrameMetricsWindow.frameBudget120HzUs)
            .length;
        _flipSlowFrameCount += frames
            .where((frame) =>
                frame.buildDuration.inMicroseconds > 16667 ||
                frame.rasterDuration.inMicroseconds > 16667)
            .length;
        _flipBuildMaxUs = max(
            _flipBuildMaxUs,
            frames
                .map((frame) => frame.buildDuration.inMicroseconds)
                .reduce(max));
        _flipRasterMaxUs = max(
            _flipRasterMaxUs,
            frames
                .map((frame) => frame.rasterDuration.inMicroseconds)
                .reduce(max));
      }
    }
  }

  var showingExplanation = false;
  late bool _autoPlayPronunciation;
  final _pronunciationResolver =
      PronunciationResolver(PronunciationPackStore());
  final _pronunciationSelections = PronunciationSelectionStore();
  // FutureBuilder must receive the same Future while a card is on screen.
  // Recreating the asynchronous accent lookup in build caused a completed
  // lookup to schedule another lookup and frame forever (especially visible
  // in a resumed study session).
  final Map<String, Future<PitchAccentResolution>> _pitchAccentFutures = {};
  var _relatedCurrentScopeOnly = false;
  var exiting = false;
  var finishingStudy = false;
  var roundTransitionPending = false;
  bool _decisionSaveFailed = false;
  var completionValidated = false;
  var _undoTransitionRevision = 0;
  Offset? _undoEntryDirection;
  Word? lastWord;
  StudyState? lastState;
  final undoHistory = <StudyDecision>[];
  ModalRoute<dynamic>? _route;
  DateTime? _activeStudyUpdatedAt;
  String? _activeStudyProgressId;
  String? _activeStudyRegressionEpoch;
  ActiveStudy? _sessionContext;
  late DateTime _studyStartedAt;
  late String _studyRunId;
  int _decisionSequence = 0;

  bool get horizontalSwipe => widget.store.horizontalSwipe;
  String? get activeBookId =>
      _sessionContext?.bookId ?? widget.resume?.bookId ?? widget.bookId;
  int? get activeRangeStart =>
      _sessionContext?.rangeStart ??
      widget.resume?.rangeStart ??
      widget.rangeStart;
  int? get activeRangeEnd =>
      _sessionContext?.rangeEnd ?? widget.resume?.rangeEnd ?? widget.rangeEnd;
  String? get activeSourceMode =>
      _sessionContext?.sourceMode ??
      widget.resume?.sourceMode ??
      widget.sourceMode;
  bool get isRangeCourse =>
      activeBookId != null &&
      activeRangeStart != null &&
      activeRangeEnd != null;
  List<int> get activeSessionIndexes =>
      _sessionContext?.sessionIndexes ??
      widget.resume?.sessionIndexes ??
      widget.sessionIndexes;
  Map<String, List<int>> get activeSessionSelections {
    final resumed = _sessionContext?.sessionSelections ??
        widget.resume?.sessionSelections ??
        const {};
    if (resumed.isNotEmpty) return resumed;
    if (_sessionContext == null && widget.sessionSelections.isNotEmpty)
      return widget.sessionSelections;
    final bookId = activeBookId;
    return bookId == null || activeSessionIndexes.isEmpty
        ? const {}
        : {bookId: activeSessionIndexes};
  }

  StudyState stateForDirection(bool positive) {
    var memorized = horizontalSwipe ? positive : !positive;
    if (widget.store.reverseSwipe) memorized = !memorized;
    return memorized ? StudyState.memorized : StudyState.review;
  }

  KeyEventResult _handleStudyKeyEvent(FocusNode node, KeyEvent event) {
    // A held-down key must not make an accidental run of decisions.
    if (event is! KeyDownEvent || queue.isEmpty || exiting) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.enter) {
      toggleReveal(queue.first);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit1) {
      _decideFromKeyboard(false, horizontalMotion: horizontalSwipe);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _decideFromKeyboard(false, horizontalMotion: true);
      return KeyEventResult.handled;
    }
    if (studyDetailKeyboardCommandFor(key) == StudyDetailKeyboardCommand.open) {
      final word = queue.first;
      final characters = word.term.runes.map(String.fromCharCode);
      final detailTarget =
          characters.where(isHanCharacter).firstOrNull ?? word.term;
      unawaited(showKanjiDetails(detailTarget, word));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.digit2) {
      _decideFromKeyboard(true, horizontalMotion: horizontalSwipe);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _decideFromKeyboard(true, horizontalMotion: true);
      return KeyEventResult.handled;
    }
    if (studyDetailKeyboardCommandFor(key) ==
        StudyDetailKeyboardCommand.close) {
      // The detail sheet handles ArrowDown while it owns focus. Consume the
      // key here as well so a close shortcut can never become a card decision.
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyZ && undoHistory.isNotEmpty) {
      undo(source: 'keyboard');
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Keyboard decisions on the web should feel like a real swipe.  Previously
  /// this called [decide] immediately, so the card changed with no directional
  /// movement or green/orange feedback even though touch swipes had both.
  void _decideFromKeyboard(bool positive, {required bool horizontalMotion}) {
    if (_keyboardDecisionAnimating ||
        queue.isEmpty ||
        exiting ||
        _remoteStudyChanged) return;
    final deck = _studyCardDeckController.current;
    if (deck == null) {
      decide(stateForDirection(positive), dismissedPositive: positive);
      return;
    }
    _keyboardDecisionAnimating = true;
    unawaited(deck
        .dismissForDirection(positive, horizontalMotion: horizontalMotion)
        .whenComplete(() {
      if (mounted) _keyboardDecisionAnimating = false;
    }));
  }

  Future<void> showKeyboardShortcutGuide() => showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Row(children: [
            Icon(Icons.keyboard_alt_outlined, color: sea),
            SizedBox(width: 9),
            Text('키보드 학습'),
          ]),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            _shortcutGuideRow('Space / Enter', '카드 앞뒤 보기'),
            _shortcutGuideRow('1 / ← / ↑',
                '왼쪽·위쪽 판정 (${stateForDirection(false) == StudyState.memorized ? '외움' : '다시'})'),
            _shortcutGuideRow('2 / → / ↓',
                '오른쪽·아래쪽 판정 (${stateForDirection(true) == StudyState.memorized ? '외움' : '다시'})'),
            _shortcutGuideRow('Z', '바로 전 카드 되돌리기'),
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('닫기'),
            ),
          ],
        ),
      );

  Widget _shortcutGuideRow(String key, String description) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          SizedBox(
            width: 122,
            child:
                Text(key, style: const TextStyle(fontWeight: FontWeight.w800)),
          ),
          Expanded(child: Text(description)),
        ]),
      );

  @override
  void initState() {
    super.initState();
    final firstFrameTime = Stopwatch()..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      debugPrint('VocaPerf studyFirstFrame '
          'initToFrame=${firstFrameTime.elapsedMilliseconds}ms');
      NavigationTrace.record('study_first_frame', {
        'initToFrameMs': firstFrameTime.elapsedMilliseconds,
      });
    });
    // A newly created study route is a fresh navigation context. Keep the
    // guard for sheets inside this route, but never inherit a prior route's
    // short duplicate-back reservation.
    navigationBackGate.reset('study_page_initialized');
    WidgetsBinding.instance.addObserver(this);
    _autoPlayPronunciation = widget.store.autoPlayPronunciation;
    unawaited(_loadPronunciationSelections());
    unawaited(_installBundledPronunciationPack());
    unawaited(BundledPitchDictionary.load());
    _bookIdsByWord = {
      for (final book in widget.store.books)
        for (final word in book.words) word: book.id,
    };
    ActiveStudy? resolvedResume = widget.resume;
    if (resolvedResume != null && widget.useSavedResume) {
      resolvedResume = widget.store
              .getActiveStudyFor(widget.store.activeStudyKey(resolvedResume)) ??
          resolvedResume;
    }
    if (resolvedResume == null && widget.useSavedResume) {
      if (widget.rangeStart != null &&
          widget.rangeEnd != null &&
          widget.bookId != null) {
        final active = widget.store.activeCourseForBook(widget.bookId!);
        if (active?.rangeStart == widget.rangeStart &&
            active?.rangeEnd == widget.rangeEnd) {
          resolvedResume = active;
        }
      } else {
        final key = widget.store.activeStudyKeyFor(
          bookId: widget.bookId,
          sessionIndexes: widget.sessionIndexes,
          sessionSelections: widget.sessionSelections,
        );
        resolvedResume = widget.store.getActiveStudyFor(key);
      }
    }
    final resume = resolvedResume;
    _sessionContext = resume;
    _studyStartedAt = resume?.startedAt ?? DateTime.now();
    _studyRunId = resume?.runId ??
        '${_studyStartedAt.toUtc().microsecondsSinceEpoch}:${widget.bookId ?? 'mixed'}:${widget.rangeStart ?? -1}:${widget.rangeEnd ?? -1}';
    _decisionSequence = resume?.decisionSequence ?? 0;
    if (resume == null) {
      final words = widget.words ?? widget.store.nextWords();
      queue = shuffleNewStudyQueues
          ? shuffledStudyQueue(words)
          : List<Word>.of(words);
      total = queue.length;
      roundTotal = queue.length;
    } else {
      _activeStudyUpdatedAt = resume.updatedAt;
      _activeStudyProgressId = resume.progress['id'] as String?;
      _activeStudyRegressionEpoch =
          resume.progress['regressionEpoch'] as String?;
      queue = widget.store.resolveActiveWords(resume);
      // Keep the original-book association even when this is a combined
      // review.  The queue can contain same-id cards from several books, so
      // falling back to a global id lookup is not enough for card actions
      // such as related-word linking.
      final associatedCount = min(queue.length, resume.queueBookIds.length);
      for (var index = 0; index < associatedCount; index++) {
        final bookId = resume.queueBookIds[index];
        if (widget.store.books.any((book) => book.id == bookId)) {
          _bookIdsByWord[queue[index]] = bookId;
        }
      }
      if (resume.isRangeCourse) {
        total = resume.total;
        memorized = resume.memorized.clamp(0, total);
      } else {
        total = resume.total;
        memorized = resume.memorized;
      }
      reviewed.addAll(resume.reviewed);
      seenWordIds.addAll(resume.seenWordIds);
      roundNumber = max(1, resume.roundNumber);
      roundTotal = resume.roundTotal > 0 ? resume.roundTotal : queue.length;
      roundCompleted = resume.roundCompleted.clamp(0, roundTotal);
      roundUnknown.addAll(_resolveStoredWords(
          resume.roundUnknownIds, resume.roundUnknownBookIds));
      // Restoring a session must not reveal the answer before the learner has
      // interacted with the card in this visit. The queue and progress resume
      // exactly, but every reopened study route starts on the question face.
      revealed = false;
      lastState = resume.lastState;
      undoHistory.addAll(resume.undoHistory);
      if (undoHistory.isEmpty &&
          resume.lastWordId != null &&
          resume.lastState != null) {
        undoHistory.add(StudyDecision(
          wordId: resume.lastWordId!,
          previousState: StudyState.fresh,
          decision: resume.lastState!,
          bookId: resume.lastWordBookId,
        ));
      }
      if (resume.lastWordId != null) {
        final sourceBooks = resume.lastWordBookId == null
            ? widget.store.books
            : widget.store.books
                .where((book) => book.id == resume.lastWordBookId);
        lastWord = sourceBooks
            .expand((book) => book.words)
            .where((word) => word.id == resume.lastWordId)
            .firstOrNull;
      }
    }
    widget.store.learningStateRevision.addListener(_onLearningStateMerged);
    widget.store.cardContentRevision.addListener(_onCardContentChanged);
    SchedulerBinding.instance.addTimingsCallback(_recordStudyFrameTimings);
    _startStudyFrameSummaryTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A resumed route already has a stored snapshot. Re-saving it here used
      // to race a just-finished cloud merge and could put an older queue back.
      if (resume == null) {
        unawaited(
            persistStudy(progressChanged: true, allowProgressRegression: true));
      }
      if (mounted) scheduleResumeSnapshotCapture('study');
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route == _route) return;
    if (_route != null) resumeRouteObserver.unsubscribe(this);
    _route = route;
    if (route != null) resumeRouteObserver.subscribe(this, route);
  }

  @override
  void didPopNext() {
    scheduleResumeSnapshotCapture('study');
  }

  void _startStudyFrameSummaryTimer() {
    _studyFrameWindowClock
      ..reset()
      ..start();
    _studyFrameSummaryTimer?.cancel();
    _studyFrameSummaryTimer = Timer.periodic(
      _studyFrameSummaryInterval,
      (_) => _emitStudyFrameSummary('interval'),
    );
  }

  void _stopStudyFrameSummaryTimer(String reason) {
    _emitStudyFrameSummary(reason);
    _studyFrameSummaryTimer?.cancel();
    _studyFrameSummaryTimer = null;
    _lastStudyVsyncUs = null;
  }

  void _emitStudyFrameSummary(String reason) {
    if (!mounted) return;
    NavigationTrace.record('study_frame_window', {
      'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
      'windowMs': _studyFrameWindowClock.elapsedMilliseconds,
      'reason': reason,
      ..._studyFrameMetrics.summary(),
    });
    _studyFrameMetrics.reset();
    _studyFrameWindowClock
      ..reset()
      ..start();
  }

  @override
  void dispose() {
    _emitStudyFrameSummary('route_disposed');
    _studyFrameSummaryTimer?.cancel();
    _flipMeasureTimer?.cancel();
    _swipeMeasureTimer?.cancel();
    widget.store.learningStateRevision.removeListener(_onLearningStateMerged);
    widget.store.cardContentRevision.removeListener(_onCardContentChanged);
    SchedulerBinding.instance.removeTimingsCallback(_recordStudyFrameTimings);
    _keyboardFocusNode.dispose();
    WidgetsBinding.instance.removeObserver(this);
    resumeRouteObserver.unsubscribe(this);
    _primaryDrag.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _studyBackgrounded = false;
      _startStudyFrameSummaryTimer();
    } else if (state != AppLifecycleState.inactive && !_studyBackgrounded) {
      _studyBackgrounded = true;
      _stopStudyFrameSummaryTimer('background');
      unawaited(_flushStudyPersistence(requestBackup: true).catchError(
        (Object error) {
          NavigationTrace.record('study_background_save_failed', {
            'error': error.toString(),
          });
        },
      ));
    }
  }

  bool _studyBackgrounded = false;

  String get _activeStudyStorageKey => isRangeCourse
      ? widget.store.currentCourseKey(activeBookId!)
      : widget.store.activeStudyKeyFor(
          bookId: activeBookId,
          sessionIndexes: activeSessionIndexes,
          sessionSelections: activeSessionSelections,
        );

  bool _remoteStudyChanged = false;

  bool _matchesSavedPosition(ActiveStudy saved, ActiveStudy expected) =>
      saved.runId == expected.runId &&
      saved.roundNumber == expected.roundNumber &&
      saved.roundCompleted == expected.roundCompleted &&
      listEquals(saved.queueIds, expected.queueIds) &&
      listEquals(saved.queueBookIds, expected.queueBookIds);

  void _deferRemoteStudy() {
    if (_remoteStudyChanged || !mounted) return;
    setState(() => _remoteStudyChanged = true);
  }

  void _onLearningStateMerged() {
    _persistenceChain = _persistenceChain.then((_) async {
      if (!mounted || exiting) return;
      final latest = widget.store.getActiveStudyFor(_activeStudyStorageKey);
      final latestAt = latest?.updatedAt;
      if (widget.preserveOpenStudy &&
          (latest == null || latest.progress['id'] != _activeStudyProgressId)) {
        _deferRemoteStudy();
        return;
      }
      if (latest == null ||
          latestAt == null ||
          (latest.progress['id'] == _activeStudyProgressId &&
              _activeStudyUpdatedAt != null &&
              !latestAt.isAfter(_activeStudyUpdatedAt!))) return;
      // The next round is prepared on screen before its last decision finishes
      // writing. A delayed sync of the same course must not put the previous
      // round back in front of the learner. Reassert only the active-study
      // position; card decisions and their event IDs remain untouched.
      final sameCourse = latest.bookId == activeBookId &&
          latest.rangeStart == activeRangeStart &&
          latest.rangeEnd == activeRangeEnd;
      if (sameCourse &&
          latest.progress['allowsRegression'] != true &&
          (latest.progress['regressionEpoch'] == null ||
              latest.progress['regressionEpoch'] ==
                  _activeStudyRegressionEpoch) &&
          (latest.roundNumber < roundNumber ||
              (latest.roundNumber == roundNumber &&
                  latest.roundCompleted < roundCompleted))) {
        NavigationTrace.record('study_regressed_merge_ignored', {
          ..._studyQueueTrace(),
          'incomingRound': latest.roundNumber,
          'incomingCompleted': latest.roundCompleted,
          'incomingProgressId': latest.progress['id'],
        });
        if (latest.runId != _studyRunId) return;
        _activeStudyUpdatedAt = latestAt;
        _activeStudyProgressId = latest.progress['id'] as String?;
        _activeStudyRegressionEpoch =
            latest.progress['regressionEpoch'] as String?;
        await persistStudy(progressChanged: true);
        return;
      }
      _applyMergedActiveStudy(latest, source: 'learning_merge');
      unawaited(widget.store.cloudChanges
          .recordDiagnostic('active_study_screen_refreshed_after_merge', data: {
        'studyKey': _activeStudyStorageKey,
        'updatedAt': latestAt.toIso8601String(),
        'memorized': latest.memorized,
        'queueCount': latest.queueIds.length,
      }));
    });
  }

  void _onCardContentChanged() {
    // Content updates retain queue order and face, but always resolve through
    // the stable book/card identity, including mixed-book review sessions.
    final previousCurrent = queue.firstOrNull;
    for (final list in [queue, roundUnknown]) {
      list.removeWhere((word) {
        final bookId = _bookIdsByWord[word] ?? _bookIdForWord(word);
        return bookId != null &&
            widget.store.resolveCard(bookId, word.id) == null;
      });
      for (var i = 0; i < list.length; i++) {
        final previous = list[i];
        final bookId = _bookIdsByWord[previous] ?? _bookIdForWord(previous);
        final canonical = bookId == null
            ? null
            : widget.store.resolveCard(bookId, previous.id);
        if (canonical != null) {
          list[i] = canonical;
          _bookIdsByWord[canonical] = bookId!;
        }
      }
    }
    if (previousCurrent != queue.firstOrNull) {
      revealed = false;
      showingExplanation = false;
    }
    if (previousCurrent != null && queue.isEmpty) {
      // Content deletion is not a completed learning round.
      completionValidated = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
    if (mounted) setState(() {});
  }

  void _applyMergedActiveStudy(ActiveStudy latest, {required String source}) {
    final latestQueue = widget.store.resolveActiveWords(latest);
    if (latestQueue.isEmpty || !mounted) {
      NavigationTrace.record('study_merge_queue_skipped', {
        'source': source,
        'reason': latestQueue.isEmpty ? 'empty_resolved_queue' : 'unmounted',
        'incomingProgressId': latest.progress['id'],
        'incomingQueueLength': latest.queueIds.length,
      });
      return;
    }
    NavigationTrace.record('study_merge_queue_before', {
      'source': source,
      ..._studyQueueTrace(),
      'incomingProgressId': latest.progress['id'],
      'incomingUpdatedAt': latest.updatedAt?.toIso8601String(),
      'incomingFirstQueueIds': latest.queueIds.take(5).toList(),
      'incomingQueueLength': latest.queueIds.length,
    });
    final currentWord = queue.firstOrNull;
    final nextWord = latestQueue.first;
    final visibleCardChanged = currentWord == null ||
        currentWord.id != nextWord.id ||
        _bookIdForWord(currentWord) != _bookIdForWord(nextWord);
    setState(() {
      _sessionContext = latest;
      queue
        ..clear()
        ..addAll(latestQueue);
      total = latest.total;
      memorized = latest.memorized.clamp(0, total);
      roundNumber = max(1, latest.roundNumber);
      roundTotal = latest.roundTotal > 0 ? latest.roundTotal : queue.length;
      roundCompleted = latest.roundCompleted.clamp(0, roundTotal);
      reviewed
        ..clear()
        ..addAll(latest.reviewed);
      roundUnknown
        ..clear()
        ..addAll(_resolveStoredWords(
            latest.roundUnknownIds, latest.roundUnknownBookIds));
      seenWordIds
        ..clear()
        ..addAll(latest.seenWordIds);
      if (visibleCardChanged) {
        revealed = false;
        showingExplanation = false;
      }
      lastState = latest.lastState;
      lastWord = null;
      if (latest.lastWordId != null) {
        final sourceBooks = latest.lastWordBookId == null
            ? widget.store.books
            : widget.store.books
                .where((book) => book.id == latest.lastWordBookId);
        lastWord = sourceBooks
            .expand((book) => book.words)
            .where((word) => word.id == latest.lastWordId)
            .firstOrNull;
      }
      undoHistory
        ..clear()
        ..addAll(latest.undoHistory);
      _activeStudyUpdatedAt = latest.updatedAt;
      _activeStudyProgressId = latest.progress['id'] as String?;
      _activeStudyRegressionEpoch =
          latest.progress['regressionEpoch'] as String?;
      _studyStartedAt = latest.startedAt ?? _studyStartedAt;
      _studyRunId = latest.runId ?? _studyRunId;
      _decisionSequence = latest.decisionSequence;
    });
    NavigationTrace.record('study_merge_queue_after', {
      'source': source,
      ..._studyQueueTrace(),
    });
  }

  Future<void> persistStudy({
    bool markCloudChange = true,
    bool allowWhileExiting = false,
    bool progressChanged = false,
    bool allowProgressRegression = false,
  }) async {
    if (_remoteStudyChanged || queue.isEmpty || (exiting && !allowWhileExiting))
      return;
    final key = _activeStudyStorageKey;
    final saved = await widget.store.saveActiveStudyFor(key, _studySnapshot(),
        expectedUpdatedAt: _activeStudyUpdatedAt,
        expectedProgressId: _activeStudyProgressId,
        progressChanged: progressChanged,
        allowProgressRegression: allowProgressRegression,
        markCloudChange: markCloudChange);
    if (saved == null) {
      _onLearningStateMerged();
    } else if (progressChanged) {
      _activeStudyUpdatedAt = saved.updatedAt;
      _activeStudyProgressId = saved.progress['id'] as String?;
      _activeStudyRegressionEpoch =
          saved.progress['regressionEpoch'] as String?;
    } else if (mounted &&
        !exiting &&
        (total != saved.total ||
            memorized != saved.memorized ||
            roundCompleted != saved.roundCompleted ||
            activeRangeStart != saved.rangeStart ||
            activeRangeEnd != saved.rangeEnd ||
            queue.firstOrNull?.id != saved.queueIds.firstOrNull)) {
      // A face-only save may finish after the learner has swiped. Its return
      // value describes the *previously stored* queue, not the visible one.
      // Never put that older queue back on screen. A real remote merge has
      // its own revision listener; defer any reconciliation until all pending
      // decisions have been written.
      NavigationTrace.record('study_passive_save_older_queue_ignored', {
        ..._studyQueueTrace(),
        'savedFirstQueueIds': saved.queueIds.take(5).toList(),
        'savedQueueLength': saved.queueIds.length,
        'savedProgressId': saved.progress['id'],
      });
      _onLearningStateMerged();
    }
  }

  ActiveStudy _studySnapshot() {
    final now = DateTime.now();
    return ActiveStudy(
      queueIds: queue.map((word) => word.id).toList(),
      queueBookIds: _completeBookIdList(queue),
      total: total,
      memorized: memorized,
      reviewed: reviewed.toList(),
      revealed: revealed,
      bookId: activeBookId,
      sessionIndexes: List<int>.of(activeSessionIndexes),
      lastWordId: lastWord?.id,
      lastState: lastState,
      undoHistory: List<StudyDecision>.of(undoHistory),
      seenWordIds: seenWordIds.toList(),
      roundNumber: roundNumber,
      roundTotal: roundTotal,
      roundCompleted: roundCompleted,
      roundUnknownIds: roundUnknown.map((word) => word.id).toList(),
      roundUnknownBookIds: _completeBookIdList(roundUnknown),
      sessionSelections: {
        for (final entry in activeSessionSelections.entries)
          entry.key: List<int>.of(entry.value),
      },
      lastWordBookId: lastWord == null ? null : _bookIdForWord(lastWord!),
      rangeStart: activeRangeStart,
      rangeEnd: activeRangeEnd,
      sourceMode: activeSourceMode,
      startedAt: _studyStartedAt,
      updatedAt: now,
      runId: _studyRunId,
      decisionSequence: _decisionSequence,
    );
  }

  bool _matchesStoredWord(Word candidate, Word word) => candidate.id == word.id;

  List<String> _completeBookIdList(Iterable<Word> words) {
    final ids = words.map(_bookIdForWord).toList();
    // queueBookIds is positional. A filtered list can pair a later card with
    // the wrong book on the next app launch, so only persist it when every
    // position has a verified source book.
    return ids.every((id) => id != null) ? ids.cast<String>() : const [];
  }

  String? _bookIdForWord(Word word) {
    final mapped = _bookIdsByWord[word];
    if (mapped != null) return mapped;

    // A restored card can be a different Word instance from the one the
    // route received initially. Prefer the active book, then only accept an
    // unambiguous match across the remaining books.
    final active = activeBookId;
    if (active != null) {
      final activeBook =
          widget.store.books.where((book) => book.id == active).firstOrNull;
      if (activeBook != null &&
          activeBook.words
              .any((candidate) => _matchesStoredWord(candidate, word))) {
        _bookIdsByWord[word] = active;
        return active;
      }
    }
    final matches = widget.store.books
        .where((book) =>
            book.words.any((candidate) => _matchesStoredWord(candidate, word)))
        .toList();
    if (matches.length != 1) return null;
    final resolved = matches.single.id;
    _bookIdsByWord[word] = resolved;
    return resolved;
  }

  WordBook? _bookForStudyWord(Word word) {
    final bookId = _bookIdForWord(word) ?? activeBookId;
    return bookId == null
        ? null
        : widget.store.books.where((book) => book.id == bookId).firstOrNull;
  }

  StudySession? _sessionForStudyWord(WordBook book, Word word) => book
      .sessions(widget.store.sessionSize)
      .where((session) =>
          session.words.any((candidate) => _matchesStoredWord(candidate, word)))
      .firstOrNull;

  String _studySessionContextFor(Word word, WordBook? book) {
    if (book == null) return '이어서 학습';
    if (isRangeCourse && book.id == activeBookId) {
      return 'No.$activeRangeStart~$activeRangeEnd';
    }
    return _sessionForStudyWord(book, word)?.label ?? '이어서 학습';
  }

  PronunciationCardRef? _pronunciationReferenceFor(Word word) {
    final bookId = _bookIdForWord(word) ?? activeBookId;
    if (bookId == null) return null;
    return PronunciationCardRef.fromCard(
      bookId: bookId,
      wordId: word.id,
      term: word.term,
      reading: word.reading,
      meaning: word.meaning,
    );
  }

  Future<void> _loadPronunciationSelections() async {
    await _pronunciationSelections.load();
    _pitchAccentFutures.clear();
    if (mounted) setState(() {});
  }

  Future<void> _installBundledPronunciationPack() async {
    if (kIsWeb) return;
    try {
      final bytes = (await rootBundle.load(_bundledPronunciationPackAsset))
          .buffer
          .asUint8List();
      await _pronunciationResolver.store.install(bytes);
      _pronunciationResolver.invalidate();
      _pitchAccentFutures.clear();
      if (mounted) setState(() {});
    } catch (_) {
      // The existing device TTS remains available if an optional bundled pack
      // cannot be installed on this device.
    }
  }

  Future<PitchAccentResolution> _pitchAccentResolutionFor(Word word) {
    final reference = _pronunciationReferenceFor(word);
    final key = reference == null
        ? '${word.id}\u0000${word.term}\u0000${word.reading}\u0000${word.meaning}'
        : '${reference.key}\u0000${reference.fingerprint}';
    return _pitchAccentFutures.putIfAbsent(
      key,
      () => resolvePitchAccent(
        term: word.term,
        reading: word.reading,
        resolver: _pronunciationResolver,
        selections: _pronunciationSelections,
        reference: reference,
      ),
    );
  }

  Future<void> _showPitchAccentDetails(Word word) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _PitchAccentDetailSheet(
        word: word,
        reference: _pronunciationReferenceFor(word),
      ),
    );
  }

  List<Word> _resolveStoredWords(List<int> ids, List<String> bookIds) {
    final resolved = <Word>[];
    for (var index = 0; index < ids.length; index++) {
      final bookId = index < bookIds.length ? bookIds[index] : null;
      final sourceBooks = bookId == null
          ? widget.store.books
          : widget.store.books.where((book) => book.id == bookId);
      final word = sourceBooks
          .expand((book) => book.words)
          .where((item) => item.id == ids[index])
          .firstOrNull;
      if (word != null) resolved.add(word);
    }
    return resolved;
  }

  List<int> _sessionIndexesForWord(Word word) {
    final bookId = _bookIdForWord(word);
    if (bookId == null) return activeSessionIndexes;
    final selected = activeSessionSelections[bookId];
    if (selected == null || selected.isEmpty) return activeSessionIndexes;
    final selectedBook =
        widget.store.books.where((book) => book.id == bookId).firstOrNull;
    if (selectedBook == null) return selected;
    final sessions = selectedBook.sessions(widget.store.sessionSize);
    for (final index in selected) {
      if (index >= 0 &&
          index < sessions.length &&
          sessions[index].words.any((item) => item.id == word.id)) {
        return [index];
      }
    }
    return selected;
  }

  String _cardIdentity(Word word) =>
      '${_bookIdForWord(word) ?? activeBookId ?? 'unknown'}:${word.id}';

  RelatedWordRef? _relationReferenceFor(Word word) {
    final bookId = _bookIdForWord(word) ?? activeBookId;
    return bookId == null
        ? null
        : RelatedWordRef(bookId: bookId, wordId: word.id);
  }

  Set<RelatedWordRef> _currentRelationScope() {
    final rangeBookId = activeBookId;
    if (isRangeCourse && rangeBookId != null) {
      final book = widget.store.books
          .where((item) => item.id == rangeBookId)
          .firstOrNull;
      if (book != null) {
        return StudyCourse(
          start: activeRangeStart!,
          end: activeRangeEnd!,
          source: StudyCourseSource.cumulative,
        )
            .wordsFrom(book)
            .map((word) => RelatedWordRef(bookId: book.id, wordId: word.id))
            .toSet();
      }
    }
    final selected = <RelatedWordRef>{};
    for (final entry in activeSessionSelections.entries) {
      final book =
          widget.store.books.where((item) => item.id == entry.key).firstOrNull;
      if (book == null) continue;
      final sessions = book.sessions(widget.store.sessionSize);
      for (final index in entry.value) {
        if (index >= 0 && index < sessions.length) {
          selected.addAll(sessions[index]
              .words
              .map((word) => RelatedWordRef(bookId: book.id, wordId: word.id)));
        }
      }
    }
    if (selected.isNotEmpty) return selected;
    return queue.map(_relationReferenceFor).whereType<RelatedWordRef>().toSet();
  }

  Future<void> _editRelatedWords(Word word) async {
    final source = _relationReferenceFor(word);
    if (source == null) return;
    await showRelatedWordPicker(
      context,
      store: widget.store,
      source: source,
      currentScope: _currentRelationScope(),
    );
    if (mounted) setState(() {});
  }

  Future<void> _flushStudyPersistence({bool requestBackup = false}) async {
    await _persistenceChain;
    if (queue.isNotEmpty && !exiting) await persistStudy();
    if (requestBackup) {
      AutoBackupCoordinator.activeInstance
          ?.requestImmediateBackup(ignoreMinimumInterval: true);
    }
  }

  void _scheduleDecisionPersistence(Word word, StudyState state,
      (int round, int completed)? expectedStudyPosition) {
    final queuedAt = Stopwatch()..start();
    final snapshot = _studySnapshot();
    final decisionId =
        'decision-${DateTime.now().microsecondsSinceEpoch}-${word.id}';
    PerformanceProbe.instance.queue('decision_persistence', 1);
    PerformanceProbe.instance.event('decision_queued',
        {'operationId': decisionId, 'runSequence': snapshot.decisionSequence});
    Future<void> writeDecision() async {
      final markAt = Stopwatch()..start();
      await (widget.decisionWriter?.call(word, state) ??
          widget.store.mark(
            word,
            state,
            bookId: _bookIdForWord(word),
            sessionIndexes: _sessionIndexesForWord(word),
            decisionId: decisionId,
            activeStudy: snapshot,
            expectedStudyPosition: expectedStudyPosition,
          ));
      final markMs = markAt.elapsedMilliseconds;
      final persistAt = Stopwatch()..start();
      if (widget.decisionWriter != null) {
        if (queue.isNotEmpty && !exiting)
          await persistStudy(progressChanged: true);
      } else {
        final saved = widget.store.getActiveStudyFor(_activeStudyStorageKey);
        if (expectedStudyPosition != null &&
            (saved == null || !_matchesSavedPosition(saved, snapshot))) {
          _deferRemoteStudy();
          return;
        }
        _activeStudyUpdatedAt = saved?.updatedAt;
        _activeStudyProgressId = saved?.progress['id'] as String?;
        _activeStudyRegressionEpoch =
            saved?.progress['regressionEpoch'] as String?;
      }
      final persistMs = persistAt.elapsedMilliseconds;
      if (queuedAt.elapsedMilliseconds >= 24 ||
          markMs >= 24 ||
          persistMs >= 24) {
        NavigationTrace.record('study_decision_persistence_timing', {
          'queuedMs': queuedAt.elapsedMilliseconds,
          'markMs': markMs,
          'activeStudySaveMs': persistMs,
          'queueLength': queue.length,
        });
      }
    }

    _persistenceChain = _persistenceChain
        .then((_) => PerformanceProbe.measure(
                'decision_persistence', writeDecision, data: {
              'operationId': decisionId,
              'queuedUs': queuedAt.elapsedMicroseconds
            }))
        .whenComplete(
            () => PerformanceProbe.instance.queue('decision_persistence', -1))
        .catchError((Object error, StackTrace stack) {
      _decisionSaveFailed = true;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('학습 기록을 기기에 저장하지 못했어요. 저장을 다시 시도해 주세요.'),
        action: SnackBarAction(
            label: '다시 시도',
            onPressed: () {
              _persistenceChain = _persistenceChain.then((_) async {
                await widget.store.recoverLocalDecision();
                await writeDecision();
                _decisionSaveFailed = false;
              });
            }),
      ));
    });
  }

  Future<void> requestExitStudy({bool confirm = false}) async {
    vocaBackLog(
        'study requestExit confirm=$confirm exiting=$exiting routeCurrent=${_route?.isCurrent}');
    if (exiting) return;
    if (confirm && !(_route?.isCurrent ?? true)) {
      vocaBackLog('study requestExit ignored because route is not current');
      return;
    }
    if (confirm && !await _confirmExitStudy()) {
      navigationBackGate.reset('study_exit_cancelled');
      vocaBackLog('study requestExit cancelled by dialog');
      return;
    }
    vocaBackLog('study requestExit proceeding to exitStudy');
    await exitStudy();
  }

  Future<bool> _confirmExitStudy() async {
    if (!mounted) return false;
    vocaBackLog('study confirm dialog show');
    final result = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('학습을 잠시 중지할까요?'),
            content: const Text('현재 진행도는 저장하고 메인 화면으로 돌아갑니다.'),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('메인으로'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('취소'),
              ),
            ],
          ),
        ) ??
        false;
    vocaBackLog('study confirm dialog result=$result');
    return result;
  }

  Future<void> exitStudy() async {
    if (exiting) return;
    final exitTiming = Stopwatch()..start();
    NavigationTrace.record('study_exit_timing_started', {
      'queueLength': queue.length,
      'pendingDecisionPersistence': true,
    });
    // Keep the durable local save ordered after a pending decision, but never
    // make navigation wait for it.  The active-study preference is enough to
    // reopen exactly where the user left off; the normal 15-second sync
    // scheduler uploads it after the interaction has finished.
    _persistenceChain = _persistenceChain.then((_) async {
      final saveAt = Stopwatch()..start();
      await persistStudy(allowWhileExiting: true);
      NavigationTrace.record('study_exit_persisted_after_pop', {
        'waitAndSaveMs': exitTiming.elapsedMilliseconds,
        'activeStudySaveMs': saveAt.elapsedMilliseconds,
        'queueLength': queue.length,
      });
    });
    unawaited(_persistenceChain.catchError((Object error, StackTrace stack) {
      NavigationTrace.record('study_exit_persist_failed', {
        'error': error.toString(),
      });
    }));
    if (!mounted) return;
    setState(() => exiting = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      NavigationTrace.record('study_exit_timing_pop_started', {
        'totalBeforePopMs': exitTiming.elapsedMilliseconds,
      });
      final navigator = Navigator.of(context);
      if (navigator.canPop()) {
        navigator.pop();
      } else {
        navigator.pushNamedAndRemoveUntil('/', (route) => false);
      }
    });
  }

  void decide(StudyState state, {bool? dismissedPositive}) {
    if (queue.isEmpty || _decisionSaveFailed || _remoteStudyChanged) return;
    final expectedStudyPosition =
        widget.preserveOpenStudy ? (roundNumber, roundCompleted) : null;
    final beforeQueue = _studyQueueTrace();
    // Advance before the asynchronous persistence chain begins.  Every
    // snapshot made for this tap therefore has a stable, monotonic position.
    _decisionSequence++;
    final word = queue.removeAt(0);
    seenWordIds.add(word.id);
    roundCompleted = min(roundCompleted + 1, roundTotal);
    final previousState = word.state;
    lastWord = word;
    lastState = state;
    final decision = StudyDecision(
      wordId: word.id,
      previousState: previousState,
      decision: state,
      bookId: _bookIdForWord(word),
      dismissedPositive: dismissedPositive,
      usedHorizontalSwipe: dismissedPositive == null ? null : horizontalSwipe,
    );
    undoHistory.add(decision);
    if (widget.decisionWriter != null) word.state = state;
    if (state == StudyState.memorized) {
      memorized++;
    } else {
      reviewed.add(word.term);
      roundUnknown.add(word);
    }
    revealed = false;
    showingExplanation = false;
    if (queue.isEmpty && !finishingStudy) {
      finishingStudy = true;
      final remaining = List<Word>.of(roundUnknown);
      if (remaining.isNotEmpty) {
        // Do not make the learner wait for every queued card write before the
        // next-round dialog appears. Prepare the queue synchronously, keep its
        // first card covered by the transition screen, and let persistence
        // drain in the background.
        roundTransitionPending = true;
        _prepareNextRound(remaining);
        finishingStudy = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_showNextRoundDialog(remaining.length));
        });
      }
      final snapshot = _studySnapshot();
      final decisionId =
          'decision-${DateTime.now().microsecondsSinceEpoch}-${word.id}';
      _persistenceChain = _persistenceChain.then((_) async {
        try {
          await (widget.decisionWriter?.call(word, state) ??
              widget.store.mark(
                word,
                state,
                bookId: _bookIdForWord(word),
                sessionIndexes: _sessionIndexesForWord(word),
                decisionId: decisionId,
                activeStudy: snapshot,
                expectedStudyPosition: expectedStudyPosition,
              ));
          if (expectedStudyPosition != null && widget.decisionWriter == null) {
            final saved =
                widget.store.getActiveStudyFor(_activeStudyStorageKey);
            final positionChanged = remaining.isEmpty
                ? saved != null
                : saved == null || !_matchesSavedPosition(saved, snapshot);
            if (positionChanged) {
              if (mounted) {
                setState(() {
                  finishingStudy = false;
                  roundTransitionPending = false;
                  if (queue.isEmpty) queue.add(word);
                });
              }
              _deferRemoteStudy();
              return;
            }
          }
          if (remaining.isEmpty) {
            await _finishRound(recorded: widget.decisionWriter == null);
          } else {
            final latest =
                widget.store.getActiveStudyFor(_activeStudyStorageKey);
            if (widget.decisionWriter == null && latest != null) {
              _activeStudyUpdatedAt = latest.updatedAt;
              _activeStudyProgressId = latest.progress['id'] as String?;
              _activeStudyRegressionEpoch =
                  latest.progress['regressionEpoch'] as String?;
            }
            await persistStudy(progressChanged: widget.decisionWriter != null);
          }
        } catch (error, stackTrace) {
          await _recoverFailedRoundTransition(
            error,
            stackTrace,
            word: word,
            decision: decision,
          );
        }
      });
    } else {
      _scheduleDecisionPersistence(word, state, expectedStudyPosition);
    }
    if (mounted) {
      setState(() => _undoEntryDirection = null);
    }
    NavigationTrace.record('study_decision_queue_changed', {
      'wordId': word.id,
      'decision': state.name,
      'before': beforeQueue,
      'after': _studyQueueTrace(),
    });
    scheduleResumeSnapshotCapture('study');
  }

  Future<void> _finishRound({bool recorded = false}) async {
    if (!recorded && isRangeCourse) {
      await widget.store.completeRangeCourse(
          activeBookId!, activeRangeStart!, activeRangeEnd!);
    } else if (!recorded && activeSessionSelections.isNotEmpty) {
      for (final selection in activeSessionSelections.entries) {
        await widget.store.completeSessions(selection.key, selection.value);
      }
    } else if (!recorded) {
      await widget.store.completeCurrentSession();
    }
    final key = widget.store.activeStudyKeyFor(
      bookId: activeBookId,
      sessionIndexes: activeSessionIndexes,
      sessionSelections: activeSessionSelections,
    );
    if (!recorded) await widget.store.clearActiveStudyFor(key);
    completionValidated = true;
    if (mounted) setState(() {});
    unawaited(deleteResumeSnapshot());
    AutoBackupCoordinator.activeInstance
        ?.requestImmediateBackup(ignoreMinimumInterval: true);
  }

  void _prepareNextRound(List<Word> remaining) {
    queue.addAll(shuffledNextRound(remaining, lastWord));
    roundUnknown.clear();
    roundNumber++;
    roundTotal = queue.length;
    roundCompleted = 0;
    seenWordIds.clear();
    undoHistory.clear();
    lastWord = null;
    lastState = null;
    revealed = false;
    showingExplanation = false;
  }

  Future<void> _showNextRoundDialog(int remainingCount) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.refresh_rounded, color: sea, size: 32),
        title: const Text('이번 학습을 모두 확인했어요'),
        content: Text(
          '보류 $remainingCount개를 순서를 섞어\n다시 확인합니다.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('보류 단어 다시 보기'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => roundTransitionPending = false);
  }

  Future<void> _recoverFailedRoundTransition(
    Object error,
    StackTrace stackTrace, {
    required Word word,
    required StudyDecision decision,
  }) async {
    finishingStudy = false;
    roundTransitionPending = false;
    // A failure on the last card used to leave an all-memorized round with an
    // empty queue and completionValidated=false, which rendered an endless
    // spinner. Put the final decision back when possible so the learner can
    // retry it without losing the session. The store rollback also reverses a
    // partially committed attempt when the failure happened after the local
    // word counters were updated.
    final canRestoreLastCard = queue.isEmpty;
    if (canRestoreLastCard) {
      final beforeQueue = _studyQueueTrace();
      queue.insert(0, word);
      word.state = decision.previousState;
      if (roundCompleted > 0) roundCompleted--;
      if (decision.decision == StudyState.memorized && memorized > 0) {
        memorized--;
      }
      roundUnknown.removeWhere((candidate) =>
          candidate.id == word.id &&
          _bookIdForWord(candidate) == decision.bookId);
      undoHistory.removeWhere((candidate) => identical(candidate, decision));
      if (!undoHistory.any((candidate) => candidate.wordId == word.id)) {
        seenWordIds.remove(word.id);
      }
      if (decision.decision == StudyState.review &&
          !undoHistory.any((candidate) =>
              candidate.wordId == word.id &&
              candidate.decision == StudyState.review)) {
        reviewed.remove(word.term);
      }
      final previous = undoHistory.lastOrNull;
      lastWord = previous == null
          ? null
          : widget.store.books
              .where((book) =>
                  previous.bookId == null || book.id == previous.bookId)
              .expand((book) => book.words)
              .where((candidate) => candidate.id == previous.wordId)
              .firstOrNull;
      lastState = previous?.decision;
      revealed = false;
      showingExplanation = false;
      if (mounted) setState(() => _undoEntryDirection = null);
      NavigationTrace.record('study_failed_round_card_restored', {
        'wordId': word.id,
        'error': error.toString(),
        'before': beforeQueue,
        'after': _studyQueueTrace(),
      });
      try {
        // The production writer can fail after it has updated local counters.
        // Reverse that partial attempt before allowing the card to be judged
        // again. Injected writers are used by tests and own their persistence.
        if (widget.decisionWriter == null) {
          await widget.store.undoWordDecision(
            word,
            decision.previousState,
            bookId: decision.bookId ?? activeBookId,
          );
        }
        await persistStudy(
            progressChanged: true, allowProgressRegression: true);
      } catch (rollbackError, rollbackStackTrace) {
        unawaited(widget.store.cloudChanges.recordDiagnostic(
          'round_transition_rollback_failed',
          data: {
            'error': rollbackError.toString(),
            'stackTrace': rollbackStackTrace.toString(),
          },
        ));
      }
    }
    unawaited(widget.store.cloudChanges.recordDiagnostic(
      'round_transition_failed',
      data: {'error': error.toString(), 'stackTrace': stackTrace.toString()},
    ));
    if (!mounted) return;
    setState(() {});
    scheduleResumeSnapshotCapture('study');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(canRestoreLastCard
            ? '마지막 카드 저장에 실패해 카드를 되돌렸어요. 다시 선택해 주세요.'
            : '학습 저장이 지연되고 있어요. 다음 카드에서 다시 저장합니다.'),
      ),
    );
  }

  Future<void> toggleFavorite(Word word) async {
    await widget.store
        .setWordFavorite(word, !word.isFavorite, bookId: _bookIdForWord(word));
    if (mounted) setState(() {});
  }

  Future<void> copyText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('“$text” 복사 완료'),
        duration: const Duration(milliseconds: 1000),
      ),
    );
  }

  Future<void> showKanjiDetails(String character, Word word) async {
    vocaBackLog('kanji sheet show character=$character word=${word.term}');
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => _KanjiDetailSheet(
        character: character,
        word: word,
        pronunciationReference: _pronunciationReferenceFor(word),
        store: widget.store,
        service: widget.kanjiLookupService ?? defaultKanjiLookupService,
      ),
    );
    vocaBackLog('kanji sheet closed character=$character word=${word.term}');
    if (mounted) setState(() {});
  }

  Future<void> editCurrentWord() async {
    if (queue.isEmpty) return;
    final current = queue.first;
    final updated = await _showWordEditor(context, current,
        store: widget.store,
        bookId: _bookIdsByWord[current] ?? _bookIdForWord(current));
    if (!mounted || updated == null) return;
    final resolvedBookId = _bookIdsByWord[current] ?? _bookIdForWord(current);
    if (resolvedBookId == null) return;
    if (!await _saveEditedWord(context, widget.store, updated, resolvedBookId))
      return;
    final index = queue.indexWhere((word) => word.id == updated.id);
    if (index >= 0) {
      final previous = queue[index];
      final bookId = _bookIdsByWord.remove(previous);
      final canonical = widget.store.resolveCard(resolvedBookId, updated.id)!;
      queue[index] = canonical;
      if (bookId != null) _bookIdsByWord[canonical] = bookId;
    }
    if (lastWord?.id == updated.id) lastWord = updated;
    if (mounted) setState(() {});
  }

  Future<void> editCardFontSizes() async {
    if (queue.isEmpty) return;
    final changed = await showCardFontSizeEditor(
      context,
      widget.store,
      previewWord: queue.first,
    );
    if (changed && mounted) setState(() {});
  }

  void toggleReveal(Word word) {
    if (showingExplanation) {
      setState(() => showingExplanation = false);
      return;
    }
    final shouldReveal = !revealed;
    _beginFlipFrameMeasurement(word.id);
    setState(() => revealed = shouldReveal);
    if (widget.store.flipCard) {
      unawaited(cancelResumeSnapshotCapture());
      _pendingRevealWord = word;
      // Persist the face locally without comparing/checkpointing every book
      // while the rotation is on screen. Serialize with pending decisions.
      _persistenceChain = _persistenceChain.then((_) async {
        if (mounted && !exiting) await persistStudy(markCloudChange: false);
      });
      return;
    }
    unawaited(persistStudy());
    scheduleResumeSnapshotCapture('study');
    if (shouldReveal && _autoPlayPronunciation) {
      unawaited(_speakPronunciation(word));
    }
  }

  void _finishRevealEffects() {
    final word = _pendingRevealWord;
    if (word == null || !mounted || exiting) return;
    _pendingRevealWord = null;
    _persistenceChain = _persistenceChain.then((_) async {
      await widget.store.cloudChanges.markLearningState();
    });
    scheduleResumeSnapshotCapture('study');
    if (revealed &&
        queue.isNotEmpty &&
        identical(queue.first, word) &&
        _autoPlayPronunciation) {
      unawaited(_speakPronunciation(word));
    }
  }

  void _setAutoPlayPronunciation(bool value) {
    if (_autoPlayPronunciation == value) return;
    setState(() => _autoPlayPronunciation = value);
    unawaited(widget.store.setAutoPlayPronunciation(value));
  }

  void _toggleAutoPlayPronunciation() {
    final enabled = !_autoPlayPronunciation;
    _setAutoPlayPronunciation(enabled);
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(enabled ? '자동 발음을 켰어요' : '자동 발음을 껐어요'),
        duration: const Duration(milliseconds: 900),
      ));
  }

  Future<void> _speakPronunciation(Word word) async {
    try {
      final active = cachedPitchAccent(
        term: word.term,
        reading: word.reading,
      );
      if (active != null &&
          await playJapanesePitchAccent(
            reading: active.pattern.reading,
            accentPosition: active.pattern.accentPosition,
            moraCount: active.pattern.morae.length,
          )) {
        return;
      }
    } catch (_) {
      // A missing or malformed optional pronunciation pack must never prevent
      // the device TTS fallback from speaking the study card.
    }
    await speakStudySpeechRequest(studySpeechRequestForWord(
      term: word.term,
      reading: word.reading,
    ));
  }

  Widget _pitchAccentForWord(Word word) => FutureBuilder<PitchAccentResolution>(
        future: _pitchAccentResolutionFor(word),
        builder: (context, snapshot) {
          final resolution = snapshot.data;
          if (resolution == null) {
            return const SizedBox.shrink();
          }
          if (resolution.options.isEmpty) {
            return const Padding(
              padding: EdgeInsets.only(top: 9),
              child: Text(
                '고저 정보 없음',
                style: TextStyle(color: Color(0xFF8E8E93), fontSize: 11),
              ),
            );
          }
          return Padding(
            padding: const EdgeInsets.only(top: 9),
            child: TextButton(
              key: const ValueKey('open-pitch-accent-detail'),
              onPressed: () => _showPitchAccentDetails(word),
              style: TextButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                minimumSize: Size.zero,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (resolution.active case final active?)
                    PitchAccentLine(pattern: active.pattern),
                  const SizedBox(height: 3),
                  Text(
                    resolution.options.length == 1
                        ? '일본어 높낮이 보기'
                        : '고저 후보 ${resolution.options.length}개 보기',
                    style:
                        const TextStyle(color: Color(0xFF8E8E93), fontSize: 11),
                  ),
                ],
              ),
            ),
          );
        },
      );

  Widget _pronunciationChoiceForWord(Word word) =>
      FutureBuilder<PitchAccentResolution>(
        future: _pitchAccentResolutionFor(word),
        builder: (context, snapshot) {
          final resolution = snapshot.data;
          if (resolution == null || resolution.options.length < 2) {
            return const SizedBox.shrink();
          }
          return Padding(
            padding: const EdgeInsets.only(top: 7),
            child: TextButton.icon(
              onPressed: () => _showPitchAccentDetails(word),
              icon: const Icon(Icons.tune_outlined, size: 17),
              label: Text(resolution.requiresSelection ? '고저 선택 필요' : '고저 설정'),
            ),
          );
        },
      );

  void showExplanation(Word word) {
    if (word.explanation.trim().isEmpty) return;
    setState(() {
      showingExplanation = true;
      revealed = false;
    });
  }

  Widget revealSlot({required bool visible, required Widget child}) =>
      AnimatedSwitcher(
        duration: const Duration(milliseconds: 240),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        child: visible
            ? KeyedSubtree(key: const ValueKey('revealed'), child: child)
            : const SizedBox(key: ValueKey('hidden')),
      );

  Widget Function(BuildContext, double, Widget?) _flipTransformBuilder(
      Word word) {
    final front = RepaintBoundary(child: cardFace(word, false));
    final back = RepaintBoundary(child: cardFace(word, true));
    return (context, angle, _) {
      final showingBack = angle > pi / 2;
      return Transform(
        alignment: Alignment.center,
        transform: Matrix4.identity()
          ..setEntry(3, 2, 0.0012)
          ..rotateY(angle),
        child: Transform(
          alignment: Alignment.center,
          transform: Matrix4.rotationY(showingBack ? pi : 0),
          child: showingBack ? back : front,
        ),
      );
    };
  }

  Widget readingText(Word word) => Text(word.reading,
      textAlign: TextAlign.center,
      style: TextStyle(
          color: const Color(0xFF8E8E93),
          fontSize: widget.store.readingFontSize,
          fontFamily: japaneseFontFamily(widget.store) ?? 'monospace'));

  Widget cardFace(Word word, bool back) => Stack(
        children: [
          if (!back && word.explanation.trim().isNotEmpty)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onLongPress: () => showExplanation(word),
              ),
            ),
          if (back && _relationReferenceFor(word) != null)
            Positioned(
              top: 8,
              left: 8,
              child: IconButton(
                key: const ValueKey('card-related-words'),
                tooltip: '단어 연결',
                visualDensity: VisualDensity.compact,
                onPressed: () => _editRelatedWords(word),
                icon: const Icon(Icons.link_outlined,
                    size: 24, color: Color(0xFF8E8E93)),
              ),
            ),
          if (back)
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                key: const ValueKey('card-favorite'),
                tooltip: '즐겨찾기',
                visualDensity: VisualDensity.compact,
                onPressed: () => toggleFavorite(word),
                icon: FavoriteStarIcon(selected: word.isFavorite),
              ),
            ),
          if (!back && word.explanation.trim().isNotEmpty) ...[
            const Positioned(
              top: 17,
              left: 57,
              child: IgnorePointer(
                child: Icon(Icons.lightbulb_outline,
                    size: 20, color: Color(0xFF34A853)),
              ),
            ),
            const Positioned(
              top: 17,
              right: 17,
              child: IgnorePointer(
                child: Icon(Icons.lightbulb_outline,
                    size: 20, color: Color(0xFF34A853)),
              ),
            ),
          ],
          Padding(
            padding: const EdgeInsets.all(26),
            child:
                Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              const SizedBox(height: 20),
              if (widget.store.readingAboveTerm)
                SizedBox(
                  height: widget.store.readingFontSize * 1.45 + 12,
                  child: AnimatedOpacity(
                    opacity: back ? 1 : 0,
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeOut,
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: readingText(word),
                      ),
                    ),
                  ),
                ),
              Center(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const SizedBox(width: 40),
                  Flexible(
                    // Long grammar patterns used to be forced into a single
                    // FittedBox line. That shrank the actual term to an
                    // unreadable size even though the card has ample height.
                    // Keep the configured font size and use up to two lines.
                    child: _TappableHanTerm(
                      term: word.term,
                      style: TextStyle(
                          color: ink,
                          fontSize: widget.store.termFontSize,
                          fontFamily: japaneseFontFamily(widget.store),
                          fontWeight: FontWeight.w800),
                      onCharacterTap: (character) =>
                          showKanjiDetails(character, word),
                      onTermTap: () => showKanjiDetails(word.term, word),
                      onCharacterDoubleTap: copyText,
                      onCharacterLongPress: copyText,
                    ),
                  ),
                  SizedBox(
                    width: 40,
                    child: IconButton(
                      key: const ValueKey('copy-word'),
                      tooltip: '단어 복사',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => copyText(word.term),
                      icon: const Icon(Icons.copy_outlined,
                          size: 18, color: Color(0xFF8E8E93)),
                    ),
                  ),
                ]),
              ),
              revealSlot(
                visible: back,
                child: Column(children: [
                  if (!widget.store.readingAboveTerm) ...[
                    const SizedBox(height: 12),
                    readingText(word),
                  ],
                  _pitchAccentForWord(word),
                  _pronunciationChoiceForWord(word),
                  const SizedBox(height: 8),
                  Text(word.meaning,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: ink.withValues(
                              alpha: widget.store.meaningOpacity),
                          fontSize: widget.store.meaningFontSize,
                          fontFamily: japaneseFontFamily(widget.store),
                          fontWeight: fontWeightFromValue(
                              widget.store.meaningFontWeight))),
                  RelatedWordsPanel(
                    store: widget.store,
                    source: _relationReferenceFor(word),
                    currentScope: _currentRelationScope(),
                    scopeOnly: _relatedCurrentScopeOnly,
                    onScopeOnlyChanged: (value) =>
                        setState(() => _relatedCurrentScopeOnly = value),
                    onManage: () => _editRelatedWords(word),
                    compact: true,
                  ),
                  if (widget.store.showExamples && word.example.isNotEmpty) ...[
                    const SizedBox(height: 28),
                    Text(word.example,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: widget.store.exampleFontSize,
                            fontFamily: japaneseFontFamily(widget.store))),
                    if (word.exampleMeaning.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(word.exampleMeaning,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              color: Colors.black54,
                              fontSize: widget.store.exampleMeaningFontSize,
                              fontFamily: japaneseFontFamily(widget.store))),
                    ],
                  ],
                ]),
              ),
              const Spacer(),
              Text(back ? '탭하여 숨기기' : '탭하여 정답 보기',
                  style:
                      const TextStyle(color: Color(0x338E8E93), fontSize: 11)),
            ]),
          ),
        ],
      );
  Widget explanationFace(Word word) => Padding(
        padding: const EdgeInsets.all(30),
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          const Icon(Icons.lightbulb_rounded,
              color: Color(0xFF34A853), size: 34),
          const SizedBox(height: 16),
          const Text('설명',
              style: TextStyle(
                  color: ink, fontSize: 18, fontWeight: FontWeight.w800)),
          const SizedBox(height: 16),
          Flexible(
            child: SingleChildScrollView(
              child: Text(
                word.explanation.trim(),
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: ink.withValues(alpha: .82),
                    fontSize: widget.store.meaningFontSize,
                    height: 1.55,
                    fontFamily: japaneseFontFamily(widget.store)),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Text('탭하여 카드로 돌아가기',
              style: TextStyle(color: Color(0x338E8E93), fontSize: 11)),
        ]),
      );
  Future<void> undo({String source = 'unknown'}) async {
    if (undoHistory.isEmpty || _remoteStudyChanged) return;
    final beforeQueue = _studyQueueTrace();
    // Undo is a real action, not an old view arriving late.  Give it its own
    // later sequence so it is the only legal way to move a run backwards.
    _decisionSequence++;
    final undone = undoHistory.removeLast();
    final sourceBooks = undone.bookId == null
        ? widget.store.books
        : widget.store.books.where((book) => book.id == undone.bookId);
    final word = sourceBooks
        .expand((book) => book.words)
        .where((item) => item.id == undone.wordId)
        .firstOrNull;
    if (word == null) {
      NavigationTrace.record('study_undo_failed', {
        'source': source,
        'wordId': undone.wordId,
        'reason': 'card_missing',
        'before': beforeQueue,
      });
      return;
    }
    queue.removeWhere((item) => item.id == word.id);
    queue.insert(0, word);
    if (!undoHistory.any((item) => item.wordId == word.id)) {
      seenWordIds.remove(word.id);
    }
    if (undone.decision == StudyState.memorized) memorized--;
    if (roundCompleted > 0) roundCompleted--;
    if (undone.decision == StudyState.review &&
        !undoHistory.any((item) =>
            item.wordId == word.id && item.decision == StudyState.review)) {
      reviewed.remove(word.term);
    }
    if (undone.decision == StudyState.review) {
      roundUnknown.removeWhere((item) =>
          item.id == word.id && _bookIdForWord(item) == undone.bookId);
    }
    final previous = undoHistory.lastOrNull;
    lastWord = previous == null
        ? null
        : widget.store.books
            .where(
                (book) => previous.bookId == null || book.id == previous.bookId)
            .expand((book) => book.words)
            .where((item) => item.id == previous.wordId)
            .firstOrNull;
    lastState = previous?.decision;
    // Show the restored card immediately. Storage and sync work must not hold
    // the visual transition hostage, otherwise the same card can appear once
    // as plain content and again later through AnimatedSwitcher.
    if (mounted) {
      final positive = undone.dismissedPositive ??
          (stateForDirection(true) == undone.decision);
      final horizontal = undone.usedHorizontalSwipe ?? horizontalSwipe;
      setState(() {
        _undoTransitionRevision++;
        _undoEntryDirection = horizontal
            ? Offset(positive ? 1 : -1, 0)
            : Offset(0, positive ? 1 : -1);
      });
      if (widget.store.undoHaptics) {
        unawaited(HapticFeedback.lightImpact());
      }
    }
    NavigationTrace.record('study_undo_queue_changed', {
      'source': source,
      'wordId': word.id,
      'before': beforeQueue,
      'after': _studyQueueTrace(),
    });
    await widget.store.undoWordDecision(word, undone.previousState,
        bookId: undone.bookId ?? activeBookId);
    await persistStudy(progressChanged: true, allowProgressRegression: true);
    NavigationTrace.record('study_undo_persisted', {
      'source': source,
      'wordId': word.id,
      'after': _studyQueueTrace(),
    });
    scheduleResumeSnapshotCapture('study');
  }

  @override
  Widget build(BuildContext context) {
    if (roundTransitionPending) {
      return const Scaffold(
        body: ColoredBox(
          color: Color(0xFFF7F8FA),
          child: Center(
            child: Text(
              '다음 회차를 준비하고 있어요',
              style: TextStyle(
                color: Color(0xFF8E8E93),
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      );
    }
    if (queue.isEmpty && !completionValidated) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    if (queue.isEmpty) {
      return ResultPage(
          total: total,
          success: memorized,
          review: reviewed.length,
          title: '카드 학습 완료');
    }
    final word = queue.first;
    final nextWord = queue.length > 1 ? queue[1] : null;
    final contextBook = _bookForStudyWord(word);
    final studyBookLabel = contextBook?.name ?? '여러 단어장';
    final studySessionLabel = _studySessionContextFor(word, contextBook);
    final negativeColor =
        stateForDirection(false) == StudyState.memorized ? sea : coral;
    final positiveColor =
        stateForDirection(true) == StudyState.memorized ? sea : coral;
    return PopScope(
      canPop: exiting,
      onPopInvokedWithResult: (didPop, _) {
        vocaBackLog(
            'study PopScope didPop=$didPop exiting=$exiting routeCurrent=${_route?.isCurrent}');
        NavigationTrace.record('navigation_study_pop_scope', {
          'didPop': didPop,
          'exiting': exiting,
          'routeCurrent': _route?.isCurrent ?? true,
          'queueLength': queue.length,
        });
        if (!didPop &&
            (_route?.isCurrent ?? true) &&
            navigationBackGate.accept('study_pop_scope', data: {
              'routeCurrent': _route?.isCurrent ?? true,
              'exiting': exiting,
            })) {
          requestExitStudy(confirm: true);
        }
      },
      child: Focus(
        focusNode: _keyboardFocusNode,
        autofocus: true,
        onKeyEvent: kIsWeb ? _handleStudyKeyEvent : null,
        child: Scaffold(
          body: _StudyBackground(
            primaryDrag: _primaryDrag,
            stateForDirection: stateForDirection,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
                child: Column(children: [
                  Row(children: [
                    _RoundIconButton(
                        icon: Icons.arrow_back, onTap: requestExitStudy),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                          Row(children: [
                            const Icon(Icons.menu_book_outlined,
                                size: 14, color: Color(0xFF8E8E93)),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(studyBookLabel,
                                  key: const ValueKey('study-book-context'),
                                  overflow: TextOverflow.ellipsis,
                                  maxLines: 1,
                                  style: const TextStyle(
                                      color: Color(0xFF636366),
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700)),
                            ),
                          ]),
                          const SizedBox(height: 3),
                          Row(children: [
                            Flexible(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: sea.withValues(alpha: .10),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                                child: Text(studySessionLabel,
                                    key:
                                        const ValueKey('study-session-context'),
                                    overflow: TextOverflow.ellipsis,
                                    maxLines: 1,
                                    style: const TextStyle(
                                        color: sea,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800)),
                              ),
                            ),
                            const SizedBox(width: 7),
                            Text('$roundCompleted / $roundTotal',
                                style: const TextStyle(
                                    color: ink,
                                    fontSize: 14,
                                    height: 1.15,
                                    fontWeight: FontWeight.w800)),
                          ]),
                        ])),
                    _RoundIconButton(
                        icon: Icons.edit_outlined, onTap: editCurrentWord),
                    const SizedBox(width: 6),
                    _RoundIconButton(
                      key: const ValueKey('auto-pronunciation-toggle'),
                      icon: _autoPlayPronunciation
                          ? Icons.volume_up_outlined
                          : Icons.volume_off_outlined,
                      tooltip: _autoPlayPronunciation ? '자동 발음 켜짐' : '자동 발음 꺼짐',
                      semanticLabel: '발음 자동 재생',
                      toggled: _autoPlayPronunciation,
                      iconColor: _autoPlayPronunciation
                          ? sea
                          : const Color(0xFF8E8E93),
                      backgroundColor: _autoPlayPronunciation
                          ? sea.withValues(alpha: .10)
                          : Colors.white,
                      onTap: _toggleAutoPlayPronunciation,
                    ),
                    const SizedBox(width: 6),
                    if (kIsWeb) ...[
                      _RoundIconButton(
                        icon: Icons.keyboard_alt_outlined,
                        onTap: showKeyboardShortcutGuide,
                      ),
                      const SizedBox(width: 6),
                    ],
                    _RoundIconButton(
                        icon: Icons.tune, onTap: editCardFontSizes),
                  ]),
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: LinearProgressIndicator(
                        value:
                            roundTotal == 0 ? 0 : roundCompleted / roundTotal,
                        minHeight: 9,
                        borderRadius: BorderRadius.circular(99),
                        backgroundColor: const Color(0xFFE5E5EA)),
                  ),
                  const SizedBox(height: 5),
                  Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('보류 ${roundUnknown.length}개',
                            style: TextStyle(
                                color: roundUnknown.isEmpty
                                    ? const Color(0xFF8E8E93)
                                    : coral,
                                fontSize: 11,
                                fontWeight: FontWeight.w700)),
                        Text('현재 진행',
                            style: const TextStyle(
                                color: Color(0xFF8E8E93), fontSize: 11)),
                      ]),
                  const SizedBox(height: 12),
                  if (_remoteStudyChanged)
                    TextButton(
                      onPressed: () => unawaited(requestExitStudy()),
                      child: const Text('새 진도 도착 · 학습 나가기'),
                    )
                  else
                    ValueListenableBuilder<double>(
                      valueListenable: _primaryDrag,
                      builder: (context, drag, _) {
                        final progress = (drag.abs() / 150).clamp(0.0, 1.0);
                        final dragState =
                            drag == 0 ? null : stateForDirection(drag > 0);
                        final negativeActive = dragState != null &&
                            dragState == stateForDirection(false);
                        final positiveActive = dragState != null &&
                            dragState == stateForDirection(true);
                        if (horizontalSwipe) {
                          return Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              _SwipeHint(
                                label: '<',
                                color: negativeColor,
                                progress: negativeActive ? progress : 0,
                                leadingIcon: true,
                              ),
                              _SwipeHint(
                                label: '>',
                                color: positiveColor,
                                progress: positiveActive ? progress : 0,
                                leadingIcon: false,
                              ),
                            ],
                          );
                        }
                        return _SwipeHint(
                          icon: Icons.keyboard_arrow_up,
                          label:
                              stateForDirection(false) == StudyState.memorized
                                  ? '외움'
                                  : '다시',
                          color: negativeColor,
                          progress: negativeActive ? progress : 0,
                          leadingIcon: true,
                        );
                      },
                    ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      switchInCurve: const Cubic(.16, 1, .3, 1),
                      switchOutCurve: Curves.easeInCubic,
                      layoutBuilder: (currentChild, previousChildren) => Stack(
                        clipBehavior: Clip.none,
                        fit: StackFit.expand,
                        children: [
                          ...previousChildren,
                          if (currentChild != null) currentChild,
                        ],
                      ),
                      transitionBuilder: (child, animation) {
                        final undoDirection = _undoEntryDirection;
                        return AnimatedBuilder(
                          animation: animation,
                          child: child,
                          builder: (context, child) {
                            final leaving =
                                animation.status == AnimationStatus.reverse;
                            final progress = animation.value;
                            if (!leaving && undoDirection != null) {
                              final screen = MediaQuery.sizeOf(context);
                              final distance = (undoDirection.dx != 0
                                      ? screen.width
                                      : screen.height) *
                                  .22 *
                                  (1 - progress);
                              final rotation = undoDirection.dx != 0
                                  ? -undoDirection.dx * (1 - progress) * .022
                                  : undoDirection.dy * (1 - progress) * .015;
                              return Opacity(
                                opacity: .72 + progress * .28,
                                child: Transform.translate(
                                  offset: Offset(
                                    undoDirection.dx * distance,
                                    undoDirection.dy * distance,
                                  ),
                                  child: Transform.rotate(
                                    angle: rotation,
                                    child: Transform.scale(
                                      scale: .965 + progress * .035,
                                      child: child,
                                    ),
                                  ),
                                ),
                              );
                            }
                            final distance = (1 - progress) * .16;
                            return Opacity(
                              opacity: progress,
                              child: Transform.translate(
                                offset:
                                    Offset(leaving ? distance : -distance, 0),
                                child: Transform.scale(
                                  scale: 1 - (1 - progress) * .035,
                                  child: child,
                                ),
                              ),
                            );
                          },
                        );
                      },
                      child: KeyedSubtree(
                        key: ValueKey('undo-card-$_undoTransitionRevision'),
                        child: _StudyCardDeck(
                          controller: _studyCardDeckController,
                          frontId:
                              '${_cardIdentity(word)}:${showingExplanation ? 'explanation' : 'card'}',
                          backId:
                              nextWord == null ? null : _cardIdentity(nextWord),
                          horizontalSwipe: horizontalSwipe,
                          onTap: () => toggleReveal(word),
                          onSwipeStarted: () =>
                              _beginSwipeFrameMeasurement(_cardIdentity(word)),
                          onPrimaryDragChanged: (value) =>
                              _primaryDrag.value = value,
                          onDismissed: (positive) => decide(
                              stateForDirection(positive),
                              dismissedPositive: positive),
                          front: showingExplanation
                              ? explanationFace(word)
                              : widget.store.flipCard
                                  ? TweenAnimationBuilder<double>(
                                      key: ValueKey(
                                          'active-card-${_cardIdentity(word)}'),
                                      tween: Tween(
                                          begin: 0, end: revealed ? pi : 0),
                                      duration:
                                          const Duration(milliseconds: 420),
                                      curve: Curves.easeInOutCubic,
                                      onEnd: _finishRevealEffects,
                                      builder: _flipTransformBuilder(word),
                                    )
                                  : cardFace(word, revealed),
                          back: nextWord == null
                              ? null
                              : cardFace(nextWord, false),
                        ),
                      ),
                    ),
                  ),
                  if (kIsWeb) ...[
                    const SizedBox(height: 4),
                    Text(
                      '키보드: Space/Enter 카드 보기 · 1/← ${stateForDirection(false) == StudyState.memorized ? '외움' : '다시'} · 2/→ ${stateForDirection(true) == StudyState.memorized ? '외움' : '다시'} · ↑ 상세보기 · Z 되돌리기',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          color: Color(0xFF8E8E93), fontSize: 11),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Row(children: [
                    if (!horizontalSwipe)
                      Expanded(
                        child: Center(
                          child: ValueListenableBuilder<double>(
                            valueListenable: _primaryDrag,
                            builder: (context, drag, _) {
                              final progress =
                                  (drag.abs() / 150).clamp(0.0, 1.0);
                              final dragState = drag == 0
                                  ? null
                                  : stateForDirection(drag > 0);
                              final active = dragState != null &&
                                  dragState == stateForDirection(true);
                              return _SwipeHint(
                                icon: Icons.keyboard_arrow_down,
                                label: stateForDirection(true) ==
                                        StudyState.memorized
                                    ? '외움'
                                    : '다시',
                                color: positiveColor,
                                progress: active ? progress : 0,
                                leadingIcon: true,
                              );
                            },
                          ),
                        ),
                      )
                    else
                      const Spacer(),
                    _RoundIconButton(
                        key: const ValueKey('undo-study'),
                        icon: Icons.undo,
                        onTap: undoHistory.isEmpty
                            ? null
                            : () => undo(source: 'button')),
                  ]),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StudyBackground extends StatelessWidget {
  const _StudyBackground({
    required this.primaryDrag,
    required this.stateForDirection,
    required this.child,
  });

  final ValueNotifier<double> primaryDrag;
  final StudyState Function(bool positive) stateForDirection;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
        valueListenable: primaryDrag,
        child: child,
        builder: (context, drag, child) {
          final progress = (drag.abs() / 150).clamp(0.0, 1.0);
          final dragState = drag == 0 ? null : stateForDirection(drag > 0);
          final color = dragState == StudyState.memorized
              ? Color.lerp(Colors.white, const Color(0xFFCFF2D8), progress)!
              : dragState == StudyState.review
                  ? Color.lerp(Colors.white, const Color(0xFFFFE8E6), progress)!
                  : Colors.white;
          return AnimatedContainer(
            key: const ValueKey('study-card-background'),
            duration:
                drag == 0 ? const Duration(milliseconds: 180) : Duration.zero,
            curve: Curves.easeOut,
            color: color,
            child: child,
          );
        },
      );
}

class _StudyCardDeck extends StatefulWidget {
  const _StudyCardDeck({
    required this.controller,
    required this.frontId,
    required this.backId,
    required this.horizontalSwipe,
    required this.front,
    required this.back,
    required this.onTap,
    required this.onSwipeStarted,
    required this.onPrimaryDragChanged,
    required this.onDismissed,
  });

  final String frontId;
  final String? backId;
  final _StudyCardDeckController controller;
  final bool horizontalSwipe;
  final Widget front;
  final Widget? back;
  final VoidCallback onTap;
  final VoidCallback onSwipeStarted;
  final ValueChanged<double> onPrimaryDragChanged;
  final ValueChanged<bool> onDismissed;

  @override
  State<_StudyCardDeck> createState() => _StudyCardDeckState();
}

/// Keeps an imperative handle to only the visible front deck.  AnimatedSwitcher
/// intentionally keeps outgoing decks alive for a moment, so a GlobalKey would
/// be invalid here: it would be attached to both the outgoing and incoming
/// card.  The most recently built deck owns this controller instead.
class _StudyCardDeckController {
  _StudyCardDeckState? _current;

  _StudyCardDeckState? get current => _current;

  void attach(_StudyCardDeckState state) => _current = state;

  void detach(_StudyCardDeckState state) {
    if (identical(_current, state)) _current = null;
  }
}

class _StudyCardDeckState extends State<_StudyCardDeck>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  Animation<Offset>? _offsetAnimation;
  Animation<double>? _rotationAnimation;
  Offset _offset = Offset.zero;
  Offset _touchBias = Offset.zero;
  double _rotation = 0;
  bool _dismissing = false;
  bool? _lockedPositive;
  bool? _programmaticPositive;
  double _dominantPrimary = 0;

  double _primaryFor(Offset offset) {
    if (widget.horizontalSwipe) return offset.dx;
    return offset.dy.abs() >= offset.dx.abs() * .75 ? offset.dy : -offset.dx;
  }

  double _rotationFor(Offset offset) {
    final primary = _primaryFor(offset);
    final cross = widget.horizontalSwipe ? offset.dy : offset.dx;
    final lever = widget.horizontalSwipe ? -_touchBias.dy : _touchBias.dx;
    return (cross / 1800 + primary * lever / 3200).clamp(-0.08, 0.08);
  }

  @override
  void initState() {
    super.initState();
    widget.controller.attach(this);
    _controller = AnimationController(vsync: this)
      ..addListener(() {
        final offsetAnimation = _offsetAnimation;
        final rotationAnimation = _rotationAnimation;
        if (offsetAnimation == null || rotationAnimation == null) return;
        setState(() {
          _offset = offsetAnimation.value;
          _rotation = rotationAnimation.value;
        });
        final programmaticPositive = _programmaticPositive;
        widget.onPrimaryDragChanged(programmaticPositive == null
            ? _primaryFor(_offset)
            : (programmaticPositive ? 1 : -1) * _offset.distance);
      });
  }

  @override
  void didUpdateWidget(covariant _StudyCardDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.detach(this);
      widget.controller.attach(this);
    }
    if (oldWidget.frontId == widget.frontId) return;
    _controller.stop();
    _offset = Offset.zero;
    _rotation = 0;
    _touchBias = Offset.zero;
    _dismissing = false;
    _lockedPositive = null;
    _programmaticPositive = null;
    _dominantPrimary = 0;
  }

  @override
  void dispose() {
    widget.controller.detach(this);
    _controller.dispose();
    super.dispose();
  }

  void _beginDrag(DragStartDetails details) {
    if (_dismissing) return;
    _controller.stop();
    _lockedPositive = null;
    _dominantPrimary = 0;
    final size = context.size ?? Size.zero;
    setState(() {
      _touchBias = Offset(
        size.width == 0
            ? 0
            : ((details.localPosition.dx / size.width) * 2 - 1)
                .clamp(-1.0, 1.0),
        size.height == 0
            ? 0
            : ((details.localPosition.dy / size.height) * 2 - 1)
                .clamp(-1.0, 1.0),
      );
    });
  }

  double _cuePrimary(double primary) {
    final locked = _lockedPositive;
    if (locked == null) return primary;
    return primary.abs().clamp(90.0, double.infinity) * (locked ? 1 : -1);
  }

  void _updateDrag(DragUpdateDetails details) {
    if (_dismissing) return;
    final nextOffset = _offset + details.delta;
    final primary = _primaryFor(nextOffset);
    setState(() {
      _offset = nextOffset;
      _rotation = _rotationFor(_offset);
      if (primary.abs() > _dominantPrimary.abs()) {
        _dominantPrimary = primary;
      }
      if (_lockedPositive == null && primary.abs() >= 70) {
        _lockedPositive = primary > 0;
      }
      if (_lockedPositive != null && primary.abs() < 24) {
        _lockedPositive = null;
      }
    });
    widget.onPrimaryDragChanged(_cuePrimary(primary));
  }

  Future<void> _animateTo({
    required Offset offset,
    required double rotation,
    required Duration duration,
    required Curve curve,
  }) async {
    _controller
      ..stop()
      ..duration = duration;
    final curved = CurvedAnimation(parent: _controller, curve: curve);
    _offsetAnimation =
        Tween<Offset>(begin: _offset, end: offset).animate(curved);
    _rotationAnimation =
        Tween<double>(begin: _rotation, end: rotation).animate(curved);
    await _controller.forward(from: 0);
  }

  Future<void> _cancelDrag() async {
    if (_dismissing) return;
    await _animateTo(
      offset: Offset.zero,
      rotation: 0,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
    );
    _touchBias = Offset.zero;
    _lockedPositive = null;
    _dominantPrimary = 0;
    widget.onPrimaryDragChanged(0);
  }

  Future<void> _finishDrag(DragEndDetails details) async {
    if (_dismissing) return;
    final velocityVector = details.velocity.pixelsPerSecond;
    final primaryVelocity = _primaryFor(velocityVector);
    final primaryDrag = _primaryFor(_offset);
    final lockedPositive = _lockedPositive;
    final hasDismissIntent = primaryDrag.abs() > 90 ||
        primaryVelocity.abs() > 650 ||
        (lockedPositive != null && _dominantPrimary.abs() > 110);
    if (!hasDismissIntent) {
      await _cancelDrag();
      return;
    }

    final positive = lockedPositive ??
        (primaryDrag.abs() >= 90 ? primaryDrag > 0 : primaryVelocity > 0);
    final availableSize = context.size ?? MediaQuery.sizeOf(context);
    final dismissDistance =
        max(availableSize.width, availableSize.height) * 1.25;
    final direction = widget.horizontalSwipe
        ? Offset(positive ? 1 : -1, 0)
        : Offset(0, positive ? 1 : -1);
    final target = direction * dismissDistance;
    final speed = max(velocityVector.distance, primaryVelocity.abs());
    final remaining = (target - _offset).distance;
    final durationMs =
        speed > 650 ? (remaining / speed * 1000).round().clamp(160, 280) : 280;
    setState(() => _dismissing = true);
    widget.onSwipeStarted();
    await _animateTo(
      offset: target,
      rotation: _rotationFor(target),
      duration: Duration(milliseconds: durationMs),
      curve: Curves.easeInCubic,
    );
    if (!mounted) return;
    _lockedPositive = null;
    _dominantPrimary = 0;
    widget.onPrimaryDragChanged(0);
    widget.onDismissed(positive);
  }

  /// Drives the exact same dismissal path as a completed pointer swipe.
  /// This is used by web keyboard shortcuts, where there is no pointer drag
  /// to feed the card and background feedback animations.
  Future<void> dismissForDirection(
    bool positive, {
    required bool horizontalMotion,
  }) async {
    if (_dismissing) return;
    final availableSize = context.size ?? MediaQuery.sizeOf(context);
    final dismissDistance =
        max(availableSize.width, availableSize.height) * 1.25;
    final direction = horizontalMotion
        ? Offset(positive ? 1 : -1, 0)
        : Offset(0, positive ? 1 : -1);
    final target = direction * dismissDistance;
    setState(() {
      _dismissing = true;
      _lockedPositive = positive;
      _programmaticPositive = positive;
    });
    widget.onSwipeStarted();
    await _animateTo(
      offset: target,
      // Keyboard dismissal begins at the centre of the card, so there is no
      // touch position to produce the small natural tilt a pointer swipe has.
      rotation: horizontalMotion
          ? (positive ? .025 : -.025)
          : (positive ? .014 : -.014),
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeInCubic,
    );
    if (!mounted) return;
    _lockedPositive = null;
    _programmaticPositive = null;
    _dominantPrimary = 0;
    widget.onPrimaryDragChanged(0);
    widget.onDismissed(positive);
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
        key: const ValueKey('study-card'),
        behavior: HitTestBehavior.opaque,
        onTap: _dismissing ? null : widget.onTap,
        onPanStart: _beginDrag,
        onPanUpdate: _updateDrag,
        onPanCancel: _cancelDrag,
        onPanEnd: _finishDrag,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            if (widget.back case final back?)
              Positioned.fill(
                child: _StudyCardLayer(
                  key: ValueKey('deck-card-${widget.backId}'),
                  testKey: const ValueKey('next-study-card'),
                  child: back,
                ),
              ),
            Positioned.fill(
              child: _StudyCardLayer(
                key: ValueKey('deck-card-${widget.frontId}'),
                testKey: const ValueKey('study-card-surface'),
                offset: _offset,
                rotation: _rotation,
                foreground: true,
                child: widget.front,
              ),
            ),
          ],
        ),
      );
}

class _StudyCardLayer extends StatelessWidget {
  const _StudyCardLayer({
    super.key,
    required this.testKey,
    required this.child,
    this.offset = Offset.zero,
    this.rotation = 0,
    this.foreground = false,
  });

  final Key testKey;
  final Widget child;
  final Offset offset;
  final double rotation;
  final bool foreground;

  @override
  Widget build(BuildContext context) => Transform(
        key: testKey,
        alignment: Alignment.center,
        transform: Matrix4.identity()
          ..setTranslationRaw(offset.dx, offset.dy, 0)
          ..rotateZ(rotation),
        child: RepaintBoundary(
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: const Color(0x14000000)),
              boxShadow: [
                BoxShadow(
                  color: foreground
                      ? const Color(0x18000000)
                      : const Color(0x10000000),
                  blurRadius: foreground ? 22 : 14,
                  offset: Offset(0, foreground ? 10 : 7),
                ),
              ],
            ),
            child: child,
          ),
        ),
      );
}

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.semanticLabel,
    this.toggled,
    this.iconColor = const Color(0xFF8E8E93),
    this.backgroundColor = Colors.white,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final String? semanticLabel;
  final bool? toggled;
  final Color iconColor;
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) {
    final button = Opacity(
      opacity: onTap == null ? .35 : 1,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(99),
        child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
                color: backgroundColor,
                border: Border.all(color: const Color(0x14000000)),
                shape: BoxShape.circle),
            child: Icon(icon, color: iconColor, size: 17)),
      ),
    );
    final semanticButton = semanticLabel == null
        ? button
        : Semantics(label: semanticLabel, toggled: toggled, child: button);
    return tooltip == null
        ? semanticButton
        : Tooltip(message: tooltip!, child: semanticButton);
  }
}

class _TappableHanTerm extends StatelessWidget {
  const _TappableHanTerm({
    required this.term,
    required this.style,
    required this.onCharacterTap,
    required this.onTermTap,
    required this.onCharacterDoubleTap,
    required this.onCharacterLongPress,
  });

  final String term;
  final TextStyle style;
  final ValueChanged<String> onCharacterTap;
  final VoidCallback onTermTap;
  final ValueChanged<String> onCharacterDoubleTap;
  final ValueChanged<String> onCharacterLongPress;

  @override
  Widget build(BuildContext context) {
    final characters = term.runes.map(String.fromCharCode).toList();
    final containsHan = characters.any(isHanCharacter);
    if (!containsHan) {
      return GestureDetector(
        key: const ValueKey('open-kana-word-detail'),
        behavior: HitTestBehavior.opaque,
        onTap: onTermTap,
        child: Text(
          term,
          key: const ValueKey('tappable-study-term'),
          style: style,
          textAlign: TextAlign.center,
          maxLines: 2,
          softWrap: true,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    return Text.rich(
      key: const ValueKey('tappable-study-term'),
      TextSpan(
        style: style,
        children: [
          for (var index = 0; index < characters.length; index++)
            if (isHanCharacter(characters[index]))
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: GestureDetector(
                  key: ValueKey('copy-han-$index'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onCharacterTap(characters[index]),
                  onDoubleTap: () => onCharacterDoubleTap(characters[index]),
                  onLongPress: () => onCharacterLongPress(characters[index]),
                  child: Text(characters[index], style: style),
                ),
              )
            else
              TextSpan(text: characters[index]),
        ],
      ),
      textAlign: TextAlign.center,
      maxLines: 2,
      softWrap: true,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _PitchAccentDetailSheet extends StatefulWidget {
  const _PitchAccentDetailSheet({required this.word, required this.reference});

  final Word word;
  final PronunciationCardRef? reference;

  @override
  State<_PitchAccentDetailSheet> createState() =>
      _PitchAccentDetailSheetState();
}

class _PitchAccentDetailSheetState extends State<_PitchAccentDetailSheet> {
  final _resolver = PronunciationResolver(PronunciationPackStore());
  final _selections = PronunciationSelectionStore();
  late Future<PitchAccentResolution> _resolution;

  @override
  void initState() {
    super.initState();
    _resolution = _loadResolution();
  }

  Future<PitchAccentResolution> _loadResolution() async {
    await _selections.load();
    return resolvePitchAccent(
      term: widget.word.term,
      reading: widget.word.reading,
      resolver: _resolver,
      selections: _selections,
      reference: widget.reference,
    );
  }

  Future<void> _play(PitchAccentOption option) async {
    final played = await playJapanesePitchAccent(
      reading: option.pattern.reading,
      accentPosition: option.pattern.accentPosition,
      moraCount: option.pattern.morae.length,
      prerecordedPath: option.audioPath,
    );
    if (!played) {
      await speakStudySpeechRequest(studySpeechRequestForWord(
        term: widget.word.term,
        reading: widget.word.reading,
      ));
    }
  }

  String _explanation(PitchAccentPattern pattern) {
    if (pattern.isUnaccented) return '단어 안에서는 내려가지 않아요.';
    if (pattern.hasParticleOnlyDrop) return '단어 뒤 조사가 붙으면 내려가요.';
    return '${pattern.accentPosition}번째 박 뒤에 낮아져요.';
  }

  Future<void> _select(PitchAccentOption option) async {
    final reference = widget.reference;
    if (reference == null) return;
    await _selections.select(reference, option.candidateId);
    if (mounted) setState(() => _resolution = _loadResolution());
  }

  Future<void> _clearSelection() async {
    final reference = widget.reference;
    if (reference == null) return;
    await _selections.clear(reference);
    if (mounted) setState(() => _resolution = _loadResolution());
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: FutureBuilder<PitchAccentResolution>(
          future: _resolution,
          builder: (context, snapshot) {
            final resolution = snapshot.data;
            if (resolution == null) {
              return const SizedBox(
                height: 180,
                child: Center(child: CircularProgressIndicator()),
              );
            }
            return ListView(
              shrinkWrap: true,
              children: [
                Text(widget.word.term,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        fontSize: 34, fontWeight: FontWeight.w900)),
                const SizedBox(height: 3),
                Text(widget.word.reading,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFF6E6E73))),
                const SizedBox(height: 3),
                Text(widget.word.meaning,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFF6E6E73))),
                const SizedBox(height: 20),
                if (resolution.options.isEmpty)
                  const Card(
                    child: Padding(
                      padding: EdgeInsets.all(16),
                      child: Text('이 단어의 고저 정보를 찾지 못했어요.\n기본 발음은 계속 들을 수 있어요.',
                          textAlign: TextAlign.center),
                    ),
                  )
                else
                  for (final option in resolution.options)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              Expanded(
                                child: Text(
                                  '${option.pattern.accentPosition}형 · ${_explanation(option.pattern)}',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w800),
                                ),
                              ),
                              IconButton(
                                tooltip: '이 고저로 듣기',
                                onPressed: () => _play(option),
                                icon: const Icon(Icons.volume_up_outlined),
                              ),
                            ]),
                            const SizedBox(height: 8),
                            Center(
                              child: PitchAccentLine(
                                pattern: option.pattern,
                                showParticleDropHint: true,
                              ),
                            ),
                            if (resolution.options.length > 1 &&
                                widget.reference != null) ...[
                              const SizedBox(height: 10),
                              Align(
                                alignment: Alignment.centerRight,
                                child: option.candidateId ==
                                        resolution.active?.candidateId
                                    ? const Text('이 카드에 적용됨',
                                        style: TextStyle(
                                            color: sea,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700))
                                    : TextButton(
                                        onPressed: () => _select(option),
                                        child: const Text('이 카드에 적용'),
                                      ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                if (resolution.options.length > 1 &&
                    widget.reference != null &&
                    resolution.hasSavedSelection)
                  TextButton.icon(
                    onPressed: _clearSelection,
                    icon: const Icon(Icons.restart_alt),
                    label: const Text('이 카드의 고저 선택 초기화'),
                  ),
                const SizedBox(height: 6),
                const Text('표기와 읽기가 정확히 맞는 사전 정보를 사용합니다.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF8E8E93), fontSize: 11)),
              ],
            );
          },
        ),
      );
}

class _KanjiDetailSheet extends StatefulWidget {
  const _KanjiDetailSheet({
    required this.character,
    required this.word,
    required this.pronunciationReference,
    required this.store,
    required this.service,
  });

  final String character;
  final Word word;
  final PronunciationCardRef? pronunciationReference;
  final VocaStore store;
  final KanjiLookupService service;

  @override
  State<_KanjiDetailSheet> createState() => _KanjiDetailSheetState();
}

class _KanjiDetailSheetState extends State<_KanjiDetailSheet> {
  final _pronunciationResolver =
      PronunciationResolver(PronunciationPackStore());
  final _pronunciationSelections = PronunciationSelectionStore();
  late final List<String> _termKanji;
  late String _character;
  late int _kanjiIndex;
  late Future<KoreanHanjaEntry?> korean;
  late Future<JapaneseKanjiEntry?> japanese;
  bool get isKanjiDetail =>
      _character.runes.length == 1 && isHanCharacter(_character);
  bool get _canMoveToPreviousKanji => _kanjiIndex > 0;
  bool get _canMoveToNextKanji =>
      _kanjiIndex >= 0 && _kanjiIndex < _termKanji.length - 1;

  @override
  void initState() {
    super.initState();
    _termKanji = widget.word.term.runes
        .map(String.fromCharCode)
        .where(isHanCharacter)
        .toList(growable: false);
    _character = widget.character;
    _kanjiIndex = _termKanji.indexOf(_character);
    _refreshKanjiLookups();
    unawaited(_loadPronunciationSelections());
  }

  void _refreshKanjiLookups() {
    korean = isKanjiDetail
        ? widget.service.lookupKorean(_character)
        : Future<KoreanHanjaEntry?>.value(null);
    japanese = isKanjiDetail
        ? widget.service.lookupJapanese(_character)
        : Future<JapaneseKanjiEntry?>.value(null);
  }

  void _moveKanji(int delta) {
    final nextIndex = movedStudyDetailKanjiIndex(
      currentIndex: _kanjiIndex,
      count: _termKanji.length,
      delta: delta,
    );
    if (nextIndex == _kanjiIndex) return;
    setState(() {
      _kanjiIndex = nextIndex;
      _character = _termKanji[nextIndex];
      _refreshKanjiLookups();
    });
  }

  Future<void> _loadPronunciationSelections() async {
    await _pronunciationSelections.load();
    if (mounted) setState(() {});
  }

  Future<PitchAccentResolution> _pitchAccentResolution() => resolvePitchAccent(
        term: widget.word.term,
        reading: widget.word.reading,
        resolver: _pronunciationResolver,
        selections: _pronunciationSelections,
        reference: widget.pronunciationReference,
      );

  Future<void> _showPitchAccentDetails() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (_) => _PitchAccentDetailSheet(
        word: widget.word,
        reference: widget.pronunciationReference,
      ),
    );
  }

  void showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(milliseconds: 1400),
      ),
    );
  }

  Future<void> copyCharacter() async {
    await Clipboard.setData(ClipboardData(text: _character));
    showMessage('“$_character” 복사 완료');
  }

  Future<void> openNaver() async {
    final uri = naverHanjaSearchUri(_character);
    if (widget.store.openDictionaryInApp && !kIsWeb) {
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => InAppBrowserPage(
            uri: uri,
            title: '네이버 한자사전',
          ),
        ),
      );
      return;
    }
    final opened = await openExternalUrl(uri);
    if (!opened) showMessage('네이버 한자사전을 열 수 없습니다.');
  }

  Future<void> openTongHanja() async {
    final uri = tongHanjaSearchUri(_character);
    if (widget.store.openDictionaryInApp && !kIsWeb) {
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => InAppBrowserPage(
            uri: uri,
            title: '통용한자',
            enableTongHanjaTextSearch: true,
          ),
        ),
      );
      return;
    }
    final opened = await openExternalUrl(uri);
    if (!opened) showMessage('통용한자 검색을 열 수 없습니다.');
  }

  Future<void> openNihongoKanji() async {
    final uri = nihongoKanjiSearchUri(_character);
    if (widget.store.openDictionaryInApp && !kIsWeb) {
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute(
          builder: (_) => InAppBrowserPage(
            uri: uri,
            title: '일본어 한자 공부방',
          ),
        ),
      );
      return;
    }
    final opened = await openExternalUrl(uri);
    if (!opened) showMessage('일본어 한자 공부방 검색을 열 수 없습니다.');
  }

  Future<void> openChatGpt() async {
    await openChatGptPrompt(buildChatGptKanjiPrompt(
      template: widget.store.chatGptKanjiPromptTemplate,
      character: _character,
      term: widget.word.term,
      reading: widget.word.reading,
      meaning: widget.word.meaning,
    ));
  }

  Future<void> openChatGptWord() async {
    await openChatGptPrompt(buildChatGptWordPrompt(
      template: widget.store.chatGptWordPromptTemplate,
      term: widget.word.term,
      reading: widget.word.reading,
      meaning: widget.word.meaning,
    ));
  }

  Future<void> openChatGptMeaningOrigin() async {
    await openChatGptPrompt(buildChatGptMeaningOriginPrompt(
      term: widget.word.term,
      reading: widget.word.reading,
      meaning: widget.word.meaning,
    ));
  }

  Future<void> openChatGptExamples() async {
    await openChatGptPrompt(buildChatGptExamplePrompt(
      term: widget.word.term,
      reading: widget.word.reading,
      meaning: widget.word.meaning,
    ));
  }

  Future<void> _speakWordPronunciation() async {
    try {
      final active = cachedPitchAccent(
        term: widget.word.term,
        reading: widget.word.reading,
      );
      if (active != null &&
          await playJapanesePitchAccent(
            reading: active.pattern.reading,
            accentPosition: active.pattern.accentPosition,
            moraCount: active.pattern.morae.length,
          )) {
        return;
      }
    } catch (_) {
      // Optional downloaded audio must not stop the device TTS fallback.
    }
    await speakStudySpeechRequest(studySpeechRequestForWord(
      term: widget.word.term,
      reading: widget.word.reading,
    ));
  }

  Widget _pitchAccent() => FutureBuilder<PitchAccentResolution>(
        future: _pitchAccentResolution(),
        builder: (context, snapshot) {
          final resolution = snapshot.data;
          if (resolution == null) {
            return const SizedBox.shrink();
          }
          if (resolution.options.isEmpty) {
            return const Padding(
              padding: EdgeInsets.only(top: 10),
              child: Text(
                '고저 정보 없음',
                style: TextStyle(color: Color(0xFF8E8E93), fontSize: 11),
              ),
            );
          }
          return Padding(
            padding: const EdgeInsets.only(top: 10),
            child: TextButton(
              onPressed: _showPitchAccentDetails,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                minimumSize: Size.zero,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (resolution.active case final active?)
                    PitchAccentLine(pattern: active.pattern),
                  Text(
                    resolution.options.length == 1
                        ? '일본어 높낮이 보기'
                        : '고저 후보 ${resolution.options.length}개 보기',
                    style:
                        const TextStyle(color: Color(0xFF8E8E93), fontSize: 11),
                  ),
                ],
              ),
            ),
          );
        },
      );

  Widget _pronunciationChoiceButton() => FutureBuilder<PitchAccentResolution>(
        future: _pitchAccentResolution(),
        builder: (context, snapshot) {
          final resolution = snapshot.data;
          if (widget.pronunciationReference == null ||
              resolution == null ||
              resolution.options.length < 2) {
            return const SizedBox.shrink();
          }
          return Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton.icon(
              onPressed: _showPitchAccentDetails,
              icon: const Icon(Icons.tune_outlined, size: 18),
              label: Text(resolution.requiresSelection ? '고저 선택 필요' : '고저 설정'),
            ),
          );
        },
      );

  Future<void> openChatGptPrompt(String prompt) async {
    final configured = widget.store.chatGptConversationUrl;
    final uri = Uri.tryParse(configured);
    if (uri == null) {
      showMessage('설정 탭에서 ChatGPT 전용 대화 URL을 먼저 등록해 주세요.');
      return;
    }
    await Clipboard.setData(ClipboardData(text: prompt));
    final inserted = await openChatGptWithPrompt(uri: uri, prompt: prompt);
    if (inserted) {
      showMessage('질문을 복사하고 ChatGPT를 열었습니다. 입력창이 비어 있으면 붙여넣어 주세요.');
      return;
    }
    final opened = await openExternalUrl(uri);
    showMessage(opened
        ? '질문을 복사했습니다. ChatGPT에 붙여넣어 주세요.'
        : '질문은 복사했지만 ChatGPT를 열 수 없습니다.');
  }

  KeyEventResult _handleDetailKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (studyDetailKeyboardCommandFor(event.logicalKey)) {
      case StudyDetailKeyboardCommand.close:
        Navigator.of(context).maybePop();
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.previousKanji:
        _moveKanji(-1);
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.nextKanji:
        _moveKanji(1);
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.searchTongHanja:
        if (isKanjiDetail) unawaited(openTongHanja());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.searchNihongoKanji:
        if (isKanjiDetail) unawaited(openNihongoKanji());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.searchNaverHanja:
        if (isKanjiDetail) unawaited(openNaver());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.askWord:
        unawaited(openChatGptWord());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.askMeaningOrigin:
        unawaited(openChatGptMeaningOrigin());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.askExamples:
        unawaited(openChatGptExamples());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.askKanji:
        if (isKanjiDetail) unawaited(openChatGpt());
        return KeyEventResult.handled;
      case StudyDetailKeyboardCommand.open:
      case null:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) => Focus(
        autofocus: kIsWeb,
        canRequestFocus: kIsWeb,
        onKeyEvent: kIsWeb ? _handleDetailKeyEvent : null,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20,
            18 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (isKanjiDetail)
                  Row(
                    children: [
                      const SizedBox(width: 40),
                      Expanded(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              key: const ValueKey('previous-kanji-detail'),
                              tooltip:
                                  _canMoveToPreviousKanji ? '이전 한자' : null,
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 26,
                                height: 26,
                              ),
                              iconSize: 16,
                              color: const Color(0xFF6E6E73),
                              disabledColor: const Color(0xFFE4E4E7),
                              onPressed: _canMoveToPreviousKanji
                                  ? () => _moveKanji(-1)
                                  : null,
                              icon: Text(
                                '‹',
                                style: TextStyle(
                                  color: _canMoveToPreviousKanji
                                      ? const Color(0xFF6E6E73)
                                      : const Color(0xFFE4E4E7),
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                  height: 1,
                                ),
                              ),
                            ),
                            Text(
                              _character,
                              key: const ValueKey('kanji-detail-character'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: ink,
                                fontSize: 58,
                                fontFamily: japaneseFontFamily(widget.store),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            IconButton(
                              key: const ValueKey('next-kanji-detail'),
                              tooltip: _canMoveToNextKanji ? '다음 한자' : null,
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints.tightFor(
                                width: 26,
                                height: 26,
                              ),
                              iconSize: 16,
                              color: const Color(0xFF6E6E73),
                              disabledColor: const Color(0xFFE4E4E7),
                              onPressed: _canMoveToNextKanji
                                  ? () => _moveKanji(1)
                                  : null,
                              icon: Text(
                                '›',
                                style: TextStyle(
                                  color: _canMoveToNextKanji
                                      ? const Color(0xFF6E6E73)
                                      : const Color(0xFFE4E4E7),
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700,
                                  height: 1,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      SizedBox(
                        width: 40,
                        child: IconButton(
                          key: const ValueKey('copy-kanji-detail'),
                          tooltip: '한자 복사',
                          visualDensity: VisualDensity.compact,
                          onPressed: copyCharacter,
                          icon: const Icon(
                            Icons.copy_outlined,
                            size: 18,
                            color: Color(0xFF8E8E93),
                          ),
                        ),
                      ),
                    ],
                  )
                else
                  Text(
                    _character,
                    key: const ValueKey('kana-word-detail-term'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: ink,
                      fontSize: 58,
                      fontFamily: japaneseFontFamily(widget.store),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                const SizedBox(height: 14),
                if (isKanjiDetail)
                  FutureBuilder<KoreanHanjaEntry?>(
                    future: korean,
                    builder: (context, snapshot) => _KanjiInfoCard(
                      title: '한국식 훈음',
                      key: const ValueKey('korean-hanja-info'),
                      child: snapshot.connectionState != ConnectionState.done
                          ? const _InlineLoading()
                          : snapshot.hasError
                              ? const Text('한국 훈음 사전을 불러오지 못했습니다.')
                              : Text(
                                  snapshot.data?.hunEum ?? '등록된 훈음이 없습니다.',
                                  style: const TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                    ),
                  ),
                if (isKanjiDetail) const SizedBox(height: 10),
                if (isKanjiDetail)
                  FutureBuilder<JapaneseKanjiEntry?>(
                    future: japanese,
                    builder: (context, snapshot) => _KanjiInfoCard(
                      title: '일본어 정보',
                      key: const ValueKey('japanese-kanji-info'),
                      child: snapshot.connectionState != ConnectionState.done
                          ? const _InlineLoading()
                          : snapshot.hasError
                              ? const Text('일본어 정보를 가져오지 못했습니다. 네트워크를 확인해 주세요.')
                              : _JapaneseKanjiDetails(entry: snapshot.data),
                    ),
                  ),
                if (!isKanjiDetail) ...[
                  _KanjiInfoCard(
                    title: '발음',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(widget.word.reading,
                            style: TextStyle(
                              fontSize: 20,
                              fontFamily: japaneseFontFamily(widget.store),
                              fontWeight: FontWeight.w700,
                            )),
                        _pitchAccent(),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  _KanjiInfoCard(
                    title: '뜻',
                    child: Text(widget.word.meaning,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        )),
                  ),
                ],
                const SizedBox(height: 14),
                if (!isKanjiDetail)
                  FilledButton.icon(
                    key: const ValueKey('listen-kana-word-pronunciation'),
                    onPressed: _speakWordPronunciation,
                    icon: const Icon(Icons.volume_up_outlined, size: 18),
                    label: const Text('발음 듣기'),
                  ),
                if (!isKanjiDetail) _pronunciationChoiceButton(),
                if (!isKanjiDetail) const SizedBox(height: 8),
                if (!isKanjiDetail)
                  OutlinedButton.icon(
                    key: const ValueKey('copy-kanji-detail'),
                    onPressed: copyCharacter,
                    icon: const Icon(Icons.copy_outlined, size: 18),
                    label: const Text('단어 복사'),
                  ),
                if (isKanjiDetail) const SizedBox(height: 8),
                if (isKanjiDetail)
                  OutlinedButton.icon(
                    key: const ValueKey('open-tonghanja'),
                    onPressed: openTongHanja,
                    icon: const Icon(Icons.travel_explore_outlined, size: 19),
                    label: Text(kIsWeb
                        ? 'Q  통용한자에서 바로 검색'
                        : '통용한자에서 바로 검색'),
                  ),
                if (isKanjiDetail) const SizedBox(height: 8),
                if (isKanjiDetail)
                  OutlinedButton.icon(
                    key: const ValueKey('open-nihongokanji'),
                    onPressed: openNihongoKanji,
                    icon: const Icon(Icons.menu_book_outlined, size: 19),
                    label: Text(kIsWeb
                        ? 'W  일본어 한자 공부방에서 검색'
                        : '일본어 한자 공부방에서 검색'),
                  ),
                if (isKanjiDetail) const SizedBox(height: 8),
                if (isKanjiDetail)
                  OutlinedButton.icon(
                    key: const ValueKey('open-naver-hanja'),
                    onPressed: openNaver,
                    icon: const Icon(Icons.search, size: 19),
                    label: Text(kIsWeb
                        ? 'E  네이버 한자사전에서 보기'
                        : '네이버 한자사전에서 보기'),
                  ),
                if (kIsWeb && isKanjiDetail) ...[
                  const SizedBox(height: 8),
                  Text(
                    _termKanji.length > 1
                        ? '상세 단축키: ←/→ 한자 이동 (${_kanjiIndex + 1}/${_termKanji.length}) · ↓ 닫기 · Q/W/E 사전 · 1~4 ChatGPT'
                        : '상세 단축키: ↓ 닫기 · Q/W/E 사전 · 1~4 ChatGPT',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Color(0xFF8E8E93),
                      fontSize: 11,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                _ChatGptQuestionSection(
                  showKanjiQuestion: isKanjiDetail,
                  onKanjiQuestion: openChatGpt,
                  onWordQuestion: openChatGptWord,
                  onMeaningOriginQuestion: openChatGptMeaningOrigin,
                  onExamplesQuestion: openChatGptExamples,
                ),
                if (widget.store.chatGptConversationUrl.isEmpty) ...[
                  const SizedBox(height: 6),
                  const Text(
                    '설정 탭에서 전용 ChatGPT 대화 URL을 등록하면 항상 같은 대화방을 엽니다.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF8E8E93), fontSize: 11),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
}

class _ChatGptQuestionSection extends StatelessWidget {
  const _ChatGptQuestionSection({
    required this.showKanjiQuestion,
    required this.onKanjiQuestion,
    required this.onWordQuestion,
    required this.onMeaningOriginQuestion,
    required this.onExamplesQuestion,
  });

  final bool showKanjiQuestion;
  final VoidCallback onKanjiQuestion;
  final VoidCallback onWordQuestion;
  final VoidCallback onMeaningOriginQuestion;
  final VoidCallback onExamplesQuestion;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'ChatGPT에 질문',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 8),
          GridView.count(
            key: const ValueKey('chatgpt-question-grid'),
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            crossAxisCount: 2,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 2.45,
            children: [
              _ChatGptQuestionButton(
                key: const ValueKey('open-chatgpt-word'),
                icon: Icons.auto_awesome,
                label: kIsWeb ? '1  이 단어를 질문' : '이 단어를 질문',
                onPressed: onWordQuestion,
              ),
              _ChatGptQuestionButton(
                key: const ValueKey('open-chatgpt-meaning-origin'),
                icon: Icons.account_tree_outlined,
                label: kIsWeb ? '2  왜 이런 뜻?' : '왜 이런 뜻?',
                onPressed: onMeaningOriginQuestion,
              ),
              _ChatGptQuestionButton(
                key: const ValueKey('open-chatgpt-examples'),
                icon: Icons.format_quote_outlined,
                label: kIsWeb ? '3  예문 10개' : '예문 10개',
                onPressed: onExamplesQuestion,
              ),
              if (showKanjiQuestion)
                _ChatGptQuestionButton(
                  key: const ValueKey('open-chatgpt-kanji'),
                  icon: Icons.translate,
                  label: kIsWeb ? '4  이 한자를 질문' : '이 한자를 질문',
                  onPressed: onKanjiQuestion,
                )
              else
                const SizedBox(
                  key: ValueKey('open-chatgpt-kanji-placeholder'),
                ),
            ],
          ),
        ],
      );
}

class _ChatGptQuestionButton extends StatelessWidget {
  const _ChatGptQuestionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        label: Text(
          label,
          maxLines: 2,
          textAlign: TextAlign.center,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: ink,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          minimumSize: const Size(0, 44),
          side: const BorderSide(color: Color(0xFFDADCE0)),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      );
}

class _KanjiInfoCard extends StatelessWidget {
  const _KanjiInfoCard({
    super.key,
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFFF7F7F8),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0x12000000)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(
                color: Color(0xFF8E8E93),
                fontSize: 11,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 8),
            child,
          ],
        ),
      );
}

class _InlineLoading extends StatelessWidget {
  const _InlineLoading();

  @override
  Widget build(BuildContext context) => const Row(
        children: [
          SizedBox.square(
            dimension: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          SizedBox(width: 10),
          Text('불러오는 중...'),
        ],
      );
}

class _JapaneseKanjiDetails extends StatelessWidget {
  const _JapaneseKanjiDetails({required this.entry});

  final JapaneseKanjiEntry? entry;

  @override
  Widget build(BuildContext context) {
    final value = entry;
    if (value == null) return const Text('등록된 일본어 정보가 없습니다.');
    final rows = <(String, List<String>)>[
      ('음독', value.onReadings),
      ('훈독', value.kunReadings),
      ('영문 뜻', value.meanings),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final row in rows)
          if (row.$2.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text('${row.$1}: ${row.$2.join(', ')}'),
            ),
        if (rows.every((row) => row.$2.isEmpty)) const Text('표시할 정보가 없습니다.'),
      ],
    );
  }
}

class _SwipeHint extends StatelessWidget {
  const _SwipeHint({
    required this.label,
    required this.color,
    this.icon,
    this.progress = 0,
    this.leadingIcon = true,
  });

  final IconData? icon;
  final String label;
  final Color color;
  final double progress;
  final bool leadingIcon;

  @override
  Widget build(BuildContext context) {
    final clamped = progress.clamp(0.0, 1.0);
    final foregroundAlpha = _lerpDouble(.50, .94, clamped);
    final backgroundAlpha = _lerpDouble(.07, .18, clamped);
    final scale = _lerpDouble(1.0, 1.08, clamped);
    final iconWidget = icon == null
        ? null
        : Icon(
            icon,
            size: _lerpDouble(20, 24, clamped),
            color: color.withValues(alpha: foregroundAlpha),
          );
    final labelWidget = AnimatedDefaultTextStyle(
      duration: const Duration(milliseconds: 90),
      style: TextStyle(
        color: color.withValues(alpha: foregroundAlpha),
        fontSize: _lerpDouble(12, 15, clamped),
        fontWeight: FontWeight.w900,
        letterSpacing: -.1,
      ),
      child: Text(label),
    );
    final children = iconWidget == null
        ? <Widget>[labelWidget]
        : leadingIcon
            ? <Widget>[iconWidget, const SizedBox(width: 3), labelWidget]
            : <Widget>[labelWidget, const SizedBox(width: 3), iconWidget];
    return AnimatedScale(
      scale: scale,
      duration: const Duration(milliseconds: 90),
      curve: Curves.easeOutCubic,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 90),
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: color.withValues(alpha: backgroundAlpha),
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
            color: color.withValues(alpha: _lerpDouble(.10, .36, clamped)),
          ),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: children),
      ),
    );
  }
}

class QuizPage extends StatefulWidget {
  const QuizPage({
    super.key,
    required this.store,
    this.words,
    this.bookId,
    this.sessionIndexes = const [],
  });
  final VocaStore store;
  final List<Word>? words;
  final String? bookId;
  final List<int> sessionIndexes;

  @override
  State<QuizPage> createState() => _QuizPageState();
}

class _QuizPageState extends State<QuizPage> {
  final controller = TextEditingController();
  late final List<Word> queue;
  late final int total;
  final reviewed = <String>{};
  var correct = 0;
  var feedback = '';
  var waiting = false;

  @override
  void initState() {
    super.initState();
    queue = List.of(widget.words ?? widget.store.nextWords())..shuffle();
    total = queue.length;
  }

  Future<void> check({bool dontKnow = false}) async {
    if (waiting) {
      setState(() {
        waiting = false;
        feedback = '';
        controller.clear();
      });
      return;
    }
    final input = controller.text.trim();
    if (!dontKnow && input.isEmpty) return;
    final word = queue.removeAt(0);
    final isCorrect =
        !dontKnow && word.meaning.toLowerCase().contains(input.toLowerCase());
    if (isCorrect) {
      correct++;
      await widget.store.mark(
        word,
        StudyState.memorized,
        bookId: widget.bookId,
        sessionIndexes: widget.sessionIndexes,
      );
      feedback = '정답이에요!\n${word.meaning}  [${word.reading}]';
    } else {
      reviewed.add(word.term);
      await widget.store.mark(
        word,
        StudyState.review,
        bookId: widget.bookId,
        sessionIndexes: widget.sessionIndexes,
      );
      queue.insert(
          queue.isEmpty ? 0 : Random().nextInt(queue.length) + 1, word);
      feedback = '다시 만나볼게요.\n정답: ${word.meaning}  [${word.reading}]';
    }
    waiting = true;
    if (queue.isEmpty) {
      if (widget.bookId != null && widget.sessionIndexes.isNotEmpty) {
        await widget.store
            .completeSessions(widget.bookId!, widget.sessionIndexes);
      } else {
        await widget.store.completeCurrentSession();
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (queue.isEmpty) {
      return ResultPage(
          total: total,
          success: correct,
          review: reviewed.length,
          title: '퀴즈 완료');
    }
    final word = queue.first;
    return Scaffold(
      appBar: AppBar(title: const Text('타이핑 퀴즈'), backgroundColor: mist),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        LinearProgressIndicator(
            value: correct / total, borderRadius: BorderRadius.circular(10)),
        const SizedBox(height: 36),
        Card(
            child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(children: [
                  Text(word.term,
                      style: const TextStyle(
                          color: ink,
                          fontSize: 34,
                          fontWeight: FontWeight.w800)),
                  if (word.example.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    Text(word.example,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.black54))
                  ],
                ]))),
        const SizedBox(height: 20),
        TextField(
            controller: controller,
            enabled: !waiting,
            autofocus: true,
            onSubmitted: (_) => check(),
            decoration: const InputDecoration(hintText: '뜻을 입력하세요')),
        const SizedBox(height: 14),
        FilledButton(
            onPressed: check,
            child: Padding(
                padding: const EdgeInsets.all(14),
                child: Text(waiting ? '다음 문제' : '정답 확인'))),
        if (!waiting)
          TextButton(
              onPressed: () => check(dontKnow: true),
              child: const Text('모르겠어요')),
        if (feedback.isNotEmpty)
          Padding(
              padding: const EdgeInsets.only(top: 18),
              child: Text(feedback,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 17, height: 1.6, fontWeight: FontWeight.w600))),
      ]),
    );
  }
}

class ResultPage extends StatelessWidget {
  const ResultPage(
      {super.key,
      required this.total,
      required this.success,
      required this.review,
      required this.title});
  final int total;
  final int success;
  final int review;
  final String title;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
            child: Center(
                child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            const Icon(Icons.auto_awesome, color: coral, size: 54),
            const SizedBox(height: 20),
            Text(title,
                style: const TextStyle(
                    color: ink, fontSize: 30, fontWeight: FontWeight.w800)),
            const SizedBox(height: 12),
            Text('${total == 0 ? 0 : (success / total * 100).round()}%',
                style: const TextStyle(
                    color: sea, fontSize: 60, fontWeight: FontWeight.w900)),
            Text('알겠어요 $success개  ·  다시 보기 $review개',
                style: const TextStyle(color: Colors.black54)),
            const SizedBox(height: 34),
            FilledButton.icon(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.home),
                label: const Text('메인으로')),
          ]),
        ))),
      );
}

class LegacyBooksPage extends StatelessWidget {
  const LegacyBooksPage(
      {super.key, required this.store, required this.refresh});
  final VocaStore store;
  final VoidCallback refresh;

  Future<void> importCsv(BuildContext context) async {
    final result = await FilePicker.platform.pickFiles(
        type: FileType.custom, allowedExtensions: ['csv'], withData: true);
    if (result == null ||
        result.files.single.bytes == null ||
        !context.mounted) {
      return;
    }
    final words = parseWordsCsv(
        utf8.decode(result.files.single.bytes!, allowMalformed: true));
    if (words.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('읽을 수 있는 단어가 없습니다.')));
      return;
    }
    final name = await _askText(
        context,
        '단어장 이름',
        result.files.single.name
            .replaceAll(RegExp(r'\.csv$', caseSensitive: false), ''));
    if (name == null) return;
    await store.addBook(name, words);
    refresh();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: mist,
        appBar: AppBar(
            title: const Text('내 단어장',
                style: TextStyle(fontWeight: FontWeight.w800)),
            backgroundColor: mist,
            actions: [
              IconButton(
                  onPressed: () async {
                    final name = await _askText(context, '새 단어장', '나의 단어장');
                    if (name == null || name.trim().isEmpty) return;
                    await store.addBook(name, []);
                    refresh();
                  },
                  icon: const Icon(Icons.add),
                  tooltip: '빈 단어장 만들기'),
              IconButton(
                  onPressed: () => importCsv(context),
                  icon: const Icon(Icons.file_upload_outlined),
                  tooltip: 'CSV 가져오기')
            ]),
        body: ListView.separated(
          padding: const EdgeInsets.all(20),
          itemCount: store.books.length,
          separatorBuilder: (_, __) => const SizedBox(height: 12),
          itemBuilder: (context, index) {
            final book = store.books[index];
            final selected = book.id == store.quickBook.id;
            return Card(
                child: ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              leading: CircleAvatar(
                  backgroundColor: selected ? sea : const Color(0xFFE8EFEE),
                  foregroundColor: selected ? Colors.white : ink,
                  child: const Icon(Icons.menu_book)),
              title: Text(book.name,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(
                  '${book.words.length}개 단어 · ${store.completedCount(book)}/${store.sessionCount(book)} 세션'),
              trailing: book.id == 'default'
                  ? (selected
                      ? const Icon(Icons.check_circle, color: sea)
                      : null)
                  : PopupMenuButton<String>(
                      onSelected: (value) async {
                        if (value == 'select') {
                          await store.selectQuickBook(book.id);
                        }
                        if (value == 'delete') {
                          final confirmed = await showDialog<bool>(
                                context: context,
                                builder: (dialogContext) => AlertDialog(
                                  title: const Text('단어장을 삭제할까요?'),
                                  content: Text(
                                      '“${book.name}”과(와) 해당 학습 기록이 모든 기기에서 삭제됩니다.\n\n삭제 전 상태는 계정의 단어장 복원 보관함에서 복원할 수 있습니다.'),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(dialogContext, false),
                                      child: const Text('취소'),
                                    ),
                                    FilledButton(
                                      style: FilledButton.styleFrom(
                                          backgroundColor: coral),
                                      onPressed: () =>
                                          Navigator.pop(dialogContext, true),
                                      child: const Text('삭제'),
                                    ),
                                  ],
                                ),
                              ) ??
                              false;
                          if (confirmed) await store.deleteBook(book.id);
                        }
                        refresh();
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                            value: 'select', child: Text('빠른 학습으로 선택')),
                        PopupMenuItem(value: 'delete', child: Text('삭제'))
                      ],
                    ),
              onTap: () async {
                await store.selectQuickBook(book.id);
                if (!context.mounted) return;
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => BookDetailPage(
                      store: store,
                      bookId: book.id,
                      onChanged: refresh,
                    ),
                  ),
                );
                refresh();
              },
            ));
          },
        ),
        floatingActionButton: FloatingActionButton.extended(
            onPressed: () => importCsv(context),
            icon: const Icon(Icons.add),
            label: const Text('CSV 가져오기')),
      );
}

class DictionaryPage extends StatefulWidget {
  const DictionaryPage({super.key, required this.store, required this.refresh});

  final VocaStore store;
  final VoidCallback refresh;

  @override
  State<DictionaryPage> createState() => _DictionaryPageState();
}

class _DictionaryPageState extends State<DictionaryPage> {
  final _query = TextEditingController();
  bool _favoritesOnly = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<(Word, WordBook)> get _results {
    final rows = <(Word, WordBook)>[];
    final query = _query.text.trim().toLowerCase();
    for (final book in widget.store.books) {
      for (final word in book.words) {
        if (_favoritesOnly && !word.isFavorite) continue;
        if (query.isNotEmpty &&
            ![word.term, word.reading, word.meaning, word.example]
                .join(' ')
                .toLowerCase()
                .contains(query)) {
          continue;
        }
        rows.add((word, book));
      }
    }
    if (_favoritesOnly) {
      rows.sort((a, b) => (b.$1.favoriteUpdatedAt ?? DateTime(1970))
          .compareTo(a.$1.favoriteUpdatedAt ?? DateTime(1970)));
    }
    return rows;
  }

  Future<void> _toggle(Word word, String bookId) async {
    await widget.store.setWordFavorite(word, !word.isFavorite, bookId: bookId);
    if (!mounted) return;
    setState(() {});
    widget.refresh();
  }

  Future<void> _showDetails(Word word, WordBook book) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheetContext) => _WordDetailSheet(
        word: word,
        book: book,
        store: widget.store,
        onChanged: () {
          if (!mounted) return;
          setState(() {});
          widget.refresh();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: TextField(
              controller: _query,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                hintText: '단어·발음·뜻 검색',
                suffixIcon: _query.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () {
                          _query.clear();
                          setState(() {});
                        },
                      ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('전체 단어')),
                ButtonSegment(value: true, label: Text('★ 즐겨찾기')),
              ],
              selected: {_favoritesOnly},
              onSelectionChanged: (value) =>
                  setState(() => _favoritesOnly = value.first),
            ),
          ),
          Expanded(
            child: _results.isEmpty
                ? const Center(child: Text('검색 결과가 없습니다'))
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: _results.length,
                    itemBuilder: (_, index) {
                      final (word, book) = _results[index];
                      return Card(
                        child: ListTile(
                          onTap: () => _showDetails(word, book),
                          title: Text(word.term,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w800)),
                          subtitle: Text(
                            '${word.reading}\n${word.meaning}\n${book.name}',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: IconButton(
                            tooltip: word.isFavorite ? '즐겨찾기 해제' : '즐겨찾기',
                            icon: FavoriteStarIcon(selected: word.isFavorite),
                            onPressed: () => _toggle(word, book.id),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      );
}

class _WordDetailSheet extends StatefulWidget {
  const _WordDetailSheet({
    required this.word,
    required this.book,
    required this.store,
    required this.onChanged,
  });

  final Word word;
  final WordBook book;
  final VocaStore store;
  final VoidCallback onChanged;

  @override
  State<_WordDetailSheet> createState() => _WordDetailSheetState();
}

class _WordDetailSheetState extends State<_WordDetailSheet> {
  late Word word;

  @override
  void initState() {
    super.initState();
    word = widget.word;
  }

  Future<void> _toggleFavorite() async {
    await widget.store
        .setWordFavorite(word, !word.isFavorite, bookId: widget.book.id);
    if (!mounted) return;
    setState(() {});
    widget.onChanged();
  }

  RelatedWordRef get _relationReference =>
      RelatedWordRef(bookId: widget.book.id, wordId: word.id);

  Future<void> _editRelatedWords() async {
    await showRelatedWordPicker(
      context,
      store: widget.store,
      source: _relationReference,
    );
    if (mounted) setState(() {});
  }

  Future<void> _edit() async {
    final updated = await _showWordEditor(context, word,
        store: widget.store, bookId: widget.book.id);
    if (!mounted || updated == null) return;
    if (!await _saveEditedWord(context, widget.store, updated, widget.book.id))
      return;
    if (!mounted) return;
    setState(() => word = updated);
    widget.onChanged();
  }

  Widget _section(String label, String value) {
    if (value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: const TextStyle(color: Colors.black54)),
        const SizedBox(height: 5),
        SelectableText(value,
            style: const TextStyle(fontSize: 16, height: 1.4)),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: SingleChildScrollView(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Text(word.term,
                    style: const TextStyle(
                        fontSize: 32, fontWeight: FontWeight.w900)),
              ),
              IconButton(
                tooltip: word.isFavorite ? '즐겨찾기 해제' : '즐겨찾기',
                icon: FavoriteStarIcon(selected: word.isFavorite),
                onPressed: _toggleFavorite,
              ),
              IconButton(
                tooltip: '단어 복사',
                icon: const Icon(Icons.copy_outlined),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: word.term));
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('단어를 복사했어요')),
                  );
                },
              ),
              IconButton(
                tooltip: '수정',
                icon: const Icon(Icons.edit_outlined),
                onPressed: _edit,
              ),
            ]),
            _section('발음', word.reading),
            _section('뜻', word.meaning),
            _section('예문', word.example),
            _section('예문 뜻', word.exampleMeaning),
            _section('설명', word.explanation),
            RelatedWordsPanel(
              store: widget.store,
              source: _relationReference,
              currentScope: null,
              scopeOnly: false,
              onScopeOnlyChanged: (_) {},
              onManage: _editRelatedWords,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: () => speakStudySpeechRequest(
                studySpeechRequestForWord(
                  term: word.term,
                  reading: word.reading,
                ),
              ),
              icon: const Icon(Icons.volume_up_outlined),
              label: const Text('발음 듣기'),
            ),
          ]),
        ),
      );
}

class BooksPage extends StatefulWidget {
  const BooksPage({super.key, required this.store, required this.refresh});

  final VocaStore store;
  final VoidCallback refresh;

  @override
  State<BooksPage> createState() => _BooksPageState();
}

class _SmoothBookExpansion extends StatelessWidget {
  const _SmoothBookExpansion({
    required this.expanded,
    required this.child,
  });

  final bool expanded;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: Duration(milliseconds: expanded ? 260 : 180),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeInCubic,
        transitionBuilder: (child, animation) {
          final curved = CurvedAnimation(
            parent: animation,
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          );
          return SizeTransition(
            sizeFactor: curved,
            alignment: Alignment.topCenter,
            child: FadeTransition(
              opacity: curved,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, -0.04),
                  end: Offset.zero,
                ).animate(curved),
                child: child,
              ),
            ),
          );
        },
        child: expanded
            ? KeyedSubtree(
                key: const ValueKey('expanded-book-sessions'),
                child: child,
              )
            : const SizedBox(
                key: ValueKey('collapsed-book-sessions'),
                height: 0,
              ),
      );
}

class _SessionProgressSubtitle extends StatelessWidget {
  const _SessionProgressSubtitle({
    required this.store,
    required this.book,
    required this.session,
  });

  final VocaStore store;
  final WordBook book;
  final StudySession session;

  @override
  Widget build(BuildContext context) {
    final active = store.getActiveStudyForSession(book.id, session.index);
    final total = active?.total ?? 0;
    final learned = active?.memorized ?? 0;
    final progress = total <= 0 ? 0.0 : (learned / total).clamp(0.0, 1.0);
    return Column(
      key: ValueKey('session-progress-${book.id}-${session.index}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('${session.memorizedCount}/${session.words.length} 단어'),
        if (active != null) ...[
          const SizedBox(height: 7),
          Row(children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  minHeight: 5,
                  value: progress,
                  backgroundColor: const Color(0xFFE5E5EA),
                  valueColor: const AlwaysStoppedAnimation<Color>(sea),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '$learned/$total',
              style: const TextStyle(
                color: Color(0xFF8E8E93),
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          ]),
        ],
      ],
    );
  }
}

class _BooksPageState extends State<BooksPage> {
  var editMode = false;
  var searchQuery = '';
  final searchController = TextEditingController();
  final expandedBookIds = <String>{};
  Timer? searchTimer;
  late WordSearchSession searchSession;
  List<WordSearchHit> searchResults = const [];

  @override
  void initState() {
    super.initState();
    searchSession = widget.store.wordSearch.createSession();
  }

  @override
  void didUpdateWidget(covariant BooksPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.store, widget.store)) {
      searchSession = widget.store.wordSearch.createSession();
      searchResults = const [];
    }
  }

  @override
  void dispose() {
    searchTimer?.cancel();
    searchController.dispose();
    super.dispose();
  }

  void onSearchChanged(String value) {
    searchTimer?.cancel();
    setState(() => searchQuery = value);
    if (value.trim().isEmpty) {
      searchSession.reset();
      setState(() => searchResults = const []);
      return;
    }
    searchTimer = Timer(const Duration(milliseconds: 120), runSearch);
  }

  void runSearch() {
    final results = searchSession.search(searchQuery);
    if (mounted) setState(() => searchResults = results);
  }

  void startCustomOrder() {
    searchTimer?.cancel();
    searchController.clear();
    searchSession.reset();
    setState(() {
      searchQuery = '';
      searchResults = const [];
      editMode = true;
    });
  }

  Future<void> sortByName() async {
    await widget.store.sortBooksByName();
    if (!mounted) return;
    if (searchQuery.trim().isNotEmpty) runSearch();
    widget.refresh();
  }

  Future<void> editWord(Word word, String bookId) async {
    final updated = await _showWordEditor(context, word,
        store: widget.store, bookId: bookId);
    if (!mounted || updated == null) return;
    if (!await _saveEditedWord(context, widget.store, updated, bookId)) return;
    if (!mounted) return;
    if (searchQuery.trim().isNotEmpty) runSearch();
    widget.refresh();
  }

  Future<void> renameBook(WordBook book) async {
    final name = await _askText(context, '단어장 이름', book.name);
    if (!mounted || name == null || name.trim().isEmpty) return;
    final updated = WordBook.fromJson(book.toJson())..name = name.trim();
    await widget.store.updateBook(updated);
    if (!mounted) return;
    if (searchQuery.trim().isNotEmpty) runSearch();
    widget.refresh();
  }

  Future<void> toggleFavorite(WordBook book) async {
    final updated = WordBook.fromJson(book.toJson())
      ..isFavorite = !book.isFavorite;
    await widget.store.updateBook(updated);
    if (!mounted) return;
    setState(() {});
    widget.refresh();
  }

  Future<void> confirmDelete(WordBook book) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded, color: coral, size: 32),
        title: const Text('단어장을 삭제할까요?'),
        content: Text(
            '“${book.name}”\n${book.words.length}개 단어와 이 단어장의 학습 기록이 모든 기기에서 삭제됩니다.\n\n삭제 전 상태는 계정의 단어장 복원 보관함에 남아 나중에 복원할 수 있습니다.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('취소')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: coral),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await widget.store.deleteBook(book.id);
    if (!mounted) return;
    if (searchQuery.trim().isNotEmpty) runSearch();
    widget.refresh();
  }

  Future<void> showAddOptions() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              leading: const Icon(Icons.create_new_folder_outlined),
              title: const Text('새 단어장 만들기'),
              onTap: () => Navigator.pop(context, 'new'),
            ),
            ListTile(
              leading: const Icon(Icons.upload_file_outlined),
              title: const Text('CSV/Excel 가져오기'),
              subtitle: const Text('.csv, .xlsx'),
              onTap: () => Navigator.pop(context, 'import'),
            ),
            ListTile(
              leading: const Icon(Icons.table_chart_outlined),
              title: const Text('Google 스프레드시트 가져오기'),
              subtitle: const Text('공유 링크 또는 CSV 링크'),
              onTap: () => Navigator.pop(context, 'sheets'),
            ),
          ]),
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'new') await addBook();
    if (action == 'import') await importFile();
    if (action == 'sheets') await importGoogleSheet();
  }

  Future<void> addBook() async {
    final name = await _askText(context, '새 단어장', '나의 단어장');
    if (!mounted || name == null || name.trim().isEmpty) return;
    await widget.store.addBook(name, []);
    if (!mounted) return;
    widget.refresh();
  }

  Future<void> importFile() async {
    final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['csv', 'xlsx'],
        withData: true);
    if (result == null || result.files.single.bytes == null || !mounted) return;
    final file = result.files.single;
    final extension = file.extension?.toLowerCase();
    WordImportResult importResult;
    try {
      importResult = extension == 'xlsx'
          ? parseWordImportXlsx(file.bytes!)
          : parseWordImportCsv(utf8.decode(file.bytes!, allowMalformed: true));
    } catch (_) {
      importResult = const WordImportResult(words: []);
    }
    final words = importResult.words;
    if (words.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('읽을 수 있는 단어가 없습니다. 파일 양식을 확인해 주세요.')));
      return;
    }
    final name = await _askText(
        context,
        '단어장 이름',
        file.name
            .replaceAll(RegExp(r'\.(csv|xlsx)$', caseSensitive: false), ''));
    if (!mounted || name == null) return;
    final book = await widget.store.addBook(name, words);
    final relatedCount =
        await _addImportedRelations(book, importResult.relations);
    if (!mounted) return;
    widget.refresh();
    if (importResult.relations.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:
            Text('단어 ${words.length}개를 가져왔고 관련 단어 $relatedCount개를 연결했습니다.'),
      ));
    }
  }

  Future<void> importGoogleSheet() async {
    final url = await _askText(
      context,
      'Google 스프레드시트 링크 붙여넣기',
      '',
    );
    if (!mounted || url == null || url.trim().isEmpty) return;

    GoogleSheetsImportDownload download;
    try {
      download = await GoogleSheetsImporter().download(url);
    } on GoogleSheetsImportException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error.message)));
      return;
    }
    if (!mounted) return;

    final confirmed = await _confirmGoogleSheetImport(download);
    if (!mounted || confirmed != true) return;
    final name = await _askText(
      context,
      '단어장 이름',
      download.source.suggestedBookName,
    );
    if (!mounted || name == null || name.trim().isEmpty) return;
    final book = await widget.store.addBook(name, download.importResult.words);
    final relatedCount =
        await _addImportedRelations(book, download.importResult.relations);
    if (!mounted) return;
    widget.refresh();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
        '단어 ${book.words.length}개를 가져왔고 관련 단어 $relatedCount개를 연결했습니다.',
      ),
    ));
  }

  Future<bool?> _confirmGoogleSheetImport(
    GoogleSheetsImportDownload download,
  ) =>
      showDialog<bool>(
        context: context,
        builder: (context) {
          final sample = download.importResult.words.take(5).toList();
          return AlertDialog(
            title: const Text('가져오기 미리보기'),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('단어 ${download.importResult.words.length}개'),
                  Text(
                      '관련 단어 연결 후보 ${download.importResult.relations.length}개'),
                  Text('건너뛴 행 ${download.skippedRows}개'),
                  const SizedBox(height: 12),
                  const Text('처음 5개',
                      style: TextStyle(fontWeight: FontWeight.w700)),
                  const SizedBox(height: 4),
                  ...sample.map((word) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                            '${word.term} · ${word.reading} · ${word.meaning}'),
                      )),
                  const SizedBox(height: 8),
                  const Text(
                    '가져오면 앱 단어장으로 복사됩니다. 이후 시트를 수정하거나 삭제해도 이 단어장은 사라지지 않습니다.',
                    style: TextStyle(color: Color(0xFF6E6E73), fontSize: 12),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('취소'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('가져오기'),
              ),
            ],
          );
        },
      );
  Future<int> _addImportedRelations(
    WordBook book,
    List<ImportedWordRelation> imports,
  ) async {
    if (imports.isEmpty) return 0;
    final termIndexes = <String, List<int>>{};
    for (var index = 0; index < book.words.length; index++) {
      termIndexes
          .putIfAbsent(book.words[index].term.trim(), () => <int>[])
          .add(index);
    }
    final pairs = <WordRelationPair>[];
    for (final relation in imports) {
      if (relation.sourceWordIndex < 0 ||
          relation.sourceWordIndex >= book.words.length) {
        continue;
      }
      final candidates = termIndexes[relation.targetTerm.trim()];
      if (candidates == null || candidates.length != 1) continue;
      final targetIndex = candidates.single;
      if (targetIndex == relation.sourceWordIndex) continue;
      pairs.add(WordRelationPair(
        RelatedWordRef(
          bookId: book.id,
          wordId: book.words[relation.sourceWordIndex].id,
        ),
        RelatedWordRef(
          bookId: book.id,
          wordId: book.words[targetIndex].id,
        ),
      ));
    }
    return wordRelations.addAll(pairs);
  }

  Future<void> openBook(WordBook book) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BookDetailPage(
            store: widget.store, bookId: book.id, onChanged: widget.refresh),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> openSession(WordBook book, int sessionIndex) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => WordListPage(
          store: widget.store,
          bookId: book.id,
          sessionIndex: sessionIndex,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Widget bookCard(WordBook book, int index) => Padding(
        key: ValueKey(book.id),
        padding: const EdgeInsets.only(bottom: 10),
        child: Card(
          key: ValueKey('book-card-${book.id}'),
          color: isBookCompleted(widget.store, book)
              ? const Color(0xFFEDEDED)
              : Colors.white,
          child: Column(children: [
            SizedBox(
              height: 76,
              child: ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                leading: Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                        color: const Color(0x1A34C759),
                        borderRadius: BorderRadius.circular(12)),
                    child: const Icon(Icons.menu_book_outlined,
                        color: sea, size: 20)),
                title: Text(book.name,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w800)),
                subtitle: Text(
                    '${book.words.length}단어 · ${widget.store.sessionCount(book)}세션',
                    style: const TextStyle(
                        color: Color(0xFF8E8E93), fontSize: 11)),
                trailing: editMode
                    ? Row(mainAxisSize: MainAxisSize.min, children: [
                        IconButton(
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                                width: 34, height: 40),
                            onPressed: () => renameBook(book),
                            icon: const Icon(Icons.edit_outlined,
                                size: 18, color: Color(0xFF8E8E93))),
                        if (book.id != 'default')
                          IconButton(
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                  width: 34, height: 40),
                              onPressed: () => confirmDelete(book),
                              icon: const Icon(Icons.delete_outline,
                                  size: 18, color: coral)),
                        ReorderableDragStartListener(
                          index: index,
                          child: const SizedBox(
                              width: 30,
                              height: 40,
                              child: Icon(Icons.drag_handle,
                                  size: 20, color: Color(0xFF8E8E93))),
                        ),
                      ])
                    : Row(mainAxisSize: MainAxisSize.min, children: [
                        IconButton(
                          key: ValueKey('favorite-${book.id}'),
                          tooltip: book.isFavorite ? '즐겨찾기 해제' : '즐겨찾기',
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints.tightFor(
                              width: 38, height: 40),
                          onPressed: () => toggleFavorite(book),
                          icon: FavoriteStarIcon(
                            selected: book.isFavorite,
                            size: 21,
                          ),
                        ),
                        AnimatedRotation(
                          turns: expandedBookIds.contains(book.id) ? .5 : 0,
                          duration: const Duration(milliseconds: 180),
                          child: const Icon(Icons.keyboard_arrow_down,
                              size: 20, color: Color(0xFF8E8E93)),
                        ),
                      ]),
                onTap: editMode
                    ? null
                    : () => setState(() => expandedBookIds.contains(book.id)
                        ? expandedBookIds.remove(book.id)
                        : expandedBookIds.add(book.id)),
                onLongPress: editMode ? null : importFile,
              ),
            ),
            _SmoothBookExpansion(
              expanded: expandedBookIds.contains(book.id) && !editMode,
              child: Column(children: [
                const Divider(height: 1),
                ...book.sessions(widget.store.sessionSize).map(
                      (session) => Material(
                        color: widget.store
                                .isSessionCompleted(book.id, session.index)
                            ? const Color(0xFFEDEDED)
                            : Colors.transparent,
                        child: ListTile(
                          key: ValueKey(
                              'book-${book.id}-session-${session.index}'),
                          dense: true,
                          contentPadding:
                              const EdgeInsets.only(left: 58, right: 14),
                          title: Text(session.label,
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w700)),
                          subtitle: _SessionProgressSubtitle(
                            store: widget.store,
                            book: book,
                            session: session,
                          ),
                          trailing: const Icon(Icons.chevron_right,
                              color: Color(0xFF8E8E93), size: 18),
                          onTap: () => openSession(book, session.index),
                        ),
                      ),
                    ),
                const Divider(height: 1),
                TextButton.icon(
                  onPressed: () => openBook(book),
                  icon: const Icon(Icons.menu_book_outlined, size: 17),
                  label: const Text('단어장 전체 보기'),
                ),
                const SizedBox(height: 4),
              ]),
            ),
          ]),
        ),
      );

  Widget buildSearchResults() {
    final results = searchResults;
    if (results.isEmpty) {
      return const Center(child: Text('전체 단어장에 검색 결과가 없습니다.'));
    }
    return ListView.separated(
      padding: EdgeInsets.zero,
      itemCount: results.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final hit = results[index];
        final book = hit.book;
        final word = hit.word;
        return Card(
          child: ListTile(
            key: ValueKey('global-search-result-${word.id}'),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
            leading: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                    color: const Color(0x1A34C759),
                    borderRadius: BorderRadius.circular(11)),
                child:
                    const Icon(Icons.menu_book_outlined, color: sea, size: 18)),
            title:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                constraints: const BoxConstraints(maxWidth: 170),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                    color: const Color(0x1A34C759),
                    borderRadius: BorderRadius.circular(99)),
                child: Text(book.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: sea, fontSize: 10, fontWeight: FontWeight.w800)),
              ),
              const SizedBox(height: 4),
              Text(word.term,
                  style: const TextStyle(fontWeight: FontWeight.w800)),
            ]),
            subtitle: Text('${word.reading}\n${word.meaning}'),
            isThreeLine: true,
            trailing: const Icon(Icons.edit_outlined, size: 18),
            onTap: () => editWord(word, book.id),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final searching = searchQuery.trim().isNotEmpty;
    return Scaffold(
      backgroundColor: mist,
      body: Padding(
        padding: const EdgeInsets.fromLTRB(24, 32, 24, 16),
        child: Column(children: [
          Row(children: [
            const Expanded(
                child: Text('단어장',
                    style: TextStyle(
                        color: ink,
                        fontSize: 24,
                        fontWeight: FontWeight.w800))),
            PopupMenuButton<String>(
              tooltip: '단어장 정렬',
              icon: const Icon(Icons.sort, size: 21),
              onSelected: (value) {
                if (value == 'name') sortByName();
                if (value == 'custom') startCustomOrder();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'name', child: Text('이름 오름차순 (가나다/A-Z)')),
                PopupMenuItem(value: 'custom', child: Text('직접 드래그해서 정렬')),
              ],
            ),
            InkWell(
              onTap: () {
                if (editMode) {
                  setState(() => editMode = false);
                } else {
                  startCustomOrder();
                }
              },
              borderRadius: BorderRadius.circular(99),
              child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
                  decoration: BoxDecoration(
                      color: Colors.white,
                      border: Border.all(color: const Color(0x14000000)),
                      borderRadius: BorderRadius.circular(99)),
                  child: Text(editMode ? '완료' : '편집',
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w700))),
            ),
            const SizedBox(width: 8),
            InkWell(
              onTap: showAddOptions,
              borderRadius: BorderRadius.circular(99),
              child: Container(
                  width: 38,
                  height: 38,
                  decoration: const BoxDecoration(
                      color: sea,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                            color: Color(0x4034C759),
                            blurRadius: 8,
                            offset: Offset(0, 3))
                      ]),
                  child: const Icon(Icons.add, color: Colors.white, size: 22)),
            ),
          ]),
          const SizedBox(height: 14),
          TextField(
            key: const ValueKey('global-word-search'),
            controller: searchController,
            enabled: !editMode,
            onChanged: onSearchChanged,
            decoration: InputDecoration(
              hintText: editMode ? '드래그 손잡이로 순서를 바꾸세요' : '전체 단어장에서 검색',
              prefixIcon:
                  Icon(editMode ? Icons.drag_handle : Icons.search, size: 20),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: searching
                ? buildSearchResults()
                : editMode
                    ? ReorderableListView.builder(
                        padding: EdgeInsets.zero,
                        buildDefaultDragHandles: false,
                        proxyDecorator: (child, index, animation) =>
                            AnimatedBuilder(
                          animation: animation,
                          child: child,
                          builder: (context, child) => Transform.scale(
                            scale: 1 + animation.value * .025,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(16),
                              child: Material(
                                color: Colors.transparent,
                                child: child,
                              ),
                            ),
                          ),
                        ),
                        itemCount: widget.store.books.length,
                        onReorderItem: (oldIndex, newIndex) async {
                          await widget.store.reorderBooks(oldIndex, newIndex);
                          if (!mounted) return;
                          setState(() {});
                          widget.refresh();
                        },
                        itemBuilder: (_, index) =>
                            bookCard(widget.store.books[index], index),
                      )
                    : ListView.builder(
                        padding: EdgeInsets.zero,
                        itemCount: widget.store.books.length,
                        itemBuilder: (_, index) =>
                            bookCard(widget.store.books[index], index),
                      ),
          ),
        ]),
      ),
    );
  }
}

class StudyCoursePage extends StatefulWidget {
  const StudyCoursePage({
    super.key,
    required this.store,
    required this.bookId,
  });

  final VocaStore store;
  final String bookId;

  @override
  State<StudyCoursePage> createState() => _StudyCoursePageState();
}

class _StudyCoursePageState extends State<StudyCoursePage> {
  var source = StudyCourseSource.cumulative;
  final _studyLaunchGate = _StudyLaunchGate();

  WordBook get book =>
      widget.store.books.firstWhere((item) => item.id == widget.bookId);

  Future<void> startCourse(StudyCourse course) async {
    await _studyLaunchGate.run(() => _startCourseOnce(course));
  }

  Future<void> _startCourseOnce(StudyCourse course) async {
    final active = widget.store.activeCourseForBook(book.id);
    final sameRange =
        active?.rangeStart == course.start && active?.rangeEnd == course.end;
    if (sameRange) {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => CardStudyPage(store: widget.store, resume: active),
      ));
      if (mounted) setState(() {});
      return;
    }

    final hasProgress = active != null &&
        (active.memorized > 0 ||
            active.reviewed.isNotEmpty ||
            active.queueIds.length < active.total);
    if (hasProgress) {
      final replace = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('현재 묶음세션을 바꿀까요?'),
          content: Text(
            '진행 중인 No.${active.rangeStart}~${active.rangeEnd} 대신 '
            '${course.rangeLabel} 학습을 시작합니다.\n\n'
            '이번 학습 진행만 초기화됩니다. 단어별 암기·복습·정답·오답 기록은 유지됩니다.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('취소'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('교체'),
            ),
          ],
        ),
      );
      if (replace != true) return;
      if (!mounted) return;
    }

    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CardStudyPage(
        store: widget.store,
        words: course.wordsFrom(book),
        bookId: book.id,
        rangeStart: course.start,
        rangeEnd: course.end,
        sourceMode: course.source.name,
        useSavedResume: false,
      ),
    ));
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final courses = source == StudyCourseSource.cumulative
        ? cumulativeStudyCourses(book.words.length)
        : individualStudyCourses(book.words.length);
    final active = widget.store.activeCourseForBook(book.id);

    return Scaffold(
      appBar: AppBar(
        title: Text(book.name,
            style: const TextStyle(fontWeight: FontWeight.w800)),
        backgroundColor: mist,
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: SizedBox(
              width: double.infinity,
              child: SegmentedButton<StudyCourseSource>(
                segments: const [
                  ButtonSegment(
                    value: StudyCourseSource.cumulative,
                    label: Text('묶음세션'),
                    icon: Icon(Icons.stacked_bar_chart),
                  ),
                  ButtonSegment(
                    value: StudyCourseSource.individual,
                    label: Text('50개씩'),
                    icon: Icon(Icons.view_agenda_outlined),
                  ),
                ],
                selected: {source},
                onSelectionChanged: (value) =>
                    setState(() => source = value.first),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 2, 18, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                source == StudyCourseSource.cumulative
                    ? '50개씩 범위를 겹쳐 학습하는 묶음세션이며, 각 범위의 진행은 별도로 계산됩니다.'
                    : '겹치지 않는 50개 구간만 골라 학습합니다.',
                style: const TextStyle(
                  color: Colors.black54,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          Expanded(
            child: courses.isEmpty
                ? const Center(child: Text('단어장이 비어 있습니다.'))
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    itemCount: courses.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final course = courses[index];

                      final isCurrent = active?.rangeStart == course.start &&
                          active?.rangeEnd == course.end;
                      final recordedPasses = widget.store
                          .coursePassesFor(book.id, course.start, course.end);
                      final passes = recordedPasses;
                      final cumulativeMemorized = passes > 0
                          ? course.wordCount
                          : isCurrent
                              ? active!.memorized.clamp(0, active.total)
                              : 0;
                      final currentDone = isCurrent
                          ? (active!.memorized + active.reviewed.length)
                              .clamp(0, active.total)
                          : 0;
                      return Card(
                        color:
                            isCurrent ? const Color(0xFFF0FDF4) : Colors.white,
                        child: InkWell(
                          key: ValueKey('study-course-$index'),
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => startCourse(course),
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Row(
                              children: [
                                Container(
                                  width: 58,
                                  height: 58,
                                  decoration: BoxDecoration(
                                    color: isCurrent
                                        ? const Color(0xFFDCFCE7)
                                        : const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(16),
                                  ),
                                  child: Icon(
                                    isCurrent
                                        ? Icons.play_arrow_rounded
                                        : Icons.menu_book_rounded,
                                    color: isCurrent
                                        ? sea
                                        : const Color(0xFF3B82F6),
                                    size: 31,
                                  ),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(children: [
                                        Expanded(
                                          child: Text(course.rangeLabel,
                                              style: const TextStyle(
                                                  fontSize: 18,
                                                  fontWeight: FontWeight.w900)),
                                        ),
                                        if (isCurrent)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 9, vertical: 5),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFDCFCE7),
                                              borderRadius:
                                                  BorderRadius.circular(99),
                                            ),
                                            child: const Text('진행중',
                                                style: TextStyle(
                                                    color: sea,
                                                    fontSize: 11,
                                                    fontWeight:
                                                        FontWeight.w900)),
                                          ),
                                      ]),
                                      const SizedBox(height: 5),
                                      Text(
                                          '총 ${course.wordCount}개 · 누적 암기 $cumulativeMemorized/${course.wordCount}${passes > 0 ? ' · $passes회독 완료' : ''}',
                                          style: const TextStyle(
                                              color: Colors.black54,
                                              fontWeight: FontWeight.w600)),
                                      if (isCurrent) ...[
                                        const SizedBox(height: 3),
                                        Text(
                                            '이번 학습 $currentDone/${active!.total}',
                                            style: const TextStyle(
                                                color: sea,
                                                fontSize: 12,
                                                fontWeight: FontWeight.w800)),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                const Icon(Icons.chevron_right),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class BookDetailPage extends StatefulWidget {
  const BookDetailPage({
    super.key,
    required this.store,
    required this.bookId,
    required this.onChanged,
  });

  final VocaStore store;
  final String bookId;
  final VoidCallback onChanged;

  @override
  State<BookDetailPage> createState() => _BookDetailPageState();
}

class _BookDetailPageState extends State<BookDetailPage> {
  var searchQuery = '';
  Timer? searchTimer;
  late WordSearchSession searchSession;
  List<Word> searchResults = const [];

  @override
  void initState() {
    super.initState();
    searchSession =
        widget.store.wordSearch.createSession(bookId: widget.bookId);
  }

  @override
  void dispose() {
    searchTimer?.cancel();
    super.dispose();
  }

  WordBook get book =>
      widget.store.books.firstWhere((item) => item.id == widget.bookId);

  Future<void> editWord(Word word) async {
    final updated = await _showWordEditor(context, word,
        store: widget.store, bookId: widget.bookId);
    if (!mounted || updated == null) return;
    if (!await _saveEditedWord(context, widget.store, updated, widget.bookId))
      return;
    widget.onChanged();
    if (!mounted) return;
    if (searchQuery.trim().isNotEmpty) {
      runSearch();
    } else {
      setState(() {});
    }
  }

  void onSearchChanged(String value) {
    searchTimer?.cancel();
    setState(() => searchQuery = value);
    if (value.trim().isEmpty) {
      searchSession.reset();
      setState(() => searchResults = const []);
      return;
    }
    searchTimer = Timer(const Duration(milliseconds: 120), runSearch);
  }

  void runSearch() {
    final results = searchSession
        .search(searchQuery)
        .map((hit) => hit.word)
        .toList(growable: false);
    if (mounted) setState(() => searchResults = results);
  }

  Future<void> rename() async {
    final name = await _askText(context, '단어장 이름', book.name);
    if (name == null || name.trim().isEmpty) return;
    final updated = WordBook.fromJson(book.toJson())..name = name.trim();
    await widget.store.updateBook(updated);
    widget.onChanged();
    if (mounted) setState(() {});
  }

  Future<void> editSession(StudySession session) async {
    final nameController = TextEditingController(text: session.label);
    var size = session.size;
    final result = await showModalBottomSheet<(String, int)?>(
      context: context,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setModalState) => Padding(
          padding: EdgeInsets.fromLTRB(
              20, 22, 20, MediaQuery.viewInsetsOf(context).bottom + 22),
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${session.label} 편집',
                    style: const TextStyle(
                        fontSize: 20, fontWeight: FontWeight.w800)),
                const SizedBox(height: 18),
                TextField(
                    controller: nameController,
                    decoration: const InputDecoration(labelText: '세션 이름')),
                const SizedBox(height: 16),
                Text('단어 수 $size개',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                Slider(
                    value: size.toDouble(),
                    min: 5,
                    max: 100,
                    divisions: 19,
                    label: '$size',
                    onChanged: (value) =>
                        setModalState(() => size = value.round())),
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(
                      child: OutlinedButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('취소'))),
                  const SizedBox(width: 10),
                  Expanded(
                      child: FilledButton(
                          onPressed: () => Navigator.pop(
                              context, (nameController.text.trim(), size)),
                          child: const Text('저장'))),
                ]),
              ]),
        ),
      ),
    );
    nameController.dispose();
    if (result == null) return;
    final updated = WordBook.fromJson(book.toJson());
    updated.sessionOverrides[session.index] = SessionOverride(
      name: result.$1.isEmpty ? null : result.$1,
      size: result.$2,
    );
    await widget.store.updateBook(updated);
    widget.onChanged();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final sessions = book.sessions(widget.store.sessionSize);
    return Scaffold(
      appBar: AppBar(
        title: GestureDetector(
          onTap: rename,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(
                child: Text(book.name,
                    style: const TextStyle(fontWeight: FontWeight.w800))),
            const SizedBox(width: 6),
            const Icon(Icons.edit_outlined, size: 16, color: Colors.black45),
          ]),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => StudyCoursePage(
                  store: widget.store,
                  bookId: book.id,
                ),
              ));
              if (mounted) setState(() {});
            },
            icon: const Icon(Icons.route_outlined, size: 18),
            label: const Text('묶음세션'),
          ),
        ],
        backgroundColor: mist,
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: TextField(
            key: const ValueKey('word-search'),
            onChanged: onSearchChanged,
            decoration: const InputDecoration(
              hintText: '단어·뜻·발음·예문 검색',
              prefixIcon: Icon(Icons.search),
              isDense: true,
            ),
          ),
        ),
        Expanded(
          child: sessions.isEmpty
              ? const Center(child: Text('이 단어장은 비어 있습니다. CSV/Excel을 가져와 주세요.'))
              : searchQuery.trim().isNotEmpty
                  ? searchResults.isEmpty
                      ? const Center(child: Text('검색 결과가 없습니다.'))
                      : ListView.separated(
                          padding: const EdgeInsets.all(16),
                          itemCount: searchResults.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 8),
                          itemBuilder: (context, index) {
                            final word = searchResults[index];
                            return Card(
                              child: ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 16, vertical: 8),
                                title: Text(word.term,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w800)),
                                subtitle:
                                    Text('${word.reading}\n${word.meaning}'),
                                isThreeLine: true,
                                trailing:
                                    const Icon(Icons.edit_outlined, size: 19),
                                onTap: () => editWord(word),
                              ),
                            );
                          },
                        )
                  : ListView.separated(
                      padding: const EdgeInsets.all(16),
                      itemCount: sessions.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        final session = sessions[index];
                        final completed = widget.store
                            .isSessionCompleted(book.id, session.index);
                        return Card(
                            color: completed
                                ? const Color(0xFFF0FDF4)
                                : Colors.white,
                            child: Column(children: [
                              ListTile(
                                contentPadding:
                                    const EdgeInsets.fromLTRB(16, 8, 10, 8),
                                leading: CircleAvatar(
                                  backgroundColor: completed
                                      ? const Color(0xFFDCFCE7)
                                      : const Color(0xFFE5E5EA),
                                  foregroundColor:
                                      completed ? sea : Colors.black45,
                                  child: Icon(completed
                                      ? Icons.check
                                      : Icons.school_outlined),
                                ),
                                title: Text(session.label,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w700)),
                                subtitle: _SessionProgressSubtitle(
                                  store: widget.store,
                                  book: book,
                                  session: session,
                                ),
                                trailing: completed
                                    ? Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 9, vertical: 5),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFDCFCE7),
                                          borderRadius:
                                              BorderRadius.circular(99),
                                        ),
                                        child: const Text('완료',
                                            style: TextStyle(
                                                color: sea,
                                                fontSize: 11,
                                                fontWeight: FontWeight.w800)),
                                      )
                                    : const Icon(Icons.chevron_right),
                                onTap: () async {
                                  await Navigator.push(
                                      context,
                                      MaterialPageRoute(
                                          builder: (_) => WordListPage(
                                              store: widget.store,
                                              bookId: book.id,
                                              sessionIndex: session.index)));
                                  if (mounted) setState(() {});
                                  widget.onChanged();
                                },
                              ),
                              const Divider(height: 1),
                              Row(children: [
                                Expanded(
                                    child: TextButton.icon(
                                  onPressed: () async {
                                    await Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                            builder: (_) => CardStudyPage(
                                                store: widget.store,
                                                words: session.words,
                                                bookId: book.id,
                                                sessionIndexes: [session.index],
                                                useSavedResume: !widget.store
                                                    .isSessionCompleted(book.id,
                                                        session.index))));
                                    if (mounted) setState(() {});
                                  },
                                  icon: const Icon(Icons.style, size: 17),
                                  label: const Text('학습'),
                                )),
                                Expanded(
                                    child: TextButton.icon(
                                        onPressed: () => editSession(session),
                                        icon: const Icon(Icons.edit_outlined,
                                            size: 17),
                                        label: const Text('편집'))),
                              ]),
                            ]));
                      },
                    ),
        ),
      ]),
    );
  }
}

class WordListPage extends StatefulWidget {
  const WordListPage(
      {super.key,
      required this.store,
      required this.bookId,
      required this.sessionIndex});
  final VocaStore store;
  final String bookId;
  final int sessionIndex;

  @override
  State<WordListPage> createState() => _WordListPageState();
}

class _WordListPageState extends State<WordListPage> {
  WordBook get book =>
      widget.store.books.firstWhere((item) => item.id == widget.bookId);
  StudySession get session => book
      .sessions(widget.store.sessionSize)
      .firstWhere((item) => item.index == widget.sessionIndex);

  Future<void> editWord(Word word) async {
    final updated = await _showWordEditor(context, word,
        store: widget.store, bookId: widget.bookId);
    if (!mounted || updated == null) return;
    if (!await _saveEditedWord(context, widget.store, updated, widget.bookId))
      return;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(session.label), backgroundColor: mist),
        body: ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: session.words.length,
          separatorBuilder: (_, __) => const SizedBox(height: 8),
          itemBuilder: (context, index) {
            final word = session.words[index];
            return Card(
                child: ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              title: Text(word.term,
                  style: const TextStyle(fontWeight: FontWeight.w800)),
              subtitle: Text('${word.reading}\n${word.meaning}'),
              isThreeLine: true,
              trailing: _StatePill(state: word.state),
              onTap: () => editWord(word),
            ));
          },
        ),
      );
}

class _StatePill extends StatelessWidget {
  const _StatePill({required this.state});
  final StudyState state;

  @override
  Widget build(BuildContext context) {
    final label = switch (state) {
      StudyState.fresh => '새 단어',
      StudyState.memorized => '외움',
      StudyState.review => '복습'
    };
    final color = switch (state) {
      StudyState.fresh => Colors.black45,
      StudyState.memorized => sea,
      StudyState.review => coral
    };
    return Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
            color: color.withValues(alpha: .12),
            borderRadius: BorderRadius.circular(99)),
        child: Text(label,
            style: TextStyle(
                color: color, fontSize: 11, fontWeight: FontWeight.w700)));
  }
}

class ProgressPage extends StatelessWidget {
  const ProgressPage({super.key, required this.store});
  final VocaStore store;

  @override
  Widget build(BuildContext context) {
    final words = store.books.expand((book) => book.words).toList();
    final memorized =
        words.where((word) => word.state == StudyState.memorized).length;
    final review =
        words.where((word) => word.state == StudyState.review).length;
    return ListView(padding: const EdgeInsets.all(20), children: [
      const Text('학습 기록',
          style:
              TextStyle(color: ink, fontSize: 28, fontWeight: FontWeight.w800)),
      const SizedBox(height: 20),
      Row(children: [
        Expanded(
            child: _Metric(
                label: '연속 학습', value: '${store.streak}일', color: coral)),
        const SizedBox(width: 12),
        Expanded(
            child: _Metric(label: '외운 단어', value: '$memorized', color: sea)),
      ]),
      const SizedBox(height: 12),
      _Metric(label: '다시 볼 단어', value: '$review', color: ink),
      const SizedBox(height: 24),
      const Text('단어장별 진행률',
          style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
      const SizedBox(height: 12),
      ...store.books.map((book) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Card(
                child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(book.name,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w700)),
                          const SizedBox(height: 10),
                          LinearProgressIndicator(
                              value: book.words.isEmpty
                                  ? 0
                                  : book.words
                                          .where((word) =>
                                              word.state ==
                                              StudyState.memorized)
                                          .length /
                                      book.words.length,
                              borderRadius: BorderRadius.circular(10)),
                        ]))),
          )),
    ]);
  }
}

class LegacySettingsPage extends StatelessWidget {
  const LegacySettingsPage(
      {super.key, required this.store, required this.refresh});
  final VocaStore store;
  final VoidCallback refresh;

  @override
  Widget build(BuildContext context) =>
      ListView(padding: const EdgeInsets.all(20), children: [
        const Text('설정',
            style: TextStyle(
                color: ink, fontSize: 28, fontWeight: FontWeight.w800)),
        const SizedBox(height: 20),
        Card(
            child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Column(children: [
              Row(children: [
                const Icon(Icons.view_carousel_outlined),
                const SizedBox(width: 14),
                const Expanded(child: Text('세션당 기본 단어 수')),
                Text('${store.sessionSize}개',
                    style: const TextStyle(
                        color: sea, fontWeight: FontWeight.w800)),
              ]),
              SizedBox(
                height: 110,
                child: CupertinoPicker(
                  itemExtent: 38,
                  scrollController: FixedExtentScrollController(
                      initialItem:
                          ((store.sessionSize - 5) / 5).round().clamp(0, 19)),
                  onSelectedItemChanged: (index) async {
                    await store.setSessionSize(5 + index * 5);
                    refresh();
                  },
                  children: List.generate(
                      20, (index) => Center(child: Text('${5 + index * 5}'))),
                ),
              ),
            ]),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.flag_outlined),
            title: const Text('학습 목표'),
            subtitle: Text(store.targetDate == null ? 'D-day를 설정해 보세요' : ' · '),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _editTarget(context),
          ),
        ])),
        const SizedBox(height: 20),
        Card(
            child: ListTile(
          leading: const Icon(Icons.restart_alt, color: coral),
          title: const Text('학습 기록 초기화'),
          subtitle: const Text('단어장 자체는 삭제되지 않습니다.'),
          onTap: () async {
            final ok = await showDialog<bool>(
                    context: context,
                    builder: (_) => AlertDialog(
                            title: const Text('학습 기록을 초기화할까요?'),
                            content: const Text('외움 상태와 완료한 세션 기록이 모두 지워집니다.'),
                            actions: [
                              TextButton(
                                  onPressed: () =>
                                      Navigator.pop(context, false),
                                  child: const Text('취소')),
                              FilledButton(
                                  onPressed: () => Navigator.pop(context, true),
                                  child: const Text('초기화'))
                            ])) ??
                false;
            if (ok) {
              await store.resetProgress();
              await deleteResumeSnapshot();
              refresh();
            }
          },
        )),
      ]);

  Future<void> _editTarget(BuildContext context) async {
    final name = await _askText(context, '목표 이름', store.targetName);
    if (name == null || !context.mounted) return;
    final date = await showDatePicker(
        context: context,
        initialDate:
            store.targetDate ?? DateTime.now().add(const Duration(days: 30)),
        firstDate: DateTime.now().subtract(const Duration(days: 365)),
        lastDate: DateTime.now().add(const Duration(days: 3650)));
    if (date == null) return;
    await store.setTarget(name, date);
    refresh();
  }
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.store,
    required this.refresh,
    this.autoBackup,
  });

  final VocaStore store;
  final VoidCallback refresh;
  final AutoBackupCoordinator? autoBackup;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _InitialSyncActionLabel extends StatelessWidget {
  const _InitialSyncActionLabel({
    required this.title,
    required this.description,
  });

  final String title;
  final String description;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final foreground = IconTheme.of(context).color;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title),
        const SizedBox(height: 2),
        Text(
          description,
          style: textTheme.bodySmall?.copyWith(color: foreground),
          softWrap: true,
        ),
      ],
    );
  }
}

class _SettingsPageState extends State<SettingsPage> {
  var signingIn = false;
  var syncing = false;
  var exportingDiagnostics = false;
  Map<String, String> _appInfo = const {};

  @override
  void initState() {
    super.initState();
    unawaited(_loadAppInfo());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          firebaseReady &&
          FirebaseAuth.instance.currentUser != null &&
          widget.autoBackup?.initialized == false) {
        _setupAutoBackupAfterLogin();
      }
    });
  }

  Future<void> _loadAppInfo() async {
    final info = await _diagnosticAppInfo();
    if (mounted) setState(() => _appInfo = info);
  }

  Future<void> signInWithGoogle() async {
    if (!firebaseReady) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Firebase 초기화에 실패했습니다. 앱을 다시 실행해 주세요.')));
      return;
    }
    setState(() => signingIn = true);
    try {
      if (kIsWeb) {
        // The Google Sign-In platform package is used for Android.  On the
        // web it can finish without opening an account chooser, whereas
        // Firebase Auth's popup flow is the browser-native sign-in route.
        final provider = GoogleAuthProvider()
          ..addScope('email')
          ..addScope('profile');
        await FirebaseAuth.instance.signInWithPopup(provider);
      } else {
        await ensureGoogleSignInInitialized();
        final account = await GoogleSignIn.instance.authenticate(
          scopeHint: const ['email', 'profile'],
        );
        final googleAuth = account.authentication;
        final credential = GoogleAuthProvider.credential(
          idToken: googleAuth.idToken,
        );
        await FirebaseAuth.instance.signInWithCredential(credential);
      }
      if (mounted) {
        setState(() {});
        await _setupAutoBackupAfterLogin();
      }
    } on GoogleSignInException catch (error) {
      if (!mounted ||
          error.code == GoogleSignInExceptionCode.canceled ||
          error.code == GoogleSignInExceptionCode.interrupted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Google 로그인에 실패했습니다. (${error.code.name})')));
    } on FirebaseAuthException catch (error) {
      if (!mounted) return;
      if (kIsWeb && error.code == 'popup-blocked') {
        final provider = GoogleAuthProvider()
          ..addScope('email')
          ..addScope('profile');
        await FirebaseAuth.instance.signInWithRedirect(provider);
        return;
      }
      if (error.code == 'popup-closed-by-user' ||
          error.code == 'cancelled-popup-request') {
        return;
      }
      final message = error.code == 'operation-not-allowed'
          ? 'Firebase 콘솔에서 Google 로그인을 먼저 사용 설정해 주세요.'
          : 'Google 로그인에 실패했습니다. (${error.code})';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) setState(() => signingIn = false);
    }
  }

  Future<void> signOut() async {
    await FirebaseAuth.instance.signOut();
    // Browser authentication is owned by Firebase Auth. Calling the mobile
    // Google Sign-In plugin here can leave a web logout button unresponsive.
    if (!kIsWeb) {
      await ensureGoogleSignInInitialized();
      await GoogleSignIn.instance.signOut();
    }
    await deleteResumeSnapshot();
    if (mounted) setState(() {});
  }

  Future<void> _setupAutoBackupAfterLogin() async {
    final coordinator = widget.autoBackup;
    if (coordinator == null || coordinator.initialized) return;
    setState(() => syncing = true);
    try {
      if (kIsWeb) {
        await coordinator.initializeWebFromCloud();
        widget.refresh();
        if (mounted) _showSnack('클라우드 학습 기록을 자동으로 가져왔습니다.');
        return;
      }
      final hasCloud = await coordinator.hasCloudBackup();
      if (!mounted) return;
      InitialSyncChoice? choice;
      if (hasCloud) {
        choice = await showDialog<InitialSyncChoice>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('자동 백업 처음 설정'),
            content: const Text(
              '이 Google 계정에 기존 백업이 있습니다.\n현재 기기 데이터와 어떻게 맞출까요?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('취소'),
              ),
              OutlinedButton.icon(
                onPressed: () =>
                    Navigator.pop(context, InitialSyncChoice.merge),
                icon: const Icon(CupertinoIcons.arrow_2_squarepath, size: 18),
                label: const _InitialSyncActionLabel(
                  title: '이 기기의 데이터 내보내기',
                  description: '이 기기 데이터를 클라우드 백업에 합쳐 저장합니다.',
                ),
              ),
              FilledButton.icon(
                onPressed: () =>
                    Navigator.pop(context, InitialSyncChoice.cloudReplace),
                icon: const Icon(CupertinoIcons.cloud_download, size: 18),
                label: const _InitialSyncActionLabel(
                  title: '클라우드 데이터 가져오기',
                  description: '현재 기기 데이터를 지우고 클라우드 백업을 가져옵니다.',
                ),
              ),
            ],
          ),
        );
        if (choice == null) return;
      }
      await coordinator.initialize(choice);
      widget.refresh();
      _showSnack('자동 백업을 켰습니다.');
    } catch (error) {
      _showSnack('자동 백업 설정에 실패했습니다. ($error)');
    } finally {
      if (mounted) setState(() => syncing = false);
    }
  }

  Future<void> toggleAutoBackup(bool value) async {
    final coordinator = widget.autoBackup;
    if (coordinator == null) return;
    if (value && !coordinator.initialized) {
      await _setupAutoBackupAfterLogin();
      return;
    }
    await coordinator.setEnabled(value);
    if (mounted) setState(() {});
  }

  Future<void> chooseWordBookToExport() async {
    final bookId = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: Text('내보낼 단어장 선택',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
          ),
          for (final book in widget.store.books)
            ListTile(
              key: ValueKey('export-word-book-${book.id}'),
              leading: const Icon(Icons.menu_book_outlined, color: sea),
              title: Text(book.name),
              subtitle: Text('${book.words.length}개 단어'),
              trailing: const Icon(Icons.file_download_outlined),
              onTap: () => Navigator.pop(context, book.id),
            ),
        ],
      ),
    );
    if (bookId == null || !mounted) return;
    final selectedBook =
        widget.store.books.where((book) => book.id == bookId).firstOrNull;
    if (selectedBook == null) return;
    await exportWordBookExcel(selectedBook);
  }

  Future<void> exportWordBookExcel(WordBook book) async {
    final safeName = book.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    try {
      final saved = await saveBinaryDownload(
        createWordBookXlsx(book),
        fileName: '${safeName.isEmpty ? '단어장' : safeName}.xlsx',
        mimeType:
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      );
      if (!mounted || !saved) return;
      _showSnack('Excel 파일로 내보냈습니다.');
    } catch (error) {
      _showSnack('Excel 내보내기에 실패했습니다. ($error)');
    }
  }

  Future<void> uploadToCloud() async {
    final confirmed = await _confirm(
      title: '클라우드 백업',
      message: '이 기기의 학습 진행도만 별도 동기화 저장소에 올릴까요? 기존 카드 데이터는 변경하지 않습니다.',
      action: '업로드',
    );
    if (!confirmed) return;
    await _runCloudTask(() async {
      final coordinator = widget.autoBackup;
      if (coordinator == null) {
        final changes = widget.store.cloudChanges;
        await changes.markLearningState();
        final snapshot = changes.snapshot;
        await CloudBackup().uploadLearningState(widget.store, snapshot);
        await changes.acknowledgeLearningState(snapshot);
      } else {
        await coordinator.manualFullUpload();
      }
      _showSnack('클라우드에 백업했습니다.');
    });
  }

  Future<void> restoreFromCloud() async {
    final confirmed = await _confirm(
      title: '클라우드 데이터 가져오기',
      message: '다른 기기의 학습 진행도를 병합해 가져옵니다. 단어 카드 내용은 변경하지 않습니다.',
      action: '가져오기',
      destructive: true,
    );
    if (!confirmed) return;
    await _runCloudTask(() async {
      final coordinator = widget.autoBackup;
      if (coordinator == null) {
        await widget.store.applyLearningStateSnapshots(
            await CloudBackup().downloadLearningStates());
      } else {
        await coordinator.manualRestore();
      }
      widget.refresh();
      _showSnack('클라우드 데이터를 가져왔습니다.');
    });
  }

  Future<void> restorePresentationSettingsFromCloud() async {
    final confirmed = await _confirm(
      title: '클라우드 설정을 확인할까요?',
      message:
          '이 기기보다 클라우드에 더 최근에 저장된 설정 항목만 가져옵니다. 단어장, 카드, 학습 기록, 세션은 바뀌지 않습니다.',
      action: '설정 확인',
    );
    if (!confirmed) return;
    await _runCloudTask(() async {
      final coordinator = widget.autoBackup;
      if (coordinator == null)
        throw StateError('동기화 준비가 끝나지 않았습니다. 잠시 후 다시 시도해 주세요.');
      await coordinator.manualSettingsRefresh();
      widget.refresh();
      if (mounted) setState(() {});
      _showSnack('클라우드 설정을 확인했습니다.');
    });
  }

  Future<void> refreshManagedBooksFromCloud() async {
    final confirmed = await _confirm(
      title: '서버 단어장을 전체 확인할까요?',
      message:
          '서버의 단어장 본문을 모두 다시 확인합니다. 학습 기록, 오답과 앱 설정은 유지됩니다. 서버에서 삭제된 단어장이 있으면 그 단어장의 진행 중인 세션도 함께 정리됩니다.',
      action: '전체 확인',
    );
    if (!confirmed) return;
    await _runCloudTask(() async {
      final coordinator = widget.autoBackup;
      if (coordinator == null) {
        throw StateError('동기화 준비가 끝나지 않았습니다. 잠시 후 다시 시도해 주세요.');
      }
      await coordinator.manualManagedBookRefresh();
      widget.refresh();
      _showSnack('서버 단어장 전체 확인을 완료했습니다.');
    });
  }

  Future<void> discardPendingManagedBookChanges() async {
    final confirmed = await _confirm(
      title: '로컬 단어장 전송 대기를 버릴까요?',
      message:
          '이 기기의 낡은 단어장 수정 대기만 삭제하고 현재 서버 단어장을 다시 가져옵니다. 학습 진도, 오답, 진행 중 세션과 사용자 설정은 유지됩니다.',
      action: '대기 버리기',
      destructive: true,
    );
    if (!confirmed) return;
    await _runCloudTask(() async {
      final coordinator = widget.autoBackup;
      if (coordinator == null) {
        throw StateError('동기화 준비가 끝나지 않았습니다. 잠시 후 다시 시도해 주세요.');
      }
      await coordinator.discardPendingManagedBookChangesAndRefresh();
      widget.refresh();
      _showSnack('낡은 단어장 전송 대기를 버리고 서버본을 가져왔습니다.');
    });
  }

  Future<void> viewCloudContents() async {
    if (!firebaseReady || FirebaseAuth.instance.currentUser == null) {
      _showSnack('먼저 Google로 로그인해 주세요.');
      return;
    }
    setState(() => syncing = true);
    try {
      final overview = await CloudBackup().loadOverview();
      if (!mounted) return;
      setState(() => syncing = false);
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => _CloudBackupOverviewSheet(overview: overview),
      );
    } catch (error) {
      if (!mounted) return;
      final message = error is StateError
          ? '아직 클라우드에 저장된 백업이 없습니다.'
          : '클라우드 저장 내용을 불러오지 못했습니다. ($error)';
      _showSnack(message);
    } finally {
      if (mounted && syncing) setState(() => syncing = false);
    }
  }

  Future<void> _openRestoreArchive() async {
    final auto = widget.autoBackup;
    if (auto == null || auto.user == null) {
      _showSnack('먼저 Google로 로그인해 주세요.');
      return;
    }
    setState(() => syncing = true);
    try {
      final points = await auto.restorePoints();
      final bytes = await auto.restoreArchiveBytes();
      if (!mounted) return;
      setState(() => syncing = false);
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (sheetContext) => _RestoreArchiveSheet(
          points: points,
          usedBytes: bytes,
          onRestore: (point) async {
            final confirmed = await _confirm(
              title: '이 시점으로 복원할까요?',
              message: '이 단어장과 해당 단어장의 학습 기록만 복원합니다. 현재 상태도 새 복원 기록으로 보관됩니다.',
              action: '복원',
            );
            if (!confirmed) return;
            Navigator.pop(sheetContext);
            await _runCloudTask(() async {
              await auto.restoreBookFromPoint(point);
              widget.refresh();
              if (mounted) setState(() {});
              _showSnack('단어장을 복원했습니다. 다른 기기에도 동기화됩니다.');
            });
          },
          onDelete: (point) async {
            final confirmed = await _confirm(
              title: '복원 기록을 영구 삭제할까요?',
              message: '이 기록은 모든 기기와 계정 보관함에서 지워지며 되돌릴 수 없습니다.',
              action: '영구 삭제',
              destructive: true,
            );
            if (!confirmed) return;
            Navigator.pop(sheetContext);
            await _runCloudTask(() async {
              await auto.permanentlyDeleteRestorePoint(point);
              if (mounted) setState(() {});
              _showSnack('복원 기록을 영구 삭제했습니다.');
            });
          },
        ),
      );
    } catch (error) {
      if (mounted) _showSnack('복원 보관함을 불러오지 못했습니다. ($error)');
    } finally {
      if (mounted && syncing) setState(() => syncing = false);
    }
  }

  Future<void> _runCloudTask(Future<void> Function() task) async {
    if (!firebaseReady || FirebaseAuth.instance.currentUser == null) {
      _showSnack('먼저 Google로 로그인해 주세요.');
      return;
    }
    setState(() => syncing = true);
    try {
      await task();
    } catch (error) {
      if (!mounted) return;
      if (error is CloudQuotaExceededException) {
        _showSnack('서버 사용량이 초과되어 지금은 동기화할 수 없어요. 나중에 다시 시도해 주세요.');
      } else if (error is CloudSyncTimeoutException) {
        _showSnack('서버 응답이 오래 걸려 동기화를 멈췄어요. 잠시 후 다시 시도해 주세요.');
      } else if (error is FirebaseException &&
          error.plugin == 'firebase_storage' &&
          error.code == 'object-not-found') {
        _showSnack('진단 파일 저장소를 찾지 못했어요. 보고서 공유를 이용해 주세요.');
      } else {
        _showSnack('클라우드 작업에 실패했습니다. ($error)');
      }
    } finally {
      if (mounted) setState(() => syncing = false);
    }
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
    bool destructive = false,
  }) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('취소'),
            ),
            FilledButton(
              style: destructive
                  ? FilledButton.styleFrom(backgroundColor: coral)
                  : null,
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;

  Future<String> _detailedSyncLogText() async {
    final auto = widget.autoBackup;
    final detail = await widget.store.cloudChanges.diagnostics.readAll();
    final appInfo = await _diagnosticAppInfo();
    return [
      'VocaFlow 상세 동기화 진단 기록',
      '생성 시각: ${DateTime.now().toLocal().toIso8601String()}',
      '앱 버전: ${appInfo['versionName'] ?? '알 수 없음'} (${appInfo['versionCode'] ?? '알 수 없음'})',
      '기기: ${appInfo['device'] ?? defaultTargetPlatform.name}',
      '운영체제: ${appInfo['platform'] ?? defaultTargetPlatform.name}',
      '자동 백업: ${auto?.enabled == true ? '켜짐' : '꺼짐'}',
      '네트워크: ${auto?.networkPolicy == AutoBackupNetworkPolicy.wifiOnly ? 'Wi-Fi만' : '모든 네트워크'}',
      '대기 중 변경: ${auto?.pendingCount ?? 0}개',
      '마지막 업로드: ${auto?.lastSuccess?.toLocal().toIso8601String() ?? '없음'}',
      '마지막 내려받기: ${auto?.lastDownload?.toLocal().toIso8601String() ?? '없음'}',
      '마지막 오류: ${auto?.lastError ?? '없음'}',
      '',
      detail.isEmpty ? '(아직 상세 기록이 없습니다.)' : detail,
    ].join('\n');
  }

  Future<Map<String, String>> _diagnosticAppInfo() async {
    try {
      final raw = await navigationDiagnosticChannel
          .invokeMapMethod<String, dynamic>('appInfo');
      return raw?.map((key, value) => MapEntry(key, '$value')) ?? const {};
    } catch (_) {
      return {'platform': defaultTargetPlatform.name};
    }
  }

  Future<void> _markDiagnosticIssue() async {
    await widget.store.cloudChanges
        .recordDiagnostic('user_reported_issue', data: {
      'screen': ModalRoute.of(context)?.settings.name ?? 'settings',
      'message': '사용자가 방금 문제 발생을 표시함',
    });
    if (mounted) _showSnack('문제 시점을 기록했습니다. 이제 보고서를 공유할 수 있어요.');
  }

  Future<void> _shareDiagnosticReport() async {
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final shared = await shareDiagnosticText(
      await _detailedSyncLogText(),
      fileName: 'vocaflow-diagnostic-$stamp.txt',
    );
    if (mounted) {
      _showSnack(shared ? '공유를 완료했습니다.' : '공유 대상을 고르지 않았습니다.');
    }
  }

  Future<void> _copySyncLog() async {
    await Clipboard.setData(ClipboardData(text: await _detailedSyncLogText()));
    if (mounted) _showSnack('상세 동기화 기록 전체를 복사했습니다.');
  }

  Future<void> _viewSyncLogs() async {
    final entries = await widget.store.cloudChanges.diagnostics.readRecent();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('상세 동기화 기록'),
        content: SizedBox(
          width: double.maxFinite,
          height: 440,
          child: entries.isEmpty
              ? const Center(child: Text('아직 기록이 없습니다.'))
              : ListView.separated(
                  itemCount: entries.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, index) => SelectableText(entries[index],
                      style: const TextStyle(fontSize: 11)),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('닫기'),
          ),
        ],
      ),
    );
  }

  Future<void> _exportSyncLog() async {
    if (exportingDiagnostics) return;
    setState(() => exportingDiagnostics = true);
    try {
      final stamp =
          DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
      final text = await _detailedSyncLogText();
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        // file_picker 8.3.7 can lose its pending bytes when Android recreates
        // the activity while the document picker is open. Its native result
        // handler then crashes the entire process. Share a real temporary
        // file instead so the user can save it through the Android sheet.
        final shared = await shareDiagnosticText(
          text,
          fileName: 'vocaflow-diagnostic-$stamp.txt',
        );
        if (mounted) {
          _showSnack(shared ? '진단 보고서를 공유했습니다.' : '공유 대상을 고르지 않았습니다.');
        }
        return;
      }
      final result = await saveDiagnosticText(
        text,
        fileName: 'vocaflow-diagnostic-$stamp.txt',
      );
      if (!mounted) return;
      if (result.saved) {
        _showSnack('진단 보고서 파일을 저장했습니다.');
      } else if (result.cancelled) {
        _showSnack('파일 저장을 취소했습니다.');
      } else {
        _showSnack('파일 내보내기에 실패했습니다. (${result.error ?? '알 수 없는 오류'})');
      }
    } catch (error) {
      if (mounted) _showSnack('진단 보고서를 공유하지 못했습니다. ($error)');
    } finally {
      if (mounted) setState(() => exportingDiagnostics = false);
    }
  }

  Future<void> _uploadSyncLog() async {
    final auto = widget.autoBackup;
    if (auto == null || auto.user == null) return;
    final confirmed = await _confirm(
      title: '진단 기록 서버 전송',
      message:
          '현재 기기의 상세 동기화 기록만 압축해 Firebase Storage 진단 경로로 보냅니다. 카드·단어·프로필 문서는 수정하지 않습니다.',
      action: '전송',
    );
    if (!confirmed) return;
    await _runCloudTask(() async {
      await widget.store.cloudChanges
          .recordDiagnostic('diagnostic_upload_started');
      final archive = await widget.store.cloudChanges.diagnostics.gzipBytes();
      late final String path;
      try {
        path = await auto.cloud.uploadDiagnosticArchive(archive,
            deviceId: await widget.store.cloudChanges.deviceId());
      } catch (error) {
        await widget.store.cloudChanges.recordDiagnostic(
          'diagnostic_upload_failed',
          data: {'error': error.toString()},
        );
        rethrow;
      }
      await widget.store.cloudChanges.recordDiagnostic(
          'diagnostic_upload_succeeded',
          data: {'storagePath': path, 'bytes': archive.length});
      if (mounted) _showSnack('진단 기록을 서버로 전송했습니다.');
    });
  }

  Future<void> _clearSyncLogs() async {
    final confirmed = await _confirm(
      title: '상세 동기화 기록 지우기',
      message: '이 기기에 저장된 진단 기록만 지웁니다. 서버의 카드·학습 데이터는 건드리지 않습니다.',
      action: '지우기',
      destructive: true,
    );
    if (!confirmed) return;
    await widget.store.cloudChanges.clearLogs();
    await widget.store.cloudChanges.diagnostics.clear();
    if (mounted) setState(() {});
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final user = firebaseReady ? FirebaseAuth.instance.currentUser : null;
    final auto = widget.autoBackup;
    final lastSuccess = auto?.lastSuccess?.toLocal();
    final lastDownload = auto?.lastDownload?.toLocal();
    final lastSuccessText =
        lastSuccess == null ? '아직 없음' : lastSuccess.toString().substring(0, 16);
    final lastDownloadText = lastDownload == null
        ? '아직 없음'
        : lastDownload.toString().substring(0, 16);
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 32, 24, 28),
      children: [
        const Text('설정',
            style: TextStyle(
                color: ink, fontSize: 24, fontWeight: FontWeight.w800)),
        const SizedBox(height: 18),
        if (PerformanceProbe.supported)
          ListenableBuilder(
              listenable: PerformanceProbe.instance,
              builder: (context, _) {
                final probe = PerformanceProbe.instance;
                return Card(
                    child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('일시적 성능 측정'),
                              Text(probe.status),
                              Wrap(spacing: 8, children: [
                                OutlinedButton(
                                    onPressed: probe.busy || probe.recording
                                        ? null
                                        : () =>
                                            probe.start(javaSampling: false),
                                    child: const Text('비교 측정 30초')),
                                OutlinedButton(
                                    onPressed: probe.busy || probe.recording
                                        ? null
                                        : () => probe.start(javaSampling: true),
                                    child: const Text('함수 추적 30초')),
                                TextButton(
                                    onPressed:
                                        probe.recording ? probe.stop : null,
                                    child: const Text('측정 종료')),
                              ]),
                            ])));
              }),
        const _SectionTitle('계정'),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(user == null ? 'Google 계정으로 Firebase에 연결할 수 있어요.' : '연결됨',
                  style:
                      const TextStyle(color: Color(0xFF8E8E93), fontSize: 12)),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                height: 46,
                child: OutlinedButton(
                  onPressed: signingIn
                      ? null
                      : user == null
                          ? signInWithGoogle
                          : signOut,
                  style: OutlinedButton.styleFrom(
                      foregroundColor: ink,
                      backgroundColor: Colors.white,
                      side: const BorderSide(color: Color(0xFFDADCE0)),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14))),
                  child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (signingIn)
                          const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2))
                        else
                          const _ChromeIcon(size: 20),
                        const SizedBox(width: 10),
                        Text(
                            signingIn
                                ? '로그인 중...'
                                : user == null
                                    ? 'Google 로그인'
                                    : '로그아웃',
                            style: const TextStyle(
                                fontSize: 13, fontWeight: FontWeight.w700)),
                      ]),
                ),
              ),
            ]),
          ),
        ),
        const SizedBox(height: 20),
        const _SectionTitle('클라우드 백업'),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile.adaptive(
                  key: const ValueKey('auto-backup-setting'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('자동 백업',
                      style:
                          TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                  subtitle: const Text('변경 후 약 15초 뒤 필요한 항목만 백업합니다.'),
                  value: auto?.enabled ?? false,
                  onChanged: syncing || user == null || auto == null
                      ? null
                      : toggleAutoBackup,
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<AutoBackupNetworkPolicy>(
                  key: ValueKey(
                      'auto-backup-network-${auto?.networkPolicy.name ?? 'all'}'),
                  initialValue:
                      auto?.networkPolicy ?? AutoBackupNetworkPolicy.all,
                  borderRadius: BorderRadius.circular(16),
                  decoration: const InputDecoration(
                    labelText: '자동 백업 네트워크',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.all(Radius.circular(14)),
                    ),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: AutoBackupNetworkPolicy.all,
                      child: Text('모든 네트워크'),
                    ),
                    DropdownMenuItem(
                      value: AutoBackupNetworkPolicy.wifiOnly,
                      child: Text('Wi-Fi만'),
                    ),
                  ],
                  onChanged: user == null || auto == null
                      ? null
                      : (value) async {
                          if (value == null) return;
                          await auto.setNetworkPolicy(value);
                          if (mounted) setState(() {});
                        },
                ),
                const SizedBox(height: 12),
                Text('마지막 업로드: $lastSuccessText',
                    style: const TextStyle(
                        color: Color(0xFF8E8E93), fontSize: 12)),
                Text('마지막 내려받기: $lastDownloadText',
                    style: const TextStyle(
                        color: Color(0xFF8E8E93), fontSize: 12)),
                Text('상태: ${auto?.syncStatus ?? '로그인 필요'}',
                    style: const TextStyle(
                        color: Color(0xFF8E8E93), fontSize: 12)),
                Text('설정: ${auto?.settingsSyncStatus ?? '로그인 필요'}',
                    style: const TextStyle(
                        color: Color(0xFF8E8E93), fontSize: 12)),
                Text(
                    '대기 중 변경: ${auto?.pendingCount ?? widget.store.cloudChanges.pendingCount}개',
                    style: const TextStyle(
                        color: Color(0xFF8E8E93), fontSize: 12)),
                if (auto != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(auto.channelSummary,
                        style: const TextStyle(fontSize: 12)),
                  ),
                if (auto?.isUploading == true)
                  const Text('증분 백업 중...',
                      style: TextStyle(color: sea, fontSize: 12)),
                if (auto?.isDownloading == true)
                  const Text('클라우드 확인 중...',
                      style: TextStyle(color: sea, fontSize: 12)),
                const SizedBox(height: 10),
                const Text('상세 동기화 진단',
                    style:
                        TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                const Text('카드 판정·현재 카드·대기열·전송·병합·오류를 이 기기에 최대 64MB까지 보관합니다.',
                    style: TextStyle(color: Color(0xFF8E8E93), fontSize: 11)),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _viewSyncLogs,
                      icon: const Icon(Icons.article_outlined, size: 17),
                      label: const Text('기록 보기'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _copySyncLog,
                      icon: const Icon(Icons.copy_outlined, size: 17),
                      label: const Text('전체 복사'),
                    ),
                  ),
                ]),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: exportingDiagnostics ? null : _exportSyncLog,
                      icon: const Icon(Icons.file_download_outlined, size: 17),
                      label: Text(!kIsWeb &&
                              defaultTargetPlatform == TargetPlatform.android
                          ? '파일 공유/저장'
                          : '파일 내보내기'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed:
                          user == null || syncing ? null : _uploadSyncLog,
                      icon: const Icon(Icons.cloud_upload_outlined, size: 17),
                      label: const Text('진단 로그 전송'),
                    ),
                  ),
                ]),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _markDiagnosticIssue,
                      icon: const Icon(Icons.bug_report_outlined, size: 17),
                      label: const Text('방금 문제 발생'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _shareDiagnosticReport,
                      icon: const Icon(Icons.ios_share_outlined, size: 17),
                      label: const Text('보고서 공유'),
                    ),
                  ),
                ]),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: _clearSyncLogs,
                    icon: const Icon(Icons.delete_outline, size: 17),
                    label: const Text('기록 비우기'),
                  ),
                ),
                if (auto?.lastError != null) ...[
                  const SizedBox(height: 4),
                  Text('마지막 오류: ${auto!.lastError}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: coral, fontSize: 12)),
                ],
                const Divider(height: 28),
                const Text(
                  '로그인한 계정에 단어장과 학습 기록을 저장합니다.',
                  style: TextStyle(color: Color(0xFF8E8E93), fontSize: 12),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: FilledButton.icon(
                    onPressed: syncing || user == null ? null : uploadToCloud,
                    icon: syncing
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(CupertinoIcons.cloud_upload, size: 18),
                    label: const Text('이 기기 데이터 업로드'),
                    style: FilledButton.styleFrom(
                      backgroundColor: sea,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                if (auto?.store.cloudChanges.managedBookContentDirty ==
                    true) ...[
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    height: 44,
                    child: OutlinedButton.icon(
                      key: const ValueKey('discard-managed-book-changes'),
                      onPressed: syncing || user == null
                          ? null
                          : discardPendingManagedBookChanges,
                      icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                      label: const Text('낡은 단어장 전송 대기 버리기'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.redAccent,
                        side: const BorderSide(color: Color(0xFFFFCDD2)),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton.icon(
                    key: const ValueKey('restore-presentation-settings'),
                    onPressed: syncing || user == null
                        ? null
                        : restorePresentationSettingsFromCloud,
                    icon: const Icon(Icons.tune, size: 18),
                    label: const Text('클라우드 설정 확인'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ink,
                      side: const BorderSide(color: Color(0xFFDADCE0)),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton.icon(
                    key: const ValueKey('refresh-managed-books'),
                    onPressed: syncing || user == null || auto == null
                        ? null
                        : refreshManagedBooksFromCloud,
                    icon: const Icon(Icons.library_books_outlined, size: 18),
                    label: const Text('서버 단어장 전체 다시 확인'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ink,
                      side: const BorderSide(color: Color(0xFFDADCE0)),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton.icon(
                    onPressed:
                        syncing || user == null ? null : restoreFromCloud,
                    icon: const Icon(CupertinoIcons.cloud_download, size: 18),
                    label: const Text('클라우드 데이터 가져오기'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ink,
                      side: const BorderSide(color: Color(0xFFDADCE0)),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: TextButton.icon(
                    key: const ValueKey('view-cloud-contents'),
                    onPressed:
                        syncing || user == null ? null : viewCloudContents,
                    icon: const Icon(Icons.manage_search, size: 19),
                    label: const Text('클라우드에 저장된 내용 보기'),
                    style: TextButton.styleFrom(
                      foregroundColor: sea,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton.icon(
                    key: const ValueKey('book-restore-archive'),
                    onPressed:
                        syncing || user == null ? null : _openRestoreArchive,
                    icon: const Icon(Icons.history_outlined, size: 18),
                    label: const Text('단어장 복원 보관함'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: ink,
                      side: const BorderSide(color: Color(0xFFDADCE0)),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        const _SectionTitle('학습 카드 조작'),
        Card(
          child: Column(children: [
            SwitchListTile.adaptive(
              key: const ValueKey('horizontal-swipe-setting'),
              secondary: const Icon(Icons.swap_horiz, color: sea),
              title: const Text('좌우 스와이프 모드',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: Text(widget.store.horizontalSwipe
                  ? '오른쪽: 알아요 · 왼쪽: 몰라요'
                  : '위쪽: 알아요 · 아래쪽: 몰라요'),
              value: widget.store.horizontalSwipe,
              onChanged: (value) async {
                await widget.store.setHorizontalSwipe(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
            const Divider(height: 1),
            SwitchListTile.adaptive(
              key: const ValueKey('reverse-swipe-setting'),
              secondary: const Icon(Icons.swap_calls, color: coral),
              title: const Text('판정 방향 반전',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: const Text('알아요와 몰라요 방향을 서로 바꿉니다.'),
              value: widget.store.reverseSwipe,
              onChanged: (value) async {
                await widget.store.setReverseSwipe(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
            const Divider(height: 1),
            SwitchListTile.adaptive(
              key: const ValueKey('undo-haptics-setting'),
              secondary: const Icon(Icons.vibration, color: sea),
              title: const Text('이전 카드로 되돌릴 때 진동',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: const Text('되돌리기가 완료되면 짧게 진동합니다.'),
              value: widget.store.undoHaptics,
              onChanged: (value) async {
                await widget.store.setUndoHaptics(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
            const Divider(height: 1),
            SwitchListTile.adaptive(
              key: const ValueKey('reading-above-term-setting'),
              secondary: const Icon(Icons.vertical_align_top, color: sea),
              title: const Text('발음을 단어 위에 표시',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: Text(widget.store.readingAboveTerm
                  ? '발음 → 단어 → 뜻 순서로 표시합니다.'
                  : '단어 → 발음 → 뜻 순서로 표시합니다.'),
              value: widget.store.readingAboveTerm,
              onChanged: (value) async {
                await widget.store.setReadingAboveTerm(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
            const Divider(height: 1),
            SwitchListTile.adaptive(
              key: const ValueKey('show-examples-setting'),
              secondary: const Icon(Icons.format_quote, color: sea),
              title: const Text('예문과 예문 뜻 표시',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: const Text('정답을 볼 때 예문과 예문 뜻을 함께 표시합니다.'),
              value: widget.store.showExamples,
              onChanged: (value) async {
                await widget.store.setShowExamples(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
            const Divider(height: 1),
            SwitchListTile.adaptive(
              key: const ValueKey('flip-card-setting'),
              secondary: const Icon(Icons.flip, color: sea),
              title: const Text('카드 플립 효과',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: Text(widget.store.flipCard
                  ? '현재 켜짐\n탭하면 카드가 뒤집히며 정답을 보여줍니다.'
                  : '현재 꺼짐\n탭하면 정답이 카드 안에서 부드럽게 나타납니다.'),
              value: widget.store.flipCard,
              onChanged: (value) async {
                await widget.store.setFlipCard(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
          ]),
        ),
        const SizedBox(height: 20),
        const _SectionTitle('학습 카드 설정'),
        Card(
          child: ListTile(
            key: const ValueKey('pronunciation-pack-setting'),
            leading: const Icon(Icons.graphic_eq, color: sea),
            title: const Text('일본어 발음팩',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            subtitle: const Text('고저 액센트 음성과 표시용 팩을 가져옵니다.'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => const PronunciationPackManager(),
            )),
          ),
        ),
        const SizedBox(height: 10),
        const Card(
          child: ListTile(
            leading: Icon(Icons.record_voice_over_outlined, color: sea),
            title: Text('오프라인 일본어 고저 발음',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            subtitle: Text('기기 안에서 생성 · VOICEVOX:四国めたん'),
          ),
        ),
        const SizedBox(height: 10),
        Card(
          child: ListTile(
            key: const ValueKey('card-font-size-setting'),
            leading: const Icon(Icons.format_size, color: sea),
            title: const Text('글자 크기 및 뜻 스타일',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            subtitle: Text(
                '단어 ${widget.store.termFontSize.round()} · 뜻 ${widget.store.meaningFontSize.round()} / ${widget.store.meaningFontWeight} / ${(widget.store.meaningOpacity * 100).round()}%'),
            trailing: const Text('변경',
                style: TextStyle(
                    color: sea, fontSize: 12, fontWeight: FontWeight.w700)),
            onTap: editCardFontSizes,
          ),
        ),
        const SizedBox(height: 20),
        const _SectionTitle('한자 상세 조회'),
        Card(
          child: kIsWeb
              ? const ListTile(
                  key: ValueKey('open-dictionary-web-notice'),
                  leading: Icon(Icons.open_in_new_outlined, color: sea),
                  title: Text('사전 열기 방식',
                      style:
                          TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                  subtitle:
                      Text('웹에서는 사전을 항상 새 탭으로 엽니다.\n모바일의 내부 브라우저 설정은 유지됩니다.'),
                )
              : SwitchListTile.adaptive(
                  key: const ValueKey('open-dictionary-in-app-setting'),
                  secondary: const Icon(Icons.language_outlined, color: sea),
                  title: const Text('사전을 앱 내부에서 열기',
                      style:
                          TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                  subtitle: Text(widget.store.openDictionaryInApp
                      ? '네이버 한자사전을 VocaFlow 안에서 엽니다.'
                      : '네이버 한자사전을 기본 브라우저에서 엽니다.'),
                  value: widget.store.openDictionaryInApp,
                  onChanged: (value) async {
                    await widget.store.setOpenDictionaryInApp(value);
                    widget.refresh();
                    if (mounted) setState(() {});
                  },
                ),
        ),
        const SizedBox(height: 10),
        Card(
          child: ListTile(
            key: const ValueKey('chatgpt-conversation-url-setting'),
            leading: const Icon(Icons.forum_outlined, color: sea),
            title: const Text('ChatGPT 전용 대화방',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            subtitle: Text(widget.store.chatGptConversationUrl.isEmpty
                ? '한자 질문을 이어갈 기존 대화 URL을 등록합니다.'
                : '전용 대화 URL이 이 기기에 등록되어 있습니다.'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: '휴대폰에서 GPT 링크를 복사하거나 브라우저의 대화 주소를 복사하세요.\n'
                      '사용할 대화방을 열고 주소창의\n'
                      'https://chatgpt.com/c/... 또는 chatgpt.com/g/... URL을 복사해 붙여넣어 주세요.',
                  triggerMode: TooltipTriggerMode.tap,
                  child: const Padding(
                    padding: EdgeInsets.all(8),
                    child: Icon(
                      Icons.help_outline,
                      size: 20,
                      color: Color(0xFF8E8E93),
                    ),
                  ),
                ),
                Text(
                  widget.store.chatGptConversationUrl.isEmpty ? '등록' : '변경',
                  style: const TextStyle(
                      color: sea, fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            onTap: editChatGptConversationUrl,
          ),
        ),
        const SizedBox(height: 20),
        Card(
            child: ListTile(
          key: const ValueKey('chatgpt-prompt-setting'),
          leading: const Icon(Icons.edit_note, color: sea),
          title: const Text('ChatGPT 질문 문구'),
          subtitle: const Text('단어·한자 질문을 직접 편집합니다.'),
          onTap: editChatGptPrompts,
        )),
        const SizedBox(height: 20),
        const _SectionTitle('일본어 글꼴'),
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: DropdownButtonFormField<String>(
              key: const ValueKey('japanese-font-setting'),
              initialValue: widget.store.japaneseFont,
              isExpanded: true,
              borderRadius: BorderRadius.circular(16),
              decoration: const InputDecoration(
                filled: true,
                fillColor: Color(0xFFF8F8F8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(14)),
                  borderSide: BorderSide(color: Color(0xFFE5E5EA)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(14)),
                  borderSide: BorderSide(color: Color(0xFFE5E5EA)),
                ),
                contentPadding:
                    EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              ),
              selectedItemBuilder: (context) => const [
                Align(
                    alignment: Alignment.centerLeft,
                    child: Text('기본 글꼴', overflow: TextOverflow.ellipsis)),
                Align(
                    alignment: Alignment.centerLeft,
                    child:
                        Text('Noto Serif JP', overflow: TextOverflow.ellipsis)),
                Align(
                    alignment: Alignment.centerLeft,
                    child: Text('Source Han Serif JP / 源ノ明朝',
                        overflow: TextOverflow.ellipsis)),
              ],
              items: const [
                DropdownMenuItem(value: 'system', child: Text('기본 글꼴')),
                DropdownMenuItem(
                    value: 'notoSerifJP', child: Text('Noto Serif JP')),
                DropdownMenuItem(
                    value: 'sourceHanSerifJP',
                    child: Text('Source Han Serif JP / 源ノ明朝')),
              ],
              onChanged: (value) async {
                if (value == null) return;
                await widget.store.setJapaneseFont(value);
                widget.refresh();
                if (mounted) setState(() {});
              },
            ),
          ),
        ),
        const SizedBox(height: 20),
        const _SectionTitle('데이터 내보내기'),
        Card(
          child: ListTile(
            key: const ValueKey('export-word-book-excel'),
            leading: const Icon(Icons.file_download_outlined, color: sea),
            title: const Text('단어장 Excel 내보내기',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            subtitle: const Text('직접 입력하거나 가져온 단어장을 .xlsx 파일로 저장합니다.'),
            trailing: const Icon(Icons.chevron_right),
            onTap: chooseWordBookToExport,
          ),
        ),
        const SizedBox(height: 20),
        const _SectionTitle('기타'),
        Card(
          child: Column(children: [
            ListTile(
              dense: true,
              leading: const Icon(Icons.calendar_today_outlined,
                  color: sea, size: 17),
              title: const Text('D-day 설정',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: widget.store.targetDate == null
                  ? null
                  : Text(_dDayText(widget.store.dDay),
                      style: const TextStyle(
                          color: Color(0xFF8E8E93), fontSize: 11)),
              trailing: const Text('설정',
                  style: TextStyle(
                      color: sea, fontSize: 12, fontWeight: FontWeight.w700)),
              onTap: editTarget,
            ),
            const Divider(height: 1),
            ListTile(
              key: const ValueKey('app-version-setting'),
              dense: true,
              leading: const Icon(Icons.info_outline, color: sea, size: 18),
              title: const Text('앱 버전',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              subtitle: Text(
                _appInfo.isEmpty
                    ? '확인 중…'
                    : '${_appInfo['versionName'] ?? '알 수 없음'} (${_appInfo['versionCode'] ?? '?'})',
                style: const TextStyle(color: Color(0xFF8E8E93), fontSize: 12),
              ),
            ),
          ]),
        ),
        const SizedBox(height: 48),
        const _SectionTitle('위험 영역'),
        Card(
          child: ListTile(
            key: const ValueKey('reset-study-data'),
            dense: true,
            title: const Text('학습 데이터 초기화',
                style: TextStyle(
                    color: coral, fontSize: 14, fontWeight: FontWeight.w700)),
            subtitle: const Text('외운 상태와 완료한 세션 기록을 모두 삭제합니다.'),
            trailing: const Icon(Icons.delete_outline, color: coral, size: 18),
            onTap: resetProgress,
          ),
        ),
      ],
    );
  }

  Future<void> editSessionSize() async {
    final selected = widget.store.sessionSize;
    final saved = await showDialog<int>(
      context: context,
      builder: (context) => _SessionSizeDialog(initialValue: selected),
    );
    if (saved == null || saved == widget.store.sessionSize) return;
    await widget.store.setSessionSize(saved);
    widget.refresh();
    if (mounted) setState(() {});
  }

  Future<void> editCardFontSizes() async {
    final changed = await showCardFontSizeEditor(context, widget.store);
    if (!changed) return;
    widget.refresh();
    if (mounted) setState(() {});
  }

  Future<void> editChatGptConversationUrl() async {
    var input = widget.store.chatGptConversationUrl;
    String? errorText;
    final value = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => _ChatGptSettingsSheet(
          title: 'ChatGPT 연결',
          actions: [
            TextButton(
              key: const ValueKey('test-chatgpt-connection'),
              onPressed: () async {
                final url = normalizeChatGptConversationUrl(input);
                if (url == null) {
                  setDialogState(
                      () => errorText = 'GPT 링크 또는 실제 대화 주소를 입력해 주세요.');
                  return;
                }
                final opened = await openExternalUrl(Uri.parse(url));
                if (!context.mounted) return;
                setDialogState(() => errorText = opened
                    ? '원하는 GPT 또는 대화가 열렸는지 확인한 뒤 저장하세요.'
                    : '주소를 열 수 없습니다. 링크를 확인해 주세요.');
              },
              child: const Text('연결 테스트'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('취소'),
            ),
            if (widget.store.chatGptConversationUrl.isNotEmpty)
              TextButton(
                key: const ValueKey('clear-chatgpt-conversation-url'),
                onPressed: () => Navigator.pop(context, ''),
                child: const Text('등록 해제'),
              ),
            FilledButton(
              key: const ValueKey('save-chatgpt-conversation-url'),
              onPressed: () {
                final normalized = normalizeChatGptConversationUrl(input);
                if (normalized == null) {
                  setDialogState(() => errorText =
                      'https://chatgpt.com/c/... 또는 https://chatgpt.com/g/... 형식의 대화 URL을 입력해 주세요.');
                  return;
                }
                Navigator.pop(context, normalized);
              },
              child: const Text('저장'),
            ),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'GPT 링크 또는 대화 주소를 붙여넣으세요.\n'
                'GPT 링크는 해당 GPT를 열고, /c/ 주소는 해당 대화를 엽니다.\n'
                '/share/ 링크는 읽기 전용이라 연결할 수 없습니다.',
                style: TextStyle(color: Color(0xFF6E6E73), fontSize: 12),
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const ValueKey('chatgpt-conversation-url-input'),
                initialValue: input,
                onChanged: (value) => input = value,
                autofocus: true,
                keyboardType: TextInputType.url,
                autocorrect: false,
                minLines: 3,
                maxLines: 5,
                decoration: InputDecoration(
                  alignLabelWithHint: true,
                  hintText:
                      'https://chatgpt.com/g/g-p-.../c/...\n또는\nhttps://chatgpt.com/c/...',
                  errorText: errorText,
                  border: const OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (value == null) return;
    await widget.store.setChatGptConversationUrl(value);
    if (mounted) setState(() {});
  }

  Future<void> editChatGptPrompts() async {
    final word = TextEditingController(
        text: widget.store.chatGptWordPromptTemplate.isEmpty
            ? buildChatGptWordPrompt(
                term: '{{단어}}', reading: '{{발음}}', meaning: '{{뜻}}')
            : widget.store.chatGptWordPromptTemplate);
    final kanji = TextEditingController(
        text: widget.store.chatGptKanjiPromptTemplate.isEmpty
            ? buildChatGptKanjiPrompt(
                character: '{{한자}}',
                term: '{{단어}}',
                reading: '{{발음}}',
                meaning: '{{뜻}}')
            : widget.store.chatGptKanjiPromptTemplate);
    final saved = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (context) => _ChatGptSettingsSheet(
              title: 'ChatGPT 질문 문구',
              actions: [
                TextButton(
                  onPressed: () {
                    word.clear();
                    kanji.clear();
                  },
                  child: const Text('기본값 복원'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('취소'),
                ),
                FilledButton(
                  key: const ValueKey('save-chatgpt-prompts'),
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('저장'),
                ),
              ],
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '{{단어}} · {{발음}} · {{뜻}}은 카드 정보로 바뀝니다. 한자 질문에는 {{한자}}도 사용할 수 있습니다. 비워서 저장하면 기본 문구가 적용됩니다.',
                    style: TextStyle(color: Color(0xFF6E6E73), fontSize: 12),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    key: const ValueKey('chatgpt-word-template'),
                    controller: word,
                    minLines: 3,
                    maxLines: 7,
                    maxLength: 4000,
                    decoration: const InputDecoration(
                      labelText: '단어 질문',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    key: const ValueKey('chatgpt-kanji-template'),
                    controller: kanji,
                    minLines: 3,
                    maxLines: 7,
                    maxLength: 4000,
                    decoration: const InputDecoration(
                      labelText: '한자 질문',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ));
    if (saved == true) {
      await widget.store.setChatGptPromptTemplates(word.text, kanji.text);
      if (mounted) setState(() {});
    }
    // Allow the dialog exit animation to finish before disposing its fields.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    word.dispose();
    kanji.dispose();
  }

  Future<void> editTarget() async {
    final date = await showDatePicker(
        context: context,
        initialDate: widget.store.targetDate ??
            DateTime.now().add(const Duration(days: 30)),
        firstDate: DateTime.now().subtract(const Duration(days: 365)),
        lastDate: DateTime.now().add(const Duration(days: 3650)));
    if (date == null) return;
    await widget.store.setTarget(widget.store.targetName, date);
    widget.refresh();
    if (mounted) setState(() {});
  }

  Future<void> resetProgress() async {
    final firstConfirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('학습 데이터를 초기화할까요?'),
            content: const Text('외운 상태와 완료한 세션 기록이 삭제됩니다.'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('취소')),
              FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('초기화')),
            ],
          ),
        ) ??
        false;
    if (!firstConfirmed || !mounted) return;
    final secondConfirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('정말 초기화할까요?'),
            content: const Text('이 작업은 되돌릴 수 없습니다. 왼쪽의 초기화 버튼을 눌러 확정하세요.'),
            actions: [
              FilledButton(
                  key: const ValueKey('final-reset-confirm'),
                  style: FilledButton.styleFrom(backgroundColor: coral),
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('초기화')),
              TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('취소')),
            ],
          ),
        ) ??
        false;
    if (!secondConfirmed) return;
    await widget.store.resetProgress();
    await deleteResumeSnapshot();
    widget.refresh();
    if (mounted) setState(() {});
  }
}

class _ChatGptSettingsSheet extends StatelessWidget {
  const _ChatGptSettingsSheet({
    required this.title,
    required this.child,
    required this.actions,
  });

  final String title;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final availableHeight =
        (media.size.height - media.viewInsets.bottom - 24).clamp(280.0, 760.0);
    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      padding: EdgeInsets.fromLTRB(12, 12, 12, media.viewInsets.bottom + 12),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: availableHeight),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 10),
                child: Center(
                  child: SizedBox(
                    width: 34,
                    height: 4,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Color(0xFFC7C7CC),
                        borderRadius: BorderRadius.all(Radius.circular(4)),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 12, 14),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(title,
                          style: const TextStyle(
                              fontSize: 20, fontWeight: FontWeight.w800)),
                    ),
                    IconButton(
                      tooltip: '닫기',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: SingleChildScrollView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
                  child: child,
                ),
              ),
              const Divider(height: 1),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 4,
                    runSpacing: 4,
                    children: actions,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SessionSizeDialog extends StatefulWidget {
  final int initialValue;
  const _SessionSizeDialog({required this.initialValue});

  @override
  State<_SessionSizeDialog> createState() => _SessionSizeDialogState();
}

class _SessionSizeDialogState extends State<_SessionSizeDialog> {
  late final FixedExtentScrollController _scrollController;
  late int _selected;

  @override
  void initState() {
    super.initState();
    _selected = widget.initialValue;
    _scrollController = FixedExtentScrollController(
      initialItem: ((_selected - 5) / 5).round().clamp(0, 39),
    );
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('기본 세션 크기 변경'),
      content: SizedBox(
        width: 240,
        height: 144,
        child: CupertinoPicker(
          itemExtent: 38,
          scrollController: _scrollController,
          onSelectedItemChanged: (index) {
            setState(() {
              _selected = 5 + index * 5;
            });
          },
          children: List.generate(
            40,
            (index) => Center(child: Text('${5 + index * 5}개')),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _selected),
          child: const Text('저장'),
        ),
      ],
    );
  }
}

class _RestoreArchiveSheet extends StatelessWidget {
  const _RestoreArchiveSheet({
    required this.points,
    required this.usedBytes,
    required this.onRestore,
    required this.onDelete,
  });

  final List<BookRestorePoint> points;
  final int usedBytes;
  final Future<void> Function(BookRestorePoint point) onRestore;
  final Future<void> Function(BookRestorePoint point) onDelete;

  String _size(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)}KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MB';
  }

  String _kind(String kind) => switch (kind) {
        'before_delete' => '삭제 전 보관',
        'before_restore' => '복원 전 보관',
        _ => '수정 전 보관',
      };

  @override
  Widget build(BuildContext context) => SizedBox(
        height: MediaQuery.sizeOf(context).height * .78,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('단어장 복원 보관함',
                  style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              Text(
                '계정 사용량 ${_size(usedBytes)} / 100MB · 수정 기록은 단어장별 최근 10개를 보관합니다.',
                style: const TextStyle(color: Color(0xFF6E6E73), fontSize: 12),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: points.isEmpty
                    ? const Center(child: Text('아직 복원 기록이 없습니다.'))
                    : ListView.separated(
                        itemCount: points.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final point = points[index];
                          final book = Map<String, dynamic>.from(
                              point.payload['book'] as Map? ?? const {});
                          final name = book['name']?.toString() ?? '이름 없는 단어장';
                          return ListTile(
                            contentPadding:
                                const EdgeInsets.symmetric(vertical: 5),
                            leading: Icon(
                              point.kind == 'before_delete'
                                  ? Icons.delete_outline
                                  : Icons.history,
                              color:
                                  point.kind == 'before_delete' ? coral : sea,
                            ),
                            title: Text(name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700)),
                            subtitle: Text(
                              '${_kind(point.kind)} · ${point.createdAt.toLocal().toString().substring(0, 16)} · ${_size(point.utf8Bytes.length)}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: PopupMenuButton<String>(
                              onSelected: (action) async {
                                if (action == 'restore') await onRestore(point);
                                if (action == 'delete') await onDelete(point);
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                    value: 'restore', child: Text('이 시점으로 복원')),
                                PopupMenuItem(
                                    value: 'delete', child: Text('영구 삭제')),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      );
}

class _CloudBackupOverviewSheet extends StatelessWidget {
  const _CloudBackupOverviewSheet({required this.overview});

  final CloudBackupOverview overview;

  String get fontLabel => switch (overview.japaneseFont) {
        'notoSerifJP' => 'Noto Serif JP',
        'sourceHanSerifJP' => 'Source Han Serif JP',
        _ => '기본 글꼴',
      };

  String get updatedAtLabel {
    final value = overview.updatedAt?.toLocal();
    if (value == null) return '시간 정보 없음';
    String two(int number) => number.toString().padLeft(2, '0');
    return '${value.year}.${two(value.month)}.${two(value.day)} '
        '${two(value.hour)}:${two(value.minute)}';
  }

  String activeUpdatedAtLabel(DateTime? updatedAt) {
    final value = updatedAt?.toLocal();
    if (value == null) return '저장 시간 없음';
    String two(int number) => number.toString().padLeft(2, '0');
    return '${value.month}.${two(value.day)} ${two(value.hour)}:${two(value.minute)}';
  }

  @override
  Widget build(BuildContext context) => FractionallySizedBox(
        heightFactor: .84,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            const Text('클라우드에 저장된 내용',
                style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text('마지막 백업 $updatedAtLabel',
                style: const TextStyle(color: Color(0xFF8E8E93), fontSize: 12)),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(
                  child: _CloudMetric(
                      label: '단어장', value: '${overview.books.length}개')),
              const SizedBox(width: 8),
              Expanded(
                  child: _CloudMetric(
                      label: '단어', value: '${overview.totalWords}개')),
              const SizedBox(width: 8),
              Expanded(
                  child: _CloudMetric(
                      label: '완료 세션',
                      value: '${overview.completedSessionCount}개')),
            ]),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('저장 방식',
                          style: TextStyle(fontWeight: FontWeight.w800)),
                      const SizedBox(height: 7),
                      const Text(
                        'Google 계정별 Firebase 공간에 단어장은 각각 분리하고, 단어·학습 상태·완료 세션·설정은 함께 저장합니다.',
                        style: TextStyle(
                            color: Color(0xFF8E8E93),
                            fontSize: 12,
                            height: 1.45),
                      ),
                      const Divider(height: 24),
                      Text(
                          '기본 세션 ${overview.sessionSize}개 · 학습일 ${overview.studyDayCount}일'),
                      const SizedBox(height: 5),
                      Text('일본어 글꼴 $fontLabel'),
                      if (overview.targetName.isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text('학습 목표 ${overview.targetName}'),
                      ],
                    ]),
              ),
            ),
            const SizedBox(height: 18),
            const Text('서버에 저장된 학습 진행',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            if (overview.activeStudies.isEmpty)
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('진행 중으로 저장된 학습이 없습니다.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Color(0xFF8E8E93))),
                ),
              )
            else
              ...overview.activeStudies.map((active) {
                final progress = active.progress.clamp(0.0, 1.0);
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(active.title,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w800)),
                          const SizedBox(height: 8),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(99),
                            child: LinearProgressIndicator(
                              minHeight: 7,
                              value: progress,
                              backgroundColor: const Color(0xFFE5E5EA),
                              valueColor:
                                  const AlwaysStoppedAnimation<Color>(sea),
                            ),
                          ),
                          const SizedBox(height: 7),
                          Text(
                            '${active.memorized}/${active.total} 외움 · '
                            '${active.remaining}개 남음 · '
                            '${activeUpdatedAtLabel(active.updatedAt)}',
                            style: const TextStyle(
                                color: Color(0xFF8E8E93), fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            const SizedBox(height: 18),
            const Text('저장된 단어장',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            if (overview.books.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text('저장된 단어장이 없습니다.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Color(0xFF8E8E93))),
              )
            else
              ...overview.books.map((book) => Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Card(
                      child: ListTile(
                        leading:
                            const Icon(Icons.menu_book_outlined, color: sea),
                        title: Text(book.name,
                            style:
                                const TextStyle(fontWeight: FontWeight.w700)),
                        subtitle: Text('${book.wordCount}개 단어'),
                        trailing: book.isFavorite
                            ? const Icon(Icons.star,
                                color: Color(0xFFFFB800), size: 19)
                            : null,
                      ),
                    ),
                  )),
          ],
        ),
      );
}

class _CloudMetric extends StatelessWidget {
  const _CloudMetric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 13),
        decoration: BoxDecoration(
          color: const Color(0xFFF2F2F7),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(children: [
          Text(value,
              style: const TextStyle(color: ink, fontWeight: FontWeight.w800)),
          const SizedBox(height: 3),
          Text(label,
              style: const TextStyle(color: Color(0xFF8E8E93), fontSize: 10)),
        ]),
      );
}

class _ChromeIcon extends StatelessWidget {
  const _ChromeIcon({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: size,
        child: CustomPaint(painter: _ChromeIconPainter()),
      );
}

class _ChromeIconPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2;
    final bounds = Rect.fromCircle(center: center, radius: radius);
    const colors = [Color(0xFFEA4335), Color(0xFFFBBC05), Color(0xFF34A853)];
    for (var index = 0; index < colors.length; index++) {
      canvas.drawArc(
        bounds,
        -pi / 2 + index * 2 * pi / 3,
        2 * pi / 3,
        true,
        Paint()..color = colors[index],
      );
    }
    canvas.drawCircle(center, radius * .47, Paint()..color = Colors.white);
    canvas.drawCircle(
        center, radius * .36, Paint()..color = const Color(0xFF4285F4));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(text,
            style: const TextStyle(
                color: Color(0xFF8E8E93),
                fontSize: 11,
                fontWeight: FontWeight.w800,
                letterSpacing: .4)),
      );
}

Future<bool> showCardFontSizeEditor(
  BuildContext context,
  VocaStore store, {
  Word? previewWord,
}) async {
  final word = previewWord ??
      Word(
        term: '日本語',
        reading: 'にほんご',
        meaning: '일본어',
        example: '毎日、日本語を勉強します。',
        exampleMeaning: '매일 일본어를 공부합니다.',
      );
  var overall = 1.0;
  var term = store.termFontSize;
  var reading = store.readingFontSize;
  var meaning = store.meaningFontSize;
  var meaningWeight = store.meaningFontWeight;
  var meaningOpacity = store.meaningOpacity;
  var example = store.exampleFontSize;
  var exampleMeaning = store.exampleMeaningFontSize;
  var readingAbove = store.readingAboveTerm;
  var showExamples = store.showExamples;
  var flipCard = store.flipCard;
  final values = await showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setModalState) => FractionallySizedBox(
        heightFactor: .94,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(children: [
            Row(children: [
              const Expanded(
                child: Text('학습 카드 설정',
                    style:
                        TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
              ),
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('취소')),
              const SizedBox(width: 4),
              FilledButton(
                key: const ValueKey('save-card-font-sizes'),
                onPressed: () => Navigator.pop(context, {
                  'term': term,
                  'reading': reading,
                  'meaning': meaning,
                  'meaningWeight': meaningWeight,
                  'meaningOpacity': meaningOpacity,
                  'example': example,
                  'exampleMeaning': exampleMeaning,
                  'readingAbove': readingAbove,
                  'showExamples': showExamples,
                  'flipCard': flipCard,
                }),
                child: const Text('저장'),
              ),
            ]),
            const SizedBox(height: 12),
            Expanded(
              child: SingleChildScrollView(
                child: Column(children: [
                  Container(
                    key: const ValueKey('font-size-card-preview'),
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(24, 24, 24, 22),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: const Color(0x14000000)),
                      boxShadow: const [
                        BoxShadow(
                            color: Color(0x14000000),
                            blurRadius: 18,
                            offset: Offset(0, 8)),
                      ],
                    ),
                    child: Column(children: [
                      const Align(
                        alignment: Alignment.centerLeft,
                        child: Text('카드 미리보기',
                            style: TextStyle(
                                color: Color(0xFF8E8E93), fontSize: 11)),
                      ),
                      const SizedBox(height: 22),
                      if (readingAbove) ...[
                        Text(word.reading,
                            key: const ValueKey('font-preview-reading'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: const Color(0xFF8E8E93),
                                fontSize: reading,
                                fontFamily:
                                    japaneseFontFamily(store) ?? 'monospace')),
                        const SizedBox(height: 8),
                      ],
                      Row(mainAxisSize: MainAxisSize.min, children: [
                        const SizedBox(width: 40),
                        Flexible(
                          child: Text(word.term,
                              key: const ValueKey('font-preview-term'),
                              maxLines: 2,
                              softWrap: true,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  color: ink,
                                  fontSize: term,
                                  fontFamily: japaneseFontFamily(store),
                                  fontWeight: FontWeight.w800)),
                        ),
                        const SizedBox(
                          width: 40,
                          child: Icon(Icons.copy_outlined,
                              size: 18, color: Color(0xFF8E8E93)),
                        ),
                      ]),
                      if (!readingAbove) ...[
                        const SizedBox(height: 8),
                        Text(word.reading,
                            key: const ValueKey('font-preview-reading'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: const Color(0xFF8E8E93),
                                fontSize: reading,
                                fontFamily:
                                    japaneseFontFamily(store) ?? 'monospace')),
                      ],
                      const SizedBox(height: 18),
                      Text(word.meaning,
                          key: const ValueKey('font-preview-meaning'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              color: ink.withValues(alpha: meaningOpacity),
                              fontSize: meaning,
                              fontFamily: japaneseFontFamily(store),
                              fontWeight: fontWeightFromValue(meaningWeight))),
                      if (showExamples && word.example.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        Text(word.example,
                            key: const ValueKey('font-preview-example'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: example,
                                fontFamily: japaneseFontFamily(store))),
                        const SizedBox(height: 6),
                        Text(word.exampleMeaning,
                            key: const ValueKey('font-preview-example-meaning'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: Colors.black54,
                                fontSize: exampleMeaning,
                                fontFamily: japaneseFontFamily(store))),
                      ],
                    ]),
                  ),
                  const SizedBox(height: 18),
                  SwitchListTile.adaptive(
                    key: const ValueKey('preview-reading-above-setting'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('발음을 단어 위에 표시'),
                    subtitle: Text(
                        readingAbove ? '발음 → 단어 → 뜻 순서' : '단어 → 발음 → 뜻 순서'),
                    value: readingAbove,
                    onChanged: (value) =>
                        setModalState(() => readingAbove = value),
                  ),
                  SwitchListTile.adaptive(
                    key: const ValueKey('preview-show-examples-setting'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('예문과 예문 뜻 표시'),
                    value: showExamples,
                    onChanged: (value) =>
                        setModalState(() => showExamples = value),
                  ),
                  SwitchListTile.adaptive(
                    key: const ValueKey('preview-flip-card-setting'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('카드 플립 효과'),
                    subtitle: Text(flipCard
                        ? '현재 켜짐\n탭하면 카드가 뒤집히며 정답을 보여줍니다.'
                        : '현재 꺼짐\n탭하면 정답이 카드 안에서 부드럽게 나타납니다.'),
                    value: flipCard,
                    onChanged: (value) => setModalState(() => flipCard = value),
                  ),
                  const Divider(),
                  _FontSizeSlider(
                    label: '전체 크기',
                    valueLabel: '${(overall * 100).round()}%',
                    value: overall,
                    min: .75,
                    max: 1.5,
                    divisions: 15,
                    onChanged: (value) => setModalState(() {
                      overall = value;
                      term = 32 * value;
                      reading = 14 * value;
                      meaning = 22 * value;
                      example = 16 * value;
                      exampleMeaning = 14 * value;
                    }),
                  ),
                  const Divider(),
                  _FontSizeSlider(
                    label: '단어',
                    valueLabel: '${term.round()}',
                    value: term,
                    min: 20,
                    max: 52,
                    divisions: 32,
                    onChanged: (value) => setModalState(() => term = value),
                  ),
                  _FontSizeSlider(
                    label: '발음',
                    valueLabel: '${reading.round()}',
                    value: reading,
                    min: 10,
                    max: 28,
                    divisions: 18,
                    onChanged: (value) => setModalState(() => reading = value),
                  ),
                  _FontSizeSlider(
                    label: '뜻',
                    valueLabel: '${meaning.round()}',
                    value: meaning,
                    min: 14,
                    max: 38,
                    divisions: 24,
                    onChanged: (value) => setModalState(() => meaning = value),
                  ),
                  _FontSizeSlider(
                    key: const ValueKey('meaning-weight-slider'),
                    label: '뜻 굵기',
                    valueLabel: '$meaningWeight',
                    value: meaningWeight.toDouble(),
                    min: 400,
                    max: 700,
                    divisions: 3,
                    onChanged: (value) => setModalState(
                        () => meaningWeight = (value / 100).round() * 100),
                  ),
                  _FontSizeSlider(
                    key: const ValueKey('meaning-opacity-slider'),
                    label: '뜻 진하기',
                    valueLabel: '${(meaningOpacity * 100).round()}%',
                    value: meaningOpacity,
                    min: .45,
                    max: 1,
                    divisions: 11,
                    onChanged: (value) =>
                        setModalState(() => meaningOpacity = value),
                  ),
                  _FontSizeSlider(
                    label: '예문',
                    valueLabel: '${example.round()}',
                    value: example,
                    min: 11,
                    max: 28,
                    divisions: 17,
                    onChanged: (value) => setModalState(() => example = value),
                  ),
                  _FontSizeSlider(
                    label: '예문 뜻',
                    valueLabel: '${exampleMeaning.round()}',
                    value: exampleMeaning,
                    min: 10,
                    max: 26,
                    divisions: 16,
                    onChanged: (value) =>
                        setModalState(() => exampleMeaning = value),
                  ),
                ]),
              ),
            ),
          ]),
        ),
      ),
    ),
  );
  if (values == null) return false;
  await store.setCardFontSizes(
    term: values['term'] as double,
    reading: values['reading'] as double,
    meaning: values['meaning'] as double,
    example: values['example'] as double,
    exampleMeaning: values['exampleMeaning'] as double,
  );
  await store.setMeaningStyle(
    fontWeight: values['meaningWeight'] as int,
    opacity: values['meaningOpacity'] as double,
  );
  await store.setReadingAboveTerm(values['readingAbove'] as bool);
  await store.setShowExamples(values['showExamples'] as bool);
  await store.setFlipCard(values['flipCard'] as bool);
  return true;
}

class _FontSizeSlider extends StatelessWidget {
  const _FontSizeSlider({
    super.key,
    required this.label,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
  });

  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) => Column(children: [
        Row(children: [
          Expanded(
              child: Text(label,
                  style: const TextStyle(fontWeight: FontWeight.w700))),
          Text(valueLabel,
              style: const TextStyle(color: sea, fontWeight: FontWeight.w800)),
        ]),
        Slider(
          value: value.clamp(min, max).toDouble(),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: onChanged,
        ),
      ]);
}

class _CircleStat extends StatelessWidget {
  const _CircleStat({required this.value, required this.label});
  final String value;
  final String label;
  @override
  Widget build(BuildContext context) => Container(
      width: 62,
      height: 62,
      decoration:
          const BoxDecoration(color: Color(0xFFFFEAE6), shape: BoxShape.circle),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Text(value,
            style: const TextStyle(
                color: coral, fontSize: 20, fontWeight: FontWeight.w900)),
        Text(label, style: const TextStyle(color: Colors.black54, fontSize: 11))
      ]));
}

class _Metric extends StatelessWidget {
  const _Metric(
      {required this.label, required this.value, required this.color});
  final String label;
  final String value;
  final Color color;
  @override
  Widget build(BuildContext context) => Card(
      child: Padding(
          padding: const EdgeInsets.all(20),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: const TextStyle(color: Colors.black54)),
            const SizedBox(height: 8),
            Text(value,
                style: TextStyle(
                    color: color, fontSize: 30, fontWeight: FontWeight.w900))
          ])));
}

final _latestCardFeedback = <String, String>{};

Future<bool> _saveEditedWord(
    BuildContext context, VocaStore store, Word updated, String bookId) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    final original = store.books
        .where((book) => book.id == bookId)
        .expand((book) => book.words)
        .where((word) => word.id == updated.id)
        .firstOrNull;
    if (original != null && original.meaning != updated.meaning) {
      final baseline = original.copyWith();
      final editingCoordinator = AutoBackupCoordinator.activeInstance;
      final editingAccount = editingCoordinator?.user?.uid;
      final candidates = store.matchingMeaningCards(updated, bookId);
      if (candidates.isNotEmpty) {
        final selected = <int>{};
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              title: const Text('같은 단어에도 뜻 반영'),
              scrollable: true,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var index = 0; index < candidates.length; index++)
                    CheckboxListTile(
                      value: selected.contains(index),
                      title: Text(candidates[index].bookName),
                      subtitle: Text(candidates[index].word.meaning),
                      onChanged: (checked) => setDialogState(() {
                        if (checked == true) {
                          selected.add(index);
                        } else {
                          selected.remove(index);
                        }
                      }),
                    ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context, false),
                  child: const Text('취소'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(selected.isEmpty ? '이 카드만 저장' : '선택한 카드도 저장'),
                ),
              ],
            ),
          ),
        );
        if (confirmed != true || !context.mounted) return false;
        if (editingCoordinator?.user?.uid != editingAccount) {
          throw StateError('편집 중 동기화 계정이 변경되었습니다.');
        }
        if (selected.isNotEmpty) {
          final operations = await store.updateWordWithMatchingMeanings(
            updated,
            bookId: bookId,
            original: baseline,
            targets: [for (final index in selected) candidates[index]],
          );
          final coordinator = AutoBackupCoordinator.activeInstance;
          final account = coordinator?.user?.uid;
          if (coordinator == null || !identical(coordinator.store, store)) {
            messenger?.showSnackBar(
              const SnackBar(content: Text('선택한 카드의 뜻을 기기에 저장했어요.')),
            );
            return true;
          }
          unawaited(() async {
            final results = await Future.wait(
              operations.map((operation) async {
                try {
                  return await coordinator.saveEditedCard(operation);
                } catch (_) {
                  return CardSaveOutcome.failed;
                }
              }),
            );
            if (messenger == null ||
                !messenger.mounted ||
                coordinator.user?.uid != account) {
              return;
            }
            final saved =
                results.where((r) => r == CardSaveOutcome.saved).length;
            messenger.showSnackBar(SnackBar(
              content: Text(saved == results.length
                  ? '카드 ${results.length}장의 뜻을 서버에 저장했어요.'
                  : '서버 저장 확인 $saved장 · 미확인 ${results.length - saved}장'),
            ));
          }());
          return true;
        }
      }
    }
    final operation = await store.updateWord(updated, bookId: bookId);
    if (operation == null) return true;
    final feedbackKey = '$bookId/${updated.id}';
    _latestCardFeedback[feedbackKey] = operation.id;
    final coordinator = AutoBackupCoordinator.activeInstance;
    final feedbackAccount = coordinator?.user?.uid;
    unawaited(() async {
      CardSaveOutcome outcome;
      try {
        outcome = coordinator != null && identical(coordinator.store, store)
            ? await coordinator.saveEditedCard(operation)
            : CardSaveOutcome.waiting;
      } catch (error, stackTrace) {
        await store.cloudChanges
            .recordDiagnostic('card_feedback_failed', data: {
          'operationId': operation.id,
          'error': error.toString(),
          'stackTrace': stackTrace.toString(),
        });
        outcome = CardSaveOutcome.failed;
      }
      if (messenger == null || !messenger.mounted) return;
      if (coordinator?.user?.uid != feedbackAccount) return;
      if (_latestCardFeedback[feedbackKey] != operation.id) return;
      final message = switch (outcome) {
        CardSaveOutcome.saved => operation.fields.length == 1 &&
                operation.fields.containsKey('meaning')
            ? '수정한 뜻을 서버에 저장했어요'
            : '카드 수정을 서버에 저장했어요',
        CardSaveOutcome.offline => '폰에 저장했어요. 연결되면 서버에 전송해요',
        CardSaveOutcome.waiting => '폰에 저장했어요. 서버 저장을 확인 중이에요',
        CardSaveOutcome.failed => '폰에는 저장됐지만 서버 전송에 실패했어요',
      };
      messenger.showSnackBar(SnackBar(content: Text(message)));
      if (outcome == CardSaveOutcome.waiting && coordinator != null) {
        final receipt = coordinator.cardSaveReceipt(operation.id);
        if (receipt != null) {
          final result = await receipt;
          if (messenger.mounted &&
              coordinator.user?.uid == feedbackAccount &&
              (result == CardSaveOutcome.saved ||
                  result == CardSaveOutcome.failed) &&
              _latestCardFeedback[feedbackKey] == operation.id) {
            // Replace the temporary “checking” notice. Queueing the final
            // receipt behind it makes a successful save appear invisible for
            // several seconds even though the server already confirmed it.
            messenger.hideCurrentSnackBar();
            messenger.showSnackBar(SnackBar(
                content: Text(result == CardSaveOutcome.saved
                    ? (operation.fields.length == 1 &&
                            operation.fields.containsKey('meaning')
                        ? '수정한 뜻을 서버에 저장했어요'
                        : '카드 수정을 서버에 저장했어요')
                    : '폰에는 저장됐지만 서버 전송에 실패했어요')));
          }
        }
      }
    }());
    return true;
  } catch (error, stackTrace) {
    await store.cloudChanges.recordDiagnostic('card_local_save_failed', data: {
      'bookId': bookId,
      'wordId': updated.id,
      'error': error.toString(),
      'stackTrace': stackTrace.toString(),
    });
    if (messenger != null && messenger.mounted) {
      messenger.showSnackBar(
          const SnackBar(content: Text('기기에 저장하지 못했어요. 수정 내용을 다시 확인해 주세요.')));
    }
    return false;
  }
}

Future<Word?> _showWordEditor(BuildContext context, Word word,
        {VocaStore? store, String? bookId}) =>
    showModalBottomSheet<Word>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) =>
          _WordEditorSheet(word: word, store: store, bookId: bookId),
    );

class _WordEditorSheet extends StatefulWidget {
  const _WordEditorSheet({required this.word, this.store, this.bookId});

  final Word word;
  final VocaStore? store;
  final String? bookId;

  @override
  State<_WordEditorSheet> createState() => _WordEditorSheetState();
}

class _WordEditorSheetState extends State<_WordEditorSheet> {
  late final Word _initialWord;
  late final TextEditingController term;
  late final TextEditingController reading;
  late final TextEditingController meaning;
  late final TextEditingController example;
  late final TextEditingController exampleMeaning;
  late final TextEditingController explanation;
  late bool isFavorite;

  @override
  void initState() {
    super.initState();
    _initialWord = widget.word.copyWith();
    term = TextEditingController(text: widget.word.term);
    reading = TextEditingController(text: widget.word.reading);
    meaning = TextEditingController(text: widget.word.meaning);
    example = TextEditingController(text: widget.word.example);
    exampleMeaning = TextEditingController(text: widget.word.exampleMeaning);
    explanation = TextEditingController(text: widget.word.explanation);
    isFavorite = widget.word.isFavorite;
  }

  @override
  void dispose() {
    term.dispose();
    reading.dispose();
    meaning.dispose();
    example.dispose();
    exampleMeaning.dispose();
    explanation.dispose();
    super.dispose();
  }

  void save() {
    if (term.text.trim().isEmpty) return;
    final latest = widget.store != null && widget.bookId != null
        ? widget.store!.resolveCard(widget.bookId!, widget.word.id) ??
            widget.word
        : widget.word;
    Navigator.pop(
      context,
      latest.copyWith(
        term: term.text.trim() == _initialWord.term ? null : term.text.trim(),
        reading: reading.text.trim() == _initialWord.reading
            ? null
            : reading.text.trim(),
        meaning: meaning.text.trim() == _initialWord.meaning
            ? null
            : meaning.text.trim(),
        example: example.text.trim() == _initialWord.example
            ? null
            : example.text.trim(),
        exampleMeaning:
            exampleMeaning.text.trim() == _initialWord.exampleMeaning
                ? null
                : exampleMeaning.text.trim(),
        explanation: explanation.text.trim() == _initialWord.explanation
            ? null
            : explanation.text.trim(),
        isFavorite: isFavorite == _initialWord.isFavorite ? null : isFavorite,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(
            20, 0, 20, MediaQuery.viewInsetsOf(context).bottom + 20),
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              const Expanded(
                child: Text('단어 수정',
                    style:
                        TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
              ),
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('취소')),
              const SizedBox(width: 4),
              FilledButton(onPressed: save, child: const Text('저장')),
            ]),
            const SizedBox(height: 16),
            if (widget.store != null && widget.bookId != null)
              ValueListenableBuilder<int>(
                valueListenable: widget.store!.cardChanges.revision,
                builder: (_, __, ___) => Text(
                    widget.store!.cardChanges
                        .statusFor(widget.bookId!, widget.word.id),
                    style: const TextStyle(
                        fontSize: 12, color: Color(0xFF8E8E93))),
              ),
            TextField(
                key: const ValueKey('word-term'),
                controller: term,
                autofocus: true,
                decoration: const InputDecoration(labelText: '단어')),
            const SizedBox(height: 10),
            TextField(
                key: const ValueKey('word-reading'),
                controller: reading,
                decoration: const InputDecoration(labelText: '발음')),
            const SizedBox(height: 10),
            TextField(
                key: const ValueKey('word-meaning'),
                controller: meaning,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                minLines: 3,
                maxLines: null,
                decoration: const InputDecoration(
                    labelText: '뜻', alignLabelWithHint: true)),
            const SizedBox(height: 10),
            TextField(
                key: const ValueKey('word-example'),
                controller: example,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '예문')),
            const SizedBox(height: 10),
            TextField(
                key: const ValueKey('word-example-meaning'),
                controller: exampleMeaning,
                maxLines: 2,
                decoration: const InputDecoration(labelText: '예문 뜻')),
            const SizedBox(height: 10),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('즐겨찾기'),
              value: isFavorite,
              onChanged: (value) => setState(() => isFavorite = value),
              secondary: Icon(isFavorite ? Icons.star : Icons.star_border,
                  color: isFavorite ? coral : Colors.grey),
            ),
            const SizedBox(height: 10),
            TextField(
                key: const ValueKey('word-explanation'),
                controller: explanation,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                minLines: 3,
                maxLines: null,
                decoration: const InputDecoration(
                    labelText: '설명문 (카드 빈 공간을 길게 눌러 보기)',
                    alignLabelWithHint: true)),
          ]),
        ),
      );
}

Future<String?> _askText(BuildContext context, String title, String initial) {
  return showDialog<String>(
      context: context,
      builder: (_) => _TextInputDialog(title: title, initial: initial));
}

class _TextInputDialog extends StatefulWidget {
  const _TextInputDialog({required this.title, required this.initial});

  final String title;
  final String initial;

  @override
  State<_TextInputDialog> createState() => _TextInputDialogState();
}

class _TextInputDialogState extends State<_TextInputDialog> {
  late final TextEditingController controller;

  @override
  void initState() {
    super.initState();
    controller = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
            key: const ValueKey('text-input-dialog'),
            controller: controller,
            autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('취소')),
          FilledButton(
              onPressed: () => Navigator.pop(context, controller.text),
              child: const Text('저장')),
        ],
      );
}

Future<void> showRelatedWordPicker(
  BuildContext context, {
  required VocaStore store,
  required RelatedWordRef source,
  Set<RelatedWordRef>? currentScope,
}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _RelatedWordPickerSheet(
        store: store,
        source: source,
        currentScope: currentScope,
      ),
    );

class RelatedWordsPanel extends StatelessWidget {
  const RelatedWordsPanel({
    super.key,
    required this.store,
    required this.source,
    required this.currentScope,
    required this.scopeOnly,
    required this.onScopeOnlyChanged,
    required this.onManage,
    this.compact = false,
  });

  final VocaStore store;
  final RelatedWordRef? source;
  final Set<RelatedWordRef>? currentScope;
  final bool scopeOnly;
  final ValueChanged<bool> onScopeOnlyChanged;
  final VoidCallback onManage;
  final bool compact;

  (Word, WordBook)? _lookup(RelatedWordRef reference) {
    for (final book in store.books) {
      if (book.id != reference.bookId) continue;
      for (final word in book.words) {
        if (word.id == reference.wordId) return (word, book);
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    if (wordRelations.isLoaded) return _buildLoaded(context);
    return FutureBuilder<void>(
      future: wordRelations.load(),
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return compact
              ? const SizedBox.shrink()
              : const Padding(
                  padding: EdgeInsets.only(top: 20),
                  child: _InlineLoading(),
                );
        }
        return _buildLoaded(context);
      },
    );
  }

  Widget _buildLoaded(BuildContext context) {
    final reference = source;
    if (reference == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: wordRelations,
      builder: (context, _) {
        var relatedReferences = wordRelations.relatedWordsFor(reference);
        if (scopeOnly && currentScope != null) {
          relatedReferences =
              relatedReferences.where(currentScope!.contains).toSet();
        }
        final rows = relatedReferences
            .map(_lookup)
            .whereType<(Word, WordBook)>()
            .toList(growable: false);
        if (rows.isEmpty && compact) return const SizedBox.shrink();
        return Padding(
          padding: EdgeInsets.only(top: compact ? 12 : 20),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.hub_outlined, size: 17, color: sea),
              const SizedBox(width: 6),
              Text('관련 단어',
                  style: TextStyle(
                      color: compact ? Colors.black54 : ink,
                      fontWeight: FontWeight.w800)),
              const Spacer(),
              if (currentScope != null)
                TextButton(
                  onPressed: () => onScopeOnlyChanged(!scopeOnly),
                  child: Text(scopeOnly ? '현재 학습' : '전체'),
                ),
              IconButton(
                tooltip: '관련 단어 편집',
                visualDensity: VisualDensity.compact,
                onPressed: onManage,
                icon: const Icon(Icons.add_link_outlined, size: 20),
              ),
            ]),
            if (rows.isEmpty)
              Text('연결한 단어가 없습니다.',
                  style: const TextStyle(color: Colors.black45, fontSize: 13))
            else
              Wrap(
                spacing: 7,
                runSpacing: 6,
                children: [
                  for (final row in rows)
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text('${row.$1.term} · ${row.$1.meaning}'),
                    ),
                ],
              ),
          ]),
        );
      },
    );
  }
}

class _RelatedWordPickerSheet extends StatefulWidget {
  const _RelatedWordPickerSheet({
    required this.store,
    required this.source,
    required this.currentScope,
  });

  final VocaStore store;
  final RelatedWordRef source;
  final Set<RelatedWordRef>? currentScope;

  @override
  State<_RelatedWordPickerSheet> createState() =>
      _RelatedWordPickerSheetState();
}

class _RelatedWordPickerSheetState extends State<_RelatedWordPickerSheet> {
  final query = TextEditingController();
  var scopeOnly = false;

  @override
  void dispose() {
    query.dispose();
    super.dispose();
  }

  List<(Word, WordBook)> get _results {
    final normalized = query.text.trim().toLowerCase();
    final rows = <(Word, WordBook)>[];
    for (final book in widget.store.books) {
      for (final word in book.words) {
        final reference = RelatedWordRef(bookId: book.id, wordId: word.id);
        if (reference == widget.source ||
            (scopeOnly &&
                !(widget.currentScope?.contains(reference) ?? false))) {
          continue;
        }
        final text = '${word.term} ${word.reading} ${word.meaning}';
        if (normalized.isNotEmpty && !text.toLowerCase().contains(normalized)) {
          continue;
        }
        rows.add((word, book));
      }
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(
            20, 0, 20, 24 + MediaQuery.viewInsetsOf(context).bottom),
        child: SizedBox(
          height: max(
              180,
              (MediaQuery.sizeOf(context).height -
                      MediaQuery.viewInsetsOf(context).bottom) *
                  .70),
          child: Column(children: [
            const Text('관련 단어 연결',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
            const SizedBox(height: 12),
            TextField(
              controller: query,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: '전체 단어장에서 단어·발음·뜻 검색',
              ),
            ),
            if (widget.currentScope != null)
              Align(
                alignment: Alignment.centerLeft,
                child: FilterChip(
                  label: const Text('현재 학습 범위만'),
                  selected: scopeOnly,
                  onSelected: (value) => setState(() => scopeOnly = value),
                ),
              ),
            const Padding(
              padding: EdgeInsets.only(bottom: 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '연결된 단어를 다시 누르면 그 단어가 그룹 전체에서 제외됩니다.',
                  style: TextStyle(color: Color(0xFF8E8E93), fontSize: 11),
                ),
              ),
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: wordRelations,
                builder: (context, _) {
                  final results = _results;
                  final relatedWords =
                      wordRelations.relatedWordsFor(widget.source);
                  return ListView.builder(
                    itemCount: results.length,
                    itemBuilder: (context, index) {
                      final row = results[index];
                      final target =
                          RelatedWordRef(bookId: row.$2.id, wordId: row.$1.id);
                      final related = relatedWords.contains(target);
                      return ListTile(
                        leading: Icon(related ? Icons.link : Icons.add_link,
                            color: related ? sea : Colors.black54),
                        title: Text(row.$1.term),
                        subtitle: Text(
                            '${row.$1.reading} · ${row.$1.meaning}\n${row.$2.name}'),
                        isThreeLine: true,
                        onTap: () async {
                          await wordRelations.toggle(widget.source, target);
                          if (mounted) setState(() {});
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ]),
        ),
      );
}

String _dDayText(int days) => days == 0
    ? 'D-day'
    : days > 0
        ? 'D-$days'
        : 'D+${days.abs()}';
