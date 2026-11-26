import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import 'scan_result.dart';

/// Result cache for the one-shot APIs (`scanFile`, `scanBytes`, `scanUrl`).
///
/// Library scans (`startScan`) already skip unchanged assets through the
/// native `ScanCache`; one-shot scans had no equivalent, so every call
/// re-ran inference. Install a cache with `NsfwDetector.useResultCache(...)`
/// and repeat scans of the same content return the stored result instead
/// (`ScanResult.fromCache == true`).
///
/// Entries are keyed by `(key, modelId)`. The key is either a caller-supplied
/// `cacheKey` (e.g. your own media id — lets you skip a download entirely via
/// `NsfwDetector.cachedScan`) or derived automatically:
///
///  * files — path + size + modification time (edits invalidate the entry),
///  * bytes — 64-bit FNV-1a hash of the content,
///  * URLs  — the URL string.
///
/// Implementations:
///
///  * [InMemoryScanResultCache] — volatile, bounded LRU.
///  * [SharedPreferencesScanResultCache] — survives restarts.
///  * Your own subclass for `sqflite` / `hive` / … at larger volumes.
abstract class ScanResultCache {
  /// Stored result for [key] under [modelId], or `null`.
  Future<ScanResult?> get(String key, String modelId);

  /// Stores [result] for [key] under [modelId], replacing any prior entry.
  Future<void> put(String key, String modelId, ScanResult result);

  /// Drops the entry for [key] — every model when [modelId] is null.
  Future<void> remove(String key, {String? modelId});

  /// Drops every entry.
  Future<void> clear();

  /// 64-bit FNV-1a over [bytes] as hex — the automatic key for `scanBytes`.
  /// Not cryptographic; collisions only matter at astronomic library sizes.
  static String hashBytes(Uint8List bytes) {
    // Split into two 32-bit halves so the arithmetic stays exact on the web
    // (JS numbers can't hold 64-bit products).
    var hi = 0xcbf29ce4, lo = 0x84222325;
    for (final b in bytes) {
      lo ^= b;
      // multiply (hi:lo) by FNV prime 0x100000001b3 = (1 << 40) + 0x1b3
      final loMul = lo * 0x1b3;
      final newLo = loMul & 0xffffffff;
      final carry = (loMul - newLo) ~/ 0x100000000;
      final newHi =
          (hi * 0x1b3 + carry + ((lo << 8) & 0xffffffff)) & 0xffffffff;
      hi = newHi;
      lo = newLo;
    }
    return hi.toRadixString(16).padLeft(8, '0') +
        lo.toRadixString(16).padLeft(8, '0');
  }
}

String _entryKey(String key, String modelId) => '$modelId\u0000$key';

/// Volatile cache, oldest entries evicted beyond [capacity].
class InMemoryScanResultCache implements ScanResultCache {
  InMemoryScanResultCache({this.capacity = 1024});

  final int capacity;
  final _entries = <String, ScanResult>{}; // insertion-ordered → LRU

  @override
  Future<ScanResult?> get(String key, String modelId) async {
    final k = _entryKey(key, modelId);
    final hit = _entries.remove(k);
    if (hit != null) _entries[k] = hit; // refresh recency
    return hit;
  }

  @override
  Future<void> put(String key, String modelId, ScanResult result) async {
    final k = _entryKey(key, modelId);
    _entries.remove(k);
    _entries[k] = result;
    while (_entries.length > capacity) {
      _entries.remove(_entries.keys.first);
    }
  }

  @override
  Future<void> remove(String key, {String? modelId}) async {
    if (modelId != null) {
      _entries.remove(_entryKey(key, modelId));
    } else {
      _entries.removeWhere((k, _) => k.endsWith('\u0000$key'));
    }
  }

  @override
  Future<void> clear() async => _entries.clear();
}

/// Persistent cache backed by `shared_preferences`: all entries as one JSON
/// map under [storageKey], loaded lazily and written through on every
/// change. Fine for a few thousand results; beyond that ship a database
/// subclass.
class SharedPreferencesScanResultCache implements ScanResultCache {
  SharedPreferencesScanResultCache({
    this.storageKey = 'nsfw_detect.scan_results',
    SharedPreferencesAsync? prefs,
  }) : _prefs = prefs ?? SharedPreferencesAsync();

  /// Key under which the encoded entries are stored.
  final String storageKey;
  final SharedPreferencesAsync _prefs;
  Map<String, Map<String, dynamic>>? _cache;
  Future<void>? _loading;

  Future<Map<String, Map<String, dynamic>>> _load() async {
    if (_cache case final c?) return c;
    await (_loading ??= () async {
      final raw = await _prefs.getString(storageKey);
      _cache = raw == null
          ? {}
          : (jsonDecode(raw) as Map<String, dynamic>)
              .map((k, v) => MapEntry(k, v as Map<String, dynamic>));
    }());
    return _cache!;
  }

  Future<void> _flush() async {
    final c = _cache!;
    if (c.isEmpty) {
      await _prefs.remove(storageKey);
    } else {
      await _prefs.setString(storageKey, jsonEncode(c));
    }
  }

  @override
  Future<ScanResult?> get(String key, String modelId) async {
    final json = (await _load())[_entryKey(key, modelId)];
    return json == null ? null : ScanResult.fromJson(json);
  }

  @override
  Future<void> put(String key, String modelId, ScanResult result) async {
    (await _load())[_entryKey(key, modelId)] = result.toJson();
    await _flush();
  }

  @override
  Future<void> remove(String key, {String? modelId}) async {
    final c = await _load();
    if (modelId != null) {
      c.remove(_entryKey(key, modelId));
    } else {
      c.removeWhere((k, _) => k.endsWith('\u0000$key'));
    }
    await _flush();
  }

  @override
  Future<void> clear() async {
    (await _load()).clear();
    await _flush();
  }
}
