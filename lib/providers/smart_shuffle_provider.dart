import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mornye/controllers/extension_auth_launcher.dart';
import 'package:mornye/controllers/local_playback.dart';
import 'package:mornye/models/track.dart';
import 'package:mornye/providers/download_history_provider.dart';
import 'package:mornye/providers/extension_provider.dart';
import 'package:mornye/providers/library_collections_provider.dart';
import 'package:mornye/providers/music_player_provider.dart';
import 'package:mornye/providers/settings_provider.dart';
import 'package:mornye/services/folder_path_template.dart';
import 'package:mornye/services/platform_bridge.dart';
import 'package:mornye/services/smart_shuffle/cache/mornye_track_resolver.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_coordinator.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/ui/smart_shuffle/ai_playlists_page.dart';
import 'package:mornye/ui/smart_shuffle/smart_shuffle_settings_view.dart';
import 'package:mornye/widgets/animation_utils.dart';
import 'package:mornye/widgets/app_snack_bar.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

final smartShuffleCoordinatorProvider = Provider<SmartShuffleCoordinator>(
  (ref) => SmartShuffleCoordinator.instance,
);

final smartShuffleConfigProvider =
    NotifierProvider<SmartShuffleConfigNotifier, SmartShuffleConfig>(
      SmartShuffleConfigNotifier.new,
    );

class SmartShuffleConfigNotifier extends Notifier<SmartShuffleConfig> {
  @override
  SmartShuffleConfig build() {
    final coordinator = ref.watch(smartShuffleCoordinatorProvider);
    void onChanged() {
      if (ref.mounted) {
        state = coordinator.configNotifier.value;
      }
    }

    coordinator.configNotifier.addListener(onChanged);
    ref.onDispose(() => coordinator.configNotifier.removeListener(onChanged));
    unawaited(coordinator.initialize());
    return coordinator.configNotifier.value;
  }

  Future<void> setMode(SmartShuffleMode mode) =>
      ref.read(smartShuffleCoordinatorProvider).setMode(mode);

  Future<void> updateConfig(SmartShuffleConfig config) =>
      ref.read(smartShuffleCoordinatorProvider).updateConfig(config);
}

final smartShuffleModeProvider = Provider<SmartShuffleMode>(
  (ref) => ref.watch(smartShuffleConfigProvider.select((c) => c.mode)),
);

final smartShuffleVibeProvider =
    NotifierProvider<SmartShuffleVibeNotifier, String>(
      SmartShuffleVibeNotifier.new,
    );

class SmartShuffleVibeNotifier extends Notifier<String> {
  @override
  String build() {
    final coordinator = ref.watch(smartShuffleCoordinatorProvider);
    void onChanged() {
      if (ref.mounted) state = coordinator.vibeSteeringNotifier.value;
    }

    coordinator.vibeSteeringNotifier.addListener(onChanged);
    ref.onDispose(
      () => coordinator.vibeSteeringNotifier.removeListener(onChanged),
    );
    return coordinator.vibeSteeringNotifier.value;
  }

  Future<void> toggle(String vibe) =>
      ref.read(smartShuffleCoordinatorProvider).setVibeSteering(vibe);
}

final smartShuffleResolvingKeysProvider =
    NotifierProvider<SmartShuffleResolvingKeysNotifier, Set<String>>(
      SmartShuffleResolvingKeysNotifier.new,
    );

class SmartShuffleResolvingKeysNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    final coordinator = ref.watch(smartShuffleCoordinatorProvider);
    void onChanged() {
      if (ref.mounted) state = coordinator.resolvingKeysNotifier.value;
    }

    coordinator.resolvingKeysNotifier.addListener(onChanged);
    ref.onDispose(
      () => coordinator.resolvingKeysNotifier.removeListener(onChanged),
    );
    return coordinator.resolvingKeysNotifier.value;
  }
}

/// Converts a searched or recommended [Track] to a [SmartShuffleCandidate].
SmartShuffleCandidate candidateFromTrack(Track track) {
  final primaryArtist = track.artistName.trim();
  final rawSource = track.source?.trim() ?? '';
  final canonicalId = track.id.isNotEmpty
      ? ((rawSource.isNotEmpty && !track.id.contains(':'))
            ? '$rawSource:${track.id}'
            : track.id)
      : '${track.name}|$primaryArtist';
  return SmartShuffleCandidate(
    id: canonicalId,
    title: track.name.trim(),
    artist: primaryArtist,
    album: track.albumName.trim(),
    genre: track.genre,
    isrc: track.isrc,
    durationMs: track.duration > 0 ? track.duration * 1000 : null,
    coverUrl: track.coverUrl,
    source: '',
    origin: CandidateOrigin.extension,
    extensionId: rawSource.isNotEmpty ? rawSource : null,
    providerTrackId: track.id,
  );
}

/// Immediately resolves and plays [track] through the 600 MB temp cache
/// (with Wi-Fi/Mobile quality and provider fallbacks) instead of forcing a
/// permanent download dialog.
Future<bool> playTrackNowViaTempCache(
  BuildContext context,
  WidgetRef ref,
  Track track,
) async {
  // Capture provider values before any async gap so callers popping a sheet/menu
  // never crash on a disposed WidgetRef.
  final coordinator = ref.read(smartShuffleCoordinatorProvider);
  final controller = ref.read(musicPlayerControllerProvider);
  final browserMode = ref
      .read(settingsProvider)
      .extensionVerificationBrowserMode;
  final playToken = coordinator.nextPlayNowGeneration();
  if (await playLocalIfAvailable(context, ref, track)) {
    return true;
  }
  if (!coordinator.isLatestPlayNowGeneration(playToken)) {
    return false;
  }
  final candidate = candidateFromTrack(track);
  final pendingMedia = coordinator.beginPlayNowLoadingMedia(
    candidate,
    playToken: playToken,
  );
  await controller.playAll([pendingMedia]);
  if (!coordinator.isLatestPlayNowGeneration(playToken)) {
    return false;
  }
  if (coordinator.consumeLastPlayNowFailed()) {
    final verificationExt = MornyeTrackResolver.instance
        .consumeLastVerificationRequiredExtension();
    if (context.mounted) {
      if (verificationExt != null && verificationExt.isNotEmpty) {
        showAppSnackBar(
          context,
          content: Text(
            'Verification required for $verificationExt to stream "${track.name}"',
          ),
          action: SnackBarAction(
            label: 'Verify',
            onPressed: () {
              unawaited(() async {
                final verified = await openVerificationAndAwaitGrant(
                  verificationExt,
                  browserMode: browserMode,
                );
                if (verified) {
                  MornyeTrackResolver.instance.clearVerificationCooldown(
                    verificationExt,
                  );
                }
              }());
            },
          ),
        );
      } else {
        showAppSnackBar(
          context,
          content: Text('Could not stream "${track.name}" right now'),
        );
      }
    }
    return false;
  }
  return true;
}

String _mimeTypeForExtension(String extNoDot) => switch (extNoDot) {
  'flac' => 'audio/flac',
  'opus' || 'ogg' => 'audio/ogg',
  'webm' => 'audio/webm',
  'mka' || 'mkv' => 'audio/x-matroska',
  'm4a' || 'mp4' || 'alac' => 'audio/mp4',
  'wav' => 'audio/wav',
  'aiff' || 'aif' => 'audio/aiff',
  'aac' => 'audio/aac',
  'wma' => 'audio/x-ms-wma',
  _ => 'audio/mpeg',
};

/// Moves/copies an already-cached temporary track into Mornye's permanent
/// library and Download History in 0 seconds without re-downloading.
Future<bool> saveTempTrackToLibrary(
  BuildContext context,
  WidgetRef ref,
  MediaItem item,
) async {
  final coordinator = ref.read(smartShuffleCoordinatorProvider);
  final historyNotifier = ref.read(downloadHistoryProvider.notifier);
  final settings = ref.read(settingsProvider);
  final tempPath = await coordinator.tempCachedFilePathForMedia(item);
  if (tempPath == null) {
    if (context.mounted) {
      showAppSnackBar(
        context,
        content: Text('Audio file is not cached yet for "${item.title}"'),
      );
    }
    return false;
  }
  final srcFile = File(tempPath);
  if (!await srcFile.exists()) {
    if (context.mounted) {
      showAppSnackBar(
        context,
        content: Text('Temp cache file unavailable for "${item.title}"'),
      );
    }
    return false;
  }
  final srcLen = await srcFile.length();
  if (srcLen <= 0) {
    if (context.mounted) {
      showAppSnackBar(
        context,
        content: Text('Temp cache file empty for "${item.title}"'),
      );
    }
    return false;
  }

  final rawExt = p.extension(tempPath);
  final ext = rawExt.isNotEmpty && rawExt != '.audio' ? rawExt : '.flac';
  final safeArtist = FolderPathTemplate.sanitizeComponent(
    (item.artist ?? '').trim().isNotEmpty ? item.artist!.trim() : 'Unknown Artist',
  );
  final safeTitle = FolderPathTemplate.sanitizeComponent(item.title);
  final fileName = '$safeArtist - $safeTitle$ext';
  final formatName = ext.startsWith('.') ? ext.substring(1).toLowerCase() : ext;
  final isSaf =
      Platform.isAndroid &&
      settings.storageMode == 'saf' &&
      settings.downloadTreeUri.trim().isNotEmpty;

  var finalPath = '';
  String? safFileName;
  var existingSafFile = false;
  try {
    if (isSaf) {
      final res = await PlatformBridge.createSafFileIfAbsentFromPath(
        treeUri: settings.downloadTreeUri,
        relativeDir: '',
        fileName: fileName,
        mimeType: _mimeTypeForExtension(formatName),
        srcPath: tempPath,
      );
      finalPath = (res['uri'] as String? ?? '').trim();
      existingSafFile = res['already_exists'] == true;
      safFileName = fileName;
    } else {
      var baseDir = settings.downloadDirectory.trim();
      if (baseDir.isEmpty) {
        final docs = await getApplicationDocumentsDirectory();
        baseDir = p.join(docs.path, 'Downloads');
      }
      final targetDir = Directory(baseDir);
      await targetDir.create(recursive: true);
      var dest = File(p.join(targetDir.path, fileName));
      if (await dest.exists()) {
        final stem =
            '$safeArtist - ${safeTitle}_${DateTime.now().millisecondsSinceEpoch}';
        dest = File(p.join(targetDir.path, '$stem$ext'));
      }
      final partial = File(
        '${dest.path}.${DateTime.now().microsecondsSinceEpoch}.partial',
      );
      try {
        await srcFile.copy(partial.path);
        if (await partial.length() != srcLen) {
          throw const FileSystemException('Copied file size mismatch');
        }
        await partial.rename(dest.path);
        finalPath = dest.path;
      } finally {
        try {
          if (await partial.exists()) {
            await partial.delete();
          }
        } catch (_) {}
      }
    }

    if (finalPath.isEmpty) {
      if (context.mounted) {
        showAppSnackBar(
          context,
          content: Text('Could not save "${item.title}" to library folder'),
        );
      }
      return false;
    }

    final actualQuality = switch (formatName) {
      'flac' || 'wav' || 'aiff' || 'aif' || 'alac' => 'LOSSLESS',
      'opus' || 'ogg' || 'webm' => 'OPUS',
      'm4a' || 'aac' || 'mp4' => 'AAC',
      'mp3' => 'MP3',
      'wma' => 'WMA',
      _ => settings.audioQuality,
    };
    final historyItem = DownloadHistoryItem(
      id: 'ss_${DateTime.now().microsecondsSinceEpoch}',
      trackName: item.title,
      artistName: item.artist ?? '',
      albumName: item.album ?? '',
      coverUrl: item.artUri?.toString(),
      filePath: finalPath,
      storageMode: isSaf ? 'saf' : 'app',
      downloadTreeUri: isSaf ? settings.downloadTreeUri : null,
      safRelativeDir: isSaf ? '' : null,
      safFileName: safFileName,
      service: 'Smart Shuffle',
      downloadedAt: DateTime.now(),
      duration: item.duration?.inSeconds,
      quality: actualQuality,
      format: formatName,
    );
    await historyNotifier.addToHistory(historyItem, existingFile: existingSafFile);
  } catch (error) {
    if (context.mounted) {
      showAppSnackBar(
        context,
        content: Text('Could not save "${item.title}": $error'),
      );
    }
    return false;
  }
  SmartShuffleDebugLog.instance.log(
    'Save',
    'Saved "${item.title}" to Library in 0s (temp cache copy)',
  );
  if (context.mounted) {
    showAppSnackBar(
      context,
      content: Text('Saved "${item.title}" to Library'),
    );
  }
  return true;
}

final smartShuffleCacheStatsProvider = StreamProvider<TempCacheStats>((
  ref,
) async* {
  final coordinator = ref.watch(smartShuffleCoordinatorProvider);
  await coordinator.initialize();
  final stream = coordinator.cacheStatsStream;
  yield await coordinator.getCacheStats();
  yield* stream;
});

final smartShufflePlaylistsProvider =
    NotifierProvider<SmartShufflePlaylistsNotifier, List<SmartPlaylist>>(
      SmartShufflePlaylistsNotifier.new,
    );

class SmartShufflePlaylistsNotifier extends Notifier<List<SmartPlaylist>> {
  @override
  List<SmartPlaylist> build() {
    final coordinator = ref.watch(smartShuffleCoordinatorProvider);
    void onChanged() {
      if (ref.mounted) {
        state = coordinator.playlistsNotifier.value;
      }
    }

    coordinator.playlistsNotifier.addListener(onChanged);
    ref.onDispose(() => coordinator.playlistsNotifier.removeListener(onChanged));
    unawaited(coordinator.initialize());
    return coordinator.playlistsNotifier.value;
  }
}

/// Settings page wired to [SmartShuffleCoordinator] and [smartShuffleConfigProvider].
class ConnectedSmartShuffleSettingsPage extends ConsumerWidget {
  const ConnectedSmartShuffleSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final coordinator = ref.watch(smartShuffleCoordinatorProvider);
    final config = ref.watch(smartShuffleConfigProvider);
    final cacheStats = ref.watch(smartShuffleCacheStatsProvider).value;
    final availableProviders = ref.watch(
      extensionProvider.select(
        (extState) => [
          for (final ext in extState.extensions)
            if (ext.enabled && ext.hasDownloadProvider)
              (id: ext.id, name: ext.displayName),
        ],
      ),
    );
    final verificationBrowserMode = ref.watch(
      settingsProvider.select((s) => s.extensionVerificationBrowserMode),
    );

    return SmartShuffleSettingsPage(
      config: config,
      onConfigChanged: (next) {
        unawaited(coordinator.updateConfig(next));
      },
      cacheStats: cacheStats,
      cacheStatsStream: coordinator.cacheStatsStream,
      onClearCache: coordinator.clearTempCache,
      availableProviders: availableProviders,
      verificationBrowserMode: verificationBrowserMode,
      onTestConnection: (testConfig) async {
        final result = await coordinator.testAiConnection(testConfig);
        return SmartShuffleKeyTestResult(
          success: result.ok,
          message: result.message,
        );
      },
    );
  }
}

/// "For You - AI Playlists" screen wired to [SmartShuffleCoordinator],
/// [musicPlayerControllerProvider], and [libraryCollectionsProvider].
class ConnectedAiPlaylistsPage extends ConsumerStatefulWidget {
  const ConnectedAiPlaylistsPage({super.key});

  @override
  ConsumerState<ConnectedAiPlaylistsPage> createState() =>
      _ConnectedAiPlaylistsPageState();
}

class _ConnectedAiPlaylistsPageState
    extends ConsumerState<ConnectedAiPlaylistsPage> {
  bool _busyPlayback = false;
  final Set<String> _savingPlaylistIds = <String>{};

  @override
  void initState() {
    super.initState();
    unawaited(ref.read(smartShuffleCoordinatorProvider).initialize());
  }

  Future<void> _playPlaylist(SmartPlaylist playlist, {int startIndex = 0}) async {
    if (_busyPlayback || playlist.tracks.isEmpty) return;
    setState(() => _busyPlayback = true);
    try {
      final coordinator = ref.read(smartShuffleCoordinatorProvider);
      final prepared = await coordinator.preparePlaylistMediaWithIndex(
        playlist,
        startIndex: startIndex,
      );
      if (!mounted) return;
      if (prepared.media.isEmpty) {
        showAppSnackBar(
          context,
          content: const Text(
            'No playable tracks could be resolved for this playlist.',
          ),
        );
        return;
      }
      await ref
          .read(musicPlayerControllerProvider)
          .playAll(
            prepared.media,
            initialIndex: prepared.initialIndex.clamp(
              0,
              prepared.media.length - 1,
            ),
          );
    } catch (error) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Could not play playlist: $error'),
      );
    } finally {
      if (mounted) setState(() => _busyPlayback = false);
    }
  }

  Future<void> _enqueuePlaylist(SmartPlaylist playlist) async {
    if (_busyPlayback || playlist.tracks.isEmpty) return;
    setState(() => _busyPlayback = true);
    try {
      final coordinator = ref.read(smartShuffleCoordinatorProvider);
      final media = await coordinator.preparePlaylistMedia(playlist);
      if (!mounted) return;
      if (media.isEmpty) {
        showAppSnackBar(
          context,
          content: const Text('No playable tracks could be queued.'),
        );
        return;
      }
      await ref.read(musicPlayerControllerProvider).enqueueMedia(media);
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Added "${playlist.title}" to queue'),
      );
    } catch (error) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Could not queue playlist: $error'),
      );
    } finally {
      if (mounted) setState(() => _busyPlayback = false);
    }
  }

  Future<void> _enqueueTrack(SmartShuffleCandidate candidate) async {
    if (_busyPlayback) return;
    setState(() => _busyPlayback = true);
    try {
      final coordinator = ref.read(smartShuffleCoordinatorProvider);
      final media = await coordinator.prepareSingleCandidate(candidate);
      if (!mounted) return;
      if (media == null) {
        showAppSnackBar(
          context,
          content: Text('Could not resolve "${candidate.title}"'),
        );
        return;
      }
      await ref.read(musicPlayerControllerProvider).addToQueue(media);
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Queued "${candidate.title}"'),
      );
    } catch (error) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Could not queue "${candidate.title}": $error'),
      );
    } finally {
      if (mounted) setState(() => _busyPlayback = false);
    }
  }

  Future<void> _savePlaylist(SmartPlaylist playlist) async {
    if (playlist.isSavedToLibrary || _savingPlaylistIds.contains(playlist.id)) {
      return;
    }
    _savingPlaylistIds.add(playlist.id);
    try {
      final collections = ref.read(libraryCollectionsProvider.notifier);
      final playlistId = await collections.createPlaylist(playlist.title);
      final tracks = [
        for (final item in playlist.tracks)
          Track(
            id: item.id.isNotEmpty ? item.id : item.trackKey,
            name: item.title,
            artistName: item.artist,
            albumName: item.album,
            coverUrl: item.coverUrl,
            isrc: item.isrc,
            duration: item.durationMs != null ? item.durationMs! ~/ 1000 : 0,
            source: item.source.isNotEmpty ? item.source : 'smart_shuffle',
            genre: item.genre,
          ),
      ];
      await collections.addTracksToPlaylist(playlistId, tracks);
      final coordinator = ref.read(smartShuffleCoordinatorProvider);
      final updated = [
        for (final entry in coordinator.playlistsNotifier.value)
          if (entry.id == playlist.id)
            entry.copyWith(isSavedToLibrary: true)
          else
            entry,
      ];
      await coordinator.persistPlaylists(updated);
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Saved "${playlist.title}" to Library playlists'),
      );
    } catch (error) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        content: Text('Could not save "${playlist.title}": $error'),
      );
    } finally {
      _savingPlaylistIds.remove(playlist.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final coordinator = ref.watch(smartShuffleCoordinatorProvider);
    final config = ref.watch(smartShuffleConfigProvider);
    final playlists = ref.watch(smartShufflePlaylistsProvider);

    return ValueListenableBuilder<bool>(
      valueListenable: coordinator.generatingPlaylistsNotifier,
      builder: (context, isGenerating, _) => ValueListenableBuilder<String?>(
        valueListenable: coordinator.playlistErrorNotifier,
        builder: (context, errorMessage, _) =>
            ValueListenableBuilder<TasteProfileSummary?>(
              valueListenable: coordinator.tasteProfileNotifier,
              builder: (context, tasteProfile, _) => AiPlaylistsPage(
                playlists: playlists,
                config: config,
                tasteProfile: tasteProfile,
                isGenerating: isGenerating || _busyPlayback,
                errorMessage: errorMessage,
                onGeneratePlaylists: (prompt) =>
                    coordinator.generatePlaylists(prompt: prompt),
                onPlayPlaylist: (playlist) =>
                    unawaited(_playPlaylist(playlist)),
                onEnqueuePlaylist: (playlist) =>
                    unawaited(_enqueuePlaylist(playlist)),
                onPlayTrack: (playlist, _, index) =>
                    unawaited(_playPlaylist(playlist, startIndex: index)),
                onEnqueueTrack: (track) => unawaited(_enqueueTrack(track)),
                onDismissTrack: (track) {
                  unawaited(coordinator.dismissTrackFromPlaylists(track));
                  showAppSnackBar(
                    context,
                    content: Text(
                      'Excluded "${track.title}" from Smart Shuffle',
                    ),
                  );
                },
                onSavePlaylist: (playlist) =>
                    unawaited(_savePlaylist(playlist)),
                onDeletePlaylist: (playlist) =>
                    unawaited(coordinator.deletePlaylist(playlist.id)),
                onClearPlaylists: () => unawaited(coordinator.clearPlaylists()),
                onOpenSettings: () {
                  Navigator.of(context).push(
                    slidePageRoute<void>(
                      page: const ConnectedSmartShuffleSettingsPage(),
                    ),
                  );
                },
              ),
            ),
      ),
    );
  }
}
