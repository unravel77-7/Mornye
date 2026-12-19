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
  final Map<String, Future<List<SmartShuffleCandidate>>> _inFlightPicks =
      <String, Future<List<SmartShuffleCandidate>>>{};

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
    Set<String> sessionSuppressedArtists = const <String>{},
    List<SmartShuffleCandidate> recentSkipped = const <SmartShuffleCandidate>[],
  }) async {
    if (count <= 0) return const <SmartShuffleCandidate>[];
    final sortedSuppressed = sessionSuppressedArtists.toList()..sort();
    final sortedBlocked = config.blockedArtists.toList()..sort();
    final sortedPrefs = config.customSeedPreferences.toList()..sort();
    final recentTailKeys = (recentHistory.length > 3
            ? recentHistory.sublist(recentHistory.length - 3)
            : recentHistory)
        .map((e) => e.trackKey)
        .join(',');
    final upcomingKeys = upcomingQueue.map((e) => e.trackKey).join(',');
    final skippedKeys = recentSkipped.map((e) => e.trackKey).join(',');
    final dedupKey =
        '${currentTrack?.trackKey ?? ''}|$count|$vibeSteering|'
        '${config.discoveryLevel.toStringAsFixed(2)}|'
        '${config.allowRemoteDiscovery}|${config.aiProvider.name}|'
        '${config.aiModel}|${config.aiBaseUrl}|${config.hasActiveApiKey}|'
        '${config.prioritizeLovedTracks}|'
        'sup:${sortedSuppressed.join(",")}|blk:${sortedBlocked.join(",")}|'
        'pref:${sortedPrefs.join(",")}|rec:$recentTailKeys|'
        'up:$upcomingKeys|sk:$skippedKeys';
    final existing = _inFlightPicks[dedupKey];
    if (existing != null) return existing;

    final future = _pickNextTracksInternal(
      currentTrack: currentTrack,
      recentHistory: recentHistory,
      upcomingQueue: upcomingQueue,
      config: config,
      count: count,
      vibeSteering: vibeSteering,
      sessionSuppressedArtists: sessionSuppressedArtists,
      recentSkipped: recentSkipped,
    );
    _inFlightPicks[dedupKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightPicks[dedupKey], future)) {
        _inFlightPicks.remove(dedupKey);
      }
    }
  }

  Future<List<SmartShuffleCandidate>> _pickNextTracksInternal({
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcomingQueue,
    required SmartShuffleConfig config,
    required int count,
    required String vibeSteering,
    required Set<String> sessionSuppressedArtists,
    required List<SmartShuffleCandidate> recentSkipped,
  }) async {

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
    final now = _now();
    final poolFutures = <Future<List<SmartShuffleCandidate>>>[];
    final hasSessionAnchor =
        currentTrack != null || recentHistory.isNotEmpty;
    final anchorArtist = _resolveAnchorArtist(
      currentTrack,
      at: now,
    );
    final isCollabSeed =
        currentTrack != null &&
        splitArtistTagValues(currentTrack.artist).length > 1;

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
        final queryArtist = anchorArtist.isNotEmpty
            ? anchorArtist
            : currentTrack.artist;
        poolFutures.add(
          _safeFetch(
            () => resolver.queryLocalLibrary(
              artist: queryArtist,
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
        final recentTail = recentHistory.length > 2
            ? recentHistory.sublist(recentHistory.length - 2)
            : recentHistory;
        final seeds = <SmartShuffleCandidate>[
          effectiveSeed,
          ...recentTail,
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
                query: anchorArtist.isNotEmpty
                    ? anchorArtist
                    : currentTrack.artist,
                limit: 12,
              ),
            ),
          );
        }
      }
    }

    if (config.allowRemoteDiscovery) {
      final seed = _pickGraphSeed(
        currentTrack,
        recentHistory,
        tasteProfile,
        anchorArtist: anchorArtist,
      );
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
            artist: anchorArtist.isNotEmpty
                ? anchorArtist
                : currentTrack.artist,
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

    final customBlockedArtists = <String>{
      for (final raw in config.blockedArtists)
        if (normalizeLookupText(raw) case final key when key.isNotEmpty) key,
    };
    final allBlockedArtists = <String>{
      ..._tasteProfiler.blacklistedArtists,
      ...customBlockedArtists,
    };
    final customPreferenceKeys = <String>[
      for (final raw in config.customSeedPreferences)
        if (normalizeLookupText(raw) case final key when key.isNotEmpty) key,
    ];
    final matchingLoved = config.prioritizeLovedTracks
        ? _tasteProfiler.matchingLovedCandidates(currentTrack, limit: 8)
        : const <SmartShuffleCandidate>[];

    // Merge and deduplicate candidates while preserving local playable paths
    // and propagating graph similarity scores onto matching owned tracks.
    final merged = <String, _ScoredEntry>{};
    for (final batch in <List<SmartShuffleCandidate>>[
      ...batches,
      if (matchingLoved.isNotEmpty)
        [
          for (final c in matchingLoved)
            c.copyWith(
              score: c.score > 0 ? c.score : 0.78,
              reason: c.reason ?? 'From your Loved tracks (matching vibe)',
              extra: <String, dynamic>{
                ...c.extra,
                'lovedMatch': true,
                if (!c.extra.containsKey('coOccurrenceSource'))
                  'coOccurrenceSource': 'artistTop',
              },
            ),
        ],
    ]) {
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
        if (customBlockedArtists.isNotEmpty &&
            splitArtistTagValues(candidate.artist).any(
              (a) => customBlockedArtists.contains(normalizeLookupText(a)),
            )) {
          continue;
        }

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

    final anchorArtistKey = anchorArtist.isNotEmpty
        ? normalizeLookupText(anchorArtist)
        : null;
    final webIdentity =
        (earlyWebContext['artistIdentity']?.toString().toLowerCase() ?? '');
    final webGenre =
        (earlyWebContext['seedGenre']?.toString().toLowerCase() ?? '');
    final webTagsLower = ((earlyWebContext['tags'] as List?) ?? const [])
        .map((e) => e.toString().toLowerCase())
        .join(' ');
    final seedGenreLower = (currentTrack?.genre ?? '').toLowerCase();
    final seedAlbumLower = (currentTrack?.album ?? '').toLowerCase();
    final isSoundtrackSeed =
        earlyWebContext['isSoundtrackSeed'] == true ||
        webIdentity.contains('composer') ||
        webIdentity.contains('soundtrack') ||
        webGenre.contains('soundtrack') ||
        seedGenreLower.contains('soundtrack') ||
        seedGenreLower.contains('anime') ||
        seedAlbumLower.contains('ost') ||
        seedAlbumLower.contains('soundtrack') ||
        webTagsLower.contains('soundtrack') ||
        webTagsLower.contains('anime');
    final sessionCultures = _detectCultureBuckets(
      '$webIdentity $webGenre $webTagsLower ${currentTrack?.genre ?? ''}',
    );
    final isOpeningRun = recentHistory.length < 4;

    final effectiveConfig = vibeSteering == 'moreLikeThis'
        ? config.copyWith(discoveryLevel: 0.15)
        : vibeSteering == 'newArtists'
        ? config.copyWith(discoveryLevel: 1.0)
        : config;
    var scored = <SmartShuffleCandidate>[];
    for (final entry in merged.values) {
      final candidate = entry.candidate;
      final tasteScore = _tasteProfiler.scoreCandidate(
        candidate,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        at: now,
      );
      final sanity = _sessionSanityAdjustment(
        candidate,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        seedBpm: seedBpm,
        isSoundtrackSeed: isSoundtrackSeed,
        sessionCultures: sessionCultures,
      );
      final sessionResonance = _sessionResonance(
        candidate,
        currentTrack: currentTrack,
        recentHistory: recentHistory,
        discoveryLevel: effectiveConfig.discoveryLevel,
        anchorArtistKey: anchorArtistKey,
        passesSanity: sanity >= 0,
        isOpeningRun: isOpeningRun,
        isSoundtrackSeed: isSoundtrackSeed,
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
        discoveryLevel: effectiveConfig.discoveryLevel,
      );
      var personalMatchBoost = 0.0;
      if (sanity >= 0) {
        if (effectiveConfig.prioritizeLovedTracks &&
            _tasteProfiler.isLovedTrack(candidate)) {
          personalMatchBoost += 0.36;
        }
        if (customPreferenceKeys.isNotEmpty) {
          final candTitle = normalizeLookupText(candidate.title);
          final candArtist = normalizeLookupText(candidate.artist);
          if (customPreferenceKeys.any(
            (pref) => candArtist == pref || candTitle == pref ||
                (pref.length >= 4 &&
                    (candArtist.contains(pref) || candTitle.contains(pref))),
          )) {
            personalMatchBoost += 0.32;
          }
        }
      }
      var skipPivotPenalty = 0.0;
      if (sessionSuppressedArtists.isNotEmpty) {
        final suppressed = splitArtistTagValues(candidate.artist).any((a) {
          final key = normalizeLookupText(a);
          return key.isNotEmpty &&
              key != anchorArtistKey &&
              sessionSuppressedArtists.contains(key);
        });
        if (suppressed) {
          skipPivotPenalty = -0.55;
        }
      }
      // Session context dominates (~85%); all-time history is a ~15% tie-breaker.
      final sessionScore =
          (entry.graphScore * 0.55 + sessionResonance * 0.45) * 0.85;
      final historyTieBreaker = tasteScore.clamp(-1.0, 1.0) * 0.15;
      final composite =
          sessionScore +
          historyTieBreaker +
          availabilityBonus +
          sanity +
          vibeAdjust +
          popularityBias +
          personalMatchBoost +
          skipPivotPenalty;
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
    if (effectiveConfig.aiProvider != AiProviderType.none) {
      final extensionSamples = <String>[
        for (final c in scored)
          if (c.origin == CandidateOrigin.extension &&
              !c.extra.containsKey('graphSources'))
            '${c.title} - ${c.artist}',
      ].take(6).toList(growable: false);
      final webContext = <String, Object?>{
        ...earlyWebContext,
        if (isCollabSeed && anchorArtist.isNotEmpty)
          'preferredAnchorArtist': anchorArtist,
        if (extensionSamples.isNotEmpty) 'extensionRelated': extensionSamples,
      };
      final todayVibe = _tasteProfiler.todayVibeTracks(limit: 6, at: now);
      final lovedTracks = effectiveConfig.prioritizeLovedTracks
          ? _tasteProfiler.getTopTracks(limit: 10)
          : const <String>[];
      final effectiveTasteProfile = customBlockedArtists.isEmpty
          ? tasteProfile
          : TasteProfileSummary(
              topArtists: tasteProfile.topArtists,
              topGenres: tasteProfile.topGenres,
              recentTracks: tasteProfile.recentTracks,
              skippedArtists: <String>{
                ...tasteProfile.skippedArtists,
                ...effectiveConfig.blockedArtists,
              }.toList(growable: false),
              totalPlays: tasteProfile.totalPlays,
              totalListeningMs: tasteProfile.totalListeningMs,
              generatedAt: tasteProfile.generatedAt,
            );

      final hydrated = await _aiCurator.rerankAndExpandCandidates(
        currentTrack: currentTrack,
        candidates: scored,
        tasteProfile: effectiveTasteProfile,
        config: effectiveConfig,
        timeOfDay: _tasteProfiler.currentTimeBucket(now),
        recentHistory: recentHistory,
        count: count.clamp(12, 18),
        blockedArtists: allBlockedArtists,
        blockedSongKeys: <String>{
          ..._tasteProfiler.blacklistedTracks,
          ...excludedSongKeys,
        },
        vibeSteering: vibeSteering,
        webContext: webContext,
        todayVibe: todayVibe,
        lovedTracks: lovedTracks,
        customPreferences: effectiveConfig.customSeedPreferences,
        recentSkipped: [
          for (final skipped in recentSkipped.take(5))
            '${skipped.title} - ${skipped.artist}',
        ],
      );
      scored = await _postFilterAndGroundAiPicks(
        hydrated,
        excludedTrackKeys: excludedTrackKeys,
        excludedSongKeys: excludedSongKeys,
        customBlockedArtists: customBlockedArtists,
        allowRemoteGrounding: effectiveConfig.allowRemoteDiscovery,
        resolver: resolver,
      );
      final reFiltered = <SmartShuffleCandidate>[];
      for (var c in scored) {
        if (c.extra['aiSuggested'] == true) {
          final sanity = _sessionSanityAdjustment(
            c,
            currentTrack: currentTrack,
            recentHistory: recentHistory,
            seedBpm: seedBpm,
            isSoundtrackSeed: isSoundtrackSeed,
            sessionCultures: sessionCultures,
          );
          if (sanity < 0) {
            c = c.copyWith(score: c.score + sanity);
          }
          final vibeAdjust = _vibeSteeringAdjustment(
            c,
            vibeSteering: vibeSteering,
            currentTrack: currentTrack,
            recentHistory: recentHistory,
            tasteProfile: tasteProfile,
          );
          if (vibeAdjust < -5.0) continue;
          if (vibeAdjust != 0.0) {
            c = c.copyWith(score: c.score + vibeAdjust);
          }
        }
        reFiltered.add(c);
      }
      scored = reFiltered..sort((a, b) => b.score.compareTo(a.score));
    }

    final dilution = _applyDilutionAndCooldown(
      scored,
      count: count,
      config: effectiveConfig,
      currentTrack: currentTrack,
      recentHistory: recentHistory,
      upcomingQueue: upcomingQueue,
      tasteProfile: tasteProfile,
      isSoundtrackSeed: isSoundtrackSeed,
    );
    SmartShuffleDebugLog.instance.log(
      'Brain',
      'Session="${currentTrack?.title ?? "cold"}" (${effectiveConfig.discoveryLabel}) '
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
    final now = _now();
    final tasteProfile = await _tasteProfiler.buildSummary(
      maxRecentTracks: 30,
      lookbackDays: 30,
    );
    final customBlockedArtists = <String>{
      for (final raw in config.blockedArtists)
        if (normalizeLookupText(raw) case final key when key.isNotEmpty) key,
    };
    final allBlockedArtists = <String>{
      ..._tasteProfiler.blacklistedArtists,
      ...customBlockedArtists,
    };
    final seedPool = await _gatherSeedPool(
      prompt: prompt,
      tasteProfile: tasteProfile,
      config: config,
      customBlockedArtists: customBlockedArtists,
    );
    final lovedTracks = config.prioritizeLovedTracks
        ? _tasteProfiler.getTopTracks(limit: 10)
        : const <String>[];
    final todayVibe = _tasteProfiler.todayVibeTracks(limit: 6, at: now);

    final playlists = await _aiCurator.generateSmartPlaylists(
      tasteProfile: tasteProfile,
      seedCandidates: seedPool,
      config: config,
      prompt: prompt,
      timeOfDay: _tasteProfiler.currentTimeBucket(now),
      playlistCount: playlistCount,
      tracksPerPlaylist: tracksPerPlaylist,
      blockedArtists: allBlockedArtists,
      blockedSongKeys: _tasteProfiler.blacklistedTracks,
      lovedTracks: lovedTracks,
      customPreferences: config.customSeedPreferences,
      todayVibe: todayVibe,
    );

    return _resolveOwnedTracksInPlaylists(
      playlists,
      customBlockedArtists: customBlockedArtists,
    );
  }

  Future<List<SmartShuffleCandidate>> _gatherSeedPool({
    required String prompt,
    required TasteProfileSummary tasteProfile,
    required SmartShuffleConfig config,
    Set<String> customBlockedArtists = const <String>{},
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
        if (_isCustomArtistBlocked(candidate.artist, customBlockedArtists)) {
          continue;
        }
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
    required Set<String> customBlockedArtists,
    required bool allowRemoteGrounding,
    required MornyeTrackResolverBridge? resolver,
  }) async {
    final out = <SmartShuffleCandidate>[];
    final seen = <String>{};
    var localLookups = 0;
    var remoteLookups = 0;

    for (var item in candidates) {
      if (item.title.trim().isEmpty || item.artist.trim().isEmpty) continue;
      if (item.trackKey.isNotEmpty && excludedTrackKeys.contains(item.trackKey)) {
        continue;
      }
      final key = _songKey(item.artist, item.title);
      if (key == '|' || excludedSongKeys.contains(key) || !seen.add(key)) {
        continue;
      }
      if (_tasteProfiler.isBlacklisted(item)) continue;
      if (_isCustomArtistBlocked(item.artist, customBlockedArtists)) continue;

      if (item.source.isEmpty &&
          item.extra['aiSuggested'] == true &&
          resolver != null &&
          localLookups < 4) {
        localLookups++;
        item = await _matchLocalIfOwned(item, resolver);
      }
      if (item.source.isEmpty &&
          item.extra['aiSuggested'] == true &&
          allowRemoteGrounding &&
          remoteLookups < 6) {
        remoteLookups++;
        final hits = await _safeFetch(
          () => _graphSource.searchTracks(
            '${item.title} ${item.artist}',
            limit: 3,
          ),
        );
        SmartShuffleCandidate? match;
        final targetNormTitle = normalizeLookupText(item.title);
        for (final hit in hits) {
          if (_songKey(hit.artist, hit.title) == key ||
              (normalizeLookupText(hit.title) == targetNormTitle &&
                  splitArtistTagValues(hit.artist).any(
                    (a) => splitArtistTagValues(item.artist).any(
                      (b) => normalizeLookupText(a) == normalizeLookupText(b),
                    ),
                  ))) {
            match = hit;
            break;
          }
        }
        if (match != null) {
          item = item.copyWith(
            album: item.album.isNotEmpty ? item.album : match.album,
            genre: item.genre ?? match.genre,
            isrc: item.isrc ?? match.isrc,
            durationMs: item.durationMs ?? match.durationMs,
            coverUrl: item.coverUrl ?? match.coverUrl,
            extra: <String, dynamic>{
              ...match.extra,
              ...item.extra,
              'aiGrounded': true,
            },
          );
        } else {
          item = item.copyWith(score: item.score - 0.18);
        }
      }
      out.add(item);
    }
    return out;
  }

  Future<List<SmartPlaylist>> _resolveOwnedTracksInPlaylists(
    List<SmartPlaylist> playlists, {
    Set<String> customBlockedArtists = const <String>{},
  }) async {
    final resolver = _resolver;
    var localLookups = 0;
    final updated = <SmartPlaylist>[];
    for (final playlist in playlists) {
      final resolvedTracks = <SmartShuffleCandidate>[];
      final seen = <String>{};
      for (var track in playlist.tracks) {
        final key = _songKey(track.artist, track.title);
        if (key == '|' || !seen.add(key)) continue;
        if (_tasteProfiler.isBlacklisted(track)) continue;
        if (_isCustomArtistBlocked(track.artist, customBlockedArtists)) {
          continue;
        }

        if (resolver != null && track.source.isEmpty && localLookups < 60) {
          localLookups++;
          track = await _matchLocalIfOwned(track, resolver);
        }
        resolvedTracks.add(track);
      }
      if (resolvedTracks.isNotEmpty) {
        updated.add(playlist.copyWith(tracks: resolvedTracks));
      }
    }
    return updated;
  }

  static bool _isCustomArtistBlocked(
    String artist,
    Set<String> customBlockedArtists,
  ) {
    if (customBlockedArtists.isEmpty) return false;
    return splitArtistTagValues(artist).any(
      (a) => customBlockedArtists.contains(normalizeLookupText(a)),
    );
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
        bias += 0.30 * scale;
      } else if (rank >= 400000) {
        bias += 0.20 * scale;
      } else if (rank >= 150000) {
        bias += 0.10 * scale;
      } else if (rank < 100000) {
        bias -= 0.22 * scale;
      }
    }

    final isSeedAmbientOrScore = _isSeedAmbientOrScore(currentTrack);
    final candText =
        '${candidate.title} ${candidate.album} ${candidate.genre ?? ''}'
            .toLowerCase();
    if (!isSeedAmbientOrScore) {
      if (_fillerWords.any((w) => _containsKeyword(candText, w))) {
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
    } else {
      if (_seedAmbientOrScoreWords.any((w) => _containsKeyword(candText, w)) &&
          (candidate.extra['coOccurrenceSource'] == 'album' ||
              candidate.extra['coOccurrenceSource'] == 'playlist' ||
              candidate.extra['aiSuggested'] == true)) {
        // OST / ambient / score seeds welcome mood-aligned same-album/playlist picks.
        bias += 0.12 * scale;
      }
      final candDuration = candidate.durationMs;
      final seedDuration = currentTrack?.durationMs;
      if (seedDuration != null &&
          seedDuration >= 150000 &&
          candDuration != null &&
          candDuration > 0 &&
          candDuration < 55000 &&
          candidate.extra['aiVerified'] != true) {
        bias -= 0.35 * scale;
      }
    }
    return bias;
  }

  static bool _containsKeyword(String text, String keyword) {
    if (keyword.isEmpty) return false;
    final trimmed = keyword.trim();
    if (_boundaryWordSet.contains(trimmed)) {
      return RegExp(
        '\\b${RegExp.escape(trimmed)}\\b',
        caseSensitive: false,
      ).hasMatch(text);
    }
    return text.contains(keyword);
  }

  static const Set<String> _boundaryWordSet = <String>{
    'ost',
    'arc',
    'hell',
    'rage',
    'punk',
    'club',
    'beast',
    'rai',
    'latin',
    'episode',
    'war',
  };

  static const List<String> _fillerWords = <String>[
    'soundtrack',
    'original score',
    'motion picture',
    'ost',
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
    return _seedAmbientOrScoreWords.any((w) => _containsKeyword(seedText, w));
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
          if (currentTrack != null)
            for (final a in splitArtistTagValues(currentTrack.artist))
              normalizeLookupText(a),
          for (final h in recentHistory)
            for (final a in splitArtistTagValues(h.artist))
              normalizeLookupText(a),
          for (final a in tasteProfile.topArtists) normalizeLookupText(a),
        }..remove('');
        final candArtists = splitArtistTagValues(candidate.artist)
            .map(normalizeLookupText)
            .where((a) => a.isNotEmpty);
        if (candArtists.any(knownArtists.contains) ||
            (candArtist.isNotEmpty && knownArtists.contains(candArtist))) {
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
        if (energyWords.any((w) => _containsKeyword(candText, w))) adj += 0.25;
        if (calmWords.any((w) => _containsKeyword(candText, w))) adj -= 0.30;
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
    String? anchorArtistKey,
    bool passesSanity = true,
    bool isOpeningRun = true,
    bool isSoundtrackSeed = false,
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
    final candArtists = {
      for (final a in splitArtistTagValues(candidate.artist))
        normalizeLookupText(a),
    }..remove('');
    final currArtist = (anchorArtistKey != null && anchorArtistKey.isNotEmpty)
        ? anchorArtistKey
        : _primaryArtistKey(currentTrack?.artist ?? '');
    final matchesAnchorArtist =
        currArtist.isNotEmpty &&
        (candArtist == currArtist || candArtists.contains(currArtist));
    final isOstOrAmbient =
        isSoundtrackSeed || _isSeedAmbientOrScore(currentTrack);
    final coSource = candidate.extra['coOccurrenceSource']?.toString();
    final rank = (candidate.extra['deezerRank'] as num?)?.toInt();
    final isFamousOrUnranked = rank == null || rank >= 350000;
    final hasProvenPopularity =
        (rank != null && rank >= 400000) ||
        coSource == 'playlist' ||
        candidate.extra['aiSuggested'] == true ||
        candidate.extra['aiVerified'] == true;
    final isMoodCoOccurrence =
        coSource == 'album' ||
        coSource == 'playlist' ||
        (coSource == 'artistTop' && passesSanity) ||
        candidate.extra['aiSuggested'] == true ||
        candidate.extra['aiVerified'] == true ||
        !candidate.extra.containsKey('fromArtistGraph');
    if (matchesAnchorArtist && isMoodCoOccurrence) {
      resonance += isOstOrAmbient
          ? (hasProvenPopularity ? 0.18 : 0.04)
          : (coSource == 'artistTop' && passesSanity && isFamousOrUnranked)
          ? (isOpeningRun ? 0.34 : 0.20)
          : 0.08;
    }
    if (coSource == 'playlist') {
      resonance += 0.32;
    } else if (coSource == 'album') {
      if (isOstOrAmbient) {
        resonance += hasProvenPopularity ? 0.26 : 0.06;
      } else if (discoveryLevel <= 0.35) {
        resonance += 0.32;
      }
    } else if (coSource == 'artistTop' && passesSanity && !isOstOrAmbient) {
      resonance += (isOpeningRun && isFamousOrUnranked) ? 0.26 : 0.14;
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
    bool isSoundtrackSeed = false,
    Set<String> sessionCultures = const <String>{},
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
      'episode',
    ];
    final isSessionNonMusic = nonMusicKeywords.any(
      (k) => _containsKeyword(sessionLower, k),
    );
    if (!isSessionNonMusic &&
        nonMusicKeywords.any((k) => _containsKeyword(text, k))) {
      return -0.75;
    }
    var adjust = 0.0;
    const nonLatinCultures = <String>{
      'punjabi',
      'hindi',
      'arabic',
      'japanese',
      'korean',
      'russian',
    };
    final sessionAllowsNonLatin = sessionCultures.any(nonLatinCultures.contains);
    if (currentTrack != null && !sessionAllowsNonLatin) {
      final sessionHasNonLatin = _hasNonLatinScript(sessionText);
      final candHasNonLatin = _hasNonLatinScript(
        '${candidate.title} ${candidate.artist}',
      );
      if (!sessionHasNonLatin && candHasNonLatin) {
        adjust -= 0.45;
      }
    }

    // Uniform anti-bleed guard across global cultural scenes (Arabic, French,
    // Punjabi, Hindi, Japanese, Korean, Spanish, Turkish, Portuguese, Russian).
    final activeRegional = sessionCultures.difference(const <String>{
      'western_pop',
    });
    if (activeRegional.isNotEmpty) {
      final candCultures = _detectCultureBuckets(
        '${candidate.genre ?? ''} ${candidate.reason ?? ''}',
      );
      if (candCultures.isNotEmpty &&
          !candCultures.any(activeRegional.contains) &&
          !activeRegional.any(text.contains)) {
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
      'war',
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
      'frenzy',
      'chaos',
      'epic',
      'opening',
      'badass',
      'j-rock',
      'shonen',
      'guren',
      'barricade',
      'akaza',
      'rengoku',
      'tybw',
      'ban & elaine',
      'ban and elaine',
      'devilman',
      'd.v.m.n',
      'typhoon devil',
      'smells blood',
    ];
    final isQuietOrSlowSeed =
        (seedBpm != null && seedBpm > 0 && seedBpm < 105) ||
        quietSeedCueWords.any((w) => _containsKeyword(sessionLower, w)) ||
        (isSoundtrackSeed &&
            !highEnergyActionWords.any(
              (w) => _containsKeyword(sessionLower, w),
            ));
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
        if (_containsKeyword(text, word) &&
            !_containsKeyword(sessionLower, word)) {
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

  static const Map<String, List<String>> _cultureKeywords =
      <String, List<String>>{
        'punjabi': <String>['punjabi', 'punjab', 'bhangra'],
        'hindi': <String>['hindi', 'bollywood', 'desi pop', 'filmi'],
        'arabic': <String>[
          'arabic',
          'arab',
          'egyptian',
          'khaleeji',
          'levant',
          'maghreb',
          'rai',
          'egypt',
          'lebanon',
          'morocco',
        ],
        'french': <String>['french', 'chanson', 'francophone', 'france'],
        'japanese': <String>['japanese', 'j-pop', 'jpop', 'j-rock', 'anime', 'japan'],
        'korean': <String>['korean', 'k-pop', 'kpop', 'korea'],
        'spanish': <String>[
          'spanish',
          'latin',
          'reggaeton',
          'urbano latino',
          'corridos',
        ],
        'turkish': <String>['turkish', 'anatolian', 'turkey'],
        'portuguese': <String>['portuguese', 'brazilian', 'sertanejo', 'mpb', 'funk carioca'],
        'russian': <String>['russian', 'russia'],
        'western_pop': <String>[
          'dance pop',
          'synth-pop',
          'electropop',
          'english pop',
          'american pop',
        ],
      };

  static Set<String> _detectCultureBuckets(String text) {
    final lower = text.toLowerCase();
    if (lower.trim().isEmpty) return const <String>{};
    final matched = <String>{};
    for (final entry in _cultureKeywords.entries) {
      if (entry.value.any((w) => _containsKeyword(lower, w))) {
        matched.add(entry.key);
      }
    }
    return matched;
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
    bool isSoundtrackSeed = false,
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
      if (currentTrack != null)
        for (final a in splitArtistTagValues(currentTrack.artist))
          normalizeLookupText(a),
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
    final recentTail = recentHistory.length > 4
        ? recentHistory.sublist(recentHistory.length - 4)
        : recentHistory;
    final immediateBaseKeys = <String>{
      if (!seedIsVariant) ...[
        if (currentTrack != null)
          _baseSongKey(currentTrack.artist, currentTrack.title),
        for (final h in recentTail) _baseSongKey(h.artist, h.title),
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

      final coSource = item.extra['coOccurrenceSource']?.toString();
      final itemRank = (item.extra['deezerRank'] as num?)?.toInt();
      final isPopularCurated =
          (coSource == 'artistTop' &&
              item.score >= 0.45 &&
              (itemRank == null || itemRank >= 350000)) ||
          (coSource == 'album' &&
              ((itemRank != null && itemRank >= 350000 && item.score >= 0.55) ||
                  item.score >= 0.72));
      if (aiLane == 'drift') {
        driftPool.add(item);
      } else if (aiLane == 'core' || isPopularCurated) {
        corePool.add(item);
      } else if (aiLane == 'fresh' ||
          (!recentArtists.contains(artistKey) &&
              item.origin == CandidateOrigin.extension &&
              item.score < 0.78)) {
        freshPool.add(item);
      } else if (sameGenre ||
          item.origin == CandidateOrigin.localLibrary ||
          item.origin == CandidateOrigin.downloadHistory ||
          item.score >= 0.65) {
        corePool.add(item);
      } else {
        driftPool.add(item);
      }
    }

    // Natural session progression: warm core lock-in on opening tracks
    // (recentHistory < 3), gradually loosening into balanced 40/40/20 flow
    // without enforcing rigid same-artist quotas. On OST seeds, blend famous
    // soundtrack hits with emotional cross-OST peers early so one album's
    // background tracks do not crowd out exploration.
    final level = config.discoveryLevel.clamp(0.0, 1.0);
    final isOpeningSession =
        recentHistory.length < 3 && level <= 0.70;
    final coreShare = isOpeningSession
        ? (isSoundtrackSeed
              ? (0.58 - level * 0.25).clamp(0.32, 0.58)
              : (0.76 - level * 0.35).clamp(0.38, 0.76))
        : (0.65 - level * 0.45).clamp(0.20, 0.65);
    final freshShare = isOpeningSession
        ? (isSoundtrackSeed
              ? (0.35 + level * 0.20).clamp(0.30, 0.55)
              : (0.20 + level * 0.30).clamp(0.20, 0.50))
        : (0.25 + level * 0.30).clamp(0.25, 0.55);
    final targetCore = (count * coreShare).round();
    final targetFresh = (count * freshShare).round();
    final targetDrift = math.max(0, count - targetCore - targetFresh);

    final picked = <SmartShuffleCandidate>[];
    var pickedCore = 0;
    var pickedFresh = 0;
    var pickedDrift = 0;

    var coreIdx = 0;
    var freshIdx = 0;
    var driftIdx = 0;

    while (picked.length < count) {
      SmartShuffleCandidate? next;
      if (pickedCore < targetCore && coreIdx < corePool.length) {
        next = corePool[coreIdx++];
        pickedCore++;
      }
      if (next == null &&
          pickedFresh < targetFresh &&
          freshIdx < freshPool.length) {
        next = freshPool[freshIdx++];
        pickedFresh++;
      }
      if (next == null &&
          pickedDrift < targetDrift &&
          driftIdx < driftPool.length) {
        next = driftPool[driftIdx++];
        pickedDrift++;
      }
      if (next == null) {
        if (coreIdx < corePool.length) {
          next = corePool[coreIdx++];
          pickedCore++;
        } else if (freshIdx < freshPool.length) {
          next = freshPool[freshIdx++];
          pickedFresh++;
        } else if (driftIdx < driftPool.length) {
          next = driftPool[driftIdx++];
          pickedDrift++;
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
        .replaceAll(RegExp(r'\s*(?:\([^)]*\)|\[[^\]]*\])'), ' ')
        .replaceAll(RegExp(r'\s+-\s+[^-]+$'), ' ')
        .replaceAll(_variantTagPattern, ' ');
    return _songKey(artist, cleanedTitle);
  }

  String _resolveAnchorArtist(
    SmartShuffleCandidate? track, {
    DateTime? at,
  }) {
    if (track == null) return '';
    final raw = track.artist.trim();
    if (raw.isEmpty) return '';
    final artists = splitArtistTagValues(raw);
    if (artists.isEmpty) return raw;
    if (artists.length == 1) return artists.first;
    var bestArtist = artists.first;
    var bestAffinity = _tasteProfiler.artistAffinity(artists.first, at: at);
    for (var i = 1; i < artists.length; i++) {
      final artist = artists[i];
      final affinity = _tasteProfiler.artistAffinity(artist, at: at);
      if (affinity > bestAffinity) {
        bestAffinity = affinity;
        bestArtist = artist;
      }
    }
    return bestArtist;
  }

  static ({String artist, String title, String? isrc}) _pickGraphSeed(
    SmartShuffleCandidate? currentTrack,
    List<SmartShuffleCandidate> recentHistory,
    TasteProfileSummary tasteProfile, {
    String anchorArtist = '',
  }) {
    if (currentTrack != null && currentTrack.artist.trim().isNotEmpty) {
      return (
        artist: anchorArtist.isNotEmpty ? anchorArtist : currentTrack.artist,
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
    final mergedExtra = <String, dynamic>{
      ...secondary.extra,
      ...preferred.extra,
    };
    final prefSources = preferred.extra['graphSources'];
    final secSources = secondary.extra['graphSources'];
    if (prefSources is List || secSources is List) {
      mergedExtra['graphSources'] = <String>{
        if (secSources is List) ...secSources.map((e) => e.toString()),
        if (prefSources is List) ...prefSources.map((e) => e.toString()),
      }.toList()
        ..sort();
    }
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
        extra: mergedExtra,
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
