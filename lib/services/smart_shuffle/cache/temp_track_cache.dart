import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:mornye/services/network_storage_service.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_interfaces.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_debug_log.dart';
import 'package:mornye/services/streaming/stream_playlist.dart';
import 'package:mornye/utils/logger.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

final AppLogger _log = AppLogger('SmartShuffleCache');

/// Function signature for downloading a `network://` source into [output].
typedef SmartShuffleNetworkDownload =
    Future<void> Function(String source, File output);

/// Rolling disk cache for Smart Shuffle temporary audio files.
///
/// Files live under `<tempDir>/smart_shuffle_cache/` with an atomically
/// persisted `manifest.json`. Pinned keys (active and prefetched next tracks)
/// are never deleted during LRU eviction, even when a large file temporarily
/// exceeds `maxCacheBytes + cacheSoftMarginBytes`.
class TempTrackCache implements TempTrackCacheInterface {
  TempTrackCache({
    Directory? cacheDirectory,
    Future<Directory> Function()? temporaryDirectory,
    DateTime Function()? now,
    http.Client? httpClient,
    NetworkStorageService? networkStorage,
    SmartShuffleNetworkDownload? networkDownload,
  }) : _cacheDirectoryOverride = cacheDirectory,
       _temporaryDirectory = temporaryDirectory,
       _now = now ?? DateTime.now,
       _injectedHttpClient = httpClient,
       _networkStorage = networkStorage,
       _networkDownload = networkDownload;

  static final TempTrackCache instance = TempTrackCache();

  static const String _cacheFolderName = 'smart_shuffle_cache';
  static const String _stagingFolderName = 'staging';
  static const String _manifestName = 'manifest.json';
  static const Duration _downloadTimeout = Duration(seconds: 60);

  final Directory? _cacheDirectoryOverride;
  final Future<Directory> Function()? _temporaryDirectory;
  final DateTime Function() _now;
  final http.Client? _injectedHttpClient;
  final NetworkStorageService? _networkStorage;
  final SmartShuffleNetworkDownload? _networkDownload;

  http.Client? _ownedHttpClient;
  SmartShuffleConfig _config = const SmartShuffleConfig();
  Directory? _rootDir;
  bool _initialized = false;
  bool _disposed = false;
  int _clearGeneration = 0;
  int _evictedCount = 0;

  // Ordered from least-recently-used (head) to most-recently-used (tail).
  final LinkedHashMap<String, _ManifestEntry> _entries =
      LinkedHashMap<String, _ManifestEntry>();
  final Set<String> _pinnedKeys = <String>{};
  final Map<String, int> _keyEpochs = <String, int>{};
  final Map<String, Future<String>> _inFlight = <String, Future<String>>{};

  Future<void> _mutationChain = Future<void>.value();
  Future<void> _saveChain = Future<void>.value();

  final StreamController<TempCacheStats> _statsController =
      StreamController<TempCacheStats>.broadcast();

  @override
  Stream<TempCacheStats> get statsStream => _statsController.stream;

  /// Returns the staging directory inside the cache folder for temporary
  /// extension downloads before [registerTempFile] commits them.
  Future<Directory> stagingDirectory() async {
    await _ensureInitialized();
    final staging = Directory(p.join(_rootDir!.path, _stagingFolderName));
    if (!await staging.exists()) {
      await staging.create(recursive: true);
    }
    return staging;
  }

  /// Resolves the root cache directory, initializing it if needed.
  Future<Directory> cacheDirectory() async {
    await _ensureInitialized();
    return _rootDir!;
  }

  @override
  Future<void> initialize(SmartShuffleConfig config) {
    return _runSerialized(() async {
      _config = config;
      await _initLocked(cleanOrphans: true);
    });
  }

  @override
  Future<String?> getCachedPath(String trackKey) {
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      final entry = _entries[trackKey];
      if (entry == null) return null;

      final file = File(p.join(_rootDir!.path, entry.fileName));
      if (!await file.exists()) {
        _entries.remove(trackKey);
        _scheduleManifestSave();
        _emitStats();
        return null;
      }

      final length = await file.length();
      if (length <= 0) {
        _entries.remove(trackKey);
        await _deleteQuietly(file);
        _scheduleManifestSave();
        _emitStats();
        return null;
      }

      if (length != entry.sizeBytes) {
        _entries[trackKey] = entry.copyWith(sizeBytes: length);
      }
      _touchEntryLocked(trackKey);
      _scheduleManifestSave();
      return file.path;
    });
  }

  @override
  Future<String> cacheTrack({
    required String trackKey,
    required String sourcePathOrUrl,
    Map<String, String> headers = const <String, String>{},
    String? fileExtension,
  }) async {
    if (trackKey.trim().isEmpty) {
      throw ArgumentError.value(trackKey, 'trackKey', 'Must not be empty');
    }
    if (sourcePathOrUrl.trim().isEmpty) {
      throw ArgumentError.value(
        sourcePathOrUrl,
        'sourcePathOrUrl',
        'Must not be empty',
      );
    }

    final existing = await getCachedPath(trackKey);
    if (existing != null) return existing;

    final pending = _inFlight[trackKey];
    if (pending != null) return pending;

    final future = _downloadAndCommit(
      trackKey: trackKey,
      sourcePathOrUrl: sourcePathOrUrl,
      headers: headers,
      fileExtension: fileExtension,
    );
    _inFlight[trackKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[trackKey], future)) {
        _inFlight.remove(trackKey);
      }
    }
  }

  @override
  Future<String> registerTempFile({
    required String trackKey,
    required String tempFilePath,
  }) {
    if (trackKey.trim().isEmpty) {
      throw ArgumentError.value(trackKey, 'trackKey', 'Must not be empty');
    }
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      final sourceFile = File(tempFilePath);
      if (!await sourceFile.exists()) {
        throw FileSystemException(
          'Temp file does not exist',
          tempFilePath,
        );
      }
      final size = await sourceFile.length();
      if (size <= 0) {
        throw FileSystemException(
          'Temp file is empty',
          tempFilePath,
        );
      }
      final rawExt = _extractExtension(tempFilePath);
      final sniffedExt = await sniffNormalizedExtension(
        sourceFile,
        declaredExtension: rawExt,
      );
      if (sniffedExt == null) {
        SmartShuffleDebugLog.instance.log(
          'Cache',
          'Rejected invalid/corrupt temp file ($trackKey)',
        );
        throw FileSystemException(
          'Audio header validation failed',
          tempFilePath,
        );
      }

      final ext = sniffedExt;
      final targetName = _uniqueFileName(trackKey, ext);
      final targetFile = File(p.join(_rootDir!.path, targetName));

      await _moveOrCopyFile(sourceFile, targetFile);
      final finalSize = await targetFile.length();

      await _commitEntryLocked(
        trackKey: trackKey,
        fileName: targetName,
        sizeBytes: finalSize,
      );
      return targetFile.path;
    });
  }

  @override
  Future<void> touch(String trackKey) {
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      if (_touchEntryLocked(trackKey)) {
        _scheduleManifestSave();
      }
    });
  }

  @override
  Future<void> pin(String trackKey) {
    if (trackKey.trim().isEmpty) return Future<void>.value();
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      final added = _pinnedKeys.add(trackKey);
      final touched = _touchEntryLocked(trackKey);
      if (touched) {
        _scheduleManifestSave();
      }
      if (added) {
        _emitStats();
      }
    });
  }

  @override
  Future<void> unpin(String trackKey) {
    if (trackKey.trim().isEmpty) return Future<void>.value();
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      final removed = _pinnedKeys.remove(trackKey);
      final freed = await _evictForCapIfNeededLocked();
      if (freed > 0) {
        _scheduleManifestSave();
      }
      if (removed || freed > 0) {
        _emitStats();
      }
    });
  }

  @override
  Future<int> enforceBudget({int? maxBytes, int? softMarginBytes}) {
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      final effectiveMax = maxBytes ?? _config.maxCacheBytes;
      final effectiveMargin = softMarginBytes ?? _config.cacheSoftMarginBytes;
      final rawTarget = effectiveMax - effectiveMargin;
      final targetBytes = rawTarget < 0 ? 0 : rawTarget;
      final freed = await _evictToTargetLocked(targetBytes);
      if (freed > 0) {
        _scheduleManifestSave();
        _emitStats();
      }
      return freed;
    });
  }

  @override
  Future<void> remove(String trackKey) {
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      _keyEpochs[trackKey] = (_keyEpochs[trackKey] ?? 0) + 1;
      final entry = _entries.remove(trackKey);
      if (entry != null) {
        await _deleteQuietly(File(p.join(_rootDir!.path, entry.fileName)));
        _scheduleManifestSave();
        _emitStats();
      }
    });
  }

  @override
  Future<void> clearAll() {
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      _clearGeneration++;
      _entries.clear();
      _pinnedKeys.clear();
      _keyEpochs.clear();
      _evictedCount = 0;

      final root = _rootDir!;
      if (await root.exists()) {
        await for (final entity in root.list(followLinks: false)) {
          try {
            await entity.delete(recursive: true);
          } on FileSystemException catch (error) {
            _log.w('Failed to delete cache entry ${entity.path}: $error');
          }
        }
      }
      await root.create(recursive: true);
      await _writeManifestNow(root);
      _emitStats();
    });
  }

  @override
  Future<TempCacheStats> getStats() {
    return _runSerialized(() async {
      await _ensureInitializedLocked();
      return _buildStatsLocked();
    });
  }

  /// Releases stream and HTTP resources.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _ownedHttpClient?.close();
    _ownedHttpClient = null;
    await _saveChain;
    await _statsController.close();
  }

  Future<String> _downloadAndCommit({
    required String trackKey,
    required String sourcePathOrUrl,
    required Map<String, String> headers,
    required String? fileExtension,
  }) async {
    late final Directory root;
    late final int clearGen;
    late final int keyEpoch;
    await _runSerialized(() async {
      await _ensureInitializedLocked();
      root = _rootDir!;
      clearGen = _clearGeneration;
      keyEpoch = _keyEpochs[trackKey] ?? 0;
    });

    final partName =
        '${_hashString(trackKey)}_${_now().microsecondsSinceEpoch}.part';
    final partFile = File(p.join(root.path, partName));
    var resolvedExt = _normalizeExtension(fileExtension);

    try {
      await root.create(recursive: true);
      final parsedUri = Uri.tryParse(sourcePathOrUrl);

      if (sourcePathOrUrl.startsWith('network://')) {
        resolvedExt ??= _extractExtension(sourcePathOrUrl);
        await _downloadNetworkSource(sourcePathOrUrl, partFile);
      } else if (parsedUri != null &&
          (parsedUri.scheme == 'http' || parsedUri.scheme == 'https')) {
        final contentTypeExt = await _downloadHttpSource(
          parsedUri,
          partFile,
          headers: headers,
        );
        resolvedExt ??= _extractExtension(parsedUri.path) ?? contentTypeExt;
      } else {
        final localPath = (parsedUri != null && parsedUri.scheme == 'file')
            ? parsedUri.toFilePath()
            : sourcePathOrUrl;
        resolvedExt ??= _extractExtension(localPath);
        final sourceFile = File(localPath);
        if (!await sourceFile.exists()) {
          throw FileSystemException('Source audio file missing', localPath);
        }
        await _copyToFile(sourceFile, partFile);
      }

      if (!await partFile.exists() || await partFile.length() <= 0) {
        throw FileSystemException(
          'Downloaded temp audio file is empty',
          partFile.path,
        );
      }
      final sniffedExt = await sniffNormalizedExtension(
        partFile,
        declaredExtension: resolvedExt,
      );
      if (sniffedExt == null) {
        SmartShuffleDebugLog.instance.log(
          'Cache',
          'Rejected non-audio download payload ($trackKey)',
        );
        throw FileSystemException(
          'Downloaded payload is not valid audio',
          partFile.path,
        );
      }

      final finalExt = sniffedExt;
      final finalName = _uniqueFileName(trackKey, finalExt);
      final finalFile = File(p.join(root.path, finalName));

      return await _runSerialized(() async {
        await _ensureInitializedLocked();
        if (_disposed ||
            clearGen != _clearGeneration ||
            (_keyEpochs[trackKey] ?? 0) != keyEpoch) {
          await _deleteQuietly(partFile);
          throw StateError('Cache operation invalidated before commit');
        }

        await _moveOrCopyFile(partFile, finalFile);
        final sizeBytes = await finalFile.length();
        await _commitEntryLocked(
          trackKey: trackKey,
          fileName: finalName,
          sizeBytes: sizeBytes,
        );
        return finalFile.path;
      });
    } catch (error) {
      await _deleteQuietly(partFile);
      rethrow;
    }
  }

  Future<void> _downloadNetworkSource(String source, File partFile) async {
    final customDownloader = _networkDownload;
    if (customDownloader != null) {
      await customDownloader(source, partFile);
      return;
    }

    final storage = _networkStorage ?? NetworkStorageService.instance;
    final uri = Uri.parse(source);
    final virtual = storage.virtualFor(uri.host);
    if (virtual != null) {
      final path = uri.pathSegments.join('/');
      final resolved = await virtual.resolve(uri.host, path);
      final resolvedUri = Uri.tryParse(resolved);
      if (resolvedUri != null &&
          (resolvedUri.scheme == 'http' || resolvedUri.scheme == 'https')) {
        await _downloadHttpSource(
          resolvedUri,
          partFile,
          headers: const <String, String>{},
        );
        return;
      }
      final localPath = (resolvedUri != null && resolvedUri.scheme == 'file')
          ? resolvedUri.toFilePath()
          : resolved;
      await _copyToFile(File(localPath), partFile);
      return;
    }

    final downloader = NetworkFileDownload(storage);
    try {
      await downloader.download(
        source,
        partFile,
        checkpoint: () {
          if (_disposed) {
            throw StateError('TempTrackCache disposed during download');
          }
        },
        progress: (_, _) {},
      );
    } finally {
      downloader.close();
    }
  }

  Future<String?> _downloadHttpSource(
    Uri uri,
    File partFile, {
    required Map<String, String> headers,
  }) async {
    final client = _httpClient();
    final request = http.Request('GET', uri)..headers.addAll(headers);
    final response = await client.send(request).timeout(_downloadTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.stream.drain<void>();
      throw HttpException(
        'Failed to fetch temp track (${response.statusCode})',
        uri: uri,
      );
    }

    final sink = partFile.openWrite();
    var written = 0;
    try {
      await for (final chunk in response.stream.timeout(_downloadTimeout)) {
        if (_disposed) {
          throw StateError('TempTrackCache disposed during download');
        }
        written += chunk.length;
        sink.add(chunk);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (written <= 0) {
      throw HttpException('Empty response body for temp track', uri: uri);
    }

    return _extensionFromMimeType(response.headers['content-type']);
  }

  http.Client _httpClient() {
    final injected = _injectedHttpClient;
    if (injected != null) return injected;
    return _ownedHttpClient ??= http.Client();
  }

  Future<void> _ensureInitializedLocked() async {
    if (_initialized && _rootDir != null) return;
    await _initLocked(cleanOrphans: true);
  }

  Future<void> _ensureInitialized() async {
    if (_initialized && _rootDir != null) return;
    await _runSerialized(() => _ensureInitializedLocked());
  }

  Future<void> _initLocked({required bool cleanOrphans}) async {
    final root = await _resolveRootDirectory();
    final rootChanged = _rootDir?.path != root.path;
    _rootDir = root;
    await root.create(recursive: true);

    if (!_initialized || rootChanged) {
      _entries.clear();
      await _loadManifestLocked(root);
      _initialized = true;
    }

    if (cleanOrphans) {
      await _cleanOrphanFilesLocked(root);
    }

    final freed = await _evictForCapIfNeededLocked();
    if (freed > 0 || cleanOrphans) {
      _scheduleManifestSave();
    }
    _emitStats();
  }

  Future<Directory> _resolveRootDirectory() async {
    final override = _cacheDirectoryOverride;
    if (override != null) return override;
    final tempBase = await (_temporaryDirectory ?? getTemporaryDirectory)();
    return Directory(p.join(tempBase.path, _cacheFolderName));
  }

  Future<void> _loadManifestLocked(Directory root) async {
    final manifestFile = File(p.join(root.path, _manifestName));
    if (!await manifestFile.exists()) return;

    try {
      final raw = await manifestFile.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;

      _evictedCount = (decoded['evictedCount'] as num?)?.toInt() ?? 0;
      final rawEntries = decoded['entries'];
      if (rawEntries is! List) return;

      final loaded = <_ManifestEntry>[];
      for (final item in rawEntries) {
        if (item is! Map) continue;
        final entry = _ManifestEntry.fromJson(item.cast<String, dynamic>());
        if (entry == null) continue;
        if (p.basename(entry.fileName) != entry.fileName) continue;

        final file = File(p.join(root.path, entry.fileName));
        if (!await file.exists()) continue;
        final actualSize = await file.length();
        if (actualSize <= 0) {
          await _deleteQuietly(file);
          continue;
        }
        loaded.add(
          actualSize == entry.sizeBytes
              ? entry
              : entry.copyWith(sizeBytes: actualSize),
        );
      }

      loaded.sort((a, b) => a.lastAccessedMs.compareTo(b.lastAccessedMs));
      for (final entry in loaded) {
        _entries[entry.trackKey] = entry;
      }
    } catch (error) {
      _log.w('Smart shuffle manifest could not be loaded, resetting: $error');
      _entries.clear();
    }
  }

  Future<void> _cleanOrphanFilesLocked(Directory root) async {
    final keptFiles = <String>{
      _manifestName,
      for (final entry in _entries.values) entry.fileName,
    };

    await for (final entity in root.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == _stagingFolderName) {
        await _cleanStagingDir(Directory(entity.path));
        continue;
      }
      if (name.endsWith('.part') ||
          name.endsWith('.tmp') ||
          !keptFiles.contains(name)) {
        try {
          await entity.delete(recursive: true);
        } on FileSystemException {
          // File may still be open on another handle; cleaned on a later run.
        }
      }
    }
  }

  Future<void> _cleanStagingDir(Directory staging) async {
    if (!await staging.exists()) return;
    await for (final entity in staging.list(followLinks: false)) {
      try {
        await entity.delete(recursive: true);
      } on FileSystemException {
        // Ignore locked entries.
      }
    }
  }

  Future<void> _commitEntryLocked({
    required String trackKey,
    required String fileName,
    required int sizeBytes,
  }) async {
    final nowMs = _now().millisecondsSinceEpoch;
    final previous = _entries.remove(trackKey);
    if (previous != null && previous.fileName != fileName) {
      await _deleteQuietly(File(p.join(_rootDir!.path, previous.fileName)));
    }

    _entries[trackKey] = _ManifestEntry(
      trackKey: trackKey,
      fileName: fileName,
      sizeBytes: sizeBytes,
      createdAtMs: previous?.createdAtMs ?? nowMs,
      lastAccessedMs: nowMs,
    );

    await _evictForCapIfNeededLocked();
    _scheduleManifestSave();
    _emitStats();
  }

  bool _touchEntryLocked(String trackKey) {
    final entry = _entries.remove(trackKey);
    if (entry == null) return false;
    _entries[trackKey] = entry.copyWith(
      lastAccessedMs: _now().millisecondsSinceEpoch,
    );
    return true;
  }

  Future<int> _evictForCapIfNeededLocked() async {
    final used = _usedBytesLocked();
    final triggerLimit = _config.maxCacheBytes + _config.cacheSoftMarginBytes;
    if (used <= triggerLimit) return 0;
    return _evictToTargetLocked(_config.maxCacheBytes);
  }

  Future<int> _evictToTargetLocked(int targetBytes) async {
    var used = _usedBytesLocked();
    if (used <= targetBytes) return 0;

    var freed = 0;
    final candidates = _entries.keys.toList(growable: false);
    for (final key in candidates) {
      if (used <= targetBytes) break;
      if (_pinnedKeys.contains(key)) continue;

      final entry = _entries[key];
      if (entry == null) continue;
      final file = File(p.join(_rootDir!.path, entry.fileName));
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } on FileSystemException {
        if (await file.exists()) continue;
      }

      _entries.remove(key);
      used -= entry.sizeBytes;
      freed += entry.sizeBytes;
      _evictedCount++;
    }
    if (freed > 0) {
      SmartShuffleDebugLog.instance.log(
        'Cache',
        'Evicted ${(freed / (1024 * 1024)).toStringAsFixed(1)} MB to stay within cap',
      );
    }
    return freed;
  }

  int _usedBytesLocked() {
    var total = 0;
    for (final entry in _entries.values) {
      total += entry.sizeBytes;
    }
    return total;
  }

  TempCacheStats _buildStatsLocked() {
    var pinnedPresent = 0;
    for (final key in _entries.keys) {
      if (_pinnedKeys.contains(key)) {
        pinnedPresent++;
      }
    }
    return TempCacheStats(
      usedBytes: _usedBytesLocked(),
      maxBytes: _config.maxCacheBytes,
      cachedTrackCount: _entries.length,
      pinnedTrackCount: pinnedPresent,
      evictedCount: _evictedCount,
    );
  }

  void _emitStats() {
    if (_disposed || _statsController.isClosed) return;
    _statsController.add(_buildStatsLocked());
  }

  void _scheduleManifestSave() {
    final root = _rootDir;
    if (root == null || _disposed) return;
    final snapshot = <String, dynamic>{
      'version': 1,
      'evictedCount': _evictedCount,
      'entries': [for (final entry in _entries.values) entry.toJson()],
    };
    _saveChain = _saveChain.then((_) async {
      await _writeManifestPayload(root, snapshot);
    });
  }

  Future<void> _writeManifestNow(Directory root) async {
    final snapshot = <String, dynamic>{
      'version': 1,
      'evictedCount': _evictedCount,
      'entries': [for (final entry in _entries.values) entry.toJson()],
    };
    await _saveChain;
    await _writeManifestPayload(root, snapshot);
  }

  Future<void> _writeManifestPayload(
    Directory root,
    Map<String, dynamic> payload,
  ) async {
    final temp = File(p.join(root.path, '$_manifestName.tmp'));
    final target = File(p.join(root.path, _manifestName));
    try {
      await root.create(recursive: true);
      await temp.writeAsString(jsonEncode(payload), flush: true);
      await temp.rename(target.path);
    } catch (error) {
      _log.w('Failed to persist smart shuffle manifest: $error');
    }
  }

  Future<T> _runSerialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _mutationChain = _mutationChain.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  String _uniqueFileName(String trackKey, String extension) {
    final hash = _hashString(trackKey);
    final stamp = _now().microsecondsSinceEpoch;
    return '${hash}_$stamp$extension';
  }

  static String _hashString(String input) =>
      sha256.convert(utf8.encode(input)).toString().substring(0, 24);

  static String? _normalizeExtension(String? raw) {
    if (raw == null) return null;
    final cleaned = raw.trim().toLowerCase().replaceFirst(RegExp(r'^\.+'), '');
    if (RegExp(r'^[a-z0-9]{1,10}$').hasMatch(cleaned)) {
      return '.$cleaned';
    }
    return null;
  }

  static String? _extractExtension(String pathOrUrl) {
    final parsed = Uri.tryParse(pathOrUrl);
    final candidateName = parsed != null && parsed.pathSegments.isNotEmpty
        ? parsed.pathSegments.last
        : p.basename(pathOrUrl);
    final dot = candidateName.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= candidateName.length) return null;
    return _normalizeExtension(candidateName.substring(dot + 1));
  }

  static String? _extensionFromMimeType(String? contentType) {
    if (contentType == null) return null;
    final mime = contentType.split(';').first.trim().toLowerCase();
    return switch (mime) {
      'audio/flac' || 'audio/x-flac' => '.flac',
      'audio/mpeg' || 'audio/mp3' => '.mp3',
      'audio/mp4' || 'audio/x-m4a' || 'audio/m4a' => '.m4a',
      'audio/aac' => '.aac',
      'audio/ogg' || 'application/ogg' => '.ogg',
      'audio/opus' => '.opus',
      'audio/wav' || 'audio/x-wav' => '.wav',
      'audio/aiff' || 'audio/x-aiff' => '.aiff',
      _ => null,
    };
  }

  static Future<void> _moveOrCopyFile(File source, File target) async {
    if (source.path == target.path) return;
    await target.parent.create(recursive: true);
    try {
      await source.rename(target.path);
    } on FileSystemException {
      await _copyToFile(source, target);
      await _deleteQuietly(source);
    }
  }

  static Future<void> _copyToFile(File source, File target) async {
    await target.parent.create(recursive: true);
    final sink = target.openWrite();
    try {
      await sink.addStream(source.openRead());
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // File already removed or temporarily locked.
    }
  }

  /// Sniffs the real audio container extension from [file]'s leading bytes,
  /// returning null if [file] is < 4 KB, looks like an HTML/XML/JSON/M3U8
  /// response, or does not start with a valid audio container/frame header.
  static Future<String?> sniffNormalizedExtension(
    File file, {
    String? declaredExtension,
  }) async {
    try {
      if (!await file.exists()) return null;
      final size = await file.length();
      if (size < 4096) return null;
      final raf = await file.open();
      late final List<int> header;
      try {
        header = await raf.read(512);
      } finally {
        await raf.close();
      }
      if (header.length < 12) return null;

      var offset = 0;
      if (header.length >= 3 &&
          header[0] == 0xEF &&
          header[1] == 0xBB &&
          header[2] == 0xBF) {
        offset = 3;
      }
      final asciiStart = String.fromCharCodes(
        header.skip(offset).take(64),
      ).trimLeft().toLowerCase();
      if (asciiStart.startsWith('<') ||
          asciiStart.startsWith('{') ||
          asciiStart.startsWith('[') ||
          asciiStart.startsWith('#extm3u')) {
        return null;
      }

      final mime = StreamPlaylists.sniffAudioType(header);
      final normalizedDeclared = _normalizeExtension(declaredExtension);
      switch (mime) {
        case 'audio/flac':
          return '.flac';
        case 'audio/mp4':
          return '.m4a';
        case 'audio/mpeg':
          return '.mp3';
        case 'audio/aac':
          return '.aac';
        case 'audio/wav':
          return '.wav';
        case 'audio/webm':
          return '.webm';
        case 'audio/ogg':
          final asciiHeader = String.fromCharCodes(header.take(96));
          if (asciiHeader.contains('OpusHead')) return '.opus';
          return normalizedDeclared == '.opus' ? '.opus' : '.ogg';
      }

      // AIFF ("FORM")
      if (header[0] == 0x46 &&
          header[1] == 0x4F &&
          header[2] == 0x52 &&
          header[3] == 0x4D) {
        return '.aiff';
      }
      // ASF / WMA GUID header (30 26 B2 75)
      if (header[0] == 0x30 &&
          header[1] == 0x26 &&
          header[2] == 0xB2 &&
          header[3] == 0x75) {
        return '.wma';
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Validates that [file] is non-empty (>= 4 KB), not an HTML/XML/JSON/M3U8
  /// error document, and begins with a recognizable audio container/frame header.
  static Future<bool> isValidPlayableAudioFile(File file) async {
    return (await sniffNormalizedExtension(file)) != null;
  }
}

class _ManifestEntry {
  const _ManifestEntry({
    required this.trackKey,
    required this.fileName,
    required this.sizeBytes,
    required this.createdAtMs,
    required this.lastAccessedMs,
  });

  final String trackKey;
  final String fileName;
  final int sizeBytes;
  final int createdAtMs;
  final int lastAccessedMs;

  _ManifestEntry copyWith({int? sizeBytes, int? lastAccessedMs}) {
    return _ManifestEntry(
      trackKey: trackKey,
      fileName: fileName,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      createdAtMs: createdAtMs,
      lastAccessedMs: lastAccessedMs ?? this.lastAccessedMs,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'trackKey': trackKey,
    'fileName': fileName,
    'sizeBytes': sizeBytes,
    'createdAtMs': createdAtMs,
    'lastAccessedMs': lastAccessedMs,
  };

  static _ManifestEntry? fromJson(Map<String, dynamic> json) {
    final trackKey = json['trackKey']?.toString() ?? '';
    final fileName = json['fileName']?.toString() ?? '';
    final sizeBytes = (json['sizeBytes'] as num?)?.toInt() ?? 0;
    if (trackKey.isEmpty || fileName.isEmpty || sizeBytes <= 0) {
      return null;
    }
    return _ManifestEntry(
      trackKey: trackKey,
      fileName: fileName,
      sizeBytes: sizeBytes,
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      lastAccessedMs: (json['lastAccessedMs'] as num?)?.toInt() ?? 0,
    );
  }
}
