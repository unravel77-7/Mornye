/// Lightweight in-memory ring buffer and debugPrint logger for Smart Shuffle.
library;

import 'package:flutter/foundation.dart';

/// Captures the most recent Smart Shuffle brain, cache, and coordinator events
/// for in-app inspection and clipboard export.
class SmartShuffleDebugLog {
  SmartShuffleDebugLog._();

  static final SmartShuffleDebugLog instance = SmartShuffleDebugLog._();

  /// Maximum number of log lines retained in memory.
  static const int maxEntries = 40;

  final List<String> _entries = <String>[];

  /// Live list of formatted log entries (oldest to newest).
  final ValueNotifier<List<String>> entriesNotifier =
      ValueNotifier<List<String>>(const <String>[]);

  /// Records a timestamped event under [tag] and mirrors it to [debugPrint].
  void log(String tag, String message) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final line = '[$hh:$mm:$ss] [$tag] $message';
    debugPrint('[SmartShuffle] [$tag] $message');
    _entries.add(line);
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
    entriesNotifier.value = List<String>.unmodifiable(_entries);
  }

  /// Returns all buffered lines joined by newlines for clipboard export.
  String exportText() => _entries.join('\n');

  /// Clears the in-memory ring buffer.
  void clear() {
    _entries.clear();
    entriesNotifier.value = const <String>[];
  }
}
