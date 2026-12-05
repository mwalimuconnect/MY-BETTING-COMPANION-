import 'prediction_log.dart';

/// Rules the app adopts from its own record. They are recalculated every time
/// fixtures load, so the slips always follow the latest results.
///
///  - Slip length: at most 3 legs, and no single-leg fallback slip.
///  - Market filter: a market is dropped from slips once it has at least
///    30 settled tips and wins under 50%.
///  - The overall model is only judged once there are 300 settled tips.
class SlipPolicy {
  static const int adoptedMaxLegs = 3;
  static const int marketMinSample = 30;
  static const double marketMinHitRate = 0.5;
  static const int modelMinSample = 300;

  /// Current decisions. Defaults apply until refresh() has run.
  static int maxLegs = adoptedMaxLegs;
  static bool singleLegFallback = false;
  static Set<String> blockedMarkets = {};
  static List<String> reasons = [];
  static String modelVerdict = 'Model verdict waits for $modelMinSample settled tips.';

  /// Maps the Prolific market names to the names the slip generator uses.
  static String _generatorName(String logMarket) {
    if (logMarket == 'Over 2.5') return 'Ov2.5';
    return logMarket;
  }

  /// Reads the Prolific record and updates every decision above.
  static Future<void> refresh() async {
    final List<LogEntry> entries = await PredictionLog.load();
    final List<LogEntry> settled = entries
        .where((e) => e.settled && !e.isVoid && e.won != null)
        .toList();

    final Map<String, int> total = {};
    final Map<String, int> wins = {};
    for (final e in settled) {
      final String market = PredictionLog.marketOf(e.tip);
      total[market] = (total[market] ?? 0) + 1;
      if (e.won == true) wins[market] = (wins[market] ?? 0) + 1;
    }

    final Set<String> blocked = {};
    final List<String> notes = [];
    total.forEach((market, n) {
      final int w = wins[market] ?? 0;
      if (n >= marketMinSample && w / n < marketMinHitRate) {
        blocked.add(_generatorName(market));
        notes.add('$market dropped from slips: $w of $n won.');
      }
    });

    blockedMarkets = blocked;
    reasons = notes;
    modelVerdict = settled.length >= modelMinSample
        ? 'Enough settled tips to judge the model.'
        : 'Model verdict waits for $modelMinSample settled tips '
            '(${settled.length} so far).';
  }
}
