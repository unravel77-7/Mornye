import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:mornye/services/autoplay_personalization.dart';
import 'package:mornye/services/library_collections_database.dart';
import 'package:mornye/services/listening_statistics.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/sqlite_helpers.dart' show normalizeLookupText;
import 'package:mornye/utils/artist_utils.dart';
import 'package:mornye/utils/logger.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

final AppLogger _log = AppLogger('LocalTasteProfiler');

/// Coarse listener time-of-day window used for contextual taste profiling.
enum TimeOfDayBucket {
  morning('morning'),
  afternoon('afternoon'),
  evening('evening'),
  night('night');

  const TimeOfDayBucket(this.label);

  final String label;

  static TimeOfDayBucket fromDateTime(DateTime time) {
    final hour = time.hour;
    if (hour >= 5 && hour < 12) return TimeOfDayBucket.morning;
    if (hour >= 12 && hour < 17) return TimeOfDayBucket.afternoon;
    if (hour >= 17 && hour < 22) return TimeOfDayBucket.evening;
    return TimeOfDayBucket.night;
  }
}

class _AffinityRecord {
  _AffinityRecord({
    required this.displayName,
    this.score = 0.0,
    this.positiveCount = 0,
    this.skipCount = 0,
    this.dismissCount = 0,
    required this.updatedAtMs,
  });

  String displayName;
  double score;
  int positiveCount;
  int skipCount;
  int dismissCount;
  int updatedAtMs;

  double decayedScore(int nowMs) {
    final ageDays = math.max(0.0, (nowMs - updatedAtMs) / 86400000.0);
    // 7-day half-life adapts quickly to today's/this week's vibe while retaining favorites.
    return score * math.pow(0.5, ageDays / 7.0);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': displayName,
    'score': double.parse(score.toStringAsFixed(3)),
    if (positiveCount > 0) 'pos': positiveCount,
    if (skipCount > 0) 'skips': skipCount,
    if (dismissCount > 0) 'dismiss': dismissCount,
    'ts': updatedAtMs,
  };

  factory _AffinityRecord.fromJson(Map<String, dynamic> json) {
    final rawScore = (json['score'] as num?)?.toDouble();
    return _AffinityRecord(
      displayName: json['name']?.toString() ?? '',
      score: (rawScore != null && rawScore.isFinite) ? rawScore : 0.0,
      positiveCount: (json['pos'] as num?)?.toInt() ?? 0,
      skipCount: (json['skips'] as num?)?.toInt() ?? 0,
      dismissCount: (json['dismiss'] as num?)?.toInt() ?? 0,
      updatedAtMs: (json['ts'] as num?)?.toInt() ?? 0,
    );
  }
}

class _RecentTrackRecord {
  const _RecentTrackRecord({
    required this.title,
    required this.artist,
    required this.kind,
    required this.occurredAtMs,
  });

  final String title;
  final String artist;
  final TrackFeedbackKind kind;
  final int occurredAtMs;

  String get displayLabel =>
      artist.isNotEmpty ? '$title - $artist' : title;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'title': title,
    'artist': artist,
    'kind': kind.name,
    'ts': occurredAtMs,
  };

  factory _RecentTrackRecord.fromJson(Map<String, dynamic> json) {
    final rawKind = json['kind']?.toString();
    final kind = TrackFeedbackKind.values.firstWhere(
      (value) => value.name == rawKind,
      orElse: () => TrackFeedbackKind.played,
    );
    return _RecentTrackRecord(
      title: json['title']?.toString() ?? '',
      artist: json['artist']?.toString() ?? '',
      kind: kind,
      occurredAtMs: (json['ts'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Loader returning Mornye ❤️ Loved songs and Favorite artist names.
typedef LovedCollectionsLoader =
    Future<({List<SmartShuffleCandidate> lovedTracks, List<String> favoriteArtists})>
    Function();

/// Tracks playback feedback, blacklists, time-of-day context, and optional
/// Mornye listening-statistics baselines in a compact local JSON store.
class LocalTasteProfiler {
  LocalTasteProfiler({
    Future<Directory> Function()? directoryProvider,
    Future<ListeningSummary> Function(DateTime start, DateTime end)? statsLoader,
    LovedCollectionsLoader? lovedCollectionsLoader,
    AutoplayPersonalization? autoplayPersonalization,
    DateTime Function()? now,
    this.seedFromListeningStats = true,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory,
       _statsLoader = statsLoader ?? ListeningStatisticsStore.instance.load,
       _lovedCollectionsLoader =
           lovedCollectionsLoader ?? _defaultLovedCollectionsLoader,
       _autoplayPersonalization = autoplayPersonalization,
       _now = now ?? DateTime.now;

  static const String _fileName = 'smart_shuffle_taste.json';
  static const int _schemaVersion = 1;
  static const int _maxArtists = 400;
  static const int _maxTracks = 800;
  static const int _maxGenres = 150;
  static const int _maxRecent = 120;
  static const int _maxBlacklisted = 800;
  static const int earlySkipThresholdMs = 25000;

  final Future<Directory> Function() _directoryProvider;
  final Future<ListeningSummary> Function(DateTime start, DateTime end)
      _statsLoader;
  final LovedCollectionsLoader _lovedCollectionsLoader;
  final AutoplayPersonalization? _autoplayPersonalization;
  final DateTime Function() _now;
  final bool seedFromListeningStats;

  final Map<String, _AffinityRecord> _artists = <String, _AffinityRecord>{};
  final Map<String, _AffinityRecord> _tracks = <String, _AffinityRecord>{};
  final Map<String, _AffinityRecord> _genres = <String, _AffinityRecord>{};
  final Map<String, Map<String, double>> _bucketGenres =
      <String, Map<String, double>>{};
  final Map<String, Map<String, double>> _bucketArtists =
      <String, Map<String, double>>{};
  final Map<String, String> _seededArtists = <String, String>{};
  final Map<String, double> _seededArtistWeights = <String, double>{};
  final List<String> _seededTopTracks = <String>[];
  final List<SmartShuffleCandidate> _lovedCandidates =
      <SmartShuffleCandidate>[];
  final Set<String> _lovedSongKeys = <String>{};
  final Set<String> _favoriteArtistKeys = <String>{};
  final List<String> _favoriteArtistNames = <String>[];
  final List<_RecentTrackRecord> _recentHistory = <_RecentTrackRecord>[];
  final Set<String> _blacklistedTrackKeys = <String>{};
  final Set<String> _blacklistedArtists = <String>{};

  int _feedbackPlays = 0;
  int _feedbackListeningMs = 0;
  int _seededPlays = 0;
  int _seededListeningMs = 0;
  int _lastSeededAtMs = 0;
  int _lastLovedSyncAtMs = 0;
  int _generation = 0;
  bool _loadFailed = false;
  Timer? _persistDebounceTimer;
  Completer<void>? _pendingPersistCompleter;

  static const int _maxBucketEntries = 100;
  static const Duration _persistDebounceDuration = Duration(milliseconds: 350);
  static const Set<String> _genericAlbumTokens = <String>{
    'album',
    'single',
    'deluxe',
    'edition',
    'extended',
    'remastered',
    'remaster',
    'original',
    'soundtrack',
    'motion',
    'picture',
    'score',
    'music',
    'hits',
    'best',
    'greatest',
    'live',
    'version',
    'remix',
    'from',
    'with',
    'that',
    'this',
    'love',
    'feat',
    'part',
    'disc',
    'side',
    'volume',
    'collection',
    'complete',
  };

  Future<void>? _initFuture;
  Future<void> _writeTail = Future<void>.value();

  /// Loads persisted taste data from disk once (idempotent).
  Future<void> initialize() {
    return _initFuture ??= _loadFromDisk();
  }

  /// Current time-of-day bucket.
  TimeOfDayBucket currentTimeBucket([DateTime? at]) =>
      TimeOfDayBucket.fromDateTime(at ?? _now());

  /// Updates the in-memory snapshot of Mornye ❤️ Loved songs and Favorite artists.
  void setLovedCollections({
    List<SmartShuffleCandidate> lovedTracks = const <SmartShuffleCandidate>[],
    List<String> favoriteArtists = const <String>[],
  }) {
    _lovedCandidates
      ..clear()
      ..addAll(lovedTracks);
    _lovedSongKeys
      ..clear()
      ..addAll([
        for (final track in lovedTracks)
          if (_songKey(track.artist, track.title) case final key when key != '|')
            key,
      ]);
    _favoriteArtistKeys.clear();
    _favoriteArtistNames.clear();
    for (final name in favoriteArtists) {
      final trimmed = name.trim();
      final key = normalizeLookupText(trimmed);
      if (key.isEmpty || !_favoriteArtistKeys.add(key)) continue;
      _favoriteArtistNames.add(trimmed);
    }
    _lastLovedSyncAtMs = _now().millisecondsSinceEpoch;
  }

  /// Refreshes ❤️ Loved tracks and Favorite artists (throttled to every 20s).
  Future<void> refreshLovedCollectionsIfNeeded({bool force = false}) async {
    if (!seedFromListeningStats && _lovedCandidates.isEmpty && !force) {
      return;
    }
    final nowMs = _now().millisecondsSinceEpoch;
    if (!force &&
        _lastLovedSyncAtMs > 0 &&
        nowMs - _lastLovedSyncAtMs < 20000) {
      return;
    }
    final gen = _generation;
    try {
      final data = await _lovedCollectionsLoader();
      if (gen != _generation) return;
      setLovedCollections(
        lovedTracks: data.lovedTracks,
        favoriteArtists: data.favoriteArtists,
      );
    } catch (error) {
      _log.d('Skipping loved collections sync: $error');
    }
  }

  bool isLovedTrack(SmartShuffleCandidate candidate) {
    final key = _songKey(candidate.artist, candidate.title);
    return key != '|' && _lovedSongKeys.contains(key);
  }

  bool isFavoriteArtist(String artistName) {
    for (final artist in _splitArtists(artistName)) {
      if (_favoriteArtistKeys.contains(artist)) return true;
    }
    return false;
  }

  /// Returns up to [limit] ❤️ Loved tracks that naturally fit [seed] by
  /// artist, genre, album/OST, or shared title motif (avoiding blind genre clash).
  List<SmartShuffleCandidate> matchingLovedCandidates(
    SmartShuffleCandidate? seed, {
    int limit = 10,
  }) {
    if (_lovedCandidates.isEmpty || limit <= 0) {
      return const <SmartShuffleCandidate>[];
    }
    if (seed == null) {
      return _lovedCandidates.take(limit).toList(growable: false);
    }
    final seedArtists = _splitArtists(seed.artist).toSet();
    final seedGenres = _splitGenres(seed.genre)
        .map(normalizeLookupText)
        .where((g) => g.isNotEmpty)
        .toSet();
    final seedAlbum = normalizeLookupText(seed.album);
    final seedAlbumTokens = seedAlbum
        .split(' ')
        .where((t) => t.length >= 5 && !_genericAlbumTokens.contains(t))
        .toSet();

    final matches = <SmartShuffleCandidate>[];
    for (final loved in _lovedCandidates) {
      if (isBlacklisted(loved)) continue;
      if (_songKey(loved.artist, loved.title) ==
          _songKey(seed.artist, seed.title)) {
        continue;
      }
      final lovedArtists = _splitArtists(loved.artist);
      final lovedGenres = _splitGenres(loved.genre)
          .map(normalizeLookupText)
          .where((g) => g.isNotEmpty)
          .toSet();
      final lovedAlbum = normalizeLookupText(loved.album);
      final lovedTitle = normalizeLookupText(loved.title);

      final artistMatch = lovedArtists.any(seedArtists.contains);
      final genreMatch =
          seedGenres.isNotEmpty && lovedGenres.intersection(seedGenres).isNotEmpty;
      final albumMatch =
          seedAlbum.isNotEmpty &&
          (lovedAlbum == seedAlbum ||
              seedAlbumTokens.any(
                (t) => lovedAlbum.contains(t) || lovedTitle.contains(t),
              ));
      if (artistMatch || genreMatch || albumMatch) {
        matches.add(loved);
        if (matches.length >= limit) break;
      }
    }
    return matches;
  }

  /// Returns up to [limit] positively engaged tracks from the last 24 hours
  /// so AI and session logic know today's evolving vibe.
  List<String> todayVibeTracks({int limit = 6, DateTime? at}) {
    if (_recentHistory.isEmpty || limit <= 0) return const <String>[];
    final cutoffMs = (at ?? _now())
        .subtract(const Duration(hours: 24))
        .millisecondsSinceEpoch;
    final seen = <String>{};
    final out = <String>[];
    for (final item in _recentHistory) {
      if (item.occurredAtMs < cutoffMs) continue;
      if (item.kind == TrackFeedbackKind.dismissed ||
          item.kind == TrackFeedbackKind.skipped) {
        continue;
      }
      final label = item.displayLabel.trim();
      final key = normalizeLookupText(label);
      if (key.isEmpty || !seen.add(key)) continue;
      out.add(label);
      if (out.length >= limit) break;
    }
    return out;
  }

  /// Exposes read-only snapshot of blacklisted track keys/song keys.
  Set<String> get blacklistedTracks =>
      Set<String>.unmodifiable(_blacklistedTrackKeys);

  /// Exposes read-only snapshot of blacklisted normalized artist keys.
  Set<String> get blacklistedArtists =>
      Set<String>.unmodifiable(_blacklistedArtists);

  /// Returns true if [candidate] or any of its credited artists is blacklisted.
  bool isBlacklisted(SmartShuffleCandidate candidate) {
    if (candidate.source.isNotEmpty &&
        _blacklistedTrackKeys.contains(candidate.source)) {
      return true;
    }
    if (candidate.id.isNotEmpty &&
        _blacklistedTrackKeys.contains(candidate.id)) {
      return true;
    }
    final songKey = _songKey(candidate.artist, candidate.title);
    if (songKey != '|' && _blacklistedTrackKeys.contains(songKey)) {
      return true;
    }
    for (final artist in _splitArtists(candidate.artist)) {
      if (_blacklistedArtists.contains(artist)) {
        return true;
      }
    }
    return false;
  }

  /// Explicitly blacklists a track so it is excluded from recommendations.
  Future<void> blacklistTrack(SmartShuffleCandidate candidate) async {
    await initialize();
    _addBlacklistedTrackKeys(
      source: candidate.source,
      trackId: candidate.id,
      artist: candidate.artist,
      title: candidate.title,
    );
    await _persist(immediate: true);
  }

  /// Explicitly blacklists an artist so all tracks by them are excluded.
  Future<void> blacklistArtist(String artist) async {
    await initialize();
    final key = normalizeLookupText(artist);
    if (key.isEmpty) return;
    _blacklistedArtists.add(key);
    _trimSet(_blacklistedArtists, _maxBlacklisted);
    await _persist(immediate: true);
  }

  /// Removes a track from the blacklist and resets its negative feedback.
  Future<void> unblacklistTrack(SmartShuffleCandidate candidate) async {
    await initialize();
    final trimmedSource = candidate.source.trim();
    final trimmedId = candidate.id.trim();
    final songKey = _songKey(candidate.artist, candidate.title);
    if (trimmedSource.isNotEmpty) _blacklistedTrackKeys.remove(trimmedSource);
    if (trimmedId.isNotEmpty) _blacklistedTrackKeys.remove(trimmedId);
    if (songKey != '|') {
      _blacklistedTrackKeys.remove(songKey);
      final rec = _tracks[songKey];
      if (rec != null) {
        rec.skipCount = 0;
        rec.dismissCount = 0;
        if (rec.score < 0) rec.score = 0.0;
      }
    }
    await _persist(immediate: true);
  }

  /// Removes an artist from the blacklist and resets its negative feedback.
  Future<void> unblacklistArtist(String artist) async {
    await initialize();
    final key = normalizeLookupText(artist.trim());
    if (key.isEmpty) return;
    _blacklistedArtists.remove(key);
    final rec = _artists[key];
    if (rec != null) {
      rec.skipCount = 0;
      rec.dismissCount = 0;
      if (rec.score < 0) rec.score = 0.0;
    }
    await _persist(immediate: true);
  }

  /// Records a [TrackFeedbackEvent] and persists the updated taste profile.
  Future<void> recordFeedback(TrackFeedbackEvent event) async {
    await initialize();
    final nowMs = event.occurredAt.millisecondsSinceEpoch;
    final delta = _scoreDeltaForEvent(event);
    final isPositive = delta > 0;
    final isEarlySkip = _isEarlySkip(event);
    final isDismissed = event.kind == TrackFeedbackKind.dismissed;

    final isStrongPositive =
        event.kind == TrackFeedbackKind.completed ||
        event.kind == TrackFeedbackKind.replayed ||
        event.kind == TrackFeedbackKind.endorsed;

    // Update artists (split credited artists consistently with Mornye).
    // Apply full negative penalty only to the primary artist on collaborations
    // so featured/collab artists aren't unfairly buried or auto-blacklisted.
    final artists = _splitArtists(event.artist);
    final displayArtists = _displayArtists(event.artist);
    final isCollab = displayArtists.length > 1;
    for (var i = 0; i < displayArtists.length; i++) {
      final rawArtist = displayArtists[i];
      final key = normalizeLookupText(rawArtist);
      if (key.isEmpty) continue;
      final isSecondary = isCollab && i > 0;
      final artistDelta = (!isPositive && isSecondary) ? delta * 0.35 : delta;
      final rec = _artists.putIfAbsent(
        key,
        () => _AffinityRecord(displayName: rawArtist, updatedAtMs: nowMs),
      );
      rec.displayName = rawArtist;
      rec.score = (rec.score + artistDelta).clamp(-30.0, 50.0);
      if (isPositive) rec.positiveCount++;
      if (isStrongPositive && rec.skipCount > 0) rec.skipCount--;
      if (isEarlySkip && !isSecondary) rec.skipCount++;
      if (isDismissed && !isSecondary) rec.dismissCount++;
      rec.updatedAtMs = nowMs;

      // Auto-blacklist an artist only after repeated explicit dismissals
      // without offsetting positive engagement.
      if (!isSecondary && rec.dismissCount >= 3 && rec.score <= -6.0) {
        _blacklistedArtists.add(key);
        _trimSet(_blacklistedArtists, _maxBlacklisted);
      }
    }

    // Update track affinity.
    final songKey = _songKey(event.artist, event.title);
    if (songKey != '|') {
      final trackLabel = event.artist.trim().isNotEmpty
          ? '${event.title.trim()} - ${event.artist.trim()}'
          : event.title.trim();
      final rec = _tracks.putIfAbsent(
        songKey,
        () => _AffinityRecord(displayName: trackLabel, updatedAtMs: nowMs),
      );
      rec.displayName = trackLabel;
      rec.score = (rec.score + delta).clamp(-30.0, 40.0);
      if (isPositive) rec.positiveCount++;
      if (isStrongPositive) rec.skipCount = 0;
      if (isEarlySkip) rec.skipCount++;
      if (isDismissed) rec.dismissCount++;
      rec.updatedAtMs = nowMs;
    }

    // Update genres and time-of-day bucket affinities.
    final bucket = TimeOfDayBucket.fromDateTime(event.occurredAt).label;
    for (final genre in _splitGenres(event.genre)) {
      final key = normalizeLookupText(genre);
      if (key.isEmpty) continue;
      final rec = _genres.putIfAbsent(
        key,
        () => _AffinityRecord(displayName: genre, updatedAtMs: nowMs),
      );
      rec.displayName = genre;
      rec.score = (rec.score + delta * 0.7).clamp(-20.0, 40.0);
      if (isPositive) rec.positiveCount++;
      if (isEarlySkip) rec.skipCount++;
      rec.updatedAtMs = nowMs;

      if (isPositive) {
        final bucketMap = _bucketGenres.putIfAbsent(
          bucket,
          () => <String, double>{},
        );
        bucketMap[key] = ((bucketMap[key] ?? 0.0) + delta * 0.6).clamp(0.0, 30.0);
      }
    }

    if (isPositive) {
      for (final artistKey in artists) {
        final bucketMap = _bucketArtists.putIfAbsent(
          bucket,
          () => <String, double>{},
        );
        bucketMap[artistKey] =
            ((bucketMap[artistKey] ?? 0.0) + delta * 0.6).clamp(0.0, 30.0);
      }
    }

    final trackRecForBlacklist = songKey != '|' ? _tracks[songKey] : null;
    if (isDismissed ||
        (trackRecForBlacklist != null &&
            trackRecForBlacklist.skipCount >= 2 &&
            trackRecForBlacklist.score < 0.0)) {
      _addBlacklistedTrackKeys(
        source: event.source,
        trackId: event.trackId,
        artist: event.artist,
        title: event.title,
      );
    }

    if (event.kind == TrackFeedbackKind.completed ||
        event.kind == TrackFeedbackKind.replayed ||
        event.kind == TrackFeedbackKind.played) {
      _feedbackPlays++;
      if (event.listenedMs > 0) {
        _feedbackListeningMs += event.listenedMs;
      }
    }

    if (event.title.trim().isNotEmpty && !isDismissed) {
      _recentHistory.insert(
        0,
        _RecentTrackRecord(
          title: event.title.trim(),
          artist: event.artist.trim(),
          kind: event.kind,
          occurredAtMs: nowMs,
        ),
      );
      if (_recentHistory.length > _maxRecent) {
        _recentHistory.removeRange(_maxRecent, _recentHistory.length);
      }
    }

    _pruneMaps(nowMs);
    await _persist();
  }

  /// Seeds baselines safely from [ListeningStatisticsStore] when available,
  /// then builds a [TasteProfileSummary].
  Future<TasteProfileSummary> buildSummary({
    int maxRecentTracks = 30,
    int lookbackDays = 30,
  }) async {
    await initialize();
    await _maybeSeedFromListeningStats(lookbackDays: lookbackDays);
    await refreshLovedCollectionsIfNeeded();

    final now = _now();
    final nowMs = now.millisecondsSinceEpoch;
    final cutoffMs = now
        .subtract(Duration(days: math.max(1, lookbackDays)))
        .millisecondsSinceEpoch;

    // Combine feedback artist affinities and seeded listening time baselines.
    final artistRank = <String, ({String name, double score})>{};
    for (final entry in _artists.entries) {
      if (_blacklistedArtists.contains(entry.key)) continue;
      final score = entry.value.decayedScore(nowMs);
      if (score > 0.1) {
        artistRank[entry.key] = (name: entry.value.displayName, score: score);
      }
    }
    for (final entry in _seededArtistWeights.entries) {
      if (_blacklistedArtists.contains(entry.key)) continue;
      final existing = artistRank[entry.key];
      final rec = _artists[entry.key];
      // Do not revive artists heavily penalized by recent explicit feedback.
      if (rec != null && rec.score < -2.0) continue;
      final displayName =
          existing?.name ?? _seededArtists[entry.key] ?? entry.key;
      artistRank[entry.key] = (
        name: displayName,
        score: (existing?.score ?? 0.0) + entry.value,
      );
    }
    for (final favName in _favoriteArtistNames) {
      final key = normalizeLookupText(favName);
      if (key.isEmpty || _blacklistedArtists.contains(key)) continue;
      final rec = _artists[key];
      if (rec != null && rec.score < -2.0) continue;
      final existing = artistRank[key];
      artistRank[key] = (
        name: existing?.name ?? favName,
        score: (existing?.score ?? 0.0) + 3.2,
      );
    }

    final topArtistsList = artistRank.values.toList(growable: false)
      ..sort((a, b) => b.score.compareTo(a.score));

    final genreList = _genres.values
        .where((rec) => rec.decayedScore(nowMs) > 0.1)
        .toList(growable: false)
      ..sort((a, b) => b.decayedScore(nowMs).compareTo(a.decayedScore(nowMs)));

    final recentSeen = <String>{};
    final recentTracks = <String>[];
    for (final item in _recentHistory) {
      if (item.occurredAtMs < cutoffMs) continue;
      if (item.kind == TrackFeedbackKind.dismissed ||
          item.kind == TrackFeedbackKind.skipped) {
        continue;
      }
      final label = item.displayLabel;
      final key = normalizeLookupText(label);
      if (key.isEmpty || !recentSeen.add(key)) continue;
      recentTracks.add(label);
      if (recentTracks.length >= maxRecentTracks) break;
    }
    if (recentTracks.length < maxRecentTracks) {
      for (final seeded in _seededTopTracks) {
        final key = normalizeLookupText(seeded);
        if (key.isEmpty || !recentSeen.add(key)) continue;
        recentTracks.add(seeded);
        if (recentTracks.length >= maxRecentTracks) break;
      }
    }

    final dislikedArtists = <String>[];
    final seenDisliked = <String>{};
    for (final key in _blacklistedArtists) {
      final name = _artists[key]?.displayName ?? key;
      if (seenDisliked.add(key)) dislikedArtists.add(name);
    }
    final negativeArtists = _artists.entries
        .where(
          (entry) =>
              !_blacklistedArtists.contains(entry.key) &&
              (entry.value.score <= -2.0 || entry.value.skipCount >= 2),
        )
        .toList(growable: false)
      ..sort((a, b) => a.value.score.compareTo(b.value.score));
    for (final entry in negativeArtists) {
      if (seenDisliked.add(entry.key)) {
        dislikedArtists.add(entry.value.displayName);
      }
    }

    return TasteProfileSummary(
      topArtists: [
        for (final item in topArtistsList.take(15)) item.name,
      ],
      topGenres: [
        for (final item in genreList.take(10)) item.displayName,
      ],
      recentTracks: recentTracks,
      skippedArtists: dislikedArtists.take(15).toList(growable: false),
      totalPlays: _feedbackPlays + _seededPlays,
      totalListeningMs: _feedbackListeningMs + _seededListeningMs,
      generatedAt: now,
    );
  }

  /// Returns top positively scored track labels + ❤️ Loved tracks for prompt
  /// grounding and mixes.
  List<String> getTopTracks({int limit = 15}) {
    final nowMs = _now().millisecondsSinceEpoch;
    final positive = _tracks.values
        .where((rec) => rec.decayedScore(nowMs) > 0.5)
        .toList(growable: false)
      ..sort((a, b) => b.decayedScore(nowMs).compareTo(a.decayedScore(nowMs)));
    final out = <String>[];
    final seen = <String>{};
    for (final loved in _lovedCandidates) {
      if (out.length >= limit) break;
      final label = loved.artist.trim().isNotEmpty
          ? '${loved.title.trim()} - ${loved.artist.trim()}'
          : loved.title.trim();
      final key = normalizeLookupText(label);
      if (key.isNotEmpty && seen.add(key)) {
        out.add(label);
      }
    }
    for (final rec in positive) {
      if (out.length >= limit) break;
      if (seen.add(normalizeLookupText(rec.displayName))) {
        out.add(rec.displayName);
      }
    }
    if (out.length < limit) {
      for (final seeded in _seededTopTracks) {
        if (seen.add(normalizeLookupText(seeded))) {
          out.add(seeded);
          if (out.length >= limit) break;
        }
      }
    }
    return out;
  }

  /// Returns this listener's combined feedback + seeded affinity score for
  /// [artistName] (positive when liked/frequently played, negative when
  /// repeatedly skipped/dismissed, 0.0 when unknown).
  double artistAffinity(String artistName, {DateTime? at}) {
    final key = normalizeLookupText(artistName);
    if (key.isEmpty) return 0.0;
    final nowMs = (at ?? _now()).millisecondsSinceEpoch;
    final feedbackScore = _artists[key]?.decayedScore(nowMs) ?? 0.0;
    final seededScore = _seededArtistWeights[key] ?? 0.0;
    return feedbackScore + seededScore;
  }

  /// Returns track labels that were dismissed or repeatedly early-skipped.
  List<String> getDislikedTracks({int limit = 20}) {
    final negative = _tracks.values
        .where(
          (rec) => rec.dismissCount > 0 || rec.score <= -2.0 || rec.skipCount >= 2,
        )
        .toList(growable: false)
      ..sort((a, b) => a.score.compareTo(b.score));
    return [for (final rec in negative.take(limit)) rec.displayName];
  }

  /// Returns top genres observed for [bucket].
  List<String> getTopGenresForBucket(
    TimeOfDayBucket bucket, {
    int limit = 5,
  }) {
    final map = _bucketGenres[bucket.label];
    if (map == null || map.isEmpty) return const <String>[];
    final entries = map.entries.toList(growable: false)
      ..sort((a, b) => b.value.compareTo(a.value));
    return [
      for (final entry in entries.take(limit))
        _genres[entry.key]?.displayName ?? entry.key,
    ];
  }

  /// Scores [candidate] using local taste history, time-of-day context,
  /// session genre match, and anti-repetition spacing.
  double scoreCandidate(
    SmartShuffleCandidate candidate, {
    SmartShuffleCandidate? currentTrack,
    List<SmartShuffleCandidate> recentHistory = const <SmartShuffleCandidate>[],
    DateTime? at,
  }) {
    if (isBlacklisted(candidate)) return -10.0;

    final now = at ?? _now();
    final nowMs = now.millisecondsSinceEpoch;
    final bucket = TimeOfDayBucket.fromDateTime(now).label;

    var total = 0.0;

    // 1. Artist affinity + seeded baseline.
    final candidateArtists = _splitArtists(candidate.artist);
    if (candidateArtists.isNotEmpty) {
      var bestArtistScore = -999.0;
      for (final artistKey in candidateArtists) {
        final feedbackScore = _artists[artistKey]?.decayedScore(nowMs) ?? 0.0;
        final seededScore = _seededArtistWeights[artistKey] ?? 0.0;
        final combined = feedbackScore + seededScore;
        if (combined > bestArtistScore) bestArtistScore = combined;
      }
      if (bestArtistScore > -999.0) {
        total += (bestArtistScore / 10.0).clamp(-0.55, 0.50);
      }

      // Time-of-day artist preference boost.
      final bucketMap = _bucketArtists[bucket];
      if (bucketMap != null) {
        var bucketHit = 0.0;
        for (final artistKey in candidateArtists) {
          bucketHit = math.max(bucketHit, bucketMap[artistKey] ?? 0.0);
        }
        total += (bucketHit / 20.0).clamp(0.0, 0.12);
      }
    }

    // 2. Track affinity + explicit ❤️ loved affinity + recent play suppression.
    final songKey = _songKey(candidate.artist, candidate.title);
    final trackRec = _tracks[songKey];
    if (trackRec != null) {
      total += (trackRec.decayedScore(nowMs) / 10.0).clamp(-0.60, 0.30);
      if (trackRec.skipCount > 0 &&
          nowMs - trackRec.updatedAtMs < const Duration(days: 7).inMilliseconds) {
        total -= 0.75;
      }
    } else if (_lovedSongKeys.contains(songKey)) {
      total += 0.22;
    } else {
      // Slight novelty boost for unheard tracks so discovery breathes.
      total += 0.06;
    }
    if (isFavoriteArtist(candidate.artist)) {
      total += 0.14;
    }
    final recentWindowMs = const Duration(hours: 4).inMilliseconds;
    for (final recentItem in _recentHistory) {
      if (nowMs - recentItem.occurredAtMs > recentWindowMs) continue;
      if (_songKey(recentItem.artist, recentItem.title) == songKey) {
        total -= 0.45;
        break;
      }
    }

    // 3. Genre affinity + session genre continuity + time-of-day genre match.
    final candidateGenres = _splitGenres(candidate.genre)
        .map(normalizeLookupText)
        .where((g) => g.isNotEmpty)
        .toSet();
    if (candidateGenres.isNotEmpty) {
      var genreAffinity = 0.0;
      for (final genre in candidateGenres) {
        genreAffinity = math.max(
          genreAffinity,
          _genres[genre]?.decayedScore(nowMs) ?? 0.0,
        );
      }
      total += (genreAffinity / 12.0).clamp(-0.20, 0.22);

      if (currentTrack != null) {
        final seedGenres = _splitGenres(currentTrack.genre)
            .map(normalizeLookupText)
            .where((g) => g.isNotEmpty)
            .toSet();
        if (candidateGenres.intersection(seedGenres).isNotEmpty) {
          total += 0.18;
        }
      }

      final bucketGenres = _bucketGenres[bucket];
      if (bucketGenres != null) {
        var bucketBonus = 0.0;
        for (final genre in candidateGenres) {
          bucketBonus = math.max(bucketBonus, bucketGenres[genre] ?? 0.0);
        }
        total += (bucketBonus / 20.0).clamp(0.0, 0.12);
      }
    }

    // 4. Optional AutoplayPersonalization signal if attached and loaded.
    final snapshot = _autoplayPersonalization?.rankingSnapshot;
    if (snapshot != null) {
      final pref = snapshot.preference(
        AutoplayLearningTrack(
          source: candidate.source,
          title: candidate.title,
          artist: candidate.artist,
          album: candidate.album,
          genre: candidate.genre ?? '',
          duration: candidate.durationMs != null
              ? Duration(milliseconds: candidate.durationMs!)
              : null,
        ),
        previous: currentTrack == null
            ? null
            : AutoplayLearningTrack(
                source: currentTrack.source,
                title: currentTrack.title,
                artist: currentTrack.artist,
                album: currentTrack.album,
                genre: currentTrack.genre ?? '',
              ),
        at: now,
      );
      total += (pref - 0.5) * 0.25;
    }

    // 5. Artist variety / fatigue penalty relative to current track & recent tail
    // (skip current-artist penalty for curated artistTop/album hits so iconic
    // seed-artist hits can surface naturally at the start of a session).
    final isCuratedSeedPool =
        candidate.extra['coOccurrenceSource'] == 'artistTop' ||
        candidate.extra['coOccurrenceSource'] == 'album' ||
        candidate.extra['lovedMatch'] == true;
    if (currentTrack != null && !isCuratedSeedPool) {
      final currentArtists = _splitArtists(currentTrack.artist).toSet();
      if (candidateArtists.any(currentArtists.contains)) {
        total -= 0.35;
      }
    }
    if (recentHistory.isNotEmpty && candidateArtists.isNotEmpty) {
      final recentTail = recentHistory.length > 5
          ? recentHistory.sublist(recentHistory.length - 5)
          : recentHistory;
      for (final item in recentTail) {
        final recentArtists = _splitArtists(item.artist).toSet();
        if (candidateArtists.any(recentArtists.contains)) {
          total -= 0.16;
          break;
        }
      }
    }

    return total;
  }

  /// Clears all persisted taste feedback, blacklists, and seeded baselines.
  Future<void> clear() async {
    await initialize();
    _generation++;
    _persistDebounceTimer?.cancel();
    _persistDebounceTimer = null;
    _pendingPersistCompleter?.complete();
    _pendingPersistCompleter = null;
    _loadFailed = false;
    _artists.clear();
    _tracks.clear();
    _genres.clear();
    _bucketGenres.clear();
    _bucketArtists.clear();
    _seededArtists.clear();
    _seededArtistWeights.clear();
    _seededTopTracks.clear();
    _recentHistory.clear();
    _blacklistedTrackKeys.clear();
    _blacklistedArtists.clear();
    _feedbackPlays = 0;
    _feedbackListeningMs = 0;
    _seededPlays = 0;
    _seededListeningMs = 0;
    _lastSeededAtMs = 0;

    _writeTail = _writeTail.then((_) async {
      try {
        final dir = await _directoryProvider();
        final file = File(p.join(dir.path, _fileName));
        if (await file.exists()) {
          await file.delete();
        }
      } catch (error) {
        _log.w('Could not delete Smart Shuffle taste file: $error');
      }
    });
    await _writeTail;
  }

  static double _scoreDeltaForEvent(TrackFeedbackEvent event) {
    switch (event.kind) {
      case TrackFeedbackKind.completed:
        return 2.0;
      case TrackFeedbackKind.replayed:
        return 3.0;
      case TrackFeedbackKind.endorsed:
        return 3.0;
      case TrackFeedbackKind.played:
        if ((event.completionRatio ?? 0.0) >= 0.7 || event.listenedMs >= 60000) {
          return 1.5;
        }
        return 1.0;
      case TrackFeedbackKind.skipped:
        if (_isEarlySkip(event)) return -3.0;
        if ((event.completionRatio ?? 0.0) < 0.75) return -1.0;
        return 0.0;
      case TrackFeedbackKind.dismissed:
        return -5.0;
    }
  }

  static bool _isEarlySkip(TrackFeedbackEvent event) {
    if (event.kind != TrackFeedbackKind.skipped) return false;
    final ratio = event.completionRatio;
    if (ratio != null && ratio >= 0.75) return false;
    return event.listenedMs < earlySkipThresholdMs;
  }

  void _addBlacklistedTrackKeys({
    required String source,
    required String trackId,
    required String artist,
    required String title,
  }) {
    if (source.trim().isNotEmpty) {
      _blacklistedTrackKeys.add(source.trim());
    }
    if (trackId.trim().isNotEmpty) {
      _blacklistedTrackKeys.add(trackId.trim());
    }
    final songKey = _songKey(artist, title);
    if (songKey != '|') {
      _blacklistedTrackKeys.add(songKey);
    }
    _trimSet(_blacklistedTrackKeys, _maxBlacklisted);
  }

  Future<void> _maybeSeedFromListeningStats({int lookbackDays = 30}) async {
    if (!seedFromListeningStats) return;
    final now = _now();
    final nowMs = now.millisecondsSinceEpoch;
    // Refresh listening statistics seed at most once every 12 hours.
    if (_lastSeededAtMs > 0 && nowMs - _lastSeededAtMs < 12 * 3600 * 1000) {
      return;
    }
    final gen = _generation;
    try {
      final start = now.subtract(Duration(days: math.max(1, lookbackDays)));
      final summary = await _statsLoader(start, now);
      if (gen != _generation) return;
      _seededPlays = summary.plays;
      _seededListeningMs = summary.milliseconds;

      _seededArtists.clear();
      _seededArtistWeights.clear();
      final mergedMs = <String, ({String name, int ms})>{};
      for (final entry in summary.artists.entries) {
        if (entry.value <= 0) continue;
        final key = normalizeLookupText(entry.key);
        if (key.isEmpty) continue;
        final existing = mergedMs[key];
        mergedMs[key] = (
          name: existing?.name ?? entry.key,
          ms: (existing?.ms ?? 0) + entry.value,
        );
      }
      var maxArtistMs = 1;
      for (final item in mergedMs.values) {
        if (item.ms > maxArtistMs) maxArtistMs = item.ms;
      }
      final rankedArtists = mergedMs.entries.toList(growable: false)
        ..sort((a, b) => b.value.ms.compareTo(a.value.ms));
      for (final entry in rankedArtists.take(80)) {
        _seededArtists[entry.key] = entry.value.name;
        // Map top artist listening time to a bounded 0.4..4.0 baseline weight.
        _seededArtistWeights[entry.key] =
            0.4 + 3.6 * (entry.value.ms / maxArtistMs).clamp(0.0, 1.0);
      }

      _seededTopTracks
        ..clear()
        ..addAll([
          for (final total in summary.tracks.take(40))
            if (total.track.title.trim().isNotEmpty)
              total.track.artist.trim().isNotEmpty
                  ? '${total.track.title.trim()} - ${total.track.artist.trim()}'
                  : total.track.title.trim(),
        ]);

      _lastSeededAtMs = nowMs;
      await _persist();
    } catch (error) {
      // ListeningStatisticsStore uses SQLite; ignore when unavailable (e.g. tests).
      _log.d('Skipping ListeningStatisticsStore seed: $error');
    }
  }

  Future<void> _loadFromDisk() async {
    try {
      final dir = await _directoryProvider();
      final file = File(p.join(dir.path, _fileName));
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final map = decoded.cast<String, dynamic>();
      if (map['version'] != _schemaVersion) return;

      _feedbackPlays = (map['plays'] as num?)?.toInt() ?? 0;
      _feedbackListeningMs = (map['listeningMs'] as num?)?.toInt() ?? 0;
      _seededPlays = (map['seededPlays'] as num?)?.toInt() ?? 0;
      _seededListeningMs = (map['seededListeningMs'] as num?)?.toInt() ?? 0;
      _lastSeededAtMs = (map['lastSeededAtMs'] as num?)?.toInt() ?? 0;

      _readAffinityMap(map['artists'], _artists);
      _readAffinityMap(map['tracks'], _tracks);
      _readAffinityMap(map['genres'], _genres);
      _readBucketMap(map['bucketGenres'], _bucketGenres);
      _readBucketMap(map['bucketArtists'], _bucketArtists);

      final seededArt = map['seededArtists'];
      if (seededArt is Map) {
        for (final entry in seededArt.entries) {
          final key = entry.key?.toString() ?? '';
          final val = entry.value?.toString() ?? '';
          if (key.isNotEmpty && val.isNotEmpty) _seededArtists[key] = val;
        }
      }
      final seededWeights = map['seededArtistWeights'];
      if (seededWeights is Map) {
        for (final entry in seededWeights.entries) {
          final key = entry.key?.toString() ?? '';
          final val = (entry.value as num?)?.toDouble();
          if (key.isNotEmpty && val != null && val.isFinite) {
            _seededArtistWeights[key] = val;
          }
        }
      }
      final seededTracks = map['seededTopTracks'];
      if (seededTracks is List) {
        for (final item in seededTracks) {
          final text = item?.toString().trim() ?? '';
          if (text.isNotEmpty) _seededTopTracks.add(text);
        }
      }

      final recent = map['recent'];
      if (recent is List) {
        for (final item in recent) {
          if (item is Map) {
            _recentHistory.add(
              _RecentTrackRecord.fromJson(item.cast<String, dynamic>()),
            );
          }
        }
      }

      _readStringSet(map['blacklistedTracks'], _blacklistedTrackKeys);
      _readStringSet(map['blacklistedArtists'], _blacklistedArtists);
      _loadFailed = false;
    } catch (error) {
      _loadFailed = true;
      _log.w('Could not read Smart Shuffle taste file: $error');
    }
  }

  /// Flushes any debounced taste-profile write immediately.
  Future<void> flush() async {
    _persistDebounceTimer?.cancel();
    _persistDebounceTimer = null;
    if (_pendingPersistCompleter != null) {
      final completer = _pendingPersistCompleter!;
      _pendingPersistCompleter = null;
      await _writeNow();
      completer.complete();
    } else {
      await _writeTail;
    }
  }

  Future<void> _persist({bool immediate = false}) {
    if (_loadFailed) {
      return Future<void>.value();
    }
    if (immediate) {
      _persistDebounceTimer?.cancel();
      _persistDebounceTimer = null;
      final pending = _pendingPersistCompleter;
      _pendingPersistCompleter = null;
      final writeFuture = _writeNow();
      if (pending != null && !pending.isCompleted) {
        writeFuture.then((_) {
          if (!pending.isCompleted) pending.complete();
        });
      }
      return writeFuture;
    }
    final completer = _pendingPersistCompleter ??= Completer<void>();
    _persistDebounceTimer?.cancel();
    _persistDebounceTimer = Timer(_persistDebounceDuration, () async {
      _persistDebounceTimer = null;
      final c = _pendingPersistCompleter;
      _pendingPersistCompleter = null;
      await _writeNow();
      if (c != null && !c.isCompleted) c.complete();
    });
    return completer.future;
  }

  Future<void> _writeNow() {
    if (_loadFailed) {
      return Future<void>.value();
    }
    final payload = jsonEncode(<String, dynamic>{
      'version': _schemaVersion,
      'plays': _feedbackPlays,
      'listeningMs': _feedbackListeningMs,
      'seededPlays': _seededPlays,
      'seededListeningMs': _seededListeningMs,
      'lastSeededAtMs': _lastSeededAtMs,
      'artists': {
        for (final entry in _artists.entries) entry.key: entry.value.toJson(),
      },
      'tracks': {
        for (final entry in _tracks.entries) entry.key: entry.value.toJson(),
      },
      'genres': {
        for (final entry in _genres.entries) entry.key: entry.value.toJson(),
      },
      'bucketGenres': _bucketGenres,
      'bucketArtists': _bucketArtists,
      if (_seededArtists.isNotEmpty) 'seededArtists': _seededArtists,
      if (_seededArtistWeights.isNotEmpty)
        'seededArtistWeights': _seededArtistWeights,
      if (_seededTopTracks.isNotEmpty) 'seededTopTracks': _seededTopTracks,
      'recent': [for (final item in _recentHistory) item.toJson()],
      'blacklistedTracks': _blacklistedTrackKeys.toList(growable: false),
      'blacklistedArtists': _blacklistedArtists.toList(growable: false),
    });

    _writeTail = _writeTail.then((_) async {
      try {
        final dir = await _directoryProvider();
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        final target = File(p.join(dir.path, _fileName));
        final temp = File(p.join(dir.path, '$_fileName.tmp'));
        await temp.writeAsString(payload, flush: true);
        await temp.rename(target.path);
      } catch (error) {
        _log.w('Could not persist Smart Shuffle taste file: $error');
      }
    });
    return _writeTail;
  }

  void _pruneMaps(int nowMs) {
    _pruneAffinityMap(_artists, _maxArtists, nowMs);
    _pruneAffinityMap(_tracks, _maxTracks, nowMs);
    _pruneAffinityMap(_genres, _maxGenres, nowMs);
    _pruneBucketMaps(_bucketGenres, _maxBucketEntries);
    _pruneBucketMaps(_bucketArtists, _maxBucketEntries);
  }

  static void _pruneBucketMaps(
    Map<String, Map<String, double>> buckets,
    int maxEntriesPerBucket,
  ) {
    for (final bucketMap in buckets.values) {
      bucketMap.updateAll((_, value) => value * 0.995);
      bucketMap.removeWhere((_, value) => value < 0.05 || !value.isFinite);
      if (bucketMap.length <= maxEntriesPerBucket) continue;
      final entries = bucketMap.entries.toList(growable: false)
        ..sort((a, b) => a.value.compareTo(b.value));
      final toRemove = bucketMap.length - maxEntriesPerBucket;
      for (var i = 0; i < toRemove; i++) {
        bucketMap.remove(entries[i].key);
      }
    }
  }

  static void _pruneAffinityMap(
    Map<String, _AffinityRecord> map,
    int maxEntries,
    int nowMs,
  ) {
    if (map.length <= maxEntries) return;
    final entries = map.entries.toList(growable: false)
      ..sort(
        (a, b) => a.value
            .decayedScore(nowMs)
            .abs()
            .compareTo(b.value.decayedScore(nowMs).abs()),
      );
    final toRemove = map.length - maxEntries;
    for (var i = 0; i < toRemove; i++) {
      map.remove(entries[i].key);
    }
  }

  static void _trimSet(Set<String> set, int maxEntries) {
    while (set.length > maxEntries) {
      set.remove(set.first);
    }
  }

  static void _readAffinityMap(
    Object? raw,
    Map<String, _AffinityRecord> target,
  ) {
    if (raw is! Map) return;
    for (final entry in raw.entries) {
      final key = entry.key?.toString() ?? '';
      final value = entry.value;
      if (key.isEmpty || value is! Map) continue;
      target[key] = _AffinityRecord.fromJson(value.cast<String, dynamic>());
    }
  }

  static void _readBucketMap(
    Object? raw,
    Map<String, Map<String, double>> target,
  ) {
    if (raw is! Map) return;
    for (final bucketEntry in raw.entries) {
      final bucket = bucketEntry.key?.toString() ?? '';
      final inner = bucketEntry.value;
      if (bucket.isEmpty || inner is! Map) continue;
      final out = <String, double>{};
      for (final entry in inner.entries) {
        final key = entry.key?.toString() ?? '';
        final val = (entry.value as num?)?.toDouble();
        if (key.isNotEmpty && val != null && val.isFinite) {
          out[key] = val;
        }
      }
      if (out.isNotEmpty) target[bucket] = out;
    }
  }

  static void _readStringSet(Object? raw, Set<String> target) {
    if (raw is! List) return;
    for (final item in raw) {
      final text = item?.toString().trim() ?? '';
      if (text.isNotEmpty) target.add(text);
    }
  }

  static List<String> _displayArtists(String rawArtist) {
    final split = splitArtistTagValues(rawArtist);
    if (split.isNotEmpty) return split;
    final trimmed = rawArtist.trim();
    return trimmed.isEmpty ? const <String>[] : <String>[trimmed];
  }

  static List<String> _splitArtists(String rawArtist) => [
    for (final name in _displayArtists(rawArtist))
      if (normalizeLookupText(name) case final key when key.isNotEmpty) key,
  ];

  static final RegExp _genreSplitPattern = RegExp(r'[,;/|]|\s+&\s+');

  static Iterable<String> _splitGenres(String? rawGenre) sync* {
    if (rawGenre == null || rawGenre.trim().isEmpty) return;
    for (final part in rawGenre.split(_genreSplitPattern)) {
      final trimmed = part.trim();
      if (trimmed.isNotEmpty) yield trimmed;
    }
  }

  static String _songKey(String artist, String title) =>
      '${normalizeLookupText(artist)}|${normalizeLookupText(title)}';

  static Future<
    ({List<SmartShuffleCandidate> lovedTracks, List<String> favoriteArtists})
  >
  _defaultLovedCollectionsLoader() async {
    try {
      final db = LibraryCollectionsDatabase.instance;
      final loved = await db.loadLovedTracks(limit: 120);
      final favoriteArtists = await db.loadFavoriteArtistNames(limit: 100);
      return (
        lovedTracks: [
          for (final track in loved)
            if (track.name.trim().isNotEmpty &&
                track.artistName.trim().isNotEmpty)
              SmartShuffleCandidate(
                id: track.id.isNotEmpty
                    ? track.id
                    : '${track.name}|${track.artistName}',
                title: track.name.trim(),
                artist: track.artistName.trim(),
                album: track.albumName.trim(),
                genre: track.genre,
                isrc: track.isrc,
                durationMs: track.duration > 0 ? track.duration * 1000 : null,
                coverUrl: track.coverUrl,
                source: '',
                origin: CandidateOrigin.extension,
                extensionId: track.source?.trim().isNotEmpty == true
                    ? track.source!.trim()
                    : null,
                providerTrackId: track.id,
              ),
        ],
        favoriteArtists: favoriteArtists,
      );
    } catch (_) {
      return (
        lovedTracks: const <SmartShuffleCandidate>[],
        favoriteArtists: const <String>[],
      );
    }
  }
}
