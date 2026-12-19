import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:mornye/services/native_file_hash.dart';
import 'package:mornye/services/update_checker.dart';
import 'package:mornye/utils/logger.dart';

final _log = AppLogger('ApkDownloader');

typedef ProgressCallback = void Function(int received, int total);

class ApkDownloader {
  static const _streamIdleTimeout = Duration(seconds: 60);
  static const _progressInterval = Duration(milliseconds: 500);
  static const _maxDownloadBytes = 500 * 1024 * 1024;
  static const _maxRedirects = 5;
  static final _sha256Pattern = RegExp(r'^[a-f0-9]{64}$');
  static final Map<String, String> _verifiedHashes = {};

  static Future<String?> downloadApk({
    required String url,
    required String version,
    String? expectedSha256,
    ProgressCallback? onProgress,
    http.Client? client,
    Directory? downloadDirectory,
  }) async {
    final uri = Uri.tryParse(url);
    if (!UpdateChecker.isAllowedDownloadUri(uri)) {
      _log.e('Refusing to download from invalid or disallowed URL');
      return null;
    }

    final expected = expectedSha256?.trim().toLowerCase() ?? '';
    if (expected.isEmpty || !_sha256Pattern.hasMatch(expected)) {
      _log.e('Refusing to download APK without a valid SHA-256 digest');
      return null;
    }

    final ownedClient = client == null;
    final effectiveClient = client ?? http.Client();
    IOSink? sink;

    try {
      final dir =
          downloadDirectory ??
          await getApplicationCacheDirectory().catchError(
            (_) => getApplicationSupportDirectory(),
          );
      await dir.create(recursive: true);

      final safeVersion = version.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final finalFile = File(
        '${dir.path}${Platform.pathSeparator}Mornye-$safeVersion.apk',
      );
      final partFile = File('${finalFile.path}.part');
      final metadataFile = File('${partFile.path}.json');
      final metadata = await _readResumeMetadata(metadataFile);

      var resumeOffset = 0;
      if (await partFile.exists() && metadata?['url'] == url) {
        resumeOffset = await partFile.length();
      } else {
        if (await partFile.exists()) await partFile.delete();
        if (await metadataFile.exists()) await metadataFile.delete();
      }

      final response = await _sendWithPinnedRedirects(
        effectiveClient,
        uri!,
        headers: resumeOffset > 0
            ? {
                'Range': 'bytes=$resumeOffset-',
                if ((metadata?['etag']?.toString() ?? '').isNotEmpty)
                  'If-Range': metadata!['etag'].toString(),
              }
            : const {},
      );
      final isResume = resumeOffset > 0 && response.statusCode == 206;
      if (response.statusCode == 206 &&
          !_contentRangeStartsAt(response, resumeOffset)) {
        _log.w('Server returned an invalid Content-Range; clearing partial');
        await _discardPartial(partFile, metadataFile);
        return null;
      }
      if (response.statusCode == 416) {
        _log.w('Server rejected the saved download range; clearing partial');
        await _discardPartial(partFile, metadataFile);
        return null;
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        _log.e('Failed to download: ${response.statusCode}');
        return null;
      }

      if (!isResume) resumeOffset = 0;
      final total = _responseTotalBytes(response, resumeOffset);
      if (total > _maxDownloadBytes) {
        _log.e('APK exceeds maximum allowed download size: $total bytes');
        await _discardPartial(partFile, metadataFile);
        return null;
      }
      await metadataFile.writeAsString(
        jsonEncode({
          'url': url,
          'etag': response.headers['etag'] ?? '',
          'total': total,
        }),
        flush: true,
      );

      final activeSink = partFile.openWrite(
        mode: isResume ? FileMode.append : FileMode.writeOnly,
      );
      sink = activeSink;
      var received = resumeOffset;
      var reported = received;
      final progressClock = Stopwatch()..start();
      onProgress?.call(received, total);
      await for (final chunk in response.stream.timeout(_streamIdleTimeout)) {
        received += chunk.length;
        if (received > _maxDownloadBytes) {
          _log.e('APK download exceeded maximum allowed size');
          await activeSink.close();
          sink = null;
          await _discardPartial(partFile, metadataFile);
          return null;
        }
        activeSink.add(chunk);
        if (progressClock.elapsed >= _progressInterval) {
          onProgress?.call(received, total);
          reported = received;
          progressClock.reset();
        }
      }
      await activeSink.flush();
      await activeSink.close();
      sink = null;
      // Always deliver the final byte count, including unknown-length streams,
      // without leaving a trailing timer that could outlive the download.
      if (received != reported) onProgress?.call(received, total);

      if (total > 0 && received != total) {
        _log.w('Incomplete APK download: $received/$total bytes');
        return null;
      }
      if (!await _looksLikeApk(partFile)) {
        _log.e('Downloaded update is not a valid APK/ZIP payload');
        await _discardPartial(partFile, metadataFile);
        return null;
      }

      final actual = await _hashApk(partFile);
      if (actual != expected) {
        _log.e('APK SHA-256 verification failed');
        await _discardPartial(partFile, metadataFile);
        return null;
      }

      await partFile.rename(finalFile.path);
      if (await metadataFile.exists()) await metadataFile.delete();
      _verifiedHashes[p.normalize(p.absolute(finalFile.path))] = expected;
      _log.i('Downloaded verified update to ${finalFile.path}');
      return finalFile.path;
    } catch (e) {
      _log.e('Update download paused after error: $e');
      return null;
    } finally {
      try {
        await sink?.close();
      } catch (error) {
        _log.w('Failed to close partial update file: $error');
      } finally {
        if (ownedClient) effectiveClient.close();
      }
    }
  }

  static Future<http.StreamedResponse> _sendWithPinnedRedirects(
    http.Client client,
    Uri initialUri, {
    Map<String, String> headers = const {},
  }) async {
    var current = initialUri;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final request = http.Request('GET', current)
        ..followRedirects = false
        ..headers.addAll(headers);
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      final location = response.headers['location'];
      if (response.statusCode >= 300 &&
          response.statusCode < 400 &&
          location != null &&
          location.isNotEmpty) {
        await response.stream.drain<void>();
        final next = current.resolve(location);
        if (!UpdateChecker.isAllowedDownloadUri(next)) {
          throw StateError('Refusing redirect to disallowed host: $next');
        }
        current = next;
        continue;
      }
      return response;
    }
    throw StateError('Too many redirects while downloading APK');
  }

  static Future<String> _hashApk(File file) => hashFileSha256(file.path);

  static Future<Map<String, dynamic>?> _readResumeMetadata(File file) async {
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  static bool _contentRangeStartsAt(
    http.StreamedResponse response,
    int expected,
  ) {
    final value = response.headers['content-range'] ?? '';
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(value);
    return match != null && int.tryParse(match.group(1)!) == expected;
  }

  static int _responseTotalBytes(
    http.StreamedResponse response,
    int resumeOffset,
  ) {
    final range = response.headers['content-range'] ?? '';
    final match = RegExp(r'/([0-9]+)$').firstMatch(range);
    final rangeTotal = match == null ? null : int.tryParse(match.group(1)!);
    return rangeTotal ??
        ((response.contentLength ?? 0) > 0
            ? resumeOffset + response.contentLength!
            : 0);
  }

  static Future<bool> _looksLikeApk(File file) async {
    try {
      if (await file.length() < 4) return false;
      final header = await file
          .openRead(0, 4)
          .fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
      return header.length == 4 &&
          header[0] == 0x50 &&
          header[1] == 0x4b &&
          header[2] == 0x03 &&
          header[3] == 0x04;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _discardPartial(File part, File metadata) async {
    if (await part.exists()) await part.delete();
    if (await metadata.exists()) await metadata.delete();
  }

  static Future<void> installApk(
    String filePath, {
    String? expectedSha256,
  }) async {
    try {
      final file = File(filePath);
      final normalized = p.normalize(p.absolute(filePath));
      final expected =
          (expectedSha256?.trim().toLowerCase() ?? _verifiedHashes[normalized]) ??
          '';
      if (expected.isNotEmpty) {
        if (!_sha256Pattern.hasMatch(expected) || !await file.exists()) {
          _log.e('Refusing to install unverified APK');
          return;
        }
        final actual = await _hashApk(file);
        if (actual != expected) {
          _log.e('APK changed before install (SHA-256 mismatch); deleting');
          _verifiedHashes.remove(normalized);
          if (await file.exists()) await file.delete();
          return;
        }
      }
      final result = await OpenFilex.open(filePath);
      _log.i('Open result: ${result.type} - ${result.message}');
    } catch (e) {
      _log.e('Install error: $e');
    }
  }
}
