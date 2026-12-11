import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'playback_tracker.dart';

/// Represents a prefetched first-audio-chunk (up to 256 KB) for the immediate next track.
class PrefetchedChunk {
  final String songId;
  final String originalUrl;
  final Uint8List bytes;
  final int totalSize;
  final String mimeType;
  final DateTime createdAt;
  final bool isComplete;

  PrefetchedChunk({
    required this.songId,
    required this.originalUrl,
    required this.bytes,
    required this.totalSize,
    required this.mimeType,
    required this.createdAt,
    this.isComplete = true,
  });

  /// True if the prefetched chunk covers the requested start byte.
  bool containsOffset(int start) => start >= 0 && start < bytes.length;

  /// Slices the chunk for a given start and targetEnd range.
  /// Returns a record with the slice bytes and the next offset for upstream streaming.
  ChunkSliceResult slice(int start, int targetEnd) {
    if (start >= bytes.length) {
      return ChunkSliceResult(bytes: Uint8List(0), nextOffset: start);
    }
    final sliceEnd = min(bytes.length - 1, targetEnd);
    final sliceBytes = bytes.sublist(start, sliceEnd + 1);
    return ChunkSliceResult(
      bytes: Uint8List.fromList(sliceBytes),
      nextOffset: sliceEnd + 1,
    );
  }
}

class ChunkSliceResult {
  final Uint8List bytes;
  final int nextOffset;

  ChunkSliceResult({required this.bytes, required this.nextOffset});
}

/// Service that manages prefetching and caching of the first 256 KB chunk
/// of the immediate upcoming track.
///
/// Guaranteed constraints:
/// 1. Maximum ONE track / 256 KB cached at any time (strict single-slot cache).
/// 2. Abortable on playback buffering, seeking, or track skipping.
/// 3. Upstream stream seamlessly resumes from the exact next byte offset (zero duplicate downloads).
/// 4. Never exposes partial or stale chunks as valid cache hits.
class AudioChunkPreloader {
  /// Exactly 256 KB (262,144 bytes)
  static const int prefetchByteLimit = 256 * 1024;

  static PrefetchedChunk? _cachedChunk;
  static String? _inFlightSongId;
  static HttpClient? _activeClient;
  static StreamSubscription<List<int>>? _activeSub;

  /// Returns the cached chunk if it matches [songId] and passes all safety checks:
  /// - Chunk is 100% complete (never partial)
  /// - URL matches [expectedUrl] if provided (guards against regenerated/redirected stream URLs)
  /// - URL is not expired if [isUrlExpired] is provided
  static PrefetchedChunk? getChunk(
    String? songId, {
    String? expectedUrl,
    bool Function(String url)? isUrlExpired,
  }) {
    if (songId == null || songId.isEmpty) return null;
    final chunk = _cachedChunk;
    if (chunk == null) return null;
    if (chunk.songId != songId) return null;

    if (!chunk.isComplete) {
      traceLog('[AudioChunkPreloader] Chunk rejected for "$songId": chunk is incomplete (${chunk.bytes.length} bytes). Evicting.');
      _cachedChunk = null;
      return null;
    }

    if (expectedUrl != null && expectedUrl.isNotEmpty && chunk.originalUrl != expectedUrl) {
      traceLog('[AudioChunkPreloader] Chunk rejected for "$songId": URL mismatch. Evicting stale chunk.');
      _cachedChunk = null;
      return null;
    }

    if (isUrlExpired != null && isUrlExpired(chunk.originalUrl)) {
      traceLog('[AudioChunkPreloader] Chunk rejected for "$songId": cached URL is expired. Evicting.');
      _cachedChunk = null;
      return null;
    }

    return chunk;
  }

  /// Whether the cache currently holds a valid, complete chunk for [songId].
  static bool hasChunk(String? songId) {
    if (songId == null || songId.isEmpty) return false;
    final chunk = _cachedChunk;
    return chunk != null && chunk.songId == songId && chunk.isComplete;
  }

  /// Manually set or replace the cached chunk (primarily for unit testing).
  static void setChunk(PrefetchedChunk chunk) {
    _cachedChunk = chunk;
  }

  /// Evicts the cached chunk if it matches [songId].
  static void evict(String songId) {
    if (_cachedChunk?.songId == songId) {
      _cachedChunk = null;
    }
  }

  /// Evicts any cached chunk that does not match [activeOrNextSongId].
  static void clearIfNot(String activeOrNextSongId) {
    if (_cachedChunk != null && _cachedChunk!.songId != activeOrNextSongId) {
      traceLog('[AudioChunkPreloader] Evicted stale chunk for "${_cachedChunk!.songId}" (now expecting "$activeOrNextSongId")');
      _cachedChunk = null;
    }
  }

  /// Fully clears the cache and aborts any active download.
  static void clear() {
    cancelActivePrefetch(reason: 'cache clear');
    _cachedChunk = null;
  }

  /// Immediately aborts any in-flight prefetch download to yield all bandwidth to playback.
  static void cancelActivePrefetch({String reason = 'active playback priority'}) {
    if (_inFlightSongId != null) {
      traceLog('[AudioChunkPreloader] Aborting in-flight prefetch for "$_inFlightSongId" to protect active playback (reason: $reason)');
    }
    _inFlightSongId = null;
    try {
      _activeSub?.cancel();
    } catch (_) {}
    _activeSub = null;
    try {
      _activeClient?.close(force: true);
    } catch (_) {}
    _activeClient = null;
  }

  /// Prefetches up to 256 KB for [songId] from [url].
  /// Returns true if successfully fetched and cached.
  static Future<bool> prefetchChunk({
    required String songId,
    required String url,
    required int totalSize,
    required String mimeType,
    String? userAgent,
    bool Function(String url)? isUrlExpired,
  }) async {
    if (songId.isEmpty || songId == 'none' || songId == 'null') return false;
    if (!url.startsWith('http')) return false;

    // Check expiry
    if (isUrlExpired != null && isUrlExpired(url)) {
      traceLog('[AudioChunkPreloader] Skipped prefetch for "$songId": URL is expired');
      return false;
    }

    // Already cached?
    if (_cachedChunk?.songId == songId && _cachedChunk!.isComplete) {
      traceLog('[AudioChunkPreloader] Chunk for "$songId" already cached (${_cachedChunk!.bytes.length} bytes)');
      return true;
    }

    // Already in-flight?
    if (_inFlightSongId == songId) {
      return false;
    }

    // Cancel any prior in-flight prefetch for another track
    cancelActivePrefetch(reason: 'new prefetch for $songId');

    _inFlightSongId = songId;
    final sw = Stopwatch()..start();
    final targetPrefetchLength = min(prefetchByteLimit, totalSize > 0 ? totalSize : prefetchByteLimit);
    traceLog('[AudioChunkPreloader] Starting 256 KB prefetch for "$songId" (target bytes: $targetPrefetchLength, total size: $totalSize bytes)...');

    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 10);
    client.idleTimeout = const Duration(seconds: 15);
    client.autoUncompress = false;
    _activeClient = client;

    final bytesBuilder = BytesBuilder(copy: false);
    final completer = Completer<bool>();

    try {
      final reqUri = Uri.parse(url);
      final request = await client.getUrl(reqUri);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${prefetchByteLimit - 1}');
      request.headers.set(
        HttpHeaders.userAgentHeader,
        (userAgent != null && userAgent.isNotEmpty)
            ? userAgent
            : 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
      );

      final response = await request.close();
      if (response.statusCode != HttpStatus.ok && response.statusCode != HttpStatus.partialContent) {
        await response.drain();
        if (!completer.isCompleted) completer.complete(false);
      } else {
        _activeSub = response.listen(
          (data) {
            if (_inFlightSongId != songId) {
              _activeSub?.cancel();
              if (!completer.isCompleted) completer.complete(false);
              return;
            }
            final remaining = prefetchByteLimit - bytesBuilder.length;
            if (remaining <= 0) {
              _activeSub?.cancel();
              if (!completer.isCompleted) completer.complete(true);
              return;
            }
            if (data.length <= remaining) {
              bytesBuilder.add(data);
            } else {
              bytesBuilder.add(data.sublist(0, remaining));
              _activeSub?.cancel();
              if (!completer.isCompleted) completer.complete(true);
            }
          },
          onDone: () {
            final isTargetMet = bytesBuilder.length >= targetPrefetchLength;
            if (!completer.isCompleted) completer.complete(isTargetMet);
          },
          onError: (e) {
            if (!completer.isCompleted) completer.complete(false);
          },
          cancelOnError: true,
        );
      }

      final success = await completer.future;
      sw.stop();

      final isTargetMet = bytesBuilder.length >= targetPrefetchLength;
      if (success && _inFlightSongId == songId && isTargetMet) {
        final rawBytes = bytesBuilder.toBytes();
        // Replace single cache slot
        _cachedChunk = PrefetchedChunk(
          songId: songId,
          originalUrl: url,
          bytes: rawBytes,
          totalSize: totalSize > 0 ? totalSize : rawBytes.length,
          mimeType: mimeType,
          createdAt: DateTime.now(),
          isComplete: true,
        );
        traceLog('[AudioChunkPreloader] Successfully cached ${rawBytes.length} bytes for "$songId" in ${sw.elapsedMilliseconds}ms');
        return true;
      } else {
        traceLog('[AudioChunkPreloader] Prefetch for "$songId" incomplete (${bytesBuilder.length}/$targetPrefetchLength bytes) or cancelled after ${sw.elapsedMilliseconds}ms');
        return false;
      }
    } catch (e) {
      sw.stop();
      traceLog('[AudioChunkPreloader] Prefetch error for "$songId" after ${sw.elapsedMilliseconds}ms: $e');
      return false;
    } finally {
      if (_inFlightSongId == songId) {
        _inFlightSongId = null;
      }
      try {
        client.close(force: true);
      } catch (_) {}
      if (_activeClient == client) {
        _activeClient = null;
      }
      _activeSub = null;
    }
  }
}
