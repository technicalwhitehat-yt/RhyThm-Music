import 'dart:convert';
import 'dart:io';

/// Ported from Flow's PipePipeNsigDecoder.kt
/// Uses PipePipe's public API (https://api.pipepipe.dev/decoder) to:
/// 1. Transform the `n` parameter in YouTube URLs → removes throttling
/// 2. Decode signatures for TV_TIZEN/Tizen client URLs
///
/// Flow uses this as fallback when local player JS fails.
/// For RhyThm (no WebView/JS), this is our ONLY n-transform path.
/// VISIONOS client never has `n` param — so this is only for fallback clients.
class NParamDecoder {
  static const String _decodeUrl = 'https://api.pipepipe.dev/decoder/decode';
  static const String _latestPlayerUrl =
      'https://api.pipepipe.dev/decoder/latest-player';
  static const String _userAgent = 'PipePipe/4.9.0';

  // n-param cache: raw_n → transformed_n (bounded to 512 entries like Flow)
  static final Map<String, String> _nCache = {};
  static const int _nCacheMax = 512;

  // Signature cache: raw_sig → decoded_sig
  static final Map<String, String> _sigCache = {};

  static String? _playerId;
  static int? _playerSts;
  static int _playerExpiryMs = 0;
  static const int _playerTtlMs = 24 * 60 * 60 * 1000; // 24h like Flow

  /// Flow's warmUp() — pre-fetch player ID at startup so the first song's
  /// n-transform doesn't pay the PipePipe round trip on its critical path.
  static void warmup() {
    _ensurePlayerId(); // fire and forget
  }

  /// Extract the raw `n` parameter from a URL. Returns null if not present.
  static String? rawN(String url) {
    return Uri.tryParse(url)?.queryParameters['n'];
  }

  /// Transform `n` parameter in a URL via PipePipe remote decoder.
  /// Returns the URL with transformed `n` (no throttling), or null on failure.
  static Future<String?> deobfuscateUrl(String url) async {
    final rawNValue = rawN(url);
    if (rawNValue == null) return url; // No n-param = no throttling, return as-is

    // Check cache first
    final cached = _nCache[rawNValue];
    if (cached != null) {
      return url.replaceFirst('n=$rawNValue', 'n=$cached');
    }

    try {
      final playerId = await _ensurePlayerId();
      if (playerId == null) return null;

      final client = HttpClient();
      client.connectionTimeout = const Duration(milliseconds: 2000);

      try {
        final encodedN = Uri.encodeComponent(rawNValue);
        final encodedUrl = '$_decodeUrl?n=$encodedN&player=$playerId';

        final req = await client
            .getUrl(Uri.parse(encodedUrl))
            .timeout(const Duration(milliseconds: 2000));
        req.headers.set(HttpHeaders.userAgentHeader, _userAgent);

        final res = await req.close().timeout(const Duration(milliseconds: 2000));
        if (res.statusCode == 200) {
          final body = await res.transform(utf8.decoder).join();
          final json = jsonDecode(body) as Map<String, dynamic>;
          final responses = json['responses'] as List?;
          final data = (responses != null && responses.isNotEmpty)
              ? responses[0]['data'] as Map?
              : null;
          final transformedN = data?[rawNValue]?.toString();

          if (transformedN != null && transformedN.isNotEmpty) {
            // Cache it (evict oldest if full)
            if (_nCache.length >= _nCacheMax) {
              _nCache.remove(_nCache.keys.first);
            }
            _nCache[rawNValue] = transformedN;
            return url.replaceFirst('n=$rawNValue', 'n=$transformedN');
          }
        }
      } finally {
        client.close();
      }
    } catch (_) {}
    return null;
  }

  /// Batch-decode signatures for TV_TIZEN/signed URLs.
  /// Returns map of signature → decoded_signature.
  static Future<Map<String, String>> decodeSignatures(
      List<String> signatures) async {
    if (signatures.isEmpty) return {};
    final result = <String, String>{};

    // Check cache first
    final uncached = <String>[];
    for (final sig in signatures) {
      final cached = _sigCache[sig];
      if (cached != null) {
        result[sig] = cached;
      } else {
        uncached.add(sig);
      }
    }
    if (uncached.isEmpty) return result;

    try {
      final playerId = await _ensurePlayerId();
      if (playerId == null) return result;

      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);

      try {
        final joined = uncached.map(Uri.encodeComponent).join(',');
        final reqUrl = '$_decodeUrl?sig=$joined&player=$playerId';

        final req = await client
            .getUrl(Uri.parse(reqUrl))
            .timeout(const Duration(seconds: 8));
        req.headers.set(HttpHeaders.userAgentHeader, _userAgent);

        final res = await req.close().timeout(const Duration(seconds: 8));
        if (res.statusCode == 200) {
          final body = await res.transform(utf8.decoder).join();
          final json = jsonDecode(body) as Map<String, dynamic>;
          final responses = json['responses'] as List?;
          final data = (responses != null && responses.isNotEmpty)
              ? responses[0]['data'] as Map?
              : null;

          if (data != null) {
            for (final sig in uncached) {
              final decoded = data[sig]?.toString();
              if (decoded != null && decoded.isNotEmpty) {
                if (_sigCache.length >= _nCacheMax) {
                  _sigCache.remove(_sigCache.keys.first);
                }
                _sigCache[sig] = decoded;
                result[sig] = decoded;
              }
            }
          }
        }
      } finally {
        client.close();
      }
    } catch (_) {}
    return result;
  }

  /// Get the signature timestamp from PipePipe (needed for TV_TIZEN requests).
  static Future<int?> signatureTimestamp() async {
    await _ensurePlayerId();
    return _playerSts;
  }

  static Future<String?> _ensurePlayerId() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_playerId != null && now < _playerExpiryMs) return _playerId;

    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(milliseconds: 2000);
      try {
        final req = await client
            .getUrl(Uri.parse(_latestPlayerUrl))
            .timeout(const Duration(milliseconds: 2000));
        req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
        final res = await req.close().timeout(const Duration(milliseconds: 2000));
        if (res.statusCode == 200) {
          final body = await res.transform(utf8.decoder).join();
          final json = jsonDecode(body) as Map<String, dynamic>;
          _playerId = (json['player'] ?? json['playerVersion']) as String?;
          _playerSts = (json['signatureTimestamp'] as num?)?.toInt();
          _playerExpiryMs = now + _playerTtlMs;
          return _playerId;
        }
      } finally {
        client.close();
      }
    } catch (_) {}
    return null;
  }

  /// Prefetch n-transforms for a batch of URLs in background (warms cache).
  static Future<void> prefetch(List<String> urls) async {
    for (final url in urls) {
      deobfuscateUrl(url); // Fire and forget
    }
  }
}
