import 'package:flutter_test/flutter_test.dart';
import 'package:rhythm_music/services/audio_chunk_preloader.dart';
import 'package:rhythm_music/services/playback_preloader.dart';
import 'package:rhythm_music/services/stream_proxy.dart';
import 'package:rhythm_music/services/stream_service.dart';
import 'dart:typed_data';

void main() {
  group('FIX 1: Post-seek debounce timer and cancellation regression tests', () {
    late PlaybackPreloadScheduler scheduler;
    int cancelTimerCount = 0;
    int scheduleTimerCount = 0;
    Duration? lastScheduledDuration;
    String? lastTargetSongId;
    bool isTimerActive = false;

    void resetMocks() {
      cancelTimerCount = 0;
      scheduleTimerCount = 0;
      lastScheduledDuration = null;
      lastTargetSongId = null;
      isTimerActive = false;
    }

    void mockCancelTimer() {
      cancelTimerCount++;
      isTimerActive = false;
    }

    void mockScheduleTimer(Duration duration, String targetSongId) {
      scheduleTimerCount++;
      lastScheduledDuration = duration;
      lastTargetSongId = targetSongId;
      isTimerActive = true;
    }

    setUp(() {
      scheduler = PlaybackPreloadScheduler(
        normalDebounceDuration: const Duration(seconds: 5),
        postSeekDebounceDuration: const Duration(milliseconds: 1500),
      );
      resetMocks();
    });

    test('Initial normal playback schedules 5.0s debounce', () {
      final scheduled = scheduler.schedule(
        nextSongId: 'song_next_1',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );

      expect(scheduled, isTrue);
      expect(scheduleTimerCount, equals(1));
      expect(lastScheduledDuration, equals(const Duration(seconds: 5)));
      expect(lastTargetSongId, equals('song_next_1'));
      expect(scheduler.isPostSeekTimerRunning, isFalse);
    });

    test('REGRESSION TEST: Repeated playback/position events DO NOT reset active post-seek timer', () {
      // 1. User performs a seek
      scheduler.onSeekStarted(cancelTimer: mockCancelTimer);
      expect(scheduler.isSeekInProgress, isTrue);
      expect(scheduler.needsPostSeekDebounce, isTrue);

      // 2. Seek completes and playback enters READY + PLAYING
      scheduler.onSeekCompleted(
        isPlaying: true,
        isReady: true,
        isSongLoading: false,
        nextSongId: 'song_next_1',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );

      expect(scheduleTimerCount, equals(1));
      expect(lastScheduledDuration, equals(const Duration(milliseconds: 1500)));
      expect(scheduler.isPostSeekTimerRunning, isTrue);
      expect(isTimerActive, isTrue);

      // Reset mock counters to track subsequent playback events
      final initialCancelCount = cancelTimerCount;
      final initialScheduleCount = scheduleTimerCount;

      // 3. Simulate rapid playback/position stream updates (e.g. every 50ms)
      for (int i = 0; i < 20; i++) {
        final scheduledAgain = scheduler.schedule(
          nextSongId: 'song_next_1',
          isTimerActive: isTimerActive,
          cancelTimer: mockCancelTimer,
          scheduleTimer: mockScheduleTimer,
        );

        // MUST be ignored: do not cancel or restart post-seek timer
        expect(scheduledAgain, isFalse);
      }

      // Assert timer was NEVER cancelled and NEVER restarted during position updates
      expect(cancelTimerCount, equals(initialCancelCount));
      expect(scheduleTimerCount, equals(initialScheduleCount));
      expect(scheduler.isPostSeekTimerRunning, isTrue);
      expect(scheduler.timerTargetSongId, equals('song_next_1'));
    });

    test('Second seek resets the timer correctly and defers until second seek completes', () {
      // First seek completed and 1.5s timer running
      scheduler.onSeekStarted(cancelTimer: mockCancelTimer);
      scheduler.onSeekCompleted(
        isPlaying: true,
        isReady: true,
        isSongLoading: false,
        nextSongId: 'song_next_1',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );
      expect(scheduler.isPostSeekTimerRunning, isTrue);
      expect(isTimerActive, isTrue);

      // User performs a SECOND seek
      final cancelCountBeforeSecondSeek = cancelTimerCount;
      scheduler.onSeekStarted(cancelTimer: mockCancelTimer);

      expect(cancelTimerCount, equals(cancelCountBeforeSecondSeek + 1));
      expect(scheduler.isPostSeekTimerRunning, isFalse);
      expect(scheduler.timerTargetSongId, isNull);
      expect(scheduler.isSeekInProgress, isTrue);
      expect(scheduler.needsPostSeekDebounce, isTrue);

      // While second seek is in progress, position events do NOT schedule
      final scheduledWhileSeeking = scheduler.schedule(
        nextSongId: 'song_next_1',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );
      expect(scheduledWhileSeeking, isFalse);

      // Second seek completes
      scheduler.onSeekCompleted(
        isPlaying: true,
        isReady: true,
        isSongLoading: false,
        nextSongId: 'song_next_1',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );

      expect(scheduler.isSeekInProgress, isFalse);
      expect(scheduler.isPostSeekTimerRunning, isTrue);
      expect(lastScheduledDuration, equals(const Duration(milliseconds: 1500)));
      expect(lastTargetSongId, equals('song_next_1'));
    });

    test('Buffering event cancels active timer and defers scheduling to prioritize playback bandwidth', () {
      // Start 1.5s timer
      scheduler.onSeekStarted(cancelTimer: mockCancelTimer);
      scheduler.onSeekCompleted(
        isPlaying: true,
        isReady: true,
        isSongLoading: false,
        nextSongId: 'song_next_1',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );
      expect(isTimerActive, isTrue);

      // Buffering occurs
      final cancelCountBeforeBuffering = cancelTimerCount;
      scheduler.onBufferingOrPause(cancelTimer: mockCancelTimer);

      expect(cancelTimerCount, equals(cancelCountBeforeBuffering + 1));
      expect(scheduler.isPostSeekTimerRunning, isFalse);
      expect(scheduler.timerTargetSongId, isNull);
      expect(isTimerActive, isFalse);
    });

    test('Queue target change triggers meaningful reset and starts new debounce for new target', () {
      // Post-seek timer active for song_A
      scheduler.onSeekStarted(cancelTimer: mockCancelTimer);
      scheduler.onSeekCompleted(
        isPlaying: true,
        isReady: true,
        isSongLoading: false,
        nextSongId: 'song_A',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );
      expect(scheduler.timerTargetSongId, equals('song_A'));

      // Next track in queue changed to song_B (e.g. user toggled shuffle or reordered)
      final cancelCountBeforeQueueChange = cancelTimerCount;
      final scheduled = scheduler.schedule(
        nextSongId: 'song_B',
        isTimerActive: isTimerActive,
        cancelTimer: mockCancelTimer,
        scheduleTimer: mockScheduleTimer,
      );

      expect(scheduled, isTrue);
      expect(cancelTimerCount, equals(cancelCountBeforeQueueChange + 1));
      expect(scheduler.timerTargetSongId, equals('song_B'));
      expect(lastTargetSongId, equals('song_B'));
    });

    test('Preserves valid completed chunks for the same next-track ID across seeks', () {
      AudioChunkPreloader.clear();
      final chunk = PrefetchedChunk(
        songId: 'song_next_1',
        originalUrl: 'http://cdn.example.com/audio.mp4',
        bytes: Uint8List(256 * 1024),
        totalSize: 4000000,
        mimeType: 'audio/mp4',
        createdAt: DateTime.now(),
        isComplete: true,
      );
      AudioChunkPreloader.setChunk(chunk);
      expect(AudioChunkPreloader.hasChunk('song_next_1'), isTrue);

      // User performs seek: in-flight request is cancelled, but COMPLETED chunk is preserved
      AudioChunkPreloader.cancelActivePrefetch(reason: 'seek initiated');
      expect(AudioChunkPreloader.hasChunk('song_next_1'), isTrue);
      expect(AudioChunkPreloader.getChunk('song_next_1'), isNotNull);

      AudioChunkPreloader.clear();
    });
  });

  group('FIX 2: Stream candidate validation heuristics tests', () {
    test('Rejects empty or non-HTTP stream URLs', () {
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 128000,
          size: 4000000,
          durationMs: 200000,
          url: '',
        ),
        isTrue,
      );

      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 128000,
          size: 4000000,
          durationMs: 200000,
          url: 'ftp://cdn.example.com/audio.mp4',
        ),
        isTrue,
      );
    });

    test('Rejects Dilliwaali Girlfriend stub stream (260s track with 129 KB size and 4 kbps bitrate)', () {
      // Real-device failure data: itag 18, clen 132490 (129 KB), bitrate 4068, duration 260384ms
      final isSuspicious = StreamProvider.isSuspiciousAudioCandidate(
        itag: 18,
        bitrate: 4068,
        size: 132490,
        durationMs: 260384,
        url: 'https://rr4---sn-ci5gup-cags.googlevideo.com/videoplayback?itag=18',
      );

      expect(isSuspicious, isTrue);
    });

    test('Rejects tracks longer than 30s with size < 250 KB or bitrate < 32 kbps', () {
      // Duration > 30s, size < 250 KB
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 128000,
          size: 200000, // 200 KB (< 250 KB)
          durationMs: 180000, // 3 minutes
          url: 'https://cdn.example.com/audio.mp4',
        ),
        isTrue,
      );

      // Duration > 30s, bitrate < 32 kbps
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 24000, // 24 kbps (< 32 kbps)
          size: 3000000, // 3 MB
          durationMs: 180000, // 3 minutes
          url: 'https://cdn.example.com/audio.mp4',
        ),
        isTrue,
      );
    });

    test('Accepts valid standard audio stream for normal length track', () {
      // Valid itag 140 stream: 4.2 MB, 131 kbps, 260s
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 131000,
          size: 4200000,
          durationMs: 260000,
          url: 'https://cdn.example.com/audio.mp4',
        ),
        isFalse,
      );

      // Valid itag 251 stream: 3.5 MB, 115 kbps, 240s
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 251,
          bitrate: 115000,
          size: 3500000,
          durationMs: 240000,
          url: 'https://cdn.example.com/audio.webm',
        ),
        isFalse,
      );
    });

    test('Preserves legitimate short songs and low-bitrate sound bites (<= 30 seconds)', () {
      // 10-second track with 80 KB size and 64 kbps bitrate
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 64000,
          size: 80000,
          durationMs: 10000,
          url: 'https://cdn.example.com/short.mp4',
        ),
        isFalse,
      );

      // 20-second track with 160 KB size and 64 kbps bitrate
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 64000,
          size: 160000,
          durationMs: 20000,
          url: 'https://cdn.example.com/short2.mp4',
        ),
        isFalse,
      );

      // But rejects microscopic bitrates (< 16 kbps) on short songs
      expect(
        StreamProvider.isSuspiciousAudioCandidate(
          itag: 140,
          bitrate: 8000, // 8 kbps
          size: 10000,
          durationMs: 10000,
          url: 'https://cdn.example.com/microscopic.mp4',
        ),
        isTrue,
      );
    });

    test('Validates fallback candidates independently: filters stub format and selects valid stream', () {
      final stubCandidate = Audio(
        itag: 18,
        audioCodec: Codec.mp4a,
        bitrate: 4068,
        duration: 260384,
        loudnessDb: 0.0,
        url: 'https://cdn.example.com/stub.mp4',
        size: 132490,
      );

      final validCandidate = Audio(
        itag: 140,
        audioCodec: Codec.mp4a,
        bitrate: 131000,
        duration: 260384,
        loudnessDb: -6.5,
        url: 'https://cdn.example.com/valid.mp4',
        size: 4200000,
      );

      final provider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: [stubCandidate, validCandidate],
      );

      // Stub format is filtered out from validAudioFormats
      expect(provider.validAudioFormats.length, equals(1));
      expect(provider.validAudioFormats.first.itag, equals(140));

      // highestQualityAudio selects the valid format, not the stub
      final selected = provider.highestQualityAudio;
      expect(selected, isNotNull);
      expect(selected!.itag, equals(140));
      expect(selected.size, equals(4200000));
      expect(selected.url, equals('https://cdn.example.com/valid.mp4'));

      expect(provider.hmStreamingData['playable'], isTrue);
    });

    test('Controlled diagnosable error when all candidate streams are suspicious or invalid', () {
      final stubCandidate1 = Audio(
        itag: 18,
        audioCodec: Codec.mp4a,
        bitrate: 4068,
        duration: 260384,
        loudnessDb: 0.0,
        url: 'https://cdn.example.com/stub1.mp4',
        size: 132490,
      );

      final stubCandidate2 = Audio(
        itag: 140,
        audioCodec: Codec.mp4a,
        bitrate: 12000,
        duration: 260384,
        loudnessDb: 0.0,
        url: 'https://cdn.example.com/stub2.mp4',
        size: 150000,
      );

      final provider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: [stubCandidate1, stubCandidate2],
      );

      expect(provider.validAudioFormats, isEmpty);
      expect(provider.highestQualityAudio, isNull);
      expect(provider.hmStreamingData['playable'], isFalse);
    });

    test('Prefers unthrottled itag 18/ratebypass over 1MB-gated adaptive 140/249 and matches User-Agent', () {
      final tag140 = Audio(
        itag: 140,
        audioCodec: Codec.mp4a,
        bitrate: 131000,
        duration: 240000,
        loudnessDb: -6.0,
        url: 'https://cdn.example.com/videoplayback?itag=140&c=ANDROID',
        size: 4200000,
      );
      final tag18 = Audio(
        itag: 18,
        audioCodec: Codec.mp4a,
        bitrate: 96000,
        duration: 240000,
        loudnessDb: -6.0,
        url: 'https://cdn.example.com/videoplayback?itag=18&ratebypass=yes&c=ANDROID',
        size: 12000000,
      );
      final tag249 = Audio(
        itag: 249,
        audioCodec: Codec.opus,
        bitrate: 50000,
        duration: 240000,
        loudnessDb: -6.0,
        url: 'https://cdn.example.com/videoplayback?itag=249&c=ANDROID',
        size: 1800000,
      );

      final provider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: [tag140, tag249, tag18],
      );

      expect(provider.highestQualityAudio?.itag, equals(18));
      expect(provider.lowQualityAudio?.itag, equals(18));
      expect(StreamProxy.resolveUserAgent(tag18.url), contains('20.10.38'));
      expect(
        StreamProxy.resolveUserAgent('https://cdn.example.com/videoplayback?itag=140&c=IOS'),
        contains('21.03.1'),
      );
    });
  });
}
