import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nsfw_detect/nsfw_detect.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
// ignore: implementation_imports
import 'package:nsfw_detect/src/platform/nsfw_platform_interface.dart';

import '_fakes/fake_nsfw_detector.dart';

int _count(FakeNsfwPlatform f, String method) =>
    f.calls.where((c) => c.method == method).length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ScanResultCache.hashBytes', () {
    // Reference vectors for 64-bit FNV-1a.
    test('matches FNV-1a 64 reference values', () {
      String h(String s) =>
          ScanResultCache.hashBytes(Uint8List.fromList(utf8.encode(s)));
      expect(h(''), 'cbf29ce484222325');
      expect(h('a'), 'af63dc4c8601ec8c');
      expect(h('foobar'), '85944171f73967e8');
    });
  });

  group('one-shot result cache', () {
    late FakeNsfwPlatform fake;

    setUp(() {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      fake = FakeNsfwPlatform();
      NsfwPlatformInterface.instance = fake;
    });

    tearDown(() => NsfwDetector.instance.useResultCache(null));

    test('no cache installed → every call hits the platform', () async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      await NsfwDetector.instance.scanBytes(bytes);
      await NsfwDetector.instance.scanBytes(bytes);
      expect(_count(fake, 'scanImageBytes'), 2);
    });

    test('same bytes are scanned once, second result is fromCache', () async {
      NsfwDetector.instance.useResultCache(InMemoryScanResultCache());
      final bytes = Uint8List.fromList([1, 2, 3]);
      final first = await NsfwDetector.instance.scanBytes(bytes);
      final second = await NsfwDetector.instance.scanBytes(bytes);
      expect(_count(fake, 'scanImageBytes'), 1);
      expect(first.fromCache, false);
      expect(second.fromCache, true);
      // Different model → separate entry.
      await NsfwDetector.instance.scanBytes(bytes, modelId: 'nudenet');
      expect(_count(fake, 'scanImageBytes'), 2);
    });

    test('cacheKey lets callers look up before fetching', () async {
      NsfwDetector.instance.useResultCache(InMemoryScanResultCache());
      expect(await NsfwDetector.instance.cachedScan('photo-1'), isNull);
      await NsfwDetector.instance
          .scanBytes(Uint8List.fromList([9]), cacheKey: 'photo-1');
      final hit = await NsfwDetector.instance.cachedScan('photo-1');
      expect(hit, isNotNull);
      expect(hit!.fromCache, true);
    });

    test('files are keyed by path + mtime, edits rescan', () async {
      NsfwDetector.instance.useResultCache(InMemoryScanResultCache());
      final dir = await Directory.systemTemp.createTemp('nsfw_cache');
      final file = File('${dir.path}/a.jpg')..writeAsBytesSync([1]);
      await NsfwDetector.instance.scanFile(file.path);
      await NsfwDetector.instance.scanFile(file.path);
      expect(_count(fake, 'scanFilePath'), 1);
      file
        ..writeAsBytesSync([1, 2])
        ..setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));
      await NsfwDetector.instance.scanFile(file.path);
      expect(_count(fake, 'scanFilePath'), 2);
      await dir.delete(recursive: true);
    });

    test('scanFile forwards video sampling from configuration', () async {
      await NsfwDetector.instance.scanFile(
        '/tmp/clip.mp4',
        configuration: const ScanConfiguration(
          maxVideoFrames: 12,
          videoFrameInterval: 1.0,
        ),
      );
      final call = fake.calls.firstWhere((c) => c.method == 'scanFilePath');
      expect(call.args['maxVideoFrames'], 12);
      expect(call.args['videoFrameInterval'], 1.0);
    });

    test('SharedPreferences cache survives a fresh instance', () async {
      NsfwDetector.instance.useResultCache(SharedPreferencesScanResultCache());
      final bytes = Uint8List.fromList([4, 5, 6]);
      await NsfwDetector.instance.scanBytes(bytes);
      NsfwDetector.instance.useResultCache(SharedPreferencesScanResultCache());
      final again = await NsfwDetector.instance.scanBytes(bytes);
      expect(_count(fake, 'scanImageBytes'), 1);
      expect(again.fromCache, true);
    });

    test('frameTimeMs round-trips through JSON', () {
      final r = ScanResult.fromMap(const {
        'localId': 'v',
        'mediaType': 'video',
        'status': 'completed',
        'labels': [],
        'frameTimeMs': 4200,
      });
      expect(ScanResult.fromJson(r.toJson()).frameTimeMs, 4200);
    });
  });
}
