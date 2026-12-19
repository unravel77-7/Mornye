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
  static const int _maxTrackDownloadBytes = 250 * 1024 * 1024;
  static const int _maxRedirects = 5;

  /// Full 16-byte ASF Header Object GUID for WMA/ASF containers.
  static const List<int> _asfHeaderGuid = <int>[
    0x30,
    0x26,
    0xB2,
    0x75,
    0x8E,
    0x66,
    0xCF,
    0x11,
    0xA6,
    0xD9,
    0x00,
    0xAA,
    0x00,
    0x62,
    0xCE,
    0x6C,
  ];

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
  int _fileNameSerial = 0;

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

  /// Updates cache budget limits without deleting active `staging/` folders
  /// or in-flight `.part` downloads.
  Future<void> updateLimits(SmartShuffleConfig config) {
    return _runSerialized(() async {
      if (_disposed) return;
      _config = config;
      await _initLocked(cleanOrphans: false);
    });
  }

  /// Returns whether [filePath] resolves canonically inside [rootPath] and
  /// is a regular (non-symlink) file on disk.
  static Future<bool> isRegularFileWithin(
    String filePath,
    String rootPath,
  ) async {
    try {
      final type = await FileSystemEntity.type(filePath, followLinks: false);
      if (type != FileSystemEntityType.file) return false;
      final canonicalRoot = await Directory(rootPath).resolveSymbolicLinks();
      final canonicalFile = await File(filePath).resolveSymbolicLinks();
      return p.isWithin(canonicalRoot, canonicalFile);
    } catch (_) {
      return false;
    }
  }

  /// Returns whether [path] is canonically inside [rootPath] (without requiring
  /// the path to be a file).
  static Future<bool> isCanonicalWithin(String path, String rootPath) async {
    try {
      final canonicalRoot = await Directory(rootPath).resolveSymbolicLinks();
      final canonicalPath = await File(path).resolveSymbolicLinks();
      return p.isWithin(canonicalRoot, canonicalPath);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> getCachedPath(String trackKey) {
    return _runSerialized(() async {
      if (_disposed) return null;
      await _ensureInitializedLocked();
      final entry = _entries[trackKey];
      if (entry == null) return null;

      final file = File(p.join(_rootDir!.path, entry.fileName));
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        _entries.remove(trackKey);
        _scheduleManifestSave();
        _emitStats();
        return null;
      }

      if (!await isCanonicalWithin(file.path, _rootDir!.path)) {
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
    String? allowedRoot,
  }) {
    if (trackKey.trim().isEmpty) {
      throw ArgumentError.value(trackKey, 'trackKey', 'Must not be empty');
    }
    return _runSerialized(() async {
      if (_disposed) {
        throw StateError('TempTrackCache has been disposed');
      }
      await _ensureInitializedLocked();
      final sourceType = await FileSystemEntity.type(
        tempFilePath,
        followLinks: false,
      );
      if (sourceType == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing symlink temp file',
          tempFilePath,
        );
      }
      if (sourceType != FileSystemEntityType.file) {
        throw FileSystemException(
          'Temp file does not exist or is not a regular file',
          tempFilePath,
        );
      }
      if (allowedRoot != null && allowedRoot.trim().isNotEmpty) {
        if (!await isRegularFileWithin(tempFilePath, allowedRoot)) {
          throw FileSystemException(
            'Temp file is outside allowed staging root',
            tempFilePath,
          );
        }
      }
      final sourceFile = File(tempFilePath);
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
      if (_keyEpochs.length > 1024) {
        _keyEpochs.remove(_keyEpochs.keys.first);
      }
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
        '${_hashString(trackKey)}_${_now().microsecondsSinceEpoch}_${++_fileNameSerial}.part';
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
        if (!await isRegularFileWithin(localPath, root.path)) {
          throw FileSystemException(
            'Refusing local source outside cache directory',
            localPath,
          );
        }
        resolvedExt ??= _extractExtension(localPath);
        final sourceFile = File(localPath);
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
      final rootPath = _rootDir?.path;
      if (rootPath == null || !await isRegularFileWithin(localPath, rootPath)) {
        throw FileSystemException(
          'Refusing virtual network local path outside cache directory',
          localPath,
        );
      }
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
    var currentUri = uri;
    http.StreamedResponse? response;

    for (var hop = 0; hop <= _maxRedirects; hop++) {
      await _assertSafeHttpUri(currentUri);
      final request = http.Request('GET', currentUri)
        ..followRedirects = false
        ..headers.addAll(headers);
      final candidate = await client.send(request).timeout(_downloadTimeout);
      if (candidate.statusCode >= 300 && candidate.statusCode < 400) {
        final location = candidate.headers['location']?.trim() ?? '';
        await candidate.stream.drain<void>();
        if (location.isEmpty || hop == _maxRedirects) {
          throw HttpException(
            'Too many or invalid redirects (${candidate.statusCode})',
            uri: currentUri,
          );
        }
        final nextUri = currentUri.resolve(location);
        if (nextUri.scheme != 'http' && nextUri.scheme != 'https') {
          throw HttpException(
            'Blocked redirect to unsupported scheme: ${nextUri.scheme}',
            uri: nextUri,
          );
        }
        currentUri = nextUri;
        continue;
      }
      response = candidate;
      break;
    }

    if (response == null ||
        response.statusCode < 200 ||
        response.statusCode >= 300) {
      if (response != null) {
        await response.stream.drain<void>();
      }
      throw HttpException(
        'Failed to fetch temp track (${response?.statusCode ?? 0})',
        uri: currentUri,
      );
    }

    final expectedLength = response.contentLength;
    if (expectedLength != null && expectedLength > _maxTrackDownloadBytes) {
      await response.stream.drain<void>();
      throw HttpException(
        'Temp track exceeds maximum allowed size ($expectedLength bytes)',
        uri: currentUri,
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
        if (written > _maxTrackDownloadBytes) {
          throw HttpException(
            'Temp track download exceeded maximum allowed size',
            uri: currentUri,
          );
        }
        sink.add(chunk);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (written <= 0) {
      throw HttpException('Empty response body for temp track', uri: currentUri);
    }
    if (expectedLength != null &&
        expectedLength >= 0 &&
        written != expectedLength) {
      throw HttpException(
        'Incomplete temp track download ($written/$expectedLength bytes)',
        uri: currentUri,
      );
    }

    return _extensionFromMimeType(response.headers['content-type']);
  }

  /// Blocks non-http(s) schemes and loopback / private / link-local / metadata
  /// IP targets to mitigate SSRF from extension-supplied URLs.
  static Future<void> _assertSafeHttpUri(Uri uri) async {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw HttpException('Unsupported URL scheme: $scheme', uri: uri);
    }
    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty ||
        host == 'localhost' ||
        host.endsWith('.localhost') ||
        host == 'metadata.google.internal') {
      throw HttpException('Blocked internal host', uri: uri);
    }
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (_isDisallowedAddress(literal)) {
        throw HttpException('Blocked private/loopback address', uri: uri);
      }
      return;
    }
    try {
      final resolved = await InternetAddress.lookup(host).timeout(
        const Duration(seconds: 5),
      );
      for (final addr in resolved) {
        if (_isDisallowedAddress(addr)) {
          throw HttpException('Blocked resolved private/loopback address', uri: uri);
        }
      }
    } on HttpException {
      rethrow;
    } on SocketException {
      // Let the HTTP client report connectivity errors directly.
    } on TimeoutException {
      // Let the HTTP client handle timeout cleanly.
    }
  }

  static bool _isDisallowedAddress(InternetAddress addr) {
    if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return true;
    final raw = addr.rawAddress;
    if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
      final b0 = raw[0];
      final b1 = raw[1];
      if (b0 == 0) return true; // 0.0.0.0/8
      if (b0 == 10) return true; // 10.0.0.0/8
      if (b0 == 100 && b1 >= 64 && b1 <= 127) return true; // CGNAT 100.64.0.0/10
      if (b0 == 127) return true; // 127.0.0.0/8
      if (b0 == 169 && b1 == 254) return true; // Link-local / cloud metadata
      if (b0 == 172 && b1 >= 16 && b1 <= 31) return true; // 172.16.0.0/12
      if (b0 == 192 && b1 == 168) return true; // 192.168.0.0/16
    } else if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
      // Unspecified (::)
      if (raw.every((b) => b == 0)) return true;
      // Unique local fc00::/7
      if ((raw[0] & 0xFE) == 0xFC) return true;
      // Link-local fe80::/10
      if (raw[0] == 0xFE && (raw[1] & 0xC0) == 0x80) return true;
      // IPv4-mapped ::ffff:a.b.c.d
      final isV4Mapped =
          raw.take(10).every((b) => b == 0) && raw[10] == 0xFF && raw[11] == 0xFF;
      if (isV4Mapped) {
        final v4 = InternetAddress(
          '${raw[12]}.${raw[13]}.${raw[14]}.${raw[15]}',
        );
        return _isDisallowedAddress(v4);
      }
    }
    return false;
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
        final name = entry.fileName;
        if (name == '.' ||
            name == '..' ||
            name == _manifestName ||
            name == '$_manifestName.tmp' ||
            p.basename(name) != name) {
          continue;
        }

        final file = File(p.join(root.path, name));
        if (!await isRegularFileWithin(file.path, root.path)) continue;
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
    return '${hash}_${stamp}_${++_fileNameSerial}$extension';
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
      // Reject UTF-16 BOMs and 0xFF 0xFF filler noise before audio sniffing.
      if ((header[0] == 0xFF && header[1] == 0xFE) ||
          (header[0] == 0xFE && header[1] == 0xFF) ||
          (header[0] == 0xFF && header[1] == 0xFF)) {
        return null;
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
          return _hasValidAudioFtypBrand(header) ? '.m4a' : null;
        case 'audio/mpeg':
          final hasId3 =
              header[0] == 0x49 && header[1] == 0x44 && header[2] == 0x33;
          if (!hasId3 && !_hasValidMpegFrameHeader(header)) {
            return null;
          }
          return '.mp3';
        case 'audio/aac':
          return _hasValidAdtsHeader(header) ? '.aac' : null;
        case 'audio/wav':
          return '.wav';
        case 'audio/webm':
          return _hasValidWebmDocType(header) ? '.webm' : null;
        case 'audio/ogg':
          final asciiHeader = String.fromCharCodes(header.take(96));
          if (asciiHeader.contains('OpusHead')) return '.opus';
          return normalizedDeclared == '.opus' ? '.opus' : '.ogg';
      }

      // AIFF / AIFC ("FORM" ... "AIFF" | "AIFC")
      if (header[0] == 0x46 &&
          header[1] == 0x4F &&
          header[2] == 0x52 &&
          header[3] == 0x4D &&
          header.length >= 12 &&
          header[8] == 0x41 &&
          header[9] == 0x49 &&
          header[10] == 0x46 &&
          (header[11] == 0x46 || header[11] == 0x43)) {
        return '.aiff';
      }
      // Full 16-byte ASF / WMA Header Object GUID
      if (header.length >= _asfHeaderGuid.length) {
        var matchesGuid = true;
        for (var i = 0; i < _asfHeaderGuid.length; i++) {
          if (header[i] != _asfHeaderGuid[i]) {
            matchesGuid = false;
            break;
          }
        }
        if (matchesGuid) return '.wma';
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static bool _hasValidMpegFrameHeader(List<int> header) {
    if (header.length < 4) return false;
    final b0 = header[0];
    final b1 = header[1];
    final b2 = header[2];
    if (b0 != 0xFF || (b1 & 0xE0) != 0xE0) return false;
    final versionBits = (b1 >> 3) & 0x03; // 01 is reserved
    final layerBits = (b1 >> 1) & 0x03; // 00 is reserved
    final bitrateIndex = (b2 >> 4) & 0x0F; // 0000 free, 1111 invalid
    final sampleRateIndex = (b2 >> 2) & 0x03; // 11 reserved
    return versionBits != 0x01 &&
        layerBits != 0x00 &&
        bitrateIndex != 0x00 &&
        bitrateIndex != 0x0F &&
        sampleRateIndex != 0x03;
  }

  static bool _hasValidAdtsHeader(List<int> header) {
    if (header.length < 7) return false;
    final b0 = header[0];
    final b1 = header[1];
    final b2 = header[2];
    if (b0 != 0xFF || (b1 & 0xF6) != 0xF0) return false;
    final samplingFreqIndex = (b2 >> 2) & 0x0F; // 13-15 reserved
    return samplingFreqIndex <= 12;
  }

  static bool _hasValidAudioFtypBrand(List<int> header) {
    if (header.length < 12) return false;
    final boxSize =
        (header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3];
    final end = boxSize >= 16 && boxSize < header.length
        ? boxSize
        : header.length;
    const rejectedImageBrands = <String>{
      'heic',
      'heix',
      'hevc',
      'hevx',
      'heim',
      'heis',
      'hevm',
      'hevs',
      'mif1',
      'msf1',
      'avif',
      'avis',
    };
    const audioCompatibleBrands = <String>{
      'm4a ',
      'm4b ',
      'm4p ',
      'mp41',
      'mp42',
      'isom',
      'iso2',
      'iso5',
      'iso6',
      'dash',
      'qt  ',
      'f4a ',
    };
    String brandAt(int start) =>
        String.fromCharCodes(header.sublist(start, start + 4)).toLowerCase();

    final major = brandAt(8);
    if (rejectedImageBrands.contains(major)) return false;
    if (audioCompatibleBrands.contains(major)) return true;

    for (var offset = 16; offset + 4 <= end; offset += 4) {
      final compat = brandAt(offset);
      if (rejectedImageBrands.contains(compat)) return false;
      if (audioCompatibleBrands.contains(compat)) return true;
    }
    return false;
  }

  static bool _hasValidWebmDocType(List<int> header) {
    final ascii = String.fromCharCodes(header.take(128)).toLowerCase();
    return ascii.contains('webm') || ascii.contains('matroska');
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
