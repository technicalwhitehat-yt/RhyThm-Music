// Ported from Flow's ClientGateTracker.kt
// Tracks which YouTube clients GVS is refusing, so the ladder skips them.
// A client is "gated" for 30 minutes after it fails — same as Flow.

class ClientGateTracker {
  static const int _ttlMs = 30 * 60 * 1000; // 30 minutes, same as Flow
  static const int _refusalsBeforeDemotion = 2;

  static final Map<String, int> _gatedUntilMs = {};
  static final Map<String, int> _refusalStrikes = {};

  /// Mark a client as completely gated (bot-walled). Starts 30-min demotion timer.
  static void reportGated(String? clientName) {
    final key = clientName?.trim().toUpperCase();
    if (key == null || key.isEmpty) return;
    _gatedUntilMs[key] = DateTime.now().millisecondsSinceEpoch + _ttlMs;
  }

  /// Report a token refusal. Client is demoted after 2 refusals (same as Flow).
  static bool reportRefused(String? clientName) {
    final key = clientName?.trim().toUpperCase();
    if (key == null || key.isEmpty) return false;
    final strikes = (_refusalStrikes[key] ?? 0) + 1;
    _refusalStrikes[key] = strikes;
    if (strikes < _refusalsBeforeDemotion) return false;
    _refusalStrikes.remove(key);
    _gatedUntilMs[key] = DateTime.now().millisecondsSinceEpoch + _ttlMs;
    return true;
  }

  /// Returns true if this client is currently gated (being refused by GVS).
  static bool isGated(String? clientName) {
    final key = clientName?.trim().toUpperCase();
    if (key == null || key.isEmpty) return false;
    final until = _gatedUntilMs[key];
    if (until == null) return false;
    if (DateTime.now().millisecondsSinceEpoch >= until) {
      _gatedUntilMs.remove(key);
      return false;
    }
    return true;
  }

  /// Returns all currently gated client names.
  static Set<String> gatedClients() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _gatedUntilMs.removeWhere((_, until) => until <= now);
    return _gatedUntilMs.keys.toSet();
  }

  /// Clears all gates — called when visitor identity rotates (like Flow does).
  static void clear() {
    _gatedUntilMs.clear();
    _refusalStrikes.clear();
  }
}
