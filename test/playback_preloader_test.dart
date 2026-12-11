import 'package:flutter_test/flutter_test.dart';
import 'package:audio_service/audio_service.dart';
import 'package:rhythm_music/services/playback_preloader.dart';

void main() {
  group('PlaybackPreloader.peekNextSongIndex tests', () {
    const song1 = MediaItem(id: 'song_1', title: 'Song One');
    const song2 = MediaItem(id: 'song_2', title: 'Song Two');
    const song3 = MediaItem(id: 'song_3', title: 'Song Three');
    final testQueue = [song1, song2, song3];

    test('Returns next sequential index in standard queue', () {
      final nextIdx = PlaybackPreloader.peekNextSongIndex(
        queue: testQueue,
        currentIndex: 0,
        shuffledQueue: [],
        shuffleModeEnabled: false,
        currentShuffleIndex: 0,
        queueLoopModeEnabled: false,
      );
      expect(nextIdx, equals(1));
    });

    test('Returns null at end of queue when loop mode is disabled', () {
      final nextIdx = PlaybackPreloader.peekNextSongIndex(
        queue: testQueue,
        currentIndex: 2,
        shuffledQueue: [],
        shuffleModeEnabled: false,
        currentShuffleIndex: 0,
        queueLoopModeEnabled: false,
      );
      expect(nextIdx, isNull);
    });

    test('Returns index 0 at end of queue when queueLoopModeEnabled is true', () {
      final nextIdx = PlaybackPreloader.peekNextSongIndex(
        queue: testQueue,
        currentIndex: 2,
        shuffledQueue: [],
        shuffleModeEnabled: false,
        currentShuffleIndex: 0,
        queueLoopModeEnabled: true,
      );
      expect(nextIdx, equals(0));
    });

    test('Returns null for single-item queue', () {
      final nextIdx = PlaybackPreloader.peekNextSongIndex(
        queue: [song1],
        currentIndex: 0,
        shuffledQueue: [],
        shuffleModeEnabled: false,
        currentShuffleIndex: 0,
        queueLoopModeEnabled: true,
      );
      expect(nextIdx, isNull);
    });

    test('Returns null for empty queue or invalid index', () {
      expect(
        PlaybackPreloader.peekNextSongIndex(
          queue: [],
          currentIndex: 0,
          shuffledQueue: [],
          shuffleModeEnabled: false,
          currentShuffleIndex: 0,
          queueLoopModeEnabled: false,
        ),
        isNull,
      );

      expect(
        PlaybackPreloader.peekNextSongIndex(
          queue: testQueue,
          currentIndex: 99,
          shuffledQueue: [],
          shuffleModeEnabled: false,
          currentShuffleIndex: 0,
          queueLoopModeEnabled: false,
        ),
        isNull,
      );
    });

    test('Correctly peeks next track in shuffle mode without mutating state', () {
      final shuffledIds = ['song_3', 'song_1', 'song_2'];
      // Currently playing song_3 (shuffle index 0)
      final nextIdx = PlaybackPreloader.peekNextSongIndex(
        queue: testQueue,
        currentIndex: 2, // song_3 is index 2 in testQueue
        shuffledQueue: shuffledIds,
        shuffleModeEnabled: true,
        currentShuffleIndex: 0,
        queueLoopModeEnabled: false,
      );

      // Next in shuffledQueue is song_1, which is at index 0 in testQueue
      expect(nextIdx, equals(0));
    });

    test('Handles shuffle queue wrap-around when queue loop is enabled', () {
      final shuffledIds = ['song_3', 'song_1', 'song_2'];
      // Currently at last shuffle item (shuffle index 2: song_2)
      final nextIdx = PlaybackPreloader.peekNextSongIndex(
        queue: testQueue,
        currentIndex: 1, // song_2 is index 1 in testQueue
        shuffledQueue: shuffledIds,
        shuffleModeEnabled: true,
        currentShuffleIndex: 2,
        queueLoopModeEnabled: true,
      );

      // Wraps around to song_3 (index 2 in testQueue)
      expect(nextIdx, equals(2));
    });
  });

  group('PlaybackPreloader.isTrackAlreadyCached tests', () {
    test('Rejects invalid or empty song IDs', () {
      expect(PlaybackPreloader.isTrackAlreadyCached(''), isFalse);
      expect(PlaybackPreloader.isTrackAlreadyCached('none'), isFalse);
      expect(PlaybackPreloader.isTrackAlreadyCached('null'), isFalse);
    });
  });
}
