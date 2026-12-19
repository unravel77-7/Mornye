/// Abstract contracts separating Smart Shuffle Brain (Agent A), Rolling Temp
/// Track Cache & Resolver Bridge (Agent B), and Smart Shuffle UI (Agent C).
library;

import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';

/// Ranks upcoming tracks, generates AI/local playlists, and consumes playback
/// feedback without directly touching audio players or file systems.
abstract interface class SmartShuffleBrainInterface {
  /// Summarizes recent listening history, top artists/genres, and recent skips.
  Future<TasteProfileSummary> buildTasteProfile({
    int maxRecentTracks = 30,
    int lookbackDays = 30,
  });

  /// Scores and selects the next [count] candidates given the current track,
  /// recent session history (**oldest-first** order, matching
  /// `MusicPlayerService` playback history), and tracks already queued.
  ///
  /// When [config.aiProvider] is [AiProviderType.none] or no API key is set,
  /// or when an AI call fails/times out, implementations must fall back cleanly
  /// to local ranking.
  Future<List<SmartShuffleCandidate>> pickNextTracks({
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcomingQueue,
    required SmartShuffleConfig config,
    int count = 5,
  });

  /// Generates a [SmartPlaylist] from a natural-language [prompt] and resolves
  /// playable candidates through the supplied bridge/library sources.
  Future<SmartPlaylist> generatePlaylist({
    required String prompt,
    required SmartShuffleConfig config,
    int targetCount = 20,
  });

  /// Records a play, completion, skip, replay, endorsement, or dismissal.
  Future<void> recordFeedback(TrackFeedbackEvent event);

  /// Clears stored Smart Shuffle feedback and cached taste summaries.
  Future<void> clearHistory();
}

/// Manages the rolling disk cache of temporary audio files with strict budget
/// enforcement and LRU eviction.
abstract interface class TempTrackCacheInterface {
  /// Initializes index state and applies [config] cache limits.
  Future<void> initialize(SmartShuffleConfig config);

  /// Returns an existing, intact local file path for [trackKey], or null.
  Future<String?> getCachedPath(String trackKey);

  /// Downloads or copies [sourcePathOrUrl] into an atomic temp file, commits
  /// it to the cache under [trackKey], enforces the byte budget, and returns
  /// the committed local file path.
  Future<String> cacheTrack({
    required String trackKey,
    required String sourcePathOrUrl,
    Map<String, String> headers = const <String, String>{},
    String? fileExtension,
  });

  /// Adopts an already-staged local file (for example from an extension
  /// download into the cache directory) under [trackKey] and enforces budget.
  Future<String> registerTempFile({
    required String trackKey,
    required String tempFilePath,
  });

  /// Marks [trackKey] as recently accessed so LRU keeps it longer.
  Future<void> touch(String trackKey);

  /// Prevents [trackKey] from being evicted while actively playing or queued
  /// next.
  Future<void> pin(String trackKey);

  /// Releases an eviction pin on [trackKey].
  Future<void> unpin(String trackKey);

  /// Evicts unpinned least-recently-used entries until usage is at or below
  /// `(maxBytes ?? config.maxCacheBytes) - (softMarginBytes ?? config.cacheSoftMarginBytes)`.
  /// Returns total bytes freed.
  Future<int> enforceBudget({int? maxBytes, int? softMarginBytes});

  /// Deletes a single cached entry for [trackKey].
  Future<void> remove(String trackKey);

  /// Removes all cached temporary tracks and resets stats.
  Future<void> clearAll();

  /// Current disk usage, ceiling, and cached track counts.
  Future<TempCacheStats> getStats();

  /// Broadcasts updated [TempCacheStats] after writes, evictions, or clears.
  Stream<TempCacheStats> get statsStream;
}

/// Bridges Smart Shuffle candidates to Mornye's local library, network storage
/// connections (Subsonic/SMB/WebDAV/HTTP), and installed Rust extensions.
abstract interface class MornyeTrackResolverBridge {
  /// Queries Mornye's local & downloaded library (`LibraryDatabase`).
  Future<List<SmartShuffleCandidate>> queryLocalLibrary({
    String? query,
    String? artist,
    String? genre,
    int limit = 40,
    int offset = 0,
  });

  /// Searches configured remote servers such as Subsonic (`NetworkStorageService`).
  Future<List<SmartShuffleCandidate>> queryNetworkServers({
    required String query,
    int limit = 25,
  });

  /// Searches enabled extensions (`PlatformBridge.searchTracksWithMetadataProviders`
  /// and `PlatformBridge.customSearchWithExtension`).
  Future<List<SmartShuffleCandidate>> searchExtensions({
    required String query,
    int limit = 20,
  });

  /// Queries extensions declaring the `relatedTracks` capability
  /// (`PlatformBridge.getExtensionRelatedTracks`).
  Future<List<SmartShuffleCandidate>> getRelatedFromExtensions({
    required List<SmartShuffleCandidate> seeds,
    int limit = 25,
  });

  /// Resolves [candidate] to a playable local path (preferring existing local
  /// files, rolling temp cache hits, or caching remote/extension tracks when
  /// needed) or returns null if unavailable.
  Future<String?> resolvePlayableSource({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
    bool raceFastest = false,
    bool preferCompressedFallback = false,
    Set<String> excludedAttemptKeys = const <String>{},
    bool Function()? isCancelled,
  });

  /// Pre-warms [candidate] into [cache] without blocking active playback.
  Future<void> prefetchCandidate({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
  });

  /// Cancels any active background lookahead downloads immediately (for example
  /// so a user-tapped Play Now track gets full bandwidth).
  void cancelBackgroundDownloads();
}
