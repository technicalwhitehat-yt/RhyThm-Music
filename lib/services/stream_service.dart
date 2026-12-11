// ignore_for_file: constant_identifier_names

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hive/hive.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'client_gate_tracker.dart';
import 'n_param_decoder.dart';

// ---------------------------------------------------------------------------
// FLOW'S LADDER LOGIC — Ported to Dart for RhyThm Music
//
// Flow's exact client ladder (InnerTubeVideoStreamExtractor.kt):
//
//  Step 1: FAST PATH — VISIONOS client
//          Direct adaptive URLs, NO `n` param, NO PoToken needed.
//          GVS serves them without attestation. If gated → TV_TIZEN.
//
//  Step 2: TV_TIZEN fallback (when VISIONOS is gated by GVS)
//          Signed URLs → signatures + n-param decoded via PipePipe remote API.
//
//  Step 3: GATED FALLBACK — ANDROID_VR clients
//          GVS cuts them off ~60s in, but useful for initial load.
//          If video quality is capped, will attempt n-transform.
//
//  Step 4: MOBILE client (last resort, n-transform applied)
//
// Note: Flow also uses MWEB+SABR+BotGuard path. We skip that because
// BotGuard (WebView attestation) is not feasible in Flutter without a
// native plugin. VISIONOS replaces it for audio-only use cases.
// ---------------------------------------------------------------------------

// In-flight request coalescer — same videoId gets one HTTP call, not many.
// Ported from Flow's InFlightRequestCoalescer.kt
class _ExtractionCoalescer {
  final Map<String, Future<StreamProvider?>> _inFlight = {};

  Future<StreamProvider?> run(
      String videoId, Future<StreamProvider?> Function() compute) {
    final existing = _inFlight[videoId];
    if (existing != null) {
      return existing;
    }
    final future = compute().whenComplete(() {
      _inFlight.remove(videoId);
    });
    _inFlight[videoId] = future;
    return future;
  }
}

// ---- YouTube Client Definitions (from Flow's YouTubeClient.kt) ------------

class _YTClient {
  final String name;
  final String version;
  final String clientId;
  final String userAgent;
  final String? osName;
  final String? osVersion;
  final String? deviceMake;
  final String? deviceModel;
  final bool needsNTransform; // does this client's URLs have n-param throttle?
  final bool needsSigDecode;  // does this client use signatureCipher?

  const _YTClient({
    required this.name,
    required this.version,
    required this.clientId,
    required this.userAgent,
    this.osName,
    this.osVersion,
    this.deviceMake,
    this.deviceModel,
    this.needsNTransform = true,
    this.needsSigDecode = false,
  });
}

// VISIONOS — Flow's PRIMARY fast client. Direct URLs, NO n-param, NO PoToken.
// "GVS serves its formats without a PO Token and without an `n` parameter,
//  so it reaches first frame with no attestation and no nsig decode"
//  — Flow source comment
const _kVISIONOS = _YTClient(
  name: 'VISIONOS',
  version: '1.02',
  clientId: '101',
  userAgent:
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/26.0 Safari/605.1.15',
  osName: 'visionOS',
  osVersion: '26.5.23O471',
  deviceMake: 'Apple',
  deviceModel: 'RealityDevice17,1',
  needsNTransform: false, // KEY: No n-param = no throttle at all
  needsSigDecode: false,
);

// TV_TIZEN — Flow's fallback when VISIONOS is gated by GVS.
// Serves past the "one-minute wall". URLs are signed, so needs PipePipe decode.
const _kTV_TIZEN = _YTClient(
  name: 'TVHTML5',
  version: '5.20260707',
  clientId: '7',
  userAgent:
      'Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 '
      '(KHTML, like Gecko) Version/2.4.0 TV Safari/538.1',
  osName: 'Tizen',
  osVersion: '2.4.0',
  deviceMake: 'Samsung',
  deviceModel: 'SmartTV',
  needsNTransform: true,
  needsSigDecode: true,
);

// IOS — Reliable fallback, direct adaptive URLs
const _kIOS = _YTClient(
  name: 'IOS',
  version: '21.03.1',
  clientId: '5',
  userAgent:
      'com.google.ios.youtube/21.03.1 (iPhone16,2; U; CPU iOS 18_2 like Mac OS X;)',
  osName: 'iOS',
  osVersion: '18.2.22C152',
  deviceMake: 'Apple',
  deviceModel: 'iPhone16,2',
  needsNTransform: false, // IOS client direct URLs
  needsSigDecode: false,
);

const _kANDROID = _YTClient(
  name: 'ANDROID',
  version: '20.10.38',
  clientId: '3',
  userAgent: 'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
  osName: 'Android',
  osVersion: '11',
  needsNTransform: false,
  needsSigDecode: false,
);

const _kANDROID_VR = _YTClient(
  name: 'ANDROID_VR',
  version: '1.65.10',
  clientId: '28',
  userAgent:
      'com.google.android.apps.youtube.vr.oculus/1.65.10 '
      '(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
  osName: 'Android',
  osVersion: '12L',
  deviceMake: 'Oculus',
  deviceModel: 'Quest 3',
  needsNTransform: false,
  needsSigDecode: false,
);

// ---- StreamProvider (main public class) ------------------------------------

class StreamProvider {
  final bool playable;
  final List<Audio>? audioFormats;
  final String statusMSG;

  StreamProvider({
    required this.playable,
    this.audioFormats,
    this.statusMSG = '',
  });

  static final _ExtractionCoalescer _coalescer = _ExtractionCoalescer();
  static const Duration _perClientTimeout = Duration(milliseconds: 4000);

  /// Main entry point — mirrors Flow's InnerTubeVideoStreamExtractor.extract()
  static Future<StreamProvider> fetch(
    String videoId, {
    bool bypassPrimary = false,
  }) async {
    final cacheKey = bypassPrimary ? '$videoId:alt' : videoId;
    final result = await _coalescer.run(
      cacheKey,
      () => _walkLadder(videoId, bypassPrimary: bypassPrimary),
    );
    if (result != null && result.validAudioFormats.isNotEmpty) {
      return result;
    }
    return StreamProvider(
      playable: false,
      statusMSG: 'No valid audio stream available (all candidates rejected or gated)',
    );
  }

  /// When an unattested stream gets 403 on seek past 1MB (e.g. Topic audio stubs),
  /// resolves the full official video counterpart with unthrottled tag 18 ratebypass stream.
  static Future<StreamProvider?> fetchCounterpart(String songId) async {
    try {
      final yt = YoutubeExplode();
      try {
        final video = await yt.videos.get(songId);
        final title = video.title;
        final searchResults = await yt.search.search(title);
        for (final v in searchResults.take(3)) {
          if (v.id.value == songId) continue;
          final m = await yt.videos.streamsClient.getManifest(
            v.id.value,
            ytClients: [YoutubeApiClient.androidSdkless],
            requireWatchPage: false,
          );
          final tag18 = m.muxed.cast<MuxedStreamInfo?>().firstWhere(
            (s) => s?.tag == 18,
            orElse: () => null,
          );
          if (tag18 != null && tag18.size.totalBytes > 2000000) {
            return StreamProvider(
              playable: true,
              statusMSG: 'OK',
              audioFormats: [
                Audio(
                  itag: 18,
                  audioCodec: Codec.mp4a,
                  bitrate: tag18.bitrate.bitsPerSecond,
                  duration: v.duration?.inMilliseconds ?? 0,
                  loudnessDb: 0.0,
                  url: tag18.url.toString(),
                  size: tag18.size.totalBytes,
                )
              ],
            );
          }
        }
      } finally {
        yt.close();
      }
    } catch (_) {}
    return null;
  }

  static final HttpClient _sharedLadderHttpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 6;

  static String? _visitorData;
  static int _visitorExpiryMs = 0;
  static Future<String?>? _visitorFetchInFlight;

  /// Pre-warms YouTube Music visitor identity & PipePipe decoder at startup.
  static void warmup() {
    NParamDecoder.warmup();
    ensureVisitorData();
  }

  /// Ensures a valid YouTube Music VISITOR_DATA token is available.
  /// Passing this in VISIONOS / TVHTML5 /player requests eliminates LOGIN_REQUIRED
  /// walls and preserves seekability past 1 MB.
  static Future<String?> ensureVisitorData({bool forceRefresh = false}) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!forceRefresh && _visitorData != null && nowMs < _visitorExpiryMs) {
      return _visitorData;
    }

    if (!forceRefresh && Hive.isBoxOpen('AppPrefs')) {
      final stored = Hive.box('AppPrefs').get('visitorId');
      if (stored is Map && stored['id'] != null) {
        final id = stored['id'].toString();
        if (id.isNotEmpty) {
          _visitorData = id;
          _visitorExpiryMs = nowMs + 30 * 60 * 1000;
          return id;
        }
      }
    }

    if (!forceRefresh && _visitorFetchInFlight != null) {
      return _visitorFetchInFlight;
    }

    final future = _fetchFreshVisitorData();
    _visitorFetchInFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_visitorFetchInFlight, future)) {
        _visitorFetchInFlight = null;
      }
    }
  }

  /// Fetches a brand-new visitor identity after a bot/stream wall (Flow reroll).
  static Future<String?> rerollVisitorData() =>
      ensureVisitorData(forceRefresh: true);

  static Future<String?> _fetchFreshVisitorData() async {
    try {
      final req = await _sharedLadderHttpClient
          .getUrl(Uri.parse('https://music.youtube.com/'))
          .timeout(const Duration(seconds: 4));
      req.headers.set(
        HttpHeaders.userAgentHeader,
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
      );
      req.headers.set(HttpHeaders.cookieHeader, 'CONSENT=YES+1');
      final res = await req.close().timeout(const Duration(seconds: 4));
      final html = await res.transform(utf8.decoder).join();
      final match = RegExp(r'ytcfg\.set\s*\(\s*({.+?})\s*\)\s*;').firstMatch(html);
      if (match != null) {
        final ytcfg = jsonDecode(match.group(1)!) as Map<String, dynamic>;
        final id = ytcfg['VISITOR_DATA']?.toString();
        if (id != null && id.isNotEmpty) {
          _visitorData = id;
          _visitorExpiryMs =
              DateTime.now().millisecondsSinceEpoch + 30 * 60 * 1000;
          if (Hive.isBoxOpen('AppPrefs')) {
            Hive.box('AppPrefs').put('visitorId', {
              'id': id,
              'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 2592000,
            });
          }
          return id;
        }
      }
    } catch (_) {}
    return _visitorData;
  }

  /// Races direct clients in parallel and returns the first playable result.
  /// Prefers a stream with ratebypass / itag 18 when available from mobile clients.
  static Future<StreamProvider?> _raceDirectClients(
    String videoId,
    List<_YTClient> clients, {
    String? visitorData,
  }) async {
    final active = clients.where((c) => !ClientGateTracker.isGated(c.name)).toList();
    if (active.isEmpty) return null;

    final completer = Completer<StreamProvider?>();
    int pending = active.length;

    for (final client in active) {
      _tryOneClient(videoId, client, visitorData: visitorData).then((res) {
        if (res != null && res.validAudioFormats.isNotEmpty && !completer.isCompleted) {
          completer.complete(res);
          return;
        }
        pending--;
        if (pending <= 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }).catchError((_) {
        pending--;
        if (pending <= 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      });
    }

    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => null,
    );
  }

  /// Multi-tier fast & seekable playback stream resolver:
  /// Step 1: VISIONOS with YouTube Music visitorData (~150-250ms, full 206 seekability).
  /// Step 2: TV_TIZEN (signed + n-transformed, full 206 seekability).
  /// Step 3: Parallel direct race (ANDROID, IOS, ANDROID_VR) — no YoutubeExplode 4K probe overhead.
  /// Step 4: Emergency fallbacks: YoutubeExplode -> Piped -> Counterpart.
  static Future<StreamProvider?> _walkLadder(
    String videoId, {
    bool bypassPrimary = false,
  }) async {
    String? visitorData = bypassPrimary
        ? await rerollVisitorData()
        : await ensureVisitorData();

    if (!bypassPrimary && !ClientGateTracker.isGated(_kVISIONOS.name)) {
      var vision = await _tryOneClient(
        videoId,
        _kVISIONOS,
        visitorData: visitorData,
        retryTimeoutOnce: true,
      );
      if (vision == null) {
        // If visitor identity caused LOGIN_REQUIRED/gate, reroll once and retry VISIONOS
        visitorData = await rerollVisitorData();
        vision = await _tryOneClient(
          videoId,
          _kVISIONOS,
          visitorData: visitorData,
        );
      }
      if (vision != null && vision.validAudioFormats.isNotEmpty) return vision;
    }

    // --- Step 2: TV_TIZEN (full-track seekable fallback) ---
    final tizen = await _tryTizenClient(videoId, visitorData: visitorData);
    if (tizen != null && tizen.validAudioFormats.isNotEmpty) return tizen;

    if (bypassPrimary && !ClientGateTracker.isGated(_kVISIONOS.name)) {
      final visionFresh = await _tryOneClient(
        videoId,
        _kVISIONOS,
        visitorData: visitorData,
      );
      if (visionFresh != null && visionFresh.validAudioFormats.isNotEmpty) {
        return visionFresh;
      }
    }

    // --- Step 3: Parallel direct InnerTube mobile clients (~200-350ms) ---
    final directRace = await _raceDirectClients(
      videoId,
      const [_kANDROID, _kANDROID_VR, _kIOS],
      visitorData: visitorData,
    );
    if (directRace != null && directRace.validAudioFormats.isNotEmpty) {
      return directRace;
    }

    // --- Step 4: YoutubeExplode fallback ---
    final explode = await _fetchYoutubeExplodeFallback(
      videoId,
      primaryClient: bypassPrimary
          ? YoutubeApiClient.android
          : YoutubeApiClient.androidSdkless,
      includeTvFallback: bypassPrimary,
    );
    if (explode != null && explode.isNotEmpty) {
      final provider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: explode,
      );
      if (provider.validAudioFormats.isNotEmpty) return provider;
    }

    // --- Step 5: PIPED EMERGENCY FALLBACK ---
    final piped = await _fetchPipedFallback(videoId);
    if (piped != null && piped.isNotEmpty) {
      final provider = StreamProvider(
        playable: true,
        statusMSG: 'OK',
        audioFormats: piped,
      );
      if (provider.validAudioFormats.isNotEmpty) return provider;
    }

    // --- Step 6: COUNTERPART RESOLUTION ---
    final counterpart = await fetchCounterpart(videoId);
    if (counterpart != null && counterpart.validAudioFormats.isNotEmpty) {
      return counterpart;
    }

    return null;
  }

  /// Flow's per-client extraction logic with n-transform + gate reporting
  static Future<StreamProvider?> _tryOneClient(
    String videoId,
    _YTClient client, {
    String? visitorData,
    bool retryTimeoutOnce = false,
  }) async {
    Map<String, dynamic>? json;

    Future<Map<String, dynamic>?> doRequest() async {
      try {
        final body = _buildRequestBody(
          videoId,
          client,
          visitorData: visitorData,
        );
        final uri = Uri.parse(
            'https://www.youtube.com/youtubei/v1/player?prettyPrint=false');
        final req = await _sharedLadderHttpClient
            .postUrl(uri)
            .timeout(_perClientTimeout);
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.headers.set(HttpHeaders.userAgentHeader, client.userAgent);
        req.headers.set('X-YouTube-Client-Name', client.clientId);
        req.headers.set('X-YouTube-Client-Version', client.version);
        req.headers.set('Origin', 'https://www.youtube.com');
        if (visitorData != null && visitorData.isNotEmpty) {
          req.headers.set('X-Goog-Visitor-Id', visitorData);
        }
        req.write(jsonEncode(body));

        final res = await req
            .close()
            .timeout(_perClientTimeout);
        if (res.statusCode != 200) {
          // 403 = client is being gated
          if (res.statusCode == 403) {
            ClientGateTracker.reportGated(client.name);
          }
          await res.drain();
          return null;
        }
        final responseBody = await res.transform(utf8.decoder).join();
        return jsonDecode(responseBody) as Map<String, dynamic>;
      } catch (_) {
        return null;
      }
    }

    try {
      json = await doRequest();
      // Flow: "retry once on cold-start timeout"
      if (json == null && retryTimeoutOnce) {
        json = await doRequest();
      }
    } catch (_) {
      return null;
    }

    if (json == null) return null;

    final status = json['playabilityStatus']?['status'] as String?;
    if (status != 'OK') {
      // If bot-walled, gate this client (Flow's ClientGateTracker behavior)
      if (status == 'LOGIN_REQUIRED' || status == 'UNPLAYABLE') {
        ClientGateTracker.reportGated(client.name);
      }
      return null;
    }

    // Parse formats
    final streamingData = json['streamingData'] as Map<String, dynamic>?;
    if (streamingData == null) return null;

    final formats = (streamingData['formats'] as List? ?? []);
    final adaptiveFormats = (streamingData['adaptiveFormats'] as List? ?? []);
    final allFormats = [...formats, ...adaptiveFormats];

    if (allFormats.isEmpty) return null;

    final playerLoudness =
        (json['playerConfig']?['audioConfig']?['loudnessDb'] as num?)
                ?.toDouble() ??
            0.0;

    // Extract audio formats
    final List<Audio> audioList = [];

    for (final f in allFormats) {
      if (f is! Map) continue;

      String? url = f['url'] as String?;

      // Handle signatureCipher (TV_TIZEN returns these)
      if ((url == null || url.isEmpty) && client.needsSigDecode) {
        final cipher = f['signatureCipher'] ?? f['cipher'];
        if (cipher != null) {
          url = await _decodeCipherUrl(cipher.toString());
        }
      }

      if (url == null || url.isEmpty) continue;

      final mimeType = f['mimeType'] as String? ?? '';
      final itag = f['itag'] as int? ?? 0;
      final isAudio =
          mimeType.startsWith('audio/mp4') || mimeType.startsWith('audio/webm');
      final isMuxedTag18 = itag == 18;

      if (!isAudio && !isMuxedTag18) continue;

      // Apply n-transform if needed, but SKIP if URL already has ratebypass=yes (itag 18 is never throttled!)
      final hasRatebypass = url.contains('ratebypass=yes') || isMuxedTag18;
      if (!hasRatebypass && client.needsNTransform && NParamDecoder.rawN(url) != null) {
        final transformed = await NParamDecoder.deobfuscateUrl(url);
        if (transformed != null) url = transformed;
      }

      final bitrate =
          (f['bitrate'] as num?)?.toInt() ?? (isMuxedTag18 ? 128000 : 0);
      final duration =
          int.tryParse(f['approxDurationMs']?.toString() ?? '') ?? 0;
      final size = int.tryParse(f['contentLength']?.toString() ?? '') ?? 0;
      final loudnessDb =
          (f['loudnessDb'] as num?)?.toDouble() ?? playerLoudness;
      final codec = (mimeType.contains('mp') || isMuxedTag18)
          ? Codec.mp4a
          : Codec.opus;

      // Reject suspicious dummy stubs or corrupted streams
      if (isSuspiciousAudioCandidate(
        itag: itag,
        bitrate: bitrate,
        size: size,
        durationMs: duration,
        url: url,
      )) {
        continue;
      }

      audioList.add(Audio(
        itag: itag,
        audioCodec: codec,
        bitrate: bitrate,
        duration: duration,
        loudnessDb: loudnessDb,
        url: url,
        size: size,
      ));
    }

    if (audioList.isEmpty) return null;

    return StreamProvider(
      playable: true,
      statusMSG: 'OK',
      audioFormats: audioList,
    );
  }

  /// TV_TIZEN resolver (Flow's TizenStreamResolver) — used when VISIONOS gated
  static Future<StreamProvider?> _tryTizenClient(
    String videoId, {
    String? visitorData,
  }) async {
    if (ClientGateTracker.isGated(_kTV_TIZEN.name)) return null;

    // Get signature timestamp from PipePipe (required for TV_TIZEN)
    final sts = await NParamDecoder.signatureTimestamp();
    if (sts == null) return null;

    try {
      final body = _buildRequestBody(
        videoId,
        _kTV_TIZEN,
        signatureTimestamp: sts,
        visitorData: visitorData,
      );
      final uri = Uri.parse(
          'https://www.youtube.com/youtubei/v1/player?prettyPrint=false');
      final req = await _sharedLadderHttpClient
          .postUrl(uri)
          .timeout(const Duration(seconds: 8));
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      req.headers.set(HttpHeaders.userAgentHeader, _kTV_TIZEN.userAgent);
      req.headers.set('X-YouTube-Client-Name', _kTV_TIZEN.clientId);
      req.headers.set('X-YouTube-Client-Version', _kTV_TIZEN.version);
      req.headers.set('Origin', 'https://www.youtube.com');
      if (visitorData != null && visitorData.isNotEmpty) {
        req.headers.set('X-Goog-Visitor-Id', visitorData);
      }
      req.write(jsonEncode(body));

      final res =
          await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) {
        await res.drain();
        if (res.statusCode == 403) ClientGateTracker.reportGated(_kTV_TIZEN.name);
        return null;
      }

      final responseBody = await res.transform(utf8.decoder).join();
      final json = jsonDecode(responseBody) as Map<String, dynamic>;

      if (json['playabilityStatus']?['status'] != 'OK') return null;

      final streamingData = json['streamingData'] as Map<String, dynamic>?;
      if (streamingData == null) return null;

      final allFormats = [
        ...(streamingData['formats'] as List? ?? []),
        ...(streamingData['adaptiveFormats'] as List? ?? []),
      ];

      // Collect signatures to batch-decode
      final sigMap = <String, Map>{}; // signature → format
      final urlFormats = <Map>[]; // already have url

      for (final f in allFormats) {
        if (f is! Map) continue;
        final url = f['url'] as String?;
        if (url != null && url.isNotEmpty) {
          urlFormats.add(f);
          continue;
        }
        final cipherStr = f['signatureCipher'] ?? f['cipher'];
        if (cipherStr != null) {
          final params = Uri.splitQueryString(cipherStr.toString());
          final sig = params['s'];
          if (sig != null) sigMap[sig] = f;
        }
      }

      // Batch decode signatures via PipePipe
      final decoded = await NParamDecoder.decodeSignatures(sigMap.keys.toList());

      final List<Audio> audioList = [];
      final playerLoudness =
          (json['playerConfig']?['audioConfig']?['loudnessDb'] as num?)
                  ?.toDouble() ??
              0.0;

      Future<void> processFormat(Map f, String rawUrl) async {
        final mimeType = f['mimeType'] as String? ?? '';
        final itag = f['itag'] as int? ?? 0;
        final isAudio = mimeType.startsWith('audio/mp4') ||
            mimeType.startsWith('audio/webm');
        final isMuxed = itag == 18;
        if (!isAudio && !isMuxed) return;

        // Transform n-param via PipePipe
        String url = rawUrl;
        if (NParamDecoder.rawN(url) != null) {
          final t = await NParamDecoder.deobfuscateUrl(url);
          if (t == null) return;
          url = t;
        }

        final bitrate = (f['bitrate'] as num?)?.toInt() ?? 0;
        final duration = int.tryParse(f['approxDurationMs']?.toString() ?? '') ?? 0;
        final size = int.tryParse(f['contentLength']?.toString() ?? '') ?? 0;

        if (isSuspiciousAudioCandidate(
          itag: itag,
          bitrate: bitrate,
          size: size,
          durationMs: duration,
          url: url,
        )) {
          return;
        }

        audioList.add(Audio(
          itag: itag,
          audioCodec: (mimeType.contains('mp') || isMuxed) ? Codec.mp4a : Codec.opus,
          bitrate: bitrate,
          duration: duration,
          loudnessDb: (f['loudnessDb'] as num?)?.toDouble() ?? playerLoudness,
          url: url,
          size: size,
        ));
      }

      for (final f in urlFormats) {
        await processFormat(f, f['url'] as String);
      }
      for (final entry in sigMap.entries) {
        final decodedSig = decoded[entry.key];
        if (decodedSig == null) continue;
        final f = entry.value;
        final params = Uri.splitQueryString(
            (f['signatureCipher'] ?? f['cipher']).toString());
        final baseUrl = params['url'] ?? '';
        if (baseUrl.isEmpty) continue;
        final sp = params['sp'] ?? 'sig';
        final signedUrl = '$baseUrl&$sp=${Uri.encodeComponent(decodedSig)}';
        await processFormat(f, signedUrl);
      }

      if (audioList.isEmpty) return null;
      return StreamProvider(playable: true, statusMSG: 'OK', audioFormats: audioList);
    } catch (_) {
      return null;
    }
  }

  /// Build InnerTube /player request body for a given client
  static Map<String, dynamic> _buildRequestBody(
    String videoId,
    _YTClient client, {
    int? signatureTimestamp,
    String? visitorData,
  }) {
    final clientContext = <String, dynamic>{
      'clientName': client.name,
      'clientVersion': client.version,
      'hl': 'en',
      'gl': 'US',
      'utcOffsetMinutes': 0,
    };
    if (visitorData != null && visitorData.isNotEmpty) {
      clientContext['visitorData'] = visitorData;
    }
    if (client.osName != null) clientContext['osName'] = client.osName;
    if (client.osVersion != null) clientContext['osVersion'] = client.osVersion;
    if (client.deviceMake != null) clientContext['deviceMake'] = client.deviceMake;
    if (client.deviceModel != null) clientContext['deviceModel'] = client.deviceModel;

    final body = <String, dynamic>{
      'videoId': videoId,
      'context': {'client': clientContext},
    };

    if (signatureTimestamp != null) {
      body['playbackContext'] = {
        'contentPlaybackContext': {'signatureTimestamp': signatureTimestamp},
      };
    }

    return body;
  }

  /// Decode a signatureCipher string into a playable URL
  static Future<String?> _decodeCipherUrl(String cipherStr) async {
    final params = Uri.splitQueryString(cipherStr);
    final baseUrl = params['url'];
    final sig = params['s'];
    final sp = params['sp'] ?? 'sig';
    if (baseUrl == null || sig == null) return null;

    final decoded = await NParamDecoder.decodeSignatures([sig]);
    final decodedSig = decoded[sig];
    if (decodedSig == null) return null;

    return '$baseUrl&$sp=${Uri.encodeComponent(decodedSig)}';
  }

  /// YoutubeExplode stream resolver (AndroidSdkless/Android; skips bot-walled androidVr)
  static Future<List<Audio>?> _fetchYoutubeExplodeFallback(
    String videoId, {
    YoutubeApiClient primaryClient = YoutubeApiClient.androidSdkless,
    bool includeTvFallback = false,
  }) async {
    final yt = YoutubeExplode();
    try {
      StreamManifest? res;
      // Single client call (returns audio-only 139/140/249/251 + muxed 18 cleanly)
      try {
        res = await yt.videos.streamsClient.getManifest(
          videoId,
          ytClients: [primaryClient],
          requireWatchPage: false,
        ).timeout(const Duration(seconds: 6));
      } catch (_) {}

      // Ciphered/restricted tracks fallback with watch page on TV client (only when requested)
      if (includeTvFallback &&
          (res == null || (res.audioOnly.isEmpty && res.muxed.isEmpty))) {
        try {
          res = await yt.videos.streamsClient.getManifest(
            videoId,
            ytClients: [YoutubeApiClient.tv],
            requireWatchPage: true,
          ).timeout(const Duration(seconds: 7));
        } catch (_) {}
      }
      if (res == null) return null;

      final List<Audio> allAudio = [];

      for (final e in res.audioOnly) {
        allAudio.add(Audio(
          itag: e.tag,
          audioCodec: e.audioCodec.toString().contains('mp')
              ? Codec.mp4a
              : Codec.opus,
          bitrate: e.bitrate.bitsPerSecond,
          duration: 0,
          loudnessDb: 0.0,
          url: e.url.toString(),
          size: e.size.totalBytes,
        ));
      }

      final tag18 = res.muxed.cast<MuxedStreamInfo?>().firstWhere(
            (e) => e?.tag == 18,
            orElse: () => null,
          );
      if (tag18 != null) {
        final bRate = tag18.bitrate.bitsPerSecond > 0
            ? tag18.bitrate.bitsPerSecond
            : 128000;
        allAudio.add(Audio(
          itag: tag18.tag,
          audioCodec: Codec.mp4a,
          bitrate: bRate,
          duration: 0,
          loudnessDb: 0.0,
          url: tag18.url.toString(),
          size: tag18.size.totalBytes,
        ));
      }

      return allAudio.isNotEmpty ? allAudio : null;
    } catch (_) {
      return null;
    } finally {
      yt.close();
    }
  }

  /// Piped emergency fallback — queries instances concurrently for fast response
  static Future<List<Audio>?> _fetchPipedFallback(String videoId) async {
    final instances = [
      'https://pipedapi.kavin.rocks',
      'https://pipedapi.tokhmi.xyz',
      'https://api.piped.private.coffee',
      'https://pipedapi.leptons.xyz',
    ];
    final completer = Completer<List<Audio>?>();
    int pending = instances.length;

    Future<void> queryInstance(String base) async {
      try {
        final req = await _sharedLadderHttpClient
            .getUrl(Uri.parse('$base/streams/$videoId'))
            .timeout(const Duration(seconds: 5));
        final res = await req.close().timeout(const Duration(seconds: 5));
        if (res.statusCode == 200) {
          final body = await res.transform(utf8.decoder).join();
          final json = jsonDecode(body) as Map<String, dynamic>;
          final audioStreams = json['audioStreams'] as List? ?? [];
          final List<Audio> result = [];
          for (final item in audioStreams) {
            if (item is! Map) continue;
            final url = item['url'] as String?;
            if (url == null || url.isEmpty) continue;
            final mime = (item['format'] ?? item['mimeType'] ?? '').toString();
            result.add(Audio(
              itag: (item['itag'] as num?)?.toInt() ?? 140,
              audioCodec: mime.contains('mp') ? Codec.mp4a : Codec.opus,
              bitrate: (item['bitrate'] as num?)?.toInt() ?? 128000,
              duration: 0,
              loudnessDb: 0.0,
              url: url,
              size: (item['contentLength'] as num?)?.toInt() ?? 0,
            ));
          }
          if (result.isNotEmpty && !completer.isCompleted) {
            completer.complete(result);
            return;
          }
        } else {
          await res.drain();
        }
      } catch (_) {}
      pending--;
      if (pending <= 0 && !completer.isCompleted) {
        completer.complete(null);
      }
    }

    for (final base in instances) {
      queryInstance(base);
    }

    return completer.future.timeout(
      const Duration(seconds: 6),
      onTimeout: () => null,
    );
  }

  /// Checks whether an audio format candidate is suspicious, truncated, or a dummy stub.
  /// Rejection heuristics:
  /// 1. URL is empty or does not start with http.
  /// 2. For tracks longer than 30 seconds (durationMs > 30000):
  ///    - Size below 250 KB (250,000 bytes) indicates a stub/preview (e.g. 132 KB for a 260s track).
  ///    - Bitrate below 32 kbps (32,000 bps) indicates dummy or unplayable format.
  /// 3. For legitimate short tracks (<= 30 seconds):
  ///    - Preserves small sizes, but rejects microscopic bitrates (< 16 kbps).
  /// 4. For unknown duration (durationMs <= 0):
  ///    - Rejects if size is small (< 250 KB) AND bitrate is low (< 32 kbps).
  static bool isSuspiciousAudioCandidate({
    required int itag,
    required int bitrate,
    required int size,
    required int durationMs,
    required String url,
  }) {
    if (url.isEmpty || !url.startsWith('http')) return true;

    // Track duration > 30 seconds
    if (durationMs > 30000) {
      if (size > 0 && size < 250000) {
        return true;
      }
      if (bitrate > 0 && bitrate < 32000) {
        return true;
      }
    } else if (durationMs > 0 && durationMs <= 30000) {
      // Legitimate short tracks (< 30s) are preserved, but microscopic bitrates rejected
      if (bitrate > 0 && bitrate < 16000) {
        return true;
      }
      if (size > 0 && (size * 8 / (durationMs / 1000)) < 16000) {
        return true;
      }
    } else {
      // Unknown duration
      if (size > 0 && size < 250000 && bitrate > 0 && bitrate < 32000) {
        return true;
      }
    }

    return false;
  }

  List<Audio> get validAudioFormats {
    if (audioFormats == null) return const [];
    return audioFormats!.where((a) => !isSuspiciousAudioCandidate(
          itag: a.itag,
          bitrate: a.bitrate,
          size: a.size,
          durationMs: a.duration,
          url: a.url,
        )).toList();
  }

  // ---- Audio format selectors -----------------------------------------------

  static bool isUnwalledAudioOnlyClient(String url) =>
      url.contains('c=VISIONOS') || url.contains('c=TVHTML5');

  Audio? get highestQualityAudio {
    final valid = validAudioFormats;
    if (valid.isEmpty) return null;

    // On VISIONOS / TVHTML5, audio-only adaptive streams (140/251) seek cleanly past 1 MB
    // and are 3-5x smaller than muxed video+audio itag 18, giving fastest startup & seeking.
    final unwalledAudio = valid.where((a) => isUnwalledAudioOnlyClient(a.url)).toList();
    if (unwalledAudio.isNotEmpty) {
      final u140 = unwalledAudio.cast<Audio?>().firstWhere(
            (a) => a!.itag == 140,
            orElse: () => null,
          );
      if (u140 != null) return u140;

      final u251 = unwalledAudio.cast<Audio?>().firstWhere(
            (a) => a!.itag == 251,
            orElse: () => null,
          );
      if (u251 != null) return u251;

      final uPure = unwalledAudio.cast<Audio?>().lastWhere(
            (a) => a!.itag != 18 && a.bitrate >= 64000,
            orElse: () => null,
          );
      if (uPure != null) return uPure;
    }

    // For mobile clients without unwalled audio-only guarantees, prefer itag 18 / ratebypass=yes
    // to avoid the 1 MB PoToken 403 wall.
    final ratebypassStream = valid.cast<Audio?>().firstWhere(
      (a) =>
          (a!.itag == 18 || a.url.contains('ratebypass=yes')) &&
          (a.size == 0 || a.size >= 250000),
      orElse: () => null,
    );
    if (ratebypassStream != null) return ratebypassStream;

    final tag140 = valid.cast<Audio?>().firstWhere((a) => a!.itag == 140, orElse: () => null);
    if (tag140 != null) return tag140;

    final tag251 = valid.cast<Audio?>().firstWhere((a) => a!.itag == 251, orElse: () => null);
    if (tag251 != null) return tag251;

    final pureAudio = valid.cast<Audio?>().lastWhere(
      (a) => a!.itag != 18 && a.bitrate >= 64000,
      orElse: () => null,
    );
    if (pureAudio != null) return pureAudio;

    return valid.first;
  }

  Audio? get highestBitrateMp4aAudio {
    final valid = validAudioFormats;
    if (valid.isEmpty) return null;

    final tag18 = valid.cast<Audio?>().firstWhere((a) => a?.itag == 18, orElse: () => null);
    if (tag18 != null) return tag18;

    final tag140 = valid.cast<Audio?>().firstWhere((a) => a?.itag == 140, orElse: () => null);
    if (tag140 != null) return tag140;

    final pureMp4a = valid.cast<Audio?>().lastWhere(
          (a) => a!.audioCodec == Codec.mp4a && a.itag != 18,
          orElse: () => null,
        );
    if (pureMp4a != null) return pureMp4a;

    return valid.first;
  }

  Audio? get highestBitrateOpusAudio {
    final valid = validAudioFormats;
    if (valid.isEmpty) return null;

    return valid.cast<Audio?>().lastWhere(
          (a) => a!.itag == 251 || a.itag == 250,
          orElse: () => valid.first,
        );
  }

  Audio? get lowQualityAudio {
    final valid = validAudioFormats;
    if (valid.isEmpty) return null;

    final unwalled = valid.where((a) => isUnwalledAudioOnlyClient(a.url)).toList();
    if (unwalled.isNotEmpty) {
      return unwalled.cast<Audio?>().lastWhere(
            (a) => a!.itag == 139 || a.itag == 249,
            orElse: () => unwalled.first,
          );
    }

    final ratebypass = valid.cast<Audio?>().firstWhere(
      (a) => a!.itag == 18 || a.url.contains('ratebypass=yes'),
      orElse: () => null,
    );
    if (ratebypass != null) return ratebypass;

    return valid.cast<Audio?>().lastWhere(
          (a) => a!.itag == 249 || a.itag == 139,
          orElse: () => valid.first,
        );
  }

  Map<String, dynamic> get hmStreamingData => {
        'playable': playable && validAudioFormats.isNotEmpty,
        'statusMSG': statusMSG,
        'lowQualityAudio': lowQualityAudio?.toJson(),
        'highQualityAudio': highestQualityAudio?.toJson(),
      };
}

// ---- Audio & Codec models (unchanged) -------------------------------------

class Audio {
  final int itag;
  final Codec audioCodec;
  final int bitrate;
  final int duration;
  final int size;
  final double loudnessDb;
  final String url;

  Audio({
    required this.itag,
    required this.audioCodec,
    required this.bitrate,
    required this.duration,
    required this.loudnessDb,
    required this.url,
    required this.size,
  });

  Map<String, dynamic> toJson() => {
        'itag': itag,
        'audioCodec': audioCodec.toString(),
        'bitrate': bitrate,
        'loudnessDb': loudnessDb,
        'url': url,
        'approxDurationMs': duration,
        'size': size,
      };

  factory Audio.fromJson(json) => Audio(
        audioCodec: (json['audioCodec'] as String).contains('mp4a')
            ? Codec.mp4a
            : Codec.opus,
        itag: json['itag'],
        duration: json['approxDurationMs'] ?? 0,
        bitrate: json['bitrate'] ?? 0,
        loudnessDb: (json['loudnessDb'])?.toDouble() ?? 0.0,
        url: json['url'],
        size: json['size'] ?? 0,
      );
}

enum Codec { mp4a, opus }
