import 'dart:async';
import 'dart:io';

import 'package:mornye/services/smart_shuffle/cache/temp_track_cache.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_interfaces.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/utils/logger.dart';

final AppLogger _log = AppLogger('SmartShufflePrefetcher');

/// Coordinates 75%-threshold lookahead prefetching, Verify-Before-Queue
/// resolution, silent failure cooldowns, and active/next cache pinning so
/// Smart Shuffle playback never stalls on dead or unavailable candidates.
class SmartShufflePrefetcher {
  SmartShufflePrefetcher({
    required TempTrackCacheInterface cache,
    required MornyeTrackResolverBridge resolver,
    DateTime Function()? now,
    this.failureCooldown = const Duration(minutes: 5),
  }) : _cache = cache,
       _resolver = resolver,
       _now = now ?? DateTime.now;

  final TempTrackCacheInterface _cache;
  final MornyeTrackResolverBridge _resolver;
  final DateTime Function() _now;

  /// How long a failed candidate waits before another resolution attempt.
  final Duration failureCooldown;

  String? _activeTrackKey;
  final Set<String> _prefetchedKeys = <String>{};
  final Set<String> _pinnedByPrefetcher = <String>{};
  final Map<String, DateTime> _failedAt = <String, DateTime>{};
  final Map<String, List<SmartShuffleCandidate>> _verifiedWindows =
      <String, List<SmartShuffleCandidate>>{};

  String? _inFlightWindowKey;
  Future<List<SmartShuffleCandidate>>? _inFlightFuture;
  Future<void> _pinChain = Future<void>.value();
  int _resetGeneration = 0;

  String? get activeTrackKey => _activeTrackKey;
  Set<String> get prefetchedTrackKeys => Set<String>.unmodifiable(_prefetchedKeys);

  /// Returns whether [position] has reached [threshold] of [duration] and
  /// satisfies the skip debounce (~4s on full tracks) so rapid skipping does not
  /// thrash lookahead downloads.
  bool shouldPrefetch({
    required Duration position,
    required Duration? duration,
    double threshold = SmartShuffleConfig.defaultPrefetchThreshold,
    Duration skipDebounce = const Duration(seconds: 4),
  }) {
    if (duration == null || duration <= Duration.zero) return false;
    if (position <= Duration.zero) return false;
    final clampedThreshold = threshold.clamp(0.01, 0.99).toDouble();
    final ratio = position.inMilliseconds / duration.inMilliseconds;
    if (ratio < clampedThreshold) return false;
    if (duration > const Duration(seconds: 10) && position < skipDebounce) {
      return false;
    }
    return true;
  }

  /// Whether [trackKey] failed recently and is still inside [failureCooldown].
  bool isOnFailureCooldown(String trackKey) {
    final failedTime = _failedAt[trackKey];
    if (failedTime == null) return false;
    if (_now().difference(failedTime) >= failureCooldown) {
      _failedAt.remove(trackKey);
      return false;
    }
    return true;
  }

  /// Records a resolution failure for [trackKey] so upcoming rounds skip it
  /// until [failureCooldown] expires.
  void markFailed(String trackKey) {
    if (trackKey.trim().isEmpty) return;
    final now = _now();
    if (_failedAt.length >= 256) {
      _failedAt.removeWhere((_, time) => now.difference(time) >= failureCooldown);
      while (_failedAt.length >= 256) {
        _failedAt.remove(_failedAt.keys.first);
      }
    }
    _failedAt[trackKey] = now;
  }

  /// Clears failure cooldown for [trackKey], or all cooldowns when omitted.
  void clearFailureCooldown([String? trackKey]) {
    if (trackKey == null) {
      _failedAt.clear();
    } else {
      _failedAt.remove(trackKey);
    }
  }

  /// Updates the active playing track pin and reconciles prefetched pins.
  Future<void> setActiveTrack(
    String? trackKey, {
    Iterable<String> upcomingPrefetchedKeys = const <String>[],
  }) {
    return _enqueuePinUpdate(() async {
      final normalizedActive = (trackKey != null && trackKey.trim().isNotEmpty)
          ? trackKey
          : null;
      _activeTrackKey = normalizedActive;
      if (normalizedActive != null) {
        await _cache.touch(normalizedActive);
      }
      _prefetchedKeys
        ..clear()
        ..addAll(upcomingPrefetchedKeys.where((key) => key.trim().isNotEmpty));
      await _reconcilePinsLocked();
    });
  }

  /// Reconciles active and prefetched cache pins explicitly.
  Future<void> updatePins({
    String? activeTrackKey,
    Iterable<String> prefetchedTrackKeys = const <String>[],
  }) {
    return setActiveTrack(
      activeTrackKey,
      upcomingPrefetchedKeys: prefetchedTrackKeys,
    );
  }

  /// Observes playback progress and triggers Verify-Before-Queue prefetching
  /// once [position] reaches [config.prefetchThreshold] (default 75%).
  Future<List<SmartShuffleCandidate>> onPlaybackProgress({
    required String activeTrackKey,
    required Duration position,
    required Duration? duration,
    required List<SmartShuffleCandidate> upcomingCandidates,
    required SmartShuffleConfig config,
  }) async {
    if (activeTrackKey.trim().isNotEmpty && _activeTrackKey != activeTrackKey) {
      await setActiveTrack(
        activeTrackKey,
        upcomingPrefetchedKeys: _prefetchedKeys.toList(growable: false),
      );
    }

    if (!shouldPrefetch(
      position: position,
      duration: duration,
      threshold: config.prefetchThreshold,
    )) {
      return const <SmartShuffleCandidate>[];
    }

    if (upcomingCandidates.isEmpty) {
      return const <SmartShuffleCandidate>[];
    }

    final windowKey = _buildWindowKey(activeTrackKey, upcomingCandidates);
    final cachedWindow = _verifiedWindows[windowKey];
    if (cachedWindow != null && cachedWindow.isNotEmpty) {
      var allStillPresent = true;
      for (final item in cachedWindow) {
        final local = item.cachedLocalPath;
        if (local == null || local.isEmpty) {
          allStillPresent = false;
          break;
        }
        if (!local.startsWith('content://') &&
            !local.startsWith('network://') &&
            !await File(local).exists()) {
          allStillPresent = false;
          break;
        }
      }
      if (allStillPresent) return cachedWindow;
      _verifiedWindows.remove(windowKey);
    }

    if (upcomingCandidates.every((c) => isOnFailureCooldown(c.trackKey))) {
      return const <SmartShuffleCandidate>[];
    }

    if (_inFlightWindowKey == windowKey && _inFlightFuture != null) {
      return _inFlightFuture!;
    }

    final aheadCount = config.prefetchAheadCount > 0
        ? config.prefetchAheadCount.clamp(3, 8)
        : SmartShuffleConfig.defaultPrefetchAheadCount;
    final resetGen = _resetGeneration;
    final future = _runPrefetchWindow(
      resetGen: resetGen,
      windowKey: windowKey,
      activeTrackKey: activeTrackKey,
      candidates: upcomingCandidates,
      config: config,
      targetCount: aheadCount,
    );
    _inFlightWindowKey = windowKey;
    _inFlightFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightFuture, future)) {
        _inFlightWindowKey = null;
        _inFlightFuture = null;
      }
    }
  }

  /// Resolves and verifies up to [maxCount] candidates sequentially before they
  /// enter the player queue, silently marking failing tracks with a retry
  /// cooldown and moving on to the next candidate.
  Future<List<SmartShuffleCandidate>> verifyBeforeQueue({
    required List<SmartShuffleCandidate> candidates,
    required SmartShuffleConfig config,
    int? maxCount,
    bool raceFastest = false,
    bool Function()? isCancelled,
    Future<void> Function(SmartShuffleCandidate verified)? onVerified,
  }) async {
    final targetCount =
        maxCount ??
        (config.prefetchAheadCount > 0
            ? config.prefetchAheadCount.clamp(3, 8)
            : SmartShuffleConfig.defaultPrefetchAheadCount);
    if (targetCount <= 0 || candidates.isEmpty) {
      return const <SmartShuffleCandidate>[];
    }

    final eligible = <SmartShuffleCandidate>[];
    final attemptedKeys = <String>{};
    for (final candidate in candidates) {
      final trackKey = candidate.trackKey;
      if (trackKey.trim().isEmpty || !attemptedKeys.add(trackKey)) continue;
      if (isOnFailureCooldown(trackKey) ||
          (candidate.id.isNotEmpty && isOnFailureCooldown(candidate.id))) {
        continue;
      }
      eligible.add(candidate);
    }
    if (eligible.isEmpty) return const <SmartShuffleCandidate>[];

    final resetGen = _resetGeneration;
    final verified = <SmartShuffleCandidate>[];
    var cursor = 0;
    final workerCount = eligible.length < 3 ? eligible.length : 3;
    // Prevent a 3x3 download storm: only race multiple providers when a single
    // worker is verifying (e.g. PlayNow / maxCount == 1).
    final effectiveRaceFastest = raceFastest && (workerCount == 1 || targetCount == 1);
    final effectiveWorkers = effectiveRaceFastest ? 1 : workerCount;
    Future<void> onVerifiedChain = Future<void>.value();

    bool isStopped() =>
        _resetGeneration != resetGen || (isCancelled?.call() == true);

    Future<void> worker() async {
      while (true) {
        if (isStopped() || verified.length >= targetCount) return;
        final idx = cursor++;
        if (idx >= eligible.length) return;
        final candidate = eligible[idx];
        final trackKey = candidate.trackKey;

        final playablePath = await _verifySingleCandidate(
          candidate,
          config,
          raceFastest: effectiveRaceFastest,
          isCancelled: isStopped,
        );
        if (isStopped()) return;
        if (playablePath == null) {
          markFailed(trackKey);
          if (candidate.id.isNotEmpty && candidate.id != trackKey) {
            markFailed(candidate.id);
          }
          continue;
        }
        if (verified.length >= targetCount) return;

        final resolvedCandidate = candidate.copyWith(
          cachedLocalPath: playablePath,
        );
        verified.add(resolvedCandidate);
        onVerifiedChain = onVerifiedChain.then((_) async {
          if (isStopped()) return;
          try {
            await _enqueuePinUpdate(() async {
              if (_resetGeneration != resetGen) return;
              _prefetchedKeys.add(resolvedCandidate.trackKey);
              await _reconcilePinsLocked();
            });
            if (onVerified != null && !isStopped()) {
              await onVerified(resolvedCandidate);
            }
          } catch (error) {
            _log.w('onVerified callback failed (${resolvedCandidate.title}): $error');
          }
        });
        await onVerifiedChain;
      }
    }

    await Future.wait([for (var w = 0; w < effectiveWorkers; w++) worker()]);
    await onVerifiedChain;
    return verified;
  }

  /// Resolves and verifies the single best next playable candidate from
  /// [candidates], returning null only if every candidate fails.
  Future<SmartShuffleCandidate?> pickNextVerified({
    required List<SmartShuffleCandidate> candidates,
    required SmartShuffleConfig config,
    bool raceFastest = false,
  }) async {
    final verified = await verifyBeforeQueue(
      candidates: candidates,
      config: config,
      maxCount: 1,
      raceFastest: raceFastest,
    );
    return verified.isEmpty ? null : verified.first;
  }

  /// Unpins prefetcher-owned entries and clears in-memory tracking state.
  Future<void> reset() {
    _resetGeneration++;
    _verifiedWindows.clear();
    _failedAt.clear();
    _inFlightWindowKey = null;
    _inFlightFuture = null;
    return _enqueuePinUpdate(() async {
      _activeTrackKey = null;
      _prefetchedKeys.clear();
      await _reconcilePinsLocked();
    });
  }

  Future<List<SmartShuffleCandidate>> _runPrefetchWindow({
    required int resetGen,
    required String windowKey,
    required String activeTrackKey,
    required List<SmartShuffleCandidate> candidates,
    required SmartShuffleConfig config,
    required int targetCount,
  }) async {
    final verified = await verifyBeforeQueue(
      candidates: candidates,
      config: config,
      maxCount: targetCount,
      isCancelled: () => _resetGeneration != resetGen,
    );
    if (_resetGeneration != resetGen) {
      return const <SmartShuffleCandidate>[];
    }

    await _enqueuePinUpdate(() async {
      if (_resetGeneration != resetGen) return;
      if (_activeTrackKey == null || _activeTrackKey == activeTrackKey) {
        _activeTrackKey = activeTrackKey;
      }
      _prefetchedKeys.addAll(verified.map((c) => c.trackKey));
      await _reconcilePinsLocked();
    });

    if (verified.isNotEmpty && _resetGeneration == resetGen) {
      if (_verifiedWindows.length >= 16) {
        _verifiedWindows.remove(_verifiedWindows.keys.first);
      }
      _verifiedWindows[windowKey] = List<SmartShuffleCandidate>.unmodifiable(
        verified,
      );
    }
    return verified;
  }

  Future<String?> _verifySingleCandidate(
    SmartShuffleCandidate candidate,
    SmartShuffleConfig config, {
    bool raceFastest = false,
    bool Function()? isCancelled,
  }) async {
    try {
      final path = await _resolver.resolvePlayableSource(
        candidate: candidate,
        cache: _cache,
        config: config,
        raceFastest: raceFastest,
        isCancelled: isCancelled,
      );
      if (path == null || path.trim().isEmpty) {
        _log.d('Candidate unavailable during verify-before-queue: ${candidate.title}');
        SmartShuffleDebugLog.instance.log(
          'Prefetch',
          'Skipped unresolvable: ${candidate.title} - ${candidate.artist}',
        );
        return null;
      }

      if (!path.startsWith('content://') && !path.startsWith('network://')) {
        final file = File(path);
        if (!await TempTrackCache.isValidPlayableAudioFile(file)) {
          _log.w('Resolved file invalid/missing/corrupt for ${candidate.title}: $path');
          SmartShuffleDebugLog.instance.log(
            'Prefetch',
            'Rejected corrupt audio header: ${candidate.title}',
          );
          return null;
        }
      }

      return path;
    } catch (error) {
      _log.w('Candidate verify failed silently (${candidate.title}): $error');
      return null;
    }
  }

  Future<void> _reconcilePinsLocked() async {
    final desired = <String>{
      if (_activeTrackKey != null && _activeTrackKey!.trim().isNotEmpty)
        _activeTrackKey!,
      ..._prefetchedKeys,
    };

    for (final key in desired) {
      if (!_pinnedByPrefetcher.contains(key)) {
        try {
          await _cache.pin(key);
          _pinnedByPrefetcher.add(key);
        } catch (error) {
          _log.w('Failed to pin cache key $key: $error');
        }
      }
    }

    final toUnpin = _pinnedByPrefetcher
        .where((key) => !desired.contains(key))
        .toList(growable: false);
    for (final key in toUnpin) {
      _pinnedByPrefetcher.remove(key);
      try {
        await _cache.unpin(key);
      } catch (error) {
        _log.w('Failed to unpin cache key $key: $error');
      }
    }
  }

  Future<void> _enqueuePinUpdate(Future<void> Function() action) {
    final completer = Completer<void>();
    _pinChain = _pinChain.then((_) async {
      try {
        await action();
        completer.complete();
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  static String _buildWindowKey(
    String activeTrackKey,
    List<SmartShuffleCandidate> candidates,
  ) {
    final candidateKeys = candidates
        .map((c) => c.trackKey)
        .join('|');
    return '$activeTrackKey::$candidateKeys';
  }
}
