import 'package:flutter/material.dart';

import 'pick_evaluator.dart';

const Color _kSafaricomGreen = Color(0xFF3AA335);

class H2HEntry {
  final String date;
  final String home;
  final String away;
  final String score;

  const H2HEntry({
    required this.date,
    required this.home,
    required this.away,
    required this.score,
  });

  factory H2HEntry.fromJson(Map<String, dynamic> json) {
    return H2HEntry(
      date: json['date']?.toString() ?? '',
      home: json['home']?.toString() ?? '',
      away: json['away']?.toString() ?? '',
      score: json['score']?.toString() ?? '',
    );
  }
}

class PlayerScorerTip {
  final String name;
  final String team;
  final double goalProb;
  final double odds;

  const PlayerScorerTip({
    required this.name,
    required this.team,
    required this.goalProb,
    this.odds = 0.0,
  });

  factory PlayerScorerTip.fromJson(Map<String, dynamic> json) {
    final double prob = FixtureModel._d(
      json['goalProb'] ?? json['prob'] ?? json['probability'],
      0.0,
    );
    final double rawOdds = FixtureModel._d(json['odds'], 0.0);
    return PlayerScorerTip(
      name: json['name']?.toString() ?? json['player']?.toString() ?? '',
      team: json['team']?.toString() ?? '',
      goalProb: prob,
      odds: rawOdds > 0 ? rawOdds : (prob > 0 ? (100 / prob) : 0.0),
    );
  }
}

/// A scoreline and its probability, in percent.
class ScoreProb {
  final String score;
  final double prob;

  const ScoreProb(this.score, this.prob);
}

Map<String, double> _doubleMap(dynamic raw) {
  if (raw is! Map) return const {};
  return {
    for (final e in raw.entries) e.key.toString(): (e.value as num).toDouble(),
  };
}

List<ScoreProb> _scoreList(dynamic raw) {
  if (raw is! List) return const [];
  return [
    for (final e in raw)
      if (e is Map)
        ScoreProb(e['score']?.toString() ?? '', (e['prob'] as num?)?.toDouble() ?? 0),
  ];
}

class FixtureModel {
  final String? key;
  final String homeTeam;
  final String awayTeam;
  final DateTime? kickoff;
  final DateTime? time; // Alias for kickoff required by UI
  final bool isLive;
  final bool isFinished;
  double odds; // 0 = no real bookmaker odds available (mutable so live odds can be mapped)
  final String prediction; // same as topTip
  final String league;

  // UI properties
  final bool hasPrediction;
  final String topTip; // empty when the model has no clear tip
  final double tipProb; // 0 when there is no tip
  final double homeWinProb;
  final double drawProb;
  final double awayWinProb;

  // Extra data from the server (all optional)
  final String utcDate; // ISO kickoff time (UTC)
  final String competitionCode;
  final String dateLabel; // e.g. "Thu 19 Nov"
  final String kickoffTime; // e.g. "01:30 EAT"
  final String actualScore; // e.g. "2-1", or "Pending"
  final String halfTimeScore; // e.g. "1-0", or "" when unknown
  final List<String> homeForm;
  final List<String> awayForm;
  final List<H2HEntry> h2h;
  final String over25Goals;
  final String btts;
  final String cardRisk;
  final bool isProlific;
  final bool isSample;
  final bool isEstimate;
  final bool? predictionCorrect;
  bool isSaved;

  // Extended market fields (parsed if sent by backend, otherwise null/empty)
  final String over15Goals;
  final String under45Goals;
  final double? firstHalfGoalsProb;
  final double? secondHalfGoalsProb;
  final double? firstHalfOver05Prob;
  final double? firstHalfOver15Prob;
  final double? firstHalfBttsProb;
  final Map<String, double> htft; // nine half-time/full-time outcomes, in percent
  final int htftSample;
  final Map<String, double> halfTime1x2; // home / draw / away, in percent
  final List<ScoreProb> halfTimeCorrectScores;
  final List<ScoreProb> fullTimeCorrectScores;
  final double? homeCardsProb;
  final double? drawCardsProb;
  final double? awayCardsProb;
  final double? firstHalfCardsProb;
  final double? secondHalfCardsProb;
  final List<PlayerScorerTip> anytimeScorers;

  FixtureModel({
    required this.key,
    required this.homeTeam,
    required this.awayTeam,
    required this.kickoff,
    required this.time,
    required this.isLive,
    required this.isFinished,
    required this.odds,
    required this.prediction,
    required this.league,
    required this.hasPrediction,
    required this.topTip,
    required this.tipProb,
    required this.homeWinProb,
    required this.drawProb,
    required this.awayWinProb,
    this.utcDate = '',
    this.competitionCode = '',
    this.dateLabel = '',
    this.kickoffTime = '',
    this.actualScore = 'Pending',
    this.halfTimeScore = '',
    this.homeForm = const [],
    this.awayForm = const [],
    this.h2h = const [],
    this.over25Goals = 'N/A',
    this.btts = 'N/A',
    this.cardRisk = 'N/A',
    this.isProlific = false,
    this.isSample = false,
    this.isEstimate = false,
    this.predictionCorrect,
    this.isSaved = false,
    this.over15Goals = 'N/A',
    this.under45Goals = 'N/A',
    this.firstHalfGoalsProb,
    this.secondHalfGoalsProb,
    this.firstHalfOver05Prob,
    this.firstHalfOver15Prob,
    this.firstHalfBttsProb,
    this.htft = const {},
    this.htftSample = 0,
    this.halfTime1x2 = const {},
    this.halfTimeCorrectScores = const [],
    this.fullTimeCorrectScores = const [],
    this.homeCardsProb,
    this.drawCardsProb,
    this.awayCardsProb,
    this.firstHalfCardsProb,
    this.secondHalfCardsProb,
    this.anytimeScorers = const [],
  });

  /// True when the fixture has server prediction or extended market data.
  bool get hasAnalysis {
    if (hasPrediction || topTip.trim().isNotEmpty || tipProb > 0) {
      return true;
    }
    if (over15Goals.toUpperCase() != 'N/A' && over15Goals.trim().isNotEmpty) {
      return true;
    }
    if (over25Goals.toUpperCase() != 'N/A' && over25Goals.trim().isNotEmpty) {
      return true;
    }
    if (under45Goals.toUpperCase() != 'N/A' && under45Goals.trim().isNotEmpty) {
      return true;
    }
    if (btts.toUpperCase() != 'N/A' && btts.trim().isNotEmpty) {
      return true;
    }
    if (cardRisk.toUpperCase() != 'N/A' && cardRisk.trim().isNotEmpty) {
      return true;
    }
    if (firstHalfGoalsProb != null ||
        secondHalfGoalsProb != null ||
        homeCardsProb != null ||
        drawCardsProb != null ||
        awayCardsProb != null ||
        firstHalfCardsProb != null ||
        secondHalfCardsProb != null) {
      return true;
    }
    if (anytimeScorers.isNotEmpty || h2h.isNotEmpty) {
      return true;
    }
    return false;
  }

  /// Text such as "Thu 19 Nov, 01:30 EAT" (empty if the server sent no date).
  String get timeLabel {
    if (dateLabel.isEmpty) return kickoffTime;
    if (kickoffTime.isEmpty) return dateLabel;
    return '$dateLabel, $kickoffTime';
  }

  /// True when actualScore contains a scoreline like "2-1" or starts with "FT".
  bool get hasFinalScore {
    final String clean = actualScore.trim().toLowerCase();
    if (clean.isEmpty ||
        clean == 'pending' ||
        clean == 'ns' ||
        clean == 'tbd') {
      return false;
    }
    return clean.contains('-') || clean.startsWith('ft');
  }

  bool get effectiveIsFinished => isFinished || hasFinalScore;
  bool get effectiveIsLive => isLive && !effectiveIsFinished;
  bool get effectiveIsUpcoming => !effectiveIsLive && !effectiveIsFinished;

  /// Parses (homeGoals, awayGoals) at half time, or null if unavailable.
  (int, int)? get halfTimeGoals {
    final parts = halfTimeScore.trim().split('-');
    if (parts.length != 2) return null;
    final int? h = int.tryParse(parts[0].trim());
    final int? a = int.tryParse(parts[1].trim());
    if (h == null || a == null) return null;
    return (h, a);
  }

  /// Parses (homeGoals, awayGoals) from actualScore, or null if unavailable.
  (int homeGoals, int awayGoals)? get parsedGoals {
    final String scorePart = actualScore
        .replaceAll(RegExp(r'^ft\s*', caseSensitive: false), '')
        .trim();
    final List<String> parts = scorePart.split(RegExp(r'\s*-\s*'));
    if (parts.length != 2) return null;

    final int? homeGoals = int.tryParse(parts[0].trim());
    final int? awayGoals = int.tryParse(parts[1].trim());
    if (homeGoals == null || awayGoals == null) return null;
    return (homeGoals, awayGoals);
  }

  /// Formats kickoff in device local time (EAT), falling back to timeLabel.
  String get formattedLocalTime {
    final DateTime? dt = kickoff;
    if (dt == null) return timeLabel;

    final DateTime local = dt.toLocal();
    const List<String> weekdays = [
      'Mon',
      'Tue',
      'Wed',
      'Thu',
      'Fri',
      'Sat',
      'Sun',
    ];
    const List<String> months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];

    final String dayName = weekdays[local.weekday - 1];
    final String monthName = months[local.month - 1];
    final String dayNum = local.day.toString().padLeft(2, '0');
    final String hour = local.hour.toString().padLeft(2, '0');
    final String minute = local.minute.toString().padLeft(2, '0');

    return '$dayName $dayNum $monthName, $hour:$minute EAT';
  }

  /// Settles a pick against this finished fixture. Uses the shared evaluator
  /// (pick_evaluator.dart), so every screen agrees on what won.
  /// Returns true if won, false if lost, or null if it can't be judged.
  bool? evaluateMarketOutcome({
    String market = '',
    required String predictionText,
  }) {
    if (!effectiveIsFinished) return null;
    final String pick =
        predictionText.trim().isNotEmpty ? predictionText : market;
    return evaluatePick(
      pick: pick,
      home: homeTeam,
      away: awayTeam,
      score: actualScore,
    );
  }

  /// Returns true if topTip prediction won, false if lost, or null if undetermined.
  bool? get isPredictionWon {
    if (!effectiveIsFinished) return null;
    if (predictionCorrect != null) return predictionCorrect;
    if (topTip.trim().isEmpty) return null;

    return evaluateMarketOutcome(predictionText: topTip);
  }

  /// Tip confidence as a whole number, or null when there is no tip.
  int? get tipProbInt => tipProb > 0 ? tipProb.round() : null;

  // Convenience filters for UI
  bool get isUpcoming => effectiveIsUpcoming;
  bool get isLiveMatch => effectiveIsLive;
  bool get isFinishedMatch => effectiveIsFinished;

  static double _d(dynamic v, double fallback) {
    if (v is num) return v.toDouble();
    if (v is String) {
      return double.tryParse(v.replaceAll('%', '').trim()) ?? fallback;
    }
    return fallback;
  }

  static double? _dOpt(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.replaceAll('%', '').trim());
    return null;
  }

  static List<String> _list(dynamic v) {
    if (v is List) return v.map((e) => e.toString()).toList();
    return <String>[];
  }

  static List<H2HEntry> _h2h(dynamic v) {
    if (v is! List) return const [];
    final List<H2HEntry> out = [];
    for (final e in v) {
      if (e is Map) out.add(H2HEntry.fromJson(Map<String, dynamic>.from(e)));
    }
    return out;
  }

  static List<PlayerScorerTip> _scorers(dynamic v) {
    if (v is! List) return const [];
    final List<PlayerScorerTip> out = [];
    for (final e in v) {
      if (e is Map) {
        final PlayerScorerTip tip =
            PlayerScorerTip.fromJson(Map<String, dynamic>.from(e));
        if (tip.name.isNotEmpty) out.add(tip);
      }
    }
    return out;
  }

  static DateTime? _parseTimestamp(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final bool hasZone = trimmed.endsWith('Z') ||
        trimmed.endsWith('z') ||
        RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(trimmed);
    final String normalized = hasZone ? trimmed : '${trimmed}Z';
    return DateTime.tryParse(normalized) ?? DateTime.tryParse(trimmed);
  }

  factory FixtureModel.fromJson(Map<String, dynamic> j) {
    final String utc = j['utcDate']?.toString() ?? '';

    DateTime? parsedTime = _parseTimestamp(utc);
    parsedTime ??=
        j['kickoff'] != null ? _parseTimestamp(j['kickoff'].toString()) : null;

    final String tip =
        j['topTip']?.toString() ?? j['prediction']?.toString() ?? '';
    final double home = _d(j['homeWinProb'], 0);
    final double draw = _d(j['drawProb'], 0);
    final double away = _d(j['awayWinProb'], 0);

    return FixtureModel(
      key: j['key']?.toString() ?? j['id']?.toString(),
      homeTeam: j['homeTeam']?.toString() ?? 'Home',
      awayTeam: j['awayTeam']?.toString() ?? 'Away',
      kickoff: parsedTime,
      time: parsedTime,
      isLive: j['isLive'] == true,
      isFinished: j['isFinished'] == true,
      odds: _d(j['odds'], 0),
      prediction: tip,
      league: j['league']?.toString() ?? 'General League',
      hasPrediction: (home + draw + away) > 0,
      topTip: tip,
      tipProb: _d(j['tipProb'], 0),
      homeWinProb: home,
      drawProb: draw,
      awayWinProb: away,
      utcDate: utc,
      competitionCode: j['competitionCode']?.toString() ?? '',
      dateLabel: j['dateLabel']?.toString() ?? '',
      kickoffTime: j['kickoffTime']?.toString() ?? '',
      actualScore: j['actualScore']?.toString() ?? 'Pending',
      halfTimeScore: j['halfTimeScore']?.toString() ?? '',
      homeForm: _list(j['homeForm']),
      awayForm: _list(j['awayForm']),
      h2h: _h2h(j['h2h']),
      over25Goals: j['over25Goals']?.toString() ?? 'N/A',
      btts: j['btts']?.toString() ?? 'N/A',
      cardRisk: j['cardRisk']?.toString() ?? 'N/A',
      isProlific: j['isProlific'] == true,
      isSample: j['isSample'] == true,
      isEstimate: j['isEstimate'] == true,
      predictionCorrect:
          j['predictionCorrect'] is bool ? j['predictionCorrect'] as bool : null,
      over15Goals: j['over15Goals']?.toString() ?? 'N/A',
      under45Goals: j['under45Goals']?.toString() ?? 'N/A',
      firstHalfGoalsProb: _dOpt(j['firstHalfGoalsProb']),
      secondHalfGoalsProb: _dOpt(j['secondHalfGoalsProb']),
      firstHalfOver05Prob: _dOpt(j['firstHalfOver05Prob']),
      firstHalfOver15Prob: _dOpt(j['firstHalfOver15Prob']),
      firstHalfBttsProb: _dOpt(j['firstHalfBttsProb']),
      htft: _doubleMap(j['htft']),
      htftSample: (j['htftSample'] as num?)?.toInt() ?? 0,
      halfTime1x2: _doubleMap(j['halfTime1x2']),
      halfTimeCorrectScores: _scoreList(j['halfTimeCorrectScores']),
      fullTimeCorrectScores: _scoreList(j['fullTimeCorrectScores']),
      homeCardsProb: _dOpt(j['homeCardsProb']),
      drawCardsProb: _dOpt(j['drawCardsProb']),
      awayCardsProb: _dOpt(j['awayCardsProb']),
      firstHalfCardsProb: _dOpt(j['firstHalfCardsProb']),
      secondHalfCardsProb: _dOpt(j['secondHalfCardsProb']),
      anytimeScorers: _scorers(j['anytimeScorers']),
    );
  }

  /// Global filter helper method supporting status tabs and text search (teams & competitions)
  static List<FixtureModel> filterFixtures(
    List<FixtureModel> fixtures,
    String filter, {
    String searchQuery = '',
  }) {
    final String statusQuery = filter.toLowerCase();
    var filtered = fixtures.where((f) {
      if (statusQuery == 'upcoming') return f.effectiveIsUpcoming;
      if (statusQuery == 'live') return f.effectiveIsLive;
      if (statusQuery == 'finished') return f.effectiveIsFinished;
      return true;
    }).toList();

    final String textQuery = searchQuery.toLowerCase().trim();
    if (textQuery.isNotEmpty) {
      filtered = filtered.where((f) {
        return f.homeTeam.toLowerCase().contains(textQuery) ||
            f.awayTeam.toLowerCase().contains(textQuery) ||
            f.league.toLowerCase().contains(textQuery) ||
            f.competitionCode.toLowerCase().contains(textQuery);
      }).toList();
    }

    return filtered;
  }
}

class PredictionOutcomeBadge extends StatelessWidget {
  final bool? won;

  const PredictionOutcomeBadge({super.key, required this.won});

  @override
  Widget build(BuildContext context) {
    if (won == null) return const SizedBox.shrink();

    final bool isWon = won!;
    final Color color = isWon ? _kSafaricomGreen : Colors.red.shade700;
    final Color bgColor =
        isWon ? _kSafaricomGreen.withOpacity(0.12) : Colors.red.shade50;
    final Color borderColor =
        isWon ? _kSafaricomGreen.withOpacity(0.45) : Colors.red.shade300;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor),
      ),
      child: Text(
        isWon ? 'WON' : 'LOST',
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}
