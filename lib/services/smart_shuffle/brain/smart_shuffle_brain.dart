import 'dart:async';
import 'dart:math' as math;

import 'package:mornye/services/smart_shuffle/brain/byok_ai_curator.dart';
import 'package:mornye/services/smart_shuffle/brain/deezer_listenbrainz_source.dart';
import 'package:mornye/services/smart_shuffle/brain/local_taste_profiler.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_interfaces.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/services/sqlite_helpers.dart' show normalizeLookupText;
import 'package:mornye/utils/artist_utils.dart';
import 'package:mornye/utils/logger.dart';

final AppLogger _log = AppLogger('SmartShuffleBrain');

/// Concrete [SmartShuffleBrainInterface] combining zero-key similarity graph
/// discovery (Deezer + ListenBrainz), local taste & feedback scoring,
/// optional BYOK AI reranking/playlist generation, and Mornye library/network/
/// extension resolution.
class SmartShuffleBrain implements SmartShuffleBrainInterface {
  SmartShuffleBrain({
    DeezerListenBrainzSource? graphSource,
    LocalTasteProfiler? tasteProfiler,
    ByokAiCurator? aiCurator,
    MornyeTrackResolverBridge? resolver,
    DateTime Function()? now,
  }) : _graphSource = graphSource ?? DeezerListenBrainzSource(),
       _ownsGraphSource = graphSource == null,
       _tasteProfiler = tasteProfiler ?? LocalTasteProfiler(),
       _aiCurator = aiCurator ?? ByokAiCurator(),
       _ownsAiCurator = aiCurator == null,
       _resolver = resolver,
       _now = now ?? DateTime.now;

  final DeezerListenBrainzSource _graphSource;
  final bool _ownsGraphSource;
  final LocalTasteProfiler _tasteProfiler;
  final ByokAiCurator _aiCurator;
  final bool _ownsAiCurator;
  final MornyeTrackResolverBridge? _resolver;
  final DateTime Function() _now;

  DeezerListenBrainzSource get graphSource => _graphSource;
  LocalTasteProfiler get tasteProfiler => _tasteProfiler;
  ByokAiCurator get aiCurator => _aiCurator;

  void close() {
    if (_ownsGraphSource) _graphSource.close();
    if (_ownsAiCurator) _aiCurator.close();
  }

  @override
  Future<TasteProfileSummary> buildTasteProfile({
    int maxRecentTracks = 30,
    int lookbackDays = 30,
  }) {
    return _tasteProfiler.buildSummary(
      maxRecentTracks: maxRecentTracks,
      lookbackDays: lookbackDays,
    );
  }

  @override
  Future<void> recordFeedback(TrackFeedbackEvent event) {
    return _tasteProfiler.recordFeedback(event);
  }

  @override
  Future<void> clearHistory() async {
    await _tasteProfiler.clear();
    _graphSource.clearCache();
  }

  @override
  Future<List<SmartShuffleCandidate>> pickNextTracks({
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcomingQueue,
    required SmartShuffleConfig config,
    int count = 5,
    String vibeSteering = '',
  }) async {
    if (count <= 0) return const <SmartShuffleCandidate>[];

    await _tasteProfiler.initialize();
    final tasteProfile = await _tasteProfiler.buildSummary(
      maxRecentTracks: 25,
      lookbackDays: 30,
    );

    final excludedTrackKeys = <String>{
      if (currentTrack != null && currentTrack.trackKey.isNotEmpty)
        currentTrack.trackKey,
      for (final item in recentHistory)
        if (item.trackKey.isNotEmpty) item.trackKey,
      for (final item in upcomingQueue)
        if (item.trackKey.isNotEmpty) item.trackKey,
    };
    final excludedSongKeys = <String>{
      if (currentTrack != null)
        _songKey(currentTrack.artist, currentTrack.title),
      for (final item in recentHistory) _songKey(item.artist, item.title),
      for (final item in upcomingQueue) _songKey(item.artist, item.title),
    };

    // Gather session-anchored pools first so older history cannot bleed into
    // an active session; only fall back to all-time top artists on cold start.
    final poolFutures = <Future<List<SmartShuffleCandidate>>>[];
    final hasSessionAnchor =
        currentTrack != null || recentHistory.isNotEmpty;

    final resolver = _resolver;
    if (resolver != null) {
      if (!hasSessionAnchor) {
        poolFutures.add(_safeFetch(() => resolver.queryLocalLibrary(limit: 40)));
        for (final topArtist in tasteProfile.topArtists.take(2)) {
          poolFutures.add(
            _safeFetch(
              () => resolver.queryLocalLibrary(artist: topArtist, limit: 12),
            ),
          );
        }
      }
      final seedIsMashupOrEdit =
          currentTrack != null &&
          SmartShuffleCandidate.isMashupOrEditTitle(currentTrack.title);
      if (currentTrack != null &&
          !seedIsMashupOrEdit &&
          currentTrack.artist.trim().isNotEmpty) {
        poolFutures.add(
          _safeFetch(
            () => resolver.queryLocalLibrary(
              artist: currentTrack.artist,
              limit: 12,
            ),
          ),
        );
      } else if (seedIsMashupOrEdit) {
        for (final comp in SmartShuffleCandidate.extractMashupOrEditComponents(
          currentTrack.title,
        ).take(2)) {
          poolFutures.add(
            _safeFetch(() => resolver.queryLocalLibrary(query: comp, limit: 8)),
          );
        }
      }
      if (currentTrack != null &&
          currentTrack.genre != null &&
          currentTrack.genre!.trim().isNotEmpty) {
        poolFutures.add(
          _safeFetch(
            () => resolver.queryLocalLibrary(
              genre: currentTrack.genre,
              limit: 18,
            ),
          ),
        );
      }
      if (config.allowRemoteDiscovery && currentTrack != null) {
        final effectiveSeed = seedIsMashupOrEdit
            ? currentTrack.copyWith(
                title: SmartShuffleCandidate.extractMashupOrEditComponents(
                  currentTrack.title,
                ).join(' '),
                artist: '',
              )
            : currentTrack;
        final seeds = <SmartShuffleCandidate>[
          effectiveSeed,
          ...recentHistory.take(2),
        ];
        poolFutures.add(
          _safeFetch(
            () => resolver.getRelatedFromExtensions(seeds: seeds, limit: 24),
          ),
        );
        if (seedIsMashupOrEdit) {
          final comps = SmartShuffleCandidate.extractMashupOrEditComponents(
            currentTrack.title,
          );
          if (comps.isNotEmpty) {
            poolFutures.add(
              _safeFetch(
                () => resolver.searchExtensions(
                  query: '${comps.first} slowed',
                  limit: 8,
                ),
              ),
            );
            if (comps.length >= 2) {
              poolFutures.add(
                _safeFetch(
                  () => resolver.searchExtensions(
                    query: '${comps.join(' ')} mashup',
                    limit: 8,
                  ),
                ),
              );
            }
          }
        }
        if (!seedIsMashupOrEdit && currentTrack.artist.trim().isNotEmpty) {
          poolFutures.add(
            _safeFetch(
              () => resolver.queryNetworkServers(
                query: currentTrack.artist,
                limit: 12,
              ),
            ),
          );
        }
      }
    }

    if (config.allowRemoteDiscovery) {
      final seed = _pickGraphSeed(currentTrack, recentHistory, tasteProfile);
      if (seed.artist.isNotEmpty || seed.title.isNotEmpty) {
        poolFutures.add(
          _safeFetch(
            () => _graphSource.fetchSimilarTracks(
              artist: seed.artist,
              title: seed.title,
              isrc: seed.isrc,
              limit: 25,
            ),
          ),
        );
      }
      if (!hasSessionAnchor && tasteProfile.topArtists.isNotEmpty) {
        poolFutures.add(
          _safeFetch(
            () => _graphSource.fetchSimilarTracks(
              artist: tasteProfile.topArtists.first,
              limit: 12,
            ),
          ),
        );
      }
    }

    final webContextFuture =
        (config.allowRemoteDiscovery && currentTrack != null)
        ? _graphSource.fetchSeedWebContext(
            artist: currentTrack.artist,
            title: currentTrack.title,
            isrc: currentTrack.isrc,
          )
        : Future<Map<String, Object?>>.value(const <String, Object?>{});

    final (batches, earlyWebContext) = await (
      poolFutures.isEmpty
          ? Future<List<List<SmartShuffleCandidate>>>.value(
              const <List<SmartShuffleCandidate>>[],
            )
          : Future.wait(poolFutures),
      webContextFuture,
    ).wait;

    final seedBpm =
        (earlyWebContext['bpm'] as num?)?.round() ??
        (currentTrack?.extra['bpm'] as num?)?.round();

    // Merge and deduplicate candidates while preserving local playable paths
    // and propagating graph similarity scores onto matching owned tracks.
    final merged = <String, _ScoredEntry>{};
    for (final batch in batches) {
      for (final candidate in batch) {
        if (candidate.title.trim().isEmpty || candidate.artist.trim().isEmpty) {
          continue;
        }
        if (candidate.trackKey.isNotEmpty &&
            excludedTrackKeys.contains(candidate.trackKey)) {
          continue;
        }
        final songKey = _songKey(candidate.artist, candidate.title);
        if (songKey == '|' || excludedSongKeys.contains(songKey)) continue;
        if (_tasteProfiler.isBlacklisted(candidate)) continue;

        final existing = merged[songKey];
        if (existing == null) {
          merged[songKey] = _ScoredEntry(
            candidate: candidate,
            graphScore: _extractGraphScore(candidate),
          );
        } else {
          merged[songKey] = _mergeScoredEntries(existing, candidate);
        }
      }
    }

    if (merged.isEmpty &&
        (currentTrack == null || config.aiProvider == AiProviderType.none)) {
      return const <SmartShuffleCandidate>[];
    }

    final now = _now();
    var scored = <SmartShuffleCandidate>[];
    for (final entry in merged.values) {
      final candidate = entry.candidate;
      final tasteScore = _tasteProfiler.scoreCandidate(
        candidate,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        at: now,
      );
      final sessionResonance = _sessionResonance(
        candidate,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        discoveryLevel: config.discoveryLevel,
      );
      final sanity = _sessionSanityAdjustment(
        candidate,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        seedBpm: seedBpm,
      );
      final availabilityBonus = switch (candidate.origin) {
        CandidateOrigin.localLibrary => 0.06,
        CandidateOrigin.downloadHistory => 0.05,
        CandidateOrigin.networkServer => 0.03,
        CandidateOrigin.extension => 0.0,
      };
      final vibeAdjust = _vibeSteeringAdjustment(
        candidate,
        vibeSteering: vibeSteering,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        tasteProfile: tasteProfile,
      );
      if (vibeAdjust < -5.0) continue;
      final popularityBias = _popularityAndAntiFillerBias(
        candidate,
        currentTrack: currentTrack,
        discoveryLevel: config.discoveryLevel,
      );
      // Session context dominates (~85%); all-time history is a ~15% tie-breaker.
      final sessionScore =
          (entry.graphScore * 0.55 + sessionResonance * 0.45) * 0.85;
      final historyTieBreaker = tasteScore.clamp(0.0, 1.0) * 0.15;
      final composite =
          sessionScore +
          historyTieBreaker +
          availabilityBonus +
          sanity +
          vibeAdjust +
          popularityBias;
      final reason =
          candidate.reason ??
          _defaultReason(
            candidate: candidate,
            currentTrack: currentTrack,
            tasteScore: tasteScore,
          );
      scored.add(candidate.copyWith(score: composite, reason: reason));
    }

    scored.sort((a, b) => b.score.compareTo(a.score));

    // Optional BYOK AI primary vibe generator & reranker with live web grounding.
    if (config.aiProvider != AiProviderType.none) {
      final extensionSamples = <String>[
        for (final c in scored)
          if (c.origin == CandidateOrigin.extension &&
              !c.extra.containsKey('graphSources'))
            '${c.title} - ${c.artist}',
      ].take(6).toList(growable: false);
      final webContext = <String, Object?>{
        ...earlyWebContext,
        if (extensionSamples.isNotEmpty) 'extensionRelated': extensionSamples,
      };
      final todayVibe = _tasteProfiler.todayVibeTracks(limit: 6, at: now);

      final hydrated = await _aiCurator.rerankAndExpandCandidates(
        currentTrack: currentTrack,
        candidates: scored,
        tasteProfile: tasteProfile,
        config: config,
        timeOfDay: _tasteProfiler.currentTimeBucket(now),
        recentHistory: recentHistory,
        count: count.clamp(12, 15),
        blockedArtists: _tasteProfiler.blacklistedArtists,
        blockedSongKeys: <String>{
          ..._tasteProfiler.blacklistedTracks,
          ...excludedSongKeys,
        },
        vibeSteering: vibeSteering,
        webContext: webContext,
        todayVibe: todayVibe,
      );
      scored = await _postFilterAndGroundAiPicks(
        hydrated,
        excludedTrackKeys: excludedTrackKeys,
        excludedSongKeys: excludedSongKeys,
        resolver: resolver,
        allowRemoteGrounding: config.allowRemoteDiscovery,
      );
    }

    final effectiveConfig = vibeSteering == 'moreLikeThis'
        ? config.copyWith(discoveryLevel: 0.15)
        : vibeSteering == 'newArtists'
        ? config.copyWith(discoveryLevel: 1.0)
        : config;
    final dilution = _applyDilutionAndCooldown(
      scored,
      count: count,
      config: effectiveConfig,
      currentTrack: currentTrack,
      recentHistory: recentHistory,
      upcomingQueue: upcomingQueue,
      tasteProfile: tasteProfile,
    );
    SmartShuffleDebugLog.instance.log(
      'Brain',
      'Session="${currentTrack?.title ?? "cold"}" (${config.discoveryLabel}) '
          '-> ${dilution.tracks.length} tracks '
          '[core=${dilution.core}, fresh=${dilution.fresh}, '
          'drift=${dilution.drift}, cooldownSkips=${dilution.cooldownSkips}]',
    );
    return dilution.tracks;
  }

  @override
  Future<SmartPlaylist> generatePlaylist({
    required String prompt,
    required SmartShuffleConfig config,
    int targetCount = 20,
  }) async {
    final playlists = await generatePlaylists(
      prompt: prompt,
      config: config,
      playlistCount: 1,
      tracksPerPlaylist: targetCount,
    );
    if (playlists.isNotEmpty) return playlists.first;
    return SmartPlaylist(
      id: 'smart_${_now().millisecondsSinceEpoch}',
      title: prompt.trim().isEmpty ? 'Smart Mix' : prompt.trim(),
      prompt: prompt,
      description: 'No matching tracks available yet',
      tracks: const <SmartShuffleCandidate>[],
      createdAt: _now(),
      providerUsed: AiProviderType.none,
    );
  }

  /// Generates 1-4 personalized smart playlists (e.g. Daily Mix, Discover
  /// Weekly, Mood Mix, Deep Cuts) for the "For You - AI Playlists" view.
  Future<List<SmartPlaylist>> generatePlaylists({
    String prompt = '',
    required SmartShuffleConfig config,
    int playlistCount = 4,
    int tracksPerPlaylist = 15,
  }) async {
    await _tasteProfiler.initialize();
    final tasteProfile = await _tasteProfiler.buildSummary(
      maxRecentTracks: 30,
      lookbackDays: 30,
    );
    final seedPool = await _gatherSeedPool(
      prompt: prompt,
      tasteProfile: tasteProfile,
      config: config,
    );

    final playlists = await _aiCurator.generateSmartPlaylists(
      tasteProfile: tasteProfile,
      seedCandidates: seedPool,
      config: config,
      prompt: prompt,
      timeOfDay: _tasteProfiler.currentTimeBucket(_now()),
      playlistCount: playlistCount,
      tracksPerPlaylist: tracksPerPlaylist,
      blockedArtists: _tasteProfiler.blacklistedArtists,
      blockedSongKeys: _tasteProfiler.blacklistedTracks,
    );

    return _resolveOwnedTracksInPlaylists(playlists);
  }

  Future<List<SmartShuffleCandidate>> _gatherSeedPool({
    required String prompt,
    required TasteProfileSummary tasteProfile,
    required SmartShuffleConfig config,
  }) async {
    final futures = <Future<List<SmartShuffleCandidate>>>[];
    final cleanPrompt = prompt.trim();
    final resolver = _resolver;

    if (resolver != null) {
      futures.add(_safeFetch(() => resolver.queryLocalLibrary(limit: 50)));
      if (cleanPrompt.isNotEmpty) {
        futures.add(
          _safeFetch(
            () => resolver.queryLocalLibrary(query: cleanPrompt, limit: 30),
          ),
        );
      }
      for (final artist in tasteProfile.topArtists.take(3)) {
        futures.add(
          _safeFetch(
            () => resolver.queryLocalLibrary(artist: artist, limit: 10),
          ),
        );
      }
      if (config.allowRemoteDiscovery && cleanPrompt.isNotEmpty) {
        futures.add(
          _safeFetch(
            () => resolver.searchExtensions(query: cleanPrompt, limit: 15),
          ),
        );
        futures.add(
          _safeFetch(
            () => resolver.queryNetworkServers(query: cleanPrompt, limit: 15),
          ),
        );
      }
    }

    if (config.allowRemoteDiscovery) {
      if (cleanPrompt.isNotEmpty) {
        futures.add(
          _safeFetch(() => _graphSource.searchTracks(cleanPrompt, limit: 15)),
        );
      }
      for (final artist in tasteProfile.topArtists.take(2)) {
        futures.add(
          _safeFetch(
            () => _graphSource.fetchSimilarTracks(artist: artist, limit: 18),
          ),
        );
      }
    }

    final batches = futures.isEmpty
        ? const <List<SmartShuffleCandidate>>[]
        : await Future.wait(futures);

    final merged = <String, _ScoredEntry>{};
    for (final batch in batches) {
      for (final candidate in batch) {
        if (candidate.title.trim().isEmpty || candidate.artist.trim().isEmpty) {
          continue;
        }
        if (_tasteProfiler.isBlacklisted(candidate)) continue;
        final key = _songKey(candidate.artist, candidate.title);
        if (key == '|') continue;
        final existing = merged[key];
        if (existing == null) {
          merged[key] = _ScoredEntry(
            candidate: candidate,
            graphScore: _extractGraphScore(candidate),
          );
        } else {
          merged[key] = _mergeScoredEntries(existing, candidate);
        }
      }
    }

    final now = _now();
    final list = <SmartShuffleCandidate>[
      for (final entry in merged.values)
        entry.candidate.copyWith(
          score:
              entry.graphScore * 0.5 +
              _tasteProfiler.scoreCandidate(entry.candidate, at: now) * 0.6 +
              (entry.candidate.origin == CandidateOrigin.localLibrary ? 0.12 : 0.0),
        ),
    ]..sort((a, b) => b.score.compareTo(a.score));
    return list;
  }

  Future<List<SmartShuffleCandidate>> _postFilterAndGroundAiPicks(
    List<SmartShuffleCandidate> candidates, {
    required Set<String> excludedTrackKeys,
    required Set<String> excludedSongKeys,
    required MornyeTrackResolverBridge? resolver,
    bool allowRemoteGrounding = false,
  }) async {
    final preFiltered = <SmartShuffleCandidate>[];
    final seen = <String>{};

    for (final item in candidates) {
      if (item.title.trim().isEmpty || item.artist.trim().isEmpty) continue;
      if (item.trackKey.isNotEmpty && excludedTrackKeys.contains(item.trackKey)) {
        continue;
      }
      final key = _songKey(item.artist, item.title);
      if (key == '|' || excludedSongKeys.contains(key) || !seen.add(key)) {
        continue;
      }
      if (_tasteProfiler.isBlacklisted(item)) continue;
      preFiltered.add(item);
    }

    if (resolver == null) return preFiltered;

    // Ground AI discoveries concurrently against local library + fast catalog
    // search so hallucinated/non-existent tracks are filtered out before
    // stalling the downloader.
    final unverifiedAiIndices = <int>[
      for (var i = 0; i < preFiltered.length; i++)
        if (preFiltered[i].source.isEmpty &&
            preFiltered[i].extra['aiSuggested'] == true)
          i,
    ].take(8).toList(growable: false);

    if (unverifiedAiIndices.isEmpty) return preFiltered;

    final groundedMap = <int, SmartShuffleCandidate?>{};
    await Future.wait(
      unverifiedAiIndices.map((idx) async {
        final item = preFiltered[idx];
        final local = await _matchLocalIfOwned(item, resolver);
        if (local.source.isNotEmpty) {
          groundedMap[idx] = local;
          return;
        }
        if (!allowRemoteGrounding) {
          groundedMap[idx] = item;
          return;
        }
        var hits = await _safeFetch(
          () => resolver.searchExtensions(
            query: '${item.title} ${item.artist}',
            limit: 5,
          ),
        );
        var matched = _pickGroundedCatalogHit(item, hits);
        if (matched == null &&
            normalizeLookupText(item.title).split(' ').length >= 2 &&
            item.title.trim().length >= 12) {
          hits = await _safeFetch(
            () => resolver.searchExtensions(query: item.title, limit: 5),
          );
          matched = _pickGroundedCatalogHit(item, hits);
        }
        if (matched == null) {
          groundedMap[idx] = null;
          return;
        }
        groundedMap[idx] = matched.copyWith(
          score: item.score,
          reason: item.reason ?? matched.reason,
          extra: <String, dynamic>{
            ...item.extra,
            ...matched.extra,
            'aiVerified': true,
          },
        );
      }),
    );

    final out = <SmartShuffleCandidate>[];
    var groundedCount = 0;
    var droppedCount = 0;
    for (var i = 0; i < preFiltered.length; i++) {
      if (groundedMap.containsKey(i)) {
        final resolved = groundedMap[i];
        if (resolved == null) {
          droppedCount++;
          continue;
        }
        groundedCount++;
        if (resolved.trackKey.isNotEmpty &&
            excludedTrackKeys.contains(resolved.trackKey)) {
          continue;
        }
        out.add(resolved);
      } else {
        out.add(preFiltered[i]);
      }
    }
    if (groundedCount > 0 || droppedCount > 0) {
      SmartShuffleDebugLog.instance.log(
        'AI',
        'Catalog grounded $groundedCount/${groundedCount + droppedCount} AI pick(s) (dropped $droppedCount unverified)',
      );
    }
    return out;
  }

  static SmartShuffleCandidate? _pickGroundedCatalogHit(
    SmartShuffleCandidate target,
    List<SmartShuffleCandidate> hits,
  ) {
    if (hits.isEmpty) return null;
    final targetTitle = normalizeLookupText(
      target.title.replaceAll(RegExp(r'\s*[\(\[].*?[\)\]]'), ' '),
    );
    final targetArtist = _primaryArtistKey(target.artist);
    final distinctiveTitle =
        targetTitle.split(' ').where((w) => w.isNotEmpty).length >= 2 &&
        targetTitle.length >= 12;

    SmartShuffleCandidate? titleFallback;
    for (final hit in hits) {
      final hitTitle = normalizeLookupText(
        hit.title.replaceAll(RegExp(r'\s*[\(\[].*?[\)\]]'), ' '),
      );
      if (targetTitle.isEmpty || hitTitle != targetTitle) continue;
      final hitArtist = _primaryArtistKey(hit.artist);
      if (targetArtist.isEmpty ||
          hitArtist == targetArtist ||
          (targetArtist.length >= 4 && hitArtist.contains(targetArtist)) ||
          (hitArtist.length >= 4 && targetArtist.contains(hitArtist)) ||
          _withinOneCharTypo(hitArtist, targetArtist)) {
        return hit;
      }
      if (distinctiveTitle && titleFallback == null) {
        titleFallback = hit;
      }
    }
    return titleFallback;
  }

  static bool _withinOneCharTypo(String a, String b) {
    if (a.isEmpty || b.isEmpty) return false;
    final minLen = math.min(a.length, b.length);
    if (minLen < 4 || (a.length - b.length).abs() > 1) return false;
    var i = 0;
    var j = 0;
    var edits = 0;
    while (i < a.length && j < b.length) {
      if (a[i] == b[j]) {
        i++;
        j++;
      } else {
        edits++;
        if (edits > 1) return false;
        if (a.length > b.length) {
          i++;
        } else if (b.length > a.length) {
          j++;
        } else {
          i++;
          j++;
        }
      }
    }
    if (i < a.length || j < b.length) edits++;
    return edits <= 1;
  }

  Future<List<SmartPlaylist>> _resolveOwnedTracksInPlaylists(
    List<SmartPlaylist> playlists,
  ) async {
    final resolver = _resolver;
    if (resolver == null) return playlists;

    var localLookups = 0;
    final updated = <SmartPlaylist>[];
    for (final playlist in playlists) {
      final resolvedTracks = <SmartShuffleCandidate>[];
      final seen = <String>{};
      for (var track in playlist.tracks) {
        final key = _songKey(track.artist, track.title);
        if (key == '|' || !seen.add(key)) continue;
        if (_tasteProfiler.isBlacklisted(track)) continue;

        if (track.source.isEmpty && localLookups < 12) {
          localLookups++;
          track = await _matchLocalIfOwned(track, resolver);
        }
        resolvedTracks.add(track);
      }
      updated.add(playlist.copyWith(tracks: resolvedTracks));
    }
    return updated;
  }

  Future<SmartShuffleCandidate> _matchLocalIfOwned(
    SmartShuffleCandidate candidate,
    MornyeTrackResolverBridge resolver,
  ) async {
    final hits = await _safeFetch(
      () => resolver.queryLocalLibrary(
        query: '${candidate.title} ${candidate.artist}',
        limit: 4,
      ),
    );
    final targetKey = _songKey(candidate.artist, candidate.title);
    for (final hit in hits) {
      if (_songKey(hit.artist, hit.title) == targetKey) {
        return hit.copyWith(
          score: candidate.score,
          reason: candidate.reason ?? hit.reason,
        );
      }
    }
    return candidate;
  }

  static double _popularityAndAntiFillerBias(
    SmartShuffleCandidate candidate, {
    required SmartShuffleCandidate? currentTrack,
    required double discoveryLevel,
  }) {
    // Deep Explore seeks obscure deep cuts; Familiar & Balanced favor popular,
    // high-replay songs and penalize obscure background/OST filler.
    if (discoveryLevel > 0.67) return 0.0;
    final scale = (1.0 - discoveryLevel / 0.70).clamp(0.35, 1.0);
    var bias = 0.0;

    final rank = (candidate.extra['deezerRank'] as num?)?.toInt();
    if (rank != null && rank > 0) {
      if (rank >= 700000) {
        bias += 0.24 * scale;
      } else if (rank >= 400000) {
        bias += 0.16 * scale;
      } else if (rank >= 150000) {
        bias += 0.08 * scale;
      } else if (rank < 80000) {
        bias -= 0.16 * scale;
      }
    }

    final isSeedAmbientOrScore = _isSeedAmbientOrScore(currentTrack);
    final candText =
        '${candidate.title} ${candidate.album} ${candidate.genre ?? ''}'
            .toLowerCase();
    if (!isSeedAmbientOrScore) {
      if (_fillerWords.any(candText.contains)) {
        bias -= 0.26 * scale;
      }
      final candDuration = candidate.durationMs;
      final seedDuration = currentTrack?.durationMs;
      if (candDuration != null &&
          candDuration > 0 &&
          candDuration < 110000 &&
          (seedDuration == null || seedDuration >= 140000)) {
        bias -= 0.24 * scale;
      }
    } else if (_seedAmbientOrScoreWords.any(candText.contains) &&
        (candidate.extra['coOccurrenceSource'] == 'album' ||
            candidate.extra['coOccurrenceSource'] == 'playlist' ||
            candidate.extra['aiSuggested'] == true)) {
      // OST / ambient / score seeds welcome mood-aligned same-album/playlist picks.
      bias += 0.12 * scale;
    }
    return bias;
  }

  static const List<String> _fillerWords = <String>[
    'soundtrack',
    'original score',
    'motion picture',
    ' ost',
    'bgm',
    'instrumental version',
    'karaoke',
    'interlude',
    'skit',
    'intro',
    'outro',
    'reprise',
  ];

  static const List<String> _seedAmbientOrScoreWords = <String>[
    ..._fillerWords,
    'instrumental',
    'ambient',
    'theme',
    'score',
    'lullaby',
    'suite',
    'overture',
  ];

  static bool _isSeedAmbientOrScore(SmartShuffleCandidate? currentTrack) {
    if (currentTrack == null) return false;
    final seedText =
        '${currentTrack.title} ${currentTrack.album} ${currentTrack.genre ?? ''}'
            .toLowerCase();
    return _seedAmbientOrScoreWords.any(seedText.contains);
  }

  static double _vibeSteeringAdjustment(
    SmartShuffleCandidate candidate, {
    required String vibeSteering,
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    required TasteProfileSummary tasteProfile,
  }) {
    if (vibeSteering.isEmpty) return 0.0;
    final candText =
        '${candidate.title} ${candidate.genre ?? ''} ${candidate.reason ?? ''}'
            .toLowerCase();
    final candArtist = _primaryArtistKey(candidate.artist);
    switch (vibeSteering) {
      case 'newArtists':
        final knownArtists = <String>{
          if (currentTrack != null) _primaryArtistKey(currentTrack.artist),
          for (final h in recentHistory) _primaryArtistKey(h.artist),
          for (final a in tasteProfile.topArtists) normalizeLookupText(a),
        }..remove('');
        if (candArtist.isNotEmpty && knownArtists.contains(candArtist)) {
          return -10.0;
        }
        return 0.20;
      case 'moreChill':
        const chillWords = <String>[
          'chill',
          'acoustic',
          'ambient',
          'lofi',
          'lo-fi',
          'slowed',
          'soft',
          'mellow',
          'piano',
          'calm',
        ];
        const hypeWords = <String>[
          'phonk',
          'hardstyle',
          'metal',
          'nightcore',
          'sped up',
        ];
        var adj = 0.0;
        if (chillWords.any(candText.contains)) adj += 0.25;
        if (hypeWords.any(candText.contains)) adj -= 0.30;
        return adj;
      case 'higherEnergy':
        const energyWords = <String>[
          'hyperpop',
          'phonk',
          'dance',
          'electronic',
          'club',
          'remix',
          'upbeat',
          'energetic',
          'fast',
          'pop',
        ];
        const calmWords = <String>['ambient', 'sleep', 'meditation', 'lullaby'];
        var adj = 0.0;
        if (energyWords.any(candText.contains)) adj += 0.25;
        if (calmWords.any(candText.contains)) adj -= 0.30;
        return adj;
      case 'moreLikeThis':
        final currGenre = normalizeLookupText(currentTrack?.genre);
        final candGenre = normalizeLookupText(candidate.genre);
        if (currGenre.isNotEmpty &&
            candGenre.isNotEmpty &&
            (candGenre.contains(currGenre) || currGenre.contains(candGenre))) {
          return 0.25;
        }
        return 0.0;
      default:
        return 0.0;
    }
  }

  static double _sessionResonance(
    SmartShuffleCandidate candidate, {
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    double discoveryLevel = 0.5,
  }) {
    if (currentTrack == null && recentHistory.isEmpty) return 0.35;
    var resonance = 0.0;
    final candGenre = normalizeLookupText(candidate.genre);
    final currGenre = normalizeLookupText(currentTrack?.genre);
    if (candGenre.isNotEmpty && currGenre.isNotEmpty) {
      if (candGenre == currGenre ||
          candGenre.contains(currGenre) ||
          currGenre.contains(candGenre)) {
        resonance += 0.45;
      }
    }
    final candArtist = _primaryArtistKey(candidate.artist);
    final currArtist = _primaryArtistKey(currentTrack?.artist ?? '');
    final isOstOrAmbient = _isSeedAmbientOrScore(currentTrack);
    final coSource = candidate.extra['coOccurrenceSource']?.toString();
    final isMoodCoOccurrence =
        coSource == 'album' ||
        coSource == 'playlist' ||
        candidate.extra['aiSuggested'] == true ||
        candidate.extra['aiVerified'] == true ||
        !candidate.extra.containsKey('fromArtistGraph');
    if (candArtist.isNotEmpty &&
        candArtist == currArtist &&
        isMoodCoOccurrence) {
      resonance += isOstOrAmbient ? 0.28 : 0.06;
    }
    if (coSource == 'playlist') {
      resonance += 0.35;
    } else if (coSource == 'album' &&
        (isOstOrAmbient || discoveryLevel <= 0.35)) {
      resonance += 0.35;
    }
    if (candidate.extra['aiSuggested'] == true ||
        candidate.extra['aiVerified'] == true) {
      resonance += 0.45;
    }
    if (candidate.extra.containsKey('graphSources') &&
        candidate.extra['fromArtistGraph'] != true) {
      resonance += 0.30;
    }
    return resonance.clamp(0.0, 1.0);
  }

  static double _sessionSanityAdjustment(
    SmartShuffleCandidate candidate, {
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    int? seedBpm,
  }) {
    final text =
        '${candidate.title} ${candidate.album} ${candidate.artist}'.toLowerCase();
    final sessionText =
        '${currentTrack?.title ?? ''} ${currentTrack?.album ?? ''} ${currentTrack?.artist ?? ''}';
    final sessionLower = sessionText.toLowerCase();
    const nonMusicKeywords = <String>[
      'documentary',
      'documentaire',
      'podcast',
      'interview',
      'audiobook',
      'episode ',
    ];
    final isSessionNonMusic = nonMusicKeywords.any(
      (k) => sessionLower.contains(k),
    );
    if (!isSessionNonMusic && nonMusicKeywords.any(text.contains)) {
      return -0.75;
    }
    var adjust = 0.0;
    if (currentTrack != null) {
      final sessionHasNonLatin = _hasNonLatinScript(sessionText);
      final candHasNonLatin = _hasNonLatinScript(
        '${candidate.title} ${candidate.artist}',
      );
      if (!sessionHasNonLatin && candHasNonLatin) {
        adjust -= 0.45;
      }
    }

    // BPM / sonic-energy guard for slow, quiet, piano, or ambient seeds.
    const quietSeedCueWords = <String>[
      'piano',
      'ambient',
      'lullaby',
      'sleep',
      'soft',
      'chill',
      'acoustic',
      'calm',
      'nocturne',
      'ballad',
      'solo',
      'quiet',
      'serenade',
      'sad',
      'melanchol',
      'ost',
      'soundtrack',
    ];
    const highEnergyActionWords = <String>[
      'overture',
      'battle',
      'fight',
      'chase',
      'boss',
      'hell',
      'ping pong',
      'rage',
      'war ',
      'march',
      'metal',
      'punk',
      'phonk',
      'hardstyle',
      'dubstep',
      'club',
      'party',
      'rave',
      'beast',
      'attack',
      'frenzy',
      'chaos',
    ];
    final isQuietOrSlowSeed =
        (seedBpm != null && seedBpm > 0 && seedBpm < 105) ||
        quietSeedCueWords.any(sessionLower.contains);
    if (isQuietOrSlowSeed) {
      final candBpm = (candidate.extra['bpm'] as num?)?.round();
      if (candBpm != null && candBpm >= 128) {
        adjust -= 0.55;
      } else if (seedBpm != null &&
          seedBpm > 0 &&
          candBpm != null &&
          candBpm > 0 &&
          candBpm - seedBpm >= 42) {
        adjust -= 0.45;
      }
      for (final word in highEnergyActionWords) {
        if (text.contains(word) && !sessionLower.contains(word)) {
          adjust -= 0.60;
          break;
        }
      }
    }
    if (currentTrack != null &&
        SmartShuffleCandidate.isMashupOrEditTitle(currentTrack.title)) {
      const gymHardstyleWords = <String>[
        'hardstyle',
        'gym',
        'zyzz',
        'rawstyle',
        'frenchcore',
        'workout',
      ];
      if (!gymHardstyleWords.any(sessionLower.contains) &&
          gymHardstyleWords.any(text.contains)) {
        adjust -= 0.65;
      }
    }
    return adjust;
  }

  static bool _hasNonLatinScript(String text) {
    for (final rune in text.runes) {
      // Devanagari/Gurmukhi/Arabic/Cyrillic/CJK ranges
      if ((rune >= 0x0400 && rune <= 0x052F) ||
          (rune >= 0x0600 && rune <= 0x06FF) ||
          (rune >= 0x0900 && rune <= 0x0A7F) ||
          (rune >= 0x3040 && rune <= 0x30FF) ||
          (rune >= 0x4E00 && rune <= 0x9FFF) ||
          (rune >= 0xAC00 && rune <= 0xD7AF)) {
        return true;
      }
    }
    return false;
  }

  static ({
    List<SmartShuffleCandidate> tracks,
    int core,
    int fresh,
    int drift,
    int cooldownSkips,
  })
  _applyDilutionAndCooldown(
    List<SmartShuffleCandidate> ranked, {
    required int count,
    required SmartShuffleConfig config,
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcomingQueue,
    required TasteProfileSummary tasteProfile,
  }) {
    if (ranked.isEmpty || count <= 0) {
      return (
        tracks: const <SmartShuffleCandidate>[],
        core: 0,
        fresh: 0,
        drift: 0,
        cooldownSkips: 0,
      );
    }

    final recentArtists = <String>{
      for (final item in recentHistory) _primaryArtistKey(item.artist),
      for (final item in tasteProfile.topArtists) normalizeLookupText(item),
    }..remove('');
    final sessionGenre = normalizeLookupText(currentTrack?.genre);

    final corePool = <SmartShuffleCandidate>[];
    final freshPool = <SmartShuffleCandidate>[];
    final driftPool = <SmartShuffleCandidate>[];
    final seedIsVariant =
        currentTrack != null && _isVariantTitle(currentTrack.title);
    final seenSongs = <String>{};
    final immediateBaseKeys = <String>{
      if (!seedIsVariant) ...[
        if (currentTrack != null)
          _baseSongKey(currentTrack.artist, currentTrack.title),
        for (final h in recentHistory.take(4)) _baseSongKey(h.artist, h.title),
        for (final u in upcomingQueue) _baseSongKey(u.artist, u.title),
      ],
    }..remove('|');
    final seenBatchBaseKeys = <String>{};

    for (final item in ranked) {
      final songKey = _songKey(item.artist, item.title);
      if (!seenSongs.add(songKey)) continue;
      if (!seedIsVariant && _isVariantTitle(item.title)) {
        final baseKey = _baseSongKey(item.artist, item.title);
        if (baseKey != '|' &&
            (seenBatchBaseKeys.contains(baseKey) ||
                (immediateBaseKeys.contains(baseKey) && item.score < 0.78))) {
          continue;
        }
      }
      if (!seedIsVariant) {
        final baseKey = _baseSongKey(item.artist, item.title);
        if (baseKey != '|') seenBatchBaseKeys.add(baseKey);
      }
      final aiLane = item.extra['aiLane']?.toString();
      final artistKey = _primaryArtistKey(item.artist);
      final genreKey = normalizeLookupText(item.genre);
      final sameGenre =
          sessionGenre.isNotEmpty &&
          genreKey.isNotEmpty &&
          (genreKey == sessionGenre ||
              genreKey.contains(sessionGenre) ||
              sessionGenre.contains(genreKey));

      if (aiLane == 'drift') {
        driftPool.add(item);
      } else if (aiLane == 'fresh' ||
          (!recentArtists.contains(artistKey) &&
              item.origin == CandidateOrigin.extension)) {
        freshPool.add(item);
      } else if (aiLane == 'core' ||
          sameGenre ||
          item.origin == CandidateOrigin.localLibrary ||
          item.origin == CandidateOrigin.downloadHistory ||
          item.score >= 0.65) {
        corePool.add(item);
      } else {
        driftPool.add(item);
      }
    }

    // 40/40/20 balanced dilution scaled by discoveryLevel (0..1).
    final level = config.discoveryLevel.clamp(0.0, 1.0);
    final coreShare = (0.65 - level * 0.45).clamp(0.20, 0.65);
    final freshShare = (0.25 + level * 0.30).clamp(0.25, 0.55);
    final targetCore = (count * coreShare).round();
    final targetFresh = (count * freshShare).round();
    final targetDrift = math.max(0, count - targetCore - targetFresh);

    final picked = <SmartShuffleCandidate>[];
    var pickedCore = 0;
    var pickedFresh = 0;
    var pickedDrift = 0;

    // Allow strongly co-occurring same-artist hits or composer continuity to
    // flow back-to-back naturally instead of hard-blocking artists by cooldown.
    SmartShuffleCandidate? takeNext(List<SmartShuffleCandidate> pool) {
      if (pool.isEmpty) return null;
      return pool.removeAt(0);
    }

    while (picked.length < count) {
      SmartShuffleCandidate? next;
      if (pickedCore < targetCore) {
        next = takeNext(corePool);
        if (next != null) pickedCore++;
      }
      if (next == null && pickedFresh < targetFresh) {
        next = takeNext(freshPool);
        if (next != null) pickedFresh++;
      }
      if (next == null && pickedDrift < targetDrift) {
        next = takeNext(driftPool);
        if (next != null) pickedDrift++;
      }
      if (next == null) {
        next = takeNext(corePool);
        if (next != null) {
          pickedCore++;
        } else {
          next = takeNext(freshPool);
          if (next != null) {
            pickedFresh++;
          } else {
            next = takeNext(driftPool);
            if (next != null) pickedDrift++;
          }
        }
      }
      if (next == null) break;
      picked.add(next);
    }

    return (
      tracks: picked,
      core: pickedCore,
      fresh: pickedFresh,
      drift: pickedDrift,
      cooldownSkips: 0,
    );
  }

  static final RegExp _variantTagPattern = RegExp(
    r'\b(slowed|ultra\s*slowed|sped up|speed up|reverb|nightcore|mashup|instrumental|karaoke|remix|edit|live|acoustic)\b',
    caseSensitive: false,
  );

  static bool _isVariantTitle(String title) =>
      _variantTagPattern.hasMatch(title) ||
      SmartShuffleCandidate.isMashupOrEditTitle(title);

  static String _baseSongKey(String artist, String title) {
    final cleanedTitle = title
        .replaceAll(RegExp(r'\s*[\(\[].*?[\)\]]'), ' ')
        .replaceAll(RegExp(r'\s*-\s*[^-]*$'), ' ')
        .replaceAll(_variantTagPattern, ' ');
    return _songKey(artist, cleanedTitle);
  }

  static ({String artist, String title, String? isrc}) _pickGraphSeed(
    SmartShuffleCandidate? currentTrack,
    List<SmartShuffleCandidate> recentHistory,
    TasteProfileSummary tasteProfile,
  ) {
    if (currentTrack != null && currentTrack.artist.trim().isNotEmpty) {
      return (
        artist: currentTrack.artist,
        title: currentTrack.title,
        isrc: currentTrack.isrc,
      );
    }
    for (var i = recentHistory.length - 1; i >= 0; i--) {
      final item = recentHistory[i];
      if (item.artist.trim().isNotEmpty) {
        return (artist: item.artist, title: item.title, isrc: item.isrc);
      }
    }
    if (tasteProfile.topArtists.isNotEmpty) {
      return (
        artist: tasteProfile.topArtists.first,
        title: '',
        isrc: null,
      );
    }
    return (artist: '', title: '', isrc: null);
  }

  static double _extractGraphScore(SmartShuffleCandidate candidate) {
    if (candidate.origin == CandidateOrigin.extension ||
        candidate.extra.containsKey('graphSources')) {
      return candidate.score.clamp(0.0, 1.0);
    }
    return 0.0;
  }

  static _ScoredEntry _mergeScoredEntries(
    _ScoredEntry existing,
    SmartShuffleCandidate incoming,
  ) {
    final existingPriority = _originPriority(existing.candidate.origin);
    final incomingPriority = _originPriority(incoming.origin);
    final preferred = incomingPriority > existingPriority
        ? incoming
        : existing.candidate;
    final secondary = identical(preferred, incoming)
        ? existing.candidate
        : incoming;

    final combinedGraph = math.max(
      existing.graphScore,
      _extractGraphScore(incoming),
    );
    return _ScoredEntry(
      candidate: preferred.copyWith(
        album: preferred.album.isNotEmpty ? preferred.album : secondary.album,
        genre: preferred.genre ?? secondary.genre,
        isrc: preferred.isrc ?? secondary.isrc,
        durationMs: preferred.durationMs ?? secondary.durationMs,
        coverUrl: preferred.coverUrl ?? secondary.coverUrl,
        reason: secondary.origin == CandidateOrigin.extension &&
                secondary.reason != null
            ? secondary.reason
            : (preferred.reason ?? secondary.reason),
      ),
      graphScore: combinedGraph,
    );
  }

  static int _originPriority(CandidateOrigin origin) => switch (origin) {
    CandidateOrigin.localLibrary => 4,
    CandidateOrigin.downloadHistory => 3,
    CandidateOrigin.networkServer => 2,
    CandidateOrigin.extension => 1,
  };

  static String _defaultReason({
    required SmartShuffleCandidate candidate,
    required SmartShuffleCandidate? currentTrack,
    required double tasteScore,
  }) {
    if (currentTrack != null &&
        candidate.genre != null &&
        currentTrack.genre != null &&
        normalizeLookupText(candidate.genre) ==
            normalizeLookupText(currentTrack.genre)) {
      return 'Matches ${candidate.genre} vibe';
    }
    if (tasteScore >= 0.25) {
      return 'Matches your taste profile';
    }
    if (candidate.origin == CandidateOrigin.localLibrary) {
      return 'From your library';
    }
    return 'Smart Shuffle pick';
  }

  Future<List<SmartShuffleCandidate>> _safeFetch(
    Future<List<SmartShuffleCandidate>> Function() call,
  ) async {
    try {
      return await call();
    } catch (error) {
      _log.d('Candidate source fetch skipped: $error');
      return const <SmartShuffleCandidate>[];
    }
  }

  static String _primaryArtistKey(String rawArtist) {
    final split = splitArtistTagValues(rawArtist);
    if (split.isNotEmpty) return normalizeLookupText(split.first);
    return normalizeLookupText(rawArtist);
  }

  static String _songKey(String artist, String title) =>
      '${normalizeLookupText(artist)}|${normalizeLookupText(title)}';
}

class _ScoredEntry {
  const _ScoredEntry({
    required this.candidate,
    required this.graphScore,
  });

  final SmartShuffleCandidate candidate;
  final double graphScore;
}
