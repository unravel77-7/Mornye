import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:mornye/services/cover_store.dart';
import 'package:mornye/services/music_player_service.dart';
import 'package:mornye/services/smart_shuffle/brain/byok_ai_curator.dart';
import 'package:mornye/services/smart_shuffle/brain/local_taste_profiler.dart';
import 'package:mornye/services/smart_shuffle/brain/smart_shuffle_brain.dart';
import 'package:mornye/services/smart_shuffle/cache/mornye_track_resolver.dart';
import 'package:mornye/services/smart_shuffle/cache/smart_shuffle_prefetcher.dart';
import 'package:mornye/services/smart_shuffle/cache/temp_track_cache.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_interfaces.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/services/sqlite_helpers.dart' show normalizeLookupText;
import 'package:mornye/utils/artist_utils.dart';
import 'package:mornye/utils/file_access.dart';
import 'package:mornye/utils/logger.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

final AppLogger _log = AppLogger('SmartShuffleCoordinator');

const String _configPrefsKey = 'smart_shuffle_config_v1';
const String _playlistsPrefsKey = 'smart_shuffle_playlists_v1';
const String _unresolvedSourcePrefix = 'smart_shuffle:';

/// Coordinates [SmartShuffleBrain], [TempTrackCache], [MornyeTrackResolver],
/// and [SmartShufflePrefetcher] with [MusicPlayerRuntime] and persisted
/// [SmartShuffleConfig] state.
class SmartShuffleCoordinator implements SmartShuffleRuntimeBridge {
  SmartShuffleCoordinator({
    TempTrackCacheInterface? cache,
    MornyeTrackResolverBridge? resolver,
    SmartShufflePrefetcher? prefetcher,
    LocalTasteProfiler? tasteProfiler,
    ByokAiCurator? aiCurator,
    SmartShuffleBrain? brain,
    MusicPlayerRuntime? runtime,
    Future<SharedPreferences> Function()? preferences,
  }) : cache = cache ?? TempTrackCache.instance,
       resolver = resolver ?? MornyeTrackResolver.instance,
       tasteProfiler = tasteProfiler ?? LocalTasteProfiler(),
       aiCurator = aiCurator ?? ByokAiCurator(),
       _runtime = runtime ?? musicPlayerRuntime,
       _preferences = preferences ?? SharedPreferences.getInstance {
    this.prefetcher =
        prefetcher ??
        SmartShufflePrefetcher(cache: this.cache, resolver: this.resolver);
    this.brain =
        brain ??
        SmartShuffleBrain(
          tasteProfiler: this.tasteProfiler,
          aiCurator: this.aiCurator,
          resolver: this.resolver,
        );
  }

  static final SmartShuffleCoordinator instance = SmartShuffleCoordinator();

  final TempTrackCacheInterface cache;
  final MornyeTrackResolverBridge resolver;
  late final SmartShufflePrefetcher prefetcher;
  final LocalTasteProfiler tasteProfiler;
  final ByokAiCurator aiCurator;
  late final SmartShuffleBrain brain;
  final MusicPlayerRuntime _runtime;
  final Future<SharedPreferences> Function() _preferences;

  final ValueNotifier<SmartShuffleConfig> configNotifier =
      ValueNotifier<SmartShuffleConfig>(const SmartShuffleConfig());
  final ValueNotifier<List<SmartPlaylist>> playlistsNotifier =
      ValueNotifier<List<SmartPlaylist>>(const <SmartPlaylist>[]);
  final ValueNotifier<TasteProfileSummary?> tasteProfileNotifier =
      ValueNotifier<TasteProfileSummary?>(null);
  final ValueNotifier<bool> generatingPlaylistsNotifier = ValueNotifier<bool>(
    false,
  );
  final ValueNotifier<String?> playlistErrorNotifier = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<String> vibeSteeringNotifier = ValueNotifier<String>('');
  final ValueNotifier<Set<String>> cachedKeysNotifier =
      ValueNotifier<Set<String>>(const <String>{});
  final ValueNotifier<Set<String>> resolvingKeysNotifier =
      ValueNotifier<Set<String>>(const <String>{});

  final Map<String, SmartShuffleCandidate> _knownCandidates =
      <String, SmartShuffleCandidate>{};
  final Map<String, SmartShuffleCandidate> _sessionPlayedBySongKey =
      <String, SmartShuffleCandidate>{};
  final Map<String, SmartShuffleCandidate> _sessionDismissedBySongKey =
      <String, SmartShuffleCandidate>{};

  Future<void>? _initFuture;
  Future<void> _configWriteChain = Future<void>.value();
  bool _syncingPlayerShuffle = false;
  String? _lastPrefetchedTrackKey;
  DateTime? _lastTopUpAttemptAt;
  DateTime? _noMatchBackoffUntil;
  DateTime? _lastBrainFetchAt;
  String _lastBrainFetchSignature = '';
  SmartShuffleCandidate? _anchoredSeedCandidate;
  bool _preserveAnchorOnNextTrackChange = false;
  int _queueResetGeneration = 0;
  int _playNowGeneration = 0;
  String? _activePlayNowTargetKey;
  bool _lastPlayNowFailed = false;
  bool _rescheduleFillAfterTurn = false;
  Future<void>? _prefetchTurnFuture;
  Future<List<PlayableMedia>>? _fillFuture;
  int _fillFutureResetGen = -1;
  final List<SmartShuffleCandidate> _rankedReserve = <SmartShuffleCandidate>[];
  String _reserveSignature = '';
  Future<void>? _reserveRefreshFuture;
  int _consecutiveQuickSkips = 0;
  final Set<String> _sessionSuppressedArtists = <String>{};
  final List<SmartShuffleCandidate> _sessionEngagedTracks =
      <SmartShuffleCandidate>[];
  String? _cachedRootDirPath;
  static const int _maxKnownCandidates = 512;
  static const int _maxSessionMapEntries = 256;
  static const Duration _brainFetchCooldown = Duration(seconds: 20);

  int nextPlayNowGeneration() => ++_playNowGeneration;

  bool isLatestPlayNowGeneration(int token) => token == _playNowGeneration;

  bool consumeLastPlayNowFailed() {
    final failed = _lastPlayNowFailed;
    _lastPlayNowFailed = false;
    return failed;
  }

  SmartShuffleConfig get config => configNotifier.value;

  @override
  bool get isSmartShuffleActive =>
      config.mode == SmartShuffleMode.smartShuffle;

  Stream<TempCacheStats> get cacheStatsStream => cache.statsStream;

  Future<TempCacheStats> getCacheStats() => cache.getStats();

  /// Loads persisted configuration & API keys, initializes [TempTrackCache]
  /// (including orphaned `.part`/`.tmp` cleanup), and binds to
  /// [MusicPlayerRuntime].
  Future<void> initialize() {
    final existing = _initFuture;
    if (existing != null) return existing;
    final future = _initialize().catchError((Object error, StackTrace st) {
      if (identical(_initFuture, null)) return;
      _initFuture = null;
      Error.throwWithStackTrace(error, st);
    });
    _initFuture = future;
    return future;
  }

  /// Releases coordinator resources. Safe to call in tests or teardown.
  void dispose() {
    resolver.cancelBackgroundDownloads();
    configNotifier.dispose();
    playlistsNotifier.dispose();
    tasteProfileNotifier.dispose();
    generatingPlaylistsNotifier.dispose();
    playlistErrorNotifier.dispose();
    vibeSteeringNotifier.dispose();
    cachedKeysNotifier.dispose();
    resolvingKeysNotifier.dispose();
  }

  Future<void> _initialize() async {
    _runtime.smartShuffle = this;
    var loadedConfig = const SmartShuffleConfig();
    try {
      final prefs = await _preferences();
      final rawConfig = prefs.getString(_configPrefsKey);
      if (rawConfig != null && rawConfig.trim().isNotEmpty) {
        final decoded = jsonDecode(rawConfig);
        if (decoded is Map) {
          loadedConfig = SmartShuffleConfig.fromJson(
            decoded.cast<String, dynamic>(),
          );
        }
      }
      loadedConfig = await aiCurator.hydrateConfigKeys(loadedConfig);

      final rawPlaylists = prefs.getString(_playlistsPrefsKey);
      if (rawPlaylists != null && rawPlaylists.trim().isNotEmpty) {
        final decodedPlaylists = jsonDecode(rawPlaylists);
        if (decodedPlaylists is List) {
          final loadedPlaylists = <SmartPlaylist>[];
          for (final item in decodedPlaylists) {
            if (item is! Map) continue;
            try {
              loadedPlaylists.add(
                SmartPlaylist.fromJson(item.cast<String, dynamic>()),
              );
            } catch (error) {
              _log.w('Skipping malformed saved SmartPlaylist: $error');
            }
          }
          playlistsNotifier.value = List<SmartPlaylist>.unmodifiable(
            loadedPlaylists,
          );
          for (final playlist in loadedPlaylists) {
            for (final candidate in playlist.tracks) {
              _rememberCandidate(candidate);
            }
          }
        }
      }
    } catch (error) {
      _log.w('Failed to load Smart Shuffle preferences: $error');
    }

    configNotifier.value = loadedConfig;

    try {
      await cache.initialize(loadedConfig);
      if (cache is TempTrackCache) {
        final dir = await (cache as TempTrackCache).cacheDirectory();
        _cachedRootDirPath = await dir.resolveSymbolicLinks();
      }
    } catch (error) {
      _log.w('Failed to initialize TempTrackCache: $error');
    }

    try {
      await tasteProfiler.initialize();
      tasteProfileNotifier.value = await brain.buildTasteProfile();
    } catch (error) {
      _log.w('Failed to initialize LocalTasteProfiler: $error');
    }

    _syncHandlerMode(loadedConfig.mode);
    SmartShuffleDebugLog.instance.log(
      'Init',
      'Ready (mode=${loadedConfig.mode.name}, playlists=${playlistsNotifier.value.length})',
    );
  }

  Future<void> updateConfig(SmartShuffleConfig next) {
    final completer = Completer<void>();
    _configWriteChain = _configWriteChain.then((_) async {
      try {
        await _updateConfigSerialized(next);
        completer.complete();
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<void> _updateConfigSerialized(SmartShuffleConfig next) async {
    await initialize();
    final previous = configNotifier.value;
    configNotifier.value = next;

    if (next.geminiApiKey != previous.geminiApiKey) {
      await _persistProviderKey(AiProviderType.gemini, next.geminiApiKey);
    }
    if (next.groqApiKey != previous.groqApiKey) {
      await _persistProviderKey(AiProviderType.groq, next.groqApiKey);
    }
    if (next.openAiCompatibleApiKey != previous.openAiCompatibleApiKey) {
      await _persistProviderKey(
        AiProviderType.openaiCompatible,
        next.openAiCompatibleApiKey,
      );
    }

    try {
      final prefs = await _preferences();
      await prefs.setString(_configPrefsKey, jsonEncode(next.toJson()));
    } catch (error) {
      _log.w('Failed to persist SmartShuffleConfig: $error');
    }

    if (next.maxCacheBytes != previous.maxCacheBytes ||
        next.cacheSoftMarginBytes != previous.cacheSoftMarginBytes) {
      try {
        if (cache is TempTrackCache) {
          await (cache as TempTrackCache).updateLimits(next);
        } else {
          await cache.initialize(next);
        }
        await cache.enforceBudget(
          maxBytes: next.maxCacheBytes,
          softMarginBytes: next.cacheSoftMarginBytes,
        );
      } catch (error) {
        _log.w('Failed to update TempTrackCache budget: $error');
      }
    }

    if (next.mode != previous.mode) {
      _syncHandlerMode(next.mode);
    }
    if (next.prioritizeLovedTracks != previous.prioritizeLovedTracks ||
        next.discoveryLevel != previous.discoveryLevel ||
        next.aiProvider != previous.aiProvider ||
        next.blockedArtists.join('|') != previous.blockedArtists.join('|') ||
        next.customSeedPreferences.join('|') !=
            previous.customSeedPreferences.join('|')) {
      _invalidateReserve();
    }
  }

  Future<void> _persistProviderKey(AiProviderType provider, String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await aiCurator.clearApiKey(provider);
    } else {
      await aiCurator.saveApiKey(provider, trimmed);
    }
  }

  Future<void> setMode(SmartShuffleMode mode) async {
    await initialize();
    SmartShuffleDebugLog.instance.log('Mode', 'Switched to ${mode.name}');
    if (config.mode != mode) {
      await updateConfig(config.copyWith(mode: mode));
    } else {
      _syncHandlerMode(mode);
    }
    if (mode == SmartShuffleMode.smartShuffle) {
      _lastPrefetchedTrackKey = null;
      _lastTopUpAttemptAt = null;
      _noMatchBackoffUntil = null;
      _triggerImmediateFillIfNeeded();
    }
  }

  @override
  void onManualQueueReset() {
    _queueResetGeneration++;
    _prefetchTurnFuture = null;
    _rescheduleFillAfterTurn = false;
    _anchoredSeedCandidate = null;
    _preserveAnchorOnNextTrackChange = false;
    _lastPrefetchedTrackKey = null;
    _lastTopUpAttemptAt = null;
    _noMatchBackoffUntil = null;
    _consecutiveQuickSkips = 0;
    _sessionSuppressedArtists.clear();
    _sessionEngagedTracks.clear();
    _sessionPlayedBySongKey.clear();
    _invalidateReserve();
    resolver.cancelBackgroundDownloads();
  }

  void _invalidateReserve() {
    _rankedReserve.clear();
    _reserveSignature = '';
    _lastBrainFetchAt = null;
    _lastBrainFetchSignature = '';
  }

  int _aheadTargetFor(SmartShuffleConfig cfg) => cfg.prefetchAheadCount > 0
      ? cfg.prefetchAheadCount.clamp(3, 8)
      : SmartShuffleConfig.defaultPrefetchAheadCount;

  int _aheadCeilingFor(SmartShuffleConfig cfg) =>
      (_aheadTargetFor(cfg) + 1).clamp(4, 8);

  String _reserveSignatureFor(SmartShuffleCandidate? seed) {
    final sortedSuppressed = _sessionSuppressedArtists.toList()..sort();
    return '${seed?.trackKey ?? ''}|${vibeSteeringNotifier.value}|${config.discoveryLevel.toStringAsFixed(2)}|${config.aiProvider.name}|${config.prioritizeLovedTracks}|${config.blockedArtists.join(',')}|${config.customSeedPreferences.join(',')}|${sortedSuppressed.join(',')}';
  }

  void _syncHandlerMode(SmartShuffleMode mode) {
    final handler = _runtime.handler;
    if (handler == null || handler.isDisposed) return;
    _syncingPlayerShuffle = true;
    final targetShuffle = mode == SmartShuffleMode.off
        ? AudioServiceShuffleMode.none
        : AudioServiceShuffleMode.all;
    unawaited(
      handler
          .setShuffleMode(targetShuffle)
          .whenComplete(() {
            _syncingPlayerShuffle = false;
          })
          .catchError((_) {}),
    );
    handler.refreshAutoplayMode();
  }

  void _triggerImmediateFillIfNeeded() {
    final handler = _runtime.handler;
    if (handler == null || handler.isDisposed) return;
    final state = handler.playbackState.value;
    final item = handler.mediaItem.value;
    if (item == null) return;
    final current = _mediaFromItem(item);
    if (current == null || !current.kind.isSong) return;
    final ctx = handler.smartShuffleContextMedia();
    onPlaybackPosition(
      current: current,
      position: state.position,
      duration: item.duration,
      recent: ctx.recent,
      upcoming: ctx.upcoming,
      onEnqueue: handler.enqueueSmartShuffle,
    );
  }

  @override
  void onPlayerShuffleModeChanged(AudioServiceShuffleMode mode) {
    if (_syncingPlayerShuffle) return;
    final currentMode = config.mode;
    if (mode == AudioServiceShuffleMode.none &&
        currentMode != SmartShuffleMode.off) {
      unawaited(updateConfig(config.copyWith(mode: SmartShuffleMode.off)));
    } else if (mode == AudioServiceShuffleMode.all &&
        currentMode == SmartShuffleMode.off) {
      unawaited(updateConfig(config.copyWith(mode: SmartShuffleMode.shuffle)));
    }
  }

  @override
  void onActiveTrackChanged(
    PlayableMedia? current,
    List<PlayableMedia> upcoming,
  ) {
    if (current == null || !current.kind.isSong) return;
    _lastPrefetchedTrackKey = null;
    _lastTopUpAttemptAt = null;
    _noMatchBackoffUntil = null;
    final currentCandidate = _candidateFromMedia(current);
    _recordSessionPlayed(currentCandidate);
    if (_preserveAnchorOnNextTrackChange) {
      _preserveAnchorOnNextTrackChange = false;
    } else if (!current.smartShuffle && _anchoredSeedCandidate == null) {
      _anchoredSeedCandidate = currentCandidate;
    }
    final activeKey = _trackKeyForMedia(current);
    final aheadTarget = _aheadTargetFor(config);
    final upcomingKeys = [
      for (final item in upcoming.take(aheadTarget))
        _trackKeyForMedia(item),
    ];
    unawaited(
      prefetcher
          .setActiveTrack(activeKey, upcomingPrefetchedKeys: upcomingKeys)
          .catchError((Object error) {
            _log.d('Cache pin update skipped: $error');
          }),
    );
    final isPendingPlayNow =
        !current.smartShuffle &&
        current.source.startsWith(_unresolvedSourcePrefix);
    final upcomingSmartCount = upcoming.where((item) => item.smartShuffle).length;
    if (!isPendingPlayNow &&
        isSmartShuffleActive &&
        upcomingSmartCount < aheadTarget) {
      if (_prefetchTurnFuture != null) {
        _rescheduleFillAfterTurn = true;
      } else {
        unawaited(Future<void>.microtask(_triggerImmediateFillIfNeeded));
      }
    }
  }

  @override
  void onPlaybackPosition({
    required PlayableMedia current,
    required Duration position,
    required Duration? duration,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
    required Future<void> Function(List<PlayableMedia> items) onEnqueue,
  }) {
    if (!current.kind.isSong) return;
    final hasSmartUpcoming = upcoming.any((item) => item.smartShuffle);
    if (!isSmartShuffleActive && !hasSmartUpcoming) return;

    final aheadTarget = _aheadTargetFor(config);
    final upcomingSmartCount = upcoming.where((item) => item.smartShuffle).length;
    final needsTopUp = isSmartShuffleActive && upcomingSmartCount < aheadTarget;

    if (_prefetchTurnFuture != null) {
      if (needsTopUp) _rescheduleFillAfterTurn = true;
      return;
    }
    final noMatchBackoff = _noMatchBackoffUntil;
    if (noMatchBackoff != null && DateTime.now().isBefore(noMatchBackoff)) {
      return;
    }
    final activeKey = _trackKeyForMedia(current);
    if (_lastPrefetchedTrackKey == activeKey && !needsTopUp) {
      return;
    }
    if (needsTopUp &&
        _lastPrefetchedTrackKey == activeKey &&
        _lastTopUpAttemptAt != null &&
        DateTime.now().difference(_lastTopUpAttemptAt!) <
            const Duration(seconds: 4)) {
      return;
    }

    if (!needsTopUp &&
        !prefetcher.shouldPrefetch(
          position: position,
          duration: duration,
          threshold: config.prefetchThreshold,
        )) {
      return;
    }

    _lastPrefetchedTrackKey = activeKey;
    _lastTopUpAttemptAt = DateTime.now();
    final resetGen = _queueResetGeneration;
    late final Future<void> turnFuture;
    turnFuture =
        _runPrefetchTurn(
          resetGen: resetGen,
          current: current,
          position: position,
          duration: duration,
          recent: recent,
          upcoming: upcoming,
          onEnqueue: onEnqueue,
        ).whenComplete(() {
          if (identical(_prefetchTurnFuture, turnFuture)) {
            _prefetchTurnFuture = null;
          }
          if (_rescheduleFillAfterTurn &&
              _queueResetGeneration == resetGen &&
              isSmartShuffleActive) {
            _rescheduleFillAfterTurn = false;
            _lastTopUpAttemptAt = null;
            unawaited(Future<void>.microtask(_triggerImmediateFillIfNeeded));
          }
        });
    _prefetchTurnFuture = turnFuture;
  }

  Future<void> _runPrefetchTurn({
    required int resetGen,
    required PlayableMedia current,
    required Duration position,
    required Duration? duration,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
    required Future<void> Function(List<PlayableMedia> items) onEnqueue,
  }) async {
    await initialize();
    if (_queueResetGeneration != resetGen) return;
    final aheadTarget = _aheadTargetFor(config);
    final aheadCeiling = _aheadCeilingFor(config);

    if (!isSmartShuffleActive) {
      final upcomingCandidates = [
        for (final item in upcoming) _candidateFromMedia(item),
      ];
      if (upcomingCandidates.isEmpty) return;
      await prefetcher.onPlaybackProgress(
        activeTrackKey: _trackKeyForMedia(current),
        position: position,
        duration: duration,
        upcomingCandidates: upcomingCandidates,
        config: config,
      );
      return;
    }

    // Read live handler state across passes so rapid skips feed continuous
    // 2-by-2 downloads without losing track of in-flight work.
    for (var pass = 0; pass < 3; pass++) {
      if (_queueResetGeneration != resetGen || !isSmartShuffleActive) return;

      final handler = _runtime.handler;
      final hasLiveHandler = handler != null && !handler.isDisposed;
      final liveItem = hasLiveHandler ? handler.mediaItem.value : null;
      final liveCurrent =
          (liveItem != null ? _mediaFromItem(liveItem) : null) ?? current;
      if (!liveCurrent.kind.isSong) return;

      final liveCtx = hasLiveHandler ? handler.smartShuffleContextMedia() : null;
      final liveRecent = liveCtx?.recent ?? recent;
      final liveUpcoming = liveCtx?.upcoming ?? upcoming;
      final liveActiveKey = _trackKeyForMedia(liveCurrent);
      final liveUpcomingCandidates = [
        for (final item in liveUpcoming) _candidateFromMedia(item),
      ];

      final upcomingSmartAtStart = liveUpcoming
          .where((item) => item.smartShuffle)
          .length;
      if (upcomingSmartAtStart >= aheadTarget &&
          (pass > 0 ||
              !prefetcher.shouldPrefetch(
                position: position,
                duration: duration,
                threshold: config.prefetchThreshold,
              ))) {
        return;
      }

      // Verify any unresolved items already sitting in upcoming queue first.
      final unverifiedUpcoming = <SmartShuffleCandidate>[
        for (final item in liveUpcoming)
          if (item.source.startsWith(_unresolvedSourcePrefix) ||
              (!item.source.startsWith('network://') &&
                  !(await fileExists(item.source))))
            _candidateFromMedia(item),
      ];
      if (_queueResetGeneration != resetGen || !isSmartShuffleActive) return;
      if (unverifiedUpcoming.isNotEmpty) {
        _setResolvingKeys(unverifiedUpcoming.map((c) => c.trackKey), true);
        try {
          final verifiedExisting = await prefetcher.verifyBeforeQueue(
            candidates: unverifiedUpcoming,
            config: config,
            maxCount: aheadTarget,
          );
          _markCandidatesCached(verifiedExisting);
        } finally {
          _setResolvingKeys(unverifiedUpcoming.map((c) => c.trackKey), false);
        }
        if (_queueResetGeneration != resetGen || !isSmartShuffleActive) return;
      }

      final afterCtx = hasLiveHandler ? handler.smartShuffleContextMedia() : null;
      final refreshedUpcoming = afterCtx?.upcoming ?? liveUpcoming;
      final upcomingSmartCount = refreshedUpcoming
          .where((item) => item.smartShuffle)
          .length;
      final missing = aheadTarget - upcomingSmartCount;
      if (missing <= 0) {
        await prefetcher.updatePins(
          activeTrackKey: liveActiveKey,
          prefetchedTrackKeys: liveUpcomingCandidates.map((c) => c.trackKey),
        );
        _markCandidatesCached(liveUpcomingCandidates);
        return;
      }

      final headroom = (aheadCeiling - upcomingSmartCount).clamp(1, aheadCeiling);
      // Batch 2-by-2 on skips so skipping 1 starts 2 concurrent downloads cleanly.
      final batchTarget = missing >= 2 ? missing : 2.clamp(1, headroom);

      final currentCandidate = _candidateFromMedia(liveCurrent);
      _recordSessionPlayed(currentCandidate);
      final seedCandidate = _anchoredSeedCandidate ?? currentCandidate;
      final recentCandidates = _mergeSessionRecentHistory(
        liveRecent,
        currentCandidate,
      );

      final poolResult = await _obtainReserveBatchWithMeta(
        seed: seedCandidate,
        recentHistory: recentCandidates,
        upcoming: [
          for (final item in refreshedUpcoming) _candidateFromMedia(item),
        ],
        batchSize: (batchTarget + 4).clamp(6, 10),
      );
      final pool = poolResult.batch;
      final fetchedFromBrainThisCycle = poolResult.fetchedFromBrain;
      if (_queueResetGeneration != resetGen || !isSmartShuffleActive) return;
      if (pool.isEmpty) {
        _noMatchBackoffUntil = DateTime.now().add(const Duration(seconds: 45));
        return;
      }

      final existingSources = <String>{
        liveCurrent.source,
        for (final item in refreshedUpcoming) item.source,
      };
      final addedTrackKeys = <String>[];
      var enqueuedCount = 0;

      _setResolvingKeys(pool.take(batchTarget + 1).map((c) => c.trackKey), true);
      try {
        await prefetcher.verifyBeforeQueue(
          candidates: pool,
          config: config,
          maxCount: batchTarget,
          onVerified: (candidate) async {
            if (_queueResetGeneration != resetGen || !isSmartShuffleActive) {
              return;
            }
            _markCandidatesCached(<SmartShuffleCandidate>[candidate]);
            final media = _playableFromCandidate(candidate);
            final latestUpcoming =
                (hasLiveHandler ? handler.smartShuffleContextMedia().upcoming : null) ??
                refreshedUpcoming;
            final latestMediaItem =
                hasLiveHandler ? handler.mediaItem.value : null;
            final latestCurrentSource =
                (latestMediaItem != null
                    ? _mediaFromItem(latestMediaItem)?.source
                    : null) ??
                liveCurrent.source;
            if (media.source != latestCurrentSource &&
                !latestUpcoming.any((u) => u.source == media.source) &&
                existingSources.add(media.source)) {
              enqueuedCount++;
              addedTrackKeys.add(candidate.trackKey);
              SmartShuffleDebugLog.instance.log(
                'Lookahead',
                'Queued $enqueuedCount/$batchTarget: "${candidate.title}" (${refreshedUpcoming.length + enqueuedCount}/$aheadTarget)',
              );
              await onEnqueue(<PlayableMedia>[media]);
            }
          },
        );
      } finally {
        _setResolvingKeys(
          pool.take(batchTarget + 1).map((c) => c.trackKey),
          false,
        );
      }
      if (_queueResetGeneration != resetGen || !isSmartShuffleActive) return;
      if (_reserveSignature == _reserveSignatureFor(seedCandidate)) {
        final consumedKeys = addedTrackKeys.toSet();
        final queuedSongKeys = <String>{
          _songIdentityKey(currentCandidate),
          for (final item in refreshedUpcoming)
            _songIdentityKey(_candidateFromMedia(item)),
          for (final item in (hasLiveHandler
              ? handler.smartShuffleContextMedia().upcoming
              : const <PlayableMedia>[]))
            _songIdentityKey(_candidateFromMedia(item)),
        };
        final unconsumed = <SmartShuffleCandidate>[
          for (final c in pool)
            if (!consumedKeys.contains(c.trackKey) &&
                !queuedSongKeys.contains(_songIdentityKey(c)) &&
                !prefetcher.isOnFailureCooldown(c.trackKey))
              c,
        ];
        if (unconsumed.isNotEmpty) {
          _rankedReserve.insertAll(0, unconsumed);
        }
      }

      if (enqueuedCount == 0) {
        _noMatchBackoffUntil = DateTime.now().add(const Duration(seconds: 45));
        return;
      }
      _noMatchBackoffUntil = null;
      await prefetcher.updatePins(
        activeTrackKey: liveActiveKey,
        prefetchedTrackKeys: [
          for (final item in refreshedUpcoming) _trackKeyForMedia(item),
          ...addedTrackKeys,
        ],
      );

      // Keep reserve warm asynchronously whenever it drops below 5 tracks,
      // unless we already fetched from Brain during this exact fill cycle.
      if (_rankedReserve.length < 5 && !fetchedFromBrainThisCycle) {
        _warmReserveInBackground(
          seed: seedCandidate,
          recentHistory: recentCandidates,
          upcoming: [
            for (final item in refreshedUpcoming) _candidateFromMedia(item),
          ],
        );
      }

      // If no live handler (direct unit test call) or queue reached target, exit.
      if (!hasLiveHandler) return;
      final postCtx = handler.smartShuffleContextMedia();
      if (postCtx.upcoming.where((item) => item.smartShuffle).length >=
          aheadTarget) {
        return;
      }
      if (_rescheduleFillAfterTurn) {
        _rescheduleFillAfterTurn = false;
      }
    }
  }

  Future<List<SmartShuffleCandidate>> _obtainReserveBatch({
    required SmartShuffleCandidate seed,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcoming,
    required int batchSize,
  }) async {
    final res = await _obtainReserveBatchWithMeta(
      seed: seed,
      recentHistory: recentHistory,
      upcoming: upcoming,
      batchSize: batchSize,
    );
    return res.batch;
  }

  Future<({List<SmartShuffleCandidate> batch, bool fetchedFromBrain})>
  _obtainReserveBatchWithMeta({
    required SmartShuffleCandidate seed,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcoming,
    required int batchSize,
  }) async {
    final sig = _reserveSignatureFor(seed);
    if (_reserveSignature != sig) {
      _rankedReserve.clear();
      _reserveSignature = sig;
    }

    final pool = _popEligibleFromReserve(
      recentHistory: recentHistory,
      upcoming: upcoming,
      limit: batchSize,
    );
    if (pool.isNotEmpty) {
      return (batch: pool, fetchedFromBrain: false);
    }

    final picked = await brain.pickNextTracks(
      currentTrack: seed,
      recentHistory: recentHistory,
      upcomingQueue: upcoming,
      config: config,
      count: 18,
      vibeSteering: vibeSteeringNotifier.value,
      sessionSuppressedArtists: _sessionSuppressedArtists,
      recentSkipped: _sessionDismissedBySongKey.values.toList(growable: false),
    );
    _lastBrainFetchAt = DateTime.now();
    _lastBrainFetchSignature = sig;
    if (picked.isEmpty) {
      return (batch: const <SmartShuffleCandidate>[], fetchedFromBrain: true);
    }

    _rankedReserve
      ..clear()
      ..addAll(picked);
    _reserveSignature = sig;
    return (
      batch: _popEligibleFromReserve(
        recentHistory: recentHistory,
        upcoming: upcoming,
        limit: batchSize,
      ),
      fetchedFromBrain: true,
    );
  }

  List<SmartShuffleCandidate> _popEligibleFromReserve({
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcoming,
    required int limit,
  }) {
    if (_rankedReserve.isEmpty || limit <= 0) {
      return const <SmartShuffleCandidate>[];
    }
    final excludedKeys = <String>{
      for (final item in recentHistory) _songIdentityKey(item),
      for (final item in upcoming) _songIdentityKey(item),
      for (final dismissed in _sessionDismissedBySongKey.values)
        _songIdentityKey(dismissed),
    };
    final out = <SmartShuffleCandidate>[];
    final remaining = <SmartShuffleCandidate>[];
    for (final c in _rankedReserve) {
      if (excludedKeys.contains(_songIdentityKey(c))) continue;
      if (c.trackKey.isNotEmpty && prefetcher.isOnFailureCooldown(c.trackKey)) {
        continue;
      }
      if (out.length < limit) {
        out.add(c);
      } else {
        remaining.add(c);
      }
    }
    _rankedReserve
      ..clear()
      ..addAll(remaining);
    return out;
  }

  void _warmReserveInBackground({
    required SmartShuffleCandidate seed,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcoming,
  }) {
    if (_reserveRefreshFuture != null) return;
    final sig = _reserveSignatureFor(seed);
    final lastFetch = _lastBrainFetchAt;
    if (lastFetch != null &&
        _lastBrainFetchSignature == sig &&
        DateTime.now().difference(lastFetch) < _brainFetchCooldown) {
      return;
    }
    _lastBrainFetchAt = DateTime.now();
    _lastBrainFetchSignature = sig;
    final resetGen = _queueResetGeneration;
    late final Future<void> refreshFuture;
    refreshFuture = () async {
      try {
        final picked = await brain.pickNextTracks(
          currentTrack: seed,
          recentHistory: recentHistory,
          upcomingQueue: upcoming,
          config: config,
          count: 18,
          vibeSteering: vibeSteeringNotifier.value,
          sessionSuppressedArtists: _sessionSuppressedArtists,
          recentSkipped: _sessionDismissedBySongKey.values.toList(
            growable: false,
          ),
        );
        if (_queueResetGeneration != resetGen ||
            picked.isEmpty ||
            (_reserveSignature.isNotEmpty && _reserveSignature != sig)) {
          return;
        }
        final existing = <String>{
          for (final item in _rankedReserve) _songIdentityKey(item),
        };
        for (final c in picked) {
          if (existing.add(_songIdentityKey(c))) {
            _rankedReserve.add(c);
          }
        }
        _reserveSignature = sig;
      } catch (error) {
        _log.d('Background reserve warm skipped: $error');
      } finally {
        if (identical(_reserveRefreshFuture, refreshFuture)) {
          _reserveRefreshFuture = null;
        }
      }
    }();
    _reserveRefreshFuture = refreshFuture;
  }

  @override
  Future<List<PlayableMedia>> fillNextTracks({
    required PlayableMedia current,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
  }) {
    final activeFill = _fillFuture;
    if (activeFill != null && _fillFutureResetGen == _queueResetGeneration) {
      return activeFill;
    }
    final resetGen = _queueResetGeneration;
    final future = _fillNextTracks(
      resetGen: resetGen,
      current: current,
      recent: recent,
      upcoming: upcoming,
    );
    _fillFuture = future;
    _fillFutureResetGen = resetGen;
    return future.whenComplete(() {
      if (identical(_fillFuture, future)) {
        _fillFuture = null;
        _fillFutureResetGen = -1;
      }
    });
  }

  Future<List<PlayableMedia>> _fillNextTracks({
    required int resetGen,
    required PlayableMedia current,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
    int maxCount = 1,
  }) async {
    await initialize();
    if (_queueResetGeneration != resetGen ||
        !isSmartShuffleActive ||
        !current.kind.isSong) {
      return const <PlayableMedia>[];
    }
    final currentCandidate = _candidateFromMedia(current);
    _recordSessionPlayed(currentCandidate);
    final seedCandidate = _anchoredSeedCandidate ?? currentCandidate;
    final mergedRecent = _mergeSessionRecentHistory(recent, currentCandidate);
    var picked = await _obtainReserveBatch(
      seed: seedCandidate,
      recentHistory: mergedRecent,
      upcoming: [for (final item in upcoming) _candidateFromMedia(item)],
      batchSize: maxCount > 1 ? maxCount + 4 : 8,
    );
    if (_queueResetGeneration != resetGen || !isSmartShuffleActive) {
      return const <PlayableMedia>[];
    }
    if (picked.isEmpty) {
      _invalidateReserve();
      picked = await _obtainReserveBatch(
        seed: seedCandidate,
        recentHistory: mergedRecent,
        upcoming: [for (final item in upcoming) _candidateFromMedia(item)],
        batchSize: maxCount > 1 ? maxCount + 4 : 8,
      );
    }
    if (_queueResetGeneration != resetGen ||
        !isSmartShuffleActive ||
        picked.isEmpty) {
      return const <PlayableMedia>[];
    }

    var verified = await prefetcher.verifyBeforeQueue(
      candidates: picked,
      config: config,
      maxCount: maxCount,
      raceFastest: maxCount == 1,
      isCancelled: () => _queueResetGeneration != resetGen || !isSmartShuffleActive,
    );
    if (_queueResetGeneration != resetGen || !isSmartShuffleActive) {
      return const <PlayableMedia>[];
    }
    if (verified.isEmpty) {
      for (final c in picked) {
        prefetcher.clearFailureCooldown(c.trackKey);
      }
      verified = await prefetcher.verifyBeforeQueue(
        candidates: picked,
        config: config,
        maxCount: maxCount,
        raceFastest: maxCount == 1,
        isCancelled: () =>
            _queueResetGeneration != resetGen || !isSmartShuffleActive,
      );
    }
    if (_queueResetGeneration != resetGen || !isSmartShuffleActive) {
      return const <PlayableMedia>[];
    }
    _markCandidatesCached(verified);
    if (verified.isNotEmpty) {
      SmartShuffleDebugLog.instance.log(
        'Lookahead',
        'On-demand fill ready (${verified.length} track(s))',
      );
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 250), () {
          if (_queueResetGeneration != resetGen || !isSmartShuffleActive) {
            return;
          }
          _lastTopUpAttemptAt = null;
          _triggerImmediateFillIfNeeded();
        }),
      );
    }
    return [for (final candidate in verified) _playableFromCandidate(candidate)];
  }

  @override
  void onTrackOutcome(
    PlayableMedia media, {
    required bool completed,
    required bool skipped,
    required int listenedMs,
  }) {
    if (!media.kind.isSong) return;
    final outcomeCandidate = _candidateFromMedia(media);
    _recordSessionPlayed(outcomeCandidate);
    if (skipped && listenedMs < 25000) {
      // Never shift the permanent anchor on quick skips; also prevent this
      // skipped song from repeating in the same session.
      _preserveAnchorOnNextTrackChange = true;
      _recordSessionDismissed(outcomeCandidate);
      _consecutiveQuickSkips++;
      for (final artist in splitArtistTagValues(outcomeCandidate.artist)) {
        final key = normalizeLookupText(artist);
        if (key.isNotEmpty) _sessionSuppressedArtists.add(key);
      }
      if (_consecutiveQuickSkips >= 2) {
        SmartShuffleDebugLog.instance.log(
          'Pivot',
          '$_consecutiveQuickSkips quick skips -> pivoting reserve away from "${outcomeCandidate.artist}"',
        );
        _invalidateReserve();
        _noMatchBackoffUntil = null;
        _lastTopUpAttemptAt = null;
        unawaited(Future<void>.microtask(_triggerImmediateFillIfNeeded));
      }
    } else if (completed || listenedMs >= 25000) {
      _consecutiveQuickSkips = 0;
      final songId = _songIdentityKey(outcomeCandidate);
      _sessionEngagedTracks.removeWhere((c) => _songIdentityKey(c) == songId);
      _sessionEngagedTracks.insert(0, outcomeCandidate);
      if (_sessionEngagedTracks.length > 8) {
        _sessionEngagedTracks.removeLast();
      }
    }
    final kind = completed
        ? TrackFeedbackKind.completed
        : skipped
        ? TrackFeedbackKind.skipped
        : TrackFeedbackKind.played;
    if (!completed && !skipped && listenedMs < 3000) return;

    final durationMs = media.duration?.inMilliseconds;
    final ratio = durationMs != null && durationMs > 0
        ? (listenedMs / durationMs).clamp(0.0, 1.0)
        : null;
    final event = TrackFeedbackEvent(
      trackId: media.id,
      source: media.originSource ?? media.source,
      title: media.title,
      artist: media.artist,
      album: media.album,
      genre: media.genre,
      kind: kind,
      listenedMs: listenedMs,
      durationMs: durationMs,
      completionRatio: ratio,
      occurredAt: DateTime.now(),
    );
    unawaited(_recordAndRefreshTaste(event));
  }

  @override
  void onTrackReplayed(PlayableMedia media) {
    if (!media.kind.isSong) return;
    final event = TrackFeedbackEvent(
      trackId: media.id,
      source: media.originSource ?? media.source,
      title: media.title,
      artist: media.artist,
      album: media.album,
      genre: media.genre,
      kind: TrackFeedbackKind.replayed,
      listenedMs: 30000,
      durationMs: media.duration?.inMilliseconds,
      occurredAt: DateTime.now(),
    );
    unawaited(_recordAndRefreshTaste(event));
  }

  Future<void> dismissMediaItem(MediaItem item) async {
    await initialize();
    final source =
        item.extras?['originSource']?.toString() ??
        item.extras?['source']?.toString() ??
        item.id;
    final candidate = SmartShuffleCandidate(
      id: item.id,
      title: item.title,
      artist: item.artist ?? '',
      album: item.album ?? '',
      source: source,
      origin: CandidateOrigin.localLibrary,
    );
    await dismissCandidate(candidate);
  }

  Future<void> dismissCandidate(SmartShuffleCandidate candidate) async {
    await initialize();
    _recordSessionDismissed(candidate);
    await tasteProfiler.blacklistTrack(candidate);
    final event = TrackFeedbackEvent(
      trackId: candidate.id,
      source: candidate.source,
      title: candidate.title,
      artist: candidate.artist,
      album: candidate.album,
      genre: candidate.genre,
      kind: TrackFeedbackKind.dismissed,
      listenedMs: 0,
      durationMs: candidate.durationMs,
      occurredAt: DateTime.now(),
    );
    await _recordAndRefreshTaste(event);
  }

  Future<void> _recordAndRefreshTaste(TrackFeedbackEvent event) async {
    try {
      await brain.recordFeedback(event);
      tasteProfileNotifier.value = await brain.buildTasteProfile();
    } catch (error) {
      _log.w('Failed to record Smart Shuffle feedback: $error');
    }
  }

  @override
  Future<String?> resolvePlayableSourceForMedia(PlayableMedia media) async {
    await initialize();
    final candidate = _candidateFromMedia(media);
    final isPlayNow =
        !media.smartShuffle && media.source.startsWith(_unresolvedSourcePrefix);
    final playToken = _playNowGeneration;
    if (isPlayNow) {
      _setResolvingKeys(<String>[candidate.trackKey], true);
      SmartShuffleDebugLog.instance.log(
        'PlayNow',
        'Buffering "${candidate.title}" - ${candidate.artist}',
      );
    }
    try {
      final resolved = await resolver.resolvePlayableSource(
        candidate: candidate,
        cache: cache,
        config: config,
        raceFastest: isPlayNow,
        isCancelled: isPlayNow
            ? () =>
                  !isLatestPlayNowGeneration(playToken) ||
                  (_activePlayNowTargetKey != null &&
                      _activePlayNowTargetKey != candidate.trackKey)
            : null,
      );
      if (isPlayNow && !isLatestPlayNowGeneration(playToken)) {
        return null;
      }
      if (resolved == null || resolved.trim().isEmpty) {
        if (isPlayNow) {
          _lastPlayNowFailed = true;
        } else {
          prefetcher.markFailed(candidate.trackKey);
        }
        return null;
      }
      if (isPlayNow) {
        _lastPlayNowFailed = false;
        await prefetcher.setActiveTrack(
          candidate.trackKey,
          upcomingPrefetchedKeys: prefetcher.prefetchedTrackKeys,
        );
        if (!isLatestPlayNowGeneration(playToken)) return null;
        SmartShuffleDebugLog.instance.log(
          'PlayNow',
          'Ready "${candidate.title}" -> playing from cache',
        );
        _markKeysCached(<String>[
          candidate.trackKey,
          SmartShuffleCandidate.normalizedSongKey(
            title: candidate.title,
            artist: candidate.artist,
          ),
          resolved,
        ]);
        if (isSmartShuffleActive) {
          _lastPrefetchedTrackKey = null;
          _lastTopUpAttemptAt = null;
          _noMatchBackoffUntil = null;
          if (_prefetchTurnFuture != null) {
            _rescheduleFillAfterTurn = true;
          } else {
            unawaited(Future<void>.microtask(_triggerImmediateFillIfNeeded));
          }
        }
        return resolved;
      }
      _markKeysCached(<String>[
        candidate.trackKey,
        SmartShuffleCandidate.normalizedSongKey(
          title: candidate.title,
          artist: candidate.artist,
        ),
        resolved,
      ]);
      return resolved;
    } finally {
      if (isPlayNow) {
        if (_activePlayNowTargetKey == candidate.trackKey &&
            isLatestPlayNowGeneration(playToken)) {
          _activePlayNowTargetKey = null;
        }
        _setResolvingKeys(<String>[candidate.trackKey], false);
      }
    }
  }

  Future<bool> _isCanonicalTempCachePath(String path) async {
    if (path.isEmpty) return false;
    final rootPath = _cachedRootDirPath;
    if (rootPath != null && rootPath.isNotEmpty) {
      return TempTrackCache.isRegularFileWithin(path, rootPath);
    }
    if (cache is TempTrackCache) {
      try {
        final dir = await (cache as TempTrackCache).cacheDirectory();
        _cachedRootDirPath = await dir.resolveSymbolicLinks();
        return await TempTrackCache.isRegularFileWithin(
          path,
          _cachedRootDirPath!,
        );
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  bool _isWithinCacheRootSync(String path) {
    if (path.isEmpty) return false;
    final rootPath = _cachedRootDirPath;
    if (rootPath != null && rootPath.isNotEmpty) {
      try {
        final canonical = p.normalize(p.absolute(path));
        return p.isWithin(rootPath, canonical);
      } catch (_) {
        return false;
      }
    }
    return p.split(path).contains('smart_shuffle_cache');
  }

  @override
  bool isTempCachedSourcePath(String? path) {
    if (path == null || path.isEmpty) return false;
    return _isWithinCacheRootSync(path) ||
        cachedKeysNotifier.value.contains(path);
  }

  @override
  Future<String?> recoverUnplayableSource(
    PlayableMedia media,
    String failedPath,
  ) async {
    await initialize();
    final playToken = _playNowGeneration;
    final candidate = _candidateFromMedia(media);
    final normalizedKey = SmartShuffleCandidate.normalizedSongKey(
      title: candidate.title,
      artist: candidate.artist,
    );

    final excluded = <String>{};
    final currentResolver = resolver;
    if (currentResolver is MornyeTrackResolver) {
      final failedAttempt = currentResolver.markAttemptUnplayable(failedPath);
      if (failedAttempt != null) {
        excluded.add(failedAttempt);
      }
    }

    await cache.remove(candidate.trackKey);
    if (normalizedKey.isNotEmpty && normalizedKey != candidate.trackKey) {
      await cache.remove(normalizedKey);
    }
    if (await _isCanonicalTempCachePath(failedPath)) {
      try {
        final badFile = File(failedPath);
        if (await badFile.exists()) {
          await badFile.delete();
        }
      } catch (_) {}
    }

    final updated = Set<String>.of(cachedKeysNotifier.value)
      ..remove(candidate.trackKey)
      ..remove(normalizedKey)
      ..remove(failedPath)
      ..remove(media.source);
    cachedKeysNotifier.value = Set<String>.unmodifiable(updated);

    SmartShuffleDebugLog.instance.log(
      'Recovery',
      'Evicted unplayable "${media.title}" -> retrying backup format/provider',
    );

    final isPlayNow = !media.smartShuffle;
    if (isPlayNow) {
      _setResolvingKeys(<String>[candidate.trackKey], true);
    }
    try {
      final recovered = await resolver.resolvePlayableSource(
        candidate: candidate.copyWith(cachedLocalPath: ''),
        cache: cache,
        config: config,
        raceFastest: true,
        preferCompressedFallback: true,
        excludedAttemptKeys: excluded,
        isCancelled: isPlayNow
            ? () =>
                  !isLatestPlayNowGeneration(playToken) ||
                  (_activePlayNowTargetKey != null &&
                      _activePlayNowTargetKey != candidate.trackKey)
            : null,
      );
      if (recovered == null ||
          recovered.trim().isEmpty ||
          (isPlayNow && !isLatestPlayNowGeneration(playToken))) {
        return null;
      }
      await prefetcher.setActiveTrack(
        candidate.trackKey,
        upcomingPrefetchedKeys: prefetcher.prefetchedTrackKeys,
      );
      if (isPlayNow && !isLatestPlayNowGeneration(playToken)) {
        return null;
      }
      _markKeysCached(<String>[
        candidate.trackKey,
        if (normalizedKey.isNotEmpty) normalizedKey,
        recovered,
      ]);
      SmartShuffleDebugLog.instance.log(
        'Recovery',
        'Recovered "${media.title}" -> ${p.basename(recovered)}',
      );
      return recovered;
    } finally {
      if (isPlayNow) {
        _setResolvingKeys(<String>[candidate.trackKey], false);
      }
    }
  }

  @override
  void markMediaFailed(PlayableMedia media) {
    final candidate = _candidateFromMedia(media);
    final normalizedKey = SmartShuffleCandidate.normalizedSongKey(
      title: candidate.title,
      artist: candidate.artist,
    );
    prefetcher.markFailed(candidate.trackKey);
    if (candidate.id.isNotEmpty) {
      prefetcher.markFailed(candidate.id);
    }
    unawaited(cache.remove(candidate.trackKey));
    if (normalizedKey.isNotEmpty && normalizedKey != candidate.trackKey) {
      unawaited(cache.remove(normalizedKey));
    }
    final updated = Set<String>.of(cachedKeysNotifier.value)
      ..remove(candidate.trackKey)
      ..remove(normalizedKey)
      ..remove(media.source);
    cachedKeysNotifier.value = Set<String>.unmodifiable(updated);
    SmartShuffleDebugLog.instance.log(
      'Player',
      'Skipped failed Smart Shuffle track: ${media.title}',
    );
  }

  bool isMediaCached(MediaItem item) {
    final source = item.extras?['source']?.toString() ?? '';
    if (source.isNotEmpty && !source.startsWith(_unresolvedSourcePrefix)) {
      if (source.startsWith('network://')) {
        return cachedKeysNotifier.value.contains(source);
      }
      if (_isWithinCacheRootSync(source)) {
        return File(source).existsSync();
      }
      if (cachedKeysNotifier.value.contains(source)) {
        return File(source).existsSync();
      }
      return File(source).existsSync();
    }
    final normalizedKey = SmartShuffleCandidate.normalizedSongKey(
      title: item.title,
      artist: item.artist ?? '',
    );
    if (normalizedKey.isNotEmpty &&
        cachedKeysNotifier.value.contains(normalizedKey)) {
      return true;
    }
    final media = _mediaFromItem(item);
    if (media == null) return false;
    final key = _trackKeyForMedia(media);
    return cachedKeysNotifier.value.contains(key);
  }

  bool isMediaResolving(MediaItem item) {
    final media = _mediaFromItem(item);
    if (media == null) return false;
    final key = _trackKeyForMedia(media);
    return resolvingKeysNotifier.value.contains(key);
  }

  bool isTempCachedMedia(MediaItem item) {
    final source = item.extras?['source']?.toString() ?? '';
    return item.extras?['smartShuffle'] == true ||
        source.contains('smart_shuffle_cache') ||
        source.startsWith(_unresolvedSourcePrefix);
  }

  Future<String?> tempCachedFilePathForMedia(MediaItem item) async {
    final source = item.extras?['source']?.toString() ?? '';
    if (_isWithinCacheRootSync(source) && await fileExists(source)) {
      return source;
    }
    final media = _mediaFromItem(item);
    if (media != null) {
      final candidate = _candidateFromMedia(media);
      final cached = await cache.getCachedPath(candidate.trackKey);
      if (cached != null && await fileExists(cached)) {
        return cached;
      }
    }
    if (source.isNotEmpty &&
        !source.startsWith(_unresolvedSourcePrefix) &&
        !source.startsWith('network://') &&
        await fileExists(source)) {
      return source;
    }
    return null;
  }

  /// Immediately prepares a pending PlayNow [PlayableMedia] entry so the player
  /// can stop the previous song, publish the tapped track + live Downloading
  /// card instantaneously, abort stale lookahead downloads, and resolve the
  /// audio file while the loading UI is shown.
  PlayableMedia beginPlayNowLoadingMedia(
    SmartShuffleCandidate candidate, {
    required int playToken,
  }) {
    onManualQueueReset();
    resolver.cancelBackgroundDownloads();
    _activePlayNowTargetKey = candidate.trackKey;
    _lastPlayNowFailed = false;
    _rememberCandidate(candidate);
    _knownCandidates['$_unresolvedSourcePrefix${candidate.trackKey}'] =
        candidate;
    _recordSessionPlayed(candidate);
    _anchoredSeedCandidate = candidate;
    return _playableFromCandidate(candidate, smartShuffle: false);
  }

  /// Resolves a candidate via the rolling temp cache (respecting preferred
  /// provider & Wi-Fi/Mobile quality fallback) for instant "Play Now".
  Future<PlayableMedia?> prepareTrackForPlayNow(
    SmartShuffleCandidate candidate, {
    int? playToken,
  }) async {
    final effectiveToken = playToken ?? _playNowGeneration;
    _activePlayNowTargetKey = candidate.trackKey;
    await initialize();
    if (!isLatestPlayNowGeneration(effectiveToken)) return null;
    onManualQueueReset();
    _rememberCandidate(candidate);
    _recordSessionPlayed(candidate);
    _anchoredSeedCandidate = candidate;
    _setResolvingKeys(<String>[candidate.trackKey], true);
    SmartShuffleDebugLog.instance.log(
      'PlayNow',
      'Buffering "${candidate.title}" - ${candidate.artist}',
    );
    try {
      final path = await resolver.resolvePlayableSource(
        candidate: candidate,
        cache: cache,
        config: config,
        raceFastest: true,
        isCancelled: () =>
            !isLatestPlayNowGeneration(effectiveToken) ||
            (_activePlayNowTargetKey != null &&
                _activePlayNowTargetKey != candidate.trackKey),
      );
      if (path == null ||
          path.trim().isEmpty ||
          !isLatestPlayNowGeneration(effectiveToken)) {
        return null;
      }
      await prefetcher.setActiveTrack(
        candidate.trackKey,
        upcomingPrefetchedKeys: prefetcher.prefetchedTrackKeys,
      );
      if (!isLatestPlayNowGeneration(effectiveToken)) return null;
      _markKeysCached(<String>[candidate.trackKey, path]);
      SmartShuffleDebugLog.instance.log(
        'PlayNow',
        'Ready "${candidate.title}" -> playing from cache',
      );
      return _playableFromCandidate(
        candidate.copyWith(cachedLocalPath: path),
        smartShuffle: false,
      );
    } finally {
      if (_activePlayNowTargetKey == candidate.trackKey &&
          isLatestPlayNowGeneration(effectiveToken)) {
        _activePlayNowTargetKey = null;
      }
      _setResolvingKeys(<String>[candidate.trackKey], false);
    }
  }

  /// Applies a live session vibe steering nudge (e.g. `moreChill`,
  /// `higherEnergy`, `newArtists`, `moreLikeThis`) and refreshes upcoming
  /// Smart Shuffle items cleanly.
  Future<void> setVibeSteering(String vibe) async {
    await initialize();
    _noMatchBackoffUntil = null;
    _invalidateReserve();
    final next = vibeSteeringNotifier.value == vibe ? '' : vibe;
    vibeSteeringNotifier.value = next;
    SmartShuffleDebugLog.instance.log(
      'Vibe',
      next.isEmpty ? 'Cleared vibe steering' : 'Steered session -> $next',
    );
    final handler = _runtime.handler;
    if (handler == null || handler.isDisposed || !isSmartShuffleActive) return;
    final currentItem = handler.mediaItem.value;
    if (currentItem == null) return;
    final current = _mediaFromItem(currentItem);
    if (current == null || !current.kind.isSong) return;
    if (next.isNotEmpty) {
      _anchoredSeedCandidate = _candidateFromMedia(current);
    }
    final ctx = handler.smartShuffleContextMedia();
    final pinnedUpcoming = [
      for (final m in ctx.upcoming)
        if (!m.smartShuffle) m,
    ];
    final resetGen = _queueResetGeneration;
    final additions = await _fillNextTracks(
      resetGen: resetGen,
      current: current,
      recent: ctx.recent,
      upcoming: pinnedUpcoming,
      maxCount: _aheadTargetFor(config),
    );
    if (handler.isDisposed ||
        handler.mediaItem.value?.id != currentItem.id ||
        _queueResetGeneration != resetGen ||
        !isSmartShuffleActive) {
      return;
    }
    if (additions.isNotEmpty) {
      await handler.replaceUpcomingSmartShuffle(additions);
    }
  }

  void _markCandidatesCached(Iterable<SmartShuffleCandidate> candidates) {
    _markKeysCached([
      for (final c in candidates) ...[
        c.trackKey,
        SmartShuffleCandidate.normalizedSongKey(
          title: c.title,
          artist: c.artist,
        ),
        if (c.cachedLocalPath != null) c.cachedLocalPath!,
      ],
    ]);
  }

  void _markKeysCached(Iterable<String> keys) {
    final next = Set<String>.of(cachedKeysNotifier.value);
    var changed = false;
    for (final key in keys) {
      if (key.isNotEmpty && next.add(key)) changed = true;
    }
    if (changed) {
      cachedKeysNotifier.value = Set<String>.unmodifiable(next);
    }
  }

  void _setResolvingKeys(Iterable<String> keys, bool resolving) {
    final next = Set<String>.of(resolvingKeysNotifier.value);
    var changed = false;
    for (final key in keys) {
      if (key.isEmpty) continue;
      if (resolving ? next.add(key) : next.remove(key)) changed = true;
    }
    if (changed) {
      resolvingKeysNotifier.value = Set<String>.unmodifiable(next);
    }
  }

  Future<void> clearTempCache() async {
    await initialize();
    _lastPrefetchedTrackKey = null;
    _lastTopUpAttemptAt = null;
    cachedKeysNotifier.value = const <String>{};
    await prefetcher.reset();
    await cache.clearAll();
  }

  Future<AiConnectionResult> testAiConnection(
    SmartShuffleConfig testConfig,
  ) async {
    await initialize();
    return aiCurator.testConnection(testConfig);
  }

  Future<List<SmartPlaylist>> generatePlaylists({String prompt = ''}) async {
    await initialize();
    generatingPlaylistsNotifier.value = true;
    playlistErrorNotifier.value = null;
    try {
      final cleanPrompt = prompt.trim();
      final generated = await brain.generatePlaylists(
        prompt: cleanPrompt,
        config: config,
      );
      final List<SmartPlaylist> nextPlaylists;
      if (cleanPrompt.isNotEmpty && generated.isNotEmpty) {
        final seenIds = <String>{for (final item in generated) item.id};
        nextPlaylists = <SmartPlaylist>[
          ...generated,
          for (final existing in playlistsNotifier.value)
            if (seenIds.add(existing.id)) existing,
        ].take(6).toList(growable: false);
      } else {
        nextPlaylists = generated;
      }
      playlistsNotifier.value = List<SmartPlaylist>.unmodifiable(nextPlaylists);
      for (final playlist in nextPlaylists) {
        for (final candidate in playlist.tracks) {
          _rememberCandidate(candidate);
        }
      }
      tasteProfileNotifier.value = await brain.buildTasteProfile();
      await persistPlaylists(nextPlaylists);
      SmartShuffleDebugLog.instance.log(
        'Playlists',
        'Generated ${generated.length} playlist(s)'
            '${cleanPrompt.isNotEmpty ? ' for "$cleanPrompt" (pinned #1)' : ''}',
      );
      return nextPlaylists;
    } catch (error) {
      playlistErrorNotifier.value = error.toString();
      rethrow;
    } finally {
      generatingPlaylistsNotifier.value = false;
    }
  }

  /// Updates [playlistsNotifier] and persists [playlists] to SharedPreferences.
  Future<void> persistPlaylists(List<SmartPlaylist> playlists) async {
    playlistsNotifier.value = List<SmartPlaylist>.unmodifiable(playlists);
    try {
      final prefs = await _preferences();
      await prefs.setString(
        _playlistsPrefsKey,
        jsonEncode([for (final item in playlists) item.toJson()]),
      );
    } catch (error) {
      _log.w('Could not persist AI playlists: $error');
    }
  }

  /// Removes a single [playlistId] from saved AI playlists and persists.
  Future<void> deletePlaylist(String playlistId) async {
    await initialize();
    final next = [
      for (final p in playlistsNotifier.value)
        if (p.id != playlistId) p,
    ];
    await persistPlaylists(next);
  }

  /// Clears all generated/saved AI playlists and persists.
  Future<void> clearPlaylists() async {
    await initialize();
    await persistPlaylists(const <SmartPlaylist>[]);
  }

  /// Removes [track] from all displayed AI playlists and persists, then
  /// blacklists it from Smart Shuffle recommendations.
  Future<void> dismissTrackFromPlaylists(SmartShuffleCandidate track) async {
    await initialize();
    final key = track.trackKey;
    final nextPlaylists = <SmartPlaylist>[];
    var changed = false;
    for (final playlist in playlistsNotifier.value) {
      final filtered = playlist.tracks
          .where((item) => item.trackKey != key)
          .toList(growable: false);
      if (filtered.length != playlist.tracks.length) {
        changed = true;
        nextPlaylists.add(playlist.copyWith(tracks: filtered));
      } else {
        nextPlaylists.add(playlist);
      }
    }
    if (changed) {
      await persistPlaylists(nextPlaylists);
    }
    await dismissCandidate(track);
  }

  /// Prepares [playlist] tracks as [PlayableMedia], returning the prepared list
  /// along with the actual index of the first verified track (in case
  /// [startIndex] failed to resolve).
  Future<({List<PlayableMedia> media, int initialIndex})>
  preparePlaylistMediaWithIndex(
    SmartPlaylist playlist, {
    int startIndex = 0,
  }) async {
    await initialize();
    final tracks = playlist.tracks;
    if (tracks.isEmpty) {
      return (media: const <PlayableMedia>[], initialIndex: 0);
    }
    final clampedStart = startIndex.clamp(0, tracks.length - 1);

    // Ensure the starting track (and fallback if dead) is verified immediately.
    final ordered = <SmartShuffleCandidate>[
      ...tracks.skip(clampedStart),
      ...tracks.take(clampedStart),
    ];
    final firstVerified = await prefetcher.pickNextVerified(
      candidates: ordered,
      config: config,
    );
    if (firstVerified == null) {
      return (media: const <PlayableMedia>[], initialIndex: 0);
    }

    final result = <PlayableMedia>[];
    var resolvedIndex = clampedStart;
    for (var i = 0; i < tracks.length; i++) {
      final candidate = tracks[i];
      _rememberCandidate(candidate);
      if (candidate.trackKey == firstVerified.trackKey) {
        resolvedIndex = i;
        result.add(_playableFromCandidate(firstVerified));
      } else {
        result.add(await _playableOrDeferredFromCandidate(candidate));
      }
    }
    return (media: result, initialIndex: resolvedIndex);
  }

  /// Prepares [playlist] tracks as [PlayableMedia], resolving the first playable
  /// track immediately so playback begins without stalling while remaining
  /// tracks resolve lazily or at the 75% prefetch threshold.
  Future<List<PlayableMedia>> preparePlaylistMedia(
    SmartPlaylist playlist, {
    int startIndex = 0,
  }) async {
    final prepared = await preparePlaylistMediaWithIndex(
      playlist,
      startIndex: startIndex,
    );
    return prepared.media;
  }

  /// Resolves a single [candidate] into a playable [PlayableMedia] item or
  /// returns null if unresolvable.
  Future<PlayableMedia?> prepareSingleCandidate(
    SmartShuffleCandidate candidate,
  ) async {
    await initialize();
    _rememberCandidate(candidate);
    final verified = await prefetcher.pickNextVerified(
      candidates: <SmartShuffleCandidate>[candidate],
      config: config,
    );
    if (verified == null) return null;
    return _playableFromCandidate(verified);
  }

  Future<PlayableMedia> _playableOrDeferredFromCandidate(
    SmartShuffleCandidate candidate,
  ) async {
    final existingPath = candidate.cachedLocalPath;
    if (existingPath != null &&
        existingPath.isNotEmpty &&
        (existingPath.startsWith('content://') ||
            existingPath.startsWith('network://') ||
            await fileExists(existingPath))) {
      return _playableFromCandidate(candidate);
    }
    final cached = await cache.getCachedPath(candidate.trackKey);
    if (cached != null && cached.isNotEmpty) {
      return _playableFromCandidate(
        candidate.copyWith(cachedLocalPath: cached),
      );
    }
    if (candidate.source.isNotEmpty &&
        (candidate.source.startsWith('content://') ||
            candidate.source.startsWith('network://') ||
            await fileExists(candidate.source))) {
      return _playableFromCandidate(candidate);
    }
    final placeholderSource = '$_unresolvedSourcePrefix${candidate.trackKey}';
    _knownCandidates[placeholderSource] = candidate;
    return _playableFromCandidate(
      candidate.copyWith(cachedLocalPath: placeholderSource),
    );
  }

  void _rememberCandidate(SmartShuffleCandidate candidate) {
    while (_knownCandidates.length >= _maxKnownCandidates) {
      _knownCandidates.remove(_knownCandidates.keys.first);
    }
    if (candidate.trackKey.isNotEmpty) {
      _knownCandidates[candidate.trackKey] = candidate;
    }
    if (candidate.cachedLocalPath != null &&
        candidate.cachedLocalPath!.isNotEmpty) {
      _knownCandidates[candidate.cachedLocalPath!] = candidate;
    }
  }

  String _songIdentityKey(SmartShuffleCandidate candidate) =>
      '${candidate.artist.trim().toLowerCase()}|${candidate.title.trim().toLowerCase()}';

  void _recordSessionPlayed(SmartShuffleCandidate candidate) {
    final key = _songIdentityKey(candidate);
    if (key == '|') return;
    while (_sessionPlayedBySongKey.length >= _maxSessionMapEntries) {
      _sessionPlayedBySongKey.remove(_sessionPlayedBySongKey.keys.first);
    }
    _sessionPlayedBySongKey[key] = candidate;
  }

  void _recordSessionDismissed(SmartShuffleCandidate candidate) {
    final key = _songIdentityKey(candidate);
    if (key == '|') return;
    while (_sessionDismissedBySongKey.length >= _maxSessionMapEntries) {
      _sessionDismissedBySongKey.remove(_sessionDismissedBySongKey.keys.first);
    }
    _sessionDismissedBySongKey[key] = candidate;
  }

  List<SmartShuffleCandidate> _mergeSessionRecentHistory(
    List<PlayableMedia> recent,
    SmartShuffleCandidate currentCandidate,
  ) {
    final merged = <String, SmartShuffleCandidate>{
      for (final engaged in _sessionEngagedTracks)
        _songIdentityKey(engaged): engaged,
      for (final entry in _sessionPlayedBySongKey.entries)
        entry.key: entry.value,
      for (final entry in _sessionDismissedBySongKey.entries)
        entry.key: entry.value,
    };
    for (final item in recent) {
      final cand = _candidateFromMedia(item);
      merged[_songIdentityKey(cand)] = cand;
    }
    merged.remove(_songIdentityKey(currentCandidate));
    return merged.values.toList(growable: false);
  }

  PlayableMedia _playableFromCandidate(
    SmartShuffleCandidate candidate, {
    bool smartShuffle = true,
  }) {
    _rememberCandidate(candidate);
    final resolvedSource =
        (candidate.cachedLocalPath != null &&
            candidate.cachedLocalPath!.trim().isNotEmpty)
        ? candidate.cachedLocalPath!
        : (candidate.source.trim().isNotEmpty
              ? candidate.source
              : '$_unresolvedSourcePrefix${candidate.trackKey}');
    final origin =
        candidate.source.trim().isNotEmpty && candidate.source != resolvedSource
        ? candidate.source
        : null;
    final cover = candidate.coverUrl?.trim() ?? '';
    final fetchesCover = CoverStore.fetches(cover);
    return PlayableMedia(
      id: candidate.id.isNotEmpty ? candidate.id : candidate.trackKey,
      source: resolvedSource,
      originSource: origin,
      title: candidate.title,
      artist: candidate.artist,
      album: candidate.album,
      artUri: cover.isEmpty
          ? null
          : !fetchesCover
          ? normalizeArtUri(cover)
          : resolvedSource.startsWith('network://')
          ? cover
          : null,
      networkArtworkSource: fetchesCover ? cover : null,
      duration: candidate.durationMs != null && candidate.durationMs! > 0
          ? Duration(milliseconds: candidate.durationMs!)
          : null,
      genre: candidate.genre,
      smartShuffle: smartShuffle,
      smartShuffleReason: smartShuffle ? candidate.reason : null,
    );
  }

  SmartShuffleCandidate _candidateFromMedia(PlayableMedia media) {
    final known =
        _knownCandidates[media.source] ??
        (media.originSource != null
            ? _knownCandidates[media.originSource!]
            : null) ??
        _knownCandidates[media.id];
    if (known != null) {
      return known.copyWith(
        cachedLocalPath:
            media.source.startsWith(_unresolvedSourcePrefix)
                ? null
                : media.source,
      );
    }
    final canonicalSource = media.source.startsWith(_unresolvedSourcePrefix)
        ? (media.originSource ?? '')
        : (media.originSource ?? media.source);
    final origin = canonicalSource.startsWith('network://')
        ? CandidateOrigin.networkServer
        : CandidateOrigin.localLibrary;
    return SmartShuffleCandidate(
      id: media.id,
      title: media.title,
      artist: media.artist,
      album: media.album,
      genre: media.genre,
      durationMs: media.duration?.inMilliseconds,
      coverUrl: media.networkArtworkSource ?? media.artUri,
      source: canonicalSource,
      origin: origin,
      cachedLocalPath: media.source.startsWith(_unresolvedSourcePrefix)
          ? null
          : media.source,
      reason: media.smartShuffleReason,
    );
  }

  String _trackKeyForMedia(PlayableMedia media) {
    final candidate = _candidateFromMedia(media);
    return candidate.trackKey.isNotEmpty ? candidate.trackKey : media.source;
  }

  PlayableMedia? _mediaFromItem(MediaItem item) {
    final source = item.extras?['source']?.toString() ?? '';
    if (source.isEmpty) return null;
    return PlayableMedia(
      id: item.id,
      source: source,
      originSource: item.extras?['originSource']?.toString(),
      title: item.title,
      artist: item.artist ?? '',
      album: item.album ?? '',
      duration: item.duration,
      smartShuffle: item.extras?['smartShuffle'] == true,
      smartShuffleReason: item.extras?['smartShuffleReason']?.toString(),
    );
  }
}
