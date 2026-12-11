import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:mornye/services/secure_storage_options.dart';
import 'package:mornye/services/smart_shuffle/brain/local_taste_profiler.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/services/sqlite_helpers.dart' show normalizeLookupText;
import 'package:mornye/utils/logger.dart';

final AppLogger _log = AppLogger('ByokAiCurator');

/// Result of a Settings "Test Key" connection check.
class AiConnectionResult {
  const AiConnectionResult({
    required this.ok,
    required this.message,
    this.statusCode,
    this.latencyMs,
  });

  final bool ok;
  final String message;
  final int? statusCode;
  final int? latencyMs;
}

/// Abstract key store for BYOK AI provider keys so tests can stub storage
/// without platform channels.
abstract interface class SmartShuffleKeyStore {
  Future<String?> readRaw(AiProviderType provider);
  Future<void> saveApiKey(AiProviderType provider, String apiKey);
  Future<String> loadApiKey(AiProviderType provider);
  Future<void> clearApiKey(AiProviderType provider);
  Future<void> clearAllApiKeys();
}

/// Secure key store backed by [FlutterSecureStorage] using Mornye's shared
/// Android/macOS options, falling back to `--dart-define` defaults in
/// [SmartShuffleConfig] when no user key is stored.
class SecureSmartShuffleKeyStore implements SmartShuffleKeyStore {
  const SecureSmartShuffleKeyStore({FlutterSecureStorage? storage})
    : _storage = storage ?? _defaultStorage;

  static const FlutterSecureStorage _defaultStorage = FlutterSecureStorage(
    aOptions: secureStorageAndroidOptions,
    mOptions: secureStorageMacOsOptions,
  );

  final FlutterSecureStorage _storage;

  static String? _storageKeyFor(AiProviderType provider) => switch (provider) {
    AiProviderType.none => null,
    AiProviderType.gemini => 'smart_shuffle_ai_key_gemini',
    AiProviderType.groq => 'smart_shuffle_ai_key_groq',
    AiProviderType.openaiCompatible => 'smart_shuffle_ai_key_openai_compatible',
  };

  static String dartDefineDefaultFor(AiProviderType provider) =>
      switch (provider) {
        AiProviderType.none => '',
        AiProviderType.gemini => SmartShuffleConfig.defaultGeminiApiKey,
        AiProviderType.groq => SmartShuffleConfig.defaultGroqApiKey,
        AiProviderType.openaiCompatible =>
          SmartShuffleConfig.defaultOpenAiCompatibleApiKey,
      };

  @override
  Future<String?> readRaw(AiProviderType provider) async {
    final key = _storageKeyFor(provider);
    if (key == null) return null;
    try {
      return await _storage.read(key: key);
    } catch (error) {
      _log.w('Could not read Smart Shuffle AI key: ${error.runtimeType}');
      return null;
    }
  }

  @override
  Future<void> saveApiKey(AiProviderType provider, String apiKey) async {
    final key = _storageKeyFor(provider);
    if (key == null) return;
    final trimmed = apiKey.trim();
    if (trimmed.isEmpty) {
      await clearApiKey(provider);
      return;
    }
    await _storage.write(key: key, value: trimmed);
  }

  @override
  Future<String> loadApiKey(AiProviderType provider) async {
    final stored = (await readRaw(provider))?.trim() ?? '';
    if (stored.isNotEmpty) return stored;
    return dartDefineDefaultFor(provider).trim();
  }

  @override
  Future<void> clearApiKey(AiProviderType provider) async {
    final key = _storageKeyFor(provider);
    if (key == null) return;
    try {
      await _storage.delete(key: key);
    } catch (error) {
      _log.w('Could not delete Smart Shuffle AI key: ${error.runtimeType}');
    }
  }

  @override
  Future<void> clearAllApiKeys() async {
    await clearApiKey(AiProviderType.gemini);
    await clearApiKey(AiProviderType.groq);
    await clearApiKey(AiProviderType.openaiCompatible);
  }
}

/// Optional Bring-Your-Own-Key AI curator supporting Google Gemini (free tier),
/// Groq (free tier), and custom OpenAI-compatible endpoints, with deterministic
/// local fallback whenever unconfigured or unreachable.
class ByokAiCurator {
  ByokAiCurator({
    http.Client? client,
    SmartShuffleKeyStore? keyStore,
    DateTime Function()? now,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _keyStore = keyStore ?? const SecureSmartShuffleKeyStore(),
       _now = now ?? DateTime.now;

  static const String geminiBaseUrl =
      'https://generativelanguage.googleapis.com/v1beta';
  static const String groqBaseUrl = 'https://api.groq.com/openai/v1';

  static const List<String> geminiPresetModels = <String>[
    'gemini-4-hydrogen',
    'gemini-3.8-flash',
    'gemini-3.5-flash-lite',
  ];

  static const List<String> groqPresetModels = <String>[
    'openai/gpt-oss-120b',
    'openai/gpt-oss-20b',
    'qwen/qwen3.8-27b',
  ];

  static String defaultModelFor(AiProviderType provider) => switch (provider) {
    AiProviderType.none => '',
    AiProviderType.gemini => geminiPresetModels.first,
    AiProviderType.groq => groqPresetModels.first,
    AiProviderType.openaiCompatible => '',
  };

  static List<String> presetModelsFor(AiProviderType provider) =>
      switch (provider) {
        AiProviderType.gemini => geminiPresetModels,
        AiProviderType.groq => groqPresetModels,
        AiProviderType.none || AiProviderType.openaiCompatible =>
          const <String>[],
      };

  final http.Client _client;
  final bool _ownsClient;
  final SmartShuffleKeyStore _keyStore;
  final DateTime Function() _now;
  final Map<String, DateTime> _aiErrorBackoffUntil = <String, DateTime>{};

  SmartShuffleKeyStore get keyStore => _keyStore;

  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }

  Future<void> saveApiKey(AiProviderType provider, String apiKey) =>
      _keyStore.saveApiKey(provider, apiKey);

  Future<String> loadApiKey(AiProviderType provider) =>
      _keyStore.loadApiKey(provider);

  Future<void> clearApiKey(AiProviderType provider) =>
      _keyStore.clearApiKey(provider);

  /// Populates [config] with stored keys (falling back to `--dart-define`
  /// defaults when empty).
  Future<SmartShuffleConfig> hydrateConfigKeys(SmartShuffleConfig config) async {
    final gemini = await _keyStore.loadApiKey(AiProviderType.gemini);
    final groq = await _keyStore.loadApiKey(AiProviderType.groq);
    final custom = await _keyStore.loadApiKey(AiProviderType.openaiCompatible);
    return config.copyWith(
      geminiApiKey: gemini,
      groqApiKey: groq,
      openAiCompatibleApiKey: custom,
    );
  }

  /// Normalizes an OpenAI-compatible base URL by trimming trailing slashes and
  /// `/chat/completions` or `/models` suffixes.
  static String normalizeOpenAiBaseUrl(String raw) {
    var url = raw.trim();
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    for (final suffix in const <String>['/chat/completions', '/models']) {
      if (url.toLowerCase().endsWith(suffix)) {
        url = url.substring(0, url.length - suffix.length);
      }
    }
    return url;
  }

  static bool isValidHttpBaseUrl(String raw) {
    final uri = Uri.tryParse(normalizeOpenAiBaseUrl(raw));
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  /// Reranks [candidates] and optionally expands with discovery track ideas.
  /// Falls back cleanly to local score order if AI is disabled, missing a key,
  /// or errors/times out.
  Future<List<SmartShuffleCandidate>> rerankAndExpandCandidates({
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> candidates,
    required TasteProfileSummary tasteProfile,
    required SmartShuffleConfig config,
    TimeOfDayBucket? timeOfDay,
    List<SmartShuffleCandidate> recentHistory = const <SmartShuffleCandidate>[],
    int count = 14,
    Set<String> blockedArtists = const <String>{},
    Set<String> blockedSongKeys = const <String>{},
    String vibeSteering = '',
    Map<String, Object?> webContext = const <String, Object?>{},
    List<String> todayVibe = const <String>[],
    List<String> lovedTracks = const <String>[],
    List<String> customPreferences = const <String>[],
    List<String> recentSkipped = const <String>[],
  }) async {
    if ((candidates.isEmpty && currentTrack == null) || count <= 0) {
      return const <SmartShuffleCandidate>[];
    }

    final fallback = List<SmartShuffleCandidate>.of(candidates)
      ..sort((a, b) => b.score.compareTo(a.score));

    if (config.aiProvider == AiProviderType.none) {
      return fallback;
    }
    final apiKey = await _resolveEffectiveKey(config);
    if (apiKey.isEmpty) {
      return fallback;
    }

    var activeModel = _effectiveModel(config);
    if (activeModel.isEmpty) {
      return fallback;
    }
    final now = _now();
    bool isBackedOff(String candidateModel) {
      final until = _aiErrorBackoffUntil['${config.aiProvider.name}|$candidateModel'];
      return until != null && now.isBefore(until);
    }
    if (isBackedOff(activeModel)) {
      if (config.aiProvider == AiProviderType.groq) {
        final alt = groqPresetModels.firstWhere(
          (m) => m != activeModel && !isBackedOff(m),
          orElse: () => '',
        );
        if (alt.isEmpty) return fallback;
        activeModel = alt;
      } else {
        return fallback;
      }
    }
    if (config.aiProvider == AiProviderType.openaiCompatible &&
        !isValidHttpBaseUrl(config.aiBaseUrl)) {
      return fallback;
    }

    final bucket = timeOfDay ?? TimeOfDayBucket.fromDateTime(_now());
    final shortlist = fallback
        .take(count.clamp(10, 12))
        .toList(growable: false);
    SmartShuffleDebugLog.instance.log(
      'AI',
      'Rerank ${config.aiProvider.name}/$activeModel (batch=${shortlist.length})',
    );

    final isVariantSeed =
        currentTrack != null &&
        SmartShuffleCandidate.isMashupOrEditTitle(currentTrack.title);
    final sessionStage = recentHistory.length < 3 ? 'opening' : 'flowing';

    final systemPrompt =
        'Curate an addictive Spotify-style Smart Shuffle queue built on fame, '
        'listener co-play, sonic mood, and cultural world across ALL languages '
        '(English, Punjabi, Hindi, Arabic, French, Japanese, Korean, Spanish, Turkish). '
        'Step 1 (Identity): Identify the artist\'s language/scene OR, for an OST, '
        'which anime/film/game (check currentTrack.album, webContext.seedAlbum, '
        'resolvedSeedArtist, seedGenre, artistIdentity) and exact sonic energy. '
        'Step 2 (Famous + Vibe First): Prioritize widely loved, famous tracks from '
        'that artist or OST that match the mood (using webContext.artistTopHits and '
        'popular tracks). If the artist or OST only has 1-3 famous mood matches '
        '(or other tracks are obscure/bridges/interludes), explore famous '
        'vibe-matching peers instead of filling the queue with unknown tracks. '
        'Step 3 (Playbook Examples): '
        '(1) "One Love - Shubh" => No Love, Cheques, Elevated, Fell For You, then Excuses, 9:45, For A Reason, Wavy; '
        '"Let It Happen - Tame Impala" => The Less I Know the Better, Borderline, New Person Same Old Mistakes, then Ode to the Mets, Show Me How; '
        '"Derniere danse - Indila" => Tourner dans le vide, Parle a ta tete (Indila), then Papaoutai, Alors on danse (Stromae); '
        '"Tamally Maak - Amr Diab" => El Alem Allah, Nour El Ein (Amr Diab), then Arabic emotional hits (Tamer Hosny, Nancy Ajram, Sherine). '
        '(2) Quiet Anime/Film OST: "in the pool / in the sea (Reze Arc)" => Reze, in the sea, the city mouse and the country mouse, sweet dreams, lit (var), then iconic emotional anime/cover peers (You Are Not Suguru Geto, Journey\'s End, Attack on D). Match instrumentation and calm emotional tone: NEVER short bridges or loud/horror action tracks like Devilman / D.V.M.N. / Typhoon Devil / Guren no Yumiya / Kaikai Kitan / Ban & Elaine. '
        '(3) Fandom: "I Really Want to Stay at Your House" => Turning Up Flowers, High Forever, Major Crimes, Who\'s Ready for Tomorrow. '
        '(4) Edit (isVariantSeed=true): "Illusionary Daytime x En Nuit" or "Kyln Slowed" => sibling slowed/faster/super-slowed/instrumental cuts + viral edit cousins. '
        'On collabs lean to preferredAnchorArtist. Weave matching listenerTaste.lovedTracks & preferredSeeds in early ONLY when they fit currentTrack\'s vibe/language, and strictly pivot away from avoidRightNow & dislikedArtists. '
        'NEVER invent fake titles like "Show - Made Up (OST)" or put " - Artist" inside "title". '
        'Output 8-12 real tracks in "discoveries" (EVEN when candidates is non-empty) and score fitting candidates in "ranked". '
        'Reply ONLY with strict JSON: '
        '{"discoveries":[{"title":"...","artist":"...","genre":"...",'
        '"lane":"core|fresh|drift","reason":"short reason"}],'
        '"ranked":[{"index":0,"boost":0.9,"reason":"short reason"}]}.';

    final lovedTracksList = lovedTracks.isNotEmpty
        ? lovedTracks.take(6).toList()
        : tasteProfile.recentTracks.take(5).toList();

    final payload = <String, Object?>{
      'timeOfDay': bucket.label,
      'sessionStage': sessionStage,
      'discoveryMode': config.discoveryLabel,
      'discoveryLevel': double.parse(config.discoveryLevel.toStringAsFixed(2)),
      if (isVariantSeed) 'isVariantSeed': true,
      if (vibeSteering.trim().isNotEmpty) 'vibeSteering': vibeSteering.trim(),
      if (currentTrack != null)
        'currentTrack': <String, Object?>{
          'title': currentTrack.title,
          'artist': currentTrack.artist,
          if (currentTrack.album.trim().isNotEmpty)
            'album': currentTrack.album.trim(),
          if (currentTrack.genre != null) 'genre': currentTrack.genre,
        },
      if (webContext.isNotEmpty) 'webContext': webContext,
      if (recentHistory.isNotEmpty)
        'sessionHistory': [
          for (final item in recentHistory.take(5))
            '${item.title} - ${item.artist}',
        ],
      'listenerTaste': <String, Object?>{
        if (tasteProfile.topArtists.isNotEmpty)
          'lovedArtists': tasteProfile.topArtists.take(6).toList(),
        if (tasteProfile.topGenres.isNotEmpty)
          'lovedGenres': tasteProfile.topGenres.take(4).toList(),
        if (lovedTracksList.isNotEmpty) 'lovedTracks': lovedTracksList,
        if (customPreferences.isNotEmpty)
          'preferredSeeds': customPreferences.take(8).toList(),
        if (todayVibe.isNotEmpty) 'todayVibe': todayVibe.take(4).toList(),
        if (recentSkipped.isNotEmpty)
          'avoidRightNow': recentSkipped.take(5).toList(),
        if (tasteProfile.skippedArtists.isNotEmpty)
          'dislikedArtists': tasteProfile.skippedArtists.take(10).toList(),
      },
      'candidates': [
        for (var i = 0; i < shortlist.length; i++)
          <String, Object?>{
            'index': i,
            'title': shortlist[i].title,
            'artist': shortlist[i].artist,
            if (shortlist[i].genre != null) 'genre': shortlist[i].genre,
            'score': double.parse(shortlist[i].score.toStringAsFixed(3)),
          },
      ],
    };

    try {
      final userPromptJson = jsonEncode(payload);
      final reqTimeout = Duration(
        milliseconds: config.aiTimeoutMs.clamp(2000, 45000),
      );
      late final String rawText;
      try {
        rawText = await _sendCompletion(
          provider: config.aiProvider,
          model: activeModel,
          apiKey: apiKey,
          baseUrl: config.aiBaseUrl,
          systemPrompt: systemPrompt,
          userPrompt: userPromptJson,
          timeout: reqTimeout,
          maxOutputTokens: 2048,
        );
      } on _AiHttpException catch (firstError) {
        if (firstError.statusCode == 429 &&
            config.aiProvider == AiProviderType.groq) {
          _aiErrorBackoffUntil['${config.aiProvider.name}|$activeModel'] =
              _now().add(const Duration(seconds: 35));
          final fallbackModel = groqPresetModels.firstWhere(
            (m) => m != activeModel && !isBackedOff(m),
            orElse: () => '',
          );
          if (fallbackModel.isEmpty) rethrow;
          SmartShuffleDebugLog.instance.log(
            'AI',
            '429 on $activeModel, switching to $fallbackModel',
          );
          activeModel = fallbackModel;
          rawText = await _sendCompletion(
            provider: config.aiProvider,
            model: activeModel,
            apiKey: apiKey,
            baseUrl: config.aiBaseUrl,
            systemPrompt: systemPrompt,
            userPrompt: userPromptJson,
            timeout: reqTimeout,
            maxOutputTokens: 2048,
          );
        } else {
          rethrow;
        }
      }
      final parsed = _extractJsonObject(rawText);
      if (parsed == null) {
        SmartShuffleDebugLog.instance.log(
          'AI',
          'JSON parse failed for ${config.aiProvider.name}/$activeModel (len=${rawText.length})',
        );
        return fallback;
      }

      final boosts = <int, ({double boost, String? reason})>{};
      final rawRanked = parsed['ranked'];
      if (rawRanked is List) {
        for (final item in rawRanked) {
          if (item is! Map) continue;
          final map = item.cast<String, dynamic>();
          final index = (map['index'] as num?)?.toInt();
          if (index == null || index < 0 || index >= shortlist.length) {
            continue;
          }
          final boost = ((map['boost'] as num?)?.toDouble() ?? 0.5).clamp(
            0.0,
            1.0,
          );
          final reason = map['reason']?.toString().trim();
          boosts[index] = (
            boost: boost,
            reason: (reason != null && reason.isNotEmpty) ? reason : null,
          );
        }
      }

      final result = <SmartShuffleCandidate>[];
      final hardBlockedKeys = <String>{
        ...blockedSongKeys,
        for (final item in recentHistory)
          _songKey(item.artist, item.title),
        if (currentTrack != null)
          _songKey(currentTrack.artist, currentTrack.title),
      };
      final shortlistIndexBySongKey = <String, int>{};

      for (var i = 0; i < shortlist.length; i++) {
        final item = shortlist[i];
        shortlistIndexBySongKey.putIfAbsent(
          _songKey(item.artist, item.title),
          () => result.length,
        );
        final adj = boosts[i];
        final isCoOccurrence = item.extra.containsKey('coOccurrenceSource');
        if (adj != null) {
          final verified = adj.boost >= 0.45;
          result.add(
            item.copyWith(
              score: item.score + adj.boost * 0.65 - (verified ? 0.0 : 0.20),
              reason: adj.reason ?? item.reason,
              extra: <String, dynamic>{
                ...item.extra,
                if (verified) 'aiVerified': true,
              },
            ),
          );
        } else if (boosts.isNotEmpty && !isCoOccurrence) {
          // Demote raw artist/top graph dumps that the AI chose not to boost.
          result.add(item.copyWith(score: item.score - 0.25));
        } else {
          result.add(item);
        }
      }
      if (fallback.length > shortlist.length) {
        for (final tail in fallback.skip(shortlist.length)) {
          result.add(tail);
        }
      }

      final rawDiscoveries =
          parsed['discoveries'] ??
          parsed['recommendations'] ??
          parsed['tracks'];
      if (rawDiscoveries is List) {
        var discoveryRank = 0;
        var blockedDrops = 0;
        var dupDrops = 0;
        final seenDiscoveryKeys = <String>{};
        final discoveryBonus = 0.06 * (config.discoveryLevel - 0.5);
        for (final item in rawDiscoveries.take(15)) {
          if (item is! Map) continue;
          final map = item.cast<String, dynamic>();
          final rawTitle = map['title']?.toString().trim() ?? '';
          final artist = map['artist']?.toString().trim() ?? '';
          final title = _sanitizeDiscoveryTitle(rawTitle, artist);
          if (title.isEmpty || artist.isEmpty) continue;
          if (webContext['isMashupOrEdit'] == true &&
              currentTrack != null &&
              normalizeLookupText(artist) ==
                  normalizeLookupText(currentTrack.artist)) {
            // Allow genuine sibling speed/edit cuts of the same motif, while
            // blocking unrelated hallucinated tracks stamped with the uploader.
            final comps = SmartShuffleCandidate.extractMashupOrEditComponents(
              currentTrack.title,
            );
            final normTitle = normalizeLookupText(title);
            final sharesMotif = comps.any(
              (c) => normTitle.contains(normalizeLookupText(c)),
            );
            if (!sharesMotif) {
              blockedDrops++;
              continue;
            }
          }
          if (_isArtistBlocked(artist, blockedArtists, tasteProfile)) {
            blockedDrops++;
            continue;
          }
          final key = _songKey(artist, title);
          if (hardBlockedKeys.contains(key)) {
            blockedDrops++;
            continue;
          }
          if (!seenDiscoveryKeys.add(key)) {
            dupDrops++;
            continue;
          }

          final genre = map['genre']?.toString().trim();
          final reason = map['reason']?.toString().trim();
          final lane = map['lane']?.toString().trim().toLowerCase();
          final existingIdx = shortlistIndexBySongKey[key];
          final targetScore = (0.96 + discoveryBonus - discoveryRank * 0.015)
              .clamp(0.60, 0.98);
          if (existingIdx != null && existingIdx < result.length) {
            final existing = result[existingIdx];
            result[existingIdx] = existing.copyWith(
              score: math.max(existing.score, targetScore),
              reason: (reason != null && reason.isNotEmpty)
                  ? reason
                  : existing.reason,
              extra: <String, dynamic>{
                ...existing.extra,
                'aiVerified': true,
                if (lane == 'core' || lane == 'fresh' || lane == 'drift')
                  'aiLane': lane,
              },
            );
            discoveryRank++;
            continue;
          }
          result.add(
            SmartShuffleCandidate(
              id: 'ai:$key',
              title: title,
              artist: artist,
              genre: (genre != null && genre.isNotEmpty) ? genre : null,
              source: '',
              origin: CandidateOrigin.extension,
              score: targetScore,
              reason: (reason != null && reason.isNotEmpty)
                  ? reason
                  : 'AI vibe match',
              extra: <String, dynamic>{
                'aiSuggested': true,
                if (lane == 'core' || lane == 'fresh' || lane == 'drift')
                  'aiLane': lane,
              },
            ),
          );
          discoveryRank++;
        }
        SmartShuffleDebugLog.instance.log(
          'AI',
          discoveryRank > 0
              ? 'Generated $discoveryRank vibe discovery pick(s) (${config.discoveryLabel})'
              : 'Generated 0 vibe discovery pick(s) (raw=${rawDiscoveries.length}, blocked=$blockedDrops, dup=$dupDrops)',
        );
      } else {
        SmartShuffleDebugLog.instance.log(
          'AI',
          'AI JSON missing discoveries list (keys=${parsed.keys.join(',')}) for ${config.aiProvider.name}/$activeModel',
        );
      }

      result.sort((a, b) => b.score.compareTo(a.score));
      return result;
    } catch (error) {
      _log.w('AI rerank failed, falling back to local score: $error');
      if (error is _AiHttpException &&
          error.statusCode >= 400 &&
          error.statusCode < 500) {
        _aiErrorBackoffUntil['${config.aiProvider.name}|$activeModel'] = _now()
            .add(
              Duration(seconds: error.statusCode == 429 ? 35 : 60),
            );
      }
      SmartShuffleDebugLog.instance.log('AI', 'Rerank fallback: $error');
      return fallback;
    }
  }

  /// Generates 3-4 personalized playlists (Daily Mix, Discover Weekly, Mood
  /// Mix, etc.) via BYOK AI JSON output with a clean local fallback.
  Future<List<SmartPlaylist>> generateSmartPlaylists({
    required TasteProfileSummary tasteProfile,
    required List<SmartShuffleCandidate> seedCandidates,
    required SmartShuffleConfig config,
    String prompt = '',
    TimeOfDayBucket? timeOfDay,
    int playlistCount = 4,
    int tracksPerPlaylist = 15,
    Set<String> blockedArtists = const <String>{},
    Set<String> blockedSongKeys = const <String>{},
  }) async {
    final targetLists = playlistCount.clamp(1, 4);
    final targetTracks = tracksPerPlaylist.clamp(1, 50);
    final bucket = timeOfDay ?? TimeOfDayBucket.fromDateTime(_now());

    final cleanCandidates = _filterBlocked(
      seedCandidates,
      blockedArtists: blockedArtists,
      blockedSongKeys: blockedSongKeys,
      tasteProfile: tasteProfile,
    );

    if (config.aiProvider == AiProviderType.none) {
      return _buildLocalSmartPlaylists(
        tasteProfile: tasteProfile,
        candidates: cleanCandidates,
        prompt: prompt,
        timeOfDay: bucket,
        playlistCount: targetLists,
        tracksPerPlaylist: targetTracks,
      );
    }

    final apiKey = await _resolveEffectiveKey(config);
    final model = _effectiveModel(config);
    if (apiKey.isEmpty ||
        model.isEmpty ||
        (config.aiProvider == AiProviderType.openaiCompatible &&
            !isValidHttpBaseUrl(config.aiBaseUrl))) {
      return _buildLocalSmartPlaylists(
        tasteProfile: tasteProfile,
        candidates: cleanCandidates,
        prompt: prompt,
        timeOfDay: bucket,
        playlistCount: targetLists,
        tracksPerPlaylist: targetTracks,
      );
    }

    final systemPrompt = targetLists == 1
        ? 'You are a music playlist curator. Generate exactly 1 cohesive '
              'playlist tailored to the listener profile and prompt, drawing '
              'from the seed library and complementary discoveries. '
              'Never include disliked artists. '
              'Reply ONLY with strict JSON of the form: '
              '{"playlists":[{"title":"...","description":"...",'
              '"tracks":[{"title":"...","artist":"...","genre":"...",'
              '"reason":"..."}]}]}.'
        : 'You are a music playlist curator. Generate $targetLists distinct '
              'personalized playlists such as Daily Mix, Discover Weekly, '
              'Mood Mix, and Deep Cuts, each with up to $targetTracks tracks. '
              'Blend tracks from the provided pool with fitting discoveries, '
              'and never include disliked artists. '
              'Reply ONLY with strict JSON of the form: '
              '{"playlists":[{"title":"...","description":"...",'
              '"tracks":[{"title":"...","artist":"...","genre":"...",'
              '"reason":"..."}]}]}.';

    final userPayload = <String, Object?>{
      'playlistCount': targetLists,
      'tracksPerPlaylist': targetTracks,
      'timeOfDay': bucket.label,
      if (prompt.trim().isNotEmpty) 'prompt': prompt.trim(),
      'tasteProfile': <String, Object?>{
        'topArtists': tasteProfile.topArtists.take(10).toList(),
        'topGenres': tasteProfile.topGenres.take(8).toList(),
        'recentTracks': tasteProfile.recentTracks.take(12).toList(),
        'dislikedArtists': tasteProfile.skippedArtists.take(12).toList(),
      },
      'seedPool': [
        for (final track in cleanCandidates.take(45))
          <String, Object?>{
            'title': track.title,
            'artist': track.artist,
            if (track.genre != null) 'genre': track.genre,
            'origin': track.origin.name,
          },
      ],
    };

    try {
      final rawText = await _sendCompletion(
        provider: config.aiProvider,
        model: model,
        apiKey: apiKey,
        baseUrl: config.aiBaseUrl,
        systemPrompt: systemPrompt,
        userPrompt: jsonEncode(userPayload),
        timeout: Duration(milliseconds: config.aiTimeoutMs.clamp(2000, 45000)),
        maxOutputTokens: 2800,
      );
      final parsed = _extractJsonObject(rawText);
      final rawPlaylists = parsed?['playlists'];
      if (rawPlaylists is! List || rawPlaylists.isEmpty) {
        return _buildLocalSmartPlaylists(
          tasteProfile: tasteProfile,
          candidates: cleanCandidates,
          prompt: prompt,
          timeOfDay: bucket,
          playlistCount: targetLists,
          tracksPerPlaylist: targetTracks,
        );
      }

      final poolByKey = <String, SmartShuffleCandidate>{
        for (final item in cleanCandidates)
          _songKey(item.artist, item.title): item,
      };
      final now = _now();
      final playlists = <SmartPlaylist>[];

      for (var i = 0; i < rawPlaylists.length && playlists.length < targetLists; i++) {
        final rawItem = rawPlaylists[i];
        if (rawItem is! Map) continue;
        final map = rawItem.cast<String, dynamic>();
        final title = map['title']?.toString().trim() ?? '';
        final description = map['description']?.toString().trim() ?? '';
        final rawTracks = map['tracks'];
        if (title.isEmpty || rawTracks is! List) continue;

        final tracks = <SmartShuffleCandidate>[];
        final seen = <String>{...blockedSongKeys};
        for (final t in rawTracks) {
          if (tracks.length >= targetTracks) break;
          if (t is! Map) continue;
          final tMap = t.cast<String, dynamic>();
          final tTitle = tMap['title']?.toString().trim() ?? '';
          final tArtist = tMap['artist']?.toString().trim() ?? '';
          if (tTitle.isEmpty || tArtist.isEmpty) continue;
          if (_isArtistBlocked(tArtist, blockedArtists, tasteProfile)) continue;

          final key = _songKey(tArtist, tTitle);
          if (!seen.add(key)) continue;

          final reason = tMap['reason']?.toString().trim();
          final genre = tMap['genre']?.toString().trim();
          final matched = poolByKey[key];
          if (matched != null) {
            tracks.add(
              matched.copyWith(
                reason: (reason != null && reason.isNotEmpty)
                    ? reason
                    : matched.reason,
              ),
            );
          } else {
            tracks.add(
              SmartShuffleCandidate(
                id: 'ai:$key',
                title: tTitle,
                artist: tArtist,
                genre: (genre != null && genre.isNotEmpty) ? genre : null,
                source: '',
                origin: CandidateOrigin.extension,
                score: (0.85 - tracks.length * 0.02).clamp(0.4, 0.9),
                reason: (reason != null && reason.isNotEmpty)
                    ? reason
                    : 'Curated for $title',
                extra: const <String, dynamic>{'aiSuggested': true},
              ),
            );
          }
        }

        if (tracks.isEmpty) continue;
        playlists.add(
          SmartPlaylist(
            id: 'smart_${now.millisecondsSinceEpoch}_${playlists.length}',
            title: title,
            prompt: prompt,
            description: description,
            tracks: tracks,
            createdAt: now,
            providerUsed: config.aiProvider,
          ),
        );
      }

      if (playlists.isEmpty) {
        return _buildLocalSmartPlaylists(
          tasteProfile: tasteProfile,
          candidates: cleanCandidates,
          prompt: prompt,
          timeOfDay: bucket,
          playlistCount: targetLists,
          tracksPerPlaylist: targetTracks,
        );
      }
      return playlists;
    } catch (error) {
      _log.w('AI playlist generation failed, using local fallback: $error');
      return _buildLocalSmartPlaylists(
        tasteProfile: tasteProfile,
        candidates: cleanCandidates,
        prompt: prompt,
        timeOfDay: bucket,
        playlistCount: targetLists,
        tracksPerPlaylist: targetTracks,
      );
    }
  }

  /// Verifies provider credentials, endpoint URL, and model availability for
  /// Settings "Test Key". Never includes the API key in returned messages.
  Future<AiConnectionResult> testConnection(SmartShuffleConfig config) async {
    if (config.aiProvider == AiProviderType.none) {
      return const AiConnectionResult(
        ok: false,
        message: 'Select an AI provider first (Zero-Key mode needs no key).',
      );
    }

    final model = _effectiveModel(config);
    if (model.isEmpty) {
      return const AiConnectionResult(
        ok: false,
        message: 'Model name is required.',
      );
    }

    if (config.aiProvider == AiProviderType.openaiCompatible &&
        !isValidHttpBaseUrl(config.aiBaseUrl)) {
      return const AiConnectionResult(
        ok: false,
        message: 'Enter a valid http:// or https:// base URL.',
      );
    }

    final apiKey = await _resolveEffectiveKey(config);
    if (apiKey.isEmpty && config.aiProvider != AiProviderType.openaiCompatible) {
      return const AiConnectionResult(
        ok: false,
        message: 'API key is required for this provider.',
      );
    }

    final started = _now();
    try {
      await _sendCompletion(
        provider: config.aiProvider,
        model: model,
        apiKey: apiKey,
        baseUrl: config.aiBaseUrl,
        systemPrompt: 'Reply with strict JSON: {"ok":true}',
        userPrompt: 'ping',
        timeout: Duration(milliseconds: config.aiTimeoutMs.clamp(2000, 30000)),
        maxOutputTokens: 24,
      );
      final elapsedMs = _now().difference(started).inMilliseconds;
      return AiConnectionResult(
        ok: true,
        message: 'Connected to $model (${elapsedMs}ms).',
        statusCode: 200,
        latencyMs: elapsedMs,
      );
    } on _AiHttpException catch (error) {
      return AiConnectionResult(
        ok: false,
        message: error.userMessage,
        statusCode: error.statusCode,
      );
    } on TimeoutException {
      return const AiConnectionResult(
        ok: false,
        message: 'Connection timed out.',
      );
    } on SocketException {
      return const AiConnectionResult(
        ok: false,
        message: 'Network unreachable. Check your internet connection.',
      );
    } on http.ClientException {
      return const AiConnectionResult(
        ok: false,
        message: 'Could not reach provider endpoint.',
      );
    } catch (error) {
      return AiConnectionResult(
        ok: false,
        message: 'Connection failed (${error.runtimeType}).',
      );
    }
  }

  Future<String> _resolveEffectiveKey(SmartShuffleConfig config) async {
    final provided = config.activeApiKey.trim();
    final compileDefault =
        SecureSmartShuffleKeyStore.dartDefineDefaultFor(config.aiProvider).trim();
    if (provided.isNotEmpty && provided != compileDefault) {
      return provided;
    }
    final stored = await _keyStore.loadApiKey(config.aiProvider);
    if (stored.isNotEmpty) return stored;
    return provided;
  }

  static String _effectiveModel(SmartShuffleConfig config) {
    var trimmed = config.aiModel.trim();
    if (config.aiProvider == AiProviderType.groq) {
      if (trimmed == 'qwen3.8-27b' ||
          trimmed == 'qwen/qwen3.8-27b' ||
          trimmed == 'llama-3.1-8b-instant') {
        trimmed = 'openai/gpt-oss-120b';
      }
    }
    if (trimmed.isNotEmpty) return trimmed;
    return defaultModelFor(config.aiProvider);
  }

  Future<String> _sendCompletion({
    required AiProviderType provider,
    required String model,
    required String apiKey,
    required String baseUrl,
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    required int maxOutputTokens,
  }) async {
    if (provider == AiProviderType.gemini) {
      return _sendGemini(
        model: model,
        apiKey: apiKey,
        systemPrompt: systemPrompt,
        userPrompt: userPrompt,
        timeout: timeout,
        maxOutputTokens: maxOutputTokens,
      );
    }

    final root = provider == AiProviderType.groq
        ? groqBaseUrl
        : normalizeOpenAiBaseUrl(baseUrl);
    final uri = Uri.parse('$root/chat/completions');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
    };

    var useJsonFormat = provider == AiProviderType.groq;
    var useLowReasoning =
        provider == AiProviderType.groq && model.startsWith('openai/gpt-oss');
    final effectiveMaxTokens = maxOutputTokens;
    for (var attempt = 0; attempt < 2; attempt++) {
      final body = <String, Object?>{
        'model': model,
        'messages': <Map<String, String>>[
          <String, String>{'role': 'system', 'content': systemPrompt},
          <String, String>{'role': 'user', 'content': userPrompt},
        ],
        'temperature': 0.3,
        'max_tokens': effectiveMaxTokens,
        if (useLowReasoning) 'reasoning_effort': 'low',
        if (useJsonFormat)
          'response_format': <String, String>{'type': 'json_object'},
      };

      final response = await _client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);

      final text = utf8.decode(response.bodyBytes, allowMalformed: true);
      if (response.statusCode == 200) {
        return _extractOpenAiText(text);
      }

      final lowerError = text.toLowerCase();
      if (response.statusCode == 400 &&
          ((useJsonFormat && lowerError.contains('response_format')) ||
              (useLowReasoning && lowerError.contains('reasoning_effort')))) {
        if (lowerError.contains('response_format')) useJsonFormat = false;
        if (lowerError.contains('reasoning_effort')) useLowReasoning = false;
        continue;
      }
      throw _httpErrorFor(response.statusCode, text);
    }
    throw const _AiHttpException(400, 'Provider rejected request.');
  }

  Future<String> _sendGemini({
    required String model,
    required String apiKey,
    required String systemPrompt,
    required String userPrompt,
    required Duration timeout,
    required int maxOutputTokens,
  }) async {
    final uri = Uri.parse(
      '$geminiBaseUrl/models/${Uri.encodeComponent(model)}:generateContent',
    );
    final major = int.tryParse(
      RegExp(r'^gemini-(\d+)').firstMatch(model)?.group(1) ?? '',
    );
    final isModern = major != null && major >= 3;

    final body = <String, Object?>{
      'systemInstruction': <String, Object?>{
        'parts': <Map<String, String>>[
          <String, String>{'text': systemPrompt},
        ],
      },
      'contents': <Map<String, Object?>>[
        <String, Object?>{
          'role': 'user',
          'parts': <Map<String, String>>[
            <String, String>{'text': userPrompt},
          ],
        },
      ],
      'generationConfig': <String, Object?>{
        'responseMimeType': 'application/json',
        'maxOutputTokens': maxOutputTokens,
        if (isModern)
          'thinkingConfig': <String, String>{'thinkingLevel': 'low'}
        else
          'temperature': 0.3,
      },
    };

    final response = await _client
        .post(
          uri,
          headers: <String, String>{
            'Content-Type': 'application/json',
            'x-goog-api-key': apiKey,
          },
          body: jsonEncode(body),
        )
        .timeout(timeout);

    final text = utf8.decode(response.bodyBytes, allowMalformed: true);
    if (response.statusCode != 200) {
      throw _httpErrorFor(response.statusCode, text);
    }
    return _extractGeminiText(text);
  }

  static String _extractGeminiText(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) throw const FormatException('Invalid Gemini response');
    final map = decoded.cast<String, dynamic>();
    final candidates = map['candidates'];
    if (candidates is! List || candidates.isEmpty || candidates.first is! Map) {
      throw const FormatException('Missing Gemini candidates');
    }
    final candidate = (candidates.first as Map<Object?, Object?>)
        .cast<String, dynamic>();
    final content = candidate['content'];
    if (content is! Map) return '';
    final parts = content['parts'];
    if (parts is! List) return '';
    final buffer = StringBuffer();
    for (final part in parts) {
      if (part is! Map) continue;
      final pMap = part.cast<String, dynamic>();
      if (pMap['thought'] == true) continue;
      final text = pMap['text']?.toString();
      if (text != null) buffer.write(text);
    }
    return buffer.toString();
  }

  static String _extractOpenAiText(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      throw const FormatException('Invalid OpenAI response');
    }
    final map = decoded.cast<String, dynamic>();
    final choices = map['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const FormatException('Missing choices');
    }
    final choice = (choices.first as Map<Object?, Object?>)
        .cast<String, dynamic>();
    final message = choice['message'];
    if (message is! Map) return '';
    final content = message['content'];
    if (content is List) {
      return [
        for (final part in content)
          if (part is Map) part['text']?.toString() ?? '',
      ].join();
    }
    return content?.toString() ?? '';
  }

  static Map<String, dynamic>? _extractJsonObject(String raw) {
    var trimmed = raw
        .replaceAll(
          RegExp(r'<think>[\s\S]*?</think>', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'<think>[\s\S]*$', caseSensitive: false), '')
        .trim();
    if (trimmed.isEmpty) return null;
    final fenceMatch = RegExp(
      r'```[a-zA-Z0-9_-]*\s*\n?([\s\S]*?)\n?```',
    ).firstMatch(trimmed);
    if (fenceMatch != null) {
      trimmed = (fenceMatch.group(1) ?? '').trim();
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } on FormatException {
      // Fallback: extract first outermost {...} block if wrapped in prose.
    }
    final start = trimmed.indexOf('{');
    final end = trimmed.lastIndexOf('}');
    if (start >= 0 && end > start) {
      try {
        final decoded = jsonDecode(trimmed.substring(start, end + 1));
        if (decoded is Map) return decoded.cast<String, dynamic>();
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  static _AiHttpException _httpErrorFor(int statusCode, String body) {
    if (statusCode == 401 || statusCode == 403) {
      return _AiHttpException(statusCode, 'Invalid or unauthorized API key.');
    }
    if (statusCode == 404) {
      return _AiHttpException(statusCode, 'Model or endpoint not found.');
    }
    if (statusCode == 429) {
      return _AiHttpException(statusCode, 'Rate limit or free quota exceeded.');
    }
    if (statusCode >= 500) {
      return _AiHttpException(
        statusCode,
        'Provider service unavailable (HTTP $statusCode).',
      );
    }
    final lower = body.toLowerCase();
    if (lower.contains('api key') || lower.contains('invalid_api_key')) {
      return _AiHttpException(statusCode, 'API key rejected by provider.');
    }
    return _AiHttpException(
      statusCode,
      'Provider returned HTTP $statusCode.',
    );
  }

  List<SmartPlaylist> _buildLocalSmartPlaylists({
    required TasteProfileSummary tasteProfile,
    required List<SmartShuffleCandidate> candidates,
    required String prompt,
    required TimeOfDayBucket timeOfDay,
    required int playlistCount,
    required int tracksPerPlaylist,
  }) {
    final now = _now();
    final sorted = List<SmartShuffleCandidate>.of(candidates)
      ..sort((a, b) => b.score.compareTo(a.score));

    final cleanPrompt = prompt.trim();
    if (playlistCount == 1) {
      final selected = _selectTracksForPrompt(
        candidates: sorted,
        prompt: cleanPrompt,
        tasteProfile: tasteProfile,
        limit: tracksPerPlaylist,
      );
      final title = cleanPrompt.isNotEmpty
          ? _titleFromPrompt(cleanPrompt)
          : _moodTitleForBucket(timeOfDay);
      final description = cleanPrompt.isNotEmpty
          ? 'Curated locally for "$cleanPrompt"'
          : 'Locally curated mix for ${timeOfDay.label} listening';
      return <SmartPlaylist>[
        SmartPlaylist(
          id: 'local_${now.millisecondsSinceEpoch}_0',
          title: title,
          prompt: cleanPrompt,
          description: description,
          tracks: selected,
          createdAt: now,
          providerUsed: AiProviderType.none,
        ),
      ];
    }

    final playlists = <SmartPlaylist>[];
    final usedGlobally = <String>{};

    // 1. Daily Mix: familiar favorites + top artists.
    final topArtistKeys = tasteProfile.topArtists
        .take(6)
        .map(normalizeLookupText)
        .toSet();
    final dailyRanked = List<SmartShuffleCandidate>.of(sorted)
      ..sort((a, b) {
        final aFav = topArtistKeys.contains(normalizeLookupText(a.artist))
            ? 0.25
            : 0.0;
        final bFav = topArtistKeys.contains(normalizeLookupText(b.artist))
            ? 0.25
            : 0.0;
        return (b.score + bFav).compareTo(a.score + aFav);
      });
    final dailyTracks = _takeSpaced(
      dailyRanked,
      limit: tracksPerPlaylist,
      avoidSongKeys: usedGlobally,
    );
    usedGlobally.addAll([
      for (final t in dailyTracks) _songKey(t.artist, t.title),
    ]);
    final topArtistSubtitle = tasteProfile.topArtists.isNotEmpty
        ? tasteProfile.topArtists.take(3).join(', ')
        : 'your listening history';
    playlists.add(
      SmartPlaylist(
        id: 'local_${now.millisecondsSinceEpoch}_daily',
        title: 'Daily Mix',
        prompt: cleanPrompt,
        description: 'Built around $topArtistSubtitle',
        tracks: dailyTracks,
        createdAt: now,
        providerUsed: AiProviderType.none,
      ),
    );

    // 2. Discover Weekly: external/extension/novel tracks first.
    final discoverRanked = List<SmartShuffleCandidate>.of(sorted)
      ..sort((a, b) {
        final aNovel = a.origin != CandidateOrigin.localLibrary ? 0.45 : 0.0;
        final bNovel = b.origin != CandidateOrigin.localLibrary ? 0.45 : 0.0;
        return (b.score + bNovel).compareTo(a.score + aNovel);
      });
    var discoverTracks = _takeSpaced(
      discoverRanked,
      limit: tracksPerPlaylist,
      avoidSongKeys: usedGlobally,
    );
    if (discoverTracks.isEmpty) {
      discoverTracks = _takeSpaced(sorted, limit: tracksPerPlaylist);
    }
    usedGlobally.addAll([
      for (final t in discoverTracks) _songKey(t.artist, t.title),
    ]);
    playlists.add(
      SmartPlaylist(
        id: 'local_${now.millisecondsSinceEpoch}_discover',
        title: 'Discover Weekly',
        prompt: cleanPrompt,
        description: 'Fresh similar tracks beyond your usual rotation',
        tracks: discoverTracks,
        createdAt: now,
        providerUsed: AiProviderType.none,
      ),
    );

    // 3. Mood / Prompt Mix.
    if (playlists.length < playlistCount) {
      final moodTracks = _selectTracksForPrompt(
        candidates: sorted,
        prompt: cleanPrompt,
        tasteProfile: tasteProfile,
        limit: tracksPerPlaylist,
        avoidSongKeys: usedGlobally,
      );
      final finalMood = moodTracks.isNotEmpty
          ? moodTracks
          : _takeSpaced(sorted, limit: tracksPerPlaylist);
      usedGlobally.addAll([
        for (final t in finalMood) _songKey(t.artist, t.title),
      ]);
      playlists.add(
        SmartPlaylist(
          id: 'local_${now.millisecondsSinceEpoch}_mood',
          title: cleanPrompt.isNotEmpty
              ? _titleFromPrompt(cleanPrompt)
              : _moodTitleForBucket(timeOfDay),
          prompt: cleanPrompt,
          description: cleanPrompt.isNotEmpty
              ? 'Matched to "$cleanPrompt"'
              : 'Tailored to your ${timeOfDay.label} vibe',
          tracks: finalMood,
          createdAt: now,
          providerUsed: AiProviderType.none,
        ),
      );
    }

    // 4. Deep Cuts / Genre Spotlight.
    if (playlists.length < playlistCount) {
      final spotlightGenre = tasteProfile.topGenres.isNotEmpty
          ? tasteProfile.topGenres.first
          : null;
      final deepRanked = List<SmartShuffleCandidate>.of(sorted)
        ..sort((a, b) {
          final aMatch = spotlightGenre != null &&
                  normalizeLookupText(a.genre)
                      .contains(normalizeLookupText(spotlightGenre))
              ? 0.35
              : 0.0;
          final bMatch = spotlightGenre != null &&
                  normalizeLookupText(b.genre)
                      .contains(normalizeLookupText(spotlightGenre))
              ? 0.35
              : 0.0;
          return (b.score + bMatch).compareTo(a.score + aMatch);
        });
      var deepTracks = _takeSpaced(
        deepRanked,
        limit: tracksPerPlaylist,
        avoidSongKeys: usedGlobally,
      );
      if (deepTracks.isEmpty) {
        deepTracks = _takeSpaced(
          deepRanked.reversed.toList(growable: false),
          limit: tracksPerPlaylist,
        );
      }
      playlists.add(
        SmartPlaylist(
          id: 'local_${now.millisecondsSinceEpoch}_spotlight',
          title: spotlightGenre != null
              ? '$spotlightGenre Mix'
              : 'Deep Cuts Mix',
          prompt: cleanPrompt,
          description: spotlightGenre != null
              ? 'Deeper cuts in $spotlightGenre'
              : 'Rediscovered tracks from your catalog and graph',
          tracks: deepTracks,
          createdAt: now,
          providerUsed: AiProviderType.none,
        ),
      );
    }

    return playlists;
  }

  static List<SmartShuffleCandidate> _selectTracksForPrompt({
    required List<SmartShuffleCandidate> candidates,
    required String prompt,
    required TasteProfileSummary tasteProfile,
    required int limit,
    Set<String> avoidSongKeys = const <String>{},
  }) {
    final tokens = normalizeLookupText(prompt)
        .split(RegExp(r'\s+'))
        .where((t) => t.length >= 2)
        .toSet();
    if (tokens.isEmpty) {
      return _takeSpaced(
        candidates,
        limit: limit,
        avoidSongKeys: avoidSongKeys,
      );
    }

    final scored = List<SmartShuffleCandidate>.of(candidates)
      ..sort((a, b) {
        final aScore = a.score + _promptOverlap(a, tokens);
        final bScore = b.score + _promptOverlap(b, tokens);
        return bScore.compareTo(aScore);
      });
    return _takeSpaced(scored, limit: limit, avoidSongKeys: avoidSongKeys);
  }

  static double _promptOverlap(
    SmartShuffleCandidate candidate,
    Set<String> tokens,
  ) {
    final hay = normalizeLookupText(
      '${candidate.title} ${candidate.artist} ${candidate.album} '
      '${candidate.genre ?? ''} ${candidate.reason ?? ''}',
    );
    var hits = 0;
    for (final token in tokens) {
      if (hay.contains(token)) hits++;
    }
    return math.min(1.0, hits * 0.35);
  }

  static List<SmartShuffleCandidate> _takeSpaced(
    List<SmartShuffleCandidate> source, {
    required int limit,
    Set<String> avoidSongKeys = const <String>{},
  }) {
    final picked = <SmartShuffleCandidate>[];
    final deferred = <SmartShuffleCandidate>[];
    final seenSongs = <String>{...avoidSongKeys};
    String lastArtist = '';

    for (final item in source) {
      if (picked.length >= limit) break;
      final key = _songKey(item.artist, item.title);
      if (!seenSongs.add(key)) continue;
      final artist = normalizeLookupText(item.artist);
      if (artist.isNotEmpty && artist == lastArtist) {
        deferred.add(item);
        continue;
      }
      picked.add(item);
      lastArtist = artist;
    }

    for (final item in deferred) {
      if (picked.length >= limit) break;
      picked.add(item);
    }
    return picked;
  }

  static List<SmartShuffleCandidate> _filterBlocked(
    List<SmartShuffleCandidate> input, {
    required Set<String> blockedArtists,
    required Set<String> blockedSongKeys,
    required TasteProfileSummary tasteProfile,
  }) {
    return [
      for (final item in input)
        if (!blockedSongKeys.contains(_songKey(item.artist, item.title)) &&
            !blockedSongKeys.contains(item.trackKey) &&
            !_isArtistBlocked(item.artist, blockedArtists, tasteProfile))
          item,
    ];
  }

  static bool _isArtistBlocked(
    String artist,
    Set<String> blockedArtists,
    TasteProfileSummary tasteProfile,
  ) {
    final normalized = normalizeLookupText(artist);
    if (normalized.isEmpty) return false;
    if (blockedArtists.contains(normalized)) return true;
    for (final skipped in tasteProfile.skippedArtists) {
      if (normalizeLookupText(skipped) == normalized) return true;
    }
    return false;
  }

  static String _moodTitleForBucket(TimeOfDayBucket bucket) => switch (bucket) {
    TimeOfDayBucket.morning => 'Morning Boost',
    TimeOfDayBucket.afternoon => 'Afternoon Flow',
    TimeOfDayBucket.evening => 'Evening Chill',
    TimeOfDayBucket.night => 'Late Night Mix',
  };

  static String _titleFromPrompt(String prompt) {
    final words = prompt
        .trim()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .take(4)
        .map((w) => '${w[0].toUpperCase()}${w.substring(1)}')
        .join(' ');
    return words.isEmpty ? 'Mood Mix' : '$words Mix';
  }

  static String _sanitizeDiscoveryTitle(String rawTitle, String artist) {
    var title = rawTitle.trim();
    if (title.isEmpty) return '';
    final cleanArtist = normalizeLookupText(artist);
    final sepIdx = title.lastIndexOf(' - ');
    if (sepIdx > 0) {
      final trailing = title.substring(sepIdx + 3).trim();
      final normTrailing = normalizeLookupText(trailing);
      if (cleanArtist.isNotEmpty &&
          (normTrailing == cleanArtist ||
              normTrailing.contains(cleanArtist) ||
              cleanArtist.contains(normTrailing))) {
        title = title.substring(0, sepIdx).trim();
      }
    }
    return title;
  }

  static String _songKey(String artist, String title) =>
      '${normalizeLookupText(artist)}|${normalizeLookupText(title)}';
}

class _AiHttpException implements Exception {
  const _AiHttpException(this.statusCode, this.userMessage);

  final int statusCode;
  final String userMessage;

  @override
  String toString() => 'HTTP $statusCode: $userMessage';
}
