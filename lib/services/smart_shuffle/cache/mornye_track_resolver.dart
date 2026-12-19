import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:mornye/controllers/extension_auth_launcher.dart';
import 'package:mornye/models/download_result.dart';
import 'package:mornye/models/extension.dart';
import 'package:mornye/models/ffmpeg_models.dart';
import 'package:mornye/models/track.dart';
import 'package:mornye/services/download_request_payload.dart';
import 'package:mornye/services/ffmpeg_decryption.dart';
import 'package:mornye/services/history_database.dart';
import 'package:mornye/services/library_database.dart';
import 'package:mornye/services/library_search.dart';
import 'package:mornye/services/network_storage_service.dart';
import 'package:mornye/services/platform_bridge.dart';
import 'package:mornye/services/smart_shuffle/cache/temp_track_cache.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_interfaces.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/utils/artist_utils.dart';
import 'package:mornye/utils/file_access.dart';
import 'package:mornye/utils/int_utils.dart';
import 'package:mornye/utils/logger.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

final AppLogger _log = AppLogger('MornyeTrackResolver');

typedef LibrarySearchFn =
    Future<List<LibrarySearchHit>> Function({
      required String query,
      required LibrarySearchKind kind,
      required bool includeLocal,
      int limit,
      int offset,
    });

typedef LibraryQueuePageFn =
    Future<List<Map<String, dynamic>>> Function(QueueLibraryDbQuery request);

typedef LibraryByIdsFn =
    Future<List<Map<String, dynamic>>> Function(List<String> ids);

typedef HistoryByIdsFn =
    Future<Map<String, Map<String, dynamic>>> Function(Iterable<String> ids);

typedef FileExistsFn = Future<bool> Function(String? path);

typedef NetworkConnectionsFn = Future<List<NetworkConnection>> Function();

typedef NetworkReachableFn = Future<bool> Function(String source);

typedef SearchSubsonicFn =
    Future<List<NetworkEntry>> Function(
      NetworkConnection connection,
      String query,
    );

typedef InstalledExtensionsFn =
    Future<List<Map<String, dynamic>>> Function();

typedef SearchMetadataProvidersFn =
    Future<List<Map<String, dynamic>>> Function(
      String query, {
      int limit,
      bool includeExtensions,
    });

typedef CustomSearchExtensionFn =
    Future<List<Map<String, dynamic>>> Function(
      String extensionId,
      String query, {
      Map<String, dynamic>? options,
      bool cancelPrevious,
    });

typedef RelatedTracksExtensionFn =
    Future<List<Map<String, dynamic>>> Function(
      String extensionId,
      List<Map<String, dynamic>> seeds, {
      int limit,
    });

typedef DownloadByStrategyFn =
    Future<Map<String, dynamic>> Function({
      required DownloadRequestPayload payload,
      bool? useExtensions,
      bool? useFallback,
    });

typedef AcquireDownloadDirFn = Future<String> Function(String path);

typedef ReleaseDownloadDirFn = Future<void> Function(String token);

typedef ClearDownloadProgressFn = Future<void> Function(String itemId);

typedef CancelDownloadFn = Future<void> Function(String itemId);

typedef DecryptStagedDownloadFn =
    Future<String?> Function({
      required String inputPath,
      required DownloadDecryptionDescriptor descriptor,
      bool deleteOriginal,
    });

/// Concrete [MornyeTrackResolverBridge] connecting Smart Shuffle to:
/// 1. Local & downloaded library ([LibraryDatabase] / [HistoryDatabase]),
/// 2. Reachable network storage / Subsonic ([NetworkStorageService]),
/// 3. Installed enabled extensions ([PlatformBridge]) staged into [TempTrackCache]
///    without polluting permanent library or download history.
class MornyeTrackResolver implements MornyeTrackResolverBridge {
  MornyeTrackResolver({
    LibrarySearchFn? searchLibrary,
    LibraryQueuePageFn? getQueueTrackPage,
    LibraryByIdsFn? getLibraryByIds,
    HistoryByIdsFn? getHistoryByIds,
    FileExistsFn? fileExistsChecker,
    NetworkConnectionsFn? getNetworkConnections,
    NetworkReachableFn? isNetworkReachable,
    SearchSubsonicFn? searchSubsonic,
    InstalledExtensionsFn? getInstalledExtensions,
    SearchMetadataProvidersFn? searchMetadataProviders,
    CustomSearchExtensionFn? customSearchExtension,
    RelatedTracksExtensionFn? getExtensionRelatedTracks,
    DownloadByStrategyFn? downloadByStrategy,
    AcquireDownloadDirFn? acquireDownloadDirectory,
    ReleaseDownloadDirFn? releaseDownloadDirectory,
    ClearDownloadProgressFn? clearItemProgress,
    CancelDownloadFn? cancelDownload,
    DecryptStagedDownloadFn? decryptDownload,
    Future<Directory> Function()? temporaryDirectory,
    Future<SharedPreferences> Function()? preferences,
  }) : _searchLibrary = searchLibrary ?? _defaultSearchLibrary,
       _getQueueTrackPage =
           getQueueTrackPage ?? LibraryDatabase.instance.getQueueTrackPage,
       _getLibraryByIds = getLibraryByIds ?? LibraryDatabase.instance.getByIds,
       _getHistoryByIds = getHistoryByIds ?? HistoryDatabase.instance.getByIds,
       _fileExists = fileExistsChecker ?? fileExists,
       _getNetworkConnections =
           getNetworkConnections ?? NetworkStorageService.instance.connections,
       _isNetworkReachable =
           isNetworkReachable ?? NetworkStorageService.instance.reachable,
       _searchSubsonic = searchSubsonic ?? _defaultSearchSubsonic,
       _getInstalledExtensions =
           getInstalledExtensions ?? PlatformBridge.getInstalledExtensions,
       _searchMetadataProviders =
           searchMetadataProviders ??
           PlatformBridge.searchTracksWithMetadataProviders,
       _customSearchExtension =
           customSearchExtension ?? PlatformBridge.customSearchWithExtension,
       _getExtensionRelatedTracks =
           getExtensionRelatedTracks ??
           PlatformBridge.getExtensionRelatedTracks,
       _downloadByStrategy =
           downloadByStrategy ?? PlatformBridge.downloadByStrategy,
       _acquireDownloadDirectory =
           acquireDownloadDirectory ?? PlatformBridge.acquireDownloadDirectory,
       _releaseDownloadDirectory =
           releaseDownloadDirectory ?? PlatformBridge.releaseDownloadDirectory,
       _clearItemProgress =
           clearItemProgress ?? PlatformBridge.clearItemProgress,
       _cancelDownload = cancelDownload ?? PlatformBridge.cancelDownload,
       _decryptDownload = decryptDownload ?? _defaultDecryptDownload,
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
       _preferences = preferences ?? SharedPreferences.getInstance;

  static final MornyeTrackResolver instance = MornyeTrackResolver();

  static const Duration _remoteTimeout = Duration(seconds: 12);
  static const Duration _playNowAttemptTimeout = Duration(seconds: 12);
  static const Duration _downloadTimeout = Duration(seconds: 45);
  static const Set<String> _directAudioExtensions = <String>{
    '.flac',
    '.mp3',
    '.m4a',
    '.mp4',
    '.aac',
    '.ogg',
    '.opus',
    '.wav',
    '.aiff',
    '.alac',
  };

  final LibrarySearchFn _searchLibrary;
  final LibraryQueuePageFn _getQueueTrackPage;
  final LibraryByIdsFn _getLibraryByIds;
  final HistoryByIdsFn _getHistoryByIds;
  final FileExistsFn _fileExists;
  final NetworkConnectionsFn _getNetworkConnections;
  final NetworkReachableFn _isNetworkReachable;
  final SearchSubsonicFn _searchSubsonic;
  final InstalledExtensionsFn _getInstalledExtensions;
  final SearchMetadataProvidersFn _searchMetadataProviders;
  final CustomSearchExtensionFn _customSearchExtension;
  final RelatedTracksExtensionFn _getExtensionRelatedTracks;
  final DownloadByStrategyFn _downloadByStrategy;
  final AcquireDownloadDirFn _acquireDownloadDirectory;
  final ReleaseDownloadDirFn _releaseDownloadDirectory;
  final ClearDownloadProgressFn _clearItemProgress;
  final CancelDownloadFn _cancelDownload;
  final DecryptStagedDownloadFn _decryptDownload;
  final Future<Directory> Function() _temporaryDirectory;

  final Map<String, Future<String?>> _inFlightResolutions =
      <String, Future<String?>>{};
  final Map<String, Future<void>> _inFlightPrefetches =
      <String, Future<void>>{};
  final Set<String> _backgroundActiveItemIds = <String>{};
  int _backgroundGeneration = 0;
  final Set<String> _verificationMutedExtensions = <String>{};
  final Set<String> _searchMutedExtensions = <String>{};
  final Map<String, DateTime> _searchCooldownUntil = <String, DateTime>{};
  final Map<String, ({int durationMs, DateTime succeededAt})>
  _fastProviderStats = <String, ({int durationMs, DateTime succeededAt})>{};
  final Map<String, ({int count, DateTime lastFailedAt})> _providerFailures =
      <String, ({int count, DateTime lastFailedAt})>{};
  final Map<String, ({String extensionId, String quality})>
  _cachedAttemptByPath = <String, ({String extensionId, String quality})>{};
  String? _lastVerificationRequiredExtension;
  int _attemptSerial = 0;

  /// Notifies listeners whenever [verificationBlockedExtensions] changes.
  final ValueNotifier<List<String>> verificationBlockedNotifier =
      ValueNotifier<List<String>>(const <String>[]);

  static const String _verificationMutedPrefsKey =
      'smart_shuffle_verification_muted_v1';
  static const String _searchMutedPrefsKey =
      'smart_shuffle_search_muted_v1';
  static const Duration _fastProviderTtl = Duration(minutes: 45);
  static const Duration _searchErrorCooldown = Duration(minutes: 2);

  void _notifyVerificationBlocked() {
    verificationBlockedNotifier.value = List<String>.unmodifiable(
      _verificationMutedExtensions,
    );
  }

  bool _isSearchCoolingDown(String extensionId) {
    final until = _searchCooldownUntil[extensionId];
    if (until == null) return false;
    if (DateTime.now().isAfter(until)) {
      _searchCooldownUntil.remove(extensionId);
      return false;
    }
    return true;
  }

  final Future<SharedPreferences> Function() _preferences;
  Future<void>? _mutedLoadFuture;

  Future<void> _ensureMutedLoaded() => _mutedLoadFuture ??= _loadMutedState();

  /// Loads persisted verification/search-muted extension IDs once.
  Future<void> ensureMutedLoaded() => _ensureMutedLoaded();

  Future<void> _loadMutedState() async {
    try {
      final prefs = await _preferences();
      final verifiedMuted =
          prefs.getStringList(_verificationMutedPrefsKey) ?? const <String>[];
      final searchMuted =
          prefs.getStringList(_searchMutedPrefsKey) ?? const <String>[];
      _verificationMutedExtensions.addAll(
        verifiedMuted.map((e) => e.trim()).where((e) => e.isNotEmpty),
      );
      _searchMutedExtensions.addAll(
        searchMuted.map((e) => e.trim()).where((e) => e.isNotEmpty),
      );
      _notifyVerificationBlocked();
    } catch (_) {
      // Ignore when SharedPreferences isn't available (e.g. standalone unit tests).
    }
  }

  Future<void> _persistMutedState() async {
    try {
      final prefs = await _preferences();
      await prefs.setStringList(
        _verificationMutedPrefsKey,
        _verificationMutedExtensions.toList(growable: false),
      );
      await prefs.setStringList(
        _searchMutedPrefsKey,
        _searchMutedExtensions.toList(growable: false),
      );
    } catch (_) {}
  }

  /// Marks the provider/quality attempt that produced [path] as unplayable so
  /// backup providers take priority and returns `'extensionId|quality'`.
  String? markAttemptUnplayable(String path) {
    final entry = _cachedAttemptByPath.remove(path);
    if (entry == null) return null;
    _fastProviderStats.remove(entry.extensionId);
    final prev = _providerFailures[entry.extensionId];
    _providerFailures[entry.extensionId] = (
      count: (prev?.count ?? 0) + 2,
      lastFailedAt: DateTime.now(),
    );
    return '${entry.extensionId}|${entry.quality}';
  }

  /// Extension IDs muted for this session after returning
  /// `verification_required`.
  List<String> get verificationBlockedExtensions =>
      List<String>.unmodifiable(_verificationMutedExtensions);

  /// Returns and clears the most recent extension ID that failed with
  /// `verification_required`, if any.
  String? consumeLastVerificationRequiredExtension() {
    final extId = _lastVerificationRequiredExtension;
    _lastVerificationRequiredExtension = null;
    return extId;
  }

  @override
  void cancelBackgroundDownloads() {
    _backgroundGeneration++;
    final ids = _backgroundActiveItemIds.toList(growable: false);
    for (final id in ids) {
      unawaited(_cancelDownload(id).catchError((_) {}));
    }
  }

  /// Clears persisted and session verification muting for [extensionId] after
  /// the user completes signed-session verification.
  void clearVerificationCooldown(String extensionId) {
    final normalized = extensionId.trim();
    if (normalized.isEmpty) return;
    final removedVer = _verificationMutedExtensions.remove(normalized);
    final removedSearch = _searchMutedExtensions.remove(normalized);
    _searchCooldownUntil.remove(normalized);
    if (_lastVerificationRequiredExtension == normalized) {
      _lastVerificationRequiredExtension = null;
    }
    if (removedVer) {
      _notifyVerificationBlocked();
    }
    if (removedVer || removedSearch) {
      unawaited(_persistMutedState());
    }
  }

  static bool _isVerificationError(Object error) {
    final msg = error.toString().toLowerCase();
    return isExtensionVerificationRequired(error.toString()) ||
        msg.contains('verification_required') ||
        msg.contains('verify_required') ||
        msg.contains('verification required');
  }

  static bool _isTransientAuthOrForbiddenError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('403') ||
        msg.contains('401') ||
        msg.contains('unauthorized') ||
        msg.contains('forbidden');
  }

  /// Returns true ONLY for real provider/network/timeout/5xx/rate-limit errors
  /// that justify degrading a provider in subsequent attempts — NOT for
  /// ordinary "track not found" / "no match" errors on obscure songs.
  static bool _isProviderDegradingError({
    required String errorType,
    required String reason,
  }) {
    final type = errorType.trim().toLowerCase();
    final msg = reason.trim().toLowerCase();

    if (type == 'not_found' ||
        type == 'no_match' ||
        type == 'unavailable' ||
        type == 'track_unavailable') {
      return false;
    }
    if (msg.contains('not found') ||
        msg.contains('not_found') ||
        msg.contains('no match') ||
        msg.contains('no confident') ||
        msg.contains('no playable') ||
        msg.contains('no results') ||
        msg.contains('could not find') ||
        msg.contains('track unavailable') ||
        msg.contains('region') ||
        msg.contains('geo')) {
      return false;
    }
    if (type == 'network' ||
        type == 'timeout' ||
        type == 'rate_limit' ||
        type == 'rate_limited' ||
        type == 'server' ||
        type == 'server_error') {
      return true;
    }
    return msg.contains('timeout') ||
        msg.contains('timed out') ||
        msg.contains('dns error') ||
        msg.contains('connection') ||
        msg.contains('socket') ||
        msg.contains('rate limit') ||
        msg.contains('429') ||
        msg.contains('500') ||
        msg.contains('502') ||
        msg.contains('503') ||
        msg.contains('504') ||
        msg.contains('bad gateway') ||
        msg.contains('service unavailable');
  }

  static Future<List<LibrarySearchHit>> _defaultSearchLibrary({
    required String query,
    required LibrarySearchKind kind,
    required bool includeLocal,
    int limit = 40,
    int offset = 0,
  }) {
    return LibraryDatabase.instance.searchLibrary(
      query: query,
      kind: kind,
      includeLocal: includeLocal,
      limit: limit,
      offset: offset,
    );
  }

  static Future<List<NetworkEntry>> _defaultSearchSubsonic(
    NetworkConnection connection,
    String query,
  ) {
    return NetworkStorageService.instance.searchSubsonic(connection, query);
  }

  static Future<String?> _defaultDecryptDownload({
    required String inputPath,
    required DownloadDecryptionDescriptor descriptor,
    bool deleteOriginal = true,
  }) {
    return FFmpegDecryption.decrypt(
      inputPath: inputPath,
      descriptor: descriptor,
      deleteOriginal: deleteOriginal,
    );
  }

  @override
  Future<List<SmartShuffleCandidate>> queryLocalLibrary({
    String? query,
    String? artist,
    String? genre,
    int limit = 40,
    int offset = 0,
  }) async {
    if (limit <= 0) return const <SmartShuffleCandidate>[];

    final trimmedQuery = query?.trim() ?? '';
    final trimmedArtist = artist?.trim() ?? '';
    final trimmedGenre = genre?.trim() ?? '';

    try {
      if (trimmedQuery.isNotEmpty && trimmedGenre.isEmpty) {
        return await _queryViaSearchLibrary(
          query: trimmedQuery,
          artistFilter: trimmedArtist,
          limit: limit,
          offset: offset,
        );
      }
      return await _queryViaQueueStore(
        query: trimmedQuery,
        artist: trimmedArtist,
        genre: trimmedGenre,
        limit: limit,
        offset: offset,
      );
    } catch (error) {
      _log.w('Local library query failed: $error');
      return const <SmartShuffleCandidate>[];
    }
  }

  Future<List<SmartShuffleCandidate>> _queryViaSearchLibrary({
    required String query,
    required String artistFilter,
    required int limit,
    required int offset,
  }) async {
    final hits = await _searchLibrary(
      query: query,
      kind: LibrarySearchKind.songs,
      includeLocal: true,
      limit: limit,
      offset: offset,
    );
    if (hits.isEmpty) return const <SmartShuffleCandidate>[];

    final localIds = <String>[
      for (final hit in hits)
        if (hit.source == 'local') hit.id,
    ];
    final downloadedIds = <String>[
      for (final hit in hits)
        if (hit.source == 'downloaded') hit.id,
    ];

    final localRows = <String, Map<String, dynamic>>{};
    final historyRows = <String, Map<String, dynamic>>{};
    try {
      if (localIds.isNotEmpty) {
        for (final row in await _getLibraryByIds(localIds)) {
          final id = row['id']?.toString() ?? '';
          if (id.isNotEmpty) localRows[id] = row;
        }
      }
      if (downloadedIds.isNotEmpty) {
        historyRows.addAll(await _getHistoryByIds(downloadedIds));
      }
    } catch (error) {
      _log.d('Library row hydration skipped: $error');
    }

    final results = <SmartShuffleCandidate>[];
    final normalizedArtistFilter = _normalizeText(artistFilter);
    for (final hit in hits) {
      final path = hit.samplePath.trim();
      if (path.isEmpty || path.startsWith('network://')) continue;
      if (!await _fileExists(path)) continue;

      final isDownloaded = hit.source == 'downloaded';
      final row = isDownloaded ? historyRows[hit.id] : localRows[hit.id];
      final resolvedArtist =
          (row?['artistName']?.toString() ?? '').trim().isNotEmpty
          ? row!['artistName'].toString().trim()
          : hit.artist;
      if (normalizedArtistFilter.isNotEmpty &&
          !_normalizeText(resolvedArtist).contains(normalizedArtistFilter)) {
        continue;
      }

      final durationSec = (row?['duration'] as num?)?.toInt() ?? 0;
      results.add(
        SmartShuffleCandidate(
          id: hit.id,
          title: (row?['trackName']?.toString() ?? '').trim().isNotEmpty
              ? row!['trackName'].toString().trim()
              : hit.title,
          artist: resolvedArtist,
          album: row?['albumName']?.toString() ?? '',
          genre: _nonEmptyOrNull(row?['genre']?.toString()),
          isrc: _nonEmptyOrNull(row?['isrc']?.toString()),
          durationMs: durationSec > 0 ? durationSec * 1000 : null,
          coverUrl: _nonEmptyOrNull(
            row?['coverPath']?.toString() ??
                row?['coverUrl']?.toString() ??
                hit.cover,
          ),
          source: path,
          origin: isDownloaded
              ? CandidateOrigin.downloadHistory
              : CandidateOrigin.localLibrary,
          cachedLocalPath: path,
        ),
      );
    }
    return results;
  }

  Future<List<SmartShuffleCandidate>> _queryViaQueueStore({
    required String query,
    required String artist,
    required String genre,
    required int limit,
    required int offset,
  }) async {
    final rows = await _getQueueTrackPage(
      QueueLibraryDbQuery(
        searchQuery: query.isEmpty ? null : query,
        creditedArtist: artist.isEmpty ? null : artist,
        genreTags: genre.isEmpty ? null : <String>[genre.toLowerCase()],
        limit: limit,
        offset: offset,
        includeLocal: true,
        excludeNetwork: true,
      ),
    );
    final results = <SmartShuffleCandidate>[];
    for (final row in rows) {
      final sourceKind = row['source']?.toString() ?? '';
      final rawItem = row['item'];
      if (rawItem is! Map) continue;
      final item = rawItem.cast<String, dynamic>();
      final filePath = item['filePath']?.toString().trim() ?? '';
      if (filePath.isEmpty || filePath.startsWith('network://')) continue;
      if (!await _fileExists(filePath)) continue;

      final durationSec = (item['duration'] as num?)?.toInt() ?? 0;
      final isDownloaded = sourceKind == 'downloaded';
      results.add(
        SmartShuffleCandidate(
          id: item['id']?.toString() ?? filePath,
          title: item['trackName']?.toString() ?? '',
          artist: item['artistName']?.toString() ?? '',
          album: item['albumName']?.toString() ?? '',
          genre: _nonEmptyOrNull(item['genre']?.toString()),
          isrc: _nonEmptyOrNull(item['isrc']?.toString()),
          durationMs: durationSec > 0 ? durationSec * 1000 : null,
          coverUrl: _nonEmptyOrNull(
            item['coverPath']?.toString() ?? item['coverUrl']?.toString(),
          ),
          source: filePath,
          origin: isDownloaded
              ? CandidateOrigin.downloadHistory
              : CandidateOrigin.localLibrary,
          cachedLocalPath: filePath,
        ),
      );
    }
    return results;
  }

  @override
  Future<List<SmartShuffleCandidate>> queryNetworkServers({
    required String query,
    int limit = 25,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];

    final results = <SmartShuffleCandidate>[];
    final seenKeys = <String>{};

    // 1. Live Subsonic server search across active/reachable connections.
    try {
      final connections = await _getNetworkConnections();
      for (final connection in connections) {
        if (results.length >= limit) break;
        if (connection.protocol != NetworkProtocol.subsonic) continue;
        final rootSource = NetworkStorageService.source(connection.id, '');
        if (!await _isNetworkReachable(rootSource)) continue;

        try {
          final entries = await _searchSubsonic(
            connection,
            trimmed,
          ).timeout(_remoteTimeout);
          for (final entry in entries) {
            if (results.length >= limit) break;
            final song = entry.song;
            if (!entry.audio || song == null) continue;
            final networkSource = NetworkStorageService.source(
              connection.id,
              entry.path,
            );
            if (!seenKeys.add(networkSource)) continue;

            final durationMs = extractDurationMs(song.data);
            final genre = _nonEmptyOrNull(song.metadata['genre']?.toString());
            final isrc = _nonEmptyOrNull(song.metadata['isrc']?.toString());
            final coverPath = song.coverPath;
            results.add(
              SmartShuffleCandidate(
                id: 'subsonic:${connection.id}:${song.id}',
                title: song.title,
                artist: song.artist,
                album: song.album,
                genre: genre,
                isrc: isrc,
                durationMs: durationMs > 0 ? durationMs : null,
                coverUrl: coverPath != null
                    ? NetworkStorageService.source(connection.id, coverPath)
                    : null,
                source: networkSource,
                origin: CandidateOrigin.networkServer,
                providerTrackId: song.id,
                extra: <String, dynamic>{
                  'connectionId': connection.id,
                  'protocol': connection.protocol.name,
                  if (entry.size != null) 'sizeBytes': entry.size,
                },
              ),
            );
          }
        } catch (error) {
          _log.w('Subsonic search failed on ${connection.id}: $error');
        }
      }
    } catch (error) {
      _log.w('Failed to query network connections: $error');
    }

    // 2. Scanned network:// tracks (SMB/WebDAV/HTTP/Subsonic) in LibraryDatabase.
    if (results.length < limit) {
      try {
        final hits = await _searchLibrary(
          query: trimmed,
          kind: LibrarySearchKind.songs,
          includeLocal: true,
          limit: limit,
          offset: 0,
        );
        for (final hit in hits) {
          if (results.length >= limit) break;
          final path = hit.samplePath.trim();
          if (!path.startsWith('network://')) continue;
          if (!seenKeys.add(path)) continue;
          if (!await _isNetworkReachable(path)) continue;
          results.add(
            SmartShuffleCandidate(
              id: hit.id,
              title: hit.title,
              artist: hit.artist,
              coverUrl: _nonEmptyOrNull(hit.cover),
              source: path,
              origin: CandidateOrigin.networkServer,
            ),
          );
        }
      } catch (error) {
        _log.d('Network library search fallback failed: $error');
      }
    }

    return results;
  }

  @override
  Future<List<SmartShuffleCandidate>> searchExtensions({
    required String query,
    int limit = 20,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];

    await _ensureMutedLoaded();
    final enabledExtensions = await _loadEnabledExtensions();
    if (enabledExtensions.isEmpty) return const <SmartShuffleCandidate>[];

    final results = <SmartShuffleCandidate>[];
    final seen = <String>{};

    void appendRawMaps(
      List<Map<String, dynamic>> rawMaps, {
      String? defaultExtId,
    }) {
      for (final raw in rawMaps) {
        if (results.length >= limit) break;
        final candidate = _candidateFromBackendMap(
          raw,
          defaultExtensionId: defaultExtId,
        );
        if (candidate == null) continue;
        final dedupKey = _candidateDedupKey(candidate);
        if (!seen.add(dedupKey)) continue;
        results.add(candidate);
      }
    }

    try {
      final metadataHits = await _searchMetadataProviders(
        trimmed,
        limit: limit,
        includeExtensions: true,
      ).timeout(_remoteTimeout);
      appendRawMaps(metadataHits);
    } catch (error) {
      _log.w('Metadata provider search failed: $error');
    }

    if (results.length < limit) {
      final customSearchExts = enabledExtensions
          .where(
            (ext) =>
                ext.hasCustomSearch &&
                !_verificationMutedExtensions.contains(ext.id) &&
                !_searchMutedExtensions.contains(ext.id) &&
                !_isSearchCoolingDown(ext.id),
          )
          .toList(growable: false);
      if (customSearchExts.isNotEmpty) {
        final perExt = await Future.wait(
          customSearchExts.map((ext) async {
            final filter = ext.searchBehavior?.filterIdForKind('track');
            try {
              final hits = await _customSearchExtension(
                ext.id,
                trimmed,
                options: <String, dynamic>{
                  'limit': limit,
                  'filter': ?filter,
                },
                cancelPrevious: false,
              ).timeout(_remoteTimeout);
              return (extId: ext.id, hits: hits);
            } catch (error) {
              if (_isVerificationError(error)) {
                final addedVer = _verificationMutedExtensions.add(ext.id);
                if (addedVer) {
                  _notifyVerificationBlocked();
                  unawaited(_persistMutedState());
                }
                _log.d('Verification required for search extension (${ext.id}): $error');
              } else if (_isTransientAuthOrForbiddenError(error)) {
                _searchCooldownUntil[ext.id] = DateTime.now().add(
                  _searchErrorCooldown,
                );
                _log.d('Cooling down search extension (${ext.id}) after 401/403: $error');
              } else {
                _log.w('Custom extension search failed (${ext.id}): $error');
              }
              return (extId: ext.id, hits: const <Map<String, dynamic>>[]);
            }
          }),
        );
        for (final batch in perExt) {
          if (results.length >= limit) break;
          appendRawMaps(batch.hits, defaultExtId: batch.extId);
        }
      }
    }

    return results;
  }

  @override
  Future<List<SmartShuffleCandidate>> getRelatedFromExtensions({
    required List<SmartShuffleCandidate> seeds,
    int limit = 25,
  }) async {
    if (seeds.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];

    await _ensureMutedLoaded();
    final enabledExtensions = await _loadEnabledExtensions();
    final relatedExtensions = enabledExtensions
        .where(
          (ext) =>
              ext.hasRelatedTracks &&
              !_verificationMutedExtensions.contains(ext.id) &&
              !_searchMutedExtensions.contains(ext.id) &&
              !_isSearchCoolingDown(ext.id),
        )
        .toList(growable: false);
    if (relatedExtensions.isEmpty) return const <SmartShuffleCandidate>[];

    final seedMaps = seeds
        .take(5)
        .map(
          (seed) => <String, dynamic>{
            'id': (seed.providerTrackId?.isNotEmpty == true)
                ? seed.providerTrackId
                : seed.id,
            'name': seed.title,
            'artists': seed.artist,
            'album_name': seed.album,
            if (seed.isrc != null && seed.isrc!.isNotEmpty) 'isrc': seed.isrc,
            if (seed.durationMs != null && seed.durationMs! > 0)
              'duration_ms': seed.durationMs,
            if ((seed.extensionId ?? '').isNotEmpty)
              'provider_id': seed.extensionId,
          },
        )
        .toList(growable: false);

    final seedDedupKeys = <String>{
      for (final seed in seeds) _candidateDedupKey(seed),
    };
    final results = <SmartShuffleCandidate>[];
    final seen = <String>{...seedDedupKeys};

    for (final ext in relatedExtensions) {
      if (results.length >= limit) break;
      try {
        final rawTracks = await _getExtensionRelatedTracks(
          ext.id,
          seedMaps,
          limit: limit,
        ).timeout(_remoteTimeout);
        for (final raw in rawTracks) {
          if (results.length >= limit) break;
          final candidate = _candidateFromBackendMap(
            raw,
            defaultExtensionId: ext.id,
          );
          if (candidate == null) continue;
          if (!seen.add(_candidateDedupKey(candidate))) continue;
          results.add(candidate);
        }
      } catch (error) {
        if (_isVerificationError(error)) {
          final addedVer = _verificationMutedExtensions.add(ext.id);
          if (addedVer) {
            _notifyVerificationBlocked();
            unawaited(_persistMutedState());
          }
          _log.d('Verification required for related extension (${ext.id}): $error');
        } else if (_isTransientAuthOrForbiddenError(error)) {
          _searchCooldownUntil[ext.id] = DateTime.now().add(
            _searchErrorCooldown,
          );
          _log.d('Cooling down related extension (${ext.id}) after 401/403: $error');
        } else {
          _log.w('getExtensionRelatedTracks failed (${ext.id}): $error');
        }
      }
    }

    return results;
  }

  @override
  Future<String?> resolvePlayableSource({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
    bool raceFastest = false,
    bool preferCompressedFallback = false,
    Set<String> excludedAttemptKeys = const <String>{},
    bool Function()? isCancelled,
  }) async {
    final unifiedKey = SmartShuffleCandidate.normalizedSongKey(
      title: candidate.title,
      artist: candidate.artist,
    );
    final key = unifiedKey.isNotEmpty ? unifiedKey : candidate.trackKey;
    final canCoalesce =
        !raceFastest &&
        isCancelled == null &&
        excludedAttemptKeys.isEmpty &&
        !preferCompressedFallback;
    if (canCoalesce) {
      final inFlight =
          _inFlightResolutions[key] ?? _inFlightResolutions[candidate.trackKey];
      if (inFlight != null) return inFlight;
    }

    final future = _resolvePlayableSourceInternal(
      candidate: candidate,
      cache: cache,
      config: config,
      raceFastest: raceFastest,
      preferCompressedFallback: preferCompressedFallback,
      excludedAttemptKeys: excludedAttemptKeys,
      isCancelled: isCancelled,
    );
    if (!canCoalesce) {
      return future;
    }
    _inFlightResolutions[key] = future;
    if (candidate.trackKey.isNotEmpty && candidate.trackKey != key) {
      _inFlightResolutions[candidate.trackKey] = future;
    }
    try {
      return await future;
    } finally {
      if (identical(_inFlightResolutions[key], future)) {
        _inFlightResolutions.remove(key);
      }
      if (identical(_inFlightResolutions[candidate.trackKey], future)) {
        _inFlightResolutions.remove(candidate.trackKey);
      }
    }
  }

  @override
  Future<void> prefetchCandidate({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
  }) async {
    final unifiedKey = SmartShuffleCandidate.normalizedSongKey(
      title: candidate.title,
      artist: candidate.artist,
    );
    final key = unifiedKey.isNotEmpty ? unifiedKey : candidate.trackKey;
    final existing =
        _inFlightPrefetches[key] ?? _inFlightPrefetches[candidate.trackKey];
    if (existing != null) return existing;

    final future = () async {
      try {
        await resolvePlayableSource(
          candidate: candidate,
          cache: cache,
          config: config,
        );
      } catch (error) {
        _log.w('Prefetch failed for ${candidate.title}: $error');
      }
    }();
    _inFlightPrefetches[key] = future;
    if (candidate.trackKey.isNotEmpty && candidate.trackKey != key) {
      _inFlightPrefetches[candidate.trackKey] = future;
    }
    try {
      await future;
    } finally {
      if (identical(_inFlightPrefetches[key], future)) {
        _inFlightPrefetches.remove(key);
      }
      if (identical(_inFlightPrefetches[candidate.trackKey], future)) {
        _inFlightPrefetches.remove(candidate.trackKey);
      }
    }
  }

  Future<String?> _resolvePlayableSourceInternal({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
    bool raceFastest = false,
    bool preferCompressedFallback = false,
    Set<String> excludedAttemptKeys = const <String>{},
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() == true) return null;
    // 0. Existing verified local file path on candidate.
    final cachedLocal = candidate.cachedLocalPath?.trim() ?? '';
    if (cachedLocal.isNotEmpty &&
        !cachedLocal.startsWith('network://') &&
        await _fileExists(cachedLocal)) {
      return cachedLocal;
    }
    if ((candidate.origin == CandidateOrigin.localLibrary ||
            candidate.origin == CandidateOrigin.downloadHistory) &&
        candidate.source.isNotEmpty &&
        !candidate.source.startsWith('network://') &&
        await _fileExists(candidate.source)) {
      return candidate.source;
    }

    // 1. Existing rolling temp cache hit (check unified normalized key & trackKey).
    final unifiedKey = SmartShuffleCandidate.normalizedSongKey(
      title: candidate.title,
      artist: candidate.artist,
    );
    final cacheKeysToTry = <String>[
      if (unifiedKey.isNotEmpty) unifiedKey,
      if (candidate.trackKey.isNotEmpty && candidate.trackKey != unifiedKey)
        candidate.trackKey,
      if (candidate.id.isNotEmpty &&
          candidate.id != candidate.trackKey &&
          candidate.id != unifiedKey &&
          (candidate.id.contains(':') || candidate.id.contains('|')))
        candidate.id,
    ];
    for (final cacheKey in cacheKeysToTry) {
      final hit = await cache.getCachedPath(cacheKey);
      if (hit == null) continue;
      if (await TempTrackCache.isValidPlayableAudioFile(File(hit))) {
        SmartShuffleDebugLog.instance.log(
          'Resolver',
          'Temp-cache HIT for "${candidate.title}" -> ${p.basename(hit)}',
        );
        return hit;
      }
      await cache.remove(cacheKey);
    }

    // 2. Check LibraryDatabase (local scanned + download history) first.
    final cleanedQueryArtist = _stripCvParentheticals(candidate.artist);
    final searchQuery = '${candidate.title} $cleanedQueryArtist'.trim();
    if (searchQuery.isNotEmpty) {
      final localHits = await queryLocalLibrary(query: searchQuery, limit: 12);
      final bestLocal = _bestMatch(candidate, localHits);
      if (bestLocal != null) {
        final path = bestLocal.cachedLocalPath ?? bestLocal.source;
        if (path.isNotEmpty && await _fileExists(path)) {
          SmartShuffleDebugLog.instance.log(
            'Resolver',
            'Library HIT for "${candidate.title}" -> ${p.basename(path)}',
          );
          return path;
        }
      }
    }

    // 3. Check NetworkStorageService / Subsonic if online & reachable.
    if (await _isDeviceOffline()) {
      SmartShuffleDebugLog.instance.log(
        'Resolver',
        'Offline mode - skipping remote lookup for "${candidate.title}"',
      );
      return null;
    }

    if (candidate.source.startsWith('network://')) {
      try {
        if (await _isNetworkReachable(candidate.source)) {
          return await cache.cacheTrack(
            trackKey: candidate.trackKey,
            sourcePathOrUrl: candidate.source,
            fileExtension: _extractExtension(candidate.source),
          );
        }
      } catch (error) {
        _log.w('Network source cache failed (${candidate.source}): $error');
      }
    } else if (config.allowRemoteDiscovery && searchQuery.isNotEmpty) {
      final netHits = await queryNetworkServers(query: searchQuery, limit: 12);
      final bestNet = _bestMatch(candidate, netHits);
      if (bestNet != null) {
        try {
          final existingNetCache = await cache.getCachedPath(bestNet.source);
          if (existingNetCache != null) return existingNetCache;
          if (await _isNetworkReachable(bestNet.source)) {
            return await cache.cacheTrack(
              trackKey: candidate.trackKey,
              sourcePathOrUrl: bestNet.source,
              fileExtension: _extractExtension(bestNet.source),
            );
          }
        } catch (error) {
          _log.w('Network server match cache failed (${bestNet.source}): $error');
        }
      }
    }

    // 4. Remote extensions (search + downloadByStrategy into staging -> cache).
    if (!config.allowRemoteDiscovery) return null;

    if (_isDirectAudioUrl(candidate.source) &&
        candidate.extra['is_preview'] != true) {
      try {
        return await cache.cacheTrack(
          trackKey: candidate.trackKey,
          sourcePathOrUrl: candidate.source,
          fileExtension: _extractExtension(candidate.source),
        );
      } catch (error) {
        _log.w('Direct audio URL cache failed (${candidate.source}): $error');
      }
    }

    return _resolveViaExtensions(
      candidate: candidate,
      cache: cache,
      config: config,
      searchQuery: searchQuery,
      raceFastest: raceFastest,
      preferCompressedFallback: preferCompressedFallback,
      excludedAttemptKeys: excludedAttemptKeys,
      isCancelled: isCancelled,
    );
  }

  Future<bool> _isDeviceOffline() async {
    try {
      final results = await Connectivity().checkConnectivity().timeout(
        const Duration(seconds: 2),
      );
      final looksOffline =
          results.isNotEmpty &&
          results.every((r) => r == ConnectivityResult.none);
      if (!looksOffline) return false;
      // Double-check with a fast DNS lookup before aborting remote lookups,
      // because Android Connectivity() can briefly flicker none during Wi-Fi/5G handoffs.
      try {
        final lookup = await InternetAddress.lookup(
          'api.deezer.com',
        ).timeout(const Duration(milliseconds: 900));
        return lookup.isEmpty;
      } catch (_) {
        return true;
      }
    } catch (_) {
      return false;
    }
  }

  Future<String> _resolvePreferredQuality(SmartShuffleConfig config) async {
    try {
      final results = await Connectivity().checkConnectivity().timeout(
        const Duration(seconds: 2),
      );
      if (results.contains(ConnectivityResult.wifi) ||
          results.contains(ConnectivityResult.ethernet)) {
        return config.wifiQuality;
      }
      if (results.contains(ConnectivityResult.mobile)) {
        return config.mobileQuality;
      }
    } catch (_) {}
    return config.wifiQuality;
  }

  Future<String?> _resolveViaExtensions({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
    required String searchQuery,
    bool raceFastest = false,
    bool preferCompressedFallback = false,
    Set<String> excludedAttemptKeys = const <String>{},
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() == true) return null;
    await _ensureMutedLoaded();
    final enabledExtensions = await _loadEnabledExtensions();
    final downloadExtensions = enabledExtensions
        .where((ext) => ext.enabled && ext.hasDownloadProvider)
        .toList(growable: false);
    if (downloadExtensions.isEmpty) {
      return null;
    }

    var resolved = candidate;
    final candidateExtId = candidate.extensionId?.trim() ?? '';
    final hasKnownProviderTrack =
        candidateExtId.isNotEmpty &&
        enabledExtensions.any((ext) => ext.id == candidateExtId) &&
        ((candidate.providerTrackId?.isNotEmpty == true) ||
            (candidate.isrc?.isNotEmpty == true));

    if (!hasKnownProviderTrack && searchQuery.isNotEmpty) {
      final extHits = await searchExtensions(query: searchQuery, limit: 12);
      if (isCancelled?.call() == true) return null;
      var matched = _bestMatch(candidate, extHits);
      final shouldTryTitleOnly =
          candidate.title.trim().isNotEmpty &&
          (candidate.extra['aiSuggested'] == true ||
              SmartShuffleCandidate.isMashupOrEditTitle(candidate.title) ||
              _hasNonAsciiOrCvCredit(candidate.title, candidate.artist));
      if (matched == null && shouldTryTitleOnly) {
        final titleHits = await searchExtensions(
          query: candidate.title.trim(),
          limit: 10,
        );
        if (isCancelled?.call() == true) return null;
        matched = _bestMatch(candidate, titleHits);
      }
      if (matched == null) {
        SmartShuffleDebugLog.instance.log(
          'Resolver',
          'Rejected search mismatch for "${candidate.title}" - ${candidate.artist}',
        );
        return null;
      }
      resolved = matched.copyWith(
        id: candidate.id,
        source: candidate.source,
        isrc: matched.isrc ?? candidate.isrc,
        durationMs: matched.durationMs ?? candidate.durationMs,
        coverUrl: matched.coverUrl ?? candidate.coverUrl,
        extra: <String, dynamic>{...candidate.extra, ...matched.extra},
      );
    }

    final preferredId = config.preferredProvider.trim();
    final ignoredVerificationSet = config.ignoredVerificationExtensions.toSet();
    final resolvedExtId = resolved.extensionId?.trim() ?? '';
    final priorityOrder = await _loadProviderPriority();
    final now = DateTime.now();
    final orderedExtensions = List<Extension>.of(downloadExtensions)
      ..sort((a, b) {
        int rank(Extension ext) {
          if (preferredId.isNotEmpty && ext.id == preferredId) return -2000;
          if (_verificationMutedExtensions.contains(ext.id) ||
              ignoredVerificationSet.contains(ext.id)) {
            return 10000;
          }
          final fast = _fastProviderStats[ext.id];
          if (fast != null &&
              now.difference(fast.succeededAt) <= _fastProviderTtl) {
            return -800 + (fast.durationMs ~/ 40).clamp(0, 500);
          }
          if (resolvedExtId.isNotEmpty && ext.id == resolvedExtId) return -300;
          final failures = _providerFailures[ext.id];
          if (failures != null &&
              failures.count >= 2 &&
              now.difference(failures.lastFailedAt) <=
                  const Duration(minutes: 15)) {
            return 1500 + failures.count * 200;
          }
          final idx = priorityOrder.indexOf(ext.id);
          return idx >= 0 ? idx : 500;
        }

        return rank(a).compareTo(rank(b));
      });

    final desiredQuality = preferCompressedFallback
        ? SmartShuffleConfig.defaultMobileQuality
        : await _resolvePreferredQuality(config);
    final attemptPlan = _buildAttemptPlan(
      extensions: orderedExtensions,
      desiredQuality: desiredQuality,
    );
    if (attemptPlan.isEmpty) return null;

    final filteredEligibleAttempts = [
      for (final attempt in attemptPlan)
        if (((!_verificationMutedExtensions.contains(attempt.extension.id) &&
                    !ignoredVerificationSet.contains(attempt.extension.id)) ||
                preferredId == attempt.extension.id) &&
            !excludedAttemptKeys.contains(
              '${attempt.extension.id}|${attempt.quality}',
            ))
          attempt,
    ];
    if (filteredEligibleAttempts.isEmpty) return null;
    final nonDegradedAttempts = [
      for (final attempt in filteredEligibleAttempts)
        if (preferredId == attempt.extension.id ||
            (_providerFailures[attempt.extension.id]?.count ?? 0) < 4 ||
            now.difference(_providerFailures[attempt.extension.id]!.lastFailedAt) >
                const Duration(minutes: 3))
          attempt,
    ];
    final degradedAttempts = [
      for (final attempt in filteredEligibleAttempts)
        if (!nonDegradedAttempts.contains(attempt)) attempt,
    ];
    // Try healthy providers first, then still fall back to degraded ones so
    // unpopular songs are never starved onto only SoundCloud/Jellyfin.
    final eligibleAttempts = <({Extension extension, String quality})>[
      ...nonDegradedAttempts,
      ...degradedAttempts,
    ];

    final stagingRoot = await _resolveStagingDirectory(cache);
    final sourceProvider =
        (resolvedExtId.isNotEmpty &&
            enabledExtensions.any((ext) => ext.id == resolvedExtId))
        ? resolvedExtId
        : '';
    final deezerId =
        _nonEmptyOrNull(resolved.extra['deezer_id']?.toString()) ??
        (resolved.id.startsWith('deezer:')
            ? resolved.id.substring('deezer:'.length)
            : '');
    final rawMatchedId =
        _nonEmptyOrNull(resolved.extra['raw_id']?.toString()) ?? '';
    final spotifyId =
        _nonEmptyOrNull(resolved.extra['spotify_id']?.toString()) ??
        (!rawMatchedId.startsWith('qobuz:') &&
                !rawMatchedId.startsWith('tidal:') &&
                !rawMatchedId.startsWith('deezer:')
            ? rawMatchedId
            : '');
    final knownExtensionIds = orderedExtensions
        .map((e) => e.id)
        .toList(growable: false);
    final blockedThisResolve = <String>{};
    final penalizedProvidersThisResolve = <String>{};
    if (raceFastest) {
      _lastVerificationRequiredExtension = null;
      cancelBackgroundDownloads();
    }
    final bgGeneration = _backgroundGeneration;

    void recordProviderFailure(
      String extensionId, {
      required String errorType,
      required String reason,
      int delta = 1,
    }) {
      if (!_isProviderDegradingError(errorType: errorType, reason: reason)) {
        return;
      }
      // Cap at most +1 degradation entry per (extension, track) resolution so
      // multiple quality tiers on the same song don't fast-trip cooldowns.
      if (!penalizedProvidersThisResolve.add(extensionId)) return;
      final prevFailures = _providerFailures[extensionId];
      _providerFailures[extensionId] = (
        count: (prevFailures?.count ?? 0) + delta,
        lastFailedAt: DateTime.now(),
      );
    }

    Future<String?> runAttempt(
      ({Extension extension, String quality}) attempt, {
      required Duration timeout,
      required bool Function() isSuperseded,
      required bool Function() tryClaimCommit,
      required void Function(String itemId) onStart,
      required void Function(String itemId) onEnd,
    }) async {
      final downloadService = attempt.extension.id;
      if (isSuperseded() ||
          blockedThisResolve.contains(downloadService) ||
          (_verificationMutedExtensions.contains(downloadService) &&
              preferredId != downloadService)) {
        return null;
      }
      final attemptId = ++_attemptSerial;
      final attemptDir = Directory(
        p.join(
          stagingRoot.path,
          'attempt_${DateTime.now().microsecondsSinceEpoch}_$attemptId',
        ),
      );
      final itemId =
          'smart_shuffle_${DateTime.now().microsecondsSinceEpoch}_$attemptId';
      var dirScopeToken = '';
      if (!raceFastest) {
        _backgroundActiveItemIds.add(itemId);
      }
      onStart(itemId);

      try {
        await attemptDir.create(recursive: true);
        dirScopeToken = await _acquireDownloadDirectory(attemptDir.path);
        if (isSuperseded() ||
            (!raceFastest && bgGeneration != _backgroundGeneration)) {
          return null;
        }

        final providerTrackId =
            (resolvedExtId == downloadService &&
                (resolved.providerTrackId?.isNotEmpty == true))
            ? resolved.providerTrackId!
            : '';

        final payload = DownloadRequestPayload(
          isrc: resolved.isrc ?? '',
          service: downloadService,
          downloadProvider: downloadService,
          providerTrackId: providerTrackId,
          spotifyId: spotifyId,
          deezerId: deezerId,
          tidalId: resolved.extra['tidal_id']?.toString() ?? '',
          qobuzId: resolved.extra['qobuz_id']?.toString() ?? '',
          trackName: resolved.title,
          artistName: resolved.artist,
          albumName: resolved.album,
          albumArtist:
              _nonEmptyOrNull(resolved.extra['album_artist']?.toString()) ??
              resolved.artist,
          coverUrl: resolved.coverUrl ?? '',
          outputDir: attemptDir.path,
          filenameFormat: 'smart_shuffle_track',
          quality: attempt.quality,
          embedMetadata: false,
          embedLyrics: false,
          embedReplayGain: false,
          durationMs: resolved.durationMs ?? 0,
          source: sourceProvider == downloadService ? sourceProvider : '',
          genre: resolved.genre ?? '',
          itemId: itemId,
          storageMode: 'app',
          useExtensions: true,
          useFallback: false,
        );

        final attemptStartedAt = DateTime.now();
        late final Map<String, dynamic> rawResult;
        try {
          rawResult = await _downloadByStrategy(
            payload: payload,
            useExtensions: true,
            useFallback: false,
          ).timeout(timeout);
        } on TimeoutException {
          unawaited(_cancelDownload(itemId).catchError((_) {}));
          recordProviderFailure(
            downloadService,
            errorType: 'timeout',
            reason: 'download timed out',
          );
          rethrow;
        }
        if (isSuperseded()) return null;

        final result = DownloadResult.fromMap(rawResult);
        final rawFilePath = result.filePath?.trim() ?? '';
        if (!result.success || rawFilePath.isEmpty) {
          final errorType = rawResult['error_type']?.toString().trim() ?? '';
          final reason =
              (rawResult['error'] ??
                      rawResult['message'] ??
                      rawResult['error_type'] ??
                      'unknown error')
                  .toString()
                  .trim();
          if (errorType == 'verification_required' ||
              isExtensionVerificationRequired(reason)) {
            final blockedExtId =
                extensionIdFromVerificationError(reason, knownExtensionIds) ??
                downloadService;
            blockedThisResolve.add(blockedExtId);
            if (_verificationMutedExtensions.add(blockedExtId)) {
              _notifyVerificationBlocked();
              unawaited(_persistMutedState());
            }
            _lastVerificationRequiredExtension = blockedExtId;
          }
          recordProviderFailure(
            downloadService,
            errorType: errorType,
            reason: reason,
          );
          SmartShuffleDebugLog.instance.log(
            'Resolver',
            'Failed $downloadService/${attempt.quality} for "${candidate.title}": $reason',
          );
          return null;
        }
        if (_verificationMutedExtensions.remove(downloadService)) {
          _notifyVerificationBlocked();
          unawaited(_persistMutedState());
        }
        _providerFailures.remove(downloadService);
        if (_lastVerificationRequiredExtension == downloadService) {
          _lastVerificationRequiredExtension = null;
        }
        _fastProviderStats[downloadService] = (
          durationMs: DateTime.now().difference(attemptStartedAt).inMilliseconds,
          succeededAt: DateTime.now(),
        );

        var stagedPath = rawFilePath.startsWith('EXISTS:')
            ? rawFilePath.substring('EXISTS:'.length).trim()
            : rawFilePath;
        if (stagedPath.isEmpty || isSuperseded()) return null;

        // Validate staged path is a regular non-symlink file canonically inside
        // this attempt's staging directory before decryption or cache commit.
        final isStagedSafe =
            await TempTrackCache.isRegularFileWithin(
              stagedPath,
              attemptDir.path,
            ) ||
            await TempTrackCache.isRegularFileWithin(
              stagedPath,
              stagingRoot.path,
            );
        if (!isStagedSafe) {
          SmartShuffleDebugLog.instance.log(
            'Resolver',
            'Rejected unsafe staged path outside staging root on $downloadService/${attempt.quality}',
          );
          return null;
        }

        final decryption = result.decryption;
        if (decryption != null) {
          final decrypted = await _decryptDownload(
            inputPath: stagedPath,
            descriptor: decryption,
            deleteOriginal: true,
          );
          if (decrypted == null || decrypted.trim().isEmpty || isSuperseded()) {
            return null;
          }
          final isDecryptedSafe =
              await TempTrackCache.isRegularFileWithin(
                decrypted,
                attemptDir.path,
              ) ||
              await TempTrackCache.isRegularFileWithin(
                decrypted,
                stagingRoot.path,
              );
          if (!isDecryptedSafe) {
            SmartShuffleDebugLog.instance.log(
              'Resolver',
              'Rejected unsafe decrypted path outside staging root on $downloadService/${attempt.quality}',
            );
            return null;
          }
          stagedPath = decrypted;
        }

        if (_isUnsupportedCodecOutput(
              rawResult['format']?.toString(),
              stagedPath,
              requestedQuality: attempt.quality,
            ) ||
            !await TempTrackCache.isValidPlayableAudioFile(File(stagedPath))) {
          SmartShuffleDebugLog.instance.log(
            'Resolver',
            'Rejected invalid/unsupported codec output on $downloadService/${attempt.quality} for "${candidate.title}"',
          );
          return null;
        }
        if (isSuperseded() || !tryClaimCommit()) return null;

        final cachedPath = cache is TempTrackCache
            ? await cache.registerTempFile(
                trackKey: candidate.trackKey,
                tempFilePath: stagedPath,
                allowedRoot: stagingRoot.path,
              )
            : await cache.registerTempFile(
                trackKey: candidate.trackKey,
                tempFilePath: stagedPath,
              );
        if (_cachedAttemptByPath.length >= 128) {
          _cachedAttemptByPath.remove(_cachedAttemptByPath.keys.first);
        }
        _cachedAttemptByPath[cachedPath] = (
          extensionId: downloadService,
          quality: attempt.quality,
        );
        SmartShuffleDebugLog.instance.log(
          'Resolver',
          'Fresh download cached "${candidate.title}" via $downloadService/${attempt.quality} -> ${p.basename(cachedPath)}',
        );
        return cachedPath;
      } catch (error) {
        _log.w(
          'Attempt $downloadService/${attempt.quality} failed (${candidate.title}): $error',
        );
        return null;
      } finally {
        _backgroundActiveItemIds.remove(itemId);
        onEnd(itemId);
        try {
          await _clearItemProgress(itemId);
        } catch (_) {}
        if (dirScopeToken.isNotEmpty) {
          try {
            await _releaseDownloadDirectory(dirScopeToken);
          } catch (_) {}
        }
        try {
          if (await attemptDir.exists()) {
            await attemptDir.delete(recursive: true);
          }
        } catch (_) {}
      }
    }

    final racedAttemptKeys = <String>{};
    if (raceFastest && eligibleAttempts.length > 1) {
      // Pick first attempt of up to 3 distinct eligible providers (skipping
      // unverified lossless defaults when Auto mode has faster providers ready).
      final raceBatch = <({Extension extension, String quality})>[];
      final seenExts = <String>{};
      for (final attempt in eligibleAttempts) {
        if (seenExts.add(attempt.extension.id)) {
          raceBatch.add(attempt);
          racedAttemptKeys.add('${attempt.extension.id}|${attempt.quality}');
          if (raceBatch.length >= 3) break;
        }
      }

      if (raceBatch.length >= 2) {
        final completer = Completer<String?>();
        final activeItemIds = <String>{};
        var remaining = raceBatch.length;
        var winnerClaimed = false;

        void cancelOtherDownloads(String? keepItemId) {
          for (final id in activeItemIds.toList(growable: false)) {
            if (id != keepItemId) {
              unawaited(_cancelDownload(id).catchError((_) {}));
            }
          }
        }

        for (final attempt in raceBatch) {
          unawaited(() async {
            var myItemId = '';
            var myWonCommit = false;
            final path = await runAttempt(
              attempt,
              timeout: _playNowAttemptTimeout,
              isSuperseded: () =>
                  completer.isCompleted ||
                  (winnerClaimed && !myWonCommit) ||
                  (isCancelled?.call() == true),
              tryClaimCommit: () {
                if (winnerClaimed ||
                    completer.isCompleted ||
                    isCancelled?.call() == true) {
                  return false;
                }
                winnerClaimed = true;
                myWonCommit = true;
                cancelOtherDownloads(myItemId);
                return true;
              },
              onStart: (id) {
                myItemId = id;
                activeItemIds.add(id);
                if (winnerClaimed || isCancelled?.call() == true) {
                  cancelOtherDownloads(null);
                }
              },
              onEnd: activeItemIds.remove,
            );
            remaining--;
            if (path != null && !completer.isCompleted) {
              completer.complete(path);
              cancelOtherDownloads(myItemId);
            } else {
              // If the winner failed during registerTempFile, release the claim
              // so another racing attempt can commit cleanly.
              if (myWonCommit && path == null) {
                winnerClaimed = false;
              }
              if (remaining <= 0 && !completer.isCompleted) {
                completer.complete(null);
              }
            }
          }());
        }

        final raceResult = await completer.future;
        if (raceResult != null) return raceResult;
        if (isCancelled?.call() == true) {
          cancelOtherDownloads(null);
          return null;
        }
      }
    }

    final remainingTimeout = raceFastest
        ? _playNowAttemptTimeout
        : _downloadTimeout;
    for (final attempt in eligibleAttempts.take(orderedExtensions.length + 2)) {
      if (isCancelled?.call() == true ||
          (!raceFastest && bgGeneration != _backgroundGeneration)) {
        return null;
      }
      if (racedAttemptKeys.contains('${attempt.extension.id}|${attempt.quality}')) {
        continue;
      }
      var activeId = '';
      final cachedPath = await runAttempt(
        attempt,
        timeout: remainingTimeout,
        isSuperseded: () =>
            isCancelled?.call() == true ||
            (!raceFastest && bgGeneration != _backgroundGeneration),
        tryClaimCommit: () =>
            !(isCancelled?.call() == true ||
                (!raceFastest && bgGeneration != _backgroundGeneration)),
        onStart: (id) => activeId = id,
        onEnd: (_) {},
      );
      if ((isCancelled?.call() == true ||
              (!raceFastest && bgGeneration != _backgroundGeneration)) &&
          activeId.isNotEmpty) {
        unawaited(_cancelDownload(activeId).catchError((_) {}));
      }
      if (cachedPath != null) return cachedPath;
    }

    SmartShuffleDebugLog.instance.log(
      'Resolver',
      'All provider/quality fallbacks exhausted for "${candidate.title}"',
    );
    return null;
  }

  Future<List<String>> _loadProviderPriority() async {
    try {
      final prefs = await _preferences();
      final raw = prefs.getString('provider_priority');
      if (raw == null || raw.isEmpty) return const <String>[];
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return [
          for (final item in decoded)
            if (item != null && item.toString().trim().isNotEmpty)
              item.toString().trim(),
        ];
      }
    } catch (_) {}
    return const <String>[];
  }

  static List<({Extension extension, String quality})> _buildAttemptPlan({
    required List<Extension> extensions,
    required String desiredQuality,
  }) {
    const losslessLadder = <String>[
      'HI_RES_LOSSLESS',
      'HI_RES',
      'LOSSLESS',
      'FLAC',
      'ALAC_LOSSLESS',
      'ALAC',
      'BEST',
      'OPUS_320',
      'OPUS_256',
      'OPUS_160',
      'OPUS',
      'MP3_320',
      'M4A_320',
      'M4A_256',
      'AAC_320',
      'HIGH',
      'OPUS_128',
    ];
    const compressedLadder = <String>[
      'OPUS_320',
      'OPUS_256',
      'OPUS_160',
      'OPUS',
      'MP3_320',
      'M4A_320',
      'M4A_256',
      'AAC_320',
      'HIGH',
      'MP3_128',
      'OPUS_128',
      'STANDARD',
      'LOSSLESS',
      'FLAC',
      'BEST',
    ];

    final normalizedDesired = desiredQuality.trim().toUpperCase();
    final isCompressedTarget =
        normalizedDesired.contains('OPUS') ||
        normalizedDesired.contains('MP3') ||
        normalizedDesired.contains('AAC') ||
        normalizedDesired.contains('M4A');
    final baseLadder = isCompressedTarget ? compressedLadder : losslessLadder;
    final qualityOrder = <String>[
      if (normalizedDesired.isNotEmpty) normalizedDesired,
      for (final tier in baseLadder)
        if (tier != normalizedDesired) tier,
    ];

    final perExtension = <({Extension ext, List<String> qualities})>[];
    for (final ext in extensions) {
      final supported = ext.qualityOptions
          .map((q) => q.id.trim().toUpperCase())
          .where((id) => id.isNotEmpty && !_isDolbyQualityId(id))
          .toList(growable: false);
      final matched = supported.isEmpty
          ? <String>[
              if (normalizedDesired.isNotEmpty) normalizedDesired else 'LOSSLESS',
              if (normalizedDesired != 'OPUS_320') 'OPUS_320',
            ]
          : <String>[
              for (final q in qualityOrder)
                if (supported.contains(q)) q,
              for (final fallback in supported)
                if (!qualityOrder.contains(fallback)) fallback,
            ];
      if (matched.isNotEmpty) {
        perExtension.add((ext: ext, qualities: matched));
      }
    }

    // Provider-first pass: try the best matching quality on every enabled
    // provider before retrying secondary compressed tiers.
    final plan = <({Extension extension, String quality})>[];
    final seen = <String>{};
    for (var tierIndex = 0; tierIndex < 2; tierIndex++) {
      for (final entry in perExtension) {
        if (tierIndex >= entry.qualities.length) continue;
        final q = entry.qualities[tierIndex];
        final key = '${entry.ext.id}|$q';
        if (seen.add(key)) {
          plan.add((extension: entry.ext, quality: q));
        }
      }
    }
    return plan;
  }

  static bool _isDolbyQualityId(String id) {
    final upper = id.toUpperCase();
    return upper.contains('DOLBY') ||
        upper.contains('ATMOS') ||
        upper.contains('EAC3') ||
        upper.contains('AC3');
  }

  static bool _isUnsupportedCodecOutput(
    String? format,
    String filePath, {
    required String requestedQuality,
  }) {
    if (_isDolbyQualityId(requestedQuality)) return false;
    final hint = '${format ?? ''} $filePath'.toLowerCase();
    return hint.contains('eac3') ||
        hint.contains('ec-3') ||
        hint.contains('ac-3') ||
        hint.contains('ac3') ||
        hint.contains('atmos');
  }

  Future<Directory> _resolveStagingDirectory(
    TempTrackCacheInterface cache,
  ) async {
    if (cache is TempTrackCache) {
      return cache.stagingDirectory();
    }
    final base = await _temporaryDirectory();
    final staging = Directory(
      p.join(base.path, 'smart_shuffle_cache', 'staging'),
    );
    if (!await staging.exists()) {
      await staging.create(recursive: true);
    }
    return staging;
  }

  Future<List<Extension>> _loadEnabledExtensions() async {
    try {
      final rawList = await _getInstalledExtensions();
      return <Extension>[
        for (final raw in rawList)
          if (Extension.fromJson(raw) case final ext when ext.enabled) ext,
      ];
    } catch (error) {
      _log.w('Failed to load installed extensions: $error');
      return const <Extension>[];
    }
  }

  SmartShuffleCandidate? _candidateFromBackendMap(
    Map<String, dynamic> raw, {
    String? defaultExtensionId,
  }) {
    final track = Track.fromBackendMap(raw, source: defaultExtensionId);
    if (track.isCollection || track.name.trim().isEmpty) {
      return null;
    }
    final extId =
        _nonEmptyOrNull(raw['source']?.toString()) ??
        _nonEmptyOrNull(raw['provider_id']?.toString()) ??
        _nonEmptyOrNull(track.source) ??
        _nonEmptyOrNull(defaultExtensionId);
    final rawId = track.id.trim();
    final providerTrackId = _extractProviderTrackId(raw, rawId, extId);
    final directUrl =
        _nonEmptyOrNull(raw['stream_url']?.toString()) ??
        _nonEmptyOrNull(raw['url']?.toString());
    final canonicalSource =
        (directUrl != null && _isDirectAudioUrl(directUrl))
        ? directUrl
        : 'extension://${extId ?? 'provider'}/${rawId.isNotEmpty ? rawId : providerTrackId}';
    final durationMs = extractDurationMs(raw);

    return SmartShuffleCandidate(
      id: rawId.isNotEmpty ? rawId : canonicalSource,
      title: track.name.trim(),
      artist: track.artistName.trim(),
      album: track.albumName.trim(),
      genre: _nonEmptyOrNull(track.genre),
      isrc: _nonEmptyOrNull(track.isrc),
      durationMs: durationMs > 0 ? durationMs : null,
      coverUrl: _nonEmptyOrNull(track.coverUrl),
      source: canonicalSource,
      origin: CandidateOrigin.extension,
      extensionId: extId,
      providerTrackId: _nonEmptyOrNull(providerTrackId),
      extra: <String, dynamic>{
        if (rawId.isNotEmpty) 'raw_id': rawId,
        if (raw['spotify_id'] != null) 'spotify_id': raw['spotify_id'],
        if (raw['deezer_id'] != null) 'deezer_id': raw['deezer_id'],
        if (raw['tidal_id'] != null) 'tidal_id': raw['tidal_id'],
        if (raw['qobuz_id'] != null) 'qobuz_id': raw['qobuz_id'],
        if (track.albumArtist != null && track.albumArtist!.isNotEmpty)
          'album_artist': track.albumArtist,
      },
    );
  }

  static String _extractProviderTrackId(
    Map<String, dynamic> raw,
    String rawId,
    String? extensionId,
  ) {
    final explicit = raw['provider_track_id']?.toString().trim() ?? '';
    if (explicit.isNotEmpty) return explicit;
    if (extensionId != null && extensionId.isNotEmpty) {
      final prefix = '${extensionId.toLowerCase()}:';
      if (rawId.toLowerCase().startsWith(prefix)) {
        return rawId.substring(prefix.length);
      }
    }
    return rawId;
  }

  SmartShuffleCandidate? _bestMatch(
    SmartShuffleCandidate target,
    List<SmartShuffleCandidate> candidates,
  ) {
    SmartShuffleCandidate? best;
    var bestScore = 0;

    final targetIsrc = target.isrc?.trim().toUpperCase() ?? '';
    final targetTitle = _normalizeText(target.title);
    final targetTitleCore = _normalizeText(_stripBracketSuffix(target.title));
    final targetTitleHead = _normalizeText(_stripSubtitleSuffix(target.title));
    final strippedTargetArtist = _stripCvParentheticals(target.artist);
    final targetArtist = _normalizePrimaryArtist(strippedTargetArtist);
    final targetCvNames = _extractCvNames(target.artist)
        .map(_normalizeText)
        .where((n) => n.isNotEmpty)
        .toSet();
    final allowDistinctiveTitleMatch =
        (target.extra['aiSuggested'] == true ||
            SmartShuffleCandidate.isMashupOrEditTitle(target.title)) &&
        targetTitleCore.split(' ').where((w) => w.isNotEmpty).length >= 2 &&
        targetTitleCore.length >= 12;

    for (final item in candidates) {
      var score = 0;
      final itemTitle = _normalizeText(item.title);
      final itemTitleCore = _normalizeText(_stripBracketSuffix(item.title));
      final itemTitleHead = _normalizeText(_stripSubtitleSuffix(item.title));
      final strippedItemArtist = _stripCvParentheticals(item.artist);
      final itemPrimaryArtist = _normalizePrimaryArtist(strippedItemArtist);
      final itemCvNames = _extractCvNames(item.artist)
          .map(_normalizeText)
          .where((n) => n.isNotEmpty)
          .toSet();

      final titleExact = targetTitle.isNotEmpty && itemTitle == targetTitle;
      final titleCoreExact =
          targetTitleCore.isNotEmpty && itemTitleCore == targetTitleCore;
      final titleHeadMatch =
          targetTitleHead.length >= 4 &&
          itemTitleHead.isNotEmpty &&
          itemTitleHead == targetTitleHead;

      final itemArtists = <String>{
        ...splitArtistTagValues(strippedItemArtist)
            .map(_normalizeText)
            .where((a) => a.isNotEmpty),
        ...itemCvNames,
      };
      final targetArtists = <String>{
        ...splitArtistTagValues(strippedTargetArtist)
            .map(_normalizeText)
            .where((a) => a.isNotEmpty),
        ...targetCvNames,
      };
      final exactCreditOverlap = targetArtists.any(itemArtists.contains);
      final cvOverlap =
          targetCvNames.any(itemArtists.contains) ||
          itemCvNames.any(targetArtists.contains);
      final artistTypoMatch =
          exactCreditOverlap ||
          cvOverlap ||
          itemPrimaryArtist == targetArtist ||
          _isCloseArtistTypo(itemPrimaryArtist, targetArtist);
      final artistMatches =
          targetArtist.isEmpty ||
          artistTypoMatch ||
          (targetArtist.length >= 4 && itemPrimaryArtist.contains(targetArtist)) ||
          (itemPrimaryArtist.length >= 4 &&
              targetArtist.contains(itemPrimaryArtist));

      final itemIsrc = item.isrc?.trim().toUpperCase() ?? '';
      if (targetIsrc.isNotEmpty &&
          itemIsrc.isNotEmpty &&
          targetIsrc == itemIsrc &&
          (titleExact || titleCoreExact || artistMatches)) {
        score = 1000;
      } else {
        if (!titleExact && !titleCoreExact && !(titleHeadMatch && artistMatches)) {
          continue;
        }
        if (artistMatches) {
          score = titleExact
              ? 100
              : titleCoreExact
              ? 80
              : 75;
          if (targetArtist.isNotEmpty &&
              (itemPrimaryArtist == targetArtist ||
                  exactCreditOverlap ||
                  cvOverlap)) {
            score += 20;
          }
        } else if (allowDistinctiveTitleMatch &&
            (titleExact || titleCoreExact)) {
          score = titleExact ? 74 : 70;
        } else {
          continue;
        }
      }

      if (target.durationMs != null &&
          target.durationMs! > 0 &&
          item.durationMs != null &&
          item.durationMs! > 0) {
        final diffMs = (target.durationMs! - item.durationMs!).abs();
        if (diffMs > 25000 && score < 1000) {
          continue;
        } else if (diffMs <= 3000) {
          score += 10;
        }
      }

      if (score >= 70 && score > bestScore) {
        bestScore = score;
        best = item;
      }
    }
    return best;
  }

  static String _candidateDedupKey(SmartShuffleCandidate candidate) {
    final isrc = candidate.isrc?.trim().toUpperCase() ?? '';
    if (isrc.isNotEmpty) return 'isrc:$isrc';
    return 'ta:${_normalizeText(candidate.title)}|${_normalizePrimaryArtist(candidate.artist)}';
  }

  static String _normalizeText(String value) {
    return value
        .replaceAll(
          RegExp(r'[\u2010\u2011\u2012\u2013\u2014\u2015\u2212\uFE58\uFE63\uFF0D]'),
          '-',
        )
        .toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  static final RegExp _cvParentheticalPattern = RegExp(
    r'\s*[\(\（\[]\s*(?:CV|C\.V\.?|声優)\s*[:：\.．]?\s*([^\)\）\]]+)[\)\）\]]',
    caseSensitive: false,
  );
  static final RegExp _nonAsciiPattern = RegExp(r'[^\x00-\x7F]');

  static String _stripCvParentheticals(String artist) {
    final stripped = artist.replaceAll(_cvParentheticalPattern, '').trim();
    return stripped.isNotEmpty ? stripped : artist.trim();
  }

  static List<String> _extractCvNames(String artist) {
    final names = <String>[];
    for (final match in _cvParentheticalPattern.allMatches(artist)) {
      final raw = match.group(1)?.trim() ?? '';
      if (raw.isEmpty) continue;
      for (final part in splitArtistTagValues(raw)) {
        final trimmed = part.trim();
        if (trimmed.isNotEmpty) names.add(trimmed);
      }
    }
    return names;
  }

  static bool _hasNonAsciiOrCvCredit(String title, String artist) {
    return _nonAsciiPattern.hasMatch(title) ||
        _nonAsciiPattern.hasMatch(artist) ||
        _cvParentheticalPattern.hasMatch(artist);
  }

  static String _stripBracketSuffix(String raw) {
    return raw.replaceAll(RegExp(r'\s*[\(\[（【].*?[\)\]）】]'), '').trim();
  }

  static String _stripSubtitleSuffix(String raw) {
    final base = _stripBracketSuffix(raw);
    return base
        .split(RegExp(r'\s*(?:~|～|—|–| - )\s*'))
        .first
        .trim();
  }

  static bool _isCloseArtistTypo(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    if (a == b) return true;
    final minLen = a.length < b.length ? a.length : b.length;
    final maxLen = a.length > b.length ? a.length : b.length;
    if (minLen < 4) return false;
    final maxAllowed = minLen >= 8 ? 2 : 1;
    if (maxLen - minLen > maxAllowed) return false;

    var prev = List<int>.generate(b.length + 1, (j) => j);
    for (var i = 1; i <= a.length; i++) {
      final curr = List<int>.filled(b.length + 1, 0);
      curr[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        var best = prev[j] + 1;
        if (curr[j - 1] + 1 < best) best = curr[j - 1] + 1;
        if (prev[j - 1] + cost < best) best = prev[j - 1] + cost;
        curr[j] = best;
      }
      prev = curr;
    }
    return prev[b.length] <= maxAllowed;
  }

  static String _normalizePrimaryArtist(String artist) {
    final stripped = _stripCvParentheticals(artist);
    final primary = stripped
        .split(RegExp(r'\s*(?:,|;|&| feat\.? | ft\.? | x )\s*', caseSensitive: false))
        .first;
    return _normalizeText(primary);
  }

  static String? _nonEmptyOrNull(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static bool _isDirectAudioUrl(String source) {
    final uri = Uri.tryParse(source);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    final host = uri.host.toLowerCase();
    if (host.contains('cdns-preview') || uri.path.contains('/preview/')) {
      return false;
    }
    final ext = _extractExtension(source);
    return ext != null && _directAudioExtensions.contains(ext);
  }

  static String? _extractExtension(String pathOrUrl) {
    final parsed = Uri.tryParse(pathOrUrl);
    final last = parsed != null && parsed.pathSegments.isNotEmpty
        ? parsed.pathSegments.last
        : p.basename(pathOrUrl);
    final dot = last.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= last.length) return null;
    final suffix = last.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,10}$').hasMatch(suffix) ? '.$suffix' : null;
  }
}
