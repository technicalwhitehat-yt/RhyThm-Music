import 'dart:async';
import 'dart:io';

import 'audio_chunk_preloader.dart';
import 'playback_tracker.dart';
import 'smart_audio_cache_manager.dart';
import 'stream_service.dart';
import 'utils.dart';

class StreamMetadata {
  final String originalUrl;
  int totalSize;
  final String mimeType;
  final String? title;
  final String? artist;

  StreamMetadata({
    required this.originalUrl,
    required this.totalSize,
    required this.mimeType,
    this.title,
    this.artist,
  });
}

class StreamProxy {
  static HttpServer? _server;
  static int _port = 0;
  static final Map<String, StreamMetadata> _activeStreams = {};

  // Active streaming sessions per unique requestId (prevents concurrent ExoPlayer range probes from cancelling seek)
  static final Map<String, _ActiveSession> _activeSessions = {};
  static int _sessionCounter = 0;
  static int _activeUpstreamFetches = 0;

  /// Callback triggered whenever a song finishes full disk caching (for Golden Rules 2 & 3).
  static void Function(String songId)? onSongCached;

  /// Callback triggered when upstream CDN denies a stream (403/410) so URL cache can evict it.
  static void Function(String songId)? onStreamForbidden;

  /// Shared persistent HTTP client for upstream googlevideo.com connections (avoids TLS handshake on every seek).
  static final HttpClient _sharedUpstreamClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 6
    ..autoUncompress = false;

  static int get port => _port;
  static bool get isRunning => _server != null;
  static bool get hasActiveUpstreamFetch => _activeUpstreamFetches > 0;

  static void cancelSessionsForOtherSongs(String currentSongId) {
    final keysToCancel = _activeSessions.keys.where((k) => !k.startsWith('$currentSongId-')).toList();
    for (final k in keysToCancel) {
      _activeSessions.remove(k)?.cancel();
    }
    if (_activeStreams.length > 20) {
      final keysToRemove = _activeStreams.keys
          .where((k) => k != currentSongId)
          .take(_activeStreams.length - 20)
          .toList();
      for (final k in keysToRemove) {
        _activeStreams.remove(k);
      }
    }
  }

  static String resolveUserAgent(String url) {
    if (url.contains('c=IOS')) {
      return 'com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)';
    } else if (url.contains('c=ANDROID_VR')) {
      return 'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip';
    } else if (url.contains('c=ANDROID')) {
      return 'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip';
    } else if (url.contains('c=VISIONOS')) {
      return 'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15';
    } else if (url.contains('c=TVHTML5')) {
      return 'Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1';
    }
    return 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  }

  static Future<void> ensureStarted() async {
    if (_server != null) return;
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _port = _server!.port;
      _server!.listen(_handleRequest, onError: (e) {});
    } catch (_) {
      try {
        _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8099);
        _port = 8099;
        _server!.listen(_handleRequest, onError: (e) {});
      } catch (_) {
        _port = 0;
      }
    }
  }

  static String getProxyUrl({
    required String songId,
    required String originalUrl,
    required int totalSize,
    required String mimeType,
    String? title,
    String? artist,
  }) {
    _activeStreams[songId] = StreamMetadata(
      originalUrl: originalUrl,
      totalSize: totalSize,
      mimeType: mimeType,
      title: title,
      artist: artist,
    );
    return "http://127.0.0.1:$_port/stream?id=$songId";
  }

  static Future<void> _handleRequest(HttpRequest request) async {
    final uri = request.uri;
    if (uri.path != '/stream') {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final songId = uri.queryParameters['id'];
    StreamMetadata? metadata =
        songId != null ? _activeStreams[songId] : null;

    if (metadata == null) {
      final fallbackUrl = uri.queryParameters['url'];
      if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
        final decodedUrl = Uri.decodeComponent(fallbackUrl);
        final size = int.tryParse(uri.queryParameters['size'] ?? '0') ?? 0;
        final type = uri.queryParameters['type'] ?? 'audio/mp4';
        metadata = StreamMetadata(
          originalUrl: decodedUrl,
          totalSize: size,
          mimeType: type,
        );
      }
    }

    if (metadata == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    // Check if the full audio is already cached on disk (seamless offline playback even mid-song!)
    File? cachedDiskFile;
    if (songId != null && SmartAudioCacheManager().isInitialized) {
      final diskPath = await SmartAudioCacheManager().getCachedAudioPath(songId);
      if (diskPath != null) {
        final f = File(diskPath);
        if (await f.exists()) {
          final len = await f.length();
          if (len > 1024) {
            cachedDiskFile = f;
            if (metadata.totalSize <= 0) {
              metadata.totalSize = len;
            }
          }
        }
      }
    }

    final originalUrl = metadata.originalUrl;
    int totalSize = metadata.totalSize;

    // 1. Instant HEAD response (0ms probe when totalSize known; quick 1-byte probe if unknown so ExoPlayer knows stream is seekable!)
    if (request.method == 'HEAD') {
      if (totalSize <= 0) {
        totalSize = await _probeTotalSize(originalUrl);
        if (totalSize > 0) {
          metadata.totalSize = totalSize;
        }
      }
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers
          .set(HttpHeaders.contentTypeHeader, metadata.mimeType);
      if (totalSize > 0) {
        request.response.headers
            .set(HttpHeaders.contentLengthHeader, totalSize.toString());
      }
      await request.response.close();
      return;
    }

    if (request.method != 'GET') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }

    // 2. Parse incoming Range header from ExoPlayer
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    int start = 0;
    int? end;

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring(6).trim();
      final parts = spec.split('-');
      start = int.tryParse(parts[0]) ?? 0;
      if (parts.length > 1 && parts[1].isNotEmpty) {
        end = int.tryParse(parts[1]);
      }
    }

    if (totalSize > 0 && start >= totalSize) {
      request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      await request.response.close();
      return;
    }

    int applyResponseHeaders({
      required int? explicitEnd,
      required int resolvedTotalSize,
      required String mimeType,
    }) {
      final tEnd = (explicitEnd != null &&
              (resolvedTotalSize <= 0 || explicitEnd < resolvedTotalSize))
          ? explicitEnd
          : (resolvedTotalSize > 0 ? resolvedTotalSize - 1 : -1);

      if (rangeHeader != null && resolvedTotalSize > 0) {
        final resolvedEnd = tEnd >= start ? tEnd : resolvedTotalSize - 1;
        request.response.statusCode = HttpStatus.partialContent; // 206
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$resolvedEnd/$resolvedTotalSize',
        );
        request.response.headers.set(
          HttpHeaders.contentLengthHeader,
          (resolvedEnd - start + 1).toString(),
        );
      } else if (rangeHeader != null && start > 0) {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-/*',
        );
      } else {
        request.response.statusCode = HttpStatus.ok; // 200
        if (resolvedTotalSize > 0) {
          request.response.headers.set(
            HttpHeaders.contentLengthHeader,
            resolvedTotalSize.toString(),
          );
        }
      }

      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.headers.set(HttpHeaders.contentTypeHeader, mimeType);
      return tEnd;
    }

    int targetEnd = applyResponseHeaders(
      explicitEnd: end,
      resolvedTotalSize: totalSize,
      mimeType: metadata.mimeType,
    );

    request.response.bufferOutput = false;

    // 3. If fully cached on disk, serve straight from disk with zero network!
    if (cachedDiskFile != null) {
      try {
        final len = await cachedDiskFile.length();
        final diskEnd = (targetEnd >= start && targetEnd < len) ? targetEnd : (len - 1);
        if (diskEnd >= start) {
          await request.response.addStream(cachedDiskFile.openRead(start, diskEnd + 1));
        }
        await request.response.close();
        return;
      } catch (_) {
        try {
          await request.response.close();
        } catch (_) {}
        return;
      }
    }

    // 4. Multi-session isolation for network/partial streaming
    final sessionId = ++_sessionCounter;
    final sessionKey = "$songId-$sessionId";
    final session = _ActiveSession(sessionId);
    if (songId != null) {
      _activeSessions[sessionKey] = session;
    }

    final diskCache = songId != null
        ? SmartAudioCacheManager().getOrCreateChunkCache(
            songId: songId,
            totalSize: totalSize,
            mimeType: metadata.mimeType,
            url: originalUrl,
          )
        : null;
    if (diskCache != null) {
      await diskCache.loadExistingSpans();
    }

    int currentPos = start;
    bool servedLocalChunk = false;
    bool responseHeadersCommitted = false;
    bool upstreamFailedBeforeData = false;
    final effectiveTargetEnd = targetEnd >= start
        ? targetEnd
        : (start + (20 * 1024 * 1024));

    // 5. Check prefetched chunk in memory (AudioChunkPreloader)
    final cachedChunk = AudioChunkPreloader.getChunk(
      songId,
      expectedUrl: originalUrl,
      isUrlExpired: (url) => isExpired(url: url),
    );
    if (cachedChunk != null && cachedChunk.containsOffset(start)) {
      final sliceResult = cachedChunk.slice(start, effectiveTargetEnd);
      if (sliceResult.bytes.isNotEmpty) {
        final localSw = Stopwatch()..start();
        try {
          responseHeadersCommitted = true;
          request.response.add(sliceResult.bytes);
          localSw.stop();
          servedLocalChunk = true;
          diskCache?.queueStreamBytes(start, sliceResult.bytes);
          traceLog('[StreamProxy] Cache HIT for songId "$songId": served ${sliceResult.bytes.length} bytes (offset $start) in ${localSw.elapsedMilliseconds}ms');
          if (songId != null) {
            PlaybackTracker.recordLocalPrefetchHit(
              songId: songId,
              durationMs: localSw.elapsedMilliseconds,
              byteCount: sliceResult.bytes.length,
            );
          }
          currentPos = sliceResult.nextOffset;
        } catch (_) {
          if (songId != null) _activeSessions.remove(sessionKey);
          return;
        }
      }
    }

    // 6. Serve any already-cached disk spans (partial chunks from earlier playback!)
    if (diskCache != null) {
      while (targetEnd < 0 || currentPos <= targetEnd) {
        final maxCheckEnd = targetEnd >= currentPos
            ? targetEnd
            : (currentPos + (512 * 1024) - 1);
        final cachedPart = await diskCache.readCachedRange(currentPos, maxCheckEnd);
        if (cachedPart == null || cachedPart.isEmpty) break;
        try {
          responseHeadersCommitted = true;
          request.response.add(cachedPart);
          currentPos += cachedPart.length;
        } catch (_) {
          if (songId != null) _activeSessions.remove(sessionKey);
          return;
        }
      }
    }

    // Check again if we already satisfied the requested closed range!
    if (targetEnd >= 0 && currentPos > targetEnd) {
      if (songId != null) _activeSessions.remove(sessionKey);
      try {
        await request.response.close();
      } catch (_) {}
      return;
    }

    // 7. Stream remaining bytes from upstream CDN in bounded adaptive chunks while batching to diskCache
    bool isFirstUpstreamChunk = true;

    String currentUrl = originalUrl;
    int retryCount = 0;
    _activeUpstreamFetches++;

    try {
      while (targetEnd < 0 || currentPos <= targetEnd) {
        if (session.isCancelled) break;

        final cdnSw = Stopwatch()..start();
        bool firstByteLogged = false;

        try {
          final chunkUri = Uri.parse(currentUrl);
          final bool isRatebypass =
              currentUrl.contains('itag=18') || currentUrl.contains('ratebypass=yes');
          // Start with a fast 256 KB chunk, then step up (1 MB for ratebypass, 512 KB for adaptive)
          final int chunkLimit =
              isFirstUpstreamChunk ? 262144 : (isRatebypass ? 1048576 : 524288);
          final int chunkStart = currentPos;
          final int chunkEnd = (targetEnd >= currentPos)
              ? (currentPos + chunkLimit - 1 < targetEnd
                  ? currentPos + chunkLimit - 1
                  : targetEnd)
              : (currentPos + chunkLimit - 1);
          final int expectedChunkBytes = chunkEnd - chunkStart + 1;

          final ytReq = await _sharedUpstreamClient.getUrl(chunkUri);
          session.currentReq = ytReq;
          ytReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$chunkStart-$chunkEnd');
          ytReq.headers.set(
            HttpHeaders.userAgentHeader,
            resolveUserAgent(currentUrl),
          );
          ytReq.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

          final ytRes = await ytReq.close();
          session.currentReq = null;

          // Learn actual totalSize from upstream headers if unknown
          if (totalSize <= 0) {
            final cr = ytRes.headers.value(HttpHeaders.contentRangeHeader);
            if (cr != null) {
              final slashIdx = cr.lastIndexOf('/');
              if (slashIdx != -1) {
                final parsedTotal =
                    int.tryParse(cr.substring(slashIdx + 1).trim()) ?? 0;
                if (parsedTotal > 0) {
                  totalSize = parsedTotal;
                  metadata?.totalSize = parsedTotal;
                  if (songId != null) {
                    SmartAudioCacheManager()
                        .updateBufferTotalSize(songId, parsedTotal);
                  }
                  if (!responseHeadersCommitted && targetEnd < 0) {
                    targetEnd = applyResponseHeaders(
                      explicitEnd: end,
                      resolvedTotalSize: totalSize,
                      mimeType: metadata?.mimeType ?? 'audio/mp4',
                    );
                  }
                }
              }
            } else if (ytRes.statusCode == HttpStatus.ok &&
                ytRes.contentLength > 0) {
              totalSize = ytRes.contentLength;
              metadata?.totalSize = ytRes.contentLength;
              if (songId != null) {
                SmartAudioCacheManager()
                    .updateBufferTotalSize(songId, ytRes.contentLength);
              }
            }
          }

          if (ytRes.statusCode == HttpStatus.ok ||
              ytRes.statusCode == HttpStatus.partialContent) {
            final completer = Completer<bool>(); // true = natural clean EOF
            session.currentCompleter = completer;

            StreamSubscription<List<int>>? subscription;
            bool clientDisconnected = false;
            int receivedThisReq = 0;

            final capturedCurrentPos = currentPos;
            final isFirstChunk = isFirstUpstreamChunk;
            isFirstUpstreamChunk = false;

            subscription = ytRes.listen(
              (data) {
                if (!firstByteLogged) {
                  firstByteLogged = true;
                  if (songId != null) {
                    if (servedLocalChunk && isFirstChunk) {
                      PlaybackTracker.recordUpstreamCdnFirstByte(
                        songId: songId,
                        durationMs: cdnSw.elapsedMilliseconds,
                        statusCode: ytRes.statusCode,
                        offset: capturedCurrentPos,
                      );
                    } else if (!servedLocalChunk && isFirstChunk) {
                      PlaybackTracker.recordCdnFirstByte(
                        songId,
                        cdnSw.elapsedMilliseconds,
                        ytRes.statusCode,
                      );
                    }
                  }
                }
                if (session.isCancelled) {
                  subscription?.cancel();
                  if (!completer.isCompleted) completer.complete(false);
                  return;
                }
                try {
                  final writeOffset = currentPos;
                  responseHeadersCommitted = true;
                  request.response.add(data);
                  currentPos += data.length;
                  receivedThisReq += data.length;
                  diskCache?.queueStreamBytes(writeOffset, data);
                } catch (_) {
                  clientDisconnected = true;
                  subscription?.cancel();
                  if (!completer.isCompleted) completer.complete(false);
                }
              },
              onDone: () {
                if (!completer.isCompleted) completer.complete(true);
              },
              onError: (_) {
                if (!completer.isCompleted) completer.complete(false);
              },
              cancelOnError: true,
            );
            session.currentSub = subscription;

            final reachedEof = await completer.future;

            // Flush any partial chunk batch cleanly once the stream transfer pauses/ends
            await diskCache?.flushPending();

            if (clientDisconnected || session.isCancelled) {
              break;
            }

            try {
              await request.response.flush();
            } catch (_) {
              break;
            }

            final bool reachedTrueStreamEnd =
                (totalSize > 0 && currentPos >= totalSize) ||
                (reachedEof && receivedThisReq < expectedChunkBytes);

            if (reachedTrueStreamEnd && targetEnd < 0) {
              if (songId != null && diskCache != null && currentPos > 1024) {
                if (diskCache.totalSize <= 0) {
                  diskCache.totalSize = currentPos;
                }
                SmartAudioCacheManager().tryFinalizeBuffer(
                  songId: songId,
                  title: metadata?.title,
                  artist: metadata?.artist,
                  allowEof: true,
                  onCached: onSongCached,
                );
              }
              break;
            }
          } else if ((ytRes.statusCode == HttpStatus.forbidden ||
                  ytRes.statusCode == 410) &&
              retryCount < 2) {
            retryCount++;
            traceLog('[StreamProxy] Upstream ${ytRes.statusCode} at offset $currentPos for song "$songId". Trying fallback stream...');
            await ytRes.drain();
            if (songId != null) {
              onStreamForbidden?.call(songId);
              try {
                await StreamProvider.rerollVisitorData();
                final freshStream =
                    await StreamProvider.fetch(songId, bypassPrimary: true);
                final altAudio = freshStream.highestQualityAudio;
                final bool canSwap = altAudio != null &&
                    altAudio.url != currentUrl &&
                    !isExpired(url: altAudio.url) &&
                    (!responseHeadersCommitted || altAudio.size == totalSize);
                if (canSwap) {
                  currentUrl = altAudio.url;
                  final newTotal = altAudio.size > 0 ? altAudio.size : totalSize;
                  final newMime = altAudio.audioCodec == Codec.opus
                      ? 'audio/webm'
                      : 'audio/mp4';
                  totalSize = newTotal;
                  metadata = StreamMetadata(
                    originalUrl: currentUrl,
                    totalSize: newTotal,
                    mimeType: newMime,
                    title: metadata?.title,
                    artist: metadata?.artist,
                  );
                  _activeStreams[songId] = metadata;
                  if (!responseHeadersCommitted) {
                    targetEnd = applyResponseHeaders(
                      explicitEnd: end,
                      resolvedTotalSize: newTotal,
                      mimeType: newMime,
                    );
                  }
                  continue;
                }
              } catch (e) {
                traceLog('[StreamProxy] Failed to resolve replacement stream: $e');
              }
            }
            if (!responseHeadersCommitted) upstreamFailedBeforeData = true;
            break;
          } else {
            await ytRes.drain();
            if (!responseHeadersCommitted) upstreamFailedBeforeData = true;
            break;
          }
        } catch (_) {
          if (!responseHeadersCommitted) upstreamFailedBeforeData = true;
          break;
        }
      }

      await diskCache?.flushPending();
      // Check if full file finished caching via StreamProxy
      if (songId != null && diskCache != null && diskCache.isComplete()) {
        SmartAudioCacheManager().tryFinalizeBuffer(
          songId: songId,
          title: metadata?.title,
          artist: metadata?.artist,
          onCached: onSongCached,
        );
      }
    } catch (_) {
      // Disconnection / normal player exit
    } finally {
      _activeUpstreamFetches = (_activeUpstreamFetches > 0) ? _activeUpstreamFetches - 1 : 0;
      await diskCache?.flushPending();
      if (songId != null) {
        _activeSessions.remove(sessionKey);
      }
      session.cancel();
      if (!responseHeadersCommitted && upstreamFailedBeforeData) {
        try {
          request.response.headers.removeAll(HttpHeaders.contentLengthHeader);
          request.response.headers.removeAll(HttpHeaders.contentRangeHeader);
          request.response.statusCode = HttpStatus.badGateway;
        } catch (_) {}
      }
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  static Future<int> _probeTotalSize(String url) async {
    try {
      final req = await _sharedUpstreamClient
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 3));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      req.headers.set(HttpHeaders.userAgentHeader, resolveUserAgent(url));
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final res = await req.close().timeout(const Duration(seconds: 3));
      final cr = res.headers.value(HttpHeaders.contentRangeHeader);
      await res.drain();
      if (cr != null) {
        final slashIdx = cr.lastIndexOf('/');
        if (slashIdx != -1) {
          return int.tryParse(cr.substring(slashIdx + 1).trim()) ?? 0;
        }
      }
    } catch (_) {}
    return 0;
  }
}

class _ActiveSession {
  final int id;
  bool isCancelled = false;
  HttpClientRequest? currentReq;
  StreamSubscription<List<int>>? currentSub;
  Completer<bool>? currentCompleter;

  _ActiveSession(this.id);

  void cancel() {
    isCancelled = true;
    try {
      currentSub?.cancel();
    } catch (_) {}
    try {
      currentReq?.abort();
    } catch (_) {}
    currentReq = null;
    if (currentCompleter != null && !currentCompleter!.isCompleted) {
      currentCompleter!.complete(false);
    }
  }
}
