import 'dart:io';
import 'dart:math';


import 'package:hive/hive.dart';
import 'package:get/get.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:audio_service/audio_service.dart';
// ignore: depend_on_referenced_packages
import 'package:rxdart/rxdart.dart';

import '/models/album.dart';
import '../models/playlist.dart';
import '/services/equalizer.dart';
import '/services/stream_service.dart';
import '/services/stream_proxy.dart';
import 'dart:async';
import 'playback_tracker.dart';
import 'playback_preloader.dart';
import 'audio_chunk_preloader.dart';
import '/models/hm_streaming_data.dart';
import '/ui/player/player_controller.dart';
import '../ui/screens/Home/home_screen_controller.dart';
import '/services/background_task.dart';
import '/services/permission_service.dart';
import '../utils/helper.dart';
import '/models/media_Item_builder.dart';
import '/services/utils.dart';
import '../ui/screens/Settings/settings_screen_controller.dart';
import '/services/app_storage_service.dart';
import '../ui/screens/Library/library_controller.dart';
import '/services/smart_audio_cache_manager.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
// ignore: unused_import, implementation_imports, depend_on_referenced_packages
import "package:media_kit/src/player/platform_player.dart" show MPVLogLevel;

Future<AudioHandler> initAudioService() async {
  return await AudioService.init(
    builder: () => MyAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationIcon: 'mipmap/ic_launcher_monochrome',
      androidNotificationChannelId: 'com.mycompany.myapp.audio',
      androidNotificationChannelName: 'RhyThm Music Notification',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
    ),
  );
}

class MyAudioHandler extends BaseAudioHandler with GetxServiceMixin {
  // ignore: prefer_typing_uninitialized_variables
  late final _cacheDir;
  late AudioPlayer _player;
  late MediaLibrary _mediaLibrary;
  // ignore: prefer_typing_uninitialized_variables
  dynamic currentIndex;
  int currentShuffleIndex = 0;
  String? currentSongUrl;
  bool isPlayingUsingLockCachingSource = false;
  bool loopModeEnabled = false;
  bool queueLoopModeEnabled = false;
  bool shuffleModeEnabled = false;
  bool loudnessNormalizationEnabled = false;
  // var networkErrorPause = false;
  bool isSongLoading = true;
  int _playRequestSeq = 0;

  // list of shuffled queue songs ids
  List<String> shuffledQueue = [];

  // Next-track preloading and seek debounce state (Ultra-responsive fast prefetch)
  static const Duration normalDebounceDuration = Duration(milliseconds: 1000);
  static const Duration postSeekDebounceDuration = Duration(milliseconds: 800);
  final PlaybackPreloadScheduler _preloadScheduler = PlaybackPreloadScheduler(
    normalDebounceDuration: normalDebounceDuration,
    postSeekDebounceDuration: postSeekDebounceDuration,
  );
  Timer? _stablePlaybackTimer;
  Timer? _backgroundCacheTimer;
  Timer? _wifiAutoCacheTimer;
  int _preloadRequestSeq = 0;
  final Set<String> _inFlightPreloads = {};
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  List<ConnectivityResult> _lastConnectivity = [ConnectivityResult.none];
  bool _isDeviceOffline = false;
  bool _wasPlayingBeforeNetworkInterruption = false;
  Duration _positionBeforeNetworkInterruption = Duration.zero;
  Duration? _lastSeekTargetPosition;
  DateTime? _lastSeekTimestamp;
  int? _activeRecoverySeq;
  String? _activeRecoverySongId;
  String? _cachedRuleTriggeredForSongId;
  bool _isTransitioningTrack = false;
  int _prewarmSeq = 0;

  bool get _isSeekInProgress => _preloadScheduler.isSeekInProgress;

  final _playList =
      ConcatenatingAudioSource(children: [], useLazyPreparation: false);

  MyAudioHandler() {
    if (GetPlatform.isWindows || GetPlatform.isLinux) {
      JustAudioMediaKit.title = 'RhyThm music';
      JustAudioMediaKit.protocolWhitelist = const [
        'udp',
        'rtp',
        'tcp',
        'tls',
        'data',
        'file',
        'http',
        'https',
        'crypto',
      ];
    }
    _mediaLibrary = MediaLibrary();
    _player = AudioPlayer(
        audioLoadConfiguration: const AudioLoadConfiguration(
            androidLoadControl: AndroidLoadControl(
      minBufferDuration: Duration(milliseconds: 2500),
      maxBufferDuration: Duration(milliseconds: 20000),
      bufferForPlaybackDuration: Duration(milliseconds: 250),
      bufferForPlaybackAfterRebufferDuration: Duration(milliseconds: 1000),
    )));
    StreamProvider.warmup();
    _listenToConnectivityChanges();
    if (!GetPlatform.isDesktop) {
      StreamProxy.onSongCached = _onCurrentSongFullyCached;
      StreamProxy.onStreamForbidden = (songId) {
        if (Hive.isBoxOpen('SongsUrlCache')) {
          Hive.box('SongsUrlCache').delete(songId);
        }
      };
      StreamProxy.ensureStarted();
    }
    _createCacheDir();
    _addEmptyList();
    _notifyAudioHandlerAboutPlaybackEvents();
    _listenToPlaybackForNextSong();
    _listenForSequenceStateChanges();
    final appPrefsBox = Hive.box("appPrefs");
    _player
        .setSkipSilenceEnabled(appPrefsBox.get("skipSilenceEnabled") ?? false);
    loopModeEnabled = appPrefsBox.get("isLoopModeEnabled") ?? false;
    shuffleModeEnabled = appPrefsBox.get("isShuffleModeEnabled") ?? false;
    queueLoopModeEnabled =
        Hive.box("AppPrefs").get("queueLoopModeEnabled") ?? false;
    loudnessNormalizationEnabled =
        appPrefsBox.get("loudnessNormalizationEnabled") ?? false;
    _listenForDurationChanges();
    if (GetPlatform.isAndroid) {
      _listenSessionIdStream();
    }
  }

  Future<void> _createCacheDir() async {
    _cacheDir = (await getTemporaryDirectory()).path;
    if (!Directory("$_cacheDir/cachedSongs/").existsSync()) {
      Directory("$_cacheDir/cachedSongs/").createSync(recursive: true);
    }
  }

  void _addEmptyList() {
    try {
      _player.setAudioSource(_playList);
    } catch (r) {
      printERROR(r.toString());
    }
  }

  void _listenSessionIdStream() {
    _player.androidAudioSessionIdStream.listen((int? id) {
      if (id != null) {
        EqualizerService.initAudioEffect(id);
      }
    });
  }

  void _notifyAudioHandlerAboutPlaybackEvents() {
    _player.playbackEventStream.listen((PlaybackEvent event) {
      final playing = _player.playing;
      if (_player.processingState == ProcessingState.ready) {
        PlaybackTracker.recordPlayerReady();
      }
      if (playing) {
        PlaybackTracker.recordPlayerPlaying();
      }

      // Playback non-interference: cancel prefetch on buffering/pause, schedule stable timer on ready+playing
      if (_player.processingState == ProcessingState.buffering) {
        final currentSongId = (currentIndex != null && currentIndex >= 0 && currentIndex < queue.value.length)
            ? queue.value[currentIndex].id
            : 'unknown';
        traceLog('[Preload] Buffering interference detected on "$currentSongId". Cancelling prefetch and deferring scheduling to prioritize active playback bandwidth.');
        _preloadScheduler.onBufferingOrPause(cancelTimer: () => _stablePlaybackTimer?.cancel());
        AudioChunkPreloader.cancelActivePrefetch(reason: 'playback buffering');
      } else if (playing && _player.processingState == ProcessingState.ready && !isSongLoading) {
        _scheduleStablePlaybackPreload();
      } else if (!playing) {
        _preloadScheduler.onBufferingOrPause(cancelTimer: () => _stablePlaybackTimer?.cancel());
      }
      playbackState.add(playbackState.value.copyWith(
        controls: [
          MediaControl.skipToPrevious,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: isSongLoading
            ? AudioProcessingState.loading
            : const {
                ProcessingState.idle: AudioProcessingState.idle,
                ProcessingState.loading: AudioProcessingState.loading,
                ProcessingState.buffering: AudioProcessingState.buffering,
                ProcessingState.ready: AudioProcessingState.ready,
                ProcessingState.completed: AudioProcessingState.completed,
              }[_player.processingState]!,
        repeatMode: const {
          LoopMode.off: AudioServiceRepeatMode.none,
          LoopMode.one: AudioServiceRepeatMode.one,
          LoopMode.all: AudioServiceRepeatMode.all,
        }[_player.loopMode]!,
        shuffleMode: (shuffleModeEnabled)
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        playing: playing,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: currentIndex,
      ));

      //print("set ${playbackState.value.queueIndex},${event.currentIndex}");
    }, onError: (Object e, StackTrace st) async {
      if (_isTransitioningTrack || isSongLoading) {
        printINFO('[AudioHandler] Ignoring stale player error during track transition: $e');
        return;
      }
      printERROR('An error occurred in player: $e');
      if (e is PlayerException) {
        printERROR('PlayerException code: ${e.code}, message: ${e.message}');
      }
      isSongLoading = false;
      await _handlePlaybackError(e);
    });
  }

  void _listenToConnectivityChanges() {
    try {
      Connectivity().checkConnectivity().then((results) {
        _lastConnectivity = results;
        _isDeviceOffline = results.every((r) => r == ConnectivityResult.none);
      }).catchError((_) {});
      _connectivitySubscription = Connectivity().onConnectivityChanged.listen((results) async {
        final wasConnected = _lastConnectivity.any((r) => r != ConnectivityResult.none);
        final isConnected = results.any((r) => r != ConnectivityResult.none);
        _isDeviceOffline = !isConnected;
        final changedType = wasConnected && isConnected && (_lastConnectivity.toString() != results.toString());
        _lastConnectivity = results;

        printINFO('[Network] Connectivity changed to $results (wasConnected: $wasConnected, isConnected: $isConnected, changedType: $changedType)');

        if (changedType || (!wasConnected && isConnected)) {
          // Network interface switched (e.g., Wi-Fi -> Mobile Data or vice versa) OR network restored!
          await _onNetworkInterfaceChanged();
        }
      });
    } catch (e) {
      printERROR('[Network] Could not listen to connectivity changes: $e');
    }
  }

  Future<void> _onNetworkInterfaceChanged() async {
    final currentSong = mediaItem.value;
    if (currentSong == null) return;
    final rawUrl = (currentSong.extras?['url'] ?? '') as String;
    // Local playback doesn't depend on network
    if (rawUrl.isEmpty || rawUrl.startsWith('file://')) return;

    // Check if player was interrupted by network loss or currently attempting to play
    if (_wasPlayingBeforeNetworkInterruption ||
        _player.playing ||
        _player.processingState == ProcessingState.buffering ||
        isSongLoading) {
      final int capturedSeq = _playRequestSeq;
      final String targetSongId = currentSong.id;
      if (_activeRecoverySeq == capturedSeq &&
          _activeRecoverySongId == targetSongId) {
        return;
      }
      printINFO('[Network] Network interface switched or restored. Seamlessly reconnecting "${currentSong.title}"...');
      final resumePos = _positionBeforeNetworkInterruption > Duration.zero
          ? _positionBeforeNetworkInterruption
          : _player.position;
      _wasPlayingBeforeNetworkInterruption = false;
      _positionBeforeNetworkInterruption = Duration.zero;
      _activeRecoverySeq = capturedSeq;
      _activeRecoverySongId = targetSongId;

      try {
        // Wait 1200ms for mobile data / Wi-Fi routing tables and DNS to settle
        await Future.delayed(const Duration(milliseconds: 1200));
        if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
          return;
        }

        // Clear cached URL because YouTube URLs are IP-bound
        if (Hive.isBoxOpen('SongsUrlCache')) {
          await Hive.box('SongsUrlCache').delete(targetSongId);
        }

        final streamInfo = await checkNGetUrl(targetSongId, generateNewUrl: true);
        if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
          return;
        }
        if (streamInfo.playable && streamInfo.audio != null) {
          final audioObj = streamInfo.audio!;
          final latestItem = mediaItem.value;
          if (latestItem == null || latestItem.id != targetSongId) return;
          latestItem.extras!['url'] = audioObj.url;
          latestItem.extras!['size'] = audioObj.size;
          latestItem.extras!['codec'] = audioObj.audioCodec.toString();
          currentSongUrl = audioObj.url;
          if (!GetPlatform.isDesktop && !StreamProxy.isRunning) {
            await StreamProxy.ensureStarted();
          }
          await _player
              .setAudioSource(_createAudioSource(latestItem))
              .timeout(const Duration(seconds: 12));
          if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
            return;
          }
          if (resumePos > Duration.zero) {
            await _player.seek(resumePos);
          }
          await _player.play();
          printINFO('[Network] Reconnected successfully at ${resumePos.inSeconds}s!');
        }
      } catch (e) {
        printERROR('[Network] Reconnection error on network switch: $e');
      } finally {
        if (_activeRecoverySeq == capturedSeq &&
            _activeRecoverySongId == targetSongId) {
          _activeRecoverySeq = null;
          _activeRecoverySongId = null;
        }
      }
    }
  }

  int _songPlaybackRetryCount = 0;
  String? _lastFailedSongId;

  Future<void> _handlePlaybackError(Object error) async {
    final currentSong = mediaItem.value;
    if (currentSong == null) {
      isSongLoading = false;
      playbackState.add(playbackState.value.copyWith(
        processingState: AudioProcessingState.idle,
        playing: false,
      ));
      return;
    }

    final int capturedSeq = _playRequestSeq;
    final String targetSongId = currentSong.id;

    // Prevent concurrent overlapping error recoveries for the exact same track request
    if (_activeRecoverySeq == capturedSeq &&
        _activeRecoverySongId == targetSongId) {
      return;
    }
    _activeRecoverySeq = capturedSeq;
    _activeRecoverySongId = targetSongId;

    try {
      // Check if device is offline
      try {
        final connResults = await Connectivity().checkConnectivity();
        if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
          return;
        }
        final isOffline = connResults.every((r) => r == ConnectivityResult.none);
        if (isOffline) {
          printINFO('[AudioHandler] Offline detected on playback error for "${currentSong.title}". Pausing at ${_player.position.inSeconds}s (will resume when network restored).');
          _wasPlayingBeforeNetworkInterruption = true;
          _positionBeforeNetworkInterruption = _player.position;
          isSongLoading = false;
          playbackState.add(playbackState.value.copyWith(
            processingState: AudioProcessingState.idle,
            playing: false,
          ));
          Get.find<PlayerController>().notifyPlayError('Device is offline');
          return; // DO NOT SKIP TO NEXT SONG WHEN OFFLINE!
        }
      } catch (_) {}

      if (_lastFailedSongId != targetSongId) {
        _lastFailedSongId = targetSongId;
        _songPlaybackRetryCount = 0;
      }

      if (_songPlaybackRetryCount < 3) {
        _songPlaybackRetryCount++;
        printINFO('[AudioHandler] Playback error on "${currentSong.title}" ($error). Waiting 1.5s for recovery (attempt $_songPlaybackRetryCount/3)...');

        await Future.delayed(const Duration(milliseconds: 1500));
        if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
          return;
        }

        try {
          if (Hive.isBoxOpen('SongsUrlCache')) {
            await Hive.box('SongsUrlCache').delete(targetSongId);
          }
          final bool useAltClient = _songPlaybackRetryCount >= 2;
          final streamInfo = await checkNGetUrl(
            targetSongId,
            generateNewUrl: true,
            bypassPrimary: useAltClient,
          );
          if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
            return;
          }
          if (streamInfo.playable && streamInfo.audio != null) {
            final recentSeek = _lastSeekTargetPosition != null &&
                _lastSeekTimestamp != null &&
                DateTime.now().difference(_lastSeekTimestamp!).inSeconds < 10;
            final lastPos = (recentSeek && _player.position < const Duration(seconds: 2))
                ? _lastSeekTargetPosition!
                : _player.position;
            final latestItem = mediaItem.value;
            if (latestItem == null || latestItem.id != targetSongId) return;
            latestItem.extras!['url'] = streamInfo.audio!.url;
            latestItem.extras!['size'] = streamInfo.audio!.size;
            latestItem.extras!['codec'] = streamInfo.audio!.audioCodec.toString();
            currentSongUrl = streamInfo.audio!.url;
            final bool bypassProxy = _songPlaybackRetryCount >= 3;
            if (!GetPlatform.isDesktop && !StreamProxy.isRunning) {
              await StreamProxy.ensureStarted();
            }
            await _player
                .setAudioSource(_createAudioSource(latestItem, bypassProxy: bypassProxy))
                .timeout(const Duration(seconds: 12));
            if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
              return;
            }
            if (lastPos > Duration.zero) {
              await _player.seek(lastPos);
            }
            await _player.play();
            _songPlaybackRetryCount = 0;
            return;
          }
        } catch (recoveryErr) {
          printERROR('[AudioHandler] Recovery attempt $_songPlaybackRetryCount failed: $recoveryErr');
        }
      }

      if (capturedSeq != _playRequestSeq || mediaItem.value?.id != targetSongId) {
        return;
      }

      printINFO('[AudioHandler] Recovery exhausted for "${currentSong.title}". Skipping to next track...');
      isSongLoading = false;
      playbackState.add(playbackState.value.copyWith(
        processingState: AudioProcessingState.idle,
        playing: false,
      ));
      skipToNext();
    } finally {
      if (_activeRecoverySeq == capturedSeq &&
          _activeRecoverySongId == targetSongId) {
        _activeRecoverySeq = null;
        _activeRecoverySongId = null;
      }
    }
  }

  void _listenToPlaybackForNextSong() {
    bool hasTriggeredForCurrentSong = false;
    String? lastTrackedSongId;

    // Reset trigger guard ONLY when track ID actually changes (never on metadata/duration updates)
    mediaItem.listen((item) {
      if (item != null && item.id != lastTrackedSongId) {
        lastTrackedSongId = item.id;
        hasTriggeredForCurrentSong = false;
      }
    });

    // Primary: Event-driven completion event directly from ExoPlayer
    _player.processingStateStream.listen((state) async {
      if (state == ProcessingState.completed &&
          !hasTriggeredForCurrentSong &&
          !isSongLoading) {
        final dur = _player.duration;
        final pos = _player.position;
        // Premature stream drop guard: If duration is known and playback position has not reached near end,
        // ExoPlayer hit EOF prematurely due to a severed network stream, NOT a legitimate song completion.
        if (dur != null && dur.inSeconds > 5 && pos.inSeconds < (dur.inSeconds - 4)) {
          printERROR('[AudioHandler] Premature stream EOF at ${pos.inSeconds}s / ${dur.inSeconds}s. Reconnecting current track instead of skipping.');
          await _handlePlaybackError('Premature stream truncation at ${pos.inSeconds}s');
          return;
        }
        hasTriggeredForCurrentSong = true;
        await _triggerNext();
      }
    });

    // Secondary fallback only needed on Desktop MediaKit backends
    if (GetPlatform.isWindows || GetPlatform.isLinux) {
      final playerDurationOffset = GetPlatform.isWindows ? 200 : 700;
      _player.positionStream.listen((value) async {
        if (!hasTriggeredForCurrentSong &&
            !isSongLoading &&
            _player.duration != null &&
            _player.duration!.inSeconds > 2) {
          if (value.inMilliseconds >=
              (_player.duration!.inMilliseconds - playerDurationOffset)) {
            hasTriggeredForCurrentSong = true;
            await _triggerNext();
          }
        }
      });
    }
  }

  Future<void> _onCurrentSongFullyCached(String cachedSongId) async {
    try {
      final current = mediaItem.value;
      if (current == null || current.id != cachedSongId) return;
      await SmartAudioCacheManager()
          .upsertCachedSongMetadata(MediaItemBuilder.toJson(current));
      if (!_player.playing || isSongLoading || _isSeekInProgress || loopModeEnabled) {
        return;
      }
      if (_cachedRuleTriggeredForSongId == cachedSongId) return;
      _cachedRuleTriggeredForSongId = cachedSongId;

      printINFO('[GoldenRule] Current track "$cachedSongId" (${current.title}) is 100% cached. Running Golden Rules 2 & 3...');
      // Golden Rule 2: Resolve next track URL + prefetch ONLY its starting chunk (256 KB)
      await _preloadNextTrackAndChunk();
      // Golden Rule 3: Resolve next-to-next track URL (metadata only, 0 audio bytes)
      await _preFetchTrackUrlOnlyAtOffset(2);
    } catch (e) {
      printERROR('[GoldenRule] Error triggering next-song rules: $e');
    }
  }

  Future<void> _preFetchTrackUrlOnlyAtOffset(int stepsAhead) async {
    try {
      if (!_player.playing || isSongLoading || loopModeEnabled) return;
      final targetIdx = _peekSongIndexAtOffset(stepsAhead);
      if (targetIdx == null || targetIdx < 0 || targetIdx >= queue.value.length) {
        return;
      }
      final targetSong = queue.value[targetIdx];
      final sId = targetSong.id;
      if (sId.isEmpty || sId == 'none' || sId == 'null') return;

      final cachedPath = await SmartAudioCacheManager().getCachedAudioPath(sId);
      if (cachedPath != null) return;
      if (Hive.isBoxOpen('SongDownloads') && Hive.box('SongDownloads').containsKey(sId)) {
        return;
      }

      printINFO('[GoldenRule 3] Pre-fetching URL only for track +$stepsAhead: "${targetSong.title}" ($sId)...');
      await checkNGetUrl(sId);
    } catch (e) {
      printERROR('[GoldenRule 3] Error resolving +$stepsAhead URL: $e');
    }
  }

  Future<void> _prewarmVisibleSongs(
    List<MediaItem> songs, {
    bool prefetchFirstChunk = false,
  }) async {
    if (songs.isEmpty || _isDeviceOffline || isSongLoading) return;
    final int seq = ++_prewarmSeq;
    final targets = songs.where((s) => s.id.isNotEmpty).take(4).toList();
    if (targets.isEmpty) return;

    // Resolve URLs in parallel batches of 2 so first tap is instant
    for (int i = 0; i < targets.length; i += 2) {
      if (seq != _prewarmSeq || isSongLoading) return;
      final batch = targets.skip(i).take(2);
      await Future.wait(batch.map((song) async {
        if (seq != _prewarmSeq || isSongLoading) return;
        try {
          final info = await checkNGetUrl(song.id);
          if (prefetchFirstChunk &&
              i == 0 &&
              song.id == targets.first.id &&
              !_player.playing &&
              !isSongLoading &&
              info.playable &&
              info.audio != null &&
              info.audio!.url.startsWith('http') &&
              !AudioChunkPreloader.hasChunk(song.id)) {
            final audio = info.audio!;
            final mime =
                audio.audioCodec.toString().contains('opus') ? 'audio/webm' : 'audio/mp4';
            await AudioChunkPreloader.prefetchChunk(
              songId: song.id,
              url: audio.url,
              totalSize: audio.size,
              mimeType: mime,
              userAgent: StreamProxy.resolveUserAgent(audio.url),
              isUrlExpired: (u) => isExpired(url: u),
            );
          }
        } catch (_) {}
      }));
    }
  }

  Future<void> _triggerNext() async {
    if (loopModeEnabled) {
      await _player.seek(Duration.zero);
      if (!_player.playing) {
        _player.play();
      }
      return;
    }
    skipToNext();
  }

  void _listenForSequenceStateChanges() {
    _player.sequenceStateStream.listen((SequenceState? sequenceState) {
      final sequence = sequenceState?.effectiveSequence;
      if (sequence == null || sequence.isEmpty) return;
    });
  }

  void _listenForDurationChanges() {
    _player.durationStream.listen((duration) async {
      if (_isTransitioningTrack || isSongLoading) return;
      final currQueue = queue.value;
      if (currentIndex == null ||
          currentIndex < 0 ||
          currentIndex >= currQueue.length ||
          duration == null) {
        return;
      }
      final currentSong = currQueue[currentIndex];
      if (mediaItem.value?.id != currentSong.id) return;
      if (currentSong.duration == duration) return;
      final newMediaItem = currentSong.copyWith(duration: duration);
      queue.value[currentIndex] = newMediaItem;
      mediaItem.add(newMediaItem);
    });
  }

  @override
  Future<void> addQueueItems(List<MediaItem> mediaItems) async {
    // notify system
    final newQueue = queue.value..addAll(mediaItems);
    queue.add(newQueue);

    if (shuffleModeEnabled) {
      final mediaItemsIds = mediaItems.toList().map((item) => item.id).toList();
      final notPlayedshuffledQueue = shuffledQueue.isNotEmpty
          ? shuffledQueue.toList().sublist(currentShuffleIndex + 1)
          : shuffledQueue;
      notPlayedshuffledQueue.addAll(mediaItemsIds);
      notPlayedshuffledQueue.shuffle();
      shuffledQueue.replaceRange(
          currentShuffleIndex, shuffledQueue.length, notPlayedshuffledQueue);
    }
    if (_player.playing && !isSongLoading) {
      _checkQueueAndSchedulePreload();
    }
  }

  @override
  Future<void> updateQueue(List<MediaItem> queue) async {
    final newQueue = List<MediaItem>.from(queue);
    this.queue.add(newQueue);
  }

  @override
  Future<void> addQueueItem(MediaItem mediaItem) async {
    if (shuffleModeEnabled) {
      shuffledQueue.add(mediaItem.id);
    }

    // notify system
    final newQueue = queue.value..add(mediaItem);
    queue.add(newQueue);
    if (_player.playing && !isSongLoading) {
      _checkQueueAndSchedulePreload();
    }
  }

  AudioSource _createAudioSource(MediaItem mediaItem, {bool bypassProxy = false}) {
    final url = (mediaItem.extras?['url'] ?? '') as String;
    isPlayingUsingLockCachingSource = false;
    if (url.startsWith("http")) {
      if (!bypassProxy && StreamProxy.isRunning && !GetPlatform.isDesktop) {
        final totalSize = (mediaItem.extras?['size'] as int?) ?? 0;
        final codec = (mediaItem.extras?['codec'] as String?) ?? 'mp4a';
        final mimeType = codec.contains('opus') ? 'audio/webm' : 'audio/mp4';
        final proxyUrl = StreamProxy.getProxyUrl(
          songId: mediaItem.id,
          originalUrl: url,
          totalSize: totalSize,
          mimeType: mimeType,
          title: mediaItem.title,
          artist: mediaItem.artist,
        );
        return AudioSource.uri(
          Uri.parse(proxyUrl),
          tag: mediaItem,
        );
      }
      return AudioSource.uri(
        Uri.parse(url),
        headers: {
          'User-Agent': StreamProxy.resolveUserAgent(url),
          'Accept-Encoding': 'identity',
          'Accept': '*/*',
        },
        tag: mediaItem,
      );
    } else {
      final cleanPath = url.replaceFirst("file://", "");
      return AudioSource.file(
        cleanPath,
        tag: mediaItem,
      );
    }
  }

  @override
  // ignore: avoid_renaming_method_parameters
  Future<void> removeQueueItem(MediaItem mediaItem_) async {
    if (shuffleModeEnabled) {
      final id = mediaItem_.id;
      final itemIndex = shuffledQueue.indexOf(id);
      if (currentShuffleIndex > itemIndex) {
        currentShuffleIndex -= 1;
      }
      shuffledQueue.remove(id);
    }

    final currentQueue = queue.value;
    final currentSong = mediaItem.value;
    final itemIndex = currentQueue.indexOf(mediaItem_);
    if (currentIndex > itemIndex) {
      currentIndex -= 1;
    }
    currentQueue.remove(mediaItem_);
    queue.add(currentQueue);
    mediaItem.add(currentSong);
  }

  @override
  Future<void> play() async {
    if (currentSongUrl == null) {
      await customAction("playByIndex", {'index': currentIndex});
      return;
    }
    await _player.play();
  }


  @override
  Future<void> pause() {
    _preloadScheduler.onBufferingOrPause(cancelTimer: () => _stablePlaybackTimer?.cancel());
    AudioChunkPreloader.cancelActivePrefetch(reason: 'playback paused');
    return _player.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    _lastSeekTargetPosition = position;
    _lastSeekTimestamp = DateTime.now();
    final songId = (currentIndex != null && currentIndex >= 0 && currentIndex < queue.value.length)
        ? queue.value[currentIndex].id
        : 'unknown';
    traceLog('[Seek] Seeking to ${position.inMilliseconds}ms in "$songId". Priority: active playback');
    _preloadScheduler.onSeekStarted(cancelTimer: () => _stablePlaybackTimer?.cancel());
    AudioChunkPreloader.cancelActivePrefetch(reason: 'seek initiated');
    final sw = Stopwatch()..start();
    try {
      await _player.seek(position);
      sw.stop();
      traceLog('[Seek] Seek to ${position.inMilliseconds}ms completed in ${sw.elapsedMilliseconds}ms. Awaiting stable READY+PLAYING state...');
    } catch (e) {
      sw.stop();
      traceLog('[Seek] Seek error after ${sw.elapsedMilliseconds}ms: $e');
      rethrow;
    } finally {
      _scheduleCurrentSongBackgroundCache();
      final nextIdx = _peekNextSongIndex();
      final nextSongId = (nextIdx != null && nextIdx < queue.value.length)
          ? queue.value[nextIdx].id
          : null;
      _preloadScheduler.onSeekCompleted(
        isPlaying: _player.playing,
        isReady: _player.processingState == ProcessingState.ready,
        isSongLoading: isSongLoading,
        nextSongId: nextSongId,
        isTimerActive: _stablePlaybackTimer?.isActive ?? false,
        cancelTimer: () => _stablePlaybackTimer?.cancel(),
        scheduleTimer: (duration, targetSongId) => _startStableTimer(duration, targetSongId),
      );
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= queue.value.length) return;
    await customAction("playByIndex", {'index': index});
  }

  int _getNextSongIndex() {
    if (queue.value.isEmpty) return 0;

    if (shuffleModeEnabled && shuffledQueue.isNotEmpty) {
      final int maxSteps = shuffledQueue.length;
      for (int step = 0; step < maxSteps; step++) {
        if (currentShuffleIndex + 1 >= shuffledQueue.length) {
          shuffledQueue.shuffle();
          currentShuffleIndex = 0;
        } else {
          currentShuffleIndex += 1;
        }
        final candidateIdx = queue.value
            .indexWhere((item) => item.id == shuffledQueue[currentShuffleIndex]);
        if (candidateIdx == -1 || candidateIdx == currentIndex) continue;
        if (!_isDeviceOffline ||
            SmartAudioCacheManager()
                .isSongLocallyCachedSync(queue.value[candidateIdx].id)) {
          return candidateIdx;
        }
      }
      return currentIndex;
    }

    if (queue.value.length > currentIndex + 1) {
      if (_isDeviceOffline) {
        for (int i = currentIndex + 1; i < queue.value.length; i++) {
          if (SmartAudioCacheManager()
              .isSongLocallyCachedSync(queue.value[i].id)) {
            return i;
          }
        }
        // Wrap around to earlier cached songs in queue when offline
        for (int i = 0; i < currentIndex; i++) {
          if (SmartAudioCacheManager()
              .isSongLocallyCachedSync(queue.value[i].id)) {
            return i;
          }
        }
        return currentIndex;
      }
      return currentIndex + 1;
    } else if (queueLoopModeEnabled || _isDeviceOffline) {
      if (_isDeviceOffline) {
        for (int i = 0; i < currentIndex; i++) {
          if (SmartAudioCacheManager()
              .isSongLocallyCachedSync(queue.value[i].id)) {
            return i;
          }
        }
        return currentIndex;
      }
      return 0;
    } else {
      return currentIndex;
    }
  }

  int? _peekNextSongIndex() {
    return PlaybackPreloader.peekNextSongIndex(
      queue: queue.value,
      currentIndex: currentIndex,
      shuffledQueue: shuffledQueue,
      shuffleModeEnabled: shuffleModeEnabled,
      currentShuffleIndex: currentShuffleIndex,
      queueLoopModeEnabled: queueLoopModeEnabled,
    );
  }

  int? _peekSongIndexAtOffset(int stepsAhead) {
    if (stepsAhead <= 1) return _peekNextSongIndex();
    final q = queue.value;
    if (q.isEmpty || currentIndex == null) return null;
    final int currIdx = currentIndex is int ? currentIndex : 0;
    if (currIdx < 0 || currIdx >= q.length) return null;

    if (shuffleModeEnabled) {
      if (shuffledQueue.isEmpty) return null;
      int targetShuffle = currentShuffleIndex + stepsAhead;
      if (targetShuffle >= shuffledQueue.length) {
        if (queueLoopModeEnabled && shuffledQueue.length > stepsAhead) {
          targetShuffle = targetShuffle % shuffledQueue.length;
        } else {
          return null;
        }
      }
      final targetId = shuffledQueue[targetShuffle];
      final idx = q.indexWhere((item) => item.id == targetId);
      return (idx != -1 && idx != currIdx) ? idx : null;
    }

    int target = currIdx + stepsAhead;
    if (target < q.length) {
      return target;
    } else if (queueLoopModeEnabled && q.length > stepsAhead) {
      return target % q.length;
    }
    return null;
  }

  void _checkQueueAndSchedulePreload() {
    final nextIdx = _peekNextSongIndex();
    final nextSongId = (nextIdx != null && nextIdx < queue.value.length)
        ? queue.value[nextIdx].id
        : 'none';
    if (nextSongId != 'none') {
      AudioChunkPreloader.clearIfNot(nextSongId);
    } else {
      AudioChunkPreloader.clear();
    }
    _scheduleStablePlaybackPreload();
  }

  void _scheduleStablePlaybackPreload() {
    if (_isSeekInProgress) {
      traceLog('[Preload] Postponed scheduling: Seek is currently in-flight');
      return;
    }

    final nextIdx = _peekNextSongIndex();
    final nextSongId = (nextIdx != null && nextIdx < queue.value.length)
        ? queue.value[nextIdx].id
        : 'none';

    _preloadScheduler.schedule(
      nextSongId: nextSongId,
      isTimerActive: _stablePlaybackTimer?.isActive ?? false,
      cancelTimer: () => _stablePlaybackTimer?.cancel(),
      scheduleTimer: (duration, targetSongId) => _startStableTimer(duration, targetSongId),
    );
  }

  void _startStableTimer(Duration debounceDuration, String targetSongId) {
    final debounceType = debounceDuration == postSeekDebounceDuration
        ? 'post-seek'
        : 'normal';
    traceLog('[Preload] Scheduling $debounceType debounce (target: "$targetSongId")...');

    _stablePlaybackTimer = Timer(debounceDuration, () {
      _preloadScheduler.onTimerFired();
      if (_player.playing &&
          _player.processingState == ProcessingState.ready &&
          !isSongLoading &&
          !_isSeekInProgress) {
        // Golden Rule 1 first: cache current song completely before next-track prefetch
        _scheduleCurrentSongBackgroundCache();
      } else {
        traceLog('[Preload] Timer fired but player is not in stable playing state (playing: ${_player.playing}, state: ${_player.processingState}, loading: $isSongLoading, seeking: $_isSeekInProgress)');
      }
    });
  }

  void _scheduleCurrentSongBackgroundCache() {
    _backgroundCacheTimer?.cancel();
    // Wait 3.5s after steady playback so initial ExoPlayer buffer gets 100% priority
    _backgroundCacheTimer = Timer(const Duration(milliseconds: 3500), () {
      if (_player.playing &&
          _player.processingState == ProcessingState.ready &&
          !isSongLoading &&
          !_isSeekInProgress) {
        _triggerCurrentSongBackgroundCache();
      }
    });
  }

  void _scheduleWifiAutoCache() {
    _wifiAutoCacheTimer?.cancel();
    if (!_lastConnectivity.contains(ConnectivityResult.wifi) || _isDeviceOffline) {
      return;
    }
    _wifiAutoCacheTimer = Timer(const Duration(seconds: 12), () {
      _runWifiAutoCache();
    });
  }

  Future<void> _runWifiAutoCache() async {
    try {
      if (!Hive.isBoxOpen('AppPrefs')) return;
      final appPrefs = Hive.box('AppPrefs');
      final cacheEnabled = appPrefs.get('cacheSongs') ?? true;
      final wifiAutoCache = appPrefs.get('wifiAutoCacheEnabled') ?? true;
      if (!cacheEnabled || !wifiAutoCache) return;
      if (!_lastConnectivity.contains(ConnectivityResult.wifi) || _isDeviceOffline) {
        return;
      }
      if (!_player.playing ||
          _player.processingState != ProcessingState.ready ||
          isSongLoading ||
          _isSeekInProgress ||
          StreamProxy.hasActiveUpstreamFetch) {
        return;
      }

      final playingSongId = mediaItem.value?.id;
      if (playingSongId != null &&
          _cachedRuleTriggeredForSongId != playingSongId &&
          !SmartAudioCacheManager().isSongLocallyCachedSync(playingSongId)) {
        // Don't interrupt the currently playing track's background completion
        return;
      }

      // Only auto-cache library/favorite candidates once the active song has already started/cached cleanly
      final candidates = SmartAudioCacheManager().getTopAutoCacheCandidates(limit: 2);
      if (candidates.isEmpty) return;

      for (final songId in candidates) {
        if (songId == playingSongId) continue;
        if (!_lastConnectivity.contains(ConnectivityResult.wifi) ||
            _isDeviceOffline ||
            isSongLoading ||
            _isSeekInProgress ||
            StreamProxy.hasActiveUpstreamFetch ||
            !_player.playing) {
          break;
        }
        if (SmartAudioCacheManager().isSongLocallyCachedSync(songId)) continue;

        final streamInfo = await checkNGetUrl(songId);
        if (!streamInfo.playable || streamInfo.audio == null) continue;
        if (!_lastConnectivity.contains(ConnectivityResult.wifi) ||
            _isDeviceOffline ||
            isSongLoading ||
            _isSeekInProgress ||
            StreamProxy.hasActiveUpstreamFetch) {
          break;
        }

        final audioObj = streamInfo.audio!;
        final codec = audioObj.audioCodec.toString();
        final mimeType = codec.contains('opus') ? 'audio/webm' : 'audio/mp4';

        await SmartAudioCacheManager().completeCurrentSongCache(
          songId: songId,
          audioUrl: audioObj.url,
          totalSize: audioObj.size,
          mimeType: mimeType,
          shouldYieldBandwidth: () =>
              StreamProxy.hasActiveUpstreamFetch ||
              _isSeekInProgress ||
              isSongLoading ||
              !_lastConnectivity.contains(ConnectivityResult.wifi) ||
              !_player.playing,
        );
      }
    } catch (e) {
      printERROR('Error in _runWifiAutoCache: $e');
    }
  }

  void _triggerCurrentSongBackgroundCache() async {
    try {
      final current = mediaItem.value;
      if (current == null) return;
      final rawUrl = (current.extras?['url'] ?? '') as String;

      // If current song is already local/cached/downloaded, immediately satisfy Golden Rules 2 & 3!
      if (rawUrl.isEmpty ||
          rawUrl.startsWith('file://') ||
          await SmartAudioCacheManager().getCachedAudioPath(current.id) != null ||
          (Hive.isBoxOpen('SongDownloads') &&
              Hive.box('SongDownloads').containsKey(current.id))) {
        await _onCurrentSongFullyCached(current.id);
        return;
      }

      final cacheEnabled = Hive.box('AppPrefs').get('cacheSongs') ?? true;
      if (!cacheEnabled) {
        // Still allow next-song chunk prefetch when user explicitly disabled disk caching
        await _onCurrentSongFullyCached(current.id);
        return;
      }

      final int totalSize = (current.extras?['size'] as int?) ?? 0;
      final String codec = (current.extras?['codec'] as String?) ?? 'mp4a';
      final String mimeType = codec.contains('opus') ? 'audio/webm' : 'audio/mp4';

      await SmartAudioCacheManager().completeCurrentSongCache(
        songId: current.id,
        audioUrl: rawUrl,
        totalSize: totalSize,
        mimeType: mimeType,
        title: current.title,
        artist: current.artist,
        shouldYieldBandwidth: () =>
            StreamProxy.hasActiveUpstreamFetch ||
            _isSeekInProgress ||
            !_player.playing,
        onCached: _onCurrentSongFullyCached,
      );
    } catch (e) {
      printERROR('Error in _triggerCurrentSongBackgroundCache: $e');
    }
  }

  Future<void> _preloadNextTrackAndChunk() async {
    // 1. Guard: Only preload when player is actively playing and ready
    if (isSongLoading || !_player.playing || _player.processingState != ProcessingState.ready) {
      return;
    }

    // 2. Guard: Loop mode on single song repeats the current track, no next track needed
    if (loopModeEnabled) {
      traceLog('[Preload] Skipped: Single-track loop mode is active');
      return;
    }

    final nextIndex = _peekNextSongIndex();
    if (nextIndex == null || nextIndex < 0 || nextIndex >= queue.value.length) {
      traceLog('[Preload] Skipped: No upcoming track in queue to preload');
      return;
    }

    final nextSong = queue.value[nextIndex];
    final songId = nextSong.id;

    if (songId.isEmpty || songId == 'none' || songId == 'null') {
      traceLog('[Preload] Skipped: Invalid song ID "$songId" at queue index $nextIndex');
      return;
    }

    // 3. Guard: Local downloads and offline cache don't need network prefetching
    if (Hive.isBoxOpen("SongDownloads") && Hive.box("SongDownloads").containsKey(songId)) {
      traceLog('[Preload] Skipped chunk prefetch: "$songId" is downloaded locally');
      return;
    }
    if (Hive.isBoxOpen("SongsCache") && Hive.box("SongsCache").containsKey(songId)) {
      traceLog('[Preload] Skipped chunk prefetch: "$songId" is cached offline');
      return;
    }

    // Ensure memory only holds the next upcoming track
    AudioChunkPreloader.clearIfNot(songId);

    if (AudioChunkPreloader.hasChunk(songId)) {
      traceLog('[Preload] Chunk for next track "$songId" (${nextSong.title}) is already cached');
      return;
    }

    if (_inFlightPreloads.contains(songId)) {
      traceLog('[Preload] Skipped: Preload for "$songId" is already in-flight');
      return;
    }

    final int currentSeq = ++_preloadRequestSeq;
    _inFlightPreloads.add(songId);
    final sw = Stopwatch()..start();

    try {
      // Step A: Resolve or reuse stream metadata
      traceLog('[Preload] Resolving stream metadata for next track "${nextSong.title}" ($songId)...');
      final streamInfo = await checkNGetUrl(songId);
      sw.stop();

      // Ensure playback state hasn't advanced or changed during the network request
      if (currentSeq != _preloadRequestSeq || !_player.playing || isSongLoading) {
        traceLog('[Preload] Discarded: Playback state advanced during metadata resolution');
        return;
      }

      if (!streamInfo.playable || streamInfo.audio == null) {
        traceLog('[Preload] Could not resolve stream URL for "${nextSong.title}" ($songId)');
        return;
      }

      final audioObj = streamInfo.audio!;
      final audioUrl = audioObj.url;
      final totalSize = audioObj.size;
      final codec = audioObj.audioCodec.toString();
      final mimeType = codec.contains('opus') ? 'audio/webm' : 'audio/mp4';

      if (!audioUrl.startsWith('http') || isExpired(url: audioUrl)) {
        traceLog('[Preload] Stream URL for "$songId" is invalid or expired');
        return;
      }

      // Step B: Prefetch 256 KB first audio chunk
      traceLog('[Preload] Prefetching first 256 KB audio chunk for "${nextSong.title}" ($songId)...');
      final prefetchSuccess = await AudioChunkPreloader.prefetchChunk(
        songId: songId,
        url: audioUrl,
        totalSize: totalSize,
        mimeType: mimeType,
        userAgent: StreamProxy.resolveUserAgent(audioUrl),
        isUrlExpired: (url) => isExpired(url: url),
      );

      if (prefetchSuccess) {
        // Persist prefetched chunk to disk so partial/offline replay works cleanly
        final chunk = AudioChunkPreloader.getChunk(songId);
        if (chunk != null) {
          await SmartAudioCacheManager().persistPrefetchedStartChunk(
            songId: songId,
            bytes: chunk.bytes,
            totalSize: totalSize,
            mimeType: mimeType,
            url: audioUrl,
          );
        }
        // Pre-register with StreamProxy so proxy URL is ready immediately
        if (StreamProxy.isRunning && !GetPlatform.isDesktop) {
          StreamProxy.getProxyUrl(
            songId: songId,
            originalUrl: audioUrl,
            totalSize: totalSize,
            mimeType: mimeType,
            title: nextSong.title,
            artist: nextSong.artist,
          );
        }
        traceLog('[Preload] Successfully cached 256 KB chunk for "${nextSong.title}" ($songId)');
      }
    } catch (e) {
      traceLog('[Preload] Error during next track prefetch: $e');
    } finally {
      _inFlightPreloads.remove(songId);
    }
  }

  int _getPrevSongIndex() {
    if (queue.value.isEmpty) return 0;

    if (shuffleModeEnabled && shuffledQueue.isNotEmpty) {
      final int maxSteps = shuffledQueue.length;
      for (int step = 0; step < maxSteps; step++) {
        if (currentShuffleIndex - 1 < 0) {
          shuffledQueue.shuffle();
          currentShuffleIndex = shuffledQueue.length - 1;
        } else {
          currentShuffleIndex -= 1;
        }
        final candidateIdx = queue.value
            .indexWhere((item) => item.id == shuffledQueue[currentShuffleIndex]);
        if (candidateIdx == -1 || candidateIdx == currentIndex) continue;
        if (!_isDeviceOffline ||
            SmartAudioCacheManager()
                .isSongLocallyCachedSync(queue.value[candidateIdx].id)) {
          return candidateIdx;
        }
      }
      return currentIndex;
    }

    if (currentIndex - 1 >= 0) {
      if (_isDeviceOffline) {
        for (int i = currentIndex - 1; i >= 0; i--) {
          if (SmartAudioCacheManager()
              .isSongLocallyCachedSync(queue.value[i].id)) {
            return i;
          }
        }
        return currentIndex;
      }
      return currentIndex - 1;
    } else {
      return currentIndex;
    }
  }

  @override
  Future<void> skipToNext() async {
    int index = _getNextSongIndex();
    if (index == currentIndex && _isDeviceOffline) {
      final currentId = (currentIndex >= 0 && currentIndex < queue.value.length)
          ? queue.value[currentIndex].id
          : mediaItem.value?.id;
      final existingIds = queue.value.map((e) => e.id).toSet();
      final additional = SmartAudioCacheManager()
          .getOfflinePlayableSongs(excludeSongId: currentId)
          .where((s) => !existingIds.contains(s.id))
          .toList();
      if (additional.isNotEmpty) {
        await addQueueItems(additional);
        index = _getNextSongIndex();
      }
    }
    if (index != currentIndex && index >= 0 && index < queue.value.length) {
      await customAction("playByIndex", {'index': index});
    } else {
      _player.seek(Duration.zero);
      _player.pause();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (_player.position.inMilliseconds > 5000) {
      _player.seek(Duration.zero);
      return;
    }
    final index = _getPrevSongIndex();
    if (index != currentIndex) {
      await customAction("playByIndex", {'index': index});
    }
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    if (repeatMode == AudioServiceRepeatMode.none) {
      loopModeEnabled = false;
    } else {
      loopModeEnabled = true;
    }
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    if (shuffleMode == AudioServiceShuffleMode.none) {
      shuffleModeEnabled = false;
      shuffledQueue.clear();
    } else {
      _shuffleCmd(currentIndex);
      shuffleModeEnabled = true;
    }
  }

  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    switch (name) {

      case 'dispose':
        _wifiAutoCacheTimer?.cancel();
        _connectivitySubscription?.cancel();
        await _player.dispose();
        super.stop();
        break;

      case 'playByIndex':
        _backgroundCacheTimer?.cancel();
        _wifiAutoCacheTimer?.cancel();
        _preloadScheduler.onTrackTransition(cancelTimer: () => _stablePlaybackTimer?.cancel());
        AudioChunkPreloader.cancelActivePrefetch(reason: 'playByIndex track transition');
        _positionBeforeNetworkInterruption = Duration.zero;
        _wasPlayingBeforeNetworkInterruption = false;
        _cachedRuleTriggeredForSongId = null;
        final int thisRequestSeq = ++_playRequestSeq;
        _isTransitioningTrack = true;
        isSongLoading = true;
        final songIndex = extras!['index'];
        currentIndex = songIndex;
        var currentSong = queue.value[currentIndex];
        final isFav = Hive.isBoxOpen("LIBFAV") && Hive.box("LIBFAV").containsKey(currentSong.id);
        SmartAudioCacheManager().recordSongPlay(currentSong.id, isFavorite: isFav);
        final isNewUrlReq = extras['newUrl'] ?? false;
        final bool restoreSession = extras['restoreSession'] ?? false;

        // Overlap stream URL lookup with stopping the previous track
        final futureStreamInfo = checkNGetUrl(currentSong.id, generateNewUrl: isNewUrlReq);

        // Stop ExoPlayer cleanly before cancelling previous StreamProxy sockets so no stale socket error fires
        if (_player.playing || _player.processingState != ProcessingState.idle) {
          try {
            await _player.stop();
          } catch (_) {}
        }
        if (thisRequestSeq != _playRequestSeq || songIndex != currentIndex) {
          return;
        }
        SmartAudioCacheManager().cancelIfDifferentSong(currentSong.id);
        StreamProxy.cancelSessionsForOtherSongs(currentSong.id);

        final trace = (PlaybackTracker.activeTrace != null &&
                PlaybackTracker.activeTrace!.songId == currentSong.id &&
                !PlaybackTracker.activeTrace!.isSummaryPrinted)
            ? PlaybackTracker.activeTrace!
            : PlaybackTracker.startTrace(
                songId: currentSong.id,
                songTitle: currentSong.title,
                trigger: 'playByIndex',
              );
        trace.markResolutionStart();

        playbackState.add(playbackState.value
            .copyWith(processingState: AudioProcessingState.loading));
        mediaItem.add(currentSong);

        // Check if cached first for instant response without debouncing
        final songsUrlCacheBox = Hive.box("SongsUrlCache");
        final bool isCached = !isNewUrlReq &&
            songsUrlCacheBox.containsKey(currentSong.id) &&
            songsUrlCacheBox.get(currentSong.id) is Map &&
            !isExpired(
                url: (songsUrlCacheBox.get(currentSong.id)['highQualityAudio']?['url'] ??
                        songsUrlCacheBox.get(currentSong.id)['lowQualityAudio']?['url'])
                    ?.toString());

        final streamInfo = await futureStreamInfo;
        trace.markResolutionEnd(
          cacheHit: isCached,
          source: isCached ? 'SongsUrlCache (Hive)' : 'YouTube InnerTube API',
        );

        if (thisRequestSeq != _playRequestSeq || songIndex != currentIndex) {
          return;
        } else if (!streamInfo.playable || streamInfo.audio == null) {
          currentSongUrl = null;
          isSongLoading = false;
          _isTransitioningTrack = false;
          Get.find<PlayerController>().notifyPlayError(streamInfo.statusMSG);
          playbackState.add(playbackState.value.copyWith(
              processingState: AudioProcessingState.error,
              errorCode: 404,
              errorMessage: streamInfo.statusMSG));
          return;
        }
        final audioObj = streamInfo.audio!;
        if (currentSong.extras == null) {
          currentSong = currentSong.copyWith(extras: {
            'url': audioObj.url,
            'size': audioObj.size,
            'codec': audioObj.audioCodec.toString(),
          });
        } else {
          currentSong.extras!['url'] = audioObj.url;
          currentSong.extras!['size'] = audioObj.size;
          currentSong.extras!['codec'] = audioObj.audioCodec.toString();
        }
        currentSongUrl = audioObj.url;
        mediaItem.add(currentSong);
        playbackState
            .add(playbackState.value.copyWith(queueIndex: currentIndex));
        if (!GetPlatform.isDesktop && !StreamProxy.isRunning) {
          await StreamProxy.ensureStarted();
        }
        trace.markSetSourceStart();
        try {
          await _player
              .setAudioSource(_createAudioSource(currentSong))
              .timeout(const Duration(seconds: 12));
        } catch (e) {
          if (thisRequestSeq != _playRequestSeq || songIndex != currentIndex) {
            return;
          }
          isSongLoading = false;
          _isTransitioningTrack = false;
          await _handlePlaybackError(e);
          return;
        }
        trace.markSetSourceEnd();

        if (thisRequestSeq != _playRequestSeq || songIndex != currentIndex) {
          return;
        }

        if (_player.duration != null) {
          currentSong = currentSong.copyWith(duration: _player.duration);
          queue.value[currentIndex] = currentSong;
          mediaItem.add(currentSong);
        }

        isSongLoading = false;
        _isTransitioningTrack = false;
        if (loudnessNormalizationEnabled && GetPlatform.isAndroid) {
          _normalizeVolume(audioObj.loudnessDb);
        }

        if (restoreSession) {
          if (!GetPlatform.isDesktop) {
            final position = extras['position'];
            await _player.seek(
              Duration(
                milliseconds: position,
              ),
            );
          }
        } else {
          await _player.play();
        }
        _scheduleStablePlaybackPreload();
        _scheduleCurrentSongBackgroundCache();
        _scheduleWifiAutoCache();
        break;

      case 'checkWithCacheDb':
        if (isPlayingUsingLockCachingSource) {
          final song = extras!['mediaItem'] as MediaItem;
          final songsCacheBox = Hive.box("SongsCache");
          if (!songsCacheBox.containsKey(song.id) &&
              await File("$_cacheDir/cachedSongs/${song.id}.mp3").exists()) {
            song.extras!['url'] = currentSongUrl;
            song.extras!['date'] = DateTime.now().millisecondsSinceEpoch;
            final dbStreamData = Hive.box("SongsUrlCache").get(song.id);
            final jsonData = MediaItemBuilder.toJson(song);
            jsonData['duration'] = _player.duration!.inSeconds;
            // playbility status and info
            jsonData['streamInfo'] = dbStreamData != null
                ? [
                    true,
                    dbStreamData[
                        Hive.box('AppPrefs').get('streamingQuality') == 0
                            ? 'lowQualityAudio'
                            : "highQualityAudio"]
                  ]
                : null;
            songsCacheBox.put(song.id, jsonData);
            LibrarySongsController librarySongsController =
                Get.find<LibrarySongsController>();
            if (!librarySongsController.isClosed) {
              librarySongsController.librarySongsList.value =
                  librarySongsController.librarySongsList.toList() + [song];
            }
          }
        }
        break;

      case 'setSourceNPlay':
        _backgroundCacheTimer?.cancel();
        _wifiAutoCacheTimer?.cancel();
        _preloadScheduler.onTrackTransition(cancelTimer: () => _stablePlaybackTimer?.cancel());
        AudioChunkPreloader.cancelActivePrefetch(reason: 'setSourceNPlay track transition');
        _positionBeforeNetworkInterruption = Duration.zero;
        _wasPlayingBeforeNetworkInterruption = false;
        _cachedRuleTriggeredForSongId = null;
        final int thisRequestSeq = ++_playRequestSeq;
        _isTransitioningTrack = true;
        isSongLoading = true;
        var currMed = (extras!['mediaItem'] as MediaItem);
        final isFav = Hive.isBoxOpen("LIBFAV") && Hive.box("LIBFAV").containsKey(currMed.id);
        SmartAudioCacheManager().recordSongPlay(currMed.id, isFavorite: isFav);

        // Start resolving stream URL immediately while stopping previous player
        final futureStreamInfo = checkNGetUrl(currMed.id);

        // Stop ExoPlayer cleanly before cancelling previous StreamProxy sockets
        if (_player.playing || _player.processingState != ProcessingState.idle) {
          try {
            await _player.stop();
          } catch (_) {}
        }
        if (thisRequestSeq != _playRequestSeq) {
          return;
        }
        SmartAudioCacheManager().cancelIfDifferentSong(currMed.id);
        StreamProxy.cancelSessionsForOtherSongs(currMed.id);

        final trace = (PlaybackTracker.activeTrace != null &&
                PlaybackTracker.activeTrace!.songId == currMed.id &&
                !PlaybackTracker.activeTrace!.isSummaryPrinted)
            ? PlaybackTracker.activeTrace!
            : PlaybackTracker.startTrace(
                songId: currMed.id,
                songTitle: currMed.title,
                trigger: 'setSourceNPlay',
              );
        trace.markResolutionStart();

        final songsUrlCacheBox = Hive.box("SongsUrlCache");
        final bool isCached = songsUrlCacheBox.containsKey(currMed.id) &&
            songsUrlCacheBox.get(currMed.id) is Map &&
            !isExpired(
                url: (songsUrlCacheBox.get(currMed.id)['highQualityAudio']?['url'] ??
                        songsUrlCacheBox.get(currMed.id)['lowQualityAudio']?['url'])
                    ?.toString());

        currentIndex = 0;
        mediaItem.add(currMed);
        if (queue.value.isEmpty || queue.value.first.id != currMed.id) {
          queue.add([currMed]);
        }
        final streamInfo = (await futureStreamInfo);
        trace.markResolutionEnd(
          cacheHit: isCached,
          source: isCached ? 'SongsUrlCache (Hive)' : 'YouTube InnerTube API',
        );

        if (thisRequestSeq != _playRequestSeq || mediaItem.value?.id != currMed.id) {
          return;
        }
        if (!streamInfo.playable || streamInfo.audio == null) {
          currentSongUrl = null;
          isSongLoading = false;
          _isTransitioningTrack = false;
          Get.find<PlayerController>().notifyPlayError(streamInfo.statusMSG);
          playbackState.add(playbackState.value
              .copyWith(processingState: AudioProcessingState.error));
          return;
        }
        final audioObj = streamInfo.audio!;
        if (currMed.extras == null) {
          currMed = currMed.copyWith(extras: {
            'url': audioObj.url,
            'size': audioObj.size,
            'codec': audioObj.audioCodec.toString(),
          });
        } else {
          currMed.extras!['url'] = audioObj.url;
          currMed.extras!['size'] = audioObj.size;
          currMed.extras!['codec'] = audioObj.audioCodec.toString();
        }
        currentSongUrl = audioObj.url;
        mediaItem.add(currMed);

        if (!GetPlatform.isDesktop && !StreamProxy.isRunning) {
          await StreamProxy.ensureStarted();
        }
        trace.markSetSourceStart();
        try {
          await _player
              .setAudioSource(_createAudioSource(currMed))
              .timeout(const Duration(seconds: 12));
        } catch (e) {
          if (thisRequestSeq != _playRequestSeq || mediaItem.value?.id != currMed.id) {
            return;
          }
          isSongLoading = false;
          _isTransitioningTrack = false;
          await _handlePlaybackError(e);
          return;
        }
        trace.markSetSourceEnd();

        if (thisRequestSeq != _playRequestSeq || mediaItem.value?.id != currMed.id) {
          return;
        }

        if (_player.duration != null) {
          currMed = currMed.copyWith(duration: _player.duration);
          if (queue.value.isNotEmpty && queue.value[0].id == currMed.id) {
            queue.value[0] = currMed;
          }
          mediaItem.add(currMed);
        }

        isSongLoading = false;
        _isTransitioningTrack = false;

        // Normalize audio
        if (loudnessNormalizationEnabled && GetPlatform.isAndroid) {
          _normalizeVolume(audioObj.loudnessDb);
        }

        await _player.play();
        _scheduleStablePlaybackPreload();
        _scheduleCurrentSongBackgroundCache();
        _scheduleWifiAutoCache();
        break;

      case 'preResolveSong':
        final target = extras?['mediaItem'] as MediaItem?;
        if (target != null && target.id.isNotEmpty) {
          checkNGetUrl(target.id)
              .catchError((_) => HMStreamingData(playable: false, statusMSG: ''));
        }
        break;

      case 'prewarmSongs':
        final songs = (extras?['songs'] as List?)?.whereType<MediaItem>().toList() ?? [];
        final prefetchFirstChunk = (extras?['prefetchFirstChunk'] as bool?) ?? false;
        _prewarmVisibleSongs(songs, prefetchFirstChunk: prefetchFirstChunk);
        break;

      case 'toggleSkipSilence':
        final enable = (extras!['enable'] as bool);
        await _player.setSkipSilenceEnabled(enable);
        break;

      case 'toggleLoudnessNormalization':
        loudnessNormalizationEnabled = (extras!['enable'] as bool);
        if (!loudnessNormalizationEnabled) {
          _player.setVolume(1.0);
          return;
        }

        if (loudnessNormalizationEnabled) {
          try {
            final currentSongId = (queue.value[currentIndex]).id;
            if (Hive.box("SongsUrlCache").containsKey(currentSongId)) {
              final songJson = Hive.box("SongsUrlCache").get(currentSongId);
              _normalizeVolume((songJson)["highQualityAudio"]["loudnessDb"]);
              return;
            }

            if (Hive.box("SongDownloads").containsKey(currentSongId)) {
              final streamInfo =
                  (Hive.box("SongDownloads").get(currentSongId))["streamInfo"];

              _normalizeVolume(
                  streamInfo == null ? 0 : streamInfo[1]["loudnessDb"]);
            }
          } catch (e) {
            printERROR(e);
          }
        }
        break;

      case 'shuffleQueue':
        final currentQueue = queue.value;
        final currentItem = currentQueue[currentIndex];
        currentQueue.remove(currentItem);
        currentQueue.shuffle();
        currentQueue.insert(0, currentItem);
        queue.add(currentQueue);
        mediaItem.add(currentItem);
        currentIndex = 0;
        break;

      case 'reorderQueue':
        final oldIndex = extras!['oldIndex'];
        int newIndex = extras['newIndex'];

        if (oldIndex < newIndex) {
          newIndex--;
        }

        final currentQueue = queue.value;
        final currentItem = currentQueue[currentIndex];
        final item = currentQueue.removeAt(
          oldIndex,
        );
        currentQueue.insert(newIndex, item);
        currentIndex = currentQueue.indexOf(currentItem);
        queue.add(currentQueue);
        mediaItem.add(currentItem);
        break;

      case 'addPlayNextItem':
        final song = extras!['mediaItem'] as MediaItem;
        final currentQueue = queue.value;
        currentQueue.insert(currentIndex + 1, song);
        queue.add(currentQueue);
        if (shuffleModeEnabled) {
          shuffledQueue.insert(currentShuffleIndex + 1, song.id);
        }
        break;

      case 'openEqualizer':
        EqualizerService.openEqualizer(_player.androidAudioSessionId!);
        break;

      case 'saveSession':
        await saveSessionData();
        break;

      case 'setVolume':
        _player.setVolume(extras!['value'] / 100);
        break;

      case 'shuffleCmd':
        final songIndex = extras!['index'];
        _shuffleCmd(songIndex);
        break;

      case 'upadateMediaItemInAudioService':
        //added to update media item from player controller
        final songIndex = extras!['index'];
        currentIndex = songIndex;
        mediaItem.add(queue.value[currentIndex]);
        break;

      case 'toggleQueueLoopMode':
        queueLoopModeEnabled = extras!['enable'];
        break;

      case 'clearQueue':
        customAction("reorderQueue", {'oldIndex': currentIndex, 'newIndex': 0});
        final newQueue = queue.value;
        newQueue.removeRange(1, newQueue.length);
        queue.add(newQueue);
        if (shuffleModeEnabled) {
          shuffledQueue.clear();
          shuffledQueue.add(newQueue[0].id);
          currentShuffleIndex = 0;
        }
        break;
      default:
        break;
    }
  }

  void _shuffleCmd(int index) {
    final queueIds = queue.value.toList().map((item) => item.id).toList();
    final currentSongId = queueIds.removeAt(index);
    queueIds.shuffle();
    queueIds.insert(0, currentSongId);
    shuffledQueue.replaceRange(0, shuffledQueue.length, queueIds);
    currentShuffleIndex = 0;
  }

  void _normalizeVolume(double currentLoudnessDb) {
    double loudnessDifference = -5 - currentLoudnessDb;

    // Converted loudness difference to a volume multiplier
    // We use a factor to convert dB difference to a linear scale
    // 10^(difference / 20) converts dB difference to a linear volume factor
    final volumeAdjustment = pow(10.0, loudnessDifference / 20.0);
    printINFO(
        "loudness:$currentLoudnessDb Normalized volume: $volumeAdjustment");
    _player.setVolume(volumeAdjustment.toDouble().clamp(0, 1.0));
  }

  Future<void> saveSessionData() async {
    if (Get.find<SettingsScreenController>().restorePlaybackSession.isFalse) {
      return;
    }
    final currQueue = queue.value;
    if (currQueue.isNotEmpty) {
      final queueData =
          currQueue.map((e) => MediaItemBuilder.toJson(e)).toList();
      final currIndex = currentIndex ?? 0;
      final position = _player.position.inMilliseconds;
      final prevSessionData = await Hive.openBox("prevSessionData");
      await prevSessionData.clear();
      await prevSessionData.putAll(
          {"queue": queueData, "position": position, "index": currIndex});
      await prevSessionData.close();
      printINFO("Saved session data");
    }
  }

  /// Android Auto
  @override
  Future<List<MediaItem>> getChildren(String parentMediaId,
      [Map<String, dynamic>? options]) async {
    return _mediaLibrary.getByRootId(parentMediaId);
  }

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) {
    return Stream.fromFuture(
            _mediaLibrary.getByRootId(parentMediaId).then((items) => items))
        .map((_) => <String, dynamic>{})
        .shareValue();
  }

  // only for Android Auto
  @override
  Future<void> playFromMediaId(String mediaId,
      [Map<String, dynamic>? extras]) async {
    customEvent.add({
      'eventType': 'playFromMediaId',
      'songId': mediaId,
      'libraryId': extras!['libraryId'],
    });
  }

  @override
  Future<void> onTaskRemoved() async {
    final stopForegroundService =
        Get.find<SettingsScreenController>().stopPlyabackOnSwipeAway.value;
    if (stopForegroundService) {
      await Get.find<HomeScreenController>().cachedHomeScreenData();
      await saveSessionData();
      await stop();
    }
  }

  @override
  Future<void> stop() async {
    await _player.stop();
    return super.stop();
  }

// Work around used [useNewInstanceOfExplode = false] to Fix Connection closed before full header was received issue
  Future<HMStreamingData> checkNGetUrl(String songId,
      {bool generateNewUrl = false,
      bool offlineReplacementUrl = false,
      bool bypassPrimary = false}) async {
    printINFO("Requested id : $songId");

    // 1. Check SmartAudioCache (Instant local playback from Spotify-style LRU cache)
    if (!offlineReplacementUrl) {
      final smartCachedPath =
          await SmartAudioCacheManager().getCachedAudioPath(songId);
      if (smartCachedPath != null && await File(smartCachedPath).exists()) {
        final fileSize = await File(smartCachedPath).length();
        if (fileSize > 1024) {
          printINFO("Got Song from SmartAudioCache ($songId) -> $smartCachedPath (${fileSize ~/ 1024} KB)");
          final cacheAudioPlaceholder = Audio(
              audioCodec: Codec.mp4a,
              bitrate: 128000,
              loudnessDb: 0.0,
              duration: 0,
              size: fileSize,
              url: "file://$smartCachedPath",
              itag: 140);

          return HMStreamingData(
              playable: true,
              statusMSG: "OK",
              lowQualityAudio: cacheAudioPlaceholder,
              highQualityAudio: cacheAudioPlaceholder);
        }
      }
    }

    final songDownloadsBox = Hive.box("SongDownloads");
    if (!offlineReplacementUrl) {
      final songsCacheBox = await Hive.openBox("SongsCache");
      if (songsCacheBox.containsKey(songId)) {
        final cachedEntry = songsCacheBox.get(songId);
        String? realFilePath;
        if (cachedEntry is Map) {
          final streamInfo = cachedEntry["streamInfo"];
          if (streamInfo is List && streamInfo.length > 1 && streamInfo[1] is Map) {
            final rawUrl = (streamInfo[1]['url'] ?? '').toString();
            if (rawUrl.startsWith('file://')) {
              realFilePath = rawUrl.replaceFirst('file://', '');
            } else if (rawUrl.isNotEmpty && !rawUrl.startsWith('http')) {
              realFilePath = rawUrl;
            }
          }
        }
        if (realFilePath == null || !await File(realFilePath).exists()) {
          final legacyPath = "$_cacheDir/cachedSongs/$songId.mp3";
          if (await File(legacyPath).exists()) {
            realFilePath = legacyPath;
          }
        }

        if (realFilePath != null && await File(realFilePath).exists()) {
          final fSize = await File(realFilePath).length();
          if (fSize > 1024) {
            printINFO("Got Song from SongsCache ($songId) -> $realFilePath");
            final cacheAudioPlaceholder = Audio(
                audioCodec: Codec.mp4a,
                bitrate: 128000,
                loudnessDb: 0.0,
                duration: 0,
                size: fSize,
                url: "file://$realFilePath",
                itag: 140);

            return HMStreamingData(
                playable: true,
                statusMSG: "OK",
                lowQualityAudio: cacheAudioPlaceholder,
                highQualityAudio: cacheAudioPlaceholder);
          }
        } else {
          printINFO("Purging phantom SongsCache entry for $songId (file missing on disk)");
          await songsCacheBox.delete(songId);
        }
      }
    }

    if (!offlineReplacementUrl && songDownloadsBox.containsKey(songId)) {
      final song = songDownloadsBox.get(songId);
      final streamInfoJson = song["streamInfo"];
      final path = song['url'];
      var resolvedPath = path;
      if (!await File(resolvedPath).exists()) {
        final fileName = path.split('/').last.split('\\').last;
        final altExt = File("${AppStorageService.externalMusicFolder}/$fileName");
        final altInt = File("${Get.find<SettingsScreenController>().supportDirPath}/Music/$fileName");
        if (await altExt.exists()) {
          resolvedPath = altExt.path;
        } else if (await altInt.exists()) {
          resolvedPath = altInt.path;
        }
      }

      Audio? audio;
      if (streamInfoJson != null && streamInfoJson.isNotEmpty) {
        final json = Map<String, dynamic>.from(streamInfoJson[1]);
        json['url'] = resolvedPath;
        audio = Audio.fromJson(json);
      } else {
        audio = Audio(
            itag: 140,
            audioCodec: Codec.mp4a,
            bitrate: 0,
            duration: 0,
            loudnessDb: 0,
            url: resolvedPath,
            size: 0);
      }

      final streamInfo = HMStreamingData(
          playable: true,
          statusMSG: "OK",
          highQualityAudio: audio,
          lowQualityAudio: audio);

      if (resolvedPath.contains(
          "${Get.find<SettingsScreenController>().supportDirPath}/Music")) {
        return streamInfo;
      }
      //check file access and if file exist in storage
      final status = await PermissionService.getExtStoragePermission();
      if (status && await File(resolvedPath).exists()) {
        return streamInfo;
      }
      //in case file doesnot found in storage, song will be played online
      return checkNGetUrl(songId, offlineReplacementUrl: true);
    }

    // 3. If track is not fully cached locally, use cached connectivity state (avoids per-tap IPC delay)
    final bool isDeviceOffline = _isDeviceOffline;
    if (isDeviceOffline &&
        !AudioChunkPreloader.hasChunk(songId) &&
        !(await SmartAudioCacheManager().hasPartialStartChunk(songId))) {
      printINFO("Cannot stream $songId: Device is offline and song is not cached locally");
      return HMStreamingData(
        playable: false,
        statusMSG: 'Offline: Song is not cached for offline playback',
      );
    }

    //check if song stream url is cached and allocate url accordingly
    final songsUrlCacheBox = Hive.box("SongsUrlCache");
    final qualityIndex = Hive.box('AppPrefs').get('streamingQuality') ?? 1;
    HMStreamingData? streamInfo;
      if (songsUrlCacheBox.containsKey(songId) && !generateNewUrl) {
        try {
          final streamInfoJson = songsUrlCacheBox.get(songId);
          if (streamInfoJson is Map) {
            final highUrl = streamInfoJson['highQualityAudio']?['url'];
            final lowUrl = streamInfoJson['lowQualityAudio']?['url'];
            final testUrl = highUrl ?? lowUrl;
            if (testUrl != null &&
                testUrl.toString().startsWith("http") &&
                !isExpired(url: testUrl.toString())) {
              printINFO("Got cached Url ($songId)");
              streamInfo = HMStreamingData.fromJson(streamInfoJson);
              final candidate = streamInfo.highQualityAudio ?? streamInfo.lowQualityAudio;
              final bool isUnattestedAdaptive = candidate != null &&
                  !isDeviceOffline &&
                  candidate.itag != 18 &&
                  !candidate.url.contains('ratebypass=yes') &&
                  !StreamProvider.isUnwalledAudioOnlyClient(candidate.url);
              if (candidate != null &&
                  (isUnattestedAdaptive ||
                      StreamProvider.isSuspiciousAudioCandidate(
                        itag: candidate.itag,
                        bitrate: candidate.bitrate,
                        size: candidate.size,
                        durationMs: candidate.duration,
                        url: candidate.url,
                      ))) {
                printINFO("Cached stream for ($songId) was unattested/suspicious. Purging from cache.");
                songsUrlCacheBox.delete(songId);
                streamInfo = null;
              }
            } else {
              songsUrlCacheBox.delete(songId);
            }
          }
        } catch (_) {
          streamInfo = null;
        }
      }

      if (isDeviceOffline && (streamInfo == null || !streamInfo.playable)) {
        return HMStreamingData(
          playable: false,
          statusMSG: 'Offline: Song is not cached for offline playback',
        );
      }

      if (streamInfo == null || !streamInfo.playable) {
        try {
          final streamInfoJson = await getStreamInfo(songId, null, bypassPrimary);
          streamInfo = HMStreamingData.fromJson(streamInfoJson);
          if (streamInfo.playable) {
            songsUrlCacheBox.put(songId, streamInfoJson);
          }
        } catch (e) {
          printERROR("getStreamInfo error: $e");
          streamInfo = HMStreamingData(
            playable: false,
            statusMSG: e.toString(),
          );
        }
      }

      streamInfo.setQualityIndex(qualityIndex as int);
      return streamInfo;
  }
}

class UrlError extends Error {
  String message() => 'Unable to fetch url';
}


// for Android Auto
class MediaLibrary {
  static const albumsRootId = 'albums';
  static const songsRootId = 'songs';
  static const favoritesRootId = "LIBFAV";
  static const playlistsRootId = 'playlists';

  Future<List<MediaItem>> getByRootId(String id) async {
    switch (id) {
      case AudioService.browsableRootId:
        return Future.value(getRoot());
      case songsRootId:
        return getLibSongs("SongDownloads");
      case favoritesRootId:
        return getLibSongs("LIBFAV");
      case albumsRootId:
        return getAlbums();
      case playlistsRootId:
        return getPlaylists();
      case AudioService.recentRootId:
        return getLibSongs("LIBRP");
      default:
        return getLibSongs(id);
    }
  }

  List<MediaItem> getRoot() {
    return [
      MediaItem(
        id: songsRootId,
        title: "songs".tr,
        playable: false,
      ),
      MediaItem(
        id: favoritesRootId,
        title: "favorites".tr,
        playable: false,
      ),
      MediaItem(
        id: albumsRootId,
        title: "albums".tr,
        playable: false,
      ),
      MediaItem(
        id: playlistsRootId,
        title: "playlists".tr,
        playable: false,
      ),
    ];
  }

  Future<List<MediaItem>> getAlbums() async {
    final box = await Hive.openBox("LibraryAlbums");
    final albums =
        box.values.map((item) => Album.fromJson(item).toMediaItem()).toList();
    await box.close();
    return albums;
  }

  Future<List<MediaItem>> getPlaylists() async {
    final box = await Hive.openBox("LibraryPlaylists");
    final playlists = [
      ...LibraryPlaylistsController.initPlst.map((e) => e.toMediaItem()),
      ...(box.values
          .map((item) => Playlist.fromJson(item).toMediaItem())
          .toList())
    ];
    await box.close();
    return playlists;
  }

  Future<List<MediaItem>> getLibSongs(String libId) async {
    Box<dynamic> box;
    try {
      box = await Hive.openBox(libId);
    } catch (e) {
      box = await Hive.openBox(libId);
    }
    final songs = box.values.toList().map((e) {
      final song = MediaItemBuilder.fromJson(e);
      return MediaItem(
        id: song.id,
        title: song.title,
        artist: song.artist,
        artUri: song.artUri,
        extras: {"libraryId": libId},
        playable: true,
      );
    }).toList();

    if (!libId.contains("SongDownloads")) {
      await box.close();
    }

    if (libId == "LIBRP") {
      return songs.reversed.toList();
    }

    return songs;
  }
}
