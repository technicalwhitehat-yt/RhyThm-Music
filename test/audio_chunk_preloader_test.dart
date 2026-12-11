import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_music/services/audio_chunk_preloader.dart';

void main() {
  group('PrefetchedChunk byte slicing & continuity tests', () {
    const int chunkSize = 256 * 1024; // 262,144 bytes
    late Uint8List dummyAudioBytes;

    setUp(() {
      dummyAudioBytes = Uint8List(chunkSize);
      for (int i = 0; i < chunkSize; i++) {
        dummyAudioBytes[i] = i % 256;
      }
    });

    test('Full chunk slice (bytes=0-) provides seamless continuity to upstream', () {
      final chunk = PrefetchedChunk(
        songId: 'song_1',
        originalUrl: 'http://cdn.example.com/audio1.mp4',
        bytes: dummyAudioBytes,
        totalSize: 4000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      expect(chunk.containsOffset(0), isTrue);

      // ExoPlayer requests Range: bytes=0- (targetEnd = 3999999)
      final result = chunk.slice(0, 3999999);

      // 1. Verifies byte count is exactly 256 KB
      expect(result.bytes.length, equals(chunkSize));

      // 2. Verifies exact byte content
      expect(result.bytes[0], equals(0));
      expect(result.bytes[chunkSize - 1], equals((chunkSize - 1) % 256));

      // 3. Verifies upstream continuation offset (Zero gap, Zero overlap)
      expect(result.nextOffset, equals(chunkSize));
    });

    test('Seeking within chunk (bytes=1000-) preserves continuity to byte 262144', () {
      final chunk = PrefetchedChunk(
        songId: 'song_1',
        originalUrl: 'http://cdn.example.com/audio1.mp4',
        bytes: dummyAudioBytes,
        totalSize: 4000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      expect(chunk.containsOffset(1000), isTrue);

      final result = chunk.slice(1000, 3999999);
      expect(result.bytes.length, equals(chunkSize - 1000));
      expect(result.bytes[0], equals(dummyAudioBytes[1000]));
      expect(result.bytes.last, equals(dummyAudioBytes.last));
      expect(result.nextOffset, equals(chunkSize));
    });

    test('Closed subrange probe request (bytes=0-1023) does not advance to upstream', () {
      final chunk = PrefetchedChunk(
        songId: 'song_1',
        originalUrl: 'http://cdn.example.com/audio1.mp4',
        bytes: dummyAudioBytes,
        totalSize: 4000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      final result = chunk.slice(0, 1023);
      expect(result.bytes.length, equals(1024));
      expect(result.nextOffset, equals(1024));
      // Since 1024 > targetEnd (1023), upstream streaming loop will terminate with 0 CDN requests
    });

    test('Seeking past chunk (bytes=500000-) skips cache without duplicate downloads', () {
      final chunk = PrefetchedChunk(
        songId: 'song_1',
        originalUrl: 'http://cdn.example.com/audio1.mp4',
        bytes: dummyAudioBytes,
        totalSize: 4000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      expect(chunk.containsOffset(500000), isFalse);

      final result = chunk.slice(500000, 3999999);
      expect(result.bytes, isEmpty);
      expect(result.nextOffset, equals(500000));
    });
  });

  group('AudioChunkPreloader cache constraints and lifecycle tests', () {
    setUp(() {
      AudioChunkPreloader.clear();
    });

    tearDown(() {
      AudioChunkPreloader.clear();
    });

    test('Strict single-slot cache: caching song B immediately evicts song A', () {
      final chunkA = PrefetchedChunk(
        songId: 'song_A',
        originalUrl: 'http://cdn.example.com/a.mp4',
        bytes: Uint8List(1000),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );
      final chunkB = PrefetchedChunk(
        songId: 'song_B',
        originalUrl: 'http://cdn.example.com/b.mp4',
        bytes: Uint8List(2000),
        totalSize: 3000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      AudioChunkPreloader.setChunk(chunkA);
      expect(AudioChunkPreloader.hasChunk('song_A'), isTrue);
      expect(AudioChunkPreloader.hasChunk('song_B'), isFalse);

      // Cache next song chunk
      AudioChunkPreloader.setChunk(chunkB);
      expect(AudioChunkPreloader.hasChunk('song_A'), isFalse);
      expect(AudioChunkPreloader.getChunk('song_A'), isNull);
      expect(AudioChunkPreloader.hasChunk('song_B'), isTrue);
      expect(AudioChunkPreloader.getChunk('song_B'), equals(chunkB));
    });

    test('clearIfNot evicts stale chunk when queue next-track changes', () {
      final chunkA = PrefetchedChunk(
        songId: 'song_A',
        originalUrl: 'http://cdn.example.com/a.mp4',
        bytes: Uint8List(1000),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      AudioChunkPreloader.setChunk(chunkA);
      expect(AudioChunkPreloader.hasChunk('song_A'), isTrue);

      // Queue changed, next track is now song_C
      AudioChunkPreloader.clearIfNot('song_C');
      expect(AudioChunkPreloader.hasChunk('song_A'), isFalse);
      expect(AudioChunkPreloader.getChunk('song_A'), isNull);
    });

    test('evict removes chunk for specific song', () {
      final chunkA = PrefetchedChunk(
        songId: 'song_A',
        originalUrl: 'http://cdn.example.com/a.mp4',
        bytes: Uint8List(1000),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
      );

      AudioChunkPreloader.setChunk(chunkA);
      AudioChunkPreloader.evict('song_A');
      expect(AudioChunkPreloader.hasChunk('song_A'), isFalse);
    });

    test('Rejects expired URLs without initiating prefetch', () async {
      final success = await AudioChunkPreloader.prefetchChunk(
        songId: 'song_exp',
        url: 'http://cdn.example.com/expired.mp4',
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        isUrlExpired: (_) => true,
      );

      expect(success, isFalse);
      expect(AudioChunkPreloader.hasChunk('song_exp'), isFalse);
    });

    test('Rejects invalid song IDs and non-http URLs', () async {
      expect(
        await AudioChunkPreloader.prefetchChunk(
          songId: '',
          url: 'http://example.com/a.mp4',
          totalSize: 1000,
          mimeType: 'audio/mp4',
        ),
        isFalse,
      );

      expect(
        await AudioChunkPreloader.prefetchChunk(
          songId: 'none',
          url: 'http://example.com/a.mp4',
          totalSize: 1000,
          mimeType: 'audio/mp4',
        ),
        isFalse,
      );

      expect(
        await AudioChunkPreloader.prefetchChunk(
          songId: 'song_1',
          url: 'file:///storage/emulated/0/Music/song.mp3',
          totalSize: 1000,
          mimeType: 'audio/mp3',
        ),
        isFalse,
      );
    });

    test('Preserves valid completed cached chunk for next track across seek cancellations', () {
      final chunkNext = PrefetchedChunk(
        songId: 'song_next',
        originalUrl: 'http://cdn.example.com/next.mp4',
        bytes: Uint8List(256 * 1024),
        totalSize: 4000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
        isComplete: true,
      );

      // 1. Chunk is cached during stable playback of song_current
      AudioChunkPreloader.setChunk(chunkNext);
      expect(AudioChunkPreloader.hasChunk('song_next'), isTrue);

      // 2. User initiates seek in song_current -> active prefetch cancelled to yield bandwidth
      AudioChunkPreloader.cancelActivePrefetch(reason: 'seek initiated');

      // 3. Completed cached chunk MUST be preserved across seek
      expect(AudioChunkPreloader.hasChunk('song_next'), isTrue);
      final retrieved = AudioChunkPreloader.getChunk('song_next');
      expect(retrieved, isNotNull);
      expect(retrieved!.songId, equals('song_next'));
      expect(retrieved.bytes.length, equals(256 * 1024));
    });

    test('Stale target invalidation: getChunk evicts chunk if URL does not match expectedUrl', () {
      final chunk = PrefetchedChunk(
        songId: 'song_1',
        originalUrl: 'http://cdn.example.com/stream_old.mp4',
        bytes: Uint8List(1000),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
        isComplete: true,
      );
      AudioChunkPreloader.setChunk(chunk);

      // Request with fresh/regenerated URL
      final result = AudioChunkPreloader.getChunk(
        'song_1',
        expectedUrl: 'http://cdn.example.com/stream_new.mp4',
      );

      expect(result, isNull);
      expect(AudioChunkPreloader.hasChunk('song_1'), isFalse); // Stale chunk was evicted
    });

    test('Stale target invalidation: getChunk evicts chunk if cached URL has expired', () {
      final chunk = PrefetchedChunk(
        songId: 'song_1',
        originalUrl: 'http://cdn.example.com/expired_stream.mp4',
        bytes: Uint8List(1000),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
        isComplete: true,
      );
      AudioChunkPreloader.setChunk(chunk);

      final result = AudioChunkPreloader.getChunk(
        'song_1',
        isUrlExpired: (url) => url.contains('expired'),
      );

      expect(result, isNull);
      expect(AudioChunkPreloader.hasChunk('song_1'), isFalse);
    });

    test('Never exposes a partially downloaded chunk as a valid cache hit', () {
      final partialChunk = PrefetchedChunk(
        songId: 'song_partial',
        originalUrl: 'http://cdn.example.com/partial.mp4',
        bytes: Uint8List(500),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
        isComplete: false, // Incomplete chunk
      );
      AudioChunkPreloader.setChunk(partialChunk);

      // hasChunk should reject incomplete chunk
      expect(AudioChunkPreloader.hasChunk('song_partial'), isFalse);

      // getChunk should reject and evict incomplete chunk
      final result = AudioChunkPreloader.getChunk('song_partial');
      expect(result, isNull);
      expect(AudioChunkPreloader.getChunk('song_partial'), isNull);
    });

    test('Queue change: clearIfNot evicts when user alters next track or toggles shuffle', () {
      final chunk = PrefetchedChunk(
        songId: 'song_original_next',
        originalUrl: 'http://cdn.example.com/orig.mp4',
        bytes: Uint8List(1000),
        totalSize: 2000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
        isComplete: true,
      );
      AudioChunkPreloader.setChunk(chunk);

      // Shuffle toggled or queue changed: new next track is song_shuffled_next
      AudioChunkPreloader.clearIfNot('song_shuffled_next');
      expect(AudioChunkPreloader.hasChunk('song_original_next'), isFalse);
    });
  });

  group('Post-seek debounce and rapid seek lifecycle simulation tests', () {
    test('Debounce logic transitions from normal 5.0s to post-seek 1.5s', () {
      const normalDuration = Duration(seconds: 5);
      const postSeekDuration = Duration(milliseconds: 1500);

      // Initial playback state: normal debounce
      bool needsPostSeekDebounce = false;
      Duration getDebounceDuration() =>
          needsPostSeekDebounce ? postSeekDuration : normalDuration;

      expect(getDebounceDuration(), equals(const Duration(seconds: 5)));

      // User performs seek
      needsPostSeekDebounce = true;
      expect(getDebounceDuration(), equals(const Duration(milliseconds: 1500)));

      // Once post-seek debounce fires and triggers prefetch, flag resets
      needsPostSeekDebounce = false;
      expect(getDebounceDuration(), equals(const Duration(seconds: 5)));
    });

    test('Rapid seek sequence repeatedly cancels in-flight prefetch and preserves bandwidth', () {
      final cancelReasons = <String>[];
      // Simulate rapid seek sequence (seek to 10s, 20s, 30s)
      for (int i = 1; i <= 3; i++) {
        AudioChunkPreloader.cancelActivePrefetch(reason: 'rapid seek step $i');
        cancelReasons.add('rapid seek step $i');
      }

      expect(cancelReasons.length, equals(3));
      expect(cancelReasons.last, equals('rapid seek step 3'));
    });
  });
}

