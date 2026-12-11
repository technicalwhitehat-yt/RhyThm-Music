/// Lightweight Playback Timing Telemetry Tracker
/// Measures exact millisecond durations across all 6 playback stages using Dart Stopwatch.
/// Pure Dart, zero external dependencies, safe for unit tests and Flutter runtime.
/// Does not log cookies, tokens, credentials, or signed URLs.
// ignore: avoid_print
void Function(String) traceLog = (String msg) => print(msg);
class PlaybackTrace {
  final String traceId;
  final String songId;
  final String songTitle;
  final String trigger;

  final Stopwatch totalSw = Stopwatch()..start();
  final Stopwatch _stageSw = Stopwatch();

  int? tapToResolutionStartMs;
  int? streamResolutionMs;
  bool isCacheHit = false;
  String resolutionSource = 'Unknown';

  int? resolutionToSetSourceMs;
  int? setAudioSourceMs;

  bool isLocalChunkHit = false;
  int? localChunkDurationMs;
  int? localChunkBytes;

  int? upstreamCdnFirstByteMs;
  int? upstreamCdnStatusCode;
  int? upstreamCdnOffset;

  int? cdnFirstByteDurationMs;
  int? cdnStatusCode;

  int? playerReadyMs;
  int? playerPlayingMs;
  bool _summaryPrinted = false;
  bool get isSummaryPrinted => _summaryPrinted;

  PlaybackTrace({
    required this.traceId,
    required this.songId,
    required this.songTitle,
    required this.trigger,
  });

  /// Stage 1: Play tap -> Stream resolution start
  void markResolutionStart() {
    tapToResolutionStartMs = totalSw.elapsedMilliseconds;
    _stageSw.reset();
    _stageSw.start();
    traceLog('[PlaybackTrace][$traceId] [Stage 1] Play tap -> Stream resolution start: ${tapToResolutionStartMs}ms (trigger: $trigger, songId: $songId)');
  }

  /// Stage 2: Stream resolution duration (Cache hit vs YouTube InnerTube network request)
  void markResolutionEnd({required bool cacheHit, required String source}) {
    _stageSw.stop();
    streamResolutionMs = _stageSw.elapsedMilliseconds;
    isCacheHit = cacheHit;
    resolutionSource = source;
    traceLog('[PlaybackTrace][$traceId] [Stage 2] Stream resolution: ${streamResolutionMs}ms [${cacheHit ? "CACHE HIT" : "CACHE MISS / NETWORK"}] (source: $source)');
    _stageSw.reset();
    _stageSw.start();
  }

  /// Stage 3: Stream resolution complete -> setAudioSource() start
  void markSetSourceStart() {
    _stageSw.stop();
    resolutionToSetSourceMs = _stageSw.elapsedMilliseconds;
    traceLog('[PlaybackTrace][$traceId] [Stage 3] Stream resolution complete -> setAudioSource() start: ${resolutionToSetSourceMs}ms');
    _stageSw.reset();
    _stageSw.start();
  }

  /// Stage 4: setAudioSource() duration (ExoPlayer initialization & initial buffering)
  void markSetSourceEnd() {
    _stageSw.stop();
    setAudioSourceMs = _stageSw.elapsedMilliseconds;
    traceLog('[PlaybackTrace][$traceId] [Stage 4] setAudioSource() duration: ${setAudioSourceMs}ms');
  }

  /// Local Chunk Prefetch: Record local delivery of prefetched bytes (Memory -> ExoPlayer)
  void markLocalChunkDelivered({required int durationMs, required int byteCount}) {
    isLocalChunkHit = true;
    localChunkDurationMs = durationMs;
    localChunkBytes = byteCount;
    traceLog('[PlaybackTrace][$traceId] [Local Prefetch] Served $byteCount bytes to player in ${durationMs}ms (MEMORY HIT)');
  }

  /// Upstream CDN TTFB for subsequent chunk (offset > 0)
  void markUpstreamCdnFirstByte({required int durationMs, required int statusCode, required int offset}) {
    if (upstreamCdnFirstByteMs == null) {
      upstreamCdnFirstByteMs = durationMs;
      upstreamCdnStatusCode = statusCode;
      upstreamCdnOffset = offset;
      traceLog('[PlaybackTrace][$traceId] [Upstream CDN] First-Byte TTFB at offset $offset: ${durationMs}ms (HTTP status: $statusCode)');
    }
  }

  /// Stage 5: First byte requested from YouTube CDN -> first byte received by local proxy (Cold / Cache Miss)
  void markCdnFirstByte(int durationMs, int statusCode) {
    if (cdnFirstByteDurationMs == null) {
      cdnFirstByteDurationMs = durationMs;
      cdnStatusCode = statusCode;
      traceLog('[PlaybackTrace][$traceId] [Stage 5] CDN First-Byte TTFB (Offset 0): ${durationMs}ms (HTTP status: $statusCode)');
    }
  }

  /// Stage 6: Player state transitions
  void markPlayerReady() {
    if (playerReadyMs == null) {
      playerReadyMs = totalSw.elapsedMilliseconds;
      traceLog('[PlaybackTrace][$traceId] [State Transition] Player state -> READY at ${playerReadyMs}ms from tap');
    }
  }

  void markPlayerPlaying() {
    if (playerPlayingMs == null) {
      playerPlayingMs = totalSw.elapsedMilliseconds;
      traceLog('[PlaybackTrace][$traceId] [State Transition] Player state -> PLAYING at ${playerPlayingMs}ms from tap');
      _printSummary();
    }
  }

  void _printSummary() {
    if (_summaryPrinted) return;
    _summaryPrinted = true;
    final totalMs = playerPlayingMs ?? totalSw.elapsedMilliseconds;

    final localChunkStr = isLocalChunkHit
        ? "PREFETCH HIT (${localChunkBytes ?? 0} bytes in ${localChunkDurationMs ?? 0}ms)"
        : "N/A (Cold / Cache Miss)";

    final cdnStr = isLocalChunkHit
        ? (upstreamCdnFirstByteMs != null
            ? "$upstreamCdnFirstByteMs ms (Offset ${upstreamCdnOffset ?? 0}, HTTP $upstreamCdnStatusCode) [Background Upstream]"
            : "Deferred / In-flight")
        : (cdnFirstByteDurationMs != null
            ? "$cdnFirstByteDurationMs ms (HTTP $cdnStatusCode)"
            : "N/A or cached");

    traceLog('''
================================================================================
[PlaybackTrace][$traceId] PLAYBACK TIMING REPORT: "$songTitle" ($songId)
--------------------------------------------------------------------------------
Trigger:                 $trigger
Resolution Cache Status: ${isCacheHit ? "CACHE HIT" : "CACHE MISS / NETWORK"} ($resolutionSource)
Local Chunk Prefetch:    $localChunkStr
Stage 1 (Tap -> Res):    ${tapToResolutionStartMs ?? 0} ms
Stage 2 (Resolution):    ${streamResolutionMs ?? 0} ms (${isCacheHit ? "Local Cache" : "YouTube InnerTube Network"})
Stage 3 (App Prep):      ${resolutionToSetSourceMs ?? 0} ms (Metadata packaging & proxy registration)
Stage 4 (setAudioSrc):   ${setAudioSourceMs ?? 0} ms (ExoPlayer setup & initial buffering)
Stage 5 (CDN First-Byte):$cdnStr
Milestone (READY):       ${playerReadyMs ?? 0} ms from tap
Milestone (PLAYING):     $totalMs ms from tap
--------------------------------------------------------------------------------
Measurable Milestone: Player State READY + PLAYING confirmed at $totalMs ms.
(Physical acoustic output occurs downstream via Android AudioTrack/HAL buffer).
================================================================================''');
  }
}

class PlaybackTracker {
  static int _counter = 0;
  static PlaybackTrace? _activeTrace;
  static final Map<String, PlaybackTrace> _tracesBySongId = {};

  static PlaybackTrace startTrace({
    required String songId,
    required String songTitle,
    required String trigger,
  }) {
    final traceId = 'tr_${++_counter}';
    final trace = PlaybackTrace(
      traceId: traceId,
      songId: songId,
      songTitle: songTitle,
      trigger: trigger,
    );
    _activeTrace = trace;
    if (_tracesBySongId.length > 20) {
      _tracesBySongId.remove(_tracesBySongId.keys.first);
    }
    _tracesBySongId[songId] = trace;
    return trace;
  }

  static PlaybackTrace? get activeTrace => _activeTrace;

  static PlaybackTrace? getTraceForSong(String songId) => _tracesBySongId[songId];

  static void recordLocalPrefetchHit({
    required String songId,
    required int durationMs,
    required int byteCount,
  }) {
    _tracesBySongId[songId]?.markLocalChunkDelivered(
      durationMs: durationMs,
      byteCount: byteCount,
    );
  }

  static void recordUpstreamCdnFirstByte({
    required String songId,
    required int durationMs,
    required int statusCode,
    required int offset,
  }) {
    _tracesBySongId[songId]?.markUpstreamCdnFirstByte(
      durationMs: durationMs,
      statusCode: statusCode,
      offset: offset,
    );
  }

  static void recordCdnFirstByte(String songId, int durationMs, int statusCode) {
    _tracesBySongId[songId]?.markCdnFirstByte(durationMs, statusCode);
  }

  static void recordPlayerReady() {
    _activeTrace?.markPlayerReady();
  }

  static void recordPlayerPlaying() {
    _activeTrace?.markPlayerPlaying();
  }
}

