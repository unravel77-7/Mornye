import 'dart:async';
import 'dart:io';
import 'package:flutter/widgets.dart' show StringCharacters, visibleForTesting;
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:mornye/utils/logger.dart';
import 'package:mornye/services/audio_file_open_service.dart';

final _log = AppLogger('ShareIntent');

/// Parsed representation of a `mornye://track?...` or `mornye://album?...`
/// deep link created when sharing items from Mornye.
class MornyeShareLink {
  const MornyeShareLink({
    required this.kind,
    required this.title,
    this.artist = '',
    this.album,
    this.isrc,
  });

  final String kind;
  final String title;
  final String artist;
  final String? album;
  final String? isrc;

  String get searchQuery {
    final parts = [title.trim(), artist.trim()].where((p) => p.isNotEmpty);
    final combined = parts.join(' ');
    if (combined.isNotEmpty) return combined;
    return isrc?.trim() ?? '';
  }

  Uri toUri() {
    final params = <String, String>{};
    if (title.trim().isNotEmpty) params['title'] = title.trim();
    if (artist.trim().isNotEmpty) params['artist'] = artist.trim();
    if (album != null && album!.trim().isNotEmpty) {
      params['album'] = album!.trim();
    }
    if (isrc != null && isrc!.trim().isNotEmpty) params['isrc'] = isrc!.trim();
    return Uri(
      scheme: 'mornye',
      host: kind == 'album' ? 'album' : 'track',
      queryParameters: params.isEmpty ? null : params,
    );
  }

  static String buildUrl({
    required String title,
    String artist = '',
    String? album,
    String? isrc,
    bool isAlbum = false,
  }) => MornyeShareLink(
    kind: isAlbum ? 'album' : 'track',
    title: title,
    artist: artist,
    album: album,
    isrc: isrc,
  ).toUri().toString();

  static bool isShareLink(Uri uri) {
    if (uri.scheme.toLowerCase() != 'mornye') return false;
    final host = uri.host.toLowerCase();
    return host == 'track' || host == 'album';
  }

  static MornyeShareLink? tryParse(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || !isShareLink(uri)) return null;
    final title = uri.queryParameters['title']?.trim() ?? '';
    final artist = uri.queryParameters['artist']?.trim() ?? '';
    final album = uri.queryParameters['album']?.trim();
    final isrc = uri.queryParameters['isrc']?.trim();
    if (title.isEmpty && (isrc == null || isrc.isEmpty)) return null;
    return MornyeShareLink(
      kind: uri.host.toLowerCase() == 'album' ? 'album' : 'track',
      title: title,
      artist: artist,
      album: album != null && album.isNotEmpty ? album : null,
      isrc: isrc != null && isrc.isNotEmpty ? isrc : null,
    );
  }
}

class ShareIntentService {
  static final ShareIntentService _instance = ShareIntentService._internal();
  factory ShareIntentService() => _instance;
  ShareIntentService._internal();

  static final RegExp _mornyeSharePattern = RegExp(
    "mornye://(?:track|album)[^\\s<>\\\"']*",
    caseSensitive: false,
  );
  static final RegExp _spotifyUriPattern = RegExp(
    r'spotify:(?:(?:track|album|playlist|artist):[a-zA-Z0-9]+|'
    r'(?:show|episode):[a-zA-Z0-9]{22}\b)',
  );
  static final RegExp _genericHttpUrlPattern = RegExp(
    "https?://[^\\s<>\\\"']+",
    caseSensitive: false,
  );

  /// The longest shared text searched for; a title and an artist fit well.
  static const _maxSearchLength = 200;

  final _sharedUrlController = StreamController<String>.broadcast();
  final _sharedTextController = StreamController<String>.broadcast();
  StreamSubscription<List<SharedMediaFile>>? _mediaSubscription;
  bool _initialized = false;
  String? _pendingUrl;
  String? _pendingText;

  Stream<String> get sharedUrlStream => _sharedUrlController.stream;

  /// Shared text without a link, such as a song title, to search for.
  Stream<String> get sharedTextStream => _sharedTextController.stream;

  String? consumePendingUrl() {
    final url = _pendingUrl;
    _pendingUrl = null;
    return url;
  }

  String? consumePendingText() {
    final text = _pendingText;
    _pendingText = null;
    return text;
  }

  void injectUrl(String url) {
    if (url.isEmpty) return;
    _pendingUrl = url;
    _sharedUrlController.add(url);
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    if (!Platform.isAndroid && !Platform.isIOS) {
      _log.i('Share intent is not supported on this platform');
      return;
    }

    _mediaSubscription = ReceiveSharingIntent.instance.getMediaStream().listen(
      handleSharedMedia,
      onError: (Object err) => _log.e('Error: $err'),
    );

    final initialMedia = await ReceiveSharingIntent.instance.getInitialMedia();
    if (initialMedia.isNotEmpty) {
      handleSharedMedia(initialMedia, isInitial: true);
      ReceiveSharingIntent.instance.reset();
    }
  }

  @visibleForTesting
  void handleSharedMedia(
    List<SharedMediaFile> files, {
    bool isInitial = false,
  }) {
    final audio = [
      for (final file in files)
        if (file.type == SharedMediaType.file &&
            OpenAudioFile.parse(file.path)?.isAudio == true)
          file.path,
    ];
    if (audio.isNotEmpty) {
      AudioFileOpenService.instance.receive(audio);
      return;
    }
    for (final file in files) {
      final textsToCheck = [file.path, if (file.message != null) file.message!];

      for (final textToCheck in textsToCheck) {
        final url = _extractMusicUrl(textToCheck);
        if (url != null) {
          _log.i('Received supported music link (initial=$isInitial)');
          if (isInitial) {
            _pendingUrl = url;
          }
          _sharedUrlController.add(url);
          return;
        }
      }
    }
    for (final file in files) {
      if (file.type != SharedMediaType.text) continue;
      final text = _searchText(file.path);
      if (text == null) continue;
      _log.i('Received shared text to search for (initial=$isInitial)');
      if (isInitial) _pendingText = text;
      _sharedTextController.add(text);
      return;
    }
  }

  /// [text] as one search line, or null when there is nothing to search for.
  String? _searchText(String text) {
    final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (line.isEmpty || line.toLowerCase().startsWith('mornye:')) return null;
    return line.characters.take(_maxSearchLength).toString().trim();
  }

  String? _extractMusicUrl(String text) {
    if (text.isEmpty) return null;
    // Android may also deliver an app link as shared text. Its query must
    // never be extracted as an independent media URL.
    if (text.trimLeft().toLowerCase().startsWith('mornye:')) return null;

    final mornyeMatch = _mornyeSharePattern.firstMatch(text);
    if (mornyeMatch != null) {
      final raw = mornyeMatch.group(0)?.replaceFirst(
        RegExp(r'[.,;:!?)\]}]+$'),
        '',
      );
      if (raw != null && MornyeShareLink.tryParse(raw) != null) {
        return raw;
      }
    }

    final uriMatch = _spotifyUriPattern.firstMatch(text);
    if (uriMatch != null) {
      return uriMatch.group(0);
    }

    // Keep share parsing generic and let manifest-based URL handlers decide
    // which installed extension can handle the incoming link.
    for (final match in _genericHttpUrlPattern.allMatches(text)) {
      final rawUrl = match.group(0);
      if (rawUrl == null || rawUrl.isEmpty) {
        continue;
      }

      final sanitizedUrl = rawUrl.replaceFirst(RegExp(r'[.,;:!?)\]}]+$'), '');
      if (sanitizedUrl.isNotEmpty) {
        return sanitizedUrl;
      }
    }

    return null;
  }

  void dispose() {
    _mediaSubscription?.cancel();
    _sharedUrlController.close();
    _sharedTextController.close();
  }
}
