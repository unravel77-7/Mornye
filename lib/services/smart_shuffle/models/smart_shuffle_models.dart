/// Pure Dart data models for Smart Shuffle, AI Playlists, and the Rolling
/// Temp Cache.
library;

import 'package:mornye/utils/artist_utils.dart' show primaryArtistTagValue;

/// Playback shuffle mode presented by player controls.
enum SmartShuffleMode { off, shuffle, smartShuffle }

/// Supported external AI providers for Smart Shuffle & AI playlist generation.
///
/// [none] runs 100% locally using Mornye's existing listening statistics and
/// taste/metadata signals with zero external network calls.
enum AiProviderType { none, gemini, groq, openaiCompatible }

/// Where a resolved or suggested candidate track originated.
enum CandidateOrigin { localLibrary, downloadHistory, networkServer, extension }

/// Listener interaction recorded during playback for taste & ranking updates.
enum TrackFeedbackKind {
  played,
  completed,
  skipped,
  replayed,
  endorsed,
  dismissed,
}

/// A track candidate scored by the Smart Shuffle brain or returned by AI /
/// bridge resolvers.
class SmartShuffleCandidate {
  const SmartShuffleCandidate({
    required this.id,
    required this.title,
    required this.artist,
    this.album = '',
    this.genre,
    this.isrc,
    this.durationMs,
    this.coverUrl,
    required this.source,
    required this.origin,
    this.extensionId,
    this.providerTrackId,
    this.cachedLocalPath,
    this.score = 0.0,
    this.reason,
    this.extra = const <String, dynamic>{},
  });

  final String id;
  final String title;
  final String artist;
  final String album;
  final String? genre;
  final String? isrc;
  final int? durationMs;
  final String? coverUrl;

  /// Canonical playback or resolution identifier: local file path,
  /// `content://` URI, `network://<connId>/<path>`, or extension/remote URI.
  final String source;
  final CandidateOrigin origin;
  final String? extensionId;
  final String? providerTrackId;
  final String? cachedLocalPath;
  final double score;
  final String? reason;
  final Map<String, dynamic> extra;

  static final RegExp mashupSeparatorPattern = RegExp(
    r'\s+(?:x|×|vs\.?)\s+',
    caseSensitive: false,
  );
  static final RegExp editOrMashupTitlePattern = RegExp(
    r'\b(slowed|ultra\s*slowed|sped\s*up|speed\s*up|reverb|mashup|nightcore|tiktok|tik\s*tok)\b',
    caseSensitive: false,
  );
  static final RegExp _editNoiseInComponentPattern = RegExp(
    r'\b(slowed|ultra|sped\s*up|speed\s*up|reverb|mashup|nightcore|tiktok|tik\s*tok|edit|remix|version|ver\.?|audio|loop)\b',
    caseSensitive: false,
  );
  static final RegExp _whitespacePattern = RegExp(r'\s+');
  static final RegExp _hyphenPattern = RegExp(
    r'[\u2010\u2011\u2012\u2013\u2014\u2015\u2212\uFE58\uFE63\uFF0D]',
  );
  static final RegExp _windowsDrivePathPattern = RegExp(r'^[a-zA-Z]:[\\/]');

  /// Returns true if [title] looks like a mashup (`A x B`) or slowed/sped-up/
  /// reverb community edit whose uploader artist may be a small re-uploader.
  static bool isMashupOrEditTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return false;
    return editOrMashupTitlePattern.hasMatch(trimmed) ||
        mashupSeparatorPattern.hasMatch(trimmed);
  }

  /// Extracts underlying song phrases from mashup/edit titles such as
  /// `"brooklynbloodpop x vacation bible school (slowed)"` ->
  /// `["brooklynbloodpop", "vacation bible school"]`.
  static List<String> extractMashupOrEditComponents(String title) {
    final cleaned = title
        .replaceAll(_decorativeBracketPattern, ' ')
        .replaceAll(_editNoiseInComponentPattern, ' ')
        .replaceAll(_whitespacePattern, ' ')
        .trim();
    if (cleaned.isEmpty) return const <String>[];
    final parts = cleaned
        .split(mashupSeparatorPattern)
        .map(
          (p) => p
              .replaceAll(_nonWordSpacePattern, ' ')
              .replaceAll(_whitespacePattern, ' ')
              .trim(),
        )
        .where((p) => p.length >= 3)
        .toList(growable: false);
    if (parts.isEmpty) return <String>[cleaned];
    return parts.take(3).toList(growable: false);
  }

  static final RegExp _distinctVariantPattern = RegExp(
    r'\b(slowed|reverb|sped\s*up|nightcore|instrumental|acoustic|live|karaoke|remix)\b',
    caseSensitive: false,
  );
  static final RegExp _decorativeBracketPattern = RegExp(
    r'[\(\[][^\)\]]*[\)\]]',
  );
  static final RegExp _nonWordSpacePattern = RegExp(
    r'[^\p{L}\p{M}\p{N}\s]',
    unicode: true,
  );

  /// Unified cache/in-flight deduplication key normalized across punctuation
  /// and decorative parentheticals while keeping distinct audio variants separate.
  static String normalizedSongKey({
    required String title,
    required String artist,
  }) {
    String cleanTitle = title
        .replaceAll(_hyphenPattern, '-')
        .trim()
        .toLowerCase();
    cleanTitle = cleanTitle.replaceAllMapped(_decorativeBracketPattern, (m) {
      final segment = m.group(0) ?? '';
      return _distinctVariantPattern.hasMatch(segment) ? ' $segment ' : ' ';
    });
    cleanTitle = cleanTitle
        .replaceAll(_nonWordSpacePattern, ' ')
        .replaceAll(_whitespacePattern, ' ')
        .trim();

    var primaryArtist = primaryArtistTagValue(artist).toLowerCase();
    primaryArtist = primaryArtist
        .replaceAll(_nonWordSpacePattern, ' ')
        .replaceAll(_whitespacePattern, ' ')
        .trim();

    if (cleanTitle.isEmpty && primaryArtist.isEmpty) return '';
    return 'song:$primaryArtist|$cleanTitle';
  }

  /// Stable cache/dedup key derived from [source] when a real path/URI, else
  /// a unified normalized song key so Play Now and Smart Shuffle share cache.
  String get trackKey {
    if (source.startsWith('/') ||
        _windowsDrivePathPattern.hasMatch(source) ||
        source.contains('://') ||
        source.startsWith('content:') ||
        source.startsWith('file:')) {
      return source;
    }
    final unified = normalizedSongKey(title: title, artist: artist);
    if (unified.isNotEmpty) return unified;
    return id.trim();
  }

  SmartShuffleCandidate copyWith({
    String? id,
    String? title,
    String? artist,
    String? album,
    String? genre,
    String? isrc,
    int? durationMs,
    String? coverUrl,
    String? source,
    CandidateOrigin? origin,
    String? extensionId,
    String? providerTrackId,
    String? cachedLocalPath,
    double? score,
    String? reason,
    Map<String, dynamic>? extra,
  }) {
    return SmartShuffleCandidate(
      id: id ?? this.id,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      genre: genre ?? this.genre,
      isrc: isrc ?? this.isrc,
      durationMs: durationMs ?? this.durationMs,
      coverUrl: coverUrl ?? this.coverUrl,
      source: source ?? this.source,
      origin: origin ?? this.origin,
      extensionId: extensionId ?? this.extensionId,
      providerTrackId: providerTrackId ?? this.providerTrackId,
      cachedLocalPath: cachedLocalPath ?? this.cachedLocalPath,
      score: score ?? this.score,
      reason: reason ?? this.reason,
      extra: extra ?? this.extra,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'title': title,
    'artist': artist,
    'album': album,
    if (genre != null) 'genre': genre,
    if (isrc != null) 'isrc': isrc,
    if (durationMs != null) 'durationMs': durationMs,
    if (coverUrl != null) 'coverUrl': coverUrl,
    'source': source,
    'origin': origin.name,
    if (extensionId != null) 'extensionId': extensionId,
    if (providerTrackId != null) 'providerTrackId': providerTrackId,
    if (cachedLocalPath != null) 'cachedLocalPath': cachedLocalPath,
    'score': score,
    if (reason != null) 'reason': reason,
    if (extra.isNotEmpty) 'extra': extra,
  };

  factory SmartShuffleCandidate.fromJson(Map<String, dynamic> json) {
    final rawOrigin = json['origin']?.toString();
    final origin = CandidateOrigin.values.firstWhere(
      (value) => value.name == rawOrigin,
      orElse: () => CandidateOrigin.localLibrary,
    );
    return SmartShuffleCandidate(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      genre: json['genre']?.toString(),
      isrc: json['isrc']?.toString(),
      durationMs: (json['durationMs'] as num?)?.toInt(),
      coverUrl: json['coverUrl']?.toString(),
      source: json['source']?.toString() ?? '',
      origin: origin,
      extensionId: json['extensionId']?.toString(),
      providerTrackId: json['providerTrackId']?.toString(),
      cachedLocalPath: json['cachedLocalPath']?.toString(),
      score: _finiteDouble(json['score'], fallback: 0.0),
      reason: json['reason']?.toString(),
      extra: (json['extra'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
  }
}

/// Compact summary of the listener's recent listening behavior for local
/// scoring and optional AI prompt grounding.
class TasteProfileSummary {
  const TasteProfileSummary({
    this.topArtists = const <String>[],
    this.topGenres = const <String>[],
    this.recentTracks = const <String>[],
    this.skippedArtists = const <String>[],
    this.totalPlays = 0,
    this.totalListeningMs = 0,
    required this.generatedAt,
  });

  final List<String> topArtists;
  final List<String> topGenres;
  final List<String> recentTracks;
  final List<String> skippedArtists;
  final int totalPlays;
  final int totalListeningMs;
  final DateTime generatedAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'topArtists': topArtists,
    'topGenres': topGenres,
    'recentTracks': recentTracks,
    'skippedArtists': skippedArtists,
    'totalPlays': totalPlays,
    'totalListeningMs': totalListeningMs,
    'generatedAt': generatedAt.toIso8601String(),
  };

  factory TasteProfileSummary.fromJson(Map<String, dynamic> json) {
    return TasteProfileSummary(
      topArtists: _stringList(json['topArtists']),
      topGenres: _stringList(json['topGenres']),
      recentTracks: _stringList(json['recentTracks']),
      skippedArtists: _stringList(json['skippedArtists']),
      totalPlays: (json['totalPlays'] as num?)?.toInt() ?? 0,
      totalListeningMs: (json['totalListeningMs'] as num?)?.toInt() ?? 0,
      generatedAt:
          DateTime.tryParse(json['generatedAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

/// Playback outcome event fed back into the Smart Shuffle brain.
class TrackFeedbackEvent {
  const TrackFeedbackEvent({
    required this.trackId,
    required this.source,
    required this.title,
    required this.artist,
    this.album = '',
    this.genre,
    required this.kind,
    this.listenedMs = 0,
    this.durationMs,
    this.completionRatio,
    required this.occurredAt,
  });

  final String trackId;
  final String source;
  final String title;
  final String artist;
  final String album;
  final String? genre;
  final TrackFeedbackKind kind;
  final int listenedMs;
  final int? durationMs;
  final double? completionRatio;
  final DateTime occurredAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'trackId': trackId,
    'source': source,
    'title': title,
    'artist': artist,
    'album': album,
    if (genre != null) 'genre': genre,
    'kind': kind.name,
    'listenedMs': listenedMs,
    if (durationMs != null) 'durationMs': durationMs,
    if (completionRatio != null) 'completionRatio': completionRatio,
    'occurredAt': occurredAt.toIso8601String(),
  };

  factory TrackFeedbackEvent.fromJson(Map<String, dynamic> json) {
    final rawKind = json['kind']?.toString();
    final kind = TrackFeedbackKind.values.firstWhere(
      (value) => value.name == rawKind,
      orElse: () => TrackFeedbackKind.played,
    );
    return TrackFeedbackEvent(
      trackId: json['trackId']?.toString() ?? '',
      source: json['source']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      genre: json['genre']?.toString(),
      kind: kind,
      listenedMs: (json['listenedMs'] as num?)?.toInt() ?? 0,
      durationMs: (json['durationMs'] as num?)?.toInt(),
      completionRatio: _nullableFiniteDouble(json['completionRatio']),
      occurredAt:
          DateTime.tryParse(json['occurredAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

/// Generated playlist ready for playback preview or saving into Mornye
/// collections.
class SmartPlaylist {
  const SmartPlaylist({
    required this.id,
    required this.title,
    required this.prompt,
    this.description = '',
    required this.tracks,
    required this.createdAt,
    this.providerUsed = AiProviderType.none,
    this.isSavedToLibrary = false,
  });

  final String id;
  final String title;
  final String prompt;
  final String description;
  final List<SmartShuffleCandidate> tracks;
  final DateTime createdAt;
  final AiProviderType providerUsed;
  final bool isSavedToLibrary;

  SmartPlaylist copyWith({
    String? id,
    String? title,
    String? prompt,
    String? description,
    List<SmartShuffleCandidate>? tracks,
    DateTime? createdAt,
    AiProviderType? providerUsed,
    bool? isSavedToLibrary,
  }) {
    return SmartPlaylist(
      id: id ?? this.id,
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      description: description ?? this.description,
      tracks: tracks ?? this.tracks,
      createdAt: createdAt ?? this.createdAt,
      providerUsed: providerUsed ?? this.providerUsed,
      isSavedToLibrary: isSavedToLibrary ?? this.isSavedToLibrary,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'title': title,
    'prompt': prompt,
    'description': description,
    'tracks': [for (final track in tracks) track.toJson()],
    'createdAt': createdAt.toIso8601String(),
    'providerUsed': providerUsed.name,
    'isSavedToLibrary': isSavedToLibrary,
  };

  factory SmartPlaylist.fromJson(Map<String, dynamic> json) {
    final rawProvider = json['providerUsed']?.toString();
    final provider = AiProviderType.values.firstWhere(
      (value) => value.name == rawProvider,
      orElse: () => AiProviderType.none,
    );
    final rawTracks = json['tracks'] as List<dynamic>? ?? const <dynamic>[];
    return SmartPlaylist(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      prompt: json['prompt']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      tracks: [
        for (final item in rawTracks)
          if (item is Map)
            SmartShuffleCandidate.fromJson(item.cast<String, dynamic>()),
      ],
      createdAt:
          DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      providerUsed: provider,
      isSavedToLibrary: json['isSavedToLibrary'] == true,
    );
  }
}

/// Configuration for Smart Shuffle, AI providers, and the rolling temp cache.
///
/// Non-secret preferences serialize via [toJson]; API keys should be stored in
/// `FlutterSecureStorage` using `secureStorageAndroidOptions` /
/// `secureStorageMacOsOptions` and only fall back to `--dart-define` defaults.
class SmartShuffleConfig {
  const SmartShuffleConfig({
    this.mode = SmartShuffleMode.off,
    this.aiProvider = AiProviderType.none,
    this.aiModel = '',
    this.aiBaseUrl = '',
    this.geminiApiKey = defaultGeminiApiKey,
    this.groqApiKey = defaultGroqApiKey,
    this.openAiCompatibleApiKey = defaultOpenAiCompatibleApiKey,
    this.maxCacheBytes = defaultMaxCacheBytes,
    this.cacheSoftMarginBytes = defaultCacheSoftMarginBytes,
    this.prefetchThreshold = defaultPrefetchThreshold,
    this.prefetchAheadCount = defaultPrefetchAheadCount,
    this.allowRemoteDiscovery = true,
    this.aiTimeoutMs = defaultAiTimeoutMs,
    this.discoveryLevel = defaultDiscoveryLevel,
    this.preferredProvider = '',
    this.wifiQuality = defaultWifiQuality,
    this.mobileQuality = defaultMobileQuality,
    this.prioritizeLovedTracks = true,
    this.customSeedPreferences = const <String>[],
    this.blockedArtists = const <String>[],
    this.ignoredVerificationExtensions = const <String>[],
  });

  static const int defaultMaxCacheBytes = 600 * 1024 * 1024;
  static const int defaultCacheSoftMarginBytes = 20 * 1024 * 1024;
  static const double defaultPrefetchThreshold = 0.05;
  static const int defaultPrefetchAheadCount = 6;
  static const int defaultAiTimeoutMs = 15000;
  static const double defaultDiscoveryLevel = 0.5;
  static const String defaultWifiQuality = 'LOSSLESS';
  static const String defaultMobileQuality = 'OPUS_320';

  static const String defaultGeminiApiKey = String.fromEnvironment(
    'MORNYE_GEMINI_API_KEY',
  );
  static const String defaultGroqApiKey = String.fromEnvironment(
    'MORNYE_GROQ_API_KEY',
  );
  static const String defaultOpenAiCompatibleApiKey = String.fromEnvironment(
    'MORNYE_OPENAI_API_KEY',
  );

  final SmartShuffleMode mode;
  final AiProviderType aiProvider;
  final String aiModel;
  final String aiBaseUrl;
  final String geminiApiKey;
  final String groqApiKey;
  final String openAiCompatibleApiKey;

  /// Hard ceiling for the rolling temp cache (default 600 MB).
  final int maxCacheBytes;

  /// Margin subtracted before LRU eviction stops (default 20 MB), keeping
  /// steady-state usage near `maxCacheBytes - cacheSoftMarginBytes` (580 MB).
  final int cacheSoftMarginBytes;

  /// Fraction of track playback elapsed (0.0..1.0) at which next-track
  /// prefetch triggers (default 0.75).
  final double prefetchThreshold;
  final int prefetchAheadCount;
  final bool allowRemoteDiscovery;
  final int aiTimeoutMs;

  /// Discovery/dilution balance (0.0 = Familiar, 0.5 = Balanced, 1.0 = Deep Explore).
  final double discoveryLevel;

  /// Preferred download/stream extension ID, or empty string for Auto.
  final String preferredProvider;

  /// Preferred quality ID when connected via Wi-Fi / Ethernet.
  final String wifiQuality;

  /// Preferred quality ID when connected via Mobile Data.
  final String mobileQuality;

  /// Whether matching Loved tracks / Favorite artists from Mornye collections
  /// are boosted into matching Smart Shuffle sessions.
  final bool prioritizeLovedTracks;

  /// User-defined favorite artists or songs to weave into matching sessions.
  final List<String> customSeedPreferences;

  /// User-defined artists to exclude from Smart Shuffle suggestions.
  final List<String> blockedArtists;

  /// Extensions permanently skipped when unverified in Smart Shuffle.
  final List<String> ignoredVerificationExtensions;

  String get discoveryLabel => switch (discoveryLevel) {
    < 0.34 => 'Familiar',
    <= 0.67 => 'Balanced',
    _ => 'Deep Explore',
  };

  int get evictionTargetBytes {
    final target = maxCacheBytes - cacheSoftMarginBytes;
    return target < 0 ? 0 : target;
  }

  String get activeApiKey => switch (aiProvider) {
    AiProviderType.none => '',
    AiProviderType.gemini => geminiApiKey,
    AiProviderType.groq => groqApiKey,
    AiProviderType.openaiCompatible => openAiCompatibleApiKey,
  };

  bool get hasActiveApiKey => activeApiKey.trim().isNotEmpty;

  SmartShuffleConfig copyWith({
    SmartShuffleMode? mode,
    AiProviderType? aiProvider,
    String? aiModel,
    String? aiBaseUrl,
    String? geminiApiKey,
    String? groqApiKey,
    String? openAiCompatibleApiKey,
    int? maxCacheBytes,
    int? cacheSoftMarginBytes,
    double? prefetchThreshold,
    int? prefetchAheadCount,
    bool? allowRemoteDiscovery,
    int? aiTimeoutMs,
    double? discoveryLevel,
    String? preferredProvider,
    String? wifiQuality,
    String? mobileQuality,
    bool? prioritizeLovedTracks,
    List<String>? customSeedPreferences,
    List<String>? blockedArtists,
    List<String>? ignoredVerificationExtensions,
  }) {
    return SmartShuffleConfig(
      mode: mode ?? this.mode,
      aiProvider: aiProvider ?? this.aiProvider,
      aiModel: aiModel ?? this.aiModel,
      aiBaseUrl: aiBaseUrl ?? this.aiBaseUrl,
      geminiApiKey: geminiApiKey ?? this.geminiApiKey,
      groqApiKey: groqApiKey ?? this.groqApiKey,
      openAiCompatibleApiKey:
          openAiCompatibleApiKey ?? this.openAiCompatibleApiKey,
      maxCacheBytes: maxCacheBytes ?? this.maxCacheBytes,
      cacheSoftMarginBytes: cacheSoftMarginBytes ?? this.cacheSoftMarginBytes,
      prefetchThreshold: prefetchThreshold ?? this.prefetchThreshold,
      prefetchAheadCount: prefetchAheadCount ?? this.prefetchAheadCount,
      allowRemoteDiscovery: allowRemoteDiscovery ?? this.allowRemoteDiscovery,
      aiTimeoutMs: aiTimeoutMs ?? this.aiTimeoutMs,
      discoveryLevel: discoveryLevel ?? this.discoveryLevel,
      preferredProvider: preferredProvider ?? this.preferredProvider,
      wifiQuality: wifiQuality ?? this.wifiQuality,
      mobileQuality: mobileQuality ?? this.mobileQuality,
      prioritizeLovedTracks:
          prioritizeLovedTracks ?? this.prioritizeLovedTracks,
      customSeedPreferences:
          customSeedPreferences ?? this.customSeedPreferences,
      blockedArtists: blockedArtists ?? this.blockedArtists,
      ignoredVerificationExtensions:
          ignoredVerificationExtensions ?? this.ignoredVerificationExtensions,
    );
  }

  /// Serializes non-secret fields only. API keys must be persisted separately
  /// in `FlutterSecureStorage`.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'configVersion': 3,
    'mode': mode.name,
    'aiProvider': aiProvider.name,
    'aiModel': aiModel,
    'aiBaseUrl': aiBaseUrl,
    'maxCacheBytes': maxCacheBytes,
    'cacheSoftMarginBytes': cacheSoftMarginBytes,
    'prefetchThreshold': prefetchThreshold,
    'prefetchAheadCount': prefetchAheadCount,
    'allowRemoteDiscovery': allowRemoteDiscovery,
    'aiTimeoutMs': aiTimeoutMs,
    'discoveryLevel': discoveryLevel,
    'preferredProvider': preferredProvider,
    'wifiQuality': wifiQuality,
    'mobileQuality': mobileQuality,
    'prioritizeLovedTracks': prioritizeLovedTracks,
    if (customSeedPreferences.isNotEmpty)
      'customSeedPreferences': customSeedPreferences,
    if (blockedArtists.isNotEmpty) 'blockedArtists': blockedArtists,
    if (ignoredVerificationExtensions.isNotEmpty)
      'ignoredVerificationExtensions': ignoredVerificationExtensions,
  };

  /// Migrates deprecated Groq model IDs while preserving valid preset models
  /// such as `qwen/qwen3.8-27b`.
  static String normalizeGroqModel(String model) {
    final trimmed = model.trim();
    if (trimmed == 'qwen3.8-27b' || trimmed == 'llama-3.1-8b-instant') {
      return 'openai/gpt-oss-120b';
    }
    return trimmed;
  }

  factory SmartShuffleConfig.fromJson(
    Map<String, dynamic> json, {
    String? geminiApiKey,
    String? groqApiKey,
    String? openAiCompatibleApiKey,
  }) {
    final configVersion = (json['configVersion'] as num?)?.toInt() ?? 1;
    final rawMode = json['mode']?.toString();
    final mode = SmartShuffleMode.values.firstWhere(
      (value) => value.name == rawMode,
      orElse: () => SmartShuffleMode.off,
    );
    final rawProvider = json['aiProvider']?.toString();
    final aiProvider = AiProviderType.values.firstWhere(
      (value) => value.name == rawProvider,
      orElse: () => AiProviderType.none,
    );
    var aiModel = json['aiModel']?.toString() ?? '';
    if (aiProvider == AiProviderType.groq) {
      aiModel = normalizeGroqModel(aiModel);
    }
    var threshold = _finiteDouble(
      json['prefetchThreshold'],
      fallback: defaultPrefetchThreshold,
    );
    var aheadCount =
        (json['prefetchAheadCount'] as num?)?.toInt() ??
        defaultPrefetchAheadCount;
    // Migrate v1/v2 defaults cleanly up to 5%/6-track rolling lookahead.
    if (configVersion < 2) {
      if ((threshold - 0.75).abs() < 0.001) {
        threshold = defaultPrefetchThreshold;
      }
      if (aheadCount < 3) {
        aheadCount = defaultPrefetchAheadCount;
      }
    } else if (configVersion < 3 && aheadCount <= 4) {
      aheadCount = defaultPrefetchAheadCount;
    }
    final maxCacheBytes = ((json['maxCacheBytes'] as num?)?.toInt() ??
            defaultMaxCacheBytes)
        .clamp(16 * 1024 * 1024, 20 * 1024 * 1024 * 1024);
    final cacheSoftMarginBytes =
        ((json['cacheSoftMarginBytes'] as num?)?.toInt() ??
                defaultCacheSoftMarginBytes)
            .clamp(0, maxCacheBytes ~/ 2);
    final aiTimeoutMs = ((json['aiTimeoutMs'] as num?)?.toInt() ??
            defaultAiTimeoutMs)
        .clamp(2000, 45000);
    final discoveryLevel = _finiteDouble(
      json['discoveryLevel'],
      fallback: defaultDiscoveryLevel,
    ).clamp(0.0, 1.0).toDouble();
    return SmartShuffleConfig(
      mode: mode,
      aiProvider: aiProvider,
      aiModel: aiModel,
      aiBaseUrl: json['aiBaseUrl']?.toString() ?? '',
      geminiApiKey: geminiApiKey ?? defaultGeminiApiKey,
      groqApiKey: groqApiKey ?? defaultGroqApiKey,
      openAiCompatibleApiKey:
          openAiCompatibleApiKey ?? defaultOpenAiCompatibleApiKey,
      maxCacheBytes: maxCacheBytes,
      cacheSoftMarginBytes: cacheSoftMarginBytes,
      prefetchThreshold: threshold.clamp(0.01, 0.99).toDouble(),
      prefetchAheadCount: aheadCount.clamp(1, 8),
      allowRemoteDiscovery: json['allowRemoteDiscovery'] != false,
      aiTimeoutMs: aiTimeoutMs,
      discoveryLevel: discoveryLevel,
      preferredProvider: json['preferredProvider']?.toString() ?? '',
      wifiQuality: json['wifiQuality']?.toString().isNotEmpty == true
          ? json['wifiQuality'].toString()
          : defaultWifiQuality,
      mobileQuality: json['mobileQuality']?.toString().isNotEmpty == true
          ? json['mobileQuality'].toString()
          : defaultMobileQuality,
      prioritizeLovedTracks: json['prioritizeLovedTracks'] != false,
      customSeedPreferences: List<String>.unmodifiable(
        _stringList(json['customSeedPreferences']),
      ),
      blockedArtists: List<String>.unmodifiable(
        _stringList(json['blockedArtists']),
      ),
      ignoredVerificationExtensions: List<String>.unmodifiable(
        _stringList(json['ignoredVerificationExtensions']),
      ),
    );
  }
}

/// Snapshot of rolling temporary audio cache usage.
class TempCacheStats {
  const TempCacheStats({
    required this.usedBytes,
    required this.maxBytes,
    required this.cachedTrackCount,
    this.pinnedTrackCount = 0,
    this.evictedCount = 0,
  });

  final int usedBytes;
  final int maxBytes;
  final int cachedTrackCount;
  final int pinnedTrackCount;
  final int evictedCount;

  double get usageRatio =>
      maxBytes <= 0 ? 0.0 : (usedBytes / maxBytes).clamp(0.0, 1.0);

  Map<String, dynamic> toJson() => <String, dynamic>{
    'usedBytes': usedBytes,
    'maxBytes': maxBytes,
    'cachedTrackCount': cachedTrackCount,
    'pinnedTrackCount': pinnedTrackCount,
    'evictedCount': evictedCount,
  };

  factory TempCacheStats.fromJson(Map<String, dynamic> json) {
    return TempCacheStats(
      usedBytes: (json['usedBytes'] as num?)?.toInt() ?? 0,
      maxBytes:
          (json['maxBytes'] as num?)?.toInt() ??
          SmartShuffleConfig.defaultMaxCacheBytes,
      cachedTrackCount: (json['cachedTrackCount'] as num?)?.toInt() ?? 0,
      pinnedTrackCount: (json['pinnedTrackCount'] as num?)?.toInt() ?? 0,
      evictedCount: (json['evictedCount'] as num?)?.toInt() ?? 0,
    );
  }
}

double _finiteDouble(Object? raw, {required double fallback}) {
  final value = (raw as num?)?.toDouble();
  if (value == null || !value.isFinite) return fallback;
  return value;
}

double? _nullableFiniteDouble(Object? raw) {
  final value = (raw as num?)?.toDouble();
  if (value == null || !value.isFinite) return null;
  return value;
}

List<String> _stringList(Object? raw) {
  if (raw is! List) return const <String>[];
  return [
    for (final item in raw)
      if (item != null && item.toString().trim().isNotEmpty) item.toString(),
  ];
}
