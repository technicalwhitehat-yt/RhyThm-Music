import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:rhythm_music/models/media_Item_builder.dart';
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

  group('SmartAudioCacheManager 2-tier pin eviction, stats & selective clear', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('rhythm_smart_mgr_test_');
      Hive.init(tempDir.path);
      await Hive.openBox('AppPrefs');
      await Hive.openBox('LIBFAV');
      await Hive.box('AppPrefs').put('maxCacheSizeMb', 1); // 1 MB cap for test
      await SmartAudioCacheManager().init(
        overrideBaseDir: tempDir,
        forceReinit: true,
      );
    });

    tearDown(() async {
      await Hive.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<String> createDummyAudio(String songId, int bytesLen) async {
      final path = '${SmartAudioCacheManager().cacheDirectory.path}/$songId.m4a';
      await File(path).writeAsBytes(Uint8List(bytesLen), flush: true);
      return path;
    }

    test('Evicts unpinned first, soft-pinned (3+ plays) second, and keeps Favorites last', () async {
      const chunkLen = 450 * 1024; // 450 KB each -> 3 songs = 1350 KB > 1 MB
      final unpinnedPath = await createDummyAudio('unpinned_1', chunkLen);
      final frequentPath = await createDummyAudio('frequent_3x', chunkLen);
      final favPath = await createDummyAudio('favorite_song', chunkLen);

      await SmartAudioCacheManager().recordSongPlay('frequent_3x');
      await SmartAudioCacheManager().recordSongPlay('frequent_3x');
      await SmartAudioCacheManager().recordSongPlay('frequent_3x');
      await Hive.box('LIBFAV').put('favorite_song', {'id': 'favorite_song'});

      await SmartAudioCacheManager().registerCachedFile(
        songId: 'unpinned_1',
        filePath: unpinnedPath,
        sizeBytes: chunkLen,
        isFavorite: false,
      );
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'frequent_3x',
        filePath: frequentPath,
        sizeBytes: chunkLen,
        isFavorite: false,
      );
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'favorite_song',
        filePath: favPath,
        sizeBytes: chunkLen,
        isFavorite: true,
      );

      await SmartAudioCacheManager().runEvictionPolicy();

      // Still > 1 MB with 3 songs (1350 KB). Tier 1 evicts unpinned (drops to 900 KB <= 1 MB),
      // so both 3+ plays and favorite stay cached.
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('unpinned_1'), isFalse);
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('frequent_3x'), isTrue);
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('favorite_song'), isTrue);

      // Now add another 450 KB favorite so soft-pinned frequent_3x must be evicted in Tier 2
      final fav2Path = await createDummyAudio('favorite_song_2', chunkLen);
      await Hive.box('LIBFAV').put('favorite_song_2', {'id': 'favorite_song_2'});
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'favorite_song_2',
        filePath: fav2Path,
        sizeBytes: chunkLen,
        isFavorite: true,
      );
      await SmartAudioCacheManager().runEvictionPolicy();

      expect(SmartAudioCacheManager().isSongLocallyCachedSync('frequent_3x'), isFalse);
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('favorite_song'), isTrue);
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('favorite_song_2'), isTrue);
    });

    test('clearUnpinnedCache removes unpinned tracks only and getCacheStats reflects accurate counts', () async {
      await Hive.box('AppPrefs').put('maxCacheSizeMb', 100);
      const sizeBytes = 4096;
      final unpinnedPath = await createDummyAudio('temp_oneoff', sizeBytes);
      final pinnedPath = await createDummyAudio('fav_keep', sizeBytes);
      await Hive.box('LIBFAV').put('fav_keep', {'id': 'fav_keep'});

      await SmartAudioCacheManager().registerCachedFile(
        songId: 'temp_oneoff',
        filePath: unpinnedPath,
        sizeBytes: sizeBytes,
        isFavorite: false,
      );
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'fav_keep',
        filePath: pinnedPath,
        sizeBytes: sizeBytes,
        isFavorite: true,
      );

      final beforeStats = await SmartAudioCacheManager().getCacheStats();
      expect(beforeStats.totalSongs, equals(2));
      expect(beforeStats.pinnedSongs, equals(1));
      expect(beforeStats.usedBytes, equals(sizeBytes * 2));

      final freedBytes = await SmartAudioCacheManager().clearUnpinnedCache();
      expect(freedBytes, equals(sizeBytes));
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('temp_oneoff'), isFalse);
      expect(SmartAudioCacheManager().isSongLocallyCachedSync('fav_keep'), isTrue);

      final afterStats = await SmartAudioCacheManager().getCacheStats();
      expect(afterStats.totalSongs, equals(1));
      expect(afterStats.pinnedSongs, equals(1));
    });
  });

  group('End-to-end HTTP stream -> SmartAudioCache -> SongsCache DB -> Offline playback', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('rhythm_e2e_cache_test_');
      Hive.init(tempDir.path);
      await Hive.openBox('AppPrefs');
      await Hive.openBox('LIBFAV');
      await Hive.openBox('SongsCache');
      await Hive.box('AppPrefs').put('cacheSongs', true);
      await Hive.box('AppPrefs').put('maxCacheSizeMb', 500);
      await SmartAudioCacheManager().init(
        overrideBaseDir: tempDir,
        forceReinit: true,
      );
    });

    tearDown(() async {
      SmartAudioCacheManager.onCacheRegistered = null;
      await Hive.close();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('Streams from upstream HTTP range server, caches to disk, syncs valid SongsCache MediaItem, and survives true offline', () async {
      const totalBytes = 600 * 1024; // 600 KB across multiple 256 KB chunks
      final expectedBytes = Uint8List.fromList(
        List<int>.generate(totalBytes, (i) => (i * 17 + 5) & 0xFF),
      );

      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((HttpRequest req) async {
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        int start = 0;
        int end = totalBytes - 1;
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final parts = rangeHeader.substring(6).split('-');
          start = int.tryParse(parts[0]) ?? 0;
          if (parts.length > 1 && parts[1].isNotEmpty) {
            end = (int.tryParse(parts[1]) ?? (totalBytes - 1)).clamp(0, totalBytes - 1);
          }
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalBytes');
        } else {
          req.response.statusCode = HttpStatus.ok;
        }
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.contentLength = end - start + 1;
        req.response.add(expectedBytes.sublist(start, end + 1));
        await req.response.close();
      });

      const songId = 'e2e_cached_song_1';
      final upstreamUrl =
          'http://127.0.0.1:${upstream.port}/audio?expire=${(DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600}';

      await StreamProxy.ensureStarted();
      final proxyUrl = StreamProxy.getProxyUrl(
        songId: songId,
        originalUrl: upstreamUrl,
        totalSize: totalBytes,
        mimeType: 'audio/mp4',
        title: 'KGF Test Track',
        artist: 'Ravi Basrur',
      );

      // 1. Player streams opening range via StreamProxy
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(proxyUrl));
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-131071');
        final res = await req.close();
        final streamedFirstPart = await res.fold<List<int>>([], (acc, d) => acc..addAll(d));
        expect(streamedFirstPart, equals(expectedBytes.sublist(0, 131072)));
      } finally {
        client.close(force: true);
      }

      // 2. Background tail completion finishes remaining ranges -> finalizes onto disk
      String? callbackSongId;
      SmartAudioCacheManager.onCacheRegistered = (id) => callbackSongId = id;
      await SmartAudioCacheManager().completeCurrentSongCache(
        songId: songId,
        audioUrl: upstreamUrl,
        totalSize: totalBytes,
        mimeType: 'audio/mp4',
        title: 'KGF Test Track',
        artist: 'Ravi Basrur',
      );

      // 3. Shut down mock upstream server completely to simulate 100% OFFLINE device
      await upstream.close(force: true);

      // 4. Verify disk file exists, byte-for-byte matches, and SongsCache parses via MediaItemBuilder
      final cachedPath = await SmartAudioCacheManager().getCachedAudioPath(songId);
      expect(cachedPath, isNotNull);
      expect(SmartAudioCacheManager().isSongLocallyCachedSync(songId), isTrue);
      expect(callbackSongId, equals(songId));
      expect(await File(cachedPath!).readAsBytes(), equals(expectedBytes));

      final songsCacheEntry = Hive.box('SongsCache').get(songId);
      expect(songsCacheEntry, isA<Map>());
      final mediaItem = MediaItemBuilder.fromJson(songsCacheEntry);
      expect(mediaItem.id, equals(songId));
      expect(mediaItem.title, equals('KGF Test Track'));
      expect(mediaItem.artist, equals('Ravi Basrur'));
      expect(mediaItem.extras?['url'], equals('file://$cachedPath'));

      // 5. Verify repairSongsCacheFromMetadata recovers malformed/deleted SongsCache rows
      await Hive.box('SongsCache').put(songId, {'id': songId, 'title': 'Broken Row'});
      final repaired = await SmartAudioCacheManager().repairSongsCacheFromMetadata();
      expect(repaired, equals(1));
      final repairedItem = MediaItemBuilder.fromJson(Hive.box('SongsCache').get(songId));
      expect(repairedItem.id, equals(songId));
      expect(repairedItem.title, equals('KGF Test Track'));
    });

    test('Caches song thumbnail locally and returns prioritized offline auto-queue excluding current track', () async {
      final imgBytes = Uint8List.fromList(List<int>.generate(256, (i) => i & 0xFF));
      final thumbServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      thumbServer.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.contentLength = imgBytes.length;
        req.response.add(imgBytes);
        await req.response.close();
      });

      try {
        final savedThumbPath = await SmartAudioCacheManager().cacheThumbnailLocally(
          'thumb_song_1',
          candidateUrls: ['http://127.0.0.1:${thumbServer.port}/cover.png'],
        );
        expect(savedThumbPath, isNotNull);
        expect(await File(savedThumbPath!).exists(), isTrue);
        expect(await File(savedThumbPath).readAsBytes(), equals(imgBytes));
      } finally {
        await thumbServer.close(force: true);
      }

      // Seed 2 cached songs and verify getOfflinePlayableSongs excludes anchor and prioritizes Favorite
      final f1 = File('${SmartAudioCacheManager().cacheDirectory.path}/song_anchor.m4a');
      final f2 = File('${SmartAudioCacheManager().cacheDirectory.path}/song_reg.m4a');
      final f3 = File('${SmartAudioCacheManager().cacheDirectory.path}/song_fav.m4a');
      await f1.writeAsBytes(Uint8List(2048), flush: true);
      await f2.writeAsBytes(Uint8List(2048), flush: true);
      await f3.writeAsBytes(Uint8List(2048), flush: true);

      await Hive.box('LIBFAV').put('song_fav', {'videoId': 'song_fav'});
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'song_anchor',
        filePath: f1.path,
        sizeBytes: 2048,
        title: 'Anchor',
      );
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'song_reg',
        filePath: f2.path,
        sizeBytes: 2048,
        title: 'Regular',
      );
      await SmartAudioCacheManager().registerCachedFile(
        songId: 'song_fav',
        filePath: f3.path,
        sizeBytes: 2048,
        title: 'Fav',
        isFavorite: true,
      );

      final autoQueue = SmartAudioCacheManager().getOfflinePlayableSongs(
        excludeSongId: 'song_anchor',
      );
      expect(autoQueue.map((e) => e.id).toList(), equals(['song_fav', 'song_reg']));
    });
  });
}
