/// Native (`dart:io`) implementation of the [io_compat] shim. Used on every
/// platform except the web.
library;

import 'dart:io' as io;
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:path_provider/path_provider.dart';

export 'dart:io' show File, HttpException;

/// Size + modification time of the file at [path], used as a cache
/// fingerprint so an edited file is rescanned. `null` when it can't be read.
Future<String?> fileFingerprint(String path) async {
  try {
    final stat = await io.File(path).stat();
    if (stat.type == io.FileSystemEntityType.notFound) return null;
    return '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
  } catch (_) {
    return null;
  }
}

/// Fetches [url] and returns the response body. Throws [io.HttpException] on a
/// non-2xx status, [StateError] when the body exceeds [maxBytes], and
/// `TimeoutException` when [timeout] elapses.
Future<Uint8List> httpGetBytes(
  Uri url, {
  Map<String, String>? headers,
  required Duration timeout,
  required int maxBytes,
}) async {
  final client = io.HttpClient()..connectionTimeout = timeout;
  try {
    final request = await client.getUrl(url).timeout(timeout);
    headers?.forEach((key, value) => request.headers.add(key, value));
    final response = await request.close().timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw io.HttpException(
        'HTTP ${response.statusCode} fetching $url',
        uri: url,
      );
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(timeout)) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        throw StateError(
          'Remote payload exceeds $maxBytes bytes for $url — aborting',
        );
      }
    }
    return builder.takeBytes();
  } finally {
    client.close(force: true);
  }
}

/// An [ImageProvider] backed by an on-disk file path.
ImageProvider fileImageProvider(String path) => FileImage(io.File(path));

/// `<app support>/nsfw_detect/<name>` — plugin-private storage that is not
/// loaded at app launch (unlike `UserDefaults` / `SharedPreferences`).
Future<io.File> _supportFile(String name) async {
  final dir = io.Directory(
    '${(await getApplicationSupportDirectory()).path}/nsfw_detect',
  );
  await dir.create(recursive: true);
  return io.File('${dir.path}/$name');
}

/// Contents of the support file [name], `null` when it doesn't exist.
/// Throws when there is no support directory (e.g. in unit tests).
Future<String?> readSupportFile(String name) async {
  final f = await _supportFile(name);
  return await f.exists() ? f.readAsString() : null;
}

/// Atomically replaces the support file [name]; `null` deletes it.
Future<void> writeSupportFile(String name, String? data) async {
  final f = await _supportFile(name);
  if (data == null) {
    if (await f.exists()) await f.delete();
    return;
  }
  final tmp = io.File('${f.path}.tmp');
  await tmp.writeAsString(data, flush: true);
  await tmp.rename(f.path);
}
