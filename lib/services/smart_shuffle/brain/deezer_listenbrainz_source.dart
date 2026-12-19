import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:http/http.dart' as http;
import 'package:mornye/constants/app_info.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/sqlite_helpers.dart' show normalizeLookupText;
import 'package:mornye/utils/artist_utils.dart' show splitArtistTagValues;
import 'package:mornye/utils/logger.dart';

final AppLogger _log = AppLogger('DeezerListenBrainzSource');

/// Similar artist hit returned by Deezer or ListenBrainz.
class SimilarArtistResult {
  const SimilarArtistResult({
    required this.name,
    required this.score,
    this.deezerId,
    this.mbid,
    this.pictureUrl,
  });

  final String name;
  final double score;
  final String? deezerId;
  final String? mbid;
  final String? pictureUrl;
}

class _CacheEntry<T> {
  const _CacheEntry(this.expiresAt, this.value);

  final DateTime expiresAt;
  final T value;
}

/// Zero-key track and artist similarity source backed by Deezer Public API
/// and ListenBrainz public endpoints.
class DeezerListenBrainzSource {
  DeezerListenBrainzSource({
    http.Client? client,
    this.timeout = const Duration(seconds: 8),
    this.cacheTtl = const Duration(minutes: 15),
    this.maxCacheEntries = 128,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _now = now ?? DateTime.now;

  static const String _deezerBase = 'https://api.deezer.com';
  static const String _itunesBase = 'https://itunes.apple.com';
  static const String _listenBrainzApiBase = 'https://api.listenbrainz.org';
  static const String _listenBrainzLabsBase = 'https://labs.api.listenbrainz.org';
  static const String _musicBrainzBase = 'https://musicbrainz.org/ws/2';
  static const int _maxResponseBytes = 2 * 1024 * 1024;
  static const Duration _musicBrainzMinInterval = Duration(milliseconds: 1100);
  static const String defaultSimilarityAlgorithm =
      'session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30';

  final http.Client _client;
  final bool _ownsClient;
  final Duration timeout;
  final Duration cacheTtl;
  final int maxCacheEntries;
  final DateTime Function() _now;

  final LinkedHashMap<String, _CacheEntry<Object?>> _cache =
      LinkedHashMap<String, _CacheEntry<Object?>>();
  final Map<String, Future<Object?>> _inFlightRequests =
      <String, Future<Object?>>{};
  Future<void> _mbQueueTail = Future<void>.value();
  DateTime _mbNextAllowedAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _mbBackoffUntil = DateTime.fromMillisecondsSinceEpoch(0);

  Map<String, String> get _headers => <String, String>{
    'Accept': 'application/json',
    'User-Agent': '${AppInfo.appName}/${AppInfo.version} (${AppInfo.githubUrl})',
  };

  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }

  void clearCache() => _cache.clear();

  /// Searches Deezer tracks matching [query].
  Future<List<SmartShuffleCandidate>> searchTracks(
    String query, {
    int limit = 15,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];

    final uri = Uri.parse('$_deezerBase/search/track').replace(
      queryParameters: <String, String>{
        'q': trimmed,
        'limit': limit.clamp(1, 50).toString(),
      },
    );
    final decoded = await _getJsonMap(
      'dz:search_track:${normalizeLookupText(trimmed)}:$limit',
      uri,
    );
    if (decoded == null) return const <SmartShuffleCandidate>[];
    return _parseDeezerTrackList(decoded['data'], reason: 'Deezer search match');
  }

  /// Searches Deezer artists matching [query].
  Future<List<SimilarArtistResult>> searchArtists(
    String query, {
    int limit = 5,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const <SimilarArtistResult>[];

    final uri = Uri.parse('$_deezerBase/search/artist').replace(
      queryParameters: <String, String>{
        'q': trimmed,
        'limit': limit.clamp(1, 25).toString(),
      },
    );
    final decoded = await _getJsonMap(
      'dz:search_artist:${normalizeLookupText(trimmed)}:$limit',
      uri,
    );
    if (decoded == null) return const <SimilarArtistResult>[];
    return _parseDeezerArtistList(decoded['data']);
  }

  /// Fetches a Deezer track by [isrc] if available.
  Future<SmartShuffleCandidate?> fetchTrackByIsrc(String isrc) async {
    final clean = isrc.trim().toUpperCase();
    if (clean.isEmpty) return null;
    final uri = Uri.parse('$_deezerBase/track/isrc:${Uri.encodeComponent(clean)}');
    final decoded = await _getJsonMap('dz:isrc:$clean', uri);
    if (decoded == null) return null;
    return _parseDeezerTrack(decoded, score: 0.9, reason: 'Matched by ISRC');
  }

  /// Fetches related artists via Deezer `/artist/{id}/related`.
  Future<List<SimilarArtistResult>> fetchArtistRelated(
    String artistId, {
    int limit = 12,
  }) async {
    final clean = artistId.trim();
    if (clean.isEmpty || limit <= 0) return const <SimilarArtistResult>[];
    final uri = Uri.parse('$_deezerBase/artist/${Uri.encodeComponent(clean)}/related')
        .replace(queryParameters: <String, String>{'limit': limit.clamp(1, 40).toString()});
    final decoded = await _getJsonMap('dz:related:$clean:$limit', uri);
    if (decoded == null) return const <SimilarArtistResult>[];
    return _parseDeezerArtistList(decoded['data']);
  }

  /// Fetches a compact live web-grounding summary (Deezer BPM/popularity rank,
  /// related artists, MusicBrainz genres/tags, and extension hints) for [artist]
  /// and [title] so BYOK AI receives rich, up-to-date vibe context.
  Future<Map<String, Object?>> fetchSeedWebContext({
    required String artist,
    required String title,
    String? isrc,
    List<String> extensionRelated = const <String>[],
  }) async {
    final cleanArtist = artist.trim();
    final cleanTitle = title.trim();
    if (cleanArtist.isEmpty && cleanTitle.isEmpty && extensionRelated.isEmpty) {
      return const <String, Object?>{};
    }

    final context = <String, Object?>{};
    if (extensionRelated.isNotEmpty) {
      context['extensionRelated'] = extensionRelated.take(6).toList();
    }

    final isMashupOrEdit = SmartShuffleCandidate.isMashupOrEditTitle(cleanTitle);
    final components = isMashupOrEdit
        ? SmartShuffleCandidate.extractMashupOrEditComponents(cleanTitle)
        : const <String>[];
    if (isMashupOrEdit) {
      context['isMashupOrEdit'] = true;
      if (components.isNotEmpty) {
        context['titleComponents'] = components;
      }
    }

    try {
      String? dzTrackId;
      String? dzArtistId;
      String? dzAlbumId;
      String? itunesCollectionId;
      String? itunesArtistId;
      String? seedGenre;
      String? seedAlbum;
      int? rank;
      var effectiveArtistForTags = cleanArtist;
      var effectivePlaylistArtist = cleanArtist;
      var isSoundtrackSeed = false;
      final underlyingTracks = <SmartShuffleCandidate>[];

      if (isMashupOrEdit && components.isNotEmpty) {
        final compBatches = await Future.wait([
          for (final comp in components.take(2)) searchTracks(comp, limit: 2),
        ]).timeout(const Duration(seconds: 3), onTimeout: () => const []);
        for (final batch in compBatches) {
          if (batch.isNotEmpty) {
            underlyingTracks.add(batch.first);
          }
        }
        if (underlyingTracks.isNotEmpty) {
          context['underlyingTracks'] = [
            for (final t in underlyingTracks) '${t.title} - ${t.artist}',
          ];
          final primary = underlyingTracks.first;
          dzTrackId = primary.providerTrackId;
          dzArtistId = primary.extra['deezerArtistId']?.toString();
          dzAlbumId = primary.extra['deezerAlbumId']?.toString();
          rank = (primary.extra['deezerRank'] as num?)?.toInt();
          effectiveArtistForTags = primary.artist;
        }
      }

      if (dzTrackId == null && !isMashupOrEdit && cleanTitle.isNotEmpty) {
        final seedMatch = await _resolveDeezerSeed(
          artist: cleanArtist,
          title: cleanTitle,
          isrc: isrc,
        );
        dzTrackId = seedMatch.trackId;
        dzArtistId = seedMatch.artistId;
        dzAlbumId = seedMatch.albumId;
        itunesCollectionId = seedMatch.itunesCollectionId;
        itunesArtistId = seedMatch.itunesArtistId;
        seedGenre = seedMatch.genre;
        seedAlbum = seedMatch.albumTitle;
        rank = seedMatch.rank;
        isSoundtrackSeed = seedMatch.isSoundtrack;
        if (seedMatch.resolvedArtist != null &&
            seedMatch.resolvedArtist!.isNotEmpty) {
          effectiveArtistForTags = seedMatch.resolvedArtist!;
          effectivePlaylistArtist = seedMatch.resolvedArtist!;
          if (normalizeLookupText(seedMatch.resolvedArtist!) !=
              normalizeLookupText(cleanArtist)) {
            context['resolvedSeedArtist'] = seedMatch.resolvedArtist!;
          }
        }
      }

      if (isSoundtrackSeed) {
        context['isSoundtrackSeed'] = true;
      }
      if (seedGenre != null && seedGenre.isNotEmpty) {
        context['seedGenre'] = seedGenre;
      }
      if (seedAlbum != null && seedAlbum.isNotEmpty) {
        context['seedAlbum'] = seedAlbum;
      }

      final detailFuture = dzTrackId != null
          ? _getJsonMap(
              'dz:track_detail:$dzTrackId',
              Uri.parse('$_deezerBase/track/${Uri.encodeComponent(dzTrackId)}'),
            ).timeout(const Duration(seconds: 3), onTimeout: () => null)
              .catchError((Object _) => null)
          : Future<Map<String, dynamic>?>.value(null);
      final relatedFuture = dzArtistId != null
          ? fetchArtistRelated(dzArtistId, limit: 6)
              .timeout(const Duration(seconds: 3), onTimeout: () => const [])
              .catchError((Object _) => const <SimilarArtistResult>[])
          : Future<List<SimilarArtistResult>>.value(
              const <SimilarArtistResult>[],
            );
      final mbFuture =
          (effectiveArtistForTags.isNotEmpty &&
              (!isMashupOrEdit || underlyingTracks.isNotEmpty))
          ? _fetchMusicBrainzArtistContext(effectiveArtistForTags)
              .timeout(
                const Duration(seconds: 3),
                onTimeout: () => (tags: const <String>[], identity: null),
              )
              .catchError(
                (Object _) => (tags: const <String>[], identity: null),
              )
          : Future<({List<String> tags, String? identity})>.value((
              tags: const <String>[],
              identity: null,
            ));
      final cleanAlbumHint = _cleanAlbumHint(seedAlbum ?? '');
      final albumFuture =
          (dzAlbumId != null
                  ? fetchAlbumTopTracks(dzAlbumId, limit: 8)
                  : ((isSoundtrackSeed && cleanAlbumHint.isNotEmpty)
                        ? _fetchItunesAlbumPopularHits(
                            artist: effectiveArtistForTags,
                            albumHint: cleanAlbumHint,
                            limit: 8,
                          )
                        : (itunesCollectionId != null
                              ? _lookupItunesSongs(
                                  itunesCollectionId,
                                  limit: 8,
                                  coOccurrenceSource: 'album',
                                )
                              : Future<List<SmartShuffleCandidate>>.value(
                                  const <SmartShuffleCandidate>[],
                                ))))
              .timeout(const Duration(seconds: 3), onTimeout: () => const [])
              .catchError((Object _) => const <SmartShuffleCandidate>[]);
      final artistTopFuture =
          (!isMashupOrEdit && effectiveArtistForTags.isNotEmpty)
          ? _fetchItunesArtistTopTracks(
              effectiveArtistForTags,
              itunesArtistId: itunesArtistId,
              limit: 8,
            )
              .timeout(const Duration(seconds: 3), onTimeout: () => const [])
              .catchError((Object _) => const <SmartShuffleCandidate>[])
          : Future<List<SmartShuffleCandidate>>.value(
              const <SmartShuffleCandidate>[],
            );
      final cleanLookupTitle = _cleanSeedTitleForLookup(cleanTitle);
      final playlistQueryTitle = (isMashupOrEdit && components.isNotEmpty)
          ? components.join(' ')
          : cleanLookupTitle;
      final playlistFuture = playlistQueryTitle.isNotEmpty
          ? fetchPublicPlaylistCoOccurrence(
              title: playlistQueryTitle,
              artist: isMashupOrEdit ? '' : effectivePlaylistArtist,
              limit: 10,
            )
              .timeout(const Duration(seconds: 3), onTimeout: () => const [])
              .catchError((Object _) => const <SmartShuffleCandidate>[])
          : Future<List<SmartShuffleCandidate>>.value(
              const <SmartShuffleCandidate>[],
            );

      final (
        detail,
        relatedArtists,
        mbContext,
        albumTracks,
        artistTopHints,
        playlistTracks,
      ) = await (
        detailFuture,
        relatedFuture,
        mbFuture,
        albumFuture,
        artistTopFuture,
        playlistFuture,
      ).wait;

      var resolvedAlbumTracks = albumTracks;
      if (resolvedAlbumTracks.isEmpty && itunesCollectionId != null) {
        resolvedAlbumTracks = await _lookupItunesSongs(
          itunesCollectionId,
          limit: 8,
          coOccurrenceSource: 'album',
        )
            .timeout(const Duration(seconds: 3), onTimeout: () => const [])
            .catchError((Object _) => const <SmartShuffleCandidate>[]);
      }

      final bpm = (detail?['bpm'] as num?)?.round();
      if (bpm != null && bpm > 0) context['bpm'] = bpm;
      final detailRank = (detail?['rank'] as num?)?.toInt() ?? rank;
      if (detailRank != null && detailRank > 0) {
        context['popularityRank'] = detailRank;
      }
      if (mbContext.identity != null) {
        context['artistIdentity'] = mbContext.identity;
      }
      if (relatedArtists.isNotEmpty) {
        context['relatedArtists'] = [
          for (final a in relatedArtists.take(6)) a.name,
        ];
      }
      if (mbContext.tags.isNotEmpty) {
        context['tags'] = mbContext.tags.take(6).toList();
      }
      final seedKey =
          (cleanArtist.isNotEmpty && cleanTitle.isNotEmpty)
          ? _songKey(cleanArtist, cleanTitle)
          : '';
      final cleanSeedKey =
          (effectiveArtistForTags.isNotEmpty && cleanLookupTitle.isNotEmpty)
          ? _songKey(effectiveArtistForTags, cleanLookupTitle)
          : '';
      final albumMates = [
        for (final t in resolvedAlbumTracks)
          if ((seedKey.isEmpty || _songKey(t.artist, t.title) != seedKey) &&
              (cleanSeedKey.isEmpty ||
                  _songKey(t.artist, t.title) != cleanSeedKey))
            '${t.title} - ${t.artist}',
      ];
      if (albumMates.isNotEmpty) {
        context['albumCoOccurrence'] = albumMates.take(8).toList();
      }
      if (artistTopHints.isNotEmpty) {
        context['artistTopHits'] = [
          for (final t in artistTopHints.take(6))
            if ((seedKey.isEmpty || _songKey(t.artist, t.title) != seedKey) &&
                (cleanSeedKey.isEmpty ||
                    _songKey(t.artist, t.title) != cleanSeedKey))
              '${t.title} - ${t.artist}',
        ];
      }
      if (playlistTracks.isNotEmpty) {
        context['playlistCoOccurrence'] = [
          for (final t in playlistTracks.take(10)) '${t.title} - ${t.artist}',
        ];
      }
    } catch (_) {}
    return context;
  }

  Future<({List<String> tags, String? identity})> _fetchMusicBrainzArtistContext(
    String artist,
  ) async {
    final escaped = _escapeLucenePhrase(artist);
    if (escaped.isEmpty) {
      return (tags: const <String>[], identity: null);
    }
    final uri = Uri.parse('$_musicBrainzBase/artist/').replace(
      queryParameters: <String, String>{
        'query': 'artist:"$escaped"',
        'fmt': 'json',
        'limit': '1',
      },
    );
    final decoded = await _getJsonMap(
      'mb:tags:${normalizeLookupText(artist)}',
      uri,
    );
    final artists = decoded?['artists'];
    if (artists is! List || artists.isEmpty || artists.first is! Map) {
      return (tags: const <String>[], identity: null);
    }
    final first = (artists.first as Map<Object?, Object?>).cast<String, dynamic>();
    final name = first['name']?.toString().trim() ?? artist.trim();
    final country = first['country']?.toString().trim() ?? '';
    final areaMap = first['area'];
    final areaName = areaMap is Map
        ? (areaMap['name']?.toString().trim() ?? '')
        : '';
    final disambiguation = first['disambiguation']?.toString().trim() ?? '';
    final identityParts = <String>[
      if (areaName.isNotEmpty)
        areaName
      else if (country.isNotEmpty)
        country,
      if (disambiguation.isNotEmpty) disambiguation,
    ];
    final identity = identityParts.isEmpty
        ? null
        : '$name (${identityParts.join(', ')})';

    final rawTags = first['tags'];
    if (rawTags is! List) {
      return (tags: const <String>[], identity: identity);
    }
    final tags = rawTags
        .whereType<Map<Object?, Object?>>()
        .map((t) => (
          name: t['name']?.toString().trim() ?? '',
          count: (t['count'] as num?)?.toInt() ?? 0,
        ))
        .where((t) => t.name.isNotEmpty)
        .toList()
      ..sort((a, b) => b.count.compareTo(a.count));
    return (
      tags: [for (final t in tags.take(6)) t.name],
      identity: identity,
    );
  }

  /// Fetches artist radio tracks via Deezer `/artist/{id}/radio`.
  Future<List<SmartShuffleCandidate>> fetchArtistRadio(
    String artistId, {
    int limit = 25,
    String? seedArtistName,
  }) async {
    final clean = artistId.trim();
    if (clean.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];
    final uri = Uri.parse('$_deezerBase/artist/${Uri.encodeComponent(clean)}/radio')
        .replace(queryParameters: <String, String>{'limit': limit.clamp(1, 50).toString()});
    final decoded = await _getJsonMap('dz:radio:$clean:$limit', uri);
    if (decoded == null) return const <SmartShuffleCandidate>[];
    final label = seedArtistName == null || seedArtistName.trim().isEmpty
        ? 'Deezer artist radio'
        : 'Similar to $seedArtistName';
    return _parseDeezerTrackList(
      decoded['data'],
      baseScore: 0.62,
      reason: label,
      extraFlags: const <String, dynamic>{'fromArtistGraph': true},
    );
  }

  /// Fetches top tracks via Deezer `/artist/{id}/top`.
  Future<List<SmartShuffleCandidate>> fetchArtistTopTracks(
    String artistId, {
    int limit = 10,
    String? reason,
    String? coOccurrenceSource,
  }) async {
    final clean = artistId.trim();
    if (clean.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];
    final uri = Uri.parse('$_deezerBase/artist/${Uri.encodeComponent(clean)}/top')
        .replace(queryParameters: <String, String>{'limit': limit.clamp(1, 50).toString()});
    final decoded = await _getJsonMap('dz:top:$clean:$limit', uri);
    if (decoded == null) return const <SmartShuffleCandidate>[];
    return _parseDeezerTrackList(
      decoded['data'],
      baseScore: coOccurrenceSource == 'artistTop' ? 0.78 : 0.60,
      reason: reason ?? 'Popular artist track',
      extraFlags: <String, dynamic>{
        'fromArtistGraph': true,
        'coOccurrenceSource': ?coOccurrenceSource,
      },
    );
  }

  /// Resolves MusicBrainz artist and recording MBIDs via ListenBrainz metadata
  /// lookup, falling back to MusicBrainz artist search when needed.
  Future<({List<String> artistMbids, String? recordingMbid})> lookupMusicBrainzIds({
    required String artist,
    String title = '',
  }) async {
    final cleanArtist = artist.trim();
    final cleanTitle = title.trim();
    if (cleanArtist.isEmpty) {
      return (artistMbids: const <String>[], recordingMbid: null);
    }

    final artistMbids = <String>[];
    String? recordingMbid;

    if (cleanTitle.isNotEmpty) {
      final uri = Uri.parse('$_listenBrainzApiBase/1/metadata/lookup/').replace(
        queryParameters: <String, String>{
          'artist_name': cleanArtist,
          'recording_name': cleanTitle,
        },
      );
      final decoded = await _getJsonMap(
        'lb:lookup:${normalizeLookupText(cleanArtist)}|${normalizeLookupText(cleanTitle)}',
        uri,
      );
      if (decoded != null) {
        final rawRec = decoded['recording_mbid']?.toString().trim();
        if (rawRec != null && rawRec.isNotEmpty) {
          recordingMbid = rawRec;
        }
        final rawArtists = decoded['artist_mbids'];
        if (rawArtists is List) {
          for (final item in rawArtists) {
            final mbid = item?.toString().trim() ?? '';
            if (mbid.isNotEmpty) {
              artistMbids.add(mbid);
            }
          }
        }
      }
    }

    if (artistMbids.isEmpty) {
      final escapedArtist = _escapeLucenePhrase(cleanArtist);
      final uri = Uri.parse('$_musicBrainzBase/artist/').replace(
        queryParameters: <String, String>{
          'query': 'artist:"$escapedArtist"',
          'fmt': 'json',
          'limit': '1',
        },
      );
      final decoded = await _getJsonMap(
        'mb:artist:${normalizeLookupText(cleanArtist)}',
        uri,
      );
      final artists = decoded?['artists'];
      if (artists is List && artists.isNotEmpty && artists.first is Map) {
        final first = (artists.first as Map<Object?, Object?>).cast<String, dynamic>();
        final mbid = first['id']?.toString().trim() ?? '';
        if (mbid.isNotEmpty) {
          artistMbids.add(mbid);
        }
      }
    }

    return (artistMbids: artistMbids, recordingMbid: recordingMbid);
  }

  /// Fetches similar artists from ListenBrainz Labs similarity index.
  Future<List<SimilarArtistResult>> fetchListenBrainzSimilarArtists(
    String artistMbid, {
    int limit = 15,
  }) async {
    final clean = artistMbid.trim();
    if (clean.isEmpty || limit <= 0) return const <SimilarArtistResult>[];

    final uri = Uri.parse('$_listenBrainzLabsBase/similar-artists/json').replace(
      queryParameters: <String, String>{
        'artist_mbids': clean,
        'algorithm': defaultSimilarityAlgorithm,
      },
    );
    final list = await _getJsonList('lb:sim_artists:$clean', uri);
    if (list == null || list.isEmpty) return const <SimilarArtistResult>[];

    final parsed = <({String name, String? mbid, double rawScore})>[];
    var maxScore = 1.0;
    for (final entry in list) {
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final name = (map['name'] ?? map['artist_name'])?.toString().trim() ?? '';
      if (name.isEmpty) continue;
      final mbid = map['artist_mbid']?.toString().trim();
      final rawScore = (map['score'] as num?)?.toDouble();
      final score = (rawScore != null && rawScore.isFinite) ? rawScore : 1.0;
      if (score > maxScore) maxScore = score;
      parsed.add((name: name, mbid: mbid, rawScore: score));
    }

    parsed.sort((a, b) => b.rawScore.compareTo(a.rawScore));
    final denom = maxScore > 0 && maxScore.isFinite ? maxScore : 1.0;
    return [
      for (final item in parsed.take(limit))
        SimilarArtistResult(
          name: item.name,
          mbid: item.mbid,
          score: (item.rawScore / denom).clamp(0.1, 1.0),
        ),
    ];
  }

  /// Fetches similar recordings from ListenBrainz Labs similarity index.
  Future<List<SmartShuffleCandidate>> fetchListenBrainzSimilarRecordings(
    String recordingMbid, {
    int limit = 20,
    String? seedLabel,
  }) async {
    final clean = recordingMbid.trim();
    if (clean.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];

    final uri = Uri.parse('$_listenBrainzLabsBase/similar-recordings/json').replace(
      queryParameters: <String, String>{
        'recording_mbids': clean,
        'algorithm': defaultSimilarityAlgorithm,
      },
    );
    final list = await _getJsonList('lb:sim_recs:$clean', uri);
    if (list == null || list.isEmpty) return const <SmartShuffleCandidate>[];

    final rows = <({
      String mbid,
      String title,
      String artist,
      String album,
      double rawScore,
    })>[];
    var maxScore = 1.0;
    for (final entry in list) {
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final title =
          (map['recording_name'] ?? map['name'])?.toString().trim() ?? '';
      final artist =
          (map['artist_credit_name'] ?? map['artist_name'])?.toString().trim() ??
          '';
      if (title.isEmpty || artist.isEmpty) continue;
      final mbid = map['recording_mbid']?.toString().trim() ?? '';
      final album = map['release_name']?.toString().trim() ?? '';
      final rawScore = (map['score'] as num?)?.toDouble();
      final score = (rawScore != null && rawScore.isFinite) ? rawScore : 1.0;
      if (score > maxScore) maxScore = score;
      rows.add((
        mbid: mbid,
        title: title,
        artist: artist,
        album: album,
        rawScore: score,
      ));
    }

    rows.sort((a, b) => b.rawScore.compareTo(a.rawScore));
    final denom = maxScore > 0 && maxScore.isFinite ? maxScore : 1.0;
    final reason = seedLabel == null || seedLabel.isEmpty
        ? 'ListenBrainz similar track'
        : 'Listeners of $seedLabel also play';

    return [
      for (final row in rows.take(limit))
        SmartShuffleCandidate(
          id: row.mbid.isNotEmpty
              ? 'lb:${row.mbid}'
              : 'lb:${_songKey(row.artist, row.title)}',
          title: row.title,
          artist: row.artist,
          album: row.album,
          source: '',
          origin: CandidateOrigin.extension,
          providerTrackId: row.mbid.isNotEmpty ? row.mbid : null,
          score: (0.45 + 0.45 * (row.rawScore / denom)).clamp(0.0, 1.0),
          reason: reason,
          extra: <String, dynamic>{
            'graphSources': <String>['listenbrainz'],
            if (row.mbid.isNotEmpty) 'recordingMbid': row.mbid,
          },
        ),
    ];
  }

  /// Combines Deezer radio/related tracks and ListenBrainz similar recordings
  /// & artists into a deduplicated, scored list of discovery candidates.
  Future<List<SmartShuffleCandidate>> fetchSimilarTracks({
    required String artist,
    String title = '',
    String? isrc,
    int limit = 25,
  }) async {
    final cleanArtist = artist.trim();
    final cleanTitle = title.trim();
    if ((cleanArtist.isEmpty && cleanTitle.isEmpty) || limit <= 0) {
      return const <SmartShuffleCandidate>[];
    }

    final isMashupOrEdit = SmartShuffleCandidate.isMashupOrEditTitle(cleanTitle);
    final components = isMashupOrEdit
        ? SmartShuffleCandidate.extractMashupOrEditComponents(cleanTitle)
        : const <String>[];

    if (isMashupOrEdit && components.isNotEmpty) {
      return _fetchMashupOrEditSimilarTracks(
        components: components,
        rawTitle: cleanTitle,
        limit: limit,
      );
    }

    final cleanLookupTitle = _cleanSeedTitleForLookup(cleanTitle);
    final franchiseHint = _extractFranchiseHint(cleanTitle);
    final dzSeed = await _resolveDeezerSeed(
      artist: cleanArtist,
      title: cleanTitle,
      isrc: isrc,
    );
    final dzArtistId = dzSeed.artistId;
    final dzAlbumId = dzSeed.albumId;
    final effectiveArtist =
        (dzSeed.resolvedArtist != null && dzSeed.resolvedArtist!.isNotEmpty)
        ? dzSeed.resolvedArtist!
        : cleanArtist;
    final mbIds = await lookupMusicBrainzIds(
      artist: effectiveArtist,
      title: cleanLookupTitle,
    );

    Future<List<SmartShuffleCandidate>> fetchSeedAlbumWithItunesFallback() async {
      if (dzAlbumId != null) {
        final dz = await fetchAlbumTopTracks(dzAlbumId, limit: 15);
        if (dz.isNotEmpty) return dz;
      }
      final out = <SmartShuffleCandidate>[];
      // For OST / franchise albums, search by artist + clean album/franchise
      // title first because Apple Search returns tracks ranked by popularity
      // (Reze, in the pool, in the sea, city mouse) instead of disc #1 interludes.
      final albumHint = _cleanAlbumHint(dzSeed.albumTitle ?? '');
      final queryHint = albumHint.isNotEmpty ? albumHint : franchiseHint;
      if (queryHint.isNotEmpty) {
        final popHits = await _fetchItunesAlbumPopularHits(
          artist: effectiveArtist,
          albumHint: queryHint,
          limit: 10,
        );
        out.addAll(popHits);
      }
      if (dzSeed.itunesCollectionId != null) {
        out.addAll(
          await _lookupItunesSongs(
            dzSeed.itunesCollectionId!,
            limit: 15,
            coOccurrenceSource: 'album',
          ),
        );
      }
      return out;
    }

    Future<List<SmartShuffleCandidate>> fetchArtistTopWithItunesFallback() async {
      if (dzArtistId != null) {
        final dz = await fetchArtistTopTracks(
          dzArtistId,
          limit: 10,
          reason: effectiveArtist.isNotEmpty
              ? 'Popular by $effectiveArtist'
              : 'Popular artist track',
          coOccurrenceSource: 'artistTop',
        );
        if (dz.isNotEmpty) return dz;
      }
      if (effectiveArtist.isNotEmpty) {
        return _fetchItunesArtistTopTracks(
          effectiveArtist,
          itunesArtistId: dzSeed.itunesArtistId,
          limit: 10,
        );
      }
      return const <SmartShuffleCandidate>[];
    }

    final trackFutures = <Future<List<SmartShuffleCandidate>>>[];
    if (dzAlbumId != null ||
        dzSeed.itunesCollectionId != null ||
        franchiseHint.isNotEmpty ||
        (dzSeed.albumTitle?.isNotEmpty == true)) {
      trackFutures.add(fetchSeedAlbumWithItunesFallback());
    }
    if (cleanLookupTitle.isNotEmpty) {
      trackFutures.add(
        fetchPublicPlaylistCoOccurrence(
          title: cleanLookupTitle,
          artist: effectiveArtist,
          limit: 16,
        ),
      );
    }
    if (dzArtistId != null ||
        dzSeed.itunesArtistId != null ||
        effectiveArtist.isNotEmpty) {
      trackFutures.add(fetchArtistTopWithItunesFallback());
    }
    if (dzArtistId != null) {
      trackFutures.add(
        fetchArtistRadio(
          dzArtistId,
          limit: 25,
          seedArtistName: effectiveArtist,
        ),
      );
      trackFutures.add(
        _fetchRelatedArtistTopTracks(dzArtistId, effectiveArtist),
      );
    }
    if (mbIds.recordingMbid != null) {
      trackFutures.add(
        fetchListenBrainzSimilarRecordings(
          mbIds.recordingMbid!,
          limit: 20,
          seedLabel: cleanLookupTitle.isNotEmpty
              ? cleanLookupTitle
              : effectiveArtist,
        ),
      );
    }
    if (mbIds.artistMbids.isNotEmpty) {
      trackFutures.add(
        _fetchListenBrainzArtistExpansion(
          mbIds.artistMbids.first,
          effectiveArtist,
        ),
      );
    }

    if (trackFutures.isEmpty) return const <SmartShuffleCandidate>[];

    final batches = await Future.wait(trackFutures);
    final seedSongKey = cleanTitle.isNotEmpty ? _songKey(cleanArtist, cleanTitle) : '';
    final merged = <String, SmartShuffleCandidate>{};

    for (final batch in batches) {
      for (final candidate in batch) {
        final key = _songKey(candidate.artist, candidate.title);
        if (key == '|' || (seedSongKey.isNotEmpty && key == seedSongKey)) {
          continue;
        }
        final existing = merged[key];
        if (existing == null) {
          merged[key] = candidate;
          continue;
        }
        merged[key] = _mergeCandidate(existing, candidate);
      }
    }

    final sorted = merged.values.toList(growable: false)
      ..sort((a, b) => b.score.compareTo(a.score));
    return sorted.take(limit).toList(growable: false);
  }

  Future<List<SmartShuffleCandidate>> _fetchMashupOrEditSimilarTracks({
    required List<String> components,
    required String rawTitle,
    required int limit,
  }) async {
    final trackBatches = await Future.wait([
      for (final comp in components.take(2)) searchTracks(comp, limit: 2),
    ]);
    final underlying = <SmartShuffleCandidate>[
      for (final batch in trackBatches)
        if (batch.isNotEmpty) batch.first,
    ];

    final futures = <Future<List<SmartShuffleCandidate>>>[
      fetchPublicPlaylistCoOccurrence(
        title: components.join(' '),
        artist: '',
        limit: 14,
      ),
      if (components.length > 1)
        fetchPublicPlaylistCoOccurrence(
          title: components.first,
          artist: '',
          limit: 10,
        ),
      if (rawTitle.trim().isNotEmpty)
        fetchPublicPlaylistCoOccurrence(
          title: rawTitle.trim(),
          artist: '',
          limit: 10,
        ),
      if (components.isNotEmpty) ...[
        searchTracks('${components.first} slowed', limit: 4),
        searchTracks('${components.first} instrumental', limit: 4),
      ],
      for (final baseTrack in underlying) ...[
        if (baseTrack.extra['deezerArtistId']?.toString().isNotEmpty == true)
          fetchArtistRadio(
            baseTrack.extra['deezerArtistId'].toString(),
            limit: 15,
            seedArtistName: baseTrack.artist,
          ),
        if (baseTrack.extra['deezerArtistId']?.toString().isNotEmpty == true)
          _fetchRelatedArtistTopTracks(
            baseTrack.extra['deezerArtistId'].toString(),
            baseTrack.artist,
          ),
      ],
    ];

    final results = await Future.wait(futures);
    final merged = <String, SmartShuffleCandidate>{};
    for (final batch in results) {
      for (final candidate in batch) {
        final key = _songKey(candidate.artist, candidate.title);
        if (key == '|') continue;
        final existing = merged[key];
        merged[key] = existing == null
            ? candidate
            : _mergeCandidate(existing, candidate);
      }
    }
    final sorted = merged.values.toList(growable: false)
      ..sort((a, b) => b.score.compareTo(a.score));
    return sorted.take(limit).toList(growable: false);
  }

  Future<
    ({
      String? trackId,
      String? artistId,
      String? albumId,
      String? itunesCollectionId,
      String? itunesArtistId,
      String? genre,
      String? albumTitle,
      String? resolvedArtist,
      int? rank,
      bool isSoundtrack,
    })
  >
  _resolveDeezerSeed({
    required String artist,
    required String title,
    String? isrc,
  }) async {
    final cleanTitle = _cleanSeedTitleForLookup(title);
    final franchiseHint = _extractFranchiseHint(title);

    if (isrc != null && isrc.trim().isNotEmpty) {
      final isrcTrack = await fetchTrackByIsrc(isrc);
      if (isrcTrack != null && _artistMatchesSeed(isrcTrack.artist, artist)) {
        final artistId = isrcTrack.extra['deezerArtistId']?.toString();
        final albumId = isrcTrack.extra['deezerAlbumId']?.toString();
        if (artistId != null && artistId.isNotEmpty) {
          return (
            trackId: isrcTrack.providerTrackId,
            artistId: artistId,
            albumId: (albumId != null && albumId.isNotEmpty) ? albumId : null,
            itunesCollectionId: null,
            itunesArtistId: null,
            genre: isrcTrack.genre,
            albumTitle: isrcTrack.album.isNotEmpty ? isrcTrack.album : null,
            resolvedArtist: isrcTrack.artist,
            rank: (isrcTrack.extra['deezerRank'] as num?)?.toInt(),
            isSoundtrack: _looksLikeSoundtrack(title, isrcTrack.album),
          );
        }
      }
    }

    if (cleanTitle.isNotEmpty) {
      final tracks = await searchTracks('$artist $cleanTitle', limit: 5);
      for (final track in tracks) {
        final artistId = track.extra['deezerArtistId']?.toString();
        final albumId = track.extra['deezerAlbumId']?.toString();
        if (artistId != null &&
            artistId.isNotEmpty &&
            _artistMatchesSeed(track.artist, artist) &&
            _titleMatchesSeed(track.title, cleanTitle)) {
          var resolvedArtistId = artistId;
          var resolvedArtistName = track.artist;
          final normSeedArtist = normalizeLookupText(artist);
          final normTrackArtist = normalizeLookupText(track.artist);
          if (normSeedArtist.isNotEmpty &&
              !normTrackArtist.contains(normSeedArtist)) {
            final exactArtists = await searchArtists(artist, limit: 2);
            for (final found in exactArtists) {
              if (_artistMatchesSeed(found.name, artist) &&
                  found.deezerId != null) {
                resolvedArtistId = found.deezerId!;
                resolvedArtistName = found.name;
                break;
              }
            }
          }
          return (
            trackId: track.providerTrackId,
            artistId: resolvedArtistId,
            albumId: (albumId != null && albumId.isNotEmpty) ? albumId : null,
            itunesCollectionId: null,
            itunesArtistId: null,
            genre: track.genre,
            albumTitle: track.album.isNotEmpty ? track.album : null,
            resolvedArtist: resolvedArtistName,
            rank: (track.extra['deezerRank'] as num?)?.toInt(),
            isSoundtrack: _looksLikeSoundtrack(title, track.album),
          );
        }
      }

      if (franchiseHint.isNotEmpty) {
        final ostTracks = await searchTracks(
          '$cleanTitle $franchiseHint',
          limit: 5,
        );
        for (final track in ostTracks) {
          final artistId = track.extra['deezerArtistId']?.toString();
          final albumId = track.extra['deezerAlbumId']?.toString();
          if (artistId != null &&
              artistId.isNotEmpty &&
              _titleMatchesSeed(track.title, cleanTitle)) {
            return (
              trackId: track.providerTrackId,
              artistId: artistId,
              albumId: (albumId != null && albumId.isNotEmpty) ? albumId : null,
              itunesCollectionId: null,
              itunesArtistId: null,
              genre: track.genre,
              albumTitle: track.album.isNotEmpty ? track.album : null,
              resolvedArtist: track.artist,
              rank: (track.extra['deezerRank'] as num?)?.toInt(),
              isSoundtrack: true,
            );
          }
        }
      }
    }

    // Parallel fallback when Deezer tracks are region-filtered (e.g. data: [] in India):
    // query Deezer artist search AND iTunes Search API together.
    final dzArtistFuture = artist.trim().isNotEmpty
        ? searchArtists(artist, limit: 3)
        : Future<List<SimilarArtistResult>>.value(
            const <SimilarArtistResult>[],
          );
    final itunesFuture = cleanTitle.isNotEmpty
        ? _searchItunesTracks(
            franchiseHint.isNotEmpty
                ? '$cleanTitle $franchiseHint'
                : '$artist $cleanTitle',
            limit: 6,
          )
        : Future<List<SmartShuffleCandidate>>.value(
            const <SmartShuffleCandidate>[],
          );

    final (artists, itunesHits) = await (dzArtistFuture, itunesFuture).wait;
    String? dzArtistId;
    String? dzArtistName;
    for (final found in artists) {
      if (_artistMatchesSeed(found.name, artist)) {
        dzArtistId = found.deezerId;
        dzArtistName = found.name;
        break;
      }
    }

    SmartShuffleCandidate? itunesMatch;
    if (franchiseHint.isNotEmpty) {
      for (final hit in itunesHits) {
        if (!_titleMatchesSeed(hit.title, cleanTitle)) continue;
        final isSoundtrack =
            (hit.genre ?? '').toLowerCase().contains('soundtrack') ||
            hit.album.toLowerCase().contains('soundtrack');
        if (isSoundtrack && !_artistMatchesSeed(hit.artist, artist)) {
          itunesMatch = hit;
          break;
        }
        itunesMatch ??= hit;
      }
    }
    if (itunesMatch == null) {
      for (final hit in itunesHits) {
        if (_artistMatchesSeed(hit.artist, artist) &&
            (cleanTitle.isEmpty || _titleMatchesSeed(hit.title, cleanTitle))) {
          itunesMatch = hit;
          break;
        }
      }
    }

    final resolvedArtist =
        itunesMatch?.artist ?? dzArtistName ?? (artist.trim().isNotEmpty ? artist.trim() : null);
    final itunesAid = itunesMatch?.extra['itunesArtistId']?.toString();
    final itunesCid = itunesMatch?.extra['itunesCollectionId']?.toString();
    final isOst =
        (itunesMatch != null &&
            ((itunesMatch.genre ?? '').toLowerCase().contains('soundtrack') ||
                _looksLikeSoundtrack(title, itunesMatch.album))) ||
        (franchiseHint.isNotEmpty && _looksLikeSoundtrack(title, ''));

    return (
      trackId: null,
      artistId: dzArtistId,
      albumId: null,
      itunesCollectionId:
          (itunesCid != null && itunesCid.isNotEmpty) ? itunesCid : null,
      itunesArtistId:
          (itunesAid != null && itunesAid.isNotEmpty) ? itunesAid : null,
      genre: itunesMatch?.genre,
      albumTitle: (itunesMatch != null && itunesMatch.album.isNotEmpty)
          ? itunesMatch.album
          : null,
      resolvedArtist: resolvedArtist,
      rank: null,
      isSoundtrack: isOst,
    );
  }

  Future<List<SmartShuffleCandidate>> _searchItunesTracks(
    String term, {
    int limit = 8,
  }) async {
    final clean = term.trim();
    if (clean.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];
    final uri = Uri.parse('$_itunesBase/search').replace(
      queryParameters: <String, String>{
        'term': clean,
        'entity': 'song',
        'limit': limit.clamp(1, 25).toString(),
      },
    );
    final decoded = await _getJsonMap(
      'it:search:${normalizeLookupText(clean)}:$limit',
      uri,
    );
    final results = decoded?['results'];
    if (results is! List) return const <SmartShuffleCandidate>[];
    final items = <SmartShuffleCandidate>[];
    for (var i = 0; i < results.length; i++) {
      final raw = results[i];
      if (raw is! Map) continue;
      final candidate = _parseItunesTrack(
        raw.cast<String, dynamic>(),
        score: (0.80 - i * 0.03).clamp(0.45, 0.80),
        reason: 'Popular match',
      );
      if (candidate != null) items.add(candidate);
    }
    return items;
  }

  static final RegExp _trailingReleaseTypePattern = RegExp(
    r'\s*-\s*(?:EP|Single|Deluxe|OST|Soundtrack)$',
    caseSensitive: false,
  );

  static String _cleanAlbumHint(String rawAlbum) {
    var cleaned = rawAlbum
        .replaceAll(_bracketSubtitlePattern, ' ')
        .replaceAll(_trailingReleaseTypePattern, ' ')
        .replaceAll(
          RegExp(
            r'\b(original soundtrack|motion picture|soundtrack|ep|single)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'[:\-]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned;
  }

  Future<List<SmartShuffleCandidate>> _fetchItunesAlbumPopularHits({
    required String artist,
    required String albumHint,
    int limit = 10,
  }) async {
    final cleanQuery = '${artist.trim()} ${albumHint.trim()}'.trim();
    if (cleanQuery.isEmpty) return const <SmartShuffleCandidate>[];
    final hits = await _searchItunesTracks(cleanQuery, limit: limit.clamp(1, 15));
    final out = <SmartShuffleCandidate>[];
    for (var i = 0; i < hits.length; i++) {
      final hit = hits[i];
      if ((hit.durationMs ?? 120000) < 55000) continue;
      if (artist.trim().isNotEmpty &&
          !_artistMatchesSeed(hit.artist, artist) &&
          !(hit.genre ?? '').toLowerCase().contains('soundtrack')) {
        continue;
      }
      out.add(
        hit.copyWith(
          score: (0.85 - i * 0.03).clamp(0.55, 0.85),
          reason: 'Popular from soundtrack',
          extra: <String, dynamic>{
            ...hit.extra,
            'coOccurrenceSource': 'album',
            'rankSource': 'itunes',
            'itunesPopularRank': (100 - i * 8).clamp(20, 100),
          },
        ),
      );
    }
    return out;
  }

  Future<List<SmartShuffleCandidate>> _lookupItunesSongs(
    String id, {
    int limit = 15,
    bool sortPopular = false,
    String coOccurrenceSource = 'album',
    String? seedArtistFilter,
  }) async {
    final cleanId = id.trim();
    if (cleanId.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];
    final uri = Uri.parse('$_itunesBase/lookup').replace(
      queryParameters: <String, String>{
        'id': cleanId,
        'entity': 'song',
        'limit': limit.clamp(1, 25).toString(),
        if (sortPopular) 'sort': 'popular',
      },
    );
    final decoded = await _getJsonMap(
      'it:lookup:$cleanId:$limit:$sortPopular',
      uri,
    );
    final results = decoded?['results'];
    if (results is! List) return const <SmartShuffleCandidate>[];

    final out = <SmartShuffleCandidate>[];
    var rankIdx = 0;
    for (final raw in results) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      if (map['wrapperType']?.toString() != 'track') continue;
      final durMs = (map['trackTimeMillis'] as num?)?.toInt();
      // Skip short ambient album bridges (<55s such as daydream 25s) on
      // disc-ordered album lookups; popularity-sorted artist lookups keep hits.
      if (!sortPopular && durMs != null && durMs > 0 && durMs < 55000) {
        continue;
      }
      final baseScore = coOccurrenceSource == 'artistTop'
          ? (0.84 - rankIdx * 0.03).clamp(0.50, 0.84)
          : (sortPopular
                ? (0.84 - rankIdx * 0.03).clamp(0.55, 0.84)
                : (0.56 - rankIdx * 0.015).clamp(0.40, 0.56));
      final candidate = _parseItunesTrack(
        map,
        score: baseScore,
        reason: coOccurrenceSource == 'artistTop'
            ? 'Popular artist track'
            : 'Same album / soundtrack',
        extraFlags: <String, dynamic>{
          'coOccurrenceSource': coOccurrenceSource,
          if (coOccurrenceSource == 'artistTop') 'fromArtistGraph': true,
          if (sortPopular) ...<String, dynamic>{
            'rankSource': 'itunes',
            'itunesPopularRank': (100 - rankIdx * 8).clamp(20, 100),
          },
        },
      );
      if (candidate == null) continue;
      if (seedArtistFilter != null &&
          seedArtistFilter.isNotEmpty &&
          !_artistMatchesSeed(candidate.artist, seedArtistFilter)) {
        continue;
      }
      out.add(candidate);
      rankIdx++;
      if (out.length >= limit) break;
    }
    return out;
  }

  Future<String?> _searchItunesArtistId(String artistName) async {
    final clean = artistName.trim();
    if (clean.isEmpty) return null;
    final uri = Uri.parse('$_itunesBase/search').replace(
      queryParameters: <String, String>{
        'term': clean,
        'entity': 'musicArtist',
        'limit': '3',
      },
    );
    final decoded = await _getJsonMap(
      'it:artist:${normalizeLookupText(clean)}',
      uri,
    );
    final results = decoded?['results'];
    if (results is! List) return null;
    for (final raw in results) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      final name = map['artistName']?.toString().trim() ?? '';
      final id = map['artistId']?.toString().trim() ?? '';
      if (id.isNotEmpty && _artistMatchesSeed(name, clean)) {
        return id;
      }
    }
    return null;
  }

  Future<List<SmartShuffleCandidate>> _fetchItunesArtistTopTracks(
    String artistName, {
    String? itunesArtistId,
    int limit = 10,
  }) async {
    final clean = artistName.trim();
    if (clean.isEmpty && (itunesArtistId == null || itunesArtistId.isEmpty)) {
      return const <SmartShuffleCandidate>[];
    }
    final resolvedId =
        (itunesArtistId != null && itunesArtistId.isNotEmpty)
        ? itunesArtistId
        : await _searchItunesArtistId(clean);
    if (resolvedId != null && resolvedId.isNotEmpty) {
      final hits = await _lookupItunesSongs(
        resolvedId,
        limit: limit,
        sortPopular: true,
        coOccurrenceSource: 'artistTop',
        seedArtistFilter: clean,
      );
      if (hits.isNotEmpty) return hits;
    }
    if (clean.isEmpty) return const <SmartShuffleCandidate>[];
    final searched = await _searchItunesTracks(clean, limit: limit);
    return [
      for (var i = 0; i < searched.length; i++)
        if (_artistMatchesSeed(searched[i].artist, clean))
          searched[i].copyWith(
            score: (0.82 - i * 0.03).clamp(0.50, 0.82),
            reason: 'Popular by $clean',
            extra: <String, dynamic>{
              ...searched[i].extra,
              'coOccurrenceSource': 'artistTop',
              'fromArtistGraph': true,
              'rankSource': 'itunes',
              'itunesPopularRank': (100 - i * 8).clamp(20, 100),
            },
          ),
    ];
  }

  SmartShuffleCandidate? _parseItunesTrack(
    Map<String, dynamic> map, {
    required double score,
    required String reason,
    Map<String, dynamic> extraFlags = const <String, dynamic>{},
  }) {
    final title = map['trackName']?.toString().trim() ?? '';
    final artist = map['artistName']?.toString().trim() ?? '';
    if (title.isEmpty || artist.isEmpty) return null;
    final trackId = map['trackId']?.toString().trim() ?? '';
    final artistId = map['artistId']?.toString().trim() ?? '';
    final collectionId = map['collectionId']?.toString().trim() ?? '';
    final album = map['collectionName']?.toString().trim() ?? '';
    final genre = map['primaryGenreName']?.toString().trim();
    final cover =
        map['artworkUrl100']?.toString().trim().replaceAll('100x100bb', '600x600bb');
    final durationMs = (map['trackTimeMillis'] as num?)?.toInt();

    return SmartShuffleCandidate(
      id: trackId.isNotEmpty
          ? 'itunes:$trackId'
          : 'itunes:${_songKey(artist, title)}',
      title: title,
      artist: artist,
      album: album,
      genre: (genre != null && genre.isNotEmpty) ? genre : null,
      durationMs: (durationMs != null && durationMs > 0) ? durationMs : null,
      coverUrl: (cover != null && cover.isNotEmpty) ? cover : null,
      source: '',
      origin: CandidateOrigin.extension,
      providerTrackId: trackId.isNotEmpty ? trackId : null,
      score: score,
      reason: reason,
      extra: <String, dynamic>{
        'graphSources': <String>['itunes'],
        if (artistId.isNotEmpty) 'itunesArtistId': artistId,
        if (collectionId.isNotEmpty) 'itunesCollectionId': collectionId,
        ...extraFlags,
      },
    );
  }

  /// Fetches top-ranked tracks from the same Deezer album (useful for OST,
  /// ambient, and soundtrack continuity on newer releases).
  Future<List<SmartShuffleCandidate>> fetchAlbumTopTracks(
    String albumId, {
    int limit = 15,
  }) async {
    final clean = albumId.trim();
    if (clean.isEmpty || limit <= 0) return const <SmartShuffleCandidate>[];
    final uri = Uri.parse('$_deezerBase/album/${Uri.encodeComponent(clean)}');
    final decoded = await _getJsonMap('dz:album:$clean', uri);
    final tracksMap = decoded?['tracks'];
    final data = tracksMap is Map ? tracksMap['data'] : null;
    if (data is! List) return const <SmartShuffleCandidate>[];

    final albumTitle = decoded?['title']?.toString().trim() ?? '';
    final albumCover = _firstNonEmpty(<Object?>[
      decoded?['cover_medium'],
      decoded?['cover_big'],
      decoded?['cover'],
    ]);

    final parsed = <SmartShuffleCandidate>[];
    for (final entry in data) {
      if (entry is! Map) continue;
      final candidate = _parseDeezerTrack(
        entry.cast<String, dynamic>(),
        score: 0.80,
        reason: 'Same album / soundtrack',
        albumTitleOverride: albumTitle,
        coverOverride: albumCover,
        albumIdOverride: clean,
      );
      if (candidate != null) {
        parsed.add(
          candidate.copyWith(
            extra: <String, dynamic>{
              ...candidate.extra,
              'coOccurrenceSource': 'album',
            },
          ),
        );
      }
    }
    parsed.sort((a, b) {
      final rankA = (a.extra['deezerRank'] as num?)?.toInt() ?? 0;
      final rankB = (b.extra['deezerRank'] as num?)?.toInt() ?? 0;
      return rankB.compareTo(rankA);
    });
    return [
      for (var i = 0; i < parsed.length && i < limit; i++)
        parsed[i].copyWith(score: (0.88 - i * 0.02).clamp(0.55, 0.90)),
    ];
  }

  /// Finds tracks that co-occur with [title] by [artist] inside live public
  /// Deezer playlists so both zero-key mode and BYOK AI see fresh human picks.
  Future<List<SmartShuffleCandidate>> fetchPublicPlaylistCoOccurrence({
    required String title,
    required String artist,
    int limit = 16,
  }) async {
    final cleanTitle = title.trim();
    final cleanArtist = artist.trim();
    if (cleanTitle.isEmpty || limit <= 0) {
      return const <SmartShuffleCandidate>[];
    }
    final query = cleanArtist.isNotEmpty ? '$cleanTitle $cleanArtist' : cleanTitle;
    final uri = Uri.parse('$_deezerBase/search/playlist').replace(
      queryParameters: <String, String>{'q': query, 'limit': '5'},
    );
    final decoded = await _getJsonMap(
      'dz:search_pl:${normalizeLookupText(query)}',
      uri,
    );
    final data = decoded?['data'];
    if (data is! List || data.isEmpty) return const <SmartShuffleCandidate>[];

    final playlistIds = <String>[];
    for (final entry in data) {
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final id = map['id']?.toString().trim() ?? '';
      final nbTracks = (map['nb_tracks'] as num?)?.toInt() ?? 0;
      if (id.isNotEmpty && nbTracks >= 5 && nbTracks <= 250) {
        playlistIds.add(id);
        if (playlistIds.length >= 3) break;
      }
    }
    if (playlistIds.isEmpty) return const <SmartShuffleCandidate>[];

    final batches = await Future.wait([
      for (final pid in playlistIds)
        _getJsonMap(
          'dz:pl_tracks:$pid',
          Uri.parse(
            '$_deezerBase/playlist/${Uri.encodeComponent(pid)}/tracks',
          ).replace(queryParameters: const <String, String>{'limit': '40'}),
        ).timeout(const Duration(seconds: 3), onTimeout: () => null),
    ]);

    final seedKey = _songKey(cleanArtist, cleanTitle);
    final counts = <String, int>{};
    final bestByKey = <String, SmartShuffleCandidate>{};
    for (final batch in batches) {
      final tracks = batch?['data'];
      if (tracks is! List) continue;
      final parsedBatch = <SmartShuffleCandidate>[];
      var hasMatchingArtist = cleanArtist.isEmpty;
      for (final entry in tracks) {
        if (entry is! Map) continue;
        final candidate = _parseDeezerTrack(
          entry.cast<String, dynamic>(),
          score: 0.78,
          reason: 'Co-occurring in public playlists',
        );
        if (candidate == null) continue;
        if (cleanArtist.isNotEmpty &&
            _artistMatchesSeed(candidate.artist, cleanArtist)) {
          hasMatchingArtist = true;
        }
        parsedBatch.add(candidate);
      }
      // Reject unverified homonym/genre-mismatch playlists that do not
      // contain any track by the seed artist (e.g. UB40 Reggae playlists
      // returned for Shubh's "One Love").
      if (cleanArtist.isNotEmpty && !hasMatchingArtist) {
        continue;
      }
      final seenInThisPlaylist = <String>{};
      for (final candidate in parsedBatch) {
        final key = _songKey(candidate.artist, candidate.title);
        if (key == '|' || key == seedKey || !seenInThisPlaylist.add(key)) {
          continue;
        }
        counts[key] = (counts[key] ?? 0) + 1;
        bestByKey.putIfAbsent(key, () => candidate);
      }
    }
    if (bestByKey.isEmpty) return const <SmartShuffleCandidate>[];

    final ranked = <SmartShuffleCandidate>[
      for (final entry in bestByKey.entries)
        entry.value.copyWith(
          score: (0.76 + ((counts[entry.key] ?? 1) - 1) * 0.12).clamp(
            0.76,
            0.96,
          ),
          extra: <String, dynamic>{
            ...entry.value.extra,
            'coOccurrenceSource': 'playlist',
            'playlistHits': counts[entry.key] ?? 1,
          },
        ),
    ]..sort((a, b) {
        final cmp = b.score.compareTo(a.score);
        if (cmp != 0) return cmp;
        final rankA = (a.extra['deezerRank'] as num?)?.toInt() ?? 0;
        final rankB = (b.extra['deezerRank'] as num?)?.toInt() ?? 0;
        return rankB.compareTo(rankA);
      });

    return ranked.take(limit).toList(growable: false);
  }

  Future<List<SmartShuffleCandidate>> _fetchRelatedArtistTopTracks(
    String artistId,
    String seedArtistName,
  ) async {
    final related = await fetchArtistRelated(artistId, limit: 8);
    if (related.isEmpty) return const <SmartShuffleCandidate>[];

    final topFutures = <Future<List<SmartShuffleCandidate>>>[
      for (final rel in related.take(3))
        if (rel.deezerId != null)
          fetchArtistTopTracks(
            rel.deezerId!,
            limit: 4,
            reason: 'Related to $seedArtistName',
          ),
    ];
    if (topFutures.isEmpty) return const <SmartShuffleCandidate>[];
    final lists = await Future.wait(topFutures);
    return [for (final list in lists) ...list];
  }

  Future<List<SmartShuffleCandidate>> _fetchListenBrainzArtistExpansion(
    String artistMbid,
    String seedArtistName,
  ) async {
    final simArtists = await fetchListenBrainzSimilarArtists(artistMbid, limit: 6);
    if (simArtists.isEmpty) return const <SmartShuffleCandidate>[];

    final seedLower = normalizeLookupText(seedArtistName);
    final picks = simArtists
        .where((item) => normalizeLookupText(item.name) != seedLower)
        .take(2)
        .toList(growable: false);
    if (picks.isEmpty) return const <SmartShuffleCandidate>[];

    final resolvedArtists = await Future.wait([
      for (final item in picks) searchArtists(item.name, limit: 1),
    ]);
    final topTrackFutures = <Future<List<SmartShuffleCandidate>>>[];
    for (var i = 0; i < picks.length; i++) {
      final matches = resolvedArtists[i];
      if (matches.isEmpty || matches.first.deezerId == null) continue;
      if (!_artistMatchesSeed(matches.first.name, picks[i].name)) continue;
      topTrackFutures.add(
        fetchArtistTopTracks(
          matches.first.deezerId!,
          limit: 4,
          reason: 'ListenBrainz match for $seedArtistName',
        ),
      );
    }
    if (topTrackFutures.isEmpty) return const <SmartShuffleCandidate>[];
    final tracks = await Future.wait(topTrackFutures);
    return [for (final list in tracks) ...list];
  }

  SmartShuffleCandidate _mergeCandidate(
    SmartShuffleCandidate a,
    SmartShuffleCandidate b,
  ) {
    final sourcesA = _stringList(a.extra['graphSources']);
    final sourcesB = _stringList(b.extra['graphSources']);
    final combinedSources = <String>{...sourcesA, ...sourcesB}.toList()
      ..sort();
    final overlapBoost = combinedSources.length > 1 ? 0.14 : 0.04;
    final mergedScore = math.min(
      1.0,
      math.max(a.score, b.score) + overlapBoost,
    );
    final preferA =
        (a.coverUrl != null && b.coverUrl == null) ||
        (a.providerTrackId != null &&
            a.id.startsWith('deezer:') &&
            !b.id.startsWith('deezer:'));
    final primary = preferA ? a : b;
    final secondary = preferA ? b : a;
    final hasDeezer = combinedSources.contains('deezer');
    final hasLb = combinedSources.contains('listenbrainz');
    final mergedReason = (hasDeezer && hasLb)
        ? 'Deezer + ListenBrainz match'
        : (combinedSources.length > 1
              ? '${combinedSources.join(' + ')} match'
              : (primary.reason ?? secondary.reason));
    return primary.copyWith(
      album: primary.album.isNotEmpty ? primary.album : secondary.album,
      durationMs: primary.durationMs ?? secondary.durationMs,
      coverUrl: primary.coverUrl ?? secondary.coverUrl,
      score: mergedScore,
      reason: mergedReason,
      extra: <String, dynamic>{
        ...secondary.extra,
        ...primary.extra,
        'graphSources': combinedSources,
      },
    );
  }

  List<SmartShuffleCandidate> _parseDeezerTrackList(
    Object? raw, {
    double baseScore = 0.75,
    required String reason,
    Map<String, dynamic> extraFlags = const <String, dynamic>{},
  }) {
    if (raw is! List) return const <SmartShuffleCandidate>[];
    final items = <SmartShuffleCandidate>[];
    final count = math.max(1, raw.length);
    for (var i = 0; i < raw.length; i++) {
      final entry = raw[i];
      if (entry is! Map) continue;
      final decay = (i / count) * 0.28;
      final score = (baseScore - decay).clamp(0.15, 1.0);
      final candidate = _parseDeezerTrack(
        entry.cast<String, dynamic>(),
        score: score,
        reason: reason,
        extraFlags: extraFlags,
      );
      if (candidate != null) items.add(candidate);
    }
    return items;
  }

  SmartShuffleCandidate? _parseDeezerTrack(
    Map<String, dynamic> map, {
    required double score,
    required String reason,
    String? albumTitleOverride,
    String? coverOverride,
    String? albumIdOverride,
    Map<String, dynamic> extraFlags = const <String, dynamic>{},
  }) {
    final title = map['title']?.toString().trim() ?? '';
    final artistMap = map['artist'] is Map
        ? (map['artist'] as Map<Object?, Object?>).cast<String, dynamic>()
        : const <String, dynamic>{};
    final albumMap = map['album'] is Map
        ? (map['album'] as Map<Object?, Object?>).cast<String, dynamic>()
        : const <String, dynamic>{};
    final artist = artistMap['name']?.toString().trim() ?? '';
    if (title.isEmpty || artist.isEmpty) return null;

    final trackId = map['id']?.toString().trim() ?? '';
    final artistId = artistMap['id']?.toString().trim() ?? '';
    final albumId =
        albumMap['id']?.toString().trim() ?? albumIdOverride?.trim() ?? '';
    final album =
        (albumMap['title']?.toString().trim().isNotEmpty == true)
        ? albumMap['title']!.toString().trim()
        : (albumTitleOverride?.trim() ?? '');
    final cover = _firstNonEmpty(<Object?>[
      albumMap['cover_medium'],
      albumMap['cover_big'],
      albumMap['cover'],
      coverOverride,
    ]);
    final durationSec = (map['duration'] as num?)?.toInt();
    final isrc = map['isrc']?.toString().trim();
    final rank = (map['rank'] as num?)?.toInt();
    final bpm = (map['bpm'] as num?)?.round();

    return SmartShuffleCandidate(
      id: trackId.isNotEmpty
          ? 'deezer:$trackId'
          : 'deezer:${_songKey(artist, title)}',
      title: title,
      artist: artist,
      album: album,
      isrc: (isrc != null && isrc.isNotEmpty) ? isrc : null,
      durationMs: durationSec != null && durationSec > 0
          ? durationSec * 1000
          : null,
      coverUrl: (cover != null && cover.isNotEmpty) ? cover : null,
      source: '',
      origin: CandidateOrigin.extension,
      providerTrackId: trackId.isNotEmpty ? trackId : null,
      score: score,
      reason: reason,
      extra: <String, dynamic>{
        'graphSources': <String>['deezer'],
        if (artistId.isNotEmpty) 'deezerArtistId': artistId,
        if (albumId.isNotEmpty) 'deezerAlbumId': albumId,
        if (rank != null && rank > 0) 'deezerRank': rank,
        if (bpm != null && bpm > 0) 'bpm': bpm,
        ...extraFlags,
      },
    );
  }

  List<SimilarArtistResult> _parseDeezerArtistList(Object? raw) {
    if (raw is! List) return const <SimilarArtistResult>[];
    final items = <SimilarArtistResult>[];
    final total = math.max(1, raw.length);
    for (var i = 0; i < raw.length; i++) {
      final entry = raw[i];
      if (entry is! Map) continue;
      final map = entry.cast<String, dynamic>();
      final name = map['name']?.toString().trim() ?? '';
      if (name.isEmpty) continue;
      final id = map['id']?.toString().trim();
      final picture = _firstNonEmpty(<Object?>[
        map['picture_medium'],
        map['picture'],
      ]);
      items.add(
        SimilarArtistResult(
          name: name,
          deezerId: (id != null && id.isNotEmpty) ? id : null,
          pictureUrl: (picture != null && picture.isNotEmpty) ? picture : null,
          score: (1.0 - (i / total) * 0.5).clamp(0.2, 1.0),
        ),
      );
    }
    return items;
  }

  Future<Map<String, dynamic>?> _getJsonMap(String cacheKey, Uri uri) async {
    final decoded = await _getDecodedJson(cacheKey, uri);
    if (decoded is! Map) return null;
    final map = decoded.cast<String, dynamic>();
    if (map['error'] != null) {
      _log.d('Upstream API error for ${uri.host}: ${map['error']}');
      return null;
    }
    return map;
  }

  Future<List<Object?>?> _getJsonList(String cacheKey, Uri uri) async {
    final decoded = await _getDecodedJson(cacheKey, uri);
    if (decoded is! List) return null;
    return decoded.cast<Object?>();
  }

  Future<Object?> _getDecodedJson(String cacheKey, Uri uri) async {
    final now = _now();
    final cached = _cache[cacheKey];
    if (cached != null) {
      if (now.isBefore(cached.expiresAt)) {
        // Refresh insertion order for simple LRU.
        _cache.remove(cacheKey);
        _cache[cacheKey] = cached;
        return cached.value;
      }
      _cache.remove(cacheKey);
    }

    final inFlight = _inFlightRequests[cacheKey];
    if (inFlight != null) return inFlight;

    final future = _fetchDecodedJson(cacheKey, uri);
    _inFlightRequests[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightRequests[cacheKey], future)) {
        _inFlightRequests.remove(cacheKey);
      }
    }
  }

  Future<void> _awaitMusicBrainzSlot() async {
    final completer = Completer<void>();
    final prev = _mbQueueTail;
    _mbQueueTail = completer.future;
    try {
      await prev;
      final now = _now();
      final waitUntil = _mbBackoffUntil.isAfter(_mbNextAllowedAt)
          ? _mbBackoffUntil
          : _mbNextAllowedAt;
      if (waitUntil.isAfter(now)) {
        await Future<void>.delayed(waitUntil.difference(now));
      }
      _mbNextAllowedAt = _now().add(_musicBrainzMinInterval);
    } finally {
      completer.complete();
    }
  }

  Future<Object?> _fetchDecodedJson(String cacheKey, Uri uri) async {
    final isMusicBrainz = uri.host.toLowerCase().contains('musicbrainz.org');
    if (isMusicBrainz) {
      await _awaitMusicBrainzSlot();
    }
    try {
      final request = http.Request('GET', uri)..headers.addAll(_headers);
      final streamed = await _client.send(request).timeout(timeout);
      if (streamed.statusCode != 200) {
        _log.d('HTTP ${streamed.statusCode} from ${uri.host}${uri.path}');
        if (isMusicBrainz &&
            (streamed.statusCode == 429 || streamed.statusCode == 503)) {
          _mbBackoffUntil = _now().add(const Duration(seconds: 5));
        }
        // Drain/cancel stream cleanly without buffering unbounded bytes.
        await streamed.stream.drain<void>().catchError((Object _) {});
        return null;
      }
      final bytes = await _readStreamCapped(
        streamed.stream,
        _maxResponseBytes,
      ).timeout(timeout);
      if (bytes == null) {
        _log.d('Response exceeded $_maxResponseBytes bytes from ${uri.host}');
        return null;
      }
      final body = utf8.decode(bytes, allowMalformed: true);
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] != null) {
        _log.d('Upstream API error for ${uri.host}: ${decoded['error']}');
        return null;
      }
      _putCache(cacheKey, decoded, _now().add(cacheTtl));
      return decoded;
    } on TimeoutException {
      _log.d('Timeout fetching ${uri.host}${uri.path}');
      return null;
    } on SocketException catch (error) {
      _log.d('Network error fetching ${uri.host}: ${error.message}');
      return null;
    } on http.ClientException catch (error) {
      _log.d('Client error fetching ${uri.host}: ${error.message}');
      return null;
    } on FormatException catch (error) {
      _log.d('Invalid JSON from ${uri.host}: ${error.message}');
      return null;
    } catch (error) {
      _log.w('Unexpected error fetching ${uri.host}: ${error.runtimeType}');
      return null;
    }
  }

  static Future<List<int>?> _readStreamCapped(
    Stream<List<int>> stream,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (builder.length + chunk.length > maxBytes) {
        return null;
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String? _firstNonEmpty(List<Object?> values) {
    for (final raw in values) {
      final text = raw?.toString().trim() ?? '';
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  static String _escapeLucenePhrase(String input) =>
      input.trim().replaceAll(r'\', r'\\').replaceAll('"', '');

  void _putCache(String key, Object? value, DateTime expiresAt) {
    if (maxCacheEntries <= 0) return;
    _cache.remove(key);
    while (_cache.length >= maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = _CacheEntry<Object?>(expiresAt, value);
  }

  static String _songKey(String artist, String title) =>
      '${normalizeLookupText(artist)}|${normalizeLookupText(title)}';

  static bool _artistMatchesSeed(String candidateArtist, String seedArtist) {
    final seedNorm = normalizeLookupText(seedArtist);
    final candNorm = normalizeLookupText(candidateArtist);
    if (seedNorm.isEmpty || candNorm.isEmpty) return false;
    if (candNorm == seedNorm) return true;
    final seedTokens = splitArtistTagValues(seedArtist)
        .map(normalizeLookupText)
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final candTokens = splitArtistTagValues(candidateArtist)
        .map(normalizeLookupText)
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final candSet = candTokens.toSet();
    if (seedTokens.any(candSet.contains)) return true;
    return seedTokens.isNotEmpty &&
        seedTokens.first.length >= 4 &&
        candTokens.isNotEmpty &&
        candTokens.first == seedTokens.first;
  }

  static final RegExp _quotedSubtitlePattern = RegExp(
    r'["\u201c\u201d][^"\u201c\u201d]*["\u201c\u201d]',
  );
  static final RegExp _bracketSubtitlePattern = RegExp(
    r'\s*(?:\([^)]*\)|\[[^\]]*\])',
  );
  static final RegExp _genericSubtitleNoisePattern = RegExp(
    r'^(?:feat\.?|ft\.?|with|remix|remaster(?:ed)?|live|acoustic|instrumental|karaoke|radio edit|edit|extended|original mix|version|ver\.?|slowed|sped up|speed up|reverb|nightcore|mono|stereo|deluxe|bonus track|explicit|clean|demo|\d{4}\s+remaster(?:ed)?)\b',
    caseSensitive: false,
  );

  static String _cleanSeedTitleForLookup(String rawTitle) {
    final cleaned = rawTitle
        .replaceAll(_bracketSubtitlePattern, ' ')
        .replaceAll(_quotedSubtitlePattern, ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned.isNotEmpty ? cleaned : rawTitle.trim();
  }

  static String _extractFranchiseHint(String rawTitle) {
    final parts = <String>[];
    for (final m in _quotedSubtitlePattern.allMatches(rawTitle)) {
      final inner =
          m.group(0)?.replaceAll(RegExp(r'["\u201c\u201d]'), '').trim() ?? '';
      if (inner.length >= 3 && !_genericSubtitleNoisePattern.hasMatch(inner)) {
        parts.add(inner);
      }
    }
    for (final m in _bracketSubtitlePattern.allMatches(rawTitle)) {
      final inner =
          m.group(0)?.replaceAll(RegExp(r'[\(\)\[\]]'), '').trim() ?? '';
      if (inner.length >= 3 && !_genericSubtitleNoisePattern.hasMatch(inner)) {
        parts.add(inner);
      }
    }
    return parts
        .join(' ')
        .replaceAll(RegExp(r'[:\-]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static bool _looksLikeSoundtrack(String title, String album) {
    final lower = '$title $album'.toLowerCase();
    return lower.contains('ost') ||
        lower.contains('soundtrack') ||
        lower.contains('bande originale') ||
        lower.contains('motion picture') ||
        lower.contains('anime') ||
        lower.contains('arc') ||
        lower.contains('theme') ||
        lower.contains('chainsaw') ||
        lower.contains('cyberpunk') ||
        lower.contains('edgerunner') ||
        lower.contains('jujutsu') ||
        lower.contains('original score');
  }

  static bool _titleMatchesSeed(String candidateTitle, String seedTitle) {
    final seedNorm = normalizeLookupText(seedTitle);
    final candNorm = normalizeLookupText(candidateTitle);
    if (seedNorm.isEmpty || candNorm.isEmpty) return false;
    if (candNorm == seedNorm) return true;
    final cleanSeed = normalizeLookupText(_cleanSeedTitleForLookup(seedTitle));
    final cleanCand = normalizeLookupText(
      _cleanSeedTitleForLookup(candidateTitle),
    );
    return cleanSeed.isNotEmpty && cleanCand == cleanSeed;
  }

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const <String>[];
    return <String>[
      for (final item in raw)
        if (item != null) item.toString(),
    ];
  }
}
