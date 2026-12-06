import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'fixture_model.dart';
import 'notification_service.dart';
import 'pick_evaluator.dart';
import 'slip_policy.dart';
import 'slip_access_manager.dart';
import 'slip_subscription_sheet.dart';

//=================
// Slip titles
//=================
// Emoji are written as \u escapes on purpose. A raw emoji in the source can be
// turned into Chinese-looking characters if an editor saves the file with the
// wrong encoding.

/// Plain-text part of each slip title, with the emoji that goes in front.
const Map<String, String> _slipTitlePrefixes = {
  'Prolific Value Accumulator': '\u{1F525} ',
  'Daily Value Combo (2-5x)': '\u26A1 ',
  'Custom Combo Slip': '\u26A1 ',
  'Light Slate Combo': '\u26A1 ',
  'Powerhouse Top-of-Table Slip': '\u{1F451} ',
  'Powerhouse Light Slip': '\u{1F451} ',
  'Daily Single Banker': '\u{1F4B0} ',
};

/// Repairs a stored slip title whose emoji was garbled into Chinese-looking
/// characters. Slips saved earlier keep the bad text on disk, so every load
/// runs through this. Anything after the plain-text part is kept.
String cleanSlipTitle(String raw) {
  for (final entry in _slipTitlePrefixes.entries) {
    final i = raw.indexOf(entry.key);
    if (i >= 0) return '${entry.value}${raw.substring(i)}';
  }
  return raw;
}

//=================
// SlipEvaluation
//=================
class SlipEvaluation {
  final bool isSettled;
  final bool isWon;
  final List<dynamic> legs;

  const SlipEvaluation({
    required this.isSettled,
    required this.isWon,
    this.legs = const [],
  });

  bool get isLost => isSettled && !isWon;
}

/// Result of one leg: true = won, false = lost, null = not finished yet or
/// can not be judged from the score.
class LegEvaluation {
  final bool? won;

  const LegEvaluation(this.won);
}

/// Index fixtures by their key for fast lookup.
Map<String, dynamic> _indexFixtures(List<dynamic> fixtures) {
  final Map<String, dynamic> map = {};
  for (final f in fixtures) {
    if (f.key != null) map[f.key.toString()] = f;
  }
  return map;
}

//=================
// GeneratedSlip
//=================
class GeneratedSlip {
  final String id;
  final String title;
  final double totalOdds;
  final List<dynamic> selections;
  final double stake;
  final double potentialPayout;
  final Color payoutColor;
  final DateTime createdAt;
  final String note;

  GeneratedSlip({
    String? id,
    required this.title,
    required this.totalOdds,
    required this.selections,
    this.stake = 200.0,
    double? potentialPayout,
    this.payoutColor = const Color(0xFF008080),
    DateTime? createdAt,
    this.note =
        'Includes available bookmaker odds where live, otherwise model-implied.',
  })  : createdAt = createdAt ?? DateTime.now(),
        id = id ?? _defaultId(),
        potentialPayout = potentialPayout ??
            double.parse((totalOdds * stake).toStringAsFixed(2));

  /// One system slip per day: sys_YYYY_M_D
  static String _defaultId() {
    final d = DateTime.now();
    return 'sys_${d.year}_${d.month}_${d.day}';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'totalOdds': totalOdds,
        'selections': selections,
        'stake': stake,
        'potentialPayout': potentialPayout,
        'createdAt': createdAt.toIso8601String(),
      };

  factory GeneratedSlip.fromJson(Map<String, dynamic> json) {
    final rawSelections = json['selections'] as List? ?? const [];
    final List<Map<String, dynamic>> parsedSelections = [
      for (final item in rawSelections)
        if (item is Map) Map<String, dynamic>.from(item),
    ];

    final rawId = json['id']?.toString() ?? '';

    return GeneratedSlip(
      id: rawId.isEmpty ? null : rawId,
      title: cleanSlipTitle(json['title']?.toString() ?? '\u{1F525} Prolific Value Accumulator'),
      totalOdds: (json['totalOdds'] as num?)?.toDouble() ?? 0.0,
      selections: parsedSelections,
      stake: (json['stake'] as num?)?.toDouble() ?? 200.0,
      potentialPayout: (json['potentialPayout'] as num?)?.toDouble(),
      createdAt: json['createdAt'] != null
          ? DateTime.tryParse(json['createdAt'].toString()) ?? DateTime.now()
          : DateTime.now(),
    );
  }

  // ------------------------------------------------------------
  // Settlement
  // ------------------------------------------------------------
  bool _isMatchFinished(dynamic match) {
    try {
      if (match.effectiveIsFinished == true) return true;
    } catch (_) {}
    try {
      if (match.isFinished == true) return true;
    } catch (_) {}
    return false;
  }

  bool areAllMatchesSettled(List latestFixtures) {
    if (selections.isEmpty) return false;
    final fixtureMap = _indexFixtures(latestFixtures);

    for (final sel in selections) {
      final key = sel['fixtureKey']?.toString() ?? '';
      if (key.isEmpty) return false;
      final match = fixtureMap[key];
      if (match == null || !_isMatchFinished(match)) return false;
    }
    return true;
  }

  SlipEvaluation evaluateOutcome(List<dynamic> latestFixtures) {
    if (selections.isEmpty) {
      return const SlipEvaluation(isSettled: false, isWon: false);
    }
    final fixtureMap = _indexFixtures(latestFixtures);

    final legs = <LegEvaluation>[];
    var allFinished = true;
    var allWon = true;

    for (final sel in selections) {
      final key = (sel['fixtureKey'] ?? '').toString();
      final match = key.isEmpty ? null : fixtureMap[key];
      if (match == null || !_isMatchFinished(match)) {
        legs.add(const LegEvaluation(null));
        allFinished = false;
        continue;
      }
      final bool? result = evaluatePick(
        pick: (sel['prediction'] ?? sel['pick'] ?? '').toString(),
        home: (match.homeTeam ?? '').toString(),
        away: (match.awayTeam ?? '').toString(),
        score: (match.actualScore ?? '').toString(),
      );
      legs.add(LegEvaluation(result));
      if (result != true) allWon = false;
    }

    // The slip itself is only settled once every match has finished.
    if (!allFinished) {
      return SlipEvaluation(isSettled: false, isWon: false, legs: legs);
    }
    return SlipEvaluation(isSettled: true, isWon: allWon, legs: legs);
  }

  /// Delegates to the shared evaluator. Picks that can't be judged from the
  /// final score count as not won (same behaviour as before).
  bool _isSelectionWon(Map<dynamic, dynamic> sel, dynamic match) {
    return evaluatePick(
          pick: (sel['prediction'] ?? sel['pick'] ?? '').toString(),
          home: (match.homeTeam ?? '').toString(),
          away: (match.awayTeam ?? '').toString(),
          score: (match.actualScore ?? '').toString(),
        ) ==
        true;
  }
}

//=================
// _LeagueRule
//=================
class _LeagueRule {
  final Set<String> preferredMarkets;
  final Set<String> blockedMarkets;
  final Map<String, double> marketBonuses;
  final double minOver15Prob;
  final double minUnder45Prob;

  const _LeagueRule({
    this.preferredMarkets = const {},
    this.blockedMarkets = const {},
    this.marketBonuses = const {},
    this.minOver15Prob = 73.0,
    this.minUnder45Prob = 75.0,
  });
}

//=================
// _Candidate
//=================
class _Candidate {
  final String fixtureKey;
  final String league;
  final String match;
  final String market;
  final String prediction;
  final double odds;
  final double prob;
  final double score;
  final String? kickoffIso;

  const _Candidate({
    required this.fixtureKey,
    this.league = '',
    required this.match,
    required this.market,
    required this.prediction,
    required this.odds,
    required this.prob,
    this.score = 0.0,
    this.kickoffIso,
  });
}

//=================
// SlipDiagnosis (why a slip could not be built)
//=================
class SlipDiagnosis {
  final int total; // fixtures loaded
  final int onDay; // kicking off on the day
  final int upcoming; // not started or finished
  final int withPrediction; // with win probabilities
  final int bigClubs; // involving a powerhouse club

  const SlipDiagnosis({
    required this.total,
    required this.onDay,
    required this.upcoming,
    required this.withPrediction,
    required this.bigClubs,
  });

  /// One plain sentence, shown where a slip is missing.
  String get summary {
    if (total == 0) return 'No fixtures were loaded.';
    if (onDay == 0) return 'Checked $total fixtures: none kick off today.';
    if (upcoming == 0) {
      return 'Checked $total fixtures: $onDay today, but all have started or finished.';
    }
    if (withPrediction == 0) {
      return 'Checked $total fixtures: $upcoming still to play today, but none has '
          'a prediction yet. Slips are built automatically once predictions are ready.';
    }
    return 'Checked $total fixtures: $upcoming still to play today, $withPrediction '
        'with predictions ($bigClubs involve a big club). Not enough of them fit the slip rules yet.';
  }
}

//=================
// _Leg (one pick of the Powerhouse and Banker slips)
//=================
class _Leg {
  final String fixtureKey;
  final String league;
  final String match;
  final String market;
  final String prediction;
  final double odds;
  final double prob;
  final String? kickoffIso;

  const _Leg({
    required this.fixtureKey,
    required this.league,
    required this.match,
    required this.market,
    required this.prediction,
    required this.odds,
    required this.prob,
    this.kickoffIso,
  });
}

//=================
// SlipGenerator
//=================
class SlipGenerator {
  // Slip targets
  static const double _targetMinOdds = 5.0;
  static const double _targetMaxOdds = 10.0;
  static const double _comboMinOdds = 2.0;

  // Candidate thresholds
  static const double _dcMinSideProb = 55.0;
  static const double _dc12MinProb = 72.0;
  static const double _dcMaxProb = 95.0;
  static const double _tipMinProb = 62.0;
  static const double _over25MinProb = 65.0;
  static const double _bttsMinProb = 65.0;

  // ------------------------------------------------------------
  // Normalisers
  // ------------------------------------------------------------
  static String _normalizeMarket(String market) {
    switch (market.trim().toLowerCase()) {
      case '1x2':
      case '1x2 / tip':
        return '1X2';
      case 'double chance':
      case 'dc':
        return 'Double Chance';
      case 'gg':
      case 'btts':
      case 'both teams to score':
        return 'GG';
      case 'over 1.5':
      case 'ov1.5':
        return 'Over 1.5';
      case 'ov2.5':
      case 'over 2.5':
        return 'Ov2.5';
      case 'under 4.5':
      case 'un4.5':
        return 'Under 4.5';
      default:
        return market.trim();
    }
  }

  /// Maps a raw competition name to a league that has its own rules. Shared
  /// with the Prolific log so both use the same league names.
  static String normalizeLeague(String rawLeague) {
    final String l = rawLeague.trim().toLowerCase();
    if (l.contains('eredivisie')) return 'Eredivisie';
    if (l.contains('serie a')) return 'Serie A';
    if (l.contains('ligue 1')) return 'Ligue 1';
    // Exact names only, so "Kenyan Premier League" or "Russian Premier
    // League" are not treated as the English league.
    if (l == 'premier league' ||
        l == 'epl' ||
        l == 'english premier league' ||
        l.contains('england - premier')) {
      return 'Premier League';
    }
    if (l.contains('bundesliga')) return 'Bundesliga';
    return rawLeague.trim().isEmpty ? 'Other' : rawLeague.trim();
  }

  static _LeagueRule _ruleForLeague(String normalizedLeague) {
    switch (normalizedLeague) {
      case 'Eredivisie':
        return const _LeagueRule(
          preferredMarkets: {'Over 1.5', 'Double Chance'},
          blockedMarkets: {'Under 4.5'},
          marketBonuses: {'Over 1.5': 6.0, 'Double Chance': 4.5},
          minOver15Prob: 73.0,
        );

      case 'Serie A':
        return const _LeagueRule(
          preferredMarkets: {'Over 1.5', '1X2', 'Double Chance'},
          marketBonuses: {'Over 1.5': 5.0, '1X2': 3.5, 'Double Chance': 3.0},
          minOver15Prob: 73.0,
          minUnder45Prob: 76.0,
        );

      case 'Ligue 1':
        return const _LeagueRule(
          preferredMarkets: {'Over 1.5', 'Double Chance'},
          marketBonuses: {'Over 1.5': 4.5, 'Double Chance': 4.0},
          minOver15Prob: 73.0,
          minUnder45Prob: 78.0,
        );

      case 'Premier League':
        return const _LeagueRule(
          preferredMarkets: {'Over 1.5', 'Double Chance'},
          blockedMarkets: {'1X2'},
          marketBonuses: {'Over 1.5': 4.5, 'Double Chance': 4.0},
          minOver15Prob: 73.0,
          minUnder45Prob: 76.0,
        );

      case 'Bundesliga':
        return const _LeagueRule(
          preferredMarkets: {'Double Chance', 'Ov2.5'},
          blockedMarkets: {'Under 4.5'},
          marketBonuses: {'Double Chance': 3.5},
          minOver15Prob: 78.0,
        );

      default:
        return const _LeagueRule(
          preferredMarkets: {'Over 1.5', 'Double Chance'},
          marketBonuses: {'Over 1.5': 3.0, 'Double Chance': 2.5},
          minOver15Prob: 73.0,
          minUnder45Prob: 76.0,
        );
    }
  }
    // ------------------------------------------------------------
  // Probability / odds helpers
  // ------------------------------------------------------------
  /// Returns a percentage in (0, 100) or null if missing/invalid.
  static double? percent(dynamic raw) {
    if (raw == null) return null;
    if (raw is num) {
      final double v = raw.toDouble();
      return (v > 0 && v < 100) ? v : null;
    }
    final String cleaned = raw.toString().replaceAll('%', '').trim();
    final double? value = double.tryParse(cleaned);
    if (value == null || value <= 0 || value >= 100) return null;
    return value;
  }

  /// Over 1.5 probability: the explicit figure, or an estimate from Over 2.5.
  /// Shared so slips and the Prolific log never disagree on it.
  static double? estimateOver15(FixtureModel f) {
    final double? explicit = percent(f.over15Goals);
    if (explicit != null) return explicit;
    final double? o25 = percent(f.over25Goals);
    return o25 == null ? null : (o25 + 16.0).clamp(55.0, 88.0).toDouble();
  }

  /// Under 4.5 probability: the explicit figure, or an estimate from Over 2.5.
  static double? estimateUnder45(FixtureModel f) {
    final double? explicit = percent(f.under45Goals);
    if (explicit != null) return explicit;
    final double? o25 = percent(f.over25Goals);
    return o25 == null
        ? null
        : (100.0 - o25 + 35.0).clamp(65.0, 95.0).toDouble();
  }

  static double _impliedOdds(double prob) {
    if (prob <= 1.0 || prob >= 100.0) return 1.25;
    return (100.0 / prob).clamp(1.15, 12.0).toDouble();
  }

  static double _round2(double v) => double.parse(v.toStringAsFixed(2));

  static bool _isSameDay(DateTime kickoff, DateTime day) {
    final DateTime local = kickoff.toLocal();
    final DateTime d = day.toLocal();
    return local.year == d.year && local.month == d.month && local.day == d.day;
  }

  static bool _passesGlobalRiskFilter({
    required String market,
    required _LeagueRule rule,
    required double? over15Prob,
    required double? bttsProb,
  }) {
    final String normalizedMarket = _normalizeMarket(market);

    if (rule.blockedMarkets.contains(normalizedMarket)) return false;

    if (normalizedMarket == 'Under 4.5') {
      if ((over15Prob ?? 0.0) >= 70.0) return false;
      if ((bttsProb ?? 0.0) >= 50.0) return false;
    }

    return true;
  }

  // ------------------------------------------------------------
  // Public entry point
  // ------------------------------------------------------------
  static GeneratedSlip? generateTargetSlip(
    List<dynamic> availableFixtures, {
    Set<String>? allowedMarkets,
    int? maxLegs,
    int maxLegsPerLeague = 2,
    bool strictPreferredMarketsOnly = false,
    DateTime? targetDay,
  }) {
    // Day the slip is built for (default: today).
    final DateTime day = targetDay ?? DateTime.now();
    final int legCap = maxLegs ?? SlipPolicy.maxLegs;

    final Set<String>? normalizedAllowed =
        (allowedMarkets == null || allowedMarkets.isEmpty)
            ? null
            : allowedMarkets.map(_normalizeMarket).toSet();

    final List<_Candidate> candidates = [];

    for (final fixture in availableFixtures) {
      if (fixture is! FixtureModel) continue;
      if (fixture.effectiveIsFinished || fixture.effectiveIsLive) continue;
      if (fixture.kickoff == null) continue;
      if (!_isSameDay(fixture.kickoff!, day)) continue;

      candidates.addAll(
        _candidatesForFixture(
          fixture,
          normalizedAllowed: normalizedAllowed,
          strictPreferredMarketsOnly: strictPreferredMarketsOnly,
        ),
      );
    }

    debugPrint(
      'candidates: ${candidates.length}, '
      'markets: ${candidates.map((c) => c.market).toSet()}',
    );

    if (candidates.isEmpty) return null;

    // Best-scored candidates first
    candidates.sort((a, b) => b.score.compareTo(a.score));

    return _selectSlip(
      candidates,
      maxLegs: legCap,
      maxLegsPerLeague: maxLegsPerLeague,
    );
  }

  // ------------------------------------------------------------
  // Candidate building (one fixture -> 0..n candidates)
  // ------------------------------------------------------------
  static List<_Candidate> _candidatesForFixture(
    FixtureModel fixture, {
    required Set<String>? normalizedAllowed,
    required bool strictPreferredMarketsOnly,
  }) {
    final double homeProb = fixture.homeWinProb.toDouble();
    final double drawProb = fixture.drawProb.toDouble();
    final double awayProb = fixture.awayWinProb.toDouble();
    if (homeProb <= 0 && awayProb <= 0) return const [];

    final String league = normalizeLeague(fixture.league);
    final _LeagueRule rule = _ruleForLeague(league);

    final String matchName = '${fixture.homeTeam} vs ${fixture.awayTeam}';
    final String safeKey = fixture.key ?? '';
    final String? kickoffIso = fixture.kickoff?.toIso8601String();

    final double? over25 = percent(fixture.over25Goals);
    final double? over15Prob = estimateOver15(fixture);
    final double? under45Prob = estimateUnder45(fixture);
    final double? bttsProb = percent(fixture.btts);

    final List<_Candidate> out = [];

    void add({
      required String market,
      required String prediction,
      required double odds,
      required double prob,
    }) {
      final String normMarket = _normalizeMarket(market);
      if (SlipPolicy.blockedMarkets.contains(normMarket)) return;

      if (normalizedAllowed != null &&
          !normalizedAllowed.contains(normMarket)) {
        return;
      }
      if (strictPreferredMarketsOnly &&
          rule.preferredMarkets.isNotEmpty &&
          !rule.preferredMarkets.contains(normMarket)) {
        return;
      }
      if (!_passesGlobalRiskFilter(
        market: normMarket,
        rule: rule,
        over15Prob: over15Prob,
        bttsProb: bttsProb,
      )) {
        return;
      }

      final double bonus = rule.marketBonuses[normMarket] ?? 0.0;
      out.add(
        _Candidate(
          fixtureKey: safeKey,
          league: league,
          match: matchName,
          market: normMarket,
          prediction: prediction,
          odds: odds,
          prob: prob,
          score: prob + bonus,
          kickoffIso: kickoffIso,
        ),
      );
    }

    // 1. Over 1.5 Goals
    if (over15Prob != null && over15Prob >= rule.minOver15Prob) {
      add(
        market: 'Over 1.5',
        prediction: 'Over 1.5 Goals',
        odds: _impliedOdds(over15Prob),
        prob: over15Prob,
      );
    }

    // 2. Double Chance (1X / X2 / 12)
    if (homeProb >= _dcMinSideProb) {
      final double dcProb = homeProb + drawProb;
      if (dcProb < _dcMaxProb) {
        add(
          market: 'Double Chance',
          prediction: 'Double Chance: ${fixture.homeTeam} or Draw (1X)',
          odds: _impliedOdds(dcProb),
          prob: dcProb,
        );
      }
    } else if (awayProb >= _dcMinSideProb) {
      final double dcProb = awayProb + drawProb;
      if (dcProb < _dcMaxProb) {
        add(
          market: 'Double Chance',
          prediction: 'Double Chance: Draw or ${fixture.awayTeam} (X2)',
          odds: _impliedOdds(dcProb),
          prob: dcProb,
        );
      }
    }

    final double dc12Prob = homeProb + awayProb;
    if (dc12Prob >= _dc12MinProb && dc12Prob < _dcMaxProb) {
      add(
        market: 'Double Chance',
        prediction:
            'Double Chance: ${fixture.homeTeam} or ${fixture.awayTeam} (12)',
        odds: _impliedOdds(dc12Prob),
        prob: dc12Prob,
      );
    }

    // 3. 1X2 / Tip
    final double tipProb = fixture.tipProb.toDouble();
    if (fixture.topTip.isNotEmpty && tipProb >= _tipMinProb) {
      // The bookmaker price we hold is the HOME win price, so only use it
      // when the tip is a home win (not an away win).
      final String lowerTip = fixture.topTip.toLowerCase();
      final bool useBookmakerOdds = fixture.odds > 1.0 &&
          lowerTip.contains('win') &&
          lowerTip.contains(fixture.homeTeam.toLowerCase());
      add(
        market: '1X2',
        prediction: fixture.topTip,
        odds: useBookmakerOdds ? fixture.odds : _impliedOdds(tipProb),
        prob: tipProb,
      );
    }

    // 4. Under 4.5 Goals
    if (under45Prob != null && under45Prob >= rule.minUnder45Prob) {
      add(
        market: 'Under 4.5',
        prediction: 'Under 4.5 Goals',
        odds: _impliedOdds(under45Prob),
        prob: under45Prob,
      );
    }

    // 5. Over 2.5 Goals
    if (over25 != null && over25 >= _over25MinProb) {
      add(
        market: 'Ov2.5',
        prediction: 'Over 2.5 Goals',
        odds: _impliedOdds(over25),
        prob: over25,
      );
    }

    // 6. GG (BTTS)
    if (bttsProb != null && bttsProb >= _bttsMinProb) {
      add(
        market: 'GG',
        prediction: 'Both Teams To Score: Yes',
        odds: _impliedOdds(bttsProb),
        prob: bttsProb,
      );
    }

    return out;
  }

  // ------------------------------------------------------------
  // Slip selection
  // ------------------------------------------------------------
  static Map<String, dynamic> _toSelectionMap(_Candidate c) => {
        'fixtureKey': c.fixtureKey,
        'league': c.league,
        'match': c.match,
        'market': c.market,
        'prediction': c.prediction,
        'odds': _round2(c.odds),
        'kickoff': c.kickoffIso,
      };

  static GeneratedSlip _buildSlip(
    String title,
    List<_Candidate> picks,
    double odds,
  ) {
    return GeneratedSlip(
      title: title,
      totalOdds: _round2(odds),
      selections: picks.map(_toSelectionMap).toList(),
    );
  }

  /// Daily slip: the most likely combination of up to [maxLegs] picks (one per
  /// match, league cap applied) whose total odds reach the 2.0x floor. There
  /// is no fixed odds window and no single-leg fallback.
  static GeneratedSlip? _selectSlip(
    List<_Candidate> candidates, {
    required int maxLegs,
    required int maxLegsPerLeague,
  }) {
    List<_Candidate>? best;
    double bestProb = -1;
    final List<_Candidate> chosen = [];

    void dfs(int start, double odds, double prob) {
      if (chosen.length >= (SlipPolicy.singleLegFallback ? 1 : 2) &&
          odds >= _comboMinOdds &&
          odds <= _targetMaxOdds &&
          prob > bestProb) {
        best = List<_Candidate>.of(chosen);
        bestProb = prob;
      }
      if (chosen.length >= maxLegs) return;
      for (var i = start; i < candidates.length; i++) {
        final _Candidate c = candidates[i];
        if (chosen.any((x) => x.match == c.match)) continue;
        if (chosen.where((x) => x.league == c.league).length >=
            maxLegsPerLeague) {
          continue;
        }
        if (odds * c.odds > _targetMaxOdds) continue;
        chosen.add(c);
        dfs(i + 1, odds * c.odds, prob * (c.prob / 100.0));
        chosen.removeLast();
      }
    }

    dfs(0, 1.0, 1.0);
    final List<_Candidate>? picks = best;
    if (picks == null) return null;
    final double total = picks.fold<double>(1.0, (p, c) => p * c.odds);
    return _buildSlip(_titled('\u{1F525} Daily Slip', total), picks, total);
  }

  // ====================================================================
  // Shared helpers for the Powerhouse and Banker slips
  // ====================================================================

  /// Matches on [day] that have not started and have win probabilities.
  static List<FixtureModel> _eligibleFixtures(
    List<dynamic> fixtures,
    DateTime day,
  ) {
    final DateTime now = DateTime.now();
    final bool isToday = _isSameDay(now, day);
    final out = <FixtureModel>[];
    for (final f in fixtures) {
      if (f is! FixtureModel) continue;
      if (f.effectiveIsFinished || f.effectiveIsLive) continue;
      final DateTime? ko = f.kickoff;
      if (ko == null || !_isSameDay(ko, day)) continue;
      if (isToday && ko.isBefore(now)) continue; // already started
      if (f.homeWinProb <= 0 && f.awayWinProb <= 0) continue;
      out.add(f);
    }
    return out;
  }

  static Map<String, dynamic> _legMap(_Leg l) => {
        'fixtureKey': l.fixtureKey,
        'league': l.league,
        'match': l.match,
        'market': l.market,
        'prediction': l.prediction,
        'odds': _round2(l.odds),
        'kickoff': l.kickoffIso,
      };

  /// Title that states the slip's total odds, for example "Daily Slip 2.34x".
  static String _titled(String prefix, double odds) =>
      '$prefix ${odds.toStringAsFixed(2)}x';

  static GeneratedSlip _slipFromLegs(String prefix, List<_Leg> legs) {
    final double total = legs.fold<double>(1.0, (p, l) => p * l.odds);
    return GeneratedSlip(
      title: _titled(prefix, total),
      totalOdds: _round2(total),
      selections: legs.map(_legMap).toList(),
    );
  }

  // ====================================================================
  // Powerhouse / Top-of-Table slip
  // ====================================================================
  static const int powerhouseMaxLegs = 5;
  static const double powerhouseMinOdds = 2.0;
  static const double powerhouseMaxOdds = 10.0;

  /// Only confident favourites go in (win chance, in percent).
  static const double _powerhouseMinWinProb = 52.0;

  /// The best combination is searched among this many matches.
  static const int _powerhouseCandidateCap = 10;

  /// Lower-case name fragments of the big clubs.
  static const List<String> _powerhouseKeys = [
    'real madrid',
    'barcelona',
    'tico de madrid',
    'tico madrid',
    'manchester city',
    'manchester united',
    'liverpool',
    'arsenal',
    'chelsea',
    'tottenham',
    'bayern',
    'dortmund',
    'leverkusen',
    'leipzig',
    'internazionale',
    'inter milan',
    'ac milan',
    'juventus',
    'napoli',
    'atalanta',
    'paris saint',
    'psg',
    'psv',
    'ajax',
    'feyenoord',
    'benfica',
    'fc porto',
    'sporting clube de portugal',
    'sporting cp',
    'flamengo',
    'palmeiras',
  ];

  static bool isPowerhouseClub(String teamName) {
    final String n = teamName.trim().toLowerCase();
    for (final k in _powerhouseKeys) {
      if (n.contains(k)) return true;
    }
    return false;
  }

  static int _formPointsOf(List<String> form) {
    var total = 0;
    for (final r in form) {
      if (r == 'W') {
        total += 3;
      } else if (r == 'D') {
        total += 1;
      }
    }
    return total;
  }

  /// Top of the table. With a [positions] map (lower-case team name -> table
  /// position) it means position <= [topN]. Without one it falls back to
  /// recent form: at least 2 points per game over 4+ matches.
  static bool _isTopOfTable(
    String teamName,
    List<String> form,
    Map<String, int>? positions,
    int topN,
  ) {
    final int? pos = positions?[teamName.trim().toLowerCase()];
    if (pos != null) return pos <= topN;
    return form.length >= 4 && _formPointsOf(form) >= form.length * 2;
  }

  /// Builds the Powerhouse / Top-of-Table slip: at most [powerhouseMaxLegs]
  /// legs from big clubs and top-of-table teams, combined odds 5.0x to 10.0x.
  ///
  /// Each match offers its favourite's win and, as a cheaper alternative, the
  /// favourite's double chance. The search tries every combination and keeps
  /// the one with the best chance of all legs landing. If no combination
  /// reaches 5.0x, the highest-odds one (at least 2.0x) is returned as a
  /// "Light" slip.
  static GeneratedSlip? generatePowerhouseSlip(
    List<dynamic> fixtures, {
    DateTime? targetDay,
    Map<String, int>? tablePositions,
    int topN = 4,
  }) {
    final DateTime day = targetDay ?? DateTime.now();
    final matches = <List<_Leg>>[]; // options for each match

    for (final f in _eligibleFixtures(fixtures, day)) {
      final bool homeStrong = isPowerhouseClub(f.homeTeam) ||
          _isTopOfTable(f.homeTeam, f.homeForm, tablePositions, topN);
      final bool awayStrong = isPowerhouseClub(f.awayTeam) ||
          _isTopOfTable(f.awayTeam, f.awayForm, tablePositions, topN);
      if (!homeStrong && !awayStrong) continue;

      // If both sides are strong, back the one with the higher win chance.
      final bool pickHome =
          homeStrong && (!awayStrong || f.homeWinProb >= f.awayWinProb);
      final double winProb =
          (pickHome ? f.homeWinProb : f.awayWinProb).toDouble();
      if (winProb < _powerhouseMinWinProb) continue;

      final String team = pickHome ? f.homeTeam : f.awayTeam;
      final String league = normalizeLeague(f.league);
      final String match = '${f.homeTeam} vs ${f.awayTeam}';
      final String key = f.key ?? '';
      final String? ko = f.kickoff?.toIso8601String();

      // Real bookmaker odds only exist for the home win.
      final double winOdds =
          (pickHome && f.odds > 1.0) ? f.odds : _impliedOdds(winProb);

      final options = <_Leg>[
        _Leg(
          fixtureKey: key,
          league: league,
          match: match,
          market: '1X2',
          prediction: '$team Win',
          odds: winOdds,
          prob: winProb,
          kickoffIso: ko,
        ),
      ];

      final double dcProb = winProb + f.drawProb.toDouble();
      if (dcProb < _dcMaxProb) {
        options.add(
          _Leg(
            fixtureKey: key,
            league: league,
            match: match,
            market: 'Double Chance',
            prediction: pickHome
                ? 'Double Chance: ${f.homeTeam} or Draw (1X)'
                : 'Double Chance: Draw or ${f.awayTeam} (X2)',
            odds: _impliedOdds(dcProb),
            prob: dcProb,
            kickoffIso: ko,
          ),
        );
      }
      matches.add(options);
    }

    if (matches.isEmpty) return null;

    // Most confident matches first; keep the search small.
    matches.sort((a, b) => b.first.prob.compareTo(a.first.prob));
    final pool = matches.take(_powerhouseCandidateCap).toList();

    List<_Leg>? best; // in the 5.0x-10.0x window, highest chance
    double bestProb = -1;
    List<_Leg>? fallback; // highest odds below the window
    double fallbackOdds = 0;
    final chosen = <_Leg>[];

    void dfs(int i, double odds, double prob) {
      if (chosen.length >= (SlipPolicy.singleLegFallback ? 1 : 2)) {
        if (odds >= powerhouseMinOdds && odds <= powerhouseMaxOdds) {
          final bool better = prob > bestProb ||
              (prob == bestProb && best != null && chosen.length < best!.length);
          if (better) {
            best = List<_Leg>.of(chosen);
            bestProb = prob;
          }
        } else if (odds < powerhouseMinOdds && odds > fallbackOdds) {
          fallback = List<_Leg>.of(chosen);
          fallbackOdds = odds;
        }
      }
      if (i >= pool.length || chosen.length >= SlipPolicy.maxLegs) return;

      dfs(i + 1, odds, prob); // leave this match out
      for (final opt in pool[i]) {
        final double o = odds * opt.odds;
        if (o > powerhouseMaxOdds) continue;
        chosen.add(opt);
        dfs(i + 1, o, prob * (opt.prob / 100.0));
        chosen.removeLast();
      }
    }

    dfs(0, 1.0, 1.0);

    if (best != null) {
      return _slipFromLegs('\u{1F451} Powerhouse Slip', best!);
    }
    if (fallback != null &&
        fallbackOdds >= 2.0 &&
        (SlipPolicy.singleLegFallback || fallback!.length >= 2)) {
      return _slipFromLegs('\u{1F451} Powerhouse Slip', fallback!);
    }
    return null;
  }
    // ====================================================================
  // Daily Single Banker
  // ====================================================================
  static const double bankerMinOdds = 1.90;
  static const double bankerMaxOdds = 2.20;

  /// One match, one pick, odds between 1.90 and 2.20. Among picks inside the
  /// window the one with the highest model chance wins. If nothing lands in
  /// the window, the pick with odds closest to it is used instead, so a slip
  /// is still produced whenever there are matches with probabilities.
  static GeneratedSlip? generateDailyBanker(
    List<dynamic> fixtures, {
    DateTime? targetDay,
  }) {
    final DateTime day = targetDay ?? DateTime.now();
    final legs = <_Leg>[];

    for (final f in _eligibleFixtures(fixtures, day)) {
      final String league = normalizeLeague(f.league);
      final String match = '${f.homeTeam} vs ${f.awayTeam}';
      final String key = f.key ?? '';
      final String? ko = f.kickoff?.toIso8601String();

      void add(String market, String prediction, double prob, {double? odds}) {
        if (prob <= 0 || prob >= 100) return;
        legs.add(
          _Leg(
            fixtureKey: key,
            league: league,
            match: match,
            market: market,
            prediction: prediction,
            odds: odds ?? _impliedOdds(prob),
            prob: prob,
            kickoffIso: ko,
          ),
        );
      }

      // Real bookmaker odds only exist for the home win.
      add('1X2', '${f.homeTeam} Win', f.homeWinProb.toDouble(),
          odds: f.odds > 1.0 ? f.odds : null);
      add('1X2', '${f.awayTeam} Win', f.awayWinProb.toDouble());
      add('1X2', 'Draw', f.drawProb.toDouble());

      final double? over25 = percent(f.over25Goals);
      if (over25 != null) {
        add('Ov2.5', 'Over 2.5 Goals', over25);
        add('Under 2.5', 'Under 2.5 Goals', 100.0 - over25);
      }
      final double? btts = percent(f.btts);
      if (btts != null) {
        add('GG', 'Both Teams To Score: Yes', btts);
        add('NG', 'Both Teams To Score: No', 100.0 - btts);
      }
    }

    if (legs.isEmpty) return null;

    // Distance from the 1.90-2.20 window (0 = inside it).
    double distance(_Leg l) {
      if (l.odds < bankerMinOdds) return bankerMinOdds - l.odds;
      if (l.odds > bankerMaxOdds) return l.odds - bankerMaxOdds;
      return 0.0;
    }

    legs.sort((a, b) {
      final double da = distance(a);
      final double db = distance(b);
      if (da != db) return da.compareTo(db); // inside the window, then closest
      return b.prob.compareTo(a.prob); // then the most likely pick
    });

    final _Leg pick = legs.first;
    final bool inWindow = distance(pick) == 0.0;
    return _slipFromLegs(
      inWindow
          ? '\u{1F4B0} Daily Single Banker'
          : '\u{1F4B0} Daily Single Banker (closest odds)',
      [pick],
    );
  }

  /// Today and tomorrow in one sentence. A slip falls back to tomorrow's
  /// matches when today has too few left, so both days matter.
  static String diagnoseText(List<dynamic> fixtures) {
    final DateTime now = DateTime.now();
    final today = diagnose(fixtures, now);
    final tomorrow = diagnose(fixtures, now.add(const Duration(days: 1)));
    return '${today.summary} Tomorrow: ${tomorrow.upcoming} fixtures, '
        '${tomorrow.withPrediction} with predictions.';
  }

  /// Counts where fixtures drop out on the way to a slip, so the app can say
  /// why a slip is missing instead of staying silent.
  static SlipDiagnosis diagnose(List<dynamic> fixtures, DateTime day) {
    final DateTime now = DateTime.now();
    final bool isToday = _isSameDay(now, day);
    var total = 0, onDay = 0, upcoming = 0, withPrediction = 0, bigClubs = 0;

    for (final f in fixtures) {
      if (f is! FixtureModel) continue;
      total++;
      final DateTime? ko = f.kickoff;
      if (ko == null || !_isSameDay(ko, day)) continue;
      onDay++;
      if (f.effectiveIsFinished || f.effectiveIsLive) continue;
      if (isToday && ko.isBefore(now)) continue;
      upcoming++;
      if (f.homeWinProb <= 0 && f.awayWinProb <= 0) continue;
      withPrediction++;
      if (isPowerhouseClub(f.homeTeam) || isPowerhouseClub(f.awayTeam)) {
        bigClubs++;
      }
    }
    return SlipDiagnosis(
      total: total,
      onDay: onDay,
      upcoming: upcoming,
      withPrediction: withPrediction,
      bigClubs: bigClubs,
    );
  }
}

//=================================
// ProtectedSystemSlipCard
//=================================
class ProtectedSystemSlipCard extends StatefulWidget {
  final GeneratedSlip slip;
  final List<dynamic> latestFixtures;

  const ProtectedSystemSlipCard({
    super.key,
    required this.slip,
    required this.latestFixtures,
  });

  @override
  State<ProtectedSystemSlipCard> createState() =>
      _ProtectedSystemSlipCardState();
}

class _ProtectedSystemSlipCardState extends State<ProtectedSystemSlipCard> {
  static const Color _teal = Color(0xFF008080);

  bool _hasAccess = false;
  bool _isAdmin = false;
  int _waiverDays = 0;
  bool _loading = true;
  bool _notified = false;

  @override
  void initState() {
    super.initState();
    _verifyAccess();
  }

  Future<void> _verifyAccess() async {
    final status = await SlipAccessManager.checkAccess();
    if (!mounted) return;
    setState(() {
      _hasAccess = status.hasAccess;
      _isAdmin = status.isAdmin;
      _waiverDays = status.remainingWaiverDays;
      _loading = false;
    });
  }

  /// Sends the settled notification once per card instance.
  void _notifyIfSettled(SlipEvaluation evaluation) {
    if (!evaluation.isSettled || _notified) return;
    _notified = true;

    final slip = widget.slip;
    final double amount = evaluation.isWon
        ? (slip.potentialPayout > 0
            ? slip.potentialPayout
            : slip.stake * slip.totalOdds)
        : slip.stake;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      NotificationService.notifySlipSettled(
        slipId: slip.id,
        title: slip.title,
        isWon: evaluation.isWon,
        stake: slip.stake,
        payoutOrLoss: amount,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final slip = widget.slip;
    final evaluation = slip.evaluateOutcome(widget.latestFixtures);
    final bool canViewPicks = _hasAccess || evaluation.isSettled;

    _notifyIfSettled(evaluation);

    return Card(
      color: const Color(0xFF1E1E1E),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: slip.payoutColor, width: 1.2),
      ),
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHeader(evaluation),
            const SizedBox(height: 12),
            _buildOddsPanel(),
            const SizedBox(height: 14),
            if (_loading)
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(16.0),
                  child: CircularProgressIndicator(color: _teal),
                ),
              )
            else if (canViewPicks)
              ..._buildPickRows(evaluation)
            else
              _buildLockedPanel(),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------
  // UI pieces
  // ------------------------------------------------------------
  Widget _buildHeader(SlipEvaluation evaluation) {
    final Widget? badge = _statusBadge(evaluation);
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(
          child: Text(
            widget.slip.title,
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
        ),
        if (badge != null) badge,
      ],
    );
  }

  Widget? _statusBadge(SlipEvaluation e) {
    if (_isAdmin) return _badge('ADMIN', Colors.amber);
    if (_waiverDays > 0) {
      return _badge('FREE TRIAL ($_waiverDays d left)', Colors.teal);
    }
    if (e.isWon) return _badge('WON', Colors.green);
    if (e.isLost) return _badge('LOST', Colors.red);
    if (e.isSettled) return _badge('SETTLED', Colors.blueGrey);
    return null;
  }

  Widget _buildOddsPanel() {
    final slip = widget.slip;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: slip.payoutColor.withOpacity(0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: slip.payoutColor.withOpacity(0.35)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'TOTAL ODDS',
                style: TextStyle(fontSize: 11, color: Colors.grey),
              ),
              Text(
                '${slip.totalOdds.toStringAsFixed(2)}x',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
            ],
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                'POSSIBLE WIN (Ksh ${slip.stake.toStringAsFixed(0)})',
                style: const TextStyle(fontSize: 11, color: Colors.grey),
              ),
              Text(
                'Ksh ${slip.potentialPayout.toStringAsFixed(2)}',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: slip.payoutColor,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildPickRows(SlipEvaluation evaluation) {
    return widget.slip.selections.asMap().entries.map((entry) {
      final int idx = entry.key;
      final dynamic sel = entry.value;
      final legEval =
          idx < evaluation.legs.length ? evaluation.legs[idx] : null;

      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    sel['match']?.toString() ?? '',
                    style: const TextStyle(color: Colors.white),
                  ),
                  Text(
                    sel['prediction']?.toString() ?? '',
                    style: const TextStyle(color: _teal, fontSize: 13),
                  ),
                ],
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (legEval?.won != null) ...[
                  PredictionOutcomeBadge(won: legEval!.won),
                  const SizedBox(width: 6),
                ],
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.black45,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '${sel['odds']}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }).toList();
  }

  Widget _buildLockedPanel() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.black38,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        children: [
          const Icon(Icons.lock_outline, color: _teal, size: 32),
          const SizedBox(height: 8),
          Text(
            '${widget.slip.selections.length} High-Value Picks Locked',
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Unlock now to view matches & predictions',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
          const SizedBox(height: 12),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: _teal,
              foregroundColor: Colors.white,
            ),
            icon: const Icon(Icons.vpn_key, size: 18),
            label: const Text('Unlock Slip (From Ksh 50)'),
            onPressed: () {
              showSlipSubscriptionSheet(context, () async {
                await _verifyAccess();
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _badge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withOpacity(0.2),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}
