import 'package:audio_service/audio_service.dart';
import 'package:hive/hive.dart';

/// Helper utility for next-track stream preloading logic.
/// Handles queue inspection and cache validation without modifying playback state.
class PlaybackPreloader {
  /// Peeks the immediate next song index in the queue without mutating shuffle state.
  /// Returns null if there is no valid next track to play.
  static int? peekNextSongIndex({
    required List<MediaItem> queue,
    required dynamic currentIndex,
    required List<String> shuffledQueue,
    required bool shuffleModeEnabled,
    required int currentShuffleIndex,
    required bool queueLoopModeEnabled,
  }) {
    if (queue.isEmpty || currentIndex == null) {
      return null;
    }
    final int currIdx = currentIndex is int ? currentIndex : 0;
    if (currIdx < 0 || currIdx >= queue.length) {
      return null;
    }

    if (shuffleModeEnabled) {
      if (shuffledQueue.isEmpty) return null;
      int nextShuffle = currentShuffleIndex + 1;
      if (nextShuffle >= shuffledQueue.length) {
        if (queueLoopModeEnabled && shuffledQueue.length > 1) {
          nextShuffle = 0;
        } else {
          return null;
        }
      }
      final nextId = shuffledQueue[nextShuffle];
      final idx = queue.indexWhere((item) => item.id == nextId);
      return (idx != -1 && idx != currIdx) ? idx : null;
    }

    if (queue.length > currIdx + 1) {
      return currIdx + 1;
    } else if (queueLoopModeEnabled && queue.length > 1) {
      return 0;
    } else {
      return null;
    }
  }

  /// Validates whether a song ID is already cached and unexpired in local storage.
  /// Deletes expired cache entries so they will be refreshed.
  static bool isTrackAlreadyCached(String songId, {bool Function(String url)? isUrlExpired}) {
    if (songId.isEmpty || songId == 'none' || songId == 'null') {
      return false;
    }

    // 1. Check local downloads
    if (Hive.isBoxOpen("SongDownloads") && Hive.box("SongDownloads").containsKey(songId)) {
      return true;
    }

    // 2. Check offline cached songs box
    if (Hive.isBoxOpen("SongsCache") && Hive.box("SongsCache").containsKey(songId)) {
      return true;
    }

    // 3. Check stream metadata URL cache
    if (Hive.isBoxOpen("SongsUrlCache")) {
      final songsUrlCacheBox = Hive.box("SongsUrlCache");
      if (songsUrlCacheBox.containsKey(songId)) {
        final cachedData = songsUrlCacheBox.get(songId);
        if (cachedData is Map) {
          final highUrl = cachedData['highQualityAudio']?['url'];
          final lowUrl = cachedData['lowQualityAudio']?['url'];
          final testUrl = highUrl ?? lowUrl;
          if (testUrl != null && testUrl.toString().startsWith("http")) {
            final expired = isUrlExpired != null ? isUrlExpired(testUrl.toString()) : false;
            if (!expired) {
              return true;
            } else {
              songsUrlCacheBox.delete(songId);
            }
          }
        }
      }
    }

    return false;
  }
}

/// State machine governing prefetch debounce timing and cancellation lifecycle.
/// Enforces:
/// 1. 5.0s normal initial-playback debounce.
/// 2. 1.5s post-seek debounce.
/// 3. Active post-seek timer is immune to cancellation/restart from ordinary playback events.
/// 4. Resets only on meaningful events: another seek, buffering interruption, or changed queue target.
class PlaybackPreloadScheduler {
  final Duration normalDebounceDuration;
  final Duration postSeekDebounceDuration;

  bool isSeekInProgress = false;
  bool needsPostSeekDebounce = false;
  bool isPostSeekTimerRunning = false;
  String? timerTargetSongId;

  PlaybackPreloadScheduler({
    this.normalDebounceDuration = const Duration(seconds: 5),
    this.postSeekDebounceDuration = const Duration(milliseconds: 1500),
  });

  /// Called when a seek operation starts. Cancels running timer and sets post-seek flag.
  void onSeekStarted({required void Function() cancelTimer}) {
    cancelTimer();
    isPostSeekTimerRunning = false;
    timerTargetSongId = null;
    isSeekInProgress = true;
    needsPostSeekDebounce = true;
  }

  /// Called when a seek operation finishes.
  void onSeekCompleted({
    required bool isPlaying,
    required bool isReady,
    required bool isSongLoading,
    required String? nextSongId,
    required bool isTimerActive,
    required void Function() cancelTimer,
    required void Function(Duration duration, String targetSongId) scheduleTimer,
  }) {
    isSeekInProgress = false;
    if (isPlaying &&
        isReady &&
        !isSongLoading &&
        nextSongId != null &&
        nextSongId.isNotEmpty &&
        nextSongId != 'none') {
      schedule(
        nextSongId: nextSongId,
        isTimerActive: isTimerActive,
        cancelTimer: cancelTimer,
        scheduleTimer: scheduleTimer,
      );
    }
  }

  /// Evaluates whether prefetch debounce timer should be started, preserved, or reset.
  /// Returns true if a new timer was scheduled; false otherwise.
  bool schedule({
    required String nextSongId,
    required bool isTimerActive,
    required void Function() cancelTimer,
    required void Function(Duration duration, String targetSongId) scheduleTimer,
  }) {
    if (isSeekInProgress) return false;
    if (nextSongId.isEmpty || nextSongId == 'none' || nextSongId == 'null') {
      if (isTimerActive) cancelTimer();
      isPostSeekTimerRunning = false;
      timerTargetSongId = null;
      return false;
    }

    bool timerActive = isTimerActive;

    // Meaningful reset 1: Next-track target changed
    if (timerTargetSongId != null && timerTargetSongId != nextSongId) {
      if (timerActive) {
        cancelTimer();
        timerActive = false;
      }
      isPostSeekTimerRunning = false;
      timerTargetSongId = null;
    }

    // FIX 1: Guard: Once active, ordinary playback/position events MUST NOT cancel/restart post-seek timer
    if (isPostSeekTimerRunning && timerActive) {
      return false;
    }

    final Duration duration = needsPostSeekDebounce
        ? postSeekDebounceDuration
        : normalDebounceDuration;

    // If normal 5s debounce is active, and post-seek debounce (1.5s) is requested, switch to 1.5s
    if (timerActive) {
      if (needsPostSeekDebounce && !isPostSeekTimerRunning) {
        cancelTimer();
        timerActive = false;
      } else {
        return false;
      }
    }

    isPostSeekTimerRunning = needsPostSeekDebounce;
    needsPostSeekDebounce = false;
    timerTargetSongId = nextSongId;
    scheduleTimer(duration, nextSongId);
    return true;
  }

  /// Called when buffering or pause occurs. Cancels timer and defers scheduling to protect active playback.
  void onBufferingOrPause({required void Function() cancelTimer}) {
    cancelTimer();
    isPostSeekTimerRunning = false;
    timerTargetSongId = null;
  }

  /// Called on full track transitions (playByIndex, setSourceNPlay).
  void onTrackTransition({required void Function() cancelTimer}) {
    cancelTimer();
    isSeekInProgress = false;
    needsPostSeekDebounce = false;
    isPostSeekTimerRunning = false;
    timerTargetSongId = null;
  }

  /// Called when the active timer fires.
  void onTimerFired() {
    isPostSeekTimerRunning = false;
    timerTargetSongId = null;
  }
}
