import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_music/services/playback_tracker.dart';

void main() {
  group('PlaybackTracker and PlaybackTrace unit tests', () {
    test('Records all 6 stages and calculates milestones correctly', () async {
      final logs = <String>[];
      traceLog = (msg) => logs.add(msg);

      final trace = PlaybackTracker.startTrace(
        songId: 'test_song_1',
        songTitle: 'Telemetry Test Song',
        trigger: 'Song Tap',
      );

      expect(trace.traceId, startsWith('tr_'));
      expect(trace.songId, equals('test_song_1'));
      expect(PlaybackTracker.activeTrace, equals(trace));
      expect(PlaybackTracker.getTraceForSong('test_song_1'), equals(trace));

      // Stage 1
      await Future.delayed(const Duration(milliseconds: 5));
      trace.markResolutionStart();
      expect(trace.tapToResolutionStartMs, isNotNull);
      expect(trace.tapToResolutionStartMs, greaterThanOrEqualTo(0));

      // Stage 2
      await Future.delayed(const Duration(milliseconds: 10));
      trace.markResolutionEnd(cacheHit: false, source: 'YouTube InnerTube API');
      expect(trace.streamResolutionMs, isNotNull);
      expect(trace.isCacheHit, isFalse);
      expect(trace.resolutionSource, equals('YouTube InnerTube API'));

      // Stage 3
      await Future.delayed(const Duration(milliseconds: 5));
      trace.markSetSourceStart();
      expect(trace.resolutionToSetSourceMs, isNotNull);

      // Stage 5 (CDN First-Byte arrives while player begins buffering)
      PlaybackTracker.recordCdnFirstByte('test_song_1', 120, 206);
      expect(trace.cdnFirstByteDurationMs, equals(120));
      expect(trace.cdnStatusCode, equals(206));

      // Stage 4
      await Future.delayed(const Duration(milliseconds: 15));
      trace.markSetSourceEnd();
      expect(trace.setAudioSourceMs, isNotNull);

      // Stage 6 (State transitions)
      await Future.delayed(const Duration(milliseconds: 10));
      PlaybackTracker.recordPlayerReady();
      expect(trace.playerReadyMs, isNotNull);

      await Future.delayed(const Duration(milliseconds: 5));
      PlaybackTracker.recordPlayerPlaying();
      expect(trace.playerPlayingMs, isNotNull);

      // Check log output
      expect(logs.any((l) => l.contains('[Stage 1]')), isTrue);
      expect(logs.any((l) => l.contains('[Stage 2]')), isTrue);
      expect(logs.any((l) => l.contains('[Stage 3]')), isTrue);
      expect(logs.any((l) => l.contains('[Stage 4]')), isTrue);
      expect(logs.any((l) => l.contains('[Stage 5]')), isTrue);
      expect(logs.any((l) => l.contains('PLAYBACK TIMING REPORT')), isTrue);
      expect(logs.any((l) => l.contains('Measurable Milestone: Player State READY + PLAYING confirmed')), isTrue);
    });

    test('Cache hit tracking correctly sets cache status and labels source', () async {
      final logs = <String>[];
      traceLog = (msg) => logs.add(msg);

      final trace = PlaybackTracker.startTrace(
        songId: 'test_song_2',
        songTitle: 'Cached Song',
        trigger: 'Playlist/Album Song Tap',
      );

      trace.markResolutionStart();
      trace.markResolutionEnd(cacheHit: true, source: 'SongsUrlCache (Hive)');
      trace.markSetSourceStart();
      trace.markSetSourceEnd();
      trace.markPlayerReady();
      trace.markPlayerPlaying();

      expect(trace.isCacheHit, isTrue);
      expect(trace.resolutionSource, equals('SongsUrlCache (Hive)'));
      expect(logs.any((l) => l.contains('[CACHE HIT]')), isTrue);
    });

    test('Local prefetch delivery and upstream CDN TTFB are tracked and reported separately', () async {
      final logs = <String>[];
      traceLog = (msg) => logs.add(msg);

      final trace = PlaybackTracker.startTrace(
        songId: 'test_song_3',
        songTitle: 'Prefetched Song',
        trigger: 'Next Track Auto-Play',
      );

      trace.markResolutionStart();
      trace.markResolutionEnd(cacheHit: true, source: 'SongsUrlCache (Hive)');
      trace.markSetSourceStart();

      // Local chunk delivered to ExoPlayer
      PlaybackTracker.recordLocalPrefetchHit(
        songId: 'test_song_3',
        durationMs: 3,
        byteCount: 262144,
      );

      // Upstream CDN TTFB for subsequent chunk
      PlaybackTracker.recordUpstreamCdnFirstByte(
        songId: 'test_song_3',
        durationMs: 380,
        statusCode: 206,
        offset: 262144,
      );

      trace.markSetSourceEnd();
      PlaybackTracker.recordPlayerReady();
      PlaybackTracker.recordPlayerPlaying();

      expect(trace.isLocalChunkHit, isTrue);
      expect(trace.localChunkDurationMs, equals(3));
      expect(trace.localChunkBytes, equals(262144));
      expect(trace.upstreamCdnFirstByteMs, equals(380));
      expect(trace.upstreamCdnOffset, equals(262144));
      expect(trace.cdnFirstByteDurationMs, isNull); // Ensures local delivery is NOT labeled as CDN First-Byte TTFB

      expect(logs.any((l) => l.contains('[Local Prefetch] Served 262144 bytes to player in 3ms')), isTrue);
      expect(logs.any((l) => l.contains('[Upstream CDN] First-Byte TTFB at offset 262144: 380ms')), isTrue);
      expect(logs.any((l) => l.contains('PREFETCH HIT (262144 bytes in 3ms)')), isTrue);
      expect(logs.any((l) => l.contains('380 ms (Offset 262144, HTTP 206) [Background Upstream]')), isTrue);
    });
  });
}

