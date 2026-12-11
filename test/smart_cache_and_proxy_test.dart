import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_music/services/audio_chunk_preloader.dart';
import 'package:rhythm_music/services/smart_audio_cache_manager.dart';
import 'package:rhythm_music/services/stream_proxy.dart';
import 'package:rhythm_music/services/stream_service.dart';

void main() {
  group('SongChunkCache Flow-style span caching & completion tests', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('rhythm_chunk_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('Batches stream bytes, preserves partial chunks, reads back cleanly, and merges on completion', () async {
      final chunkDir = Directory('${tempDir.path}/chunks/song_abc');
      final finalPath = '${tempDir.path}/song_abc.m4a';
      const totalSize = 4096;

      final cache = SongChunkCache(
        songId: 'song_abc',
        chunkDir: chunkDir,
        ext: 'm4a',
        totalSize: totalSize,
      );

      final firstHalf = Uint8List.fromList(List.generate(2048, (i) => i % 251));
      final secondHalf = Uint8List.fromList(List.generate(2048, (i) => (i + 7) % 251));

      // Queue first half (sub-128KB stays in RAM batch until flush)
      cache.queueStreamBytes(0, firstHalf);
      await cache.flushPending();

      expect(cache.hasStartChunk(), isTrue);
      expect(cache.isComplete(), isFalse);
      expect(cache.nextMissingRange(4096), equals((2048, 4095)));

      // Read back cached slice from span file on disk
      final readBack = await cache.readCachedRange(512, 1023);
      expect(readBack, isNotNull);
      expect(readBack!.length, equals(512));
      expect(readBack, equals(firstHalf.sublist(512, 1024)));

      // Simulate reopening cache on next play (re-reads existing span files)
      final reopenedCache = SongChunkCache(
        songId: 'song_abc',
        chunkDir: chunkDir,
        ext: 'm4a',
        totalSize: totalSize,
      );
      await reopenedCache.loadExistingSpans();
      expect(reopenedCache.hasStartChunk(), isTrue);
      expect(reopenedCache.nextMissingRange(4096), equals((2048, 4095)));

      // Write second chunk & finalize merge into single .m4a file
      await reopenedCache.writeChunkNow(2048, secondHalf);
      expect(reopenedCache.isComplete(), isTrue);
      expect(reopenedCache.nextMissingRange(4096), isNull);

      final committed = await reopenedCache.finalizeToTarget(finalPath);
      expect(committed, isNotNull);
      expect(await committed!.exists(), isTrue);
      expect(await chunkDir.exists(), isFalse);

      final allBytes = await committed.readAsBytes();
      expect(allBytes.length, equals(totalSize));
      expect(allBytes.sublist(0, 2048), equals(firstHalf));
      expect(allBytes.sublist(2048, 4096), equals(secondHalf));
    });

    test('Out-of-order seek chunk + prefix gap fills and merges cleanly', () async {
      final chunkDir = Directory('${tempDir.path}/chunks/song_seek');
      const totalSize = 3000;

      final cache = SongChunkCache(
        songId: 'song_seek',
        chunkDir: chunkDir,
        ext: 'm4a',
        totalSize: totalSize,
      );

      await cache.writeChunkNow(2000, Uint8List(1000));
      expect(cache.nextMissingRange(1500), equals((0, 1499)));

      await cache.writeChunkNow(0, Uint8List(1500));
      expect(cache.nextMissingRange(1500), equals((1500, 1999)));

      await cache.writeChunkNow(1500, Uint8List(500));
      expect(cache.isComplete(), isTrue);
    });
  });

  group('StreamProvider reliability priority tests', () {
    test('highestQualityAudio prefers unthrottled itag 18 over 1MB-walled 140/251 and falls back to 140', () {
      final providerWithTag18 = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: [
          Audio(
            itag: 18,
            audioCodec: Codec.mp4a,
            bitrate: 128000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/tag18?ratebypass=yes',
            size: 12000000,
          ),
          Audio(
            itag: 140,
            audioCodec: Codec.mp4a,
            bitrate: 128000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/tag140',
            size: 3200000,
          ),
          Audio(
            itag: 251,
            audioCodec: Codec.opus,
            bitrate: 160000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/tag251',
            size: 3100000,
          ),
        ],
      );

      expect(providerWithTag18.highestQualityAudio?.itag, equals(18));

      final adaptiveOnlyProvider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: [
          Audio(
            itag: 140,
            audioCodec: Codec.mp4a,
            bitrate: 128000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/tag140',
            size: 3200000,
          ),
          Audio(
            itag: 251,
            audioCodec: Codec.opus,
            bitrate: 160000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/tag251',
            size: 3100000,
          ),
        ],
      );

      expect(adaptiveOnlyProvider.highestQualityAudio?.itag, equals(140));
    });

    test('highestQualityAudio prefers lightweight audio-only itag 140/251 on unwalled VISIONOS/TVHTML5 clients', () {
      final visionProvider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: [
          Audio(
            itag: 18,
            audioCodec: Codec.mp4a,
            bitrate: 440000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/v18?c=VISIONOS&ratebypass=yes',
            size: 12000000,
          ),
          Audio(
            itag: 140,
            audioCodec: Codec.mp4a,
            bitrate: 128000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/v140?c=VISIONOS',
            size: 3200000,
          ),
          Audio(
            itag: 251,
            audioCodec: Codec.opus,
            bitrate: 150000,
            duration: 200000,
            loudnessDb: -4.0,
            url: 'https://example.com/v251?c=VISIONOS',
            size: 3100000,
          ),
        ],
      );

      expect(visionProvider.highestQualityAudio?.itag, equals(140));
    });
  });

  group('StreamProxy startup and AudioChunkPreloader offline handoff tests', () {
    setUp(() {
      AudioChunkPreloader.clear();
    });

    tearDown(() {
      AudioChunkPreloader.clear();
    });

    test('StreamProxy starts on loopback port and serves prefetched chunk cleanly', () async {
      await StreamProxy.ensureStarted();
      expect(StreamProxy.isRunning, isTrue);
      expect(StreamProxy.port, greaterThan(0));

      final futureExpire = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600;
      final testUrl = 'https://example.com/audio?expire=$futureExpire&c=ANDROID';
      final chunkBytes = Uint8List.fromList(List.generate(2048, (i) => i % 200));

      AudioChunkPreloader.setChunk(PrefetchedChunk(
        songId: 'proxy_test_1',
        originalUrl: testUrl,
        bytes: chunkBytes,
        totalSize: 2048,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      ));

      final proxyUrl = StreamProxy.getProxyUrl(
        songId: 'proxy_test_1',
        originalUrl: testUrl,
        totalSize: 2048,
        mimeType: 'audio/mp4',
        title: 'Test Track',
      );

      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(proxyUrl));
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-2047');
        final res = await req.close();
        expect(res.statusCode, equals(HttpStatus.partialContent));
        final received = await res.fold<List<int>>([], (acc, d) => acc..addAll(d));
        expect(received, equals(chunkBytes));
      } finally {
        client.close(force: true);
      }
    });
  });
}
