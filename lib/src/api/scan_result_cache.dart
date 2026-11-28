import 'dart:async';
import 'dart:convert' show LineSplitter, jsonDecode, jsonEncode;
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import '../io/io_compat.dart' show readSupportFile, writeSupportFile;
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

/// Persistent cache, survives restarts: a bounded LRU of [capacity] entries
/// held in memory and written in the background (at most once per second,
/// so a library-wide scan costs O(n) writes, not O(n²)) to
/// `<app support>/nsfw_detect/<storageKey>.cache`.
///
/// The file is only read on first use, never at app launch. Where there is
/// no filesystem (web) it falls back to `shared_preferences` under
/// [storageKey]. A value an older plugin version left under [storageKey] in
/// `shared_preferences` is migrated into the file once and then removed.
///
/// Instances with the same [storageKey] share one store, so creating a new
/// instance per call is cheap and never loses pending writes. Writes still
/// pending when the process is killed are lost (it is a cache).
class SharedPreferencesScanResultCache implements ScanResultCache {
  SharedPreferencesScanResultCache({
    this.storageKey = 'nsfw_detect.scan_results',
    SharedPreferencesAsync? prefs,
    this.capacity = 5000,
  }) : _prefs = prefs ?? SharedPreferencesAsync();

  /// Names the cache file (and the `shared_preferences` key on the web).
  final String storageKey;

  /// Max entries; the least recently used are evicted beyond it.
  final int capacity;
  final SharedPreferencesAsync _prefs;

  static final _stores = <String, _PersistentStore>{};

  Future<_PersistentStore> get _store async {
    final s = _stores.putIfAbsent(
      storageKey,
      () => _PersistentStore(storageKey, _prefs, capacity),
    );
    await s.ready;
    return s;
  }

  @override
  Future<ScanResult?> get(String key, String modelId) async {
    final e = (await _store).entries;
    final k = _entryKey(key, modelId);
    final raw = e.remove(k);
    if (raw == null) return null;
    e[k] = raw; // refresh recency (persisted with the next write)
    return ScanResult.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  @override
  Future<void> put(String key, String modelId, ScanResult result) async {
    final s = await _store;
    final k = _entryKey(key, modelId);
    s.entries
      ..remove(k)
      ..[k] = jsonEncode(result.toJson());
    s.evict();
    s.changed();
  }

  @override
  Future<void> remove(String key, {String? modelId}) async {
    final s = await _store;
    if (modelId != null) {
      s.entries.remove(_entryKey(key, modelId));
    } else {
      s.entries.removeWhere((k, _) => k.endsWith('\u0000$key'));
    }
    s.changed();
  }

  @override
  Future<void> clear() async {
    final s = await _store;
    s.entries.clear();
    s.changed();
  }
}

/// Backing store of [SharedPreferencesScanResultCache]. Entries stay encoded
/// (one JSON string per result), so a write only joins strings. On disk:
/// one `<json-encoded key>\t<result json>` line per entry, oldest first.
class _PersistentStore {
  _PersistentStore(this.storageKey, this.prefs, this.capacity);

  final String storageKey;
  final SharedPreferencesAsync prefs;
  final int capacity;
  final entries = <String, String>{}; // insertion-ordered → LRU
  bool _useFile = true;
  Timer? _timer;
  Future<void> _writing = Future.value();

  // Corrupt or unreadable data just means an empty (or partial) cache.
  late final Future<void> ready = _load().catchError((Object _) {});

  String get _fileName =>
      '${storageKey.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')}.cache';

  Future<void> _load() async {
    String? raw;
    try {
      raw = await readSupportFile(_fileName);
    } catch (_) {
      _useFile = false; // no filesystem (web, unit tests) → prefs
    }
    if (raw != null) {
      _decode(raw);
      return;
    }
    raw = await prefs.getString(storageKey);
    if (raw == null) return;
    _decode(raw);
    if (_useFile) {
      // One-time migration out of UserDefaults / SharedPreferences.
      await writeSupportFile(_fileName, _encode());
      await prefs.remove(storageKey);
    }
  }

  void _decode(String raw) {
    if (raw.startsWith('{')) {
      // Legacy (≤ 2.9.0): a single JSON map.
      (jsonDecode(raw) as Map<String, dynamic>)
          .forEach((k, v) => entries[k] = jsonEncode(v));
    } else {
      for (final line in const LineSplitter().convert(raw)) {
        final tab = line.indexOf('\t');
        if (tab > 0) {
          entries[jsonDecode(line.substring(0, tab)) as String] =
              line.substring(tab + 1);
        }
      }
    }
    evict();
  }

  String _encode() =>
      entries.entries.map((e) => '${jsonEncode(e.key)}\t${e.value}').join('\n');

  void evict() {
    while (entries.length > capacity) {
      entries.remove(entries.keys.first);
    }
  }

  /// Schedules a write; changes within the next second share it.
  void changed() => _timer ??= Timer(const Duration(seconds: 1), _flush);

  void _flush() {
    _timer = null;
    final data = entries.isEmpty ? null : _encode();
    _writing = _writing.then((_) {
      if (_useFile) return writeSupportFile(_fileName, data);
      return data == null
          ? prefs.remove(storageKey)
          : prefs.setString(storageKey, data);
    }).catchError((Object _) {});
  }
}
