import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:audio_service/audio_service.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';

import '../models/media_Item_builder.dart';
import '../utils/helper.dart';
import 'permission_service.dart';
import 'stream_proxy.dart';

class _CacheSpan {
  final int start;
  final int end; // inclusive
  final File file;
  _CacheSpan(this.start, this.end, this.file);
  int get length => end - start + 1;
}

/// Flow-style immutable span cache directory (`chunks/<songId>/<start>.chunk`).
/// Avoids per-packet RandomAccessFile seeks and never truncates/corrupts partial
/// chunks when the user skips mid-song or loses network.
class SongChunkCache {
  final String songId;
  final Directory chunkDir;
  final String ext;
  int totalSize;

  final List<_CacheSpan> _spans = [];
  bool _finalized = false;
  bool _loaded = false;

  // 128 KB RAM write-batching buffer so StreamProxy never triggers per-8KB flash I/O
  int _batchStart = -1;
  final BytesBuilder _batchBuilder = BytesBuilder(copy: false);
  static const int batchFlushBytes = 128 * 1024;
  Future<void> _writeChain = Future.value();

  SongChunkCache({
    required this.songId,
    required this.chunkDir,
    required this.ext,
    required this.totalSize,
  });

  bool get isFinalized => _finalized;

  Future<void> loadExistingSpans() async {
    if (_loaded) return;
    _loaded = true;
    try {
      if (!await chunkDir.exists()) return;
      _spans.clear();
      await for (final entity in chunkDir.list()) {
        if (entity is File && entity.path.endsWith('.chunk')) {
          final name = entity.uri.pathSegments.last;
          final startStr = name.substring(0, name.length - 6);
          final start = int.tryParse(startStr);
          if (start != null && start >= 0) {
            final len = await entity.length();
            if (len > 0) {
              _spans.add(_CacheSpan(start, start + len - 1, entity));
            } else {
              try {
                await entity.delete();
              } catch (_) {}
            }
          }
        }
      }
      _spans.sort((a, b) => a.start.compareTo(b.start));
    } catch (_) {}
  }

  /// Appends bytes to RAM batch and flushes to disk only once >= 128 KB is buffered.
  void queueStreamBytes(int offset, List<int> bytes) {
    if (bytes.isEmpty || _finalized) return;
    if (_batchStart == -1) {
      _batchStart = offset;
      _batchBuilder.add(bytes);
    } else if (_batchStart + _batchBuilder.length == offset) {
      _batchBuilder.add(bytes);
    } else {
      // Non-contiguous offset (seek): flush current batch first, then start new batch
      flushPending();
      _batchStart = offset;
      _batchBuilder.add(bytes);
    }
    if (_batchBuilder.length >= batchFlushBytes) {
      flushPending();
    }
  }

  Future<void> flushPending() {
    if (_batchBuilder.length == 0 || _batchStart < 0 || _finalized) {
      return _writeChain;
    }
    final offset = _batchStart;
    final data = _batchBuilder.takeBytes();
    _batchStart = -1;
    return writeChunkNow(offset, data);
  }

  /// Writes an aligned chunk span directly as `<offset>.chunk`.
  Future<void> writeChunkNow(int offset, Uint8List data) {
    if (data.isEmpty || _finalized) return Future.value();
    _writeChain = _writeChain.then((_) async {
      if (_finalized) return;
      try {
        if (!await chunkDir.exists()) {
          await chunkDir.create(recursive: true);
        }
        final target = File('${chunkDir.path}/$offset.chunk');
        // Do not overwrite an existing chunk that is already larger or equal
        if (await target.exists() && await target.length() >= data.length) {
          return;
        }
        await target.writeAsBytes(data, flush: false);
        _spans.removeWhere((s) => s.start == offset);
        _spans.add(_CacheSpan(offset, offset + data.length - 1, target));
        _spans.sort((a, b) => a.start.compareTo(b.start));
      } catch (e) {
        printERROR('[SmartAudioCache] Chunk write error ($songId @ $offset): $e');
      }
    });
    return _writeChain;
  }

  /// Reads cached bytes starting at [start] up to [maxEnd], checking both disk spans and RAM batch.
  Future<Uint8List?> readCachedRange(int start, int maxEnd) async {
    if (_finalized || start < 0 || maxEnd < start) return null;
    await loadExistingSpans();

    // Check RAM pending batch first if it covers `start`
    if (_batchStart >= 0 &&
        start >= _batchStart &&
        start < _batchStart + _batchBuilder.length) {
      // Flush cleanly so disk + span view stays authoritative
      await flushPending();
    }

    for (final span in _spans) {
      if (start >= span.start && start <= span.end) {
        final localStart = start - span.start;
        final readEnd = min(maxEnd, span.end);
        final localEndExclusive = (readEnd - span.start) + 1;
        try {
          final raf = await span.file.open(mode: FileMode.read);
          try {
            await raf.setPosition(localStart);
            final bytes = await raf.read(localEndExclusive - localStart);
            return bytes.isEmpty ? null : bytes;
          } finally {
            await raf.close();
          }
        } catch (_) {
          return null;
        }
      }
    }
    return null;
  }

  bool hasStartChunk() {
    if (_batchStart == 0 && _batchBuilder.length > 0) return true;
    return _spans.any((s) => s.start == 0 && s.length > 1024);
  }

  bool isComplete() {
    if (totalSize <= 1024) return false;
    int coveredUntil = -1;
    for (final s in _spans) {
      if (s.start > coveredUntil + 1) return false;
      if (s.end > coveredUntil) coveredUntil = s.end;
      if (coveredUntil >= totalSize - 1) return true;
    }
    return false;
  }

  (int start, int end)? nextMissingRange(int chunkBytes) {
    if (totalSize <= 0) return null;
    int cursor = 0;
    for (final s in _spans) {
      if (s.start > cursor) {
        final end = min(s.start - 1, cursor + chunkBytes - 1);
        return (cursor, end);
      }
      if (s.end >= cursor) {
        cursor = s.end + 1;
      }
      if (cursor >= totalSize) return null;
    }
    if (cursor < totalSize) {
      final end = min(totalSize - 1, cursor + chunkBytes - 1);
      return (cursor, end);
    }
    return null;
  }

  /// Merges contiguous `.chunk` files into final single audio file `<songId>.<ext>`.
  Future<File?> finalizeToTarget(String targetPath, {bool allowEof = false}) {
    final completer = Completer<File?>();
    _writeChain = _writeChain.then((_) async {
      if (_finalized) {
        completer.complete(File(targetPath));
        return;
      }
      await loadExistingSpans();

      // Determine contiguous coverage from 0
      int coveredUntil = -1;
      for (final s in _spans) {
        if (s.start > coveredUntil + 1) break;
        if (s.end > coveredUntil) coveredUntil = s.end;
      }

      final bool fullBySize = totalSize > 1024 && coveredUntil >= totalSize - 1;
      final bool fullByEof = allowEof && coveredUntil > 1024;
      if (!fullBySize && !fullByEof) {
        completer.complete(null);
        return;
      }

      final finalLen = (totalSize > 1024) ? totalSize : (coveredUntil + 1);
      final tmpMerged = File('$targetPath.merging');
      try {
        final sink = tmpMerged.openWrite();
        int cursor = 0;
        for (final s in _spans) {
          if (cursor >= finalLen) break;
          if (s.end < cursor) continue;
          if (s.start > cursor) break;
          final skip = cursor - s.start;
          final takeEnd = min(s.end, finalLen - 1);
          final len = takeEnd - cursor + 1;
          if (len > 0) {
            await sink.addStream(s.file.openRead(skip, skip + len));
            cursor += len;
          }
        }
        await sink.flush();
        await sink.close();

        if (cursor < finalLen) {
          if (await tmpMerged.exists()) await tmpMerged.delete();
          completer.complete(null);
          return;
        }

        final targetFile = File(targetPath);
        if (await targetFile.exists()) await targetFile.delete();
        await tmpMerged.rename(targetFile.path);
        _finalized = true;

        try {
          if (await chunkDir.exists()) await chunkDir.delete(recursive: true);
        } catch (_) {}

        completer.complete(targetFile);
      } catch (e) {
        printERROR('[SmartAudioCache] Finalize merge error ($songId): $e');
        try {
          if (await tmpMerged.exists()) await tmpMerged.delete();
        } catch (_) {}
        completer.complete(null);
      }
    });
    return completer.future;
  }
}

class SmartAudioCacheManager {
  static final SmartAudioCacheManager _instance =
      SmartAudioCacheManager._internal();
  factory SmartAudioCacheManager() => _instance;
  SmartAudioCacheManager._internal();

  static void Function(String songId)? onCacheRegistered;

  static const String boxName = 'SmartCacheMetadata';
  static const String statsBoxName = 'SongPlayStats';
  static const int defaultMaxCacheMb = 3000; // Up to 3.0 GB when storage allows
  static const int defaultMaxInactiveDays = 60;

  Directory? _cacheDir;
  String? _supportDirPath;
  bool _initialized = false;
  Future<void>? _activeEviction;
  bool _evictionPendingRerun = false;
  final Set<String> _inFlightThumbDownloads = {};

  bool get isInitialized => _initialized;
  String? get supportDirPath => _supportDirPath;

  Future<void> init({Directory? overrideBaseDir, bool forceReinit = false}) async {
    if (_initialized && !forceReinit) return;
    try {
      final baseDir = overrideBaseDir ?? await getApplicationSupportDirectory();
      _supportDirPath = baseDir.path;
      _cacheDir = Directory('${baseDir.path}/smart_audio_cache');
      if (!await _cacheDir!.exists()) {
        await _cacheDir!.create(recursive: true);
      }

      if (!Hive.isBoxOpen(boxName)) {
        await Hive.openBox(boxName);
      }
      if (!Hive.isBoxOpen(statsBoxName)) {
        await Hive.openBox(statsBoxName);
      }

      _initialized = true;
      printINFO('[SmartAudioCache] Initialized at: ${_cacheDir!.path}');

      cleanupLegacyTempFiles().catchError((_) {});
      runEvictionPolicy().catchError((e) {
        printERROR('[SmartAudioCache] Eviction policy error on init: $e');
      });
    } catch (e) {
      printERROR('[SmartAudioCache] Failed to initialize: $e');
    }
  }

  Directory get cacheDirectory {
    if (_cacheDir == null) {
      throw StateError('SmartAudioCacheManager has not been initialized');
    }
    return _cacheDir!;
  }

  Future<void> cleanupLegacyTempFiles() async {
    if (_cacheDir == null || !await _cacheDir!.exists()) return;
    await for (final entity in _cacheDir!.list()) {
      if (entity is File &&
          (entity.path.endsWith('.part') ||
              entity.path.endsWith('.tmp') ||
              entity.path.endsWith('.merging'))) {
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
  }

  /// Computes cache storage cap dynamically based on free device disk space:
  /// - >= 30 GB free -> 4 GB (4096 MB)
  /// - 15 - 30 GB free -> 3 GB (3000 MB)
  /// - 8 - 15 GB free -> 2 GB (2000 MB)
  /// - 3 - 8 GB free -> 1 GB (1000 MB)
  /// - < 3 GB free -> up to 20% of free space (150-500 MB)
  Future<int> getDynamicMaxCacheMb() async {
    if (Hive.isBoxOpen('AppPrefs')) {
      final userPref = Hive.box('AppPrefs').get('maxCacheSizeMb');
      if (userPref is int && userPref > 0) {
        return userPref;
      }
    }
    try {
      if (_cacheDir != null) {
        final freeBytes =
            await PermissionService.getAvailableStorageBytes(_cacheDir!.path);
        if (freeBytes != null && freeBytes > 0) {
          final freeMb = freeBytes ~/ (1024 * 1024);
          if (freeMb >= 30 * 1024) return 4096;
          if (freeMb >= 15 * 1024) return 3000;
          if (freeMb >= 8 * 1024) return 2000;
          if (freeMb >= 3 * 1024) return 1000;
          return max(150, min(500, (freeMb * 0.2).toInt()));
        }
      }
    } catch (_) {}
    return defaultMaxCacheMb;
  }

  /// Fast synchronous check whether a song has a playable local/cached copy.
  bool isSongLocallyCachedSync(String songId) {
    if (songId.isEmpty) return false;
    try {
      if (Hive.isBoxOpen(boxName)) {
        final entry = Hive.box(boxName).get(songId);
        if (entry is Map) {
          final p = entry['filePath']?.toString();
          if (p != null && p.isNotEmpty && File(p).existsSync()) return true;
        }
      }
      if (Hive.isBoxOpen('SongDownloads') &&
          Hive.box('SongDownloads').containsKey(songId)) {
        return true;
      }
      if (Hive.isBoxOpen('SongsCache') &&
          Hive.box('SongsCache').containsKey(songId)) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// Returns top favorite & most-played songIds that are not yet cached locally.
  List<String> getTopAutoCacheCandidates({int limit = 20}) {
    final Set<String> seen = {};
    final List<(String id, int score)> ranked = [];
    try {
      if (Hive.isBoxOpen('LIBFAV')) {
        for (final key in Hive.box('LIBFAV').keys) {
          final id = key.toString();
          if (id.isNotEmpty && seen.add(id) && !isSongLocallyCachedSync(id)) {
            ranked.add((id, 1000 + _getPlayCount(id)));
          }
        }
      }
      if (Hive.isBoxOpen(statsBoxName)) {
        final stats = Hive.box(statsBoxName);
        for (final key in stats.keys) {
          final id = key.toString();
          final count = stats.get(id);
          if (id.isNotEmpty &&
              count is int &&
              count >= 2 &&
              seen.add(id) &&
              !isSongLocallyCachedSync(id)) {
            ranked.add((id, count));
          }
        }
      }
      ranked.sort((a, b) => b.$2.compareTo(a.$2));
    } catch (_) {}
    return ranked.take(limit).map((e) => e.$1).toList();
  }

  /// Get the complete cached local file path for a song if it exists and is valid.
  Future<String?> getCachedAudioPath(String songId) async {
    try {
      if (!_initialized) await init();

      for (final ext in const ['m4a', 'mp4', 'webm', 'mp3']) {
        final f = File('${cacheDirectory.path}/$songId.$ext');
        if (await f.exists() && await f.length() > 1024) {
          _touchLastAccessed(songId);
          return f.path;
        }
      }

      if (Hive.isBoxOpen(boxName)) {
        final box = Hive.box(boxName);
        final entry = box.get(songId);
        if (entry is Map) {
          final filePath = entry['filePath'] as String?;
          if (filePath != null) {
            final file = File(filePath);
            if (await file.exists() && await file.length() > 1024) {
              _touchLastAccessed(songId);
              return filePath;
            } else {
              await box.delete(songId);
            }
          }
        }
      }
    } catch (e) {
      printERROR('[SmartAudioCache] Error checking cached audio for $songId: $e');
    }
    return null;
  }

  /// True if [songId] has at least a cached start chunk (`0.chunk`) on disk so offline
  /// partial playback can begin instantaneously.
  Future<bool> hasPartialStartChunk(String songId) async {
    try {
      if (!_initialized) await init();
      final buf = _chunkCaches[songId];
      if (buf != null) {
        await buf.loadExistingSpans();
        if (buf.hasStartChunk()) return true;
      }
      final zeroChunk = File('${cacheDirectory.path}/chunks/$songId/0.chunk');
      return await zeroChunk.exists() && await zeroChunk.length() > 1024;
    } catch (_) {
      return false;
    }
  }

  void _touchLastAccessed(String songId) {
    try {
      if (!Hive.isBoxOpen(boxName)) return;
      final box = Hive.box(boxName);
      final entry = box.get(songId);
      if (entry is Map) {
        final map = Map<String, dynamic>.from(entry);
        map['lastAccessedMs'] = DateTime.now().millisecondsSinceEpoch;
        box.put(songId, map);
      }
    } catch (_) {}
  }

  int _getPlayCount(String songId) {
    int count = 0;
    if (Hive.isBoxOpen(statsBoxName)) {
      final val = Hive.box(statsBoxName).get(songId);
      if (val is int) count = max(count, val);
    }
    if (Hive.isBoxOpen(boxName)) {
      final entry = Hive.box(boxName).get(songId);
      if (entry is Map) {
        count = max(count, (entry['playCount'] as int?) ?? 0);
      }
    }
    return count;
  }

  List<String> _extractThumbUrls(String songId, Map<String, dynamic>? songMap) {
    final List<String> urls = [];
    final rawThumbs = songMap?['thumbnails'];
    if (rawThumbs is List) {
      for (final t in rawThumbs) {
        if (t is Map) {
          final u = t['url']?.toString().trim();
          if (u != null && u.startsWith('http') && !urls.contains(u)) {
            urls.add(u);
          }
        }
      }
    }
    final ytFallback = 'https://img.youtube.com/vi/$songId/hqdefault.jpg';
    if (!urls.contains(ytFallback)) urls.add(ytFallback);
    return urls;
  }

  /// Downloads and stores `<supportDir>/thumbnails/<songId>.png` locally for offline artwork.
  Future<String?> cacheThumbnailLocally(
    String songId, {
    List<String> candidateUrls = const [],
  }) async {
    final dirPath = _supportDirPath;
    if (dirPath == null || dirPath.isEmpty || songId.isEmpty) return null;
    final thumbFile = File('$dirPath/thumbnails/$songId.png');
    try {
      if (await thumbFile.exists() && await thumbFile.length() > 100) {
        return thumbFile.path;
      }
    } catch (_) {}

    if (_inFlightThumbDownloads.contains(songId)) return null;
    _inFlightThumbDownloads.add(songId);
    HttpClient? client;
    try {
      final thumbDir = Directory('$dirPath/thumbnails');
      if (!await thumbDir.exists()) {
        await thumbDir.create(recursive: true);
      }

      final urlsToTry = <String>[
        ...candidateUrls.where((u) => u.startsWith('http')),
        if (!candidateUrls.contains('https://img.youtube.com/vi/$songId/hqdefault.jpg'))
          'https://img.youtube.com/vi/$songId/hqdefault.jpg',
      ];

      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 6);
      for (final rawUrl in urlsToTry) {
        try {
          final req = await client.getUrl(Uri.parse(rawUrl));
          req.headers.set(HttpHeaders.userAgentHeader, 'Mozilla/5.0');
          final res = await req.close().timeout(const Duration(seconds: 8));
          if (res.statusCode == HttpStatus.ok) {
            final builder = BytesBuilder(copy: false);
            await for (final chunk in res) {
              builder.add(chunk);
            }
            final bytes = builder.takeBytes();
            if (bytes.length > 100) {
              final tmp = File('${thumbFile.path}.tmp');
              await tmp.writeAsBytes(bytes, flush: true);
              await tmp.rename(thumbFile.path);
              return thumbFile.path;
            }
          } else {
            await res.drain();
          }
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      _inFlightThumbDownloads.remove(songId);
      try {
        client?.close(force: true);
      } catch (_) {}
    }
    return null;
  }

  /// Collects all locally cached or downloaded songs sorted with Favorites & top plays first.
  List<MediaItem> getOfflinePlayableSongs({String? excludeSongId}) {
    final Map<String, MediaItem> uniqueSongs = {};

    MediaItem? safeParse(dynamic raw) {
      try {
        return MediaItemBuilder.fromJson(raw);
      } catch (_) {
        return null;
      }
    }

    try {
      if (Hive.isBoxOpen('SongsCache')) {
        for (final raw in Hive.box('SongsCache').values) {
          final item = safeParse(raw);
          if (item == null || item.id.isEmpty || item.id == excludeSongId) {
            continue;
          }
          final isFileUrl =
              (item.extras?['url']?.toString().startsWith('file://') ?? false);
          if (isSongLocallyCachedSync(item.id) || isFileUrl) {
            uniqueSongs[item.id] = item;
          }
        }
      }
      if (Hive.isBoxOpen('SongDownloads')) {
        for (final raw in Hive.box('SongDownloads').values) {
          final item = safeParse(raw);
          if (item == null || item.id.isEmpty || item.id == excludeSongId) {
            continue;
          }
          uniqueSongs.putIfAbsent(item.id, () => item);
        }
      }
    } catch (_) {}

    final list = uniqueSongs.values.toList();
    list.sort((a, b) {
      final aFav =
          Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(a.id);
      final bFav =
          Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(b.id);
      if (aFav != bFav) return bFav ? 1 : -1;

      int aPlays = 0;
      int bPlays = 0;
      if (Hive.isBoxOpen(statsBoxName)) {
        final stats = Hive.box(statsBoxName);
        aPlays = (stats.get(a.id) as int?) ?? 0;
        bPlays = (stats.get(b.id) as int?) ?? 0;
      }
      return bPlays.compareTo(aPlays);
    });
    return list;
  }

  Map<String, dynamic>? _findExistingSongMetadata(String songId) {
    if (Hive.isBoxOpen('SongsCache')) {
      final raw = Hive.box('SongsCache').get(songId);
      if (raw is Map) return Map<String, dynamic>.from(raw);
    }
    if (Hive.isBoxOpen('LIBFAV')) {
      final raw = Hive.box('LIBFAV').get(songId);
      if (raw is Map) return Map<String, dynamic>.from(raw);
    }
    if (Hive.isBoxOpen('LIBRP')) {
      final box = Hive.box('LIBRP');
      for (final raw in box.values) {
        if (raw is Map && raw['videoId'] == songId) {
          return Map<String, dynamic>.from(raw);
        }
      }
    }
    return null;
  }

  Map<String, dynamic> _buildValidSongsCacheEntry({
    required String songId,
    required String filePath,
    String? title,
    String? artist,
    Map<String, dynamic>? mediaItemJson,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = mediaItemJson != null
        ? Map<String, dynamic>.from(mediaItemJson)
        : _findExistingSongMetadata(songId);

    final resolvedTitle = (title != null && title.trim().isNotEmpty && title != 'null')
        ? title.trim()
        : (existing?['title']?.toString().trim().isNotEmpty == true
            ? existing!['title'].toString().trim()
            : songId);

    List<Map<String, dynamic>> resolvedArtists = [];
    final rawArtists = existing?['artists'];
    if (rawArtists is List && rawArtists.isNotEmpty) {
      resolvedArtists = rawArtists
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } else if (artist != null && artist.trim().isNotEmpty && artist != 'null') {
      resolvedArtists = [
        {'name': artist.trim()}
      ];
    }

    List<Map<String, dynamic>> resolvedThumbs = [];
    final rawThumbs = existing?['thumbnails'];
    if (rawThumbs is List &&
        rawThumbs.isNotEmpty &&
        rawThumbs[0] is Map &&
        (rawThumbs[0]['url']?.toString().isNotEmpty ?? false)) {
      resolvedThumbs = rawThumbs
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } else {
      resolvedThumbs = [
        {'url': 'https://img.youtube.com/vi/$songId/hqdefault.jpg'}
      ];
    }

    final int itag = filePath.endsWith('.webm') ? 251 : 140;
    return {
      ...?existing,
      'videoId': songId,
      'title': resolvedTitle,
      if (resolvedArtists.isNotEmpty) 'artists': resolvedArtists,
      'thumbnails': resolvedThumbs,
      'date': existing?['date'] ?? now,
      'url': 'file://$filePath',
      'streamInfo': [
        true,
        {'url': 'file://$filePath', 'itag': itag}
      ],
    };
  }

  Future<void> upsertCachedSongMetadata(Map<String, dynamic> mediaItemJson) async {
    try {
      final songId = mediaItemJson['videoId']?.toString();
      if (songId == null || songId.isEmpty) return;
      if (!_initialized) await init();
      final cachedPath = await getCachedAudioPath(songId);
      if (cachedPath == null) return;
      if (!Hive.isBoxOpen('SongsCache')) return;

      final entry = _buildValidSongsCacheEntry(
        songId: songId,
        filePath: cachedPath,
        mediaItemJson: mediaItemJson,
      );
      await Hive.box('SongsCache').put(songId, entry);

      if (Hive.isBoxOpen(boxName)) {
        final meta = Hive.box(boxName).get(songId);
        if (meta is Map) {
          final updated = Map<String, dynamic>.from(meta);
          updated['title'] = entry['title'];
          final artists = entry['artists'];
          if (artists is List && artists.isNotEmpty && artists[0] is Map) {
            updated['artist'] = artists
                .whereType<Map>()
                .map((e) => e['name']?.toString() ?? '')
                .where((s) => s.isNotEmpty)
                .join(', ');
          }
          await Hive.box(boxName).put(songId, updated);
        }
      }
      onCacheRegistered?.call(songId);
      cacheThumbnailLocally(
        songId,
        candidateUrls: _extractThumbUrls(songId, entry),
      ).catchError((_) => null);
    } catch (_) {}
  }

  /// Ensures every file present in SmartCacheMetadata has a valid MediaItemBuilder-
  /// compatible entry in `SongsCache` so it appears cleanly in Playlists -> Cached / Offline.
  Future<int> repairSongsCacheFromMetadata() async {
    int repaired = 0;
    try {
      if (!_initialized) await init();
      if (!Hive.isBoxOpen(boxName) || !Hive.isBoxOpen('SongsCache')) return 0;

      final metaBox = Hive.box(boxName);
      final songsCacheBox = Hive.box('SongsCache');
      for (final key in metaBox.keys.toList()) {
        final meta = metaBox.get(key);
        if (meta is! Map) continue;
        final songId = meta['songId']?.toString() ?? key.toString();
        final filePath = meta['filePath']?.toString();
        if (songId.isEmpty || filePath == null || !await File(filePath).exists()) {
          continue;
        }
        final existing = songsCacheBox.get(songId);
        final bool needsRepair = existing is! Map ||
            existing['videoId'] == null ||
            existing['title'] == null ||
            existing['thumbnails'] is! List ||
            (existing['thumbnails'] as List).isEmpty;
        if (needsRepair) {
          final valid = _buildValidSongsCacheEntry(
            songId: songId,
            filePath: filePath,
            title: meta['title']?.toString(),
            artist: meta['artist']?.toString(),
          );
          await songsCacheBox.put(songId, valid);
          cacheThumbnailLocally(
            songId,
            candidateUrls: _extractThumbUrls(songId, valid),
          ).catchError((_) => null);
          repaired++;
        } else {
          // Ensure missing local thumbnail for already-cached tracks is fetched lazily
          cacheThumbnailLocally(
            songId,
            candidateUrls: _extractThumbUrls(
              songId,
              Map<String, dynamic>.from(existing),
            ),
          ).catchError((_) => null);
        }
      }
    } catch (e) {
      printERROR('[SmartAudioCache] Error repairing SongsCache metadata: $e');
    }
    return repaired;
  }

  Future<void> registerCachedFile({
    required String songId,
    required String filePath,
    int? sizeBytes,
    String? title,
    String? artist,
    bool? isFavorite,
    Map<String, dynamic>? mediaItemJson,
  }) async {
    try {
      if (!_initialized) await init();
      if (!Hive.isBoxOpen(boxName)) return;

      final file = File(filePath);
      if (!await file.exists()) return;

      final actualSize = sizeBytes ?? await file.length();
      if (actualSize < 1024) return;

      final validSongsEntry = Hive.isBoxOpen('SongsCache')
          ? _buildValidSongsCacheEntry(
              songId: songId,
              filePath: filePath,
              title: title,
              artist: artist,
              mediaItemJson: mediaItemJson,
            )
          : null;

      final box = Hive.box(boxName);
      final now = DateTime.now().millisecondsSinceEpoch;
      final existing = box.get(songId);
      final int trackedPlays = _getPlayCount(songId);
      final int existingPlayCount = max(
        1,
        max(trackedPlays, (existing is Map) ? ((existing['playCount'] as int?) ?? 1) : 1),
      );
      final bool favStatus = isFavorite ??
          ((existing is Map && existing['isFavorite'] == true) ||
              (Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(songId)));

      final resolvedTitle = (title != null && title.isNotEmpty && title != 'null')
          ? title
          : validSongsEntry?['title']?.toString();
      final resolvedArtist = (artist != null && artist.isNotEmpty && artist != 'null')
          ? artist
          : (validSongsEntry?['artists'] is List && (validSongsEntry!['artists'] as List).isNotEmpty
              ? (validSongsEntry['artists'] as List)
                  .whereType<Map>()
                  .map((e) => e['name']?.toString() ?? '')
                  .where((s) => s.isNotEmpty)
                  .join(', ')
              : null);

      final entry = {
        'songId': songId,
        'filePath': filePath,
        'fileSizeBytes': actualSize,
        'lastAccessedMs': now,
        'cachedDateMs': now,
        'playCount': existingPlayCount,
        'isFavorite': favStatus,
        'title': resolvedTitle,
        'artist': resolvedArtist,
      };

      await box.put(songId, entry);

      if (validSongsEntry != null && Hive.isBoxOpen('SongsCache')) {
        await Hive.box('SongsCache').put(songId, validSongsEntry);
      }

      printINFO(
          '[SmartAudioCache] Cached "$resolvedTitle" ($songId, ${(actualSize / (1024 * 1024)).toStringAsFixed(2)} MB, plays: $existingPlayCount, fav: $favStatus)');

      onCacheRegistered?.call(songId);
      cacheThumbnailLocally(
        songId,
        candidateUrls: _extractThumbUrls(songId, validSongsEntry),
      ).catchError((_) => null);

      runEvictionPolicy().catchError((e) {
        printERROR('[SmartAudioCache] Eviction policy error: $e');
      });
    } catch (e) {
      printERROR('[SmartAudioCache] Error registering cached file for $songId: $e');
    }
  }

  Future<void> recordSongPlay(String songId, {bool isFavorite = false}) async {
    try {
      if (!_initialized) await init();
      final nextCount = _getPlayCount(songId) + 1;
      if (Hive.isBoxOpen(statsBoxName)) {
        await Hive.box(statsBoxName).put(songId, nextCount);
      }
      if (Hive.isBoxOpen(boxName)) {
        final box = Hive.box(boxName);
        final entry = box.get(songId);
        if (entry is Map) {
          final map = Map<String, dynamic>.from(entry);
          map['playCount'] = nextCount;
          map['lastAccessedMs'] = DateTime.now().millisecondsSinceEpoch;
          if (isFavorite) map['isFavorite'] = true;
          await box.put(songId, map);
        }
      }
    } catch (_) {}
  }

  Future<void> setSongFavorite(String songId, bool isFavorite) async {
    try {
      if (!_initialized) await init();
      if (!Hive.isBoxOpen(boxName)) return;
      final box = Hive.box(boxName);
      final entry = box.get(songId);
      if (entry is Map) {
        final map = Map<String, dynamic>.from(entry);
        map['isFavorite'] = isFavorite;
        await box.put(songId, map);
      }
    } catch (_) {}
  }

  Future<String?> saveSongBytes({
    required String songId,
    required List<int> bytes,
    String? title,
    String? artist,
    bool isFavorite = false,
  }) async {
    try {
      if (!_initialized) await init();
      final targetFile = File('${cacheDirectory.path}/$songId.m4a');
      await targetFile.writeAsBytes(bytes, flush: true);
      await registerCachedFile(
        songId: songId,
        filePath: targetFile.path,
        sizeBytes: bytes.length,
        title: title,
        artist: artist,
        isFavorite: isFavorite,
      );
      return targetFile.path;
    } catch (e) {
      printERROR('[SmartAudioCache] Error saving song bytes for $songId: $e');
      return null;
    }
  }

  /// LRU + 60-day eviction; Favorites & songs played >= 3 times are permanently pinned.
  Future<void> runEvictionPolicy() {
    if (_activeEviction != null) {
      _evictionPendingRerun = true;
      return _activeEviction!;
    }
    final completer = Completer<void>();
    _activeEviction = completer.future;
    () async {
      try {
        do {
          _evictionPendingRerun = false;
          await _runEvictionPolicyImpl();
        } while (_evictionPendingRerun);
      } finally {
        _activeEviction = null;
        if (!completer.isCompleted) completer.complete();
      }
    }();
    return _activeEviction!;
  }

  Future<void> _runEvictionPolicyImpl() async {
    try {
      if (!_initialized) await init();
      if (!Hive.isBoxOpen(boxName)) return;

      final box = Hive.box(boxName);
      final now = DateTime.now().millisecondsSinceEpoch;

      final maxCacheMb = await getDynamicMaxCacheMb();
      final maxCacheBytes = maxCacheMb * 1024 * 1024;
      const inactiveCutoffMs = defaultMaxInactiveDays * 24 * 60 * 60 * 1000;
      final inactiveCutoff = now - inactiveCutoffMs;

      final List<Map<String, dynamic>> validEntries = [];
      int totalSizeBytes = 0;

      final keys = box.keys.toList();
      for (final key in keys) {
        final val = box.get(key);
        if (val is Map) {
          final entry = Map<String, dynamic>.from(val);
          final sId = (entry['songId'] as String?) ?? key.toString();
          final filePath = entry['filePath'] as String?;
          final lastAccessed = (entry['lastAccessedMs'] as int?) ?? 0;
          final size = (entry['fileSizeBytes'] as int?) ?? 0;
          final isFav = (entry['isFavorite'] == true) ||
              (Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(sId));
          final playCount = max(
            _getPlayCount(sId),
            (entry['playCount'] as int?) ?? 1,
          );
          final isPinned = isFav || playCount >= 3;

          if (!isPinned && lastAccessed > 0 && lastAccessed < inactiveCutoff) {
            if (filePath != null) {
              final f = File(filePath);
              if (await f.exists()) await f.delete();
            }
            await box.delete(key);
            continue;
          }

          if (filePath != null) {
            final f = File(filePath);
            if (await f.exists()) {
              totalSizeBytes += size;
              validEntries.add(entry);
            } else {
              await box.delete(key);
            }
          } else {
            await box.delete(key);
          }
        }
      }

      // Account for partial chunk folders too & keep at most 40 partial chunk folders
      final chunksRoot = Directory('${cacheDirectory.path}/chunks');
      if (await chunksRoot.exists()) {
        final chunkDirs = <Directory>[];
        await for (final d in chunksRoot.list()) {
          if (d is Directory) {
            chunkDirs.add(d);
            await for (final f in d.list()) {
              if (f is File) totalSizeBytes += await f.length();
            }
          }
        }
        if (chunkDirs.length > 40) {
          chunkDirs.sort((a, b) => a.statSync().modified.compareTo(b.statSync().modified));
          for (final old in chunkDirs.take(chunkDirs.length - 40)) {
            final name = old.uri.pathSegments.where((s) => s.isNotEmpty).last;
            if (!_chunkCaches.containsKey(name)) {
              try {
                await old.delete(recursive: true);
              } catch (_) {}
            }
          }
        }
      }

      if (totalSizeBytes > maxCacheBytes) {
        final unpinned = <Map<String, dynamic>>[];
        final softPinned = <Map<String, dynamic>>[]; // playCount >= 3 but not favorite

        for (final e in validEntries) {
          final sId = (e['songId'] as String?) ?? '';
          final isFav = (e['isFavorite'] == true) ||
              (Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(sId));
          final plays = max(_getPlayCount(sId), (e['playCount'] as int?) ?? 1);
          if (!isFav && plays < 3) {
            unpinned.add(e);
          } else if (!isFav) {
            softPinned.add({...e, '_plays': plays});
          }
        }

        unpinned.sort((a, b) {
          final aTime = (a['lastAccessedMs'] as int?) ?? 0;
          final bTime = (b['lastAccessedMs'] as int?) ?? 0;
          return aTime.compareTo(bTime);
        });

        final targetBytes = (maxCacheBytes * 0.85).toInt();
        for (final entry in unpinned) {
          if (totalSizeBytes <= targetBytes) break;

          final sId = entry['songId'] as String;
          final fPath = entry['filePath'] as String?;
          final sSize = (entry['fileSizeBytes'] as int?) ?? 0;

          if (fPath != null) {
            final f = File(fPath);
            if (await f.exists()) await f.delete();
          }
          await box.delete(sId);
          totalSizeBytes -= sSize;
        }

        // Tier 2: Only if still over 100% quota, evict least-played / oldest non-favorite pinned tracks
        if (totalSizeBytes > maxCacheBytes && softPinned.isNotEmpty) {
          softPinned.sort((a, b) {
            final pCmp = (a['_plays'] as int).compareTo(b['_plays'] as int);
            if (pCmp != 0) return pCmp;
            return ((a['lastAccessedMs'] as int?) ?? 0)
                .compareTo((b['lastAccessedMs'] as int?) ?? 0);
          });
          final softTarget = (maxCacheBytes * 0.95).toInt();
          for (final entry in softPinned) {
            if (totalSizeBytes <= softTarget) break;
            final sId = entry['songId'] as String;
            final fPath = entry['filePath'] as String?;
            final sSize = (entry['fileSizeBytes'] as int?) ?? 0;
            if (fPath != null) {
              final f = File(fPath);
              if (await f.exists()) await f.delete();
            }
            await box.delete(sId);
            totalSizeBytes -= sSize;
          }
        }
      }
    } catch (e) {
      printERROR('[SmartAudioCache] Error during eviction policy: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // Flow-Style Chunk Cache + Gentle Tail Completion
  // ---------------------------------------------------------------------------

  final Map<String, SongChunkCache> _chunkCaches = {};
  final Set<String> _inFlightCacheDownloads = {};
  bool _activeFillCancelled = false;
  String? _currentlyDownloadingSongId;

  static String resolveExtension({required String mimeType, String? url}) {
    if (mimeType.contains('webm')) return 'webm';
    if (url != null && url.contains('itag=18')) return 'mp4';
    return 'm4a';
  }

  SongChunkCache? getOrCreateChunkCache({
    required String songId,
    required int totalSize,
    required String mimeType,
    String? url,
  }) {
    final cacheEnabled =
        Hive.isBoxOpen('AppPrefs') ? (Hive.box('AppPrefs').get('cacheSongs') ?? true) : true;
    if (!cacheEnabled || !_initialized) return null;
    if (songId.isEmpty || songId == 'none') return null;

    final existing = _chunkCaches[songId];
    if (existing != null && !existing.isFinalized) {
      if (totalSize > 0 && existing.totalSize <= 0) {
        existing.totalSize = totalSize;
      }
      return existing;
    }

    final ext = resolveExtension(mimeType: mimeType, url: url);
    final dir = Directory('${cacheDirectory.path}/chunks/$songId');
    final cache = SongChunkCache(
      songId: songId,
      chunkDir: dir,
      ext: ext,
      totalSize: totalSize,
    );
    _chunkCaches[songId] = cache;
    // Keep at most 5 active SongChunkCache handles in RAM
    if (_chunkCaches.length > 5) {
      final oldest = _chunkCaches.keys.firstWhere((k) => k != songId);
      _chunkCaches.remove(oldest);
    }
    return cache;
  }

  void updateBufferTotalSize(String songId, int totalSize) {
    if (totalSize <= 0) return;
    final buf = _chunkCaches[songId];
    if (buf != null && buf.totalSize <= 0) {
      buf.totalSize = totalSize;
    }
  }

  /// Persists a prefetched starting chunk (e.g. from AudioChunkPreloader) immediately to disk
  /// so even if offline, the preloaded chunk stays cached on disk.
  Future<void> persistPrefetchedStartChunk({
    required String songId,
    required Uint8List bytes,
    required int totalSize,
    required String mimeType,
    required String url,
  }) async {
    if (bytes.isEmpty) return;
    if (!_initialized) await init();
    final cache = getOrCreateChunkCache(
      songId: songId,
      totalSize: totalSize,
      mimeType: mimeType,
      url: url,
    );
    await cache?.writeChunkNow(0, bytes);
  }

  Future<bool> tryFinalizeBuffer({
    required String songId,
    String? title,
    String? artist,
    bool allowEof = false,
    void Function(String songId)? onCached,
  }) async {
    final buf = _chunkCaches[songId];
    if (buf == null) return false;
    await buf.flushPending();
    final targetPath = '${cacheDirectory.path}/$songId.${buf.ext}';
    final committed = await buf.finalizeToTarget(targetPath, allowEof: allowEof);
    if (committed == null) return false;

    _chunkCaches.remove(songId);
    final isFav = Hive.isBoxOpen("LIBFAV") && Hive.box("LIBFAV").containsKey(songId);
    await registerCachedFile(
      songId: songId,
      filePath: committed.path,
      sizeBytes: await committed.length(),
      title: title,
      artist: artist,
      isFavorite: isFav,
    );
    onCached?.call(songId);
    return true;
  }

  /// Cancels any background tail-completion loop on track change, WITHOUT deleting partial chunks!
  void cancelIfDifferentSong(String newSongId) {
    if (_currentlyDownloadingSongId != null && _currentlyDownloadingSongId != newSongId) {
      cancelActiveDownloads();
    }
    // Flush any pending RAM batch for previous song so partial chunks stay safely on disk!
    for (final entry in _chunkCaches.entries) {
      if (entry.key != newSongId) {
        entry.value.flushPending();
      }
    }
  }

  void cancelActiveDownloads() {
    _activeFillCancelled = true;
    _inFlightCacheDownloads.clear();
    _currentlyDownloadingSongId = null;
  }

  /// Gently finishes caching remaining missing byte ranges of the currently playing song
  /// (after ExoPlayer's initial buffer is already healthy) so full offline replay works.
  Future<void> completeCurrentSongCache({
    required String songId,
    required String audioUrl,
    required int totalSize,
    required String mimeType,
    String? title,
    String? artist,
    bool Function()? shouldYieldBandwidth,
    void Function(String songId)? onCached,
  }) async {
    final cacheEnabled =
        Hive.isBoxOpen('AppPrefs') ? (Hive.box('AppPrefs').get('cacheSongs') ?? true) : true;
    if (!cacheEnabled) return;
    if (audioUrl.isEmpty || audioUrl.startsWith('file://')) return;
    if (_inFlightCacheDownloads.contains(songId)) return;

    if (!_initialized) await init();

    final existing = await getCachedAudioPath(songId);
    if (existing != null) {
      onCached?.call(songId);
      return;
    }
    if (Hive.isBoxOpen('SongDownloads') &&
        Hive.box('SongDownloads').containsKey(songId)) {
      onCached?.call(songId);
      return;
    }

    if (_currentlyDownloadingSongId != null && _currentlyDownloadingSongId != songId) {
      cancelActiveDownloads();
    }

    _activeFillCancelled = false;
    _currentlyDownloadingSongId = songId;
    _inFlightCacheDownloads.add(songId);

    final cache = getOrCreateChunkCache(
      songId: songId,
      totalSize: totalSize,
      mimeType: mimeType,
      url: audioUrl,
    );
    if (cache == null) {
      _inFlightCacheDownloads.remove(songId);
      return;
    }
    await cache.loadExistingSpans();
    await cache.flushPending();

    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 10);
    client.idleTimeout = const Duration(seconds: 15);
    client.autoUncompress = false;

    const int chunkSize = 256 * 1024; // 256 KB gentle chunks (~16s pure audio)
    int consecutiveErrors = 0;

    try {
      while (!_activeFillCancelled && _currentlyDownloadingSongId == songId) {
        if (cache.isFinalized) {
          onCached?.call(songId);
          break;
        }
        if (cache.isComplete()) {
          await tryFinalizeBuffer(
            songId: songId,
            title: title,
            artist: artist,
            onCached: onCached,
          );
          break;
        }

        if (shouldYieldBandwidth?.call() == true) {
          await Future.delayed(const Duration(milliseconds: 300));
          continue;
        }

        final gap = cache.totalSize > 0
            ? cache.nextMissingRange(chunkSize)
            : (0, chunkSize - 1);

        if (gap == null) {
          await Future.delayed(const Duration(milliseconds: 250));
          continue;
        }

        try {
          final req = await client.getUrl(Uri.parse(audioUrl));
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=${gap.$1}-${gap.$2}');
          req.headers.set(
            HttpHeaders.userAgentHeader,
            StreamProxy.resolveUserAgent(audioUrl),
          );
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

          final res = await req.close().timeout(const Duration(seconds: 15));

          if (cache.totalSize <= 0) {
            final cr = res.headers.value(HttpHeaders.contentRangeHeader);
            if (cr != null) {
              final slashIdx = cr.lastIndexOf('/');
              if (slashIdx != -1) {
                final parsedTotal = int.tryParse(cr.substring(slashIdx + 1).trim()) ?? 0;
                if (parsedTotal > 0) cache.totalSize = parsedTotal;
              }
            } else if (res.statusCode == HttpStatus.ok && res.contentLength > 0) {
              cache.totalSize = res.contentLength;
            }
          }

          if (res.statusCode == HttpStatus.ok ||
              res.statusCode == HttpStatus.partialContent) {
            final builder = BytesBuilder(copy: false);
            await for (final chunk in res) {
              if (_activeFillCancelled || _currentlyDownloadingSongId != songId) {
                break;
              }
              builder.add(chunk);
            }
            final bytes = builder.takeBytes();
            if (bytes.isNotEmpty) {
              await cache.writeChunkNow(gap.$1, bytes);
              consecutiveErrors = 0;

              if (res.statusCode == HttpStatus.ok && cache.totalSize <= 0) {
                cache.totalSize = gap.$1 + bytes.length;
              }
            } else {
              consecutiveErrors++;
            }
          } else {
            await res.drain();
            if (res.statusCode == HttpStatus.forbidden ||
                res.statusCode == 410 ||
                res.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
              if (res.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
                  cache.hasStartChunk()) {
                await tryFinalizeBuffer(
                  songId: songId,
                  title: title,
                  artist: artist,
                  allowEof: true,
                  onCached: onCached,
                );
              }
              break;
            }
            consecutiveErrors++;
          }
        } catch (_) {
          consecutiveErrors++;
        }

        if (consecutiveErrors >= 3) break;
      }
    } catch (e) {
      printERROR('[SmartAudioCache] Error completing cache ($songId): $e');
    } finally {
      _inFlightCacheDownloads.remove(songId);
      if (_currentlyDownloadingSongId == songId) {
        _currentlyDownloadingSongId = null;
      }
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> clearAllCache() async {
    try {
      cancelActiveDownloads();
      _chunkCaches.clear();

      if (!_initialized) await init();
      if (Hive.isBoxOpen(boxName)) {
        await Hive.box(boxName).clear();
      }
      if (_cacheDir != null && await _cacheDir!.exists()) {
        await for (final file in _cacheDir!.list()) {
          try {
            await file.delete(recursive: true);
          } catch (_) {}
        }
      }
      printINFO('[SmartAudioCache] All cache cleared successfully');
    } catch (e) {
      printERROR('[SmartAudioCache] Error clearing cache: $e');
    }
  }

  /// Clears only temporary/unpinned cached songs, preserving Favorites and >=3 play songs.
  Future<int> clearUnpinnedCache() async {
    int freedBytes = 0;
    try {
      if (!_initialized) await init();
      if (!Hive.isBoxOpen(boxName)) return 0;
      final box = Hive.box(boxName);
      for (final key in box.keys.toList()) {
        final val = box.get(key);
        if (val is! Map) continue;
        final sId = (val['songId'] as String?) ?? key.toString();
        final isFav = (val['isFavorite'] == true) ||
            (Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(sId));
        final plays = max(_getPlayCount(sId), (val['playCount'] as int?) ?? 1);
        if (isFav || plays >= 3) continue;

        final fPath = val['filePath']?.toString();
        final size = (val['fileSizeBytes'] as int?) ?? 0;
        if (fPath != null) {
          final f = File(fPath);
          if (await f.exists()) await f.delete();
        }
        await box.delete(key);
        freedBytes += size;
      }
      // Also clean stale partial chunk folders not currently active
      if (_cacheDir != null) {
        final chunksRoot = Directory('${_cacheDir!.path}/chunks');
        if (await chunksRoot.exists()) {
          await for (final d in chunksRoot.list()) {
            if (d is Directory) {
              final name = d.uri.pathSegments.where((s) => s.isNotEmpty).last;
              if (!_chunkCaches.containsKey(name) &&
                  _currentlyDownloadingSongId != name) {
                try {
                  await d.delete(recursive: true);
                } catch (_) {}
              }
            }
          }
        }
      }
    } catch (e) {
      printERROR('[SmartAudioCache] Error clearing unpinned cache: $e');
    }
    return freedBytes;
  }

  Future<({int usedBytes, int maxBytes, int totalSongs, int pinnedSongs})>
      getCacheStats() async {
    if (!_initialized) await init();
    final maxMb = await getDynamicMaxCacheMb();
    int used = 0;
    int totalSongs = 0;
    int pinnedSongs = 0;
    try {
      if (Hive.isBoxOpen(boxName)) {
        final box = Hive.box(boxName);
        for (final val in box.values) {
          if (val is! Map) continue;
          final sId = val['songId']?.toString() ?? '';
          used += (val['fileSizeBytes'] as int?) ?? 0;
          totalSongs++;
          final isFav = (val['isFavorite'] == true) ||
              (Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').containsKey(sId));
          final plays = max(_getPlayCount(sId), (val['playCount'] as int?) ?? 1);
          if (isFav || plays >= 3) pinnedSongs++;
        }
      }
    } catch (_) {}
    return (
      usedBytes: used,
      maxBytes: maxMb * 1024 * 1024,
      totalSongs: totalSongs,
      pinnedSongs: pinnedSongs,
    );
  }

  int getTotalCacheSizeBytes() {
    try {
      if (!Hive.isBoxOpen(boxName)) return 0;
      final box = Hive.box(boxName);
      int total = 0;
      for (final val in box.values) {
        if (val is Map) {
          total += (val['fileSizeBytes'] as int?) ?? 0;
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }
}
