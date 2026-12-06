import 'dart:async';
import 'dart:convert';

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
import 'package:mornye/utils/file_access.dart';
import 'package:mornye/utils/logger.dart';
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
  bool _syncingPlayerShuffle = false;
  String? _lastPrefetchedTrackKey;
  DateTime? _lastTopUpAttemptAt;
  DateTime? _noMatchBackoffUntil;
  SmartShuffleCandidate? _anchoredSeedCandidate;
  bool _preserveAnchorOnNextTrackChange = false;
  int _activeTrackGeneration = 0;
  int _playNowGeneration = 0;
  String? _activePlayNowTargetKey;
  Future<void>? _prefetchTurnFuture;
  Future<List<PlayableMedia>>? _fillFuture;

  int nextPlayNowGeneration() => ++_playNowGeneration;

  bool isLatestPlayNowGeneration(int token) => token == _playNowGeneration;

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
    return _initFuture ??= _initialize();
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
          final loadedPlaylists = <SmartPlaylist>[
            for (final item in decodedPlaylists)
              if (item is Map)
                SmartPlaylist.fromJson(item.cast<String, dynamic>()),
          ];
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

  Future<void> updateConfig(SmartShuffleConfig next) async {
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
        await cache.initialize(next);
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
    _activeTrackGeneration++;
    _prefetchTurnFuture = null;
    _anchoredSeedCandidate = null;
    _preserveAnchorOnNextTrackChange = false;
    _lastPrefetchedTrackKey = null;
    _lastTopUpAttemptAt = null;
    _noMatchBackoffUntil = null;
    _sessionPlayedBySongKey.clear();
  }

  void _syncHandlerMode(SmartShuffleMode mode) {
    final handler = _runtime.handler;
    if (handler == null || handler.isDisposed) return;
    _syncingPlayerShuffle = true;
    try {
      final targetShuffle = mode == SmartShuffleMode.off
          ? AudioServiceShuffleMode.none
          : AudioServiceShuffleMode.all;
      unawaited(handler.setShuffleMode(targetShuffle));
      handler.refreshAutoplayMode();
    } finally {
      _syncingPlayerShuffle = false;
    }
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
    _activeTrackGeneration++;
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
    final upcomingKeys = [
      for (final item in upcoming.take(config.prefetchAheadCount))
        _trackKeyForMedia(item),
    ];
    unawaited(
      prefetcher
          .setActiveTrack(activeKey, upcomingPrefetchedKeys: upcomingKeys)
          .catchError((Object error) {
            _log.d('Cache pin update skipped: $error');
          }),
    );
    final aheadTarget = config.prefetchAheadCount > 0
        ? config.prefetchAheadCount.clamp(3, 4)
        : 4;
    if (isSmartShuffleActive &&
        upcoming.where((item) => item.smartShuffle).length < aheadTarget) {
      unawaited(Future<void>.microtask(_triggerImmediateFillIfNeeded));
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

    if (_prefetchTurnFuture != null) return;
    final noMatchBackoff = _noMatchBackoffUntil;
    if (noMatchBackoff != null && DateTime.now().isBefore(noMatchBackoff)) {
      return;
    }
    final activeKey = _trackKeyForMedia(current);
    final aheadTarget = config.prefetchAheadCount > 0
        ? config.prefetchAheadCount.clamp(3, 4)
        : 4;
    final upcomingSmartCount = upcoming.where((item) => item.smartShuffle).length;
    final needsTopUp = isSmartShuffleActive && upcomingSmartCount < aheadTarget;
    if (_lastPrefetchedTrackKey == activeKey && !needsTopUp) {
      return;
    }
    if (needsTopUp &&
        _lastPrefetchedTrackKey == activeKey &&
        _lastTopUpAttemptAt != null &&
        DateTime.now().difference(_lastTopUpAttemptAt!) <
            const Duration(seconds: 6)) {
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
    final trackGen = _activeTrackGeneration;
    _prefetchTurnFuture =
        _runPrefetchTurn(
          trackGen: trackGen,
          current: current,
          position: position,
          duration: duration,
          recent: recent,
          upcoming: upcoming,
          onEnqueue: onEnqueue,
        ).whenComplete(() {
          if (_activeTrackGeneration == trackGen) {
            _prefetchTurnFuture = null;
          }
        });
  }

  Future<void> _runPrefetchTurn({
    required int trackGen,
    required PlayableMedia current,
    required Duration position,
    required Duration? duration,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
    required Future<void> Function(List<PlayableMedia> items) onEnqueue,
  }) async {
    await initialize();
    if (_activeTrackGeneration != trackGen) return;
    final activeKey = _trackKeyForMedia(current);
    final aheadTarget = config.prefetchAheadCount > 0
        ? config.prefetchAheadCount.clamp(3, 4)
        : 4;

    final upcomingCandidates = [
      for (final item in upcoming) _candidateFromMedia(item),
    ];

    if (!isSmartShuffleActive) {
      if (upcomingCandidates.isEmpty) return;
      await prefetcher.onPlaybackProgress(
        activeTrackKey: activeKey,
        position: position,
        duration: duration,
        upcomingCandidates: upcomingCandidates,
        config: config,
      );
      return;
    }

    final upcomingSmartAtStart = upcoming
        .where((item) => item.smartShuffle)
        .length;
    if (upcomingSmartAtStart >= aheadTarget &&
        !prefetcher.shouldPrefetch(
          position: position,
          duration: duration,
          threshold: config.prefetchThreshold,
        )) {
      return;
    }

    // Top up upcoming unverified items first so rolling 3-4 buffer stays full.
    final unverifiedUpcoming = <SmartShuffleCandidate>[
      for (final item in upcoming)
        if (item.source.startsWith(_unresolvedSourcePrefix) ||
            (!item.source.startsWith('network://') &&
                !(await fileExists(item.source))))
          _candidateFromMedia(item),
    ];
    if (_activeTrackGeneration != trackGen) return;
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
      if (_activeTrackGeneration != trackGen) return;
    }

    final upcomingSmartCount = upcoming.where((item) => item.smartShuffle).length;
    final missing = aheadTarget - upcomingSmartCount;
    if (missing <= 0) {
      await prefetcher.updatePins(
        activeTrackKey: activeKey,
        prefetchedTrackKeys: upcomingCandidates.map((c) => c.trackKey),
      );
      _markCandidatesCached(upcomingCandidates);
      return;
    }

    final currentCandidate = _candidateFromMedia(current);
    _recordSessionPlayed(currentCandidate);
    final seedCandidate = _anchoredSeedCandidate ?? currentCandidate;
    final recentCandidates = _mergeSessionRecentHistory(
      recent,
      currentCandidate,
    );
    final picked = await brain.pickNextTracks(
      currentTrack: seedCandidate,
      recentHistory: recentCandidates,
      upcomingQueue: upcomingCandidates,
      config: config,
      count: 14,
      vibeSteering: vibeSteeringNotifier.value,
    );
    if (picked.isEmpty || _activeTrackGeneration != trackGen) return;

    final existingSources = <String>{
      current.source,
      for (final item in upcoming) item.source,
    };
    final addedTrackKeys = <String>[];
    var enqueuedCount = 0;

    _setResolvingKeys(picked.take(missing + 1).map((c) => c.trackKey), true);
    try {
      await prefetcher.verifyBeforeQueue(
        candidates: picked,
        config: config,
        maxCount: missing.clamp(1, aheadTarget),
        onVerified: (candidate) async {
          if (_activeTrackGeneration != trackGen || !isSmartShuffleActive) {
            return;
          }
          _markCandidatesCached(<SmartShuffleCandidate>[candidate]);
          final media = _playableFromCandidate(candidate);
          if (existingSources.add(media.source)) {
            enqueuedCount++;
            addedTrackKeys.add(candidate.trackKey);
            SmartShuffleDebugLog.instance.log(
              'Lookahead',
              'Queued $enqueuedCount/$missing: "${candidate.title}" (${upcoming.length + enqueuedCount}/$aheadTarget)',
            );
            await onEnqueue(<PlayableMedia>[media]);
          }
        },
      );
    } finally {
      _setResolvingKeys(picked.take(missing + 1).map((c) => c.trackKey), false);
    }

    if (_activeTrackGeneration != trackGen || !isSmartShuffleActive) return;
    if (enqueuedCount == 0) {
      _noMatchBackoffUntil = DateTime.now().add(const Duration(seconds: 45));
      return;
    }
    _noMatchBackoffUntil = null;
    await prefetcher.updatePins(
      activeTrackKey: activeKey,
      prefetchedTrackKeys: [
        for (final c in upcomingCandidates) c.trackKey,
        ...addedTrackKeys,
      ],
    );
  }

  @override
  Future<List<PlayableMedia>> fillNextTracks({
    required PlayableMedia current,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
  }) {
    final activeFill = _fillFuture;
    if (activeFill != null) return activeFill;
    final future = _fillNextTracks(
      current: current,
      recent: recent,
      upcoming: upcoming,
    );
    _fillFuture = future;
    return future.whenComplete(() {
      if (identical(_fillFuture, future)) _fillFuture = null;
    });
  }

  Future<List<PlayableMedia>> _fillNextTracks({
    required PlayableMedia current,
    required List<PlayableMedia> recent,
    required List<PlayableMedia> upcoming,
  }) async {
    await initialize();
    if (!isSmartShuffleActive || !current.kind.isSong) {
      return const <PlayableMedia>[];
    }
    final currentCandidate = _candidateFromMedia(current);
    _recordSessionPlayed(currentCandidate);
    final seedCandidate = _anchoredSeedCandidate ?? currentCandidate;
    final mergedRecent = _mergeSessionRecentHistory(recent, currentCandidate);
    var picked = await brain.pickNextTracks(
      currentTrack: seedCandidate,
      recentHistory: mergedRecent,
      upcomingQueue: [for (final item in upcoming) _candidateFromMedia(item)],
      config: config,
      count: 14,
      vibeSteering: vibeSteeringNotifier.value,
    );
    if (picked.isEmpty) {
      prefetcher.clearFailureCooldown();
      picked = await brain.pickNextTracks(
        currentTrack: seedCandidate,
        recentHistory: mergedRecent,
        upcomingQueue: [for (final item in upcoming) _candidateFromMedia(item)],
        config: config,
        count: 14,
        vibeSteering: vibeSteeringNotifier.value,
      );
    }
    if (picked.isEmpty) return const <PlayableMedia>[];

    var verified = await prefetcher.verifyBeforeQueue(
      candidates: picked,
      config: config,
      maxCount: 1,
    );
    if (verified.isEmpty) {
      prefetcher.clearFailureCooldown();
      verified = await prefetcher.verifyBeforeQueue(
        candidates: picked,
        config: config,
        maxCount: 1,
      );
    }
    _markCandidatesCached(verified);
    if (verified.isNotEmpty) {
      SmartShuffleDebugLog.instance.log(
        'Lookahead',
        'On-demand fill ready (${verified.length} track(s))',
      );
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 250), () {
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
    final resolved = await resolver.resolvePlayableSource(
      candidate: candidate,
      cache: cache,
      config: config,
    );
    if (resolved == null || resolved.trim().isEmpty) {
      prefetcher.markFailed(candidate.trackKey);
      return null;
    }
    _markKeysCached(<String>[candidate.trackKey, resolved]);
    return resolved;
  }

  @override
  void markMediaFailed(PlayableMedia media) {
    final candidate = _candidateFromMedia(media);
    prefetcher.markFailed(candidate.trackKey);
    if (candidate.id.isNotEmpty) {
      prefetcher.markFailed(candidate.id);
    }
    unawaited(cache.remove(candidate.trackKey));
    final updated = Set<String>.of(cachedKeysNotifier.value)
      ..remove(candidate.trackKey)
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
      if (cachedKeysNotifier.value.contains(source)) return true;
      if (source.contains('smart_shuffle_cache') ||
          !source.startsWith('network://')) {
        return true;
      }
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
        source.contains('smart_shuffle_cache');
  }

  Future<String?> tempCachedFilePathForMedia(MediaItem item) async {
    final source = item.extras?['source']?.toString() ?? '';
    if (source.contains('smart_shuffle_cache') && await fileExists(source)) {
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
            _activePlayNowTargetKey != null &&
            _activePlayNowTargetKey != candidate.trackKey,
      );
      if (path == null ||
          path.trim().isEmpty ||
          !isLatestPlayNowGeneration(effectiveToken)) {
        return null;
      }
      await prefetcher.setActiveTrack(candidate.trackKey);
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
    final additions = await fillNextTracks(
      current: current,
      recent: ctx.recent,
      upcoming: pinnedUpcoming,
    );
    if (handler.isDisposed ||
        handler.mediaItem.value?.id != currentItem.id ||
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
      try {
        final prefs = await _preferences();
        await prefs.setString(
          _playlistsPrefsKey,
          jsonEncode([for (final item in nextPlaylists) item.toJson()]),
        );
      } catch (error) {
        _log.w('Could not cache generated AI playlists: $error');
      }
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

  /// Prepares [playlist] tracks as [PlayableMedia], resolving the first playable
  /// track immediately so playback begins without stalling while remaining
  /// tracks resolve lazily or at the 75% prefetch threshold.
  Future<List<PlayableMedia>> preparePlaylistMedia(
    SmartPlaylist playlist, {
    int startIndex = 0,
  }) async {
    await initialize();
    final tracks = playlist.tracks;
    if (tracks.isEmpty) return const <PlayableMedia>[];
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
      return const <PlayableMedia>[];
    }

    final result = <PlayableMedia>[];
    for (final candidate in tracks) {
      _rememberCandidate(candidate);
      if (candidate.trackKey == firstVerified.trackKey) {
        result.add(_playableFromCandidate(firstVerified));
      } else {
        result.add(await _playableOrDeferredFromCandidate(candidate));
      }
    }
    return result;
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
    if (_knownCandidates.length >= 512) {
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
    _sessionPlayedBySongKey[key] = candidate;
  }

  void _recordSessionDismissed(SmartShuffleCandidate candidate) {
    final key = _songIdentityKey(candidate);
    if (key == '|') return;
    _sessionDismissedBySongKey[key] = candidate;
  }

  List<SmartShuffleCandidate> _mergeSessionRecentHistory(
    List<PlayableMedia> recent,
    SmartShuffleCandidate currentCandidate,
  ) {
    final merged = <String, SmartShuffleCandidate>{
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
