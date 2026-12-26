import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'app_settings.dart';
import 'fixture_model.dart';
import 'pick_evaluator.dart';
import 'prediction_log.dart';
import 'sources.dart';
import 'tab_bridge.dart';
import 'suggested_slip_store.dart' show SuggestedSlipStore, WriteQueue;
import 'slip_access_manager.dart';
import 'slip_subscription_sheet.dart';

//=========================================================================
// match_intel.dart
//   1. Models for the intel the server sends
//   2. MatchIntelService (fetch + cache)
//   3. InsightEngine (post-match recap and self-improvement plan)
//   4. The unified Match Insights screen
//=========================================================================

const Color _teal = Color(0xFF008080);
const Color _green = Color(0xFF3AA335);

/// Same server the app already uses for access and fixtures.
const String kInsightsBaseUrl = 'https://my-betting-companion.onrender.com';

// ---------------------------------------------------------------- json helpers
String _s(dynamic v) => v == null ? '' : v.toString();
int? _i(dynamic v) => v is num ? v.toInt() : int.tryParse(_s(v));
double? _d(dynamic v) => v is num ? v.toDouble() : double.tryParse(_s(v));
DateTime? _t(dynamic v) => DateTime.tryParse(_s(v))?.toLocal();
List<dynamic> _l(dynamic v) => v is List ? v : const [];
Map<String, dynamic> _m(dynamic v) =>
    v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};

//=========================================================================
// 1. Models
//=========================================================================
/// Closes the insights screen and opens the Standings tab.
void _openStandings(BuildContext context) {
  Navigator.of(context).popUntil((route) => route.isFirst);
  requestedHomeTab.value = kStandingsTab;
}

class IntelPlayer {
  final String name;
  final int? number;
  final String pos; // G, D, M or F when known

  const IntelPlayer({required this.name, this.number, this.pos = ''});

  factory IntelPlayer.fromJson(Map<String, dynamic> j) => IntelPlayer(
        name: _s(j['name']),
        number: _i(j['number']),
        pos: _s(j['pos']),
      );
}

class TeamLineup {
  final String formation;
  final String coach;
  final List<IntelPlayer> startXI;
  final List<IntelPlayer> bench;

  const TeamLineup({
    this.formation = '',
    this.coach = '',
    this.startXI = const [],
    this.bench = const [],
  });

  bool get hasXI => startXI.isNotEmpty;

  factory TeamLineup.fromJson(Map<String, dynamic> j) => TeamLineup(
        formation: _s(j['formation']),
        coach: _s(j['coach']),
        startXI: [
          for (final p in _l(j['startXI'])) IntelPlayer.fromJson(_m(p)),
        ],
        bench: [
          for (final p in _l(j['bench'])) IntelPlayer.fromJson(_m(p)),
        ],
      );
}

class LineupIntel {
  final String status; // confirmed | pending | unavailable
  final DateTime? updatedAt;
  final TeamLineup? home;
  final TeamLineup? away;
  final List<String> alerts;

  const LineupIntel({
    this.status = 'unavailable',
    this.updatedAt,
    this.home,
    this.away,
    this.alerts = const [],
  });

  factory LineupIntel.fromJson(Map<String, dynamic> j) {
    final h = _m(j['home']);
    final a = _m(j['away']);
    return LineupIntel(
      status: _s(j['status']).isEmpty ? 'unavailable' : _s(j['status']),
      updatedAt: _t(j['updatedAt']),
      home: h.isEmpty ? null : TeamLineup.fromJson(h),
      away: a.isEmpty ? null : TeamLineup.fromJson(a),
      alerts: [for (final x in _l(j['alerts'])) _s(x)],
    );
  }
}

class InjuryItem {
  final String name;
  final String status; // out | doubt | suspended
  final String reason;
  final String role; // starter | rotation | unknown
  final String pos;

  const InjuryItem({
    required this.name,
    this.status = 'out',
    this.reason = '',
    this.role = 'unknown',
    this.pos = '',
  });

  factory InjuryItem.fromJson(Map<String, dynamic> j) => InjuryItem(
        name: _s(j['name']),
        status: _s(j['status']).isEmpty ? 'out' : _s(j['status']),
        reason: _s(j['reason']),
        role: _s(j['role']).isEmpty ? 'unknown' : _s(j['role']),
        pos: _s(j['pos']),
      );
}

class InjuryIntel {
  final String status; // ok | unavailable
  final DateTime? updatedAt;
  final List<InjuryItem> home;
  final List<InjuryItem> away;

  const InjuryIntel({
    this.status = 'unavailable',
    this.updatedAt,
    this.home = const [],
    this.away = const [],
  });

  factory InjuryIntel.fromJson(Map<String, dynamic> j) => InjuryIntel(
        status: _s(j['status']).isEmpty ? 'unavailable' : _s(j['status']),
        updatedAt: _t(j['updatedAt']),
        home: [for (final x in _l(j['home'])) InjuryItem.fromJson(_m(x))],
        away: [for (final x in _l(j['away'])) InjuryItem.fromJson(_m(x))],
      );
}

class IntelSource {
  final String title;
  final String url;

  const IntelSource({required this.title, required this.url});
}

class BriefingIntel {
  final String status; // ok | pending | unavailable | not_configured
  final DateTime? updatedAt;
  final List<String> home;
  final List<String> away;
  final List<IntelSource> sources;

  const BriefingIntel({
    this.status = 'unavailable',
    this.updatedAt,
    this.home = const [],
    this.away = const [],
    this.sources = const [],
  });

  factory BriefingIntel.fromJson(Map<String, dynamic> j) => BriefingIntel(
        status: _s(j['status']).isEmpty ? 'unavailable' : _s(j['status']),
        updatedAt: _t(j['updatedAt']),
        home: [for (final x in _l(j['home'])) _s(x)],
        away: [for (final x in _l(j['away'])) _s(x)],
        sources: [
          for (final x in _l(j['sources']))
            IntelSource(title: _s(_m(x)['title']), url: _s(_m(x)['url'])),
        ],
      );
}

class TeamLogistics {
  final int? restDays;
  final int? matchesLast14;
  final double? travelKm;
  final String fromCity;
  final bool crossBorder;
  final String lastOpponent;

  const TeamLogistics({
    this.restDays,
    this.matchesLast14,
    this.travelKm,
    this.fromCity = '',
    this.crossBorder = false,
    this.lastOpponent = '',
  });

  factory TeamLogistics.fromJson(Map<String, dynamic> j) => TeamLogistics(
        restDays: _i(j['restDays']),
        matchesLast14: _i(j['matchesLast14']),
        travelKm: _d(j['travelKm']),
        fromCity: _s(j['fromCity']),
        crossBorder: j['crossBorder'] == true,
        lastOpponent: _s(j['lastOpponent']),
      );
}

class WeatherIntel {
  final double? tempC;
  final double? windKph;
  final double? rainMm;
  final String summary;

  const WeatherIntel({this.tempC, this.windKph, this.rainMm, this.summary = ''});

  factory WeatherIntel.fromJson(Map<String, dynamic> j) => WeatherIntel(
        tempC: _d(j['tempC']),
        windKph: _d(j['windKph']),
        rainMm: _d(j['rainMm']),
        summary: _s(j['summary']),
      );
}

class LogisticsIntel {
  final String status; // ok | unavailable
  final TeamLogistics home;
  final TeamLogistics away;
  final String venueName;
  final String venueCity;
  final int? capacity;
  final String surface;
  final WeatherIntel? weather;
  final List<String> notes;

  const LogisticsIntel({
    this.status = 'unavailable',
    this.home = const TeamLogistics(),
    this.away = const TeamLogistics(),
    this.venueName = '',
    this.venueCity = '',
    this.capacity,
    this.surface = '',
    this.weather,
    this.notes = const [],
  });

  factory LogisticsIntel.fromJson(Map<String, dynamic> j) {
    final w = _m(j['weather']);
    final v = _m(j['venue']);
    return LogisticsIntel(
      status: _s(j['status']).isEmpty ? 'unavailable' : _s(j['status']),
      home: TeamLogistics.fromJson(_m(j['home'])),
      away: TeamLogistics.fromJson(_m(j['away'])),
      venueName: _s(v['name']),
      venueCity: _s(v['city']),
      capacity: _i(v['capacity']),
      surface: _s(v['surface']),
      weather: w.isEmpty ? null : WeatherIntel.fromJson(w),
      notes: [for (final x in _l(j['notes'])) _s(x)],
    );
  }
}

class ScoutRow {
  final String label;
  final String home;
  final String away;

  const ScoutRow({required this.label, this.home = '', this.away = ''});
}

class ScoutBullet {
  final String label;
  final String text;

  const ScoutBullet({this.label = '', required this.text});
}

class ScoutSection {
  final String title;
  final List<ScoutBullet> bullets;

  const ScoutSection({required this.title, this.bullets = const []});
}

/// The written scouting report: comparison table, tactical and goal trends,
/// team news with predicted lineups, and head-to-head history.
class ScoutReport {
  final String status; // ok | pending | unavailable | not_configured
  final DateTime? updatedAt;
  final List<ScoutRow> table;
  final List<ScoutSection> sections;
  final List<IntelSource> sources;

  const ScoutReport({
    this.status = 'unavailable',
    this.updatedAt,
    this.table = const [],
    this.sections = const [],
    this.sources = const [],
  });

  factory ScoutReport.fromJson(Map<String, dynamic> j) => ScoutReport(
        status: _s(j['status']).isEmpty ? 'unavailable' : _s(j['status']),
        updatedAt: _t(j['updatedAt']),
        table: [
          for (final x in _l(j['table']))
            ScoutRow(
              label: _s(_m(x)['label']),
              home: _s(_m(x)['home']),
              away: _s(_m(x)['away']),
            ),
        ],
        sections: [
          for (final x in _l(j['sections']))
            ScoutSection(
              title: _s(_m(x)['title']),
              bullets: [
                for (final b in _l(_m(x)['bullets']))
                  ScoutBullet(label: _s(_m(b)['label']), text: _s(_m(b)['text'])),
              ],
            ),
        ],
        sources: [
          for (final x in _l(j['sources']))
            IntelSource(title: _s(_m(x)['title']), url: _s(_m(x)['url'])),
        ],
      );
}

class MatchIntel {
  final String status; // ok | unmatched | error
  final DateTime? generatedAt;
  final String message;
  final LineupIntel lineups;
  final InjuryIntel injuries;
  final BriefingIntel briefings;
  final LogisticsIntel logistics;
  final ScoutReport scout;

  const MatchIntel({
    this.status = 'error',
    this.generatedAt,
    this.message = '',
    this.lineups = const LineupIntel(),
    this.injuries = const InjuryIntel(),
    this.briefings = const BriefingIntel(),
    this.logistics = const LogisticsIntel(),
    this.scout = const ScoutReport(),
  });

  factory MatchIntel.fromJson(Map<String, dynamic> j) => MatchIntel(
        status: _s(j['status']).isEmpty ? 'error' : _s(j['status']),
        generatedAt: _t(j['generatedAt']),
        message: _s(j['message']),
        lineups: LineupIntel.fromJson(_m(j['lineups'])),
        injuries: InjuryIntel.fromJson(_m(j['injuries'])),
        briefings: BriefingIntel.fromJson(_m(j['briefings'])),
        logistics: LogisticsIntel.fromJson(_m(j['logistics'])),
        scout: ScoutReport.fromJson(_m(j['scout'])),
      );
}

/// Context flags worked out from the pre-match intel. The self-improvement
/// plan counts how tips performed with and without each flag.
class IntelFlags {
  final bool attackerOut;
  final bool congested;
  final bool longTravel;
  final bool badWeather;

  const IntelFlags({
    this.attackerOut = false,
    this.congested = false,
    this.longTravel = false,
    this.badWeather = false,
  });

  bool get any => attackerOut || congested || longTravel || badWeather;

  factory IntelFlags.of(MatchIntel? i) {
    if (i == null || i.status != 'ok') return const IntelFlags();

    bool missingForward(List<InjuryItem> list) => list.any((p) =>
        (p.status == 'out' || p.status == 'suspended') &&
        p.role == 'starter' &&
        p.pos == 'F');

    final lg = i.logistics;
    bool tired(TeamLogistics t) =>
        (t.restDays != null && t.restDays! <= 3) ||
        (t.matchesLast14 != null && t.matchesLast14! >= 4);

    final w = lg.weather;
    return IntelFlags(
      attackerOut: missingForward(i.injuries.home) ||
          missingForward(i.injuries.away),
      congested: tired(lg.home) || tired(lg.away),
      longTravel: (lg.away.travelKm != null && lg.away.travelKm! >= 600) ||
          lg.away.crossBorder,
      badWeather: w != null &&
          ((w.windKph ?? 0) >= 35 || (w.rainMm ?? 0) >= 3),
    );
  }
}
//=========================================================================
// 2. MatchIntelService: fetch from the server and keep a local cache
//=========================================================================
class IntelResult {
  final MatchIntel? intel;
  final DateTime? fetchedAt;
  final bool fromCache;
  final String? error;

  const IntelResult({
    this.intel,
    this.fetchedAt,
    this.fromCache = false,
    this.error,
  });
}

class MatchIntelService {
  static const String _cacheKey = 'match_intel_cache_v1';
  static const int _maxEntries = 80;
  static const Duration _timeout = Duration(seconds: 50);
  static final WriteQueue _queue = WriteQueue();

  // -------------------------------------------------------------- cache io
  static Future<Map<String, dynamic>> _readCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : {};
    } catch (e) {
      debugPrint('Could not read intel cache: $e');
      return {};
    }
  }

  static Future<void> _writeCache(Map<String, dynamic> cache) async {
    try {
      // Keep the newest entries only.
      if (cache.length > _maxEntries) {
        final keys = cache.keys.toList()
          ..sort((a, b) => (_i(_m(cache[a])['fetchedAt']) ?? 0)
              .compareTo(_i(_m(cache[b])['fetchedAt']) ?? 0));
        for (final k in keys.take(cache.length - _maxEntries)) {
          cache.remove(k);
        }
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, jsonEncode(cache));
    } catch (e) {
      debugPrint('Could not write intel cache: $e');
    }
  }

  /// How long a cached answer stays fresh.
  static Duration _ttl(DateTime? kickoff) {
    if (kickoff == null) return const Duration(minutes: 30);
    final untilKickoff = kickoff.difference(DateTime.now());
    return untilKickoff.inMinutes <= 180
        ? const Duration(minutes: 5)
        : const Duration(minutes: 30);
  }

  // --------------------------------------------------------------- loading
  static Future<IntelResult> load({
    required String key,
    required String home,
    required String away,
    required DateTime? kickoff,
    String league = '',
    bool finished = false,
    bool force = false,
  }) async {
    final cache = await _readCache();
    final entry = _m(cache[key]);
    final cachedData = _m(entry['data']);
    final fetchedMs = _i(entry['fetchedAt']);
    final fetchedAt = fetchedMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(fetchedMs);

    MatchIntel? cached;
    if (cachedData.isNotEmpty) cached = MatchIntel.fromJson(cachedData);

    // Finished matches keep what was saved; nothing more to learn.
    if (finished && cached != null) {
      return IntelResult(intel: cached, fetchedAt: fetchedAt, fromCache: true);
    }
    if (!force && cached != null && fetchedAt != null) {
      final age = DateTime.now().difference(fetchedAt);
      if (age < _ttl(kickoff)) {
        return IntelResult(intel: cached, fetchedAt: fetchedAt, fromCache: true);
      }
    }
    if (kickoff == null) {
      return IntelResult(
        intel: cached,
        fetchedAt: fetchedAt,
        fromCache: cached != null,
        error: 'Kickoff time unknown, so intel can not be looked up.',
      );
    }

    try {
      final uri = Uri.parse('$kInsightsBaseUrl/api/insights').replace(
        queryParameters: {
          'home': home,
          'away': away,
          'league': league,
          'kickoff': kickoff.toUtc().toIso8601String(),
        },
      );
      final response = await http.get(uri).timeout(_timeout);
      if (response.statusCode != 200) {
        throw Exception('Server answered ${response.statusCode}');
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) throw Exception('Unexpected reply');
      final data = Map<String, dynamic>.from(decoded);
      final intel = MatchIntel.fromJson(data);

      await _queue.run(() async {
        final fresh = await _readCache();
        final old = _m(fresh[key]);
        final beforeKickoff = kickoff.isAfter(DateTime.now());
        fresh[key] = {
          'fetchedAt': DateTime.now().millisecondsSinceEpoch,
          'data': data,
          // The last good snapshot taken before kickoff, kept for the recap.
          'pre': (beforeKickoff && intel.status == 'ok') ? data : old['pre'],
        };
        await _writeCache(fresh);
      });

      return IntelResult(intel: intel, fetchedAt: DateTime.now());
    } catch (e) {
      debugPrint('Intel request failed: $e');
      return IntelResult(
        intel: cached,
        fetchedAt: fetchedAt,
        fromCache: cached != null,
        error: 'Could not reach the intel server.',
      );
    }
  }

  /// Pre-match snapshots for every fixture that has one (used by the plan).
  static Future<Map<String, MatchIntel>> allPreMatch() async {
    final cache = await _readCache();
    final out = <String, MatchIntel>{};
    cache.forEach((key, value) {
      final pre = _m(_m(value)['pre']);
      if (pre.isNotEmpty) out[key] = MatchIntel.fromJson(pre);
    });
    return out;
  }
}

//=========================================================================
// 3. InsightEngine: recap and self-improvement plan (no outside data needed)
//=========================================================================
class PlanItem {
  final String title;
  final String action;
  final String evidence;
  final bool important;

  const PlanItem({
    required this.title,
    required this.action,
    required this.evidence,
    this.important = false,
  });
}

class _Probs {
  final double? home;
  final double? draw;
  final double? away;
  final double? over25;
  final double? btts;

  const _Probs({this.home, this.draw, this.away, this.over25, this.btts});
}

class InsightEngine {
  static int _pct(double v) => v.round();

  static double? _pctOf(String s) =>
      double.tryParse(s.replaceAll('%', '').trim());

  /// The pre-match numbers: the saved ones from the log when available,
  /// otherwise the fixture's current ones.
  static _Probs _probsOf(FixtureModel? f, LogEntry? e) {
    final d = e?.detail ?? '';
    final m =
        RegExp(r'Chances: .*? (\d+)%, draw (\d+)%, .*? (\d+)%\.').firstMatch(d);
    final o = RegExp(r'Over 2\.5 goals (\d+)%?').firstMatch(d);
    final b = RegExp(r'both teams to score (\d+)%?').firstMatch(d);
    if (m != null) {
      return _Probs(
        home: double.tryParse(m.group(1)!),
        draw: double.tryParse(m.group(2)!),
        away: double.tryParse(m.group(3)!),
        over25: o == null ? null : double.tryParse(o.group(1)!),
        btts: b == null ? null : double.tryParse(b.group(1)!),
      );
    }
    if (f != null && f.hasPrediction) {
      return _Probs(
        home: f.homeWinProb.toDouble(),
        draw: f.drawProb.toDouble(),
        away: f.awayWinProb.toDouble(),
        over25: _pctOf(f.over25Goals),
        btts: _pctOf(f.btts),
      );
    }
    return const _Probs();
  }

  // ----------------------------------------------------------------- recap
  /// "What happened": the final score against the pre-match data and news.
  static List<String> recap({
    required String home,
    required String away,
    required String score,
    LogEntry? entry,
    FixtureModel? fixture,
    MatchIntel? preIntel,
  }) {
    final goals = parseScore(score);
    if (goals == null) return const [];
    final h = goals[0];
    final a = goals[1];
    final out = <String>[];

    final String outcome = h > a ? 'home win' : (a > h ? 'away win' : 'draw');
    out.add('Full time: $home $h-$a $away ($outcome).');

    // The tip.
    if (entry != null && entry.tip.trim().isNotEmpty) {
      final won =
          evaluatePick(pick: entry.tip, home: home, away: away, score: score);
      final conf = entry.tipProb != null ? ' (${entry.tipProb}% confidence)' : '';
      if (won == null) {
        out.add('Tip "${entry.tip}"$conf can not be judged from the score alone.');
      } else {
        out.add('Tip "${entry.tip}"$conf ${won ? 'WON' : 'LOST'}.');
      }
    }

    // The probabilities.
    final p = _probsOf(fixture, entry);
    if (p.home != null && p.draw != null && p.away != null) {
      final actual = h > a ? p.home! : (a > h ? p.away! : p.draw!);
      final ranked = [p.home!, p.draw!, p.away!]..sort((x, y) => y.compareTo(x));
      final rank = ranked.indexOf(actual) + 1;
      final String how = rank == 1
          ? 'the model\'s top choice'
          : (rank == 2 ? 'the model\'s second choice' : 'an upset against the model');
      out.add(
        'The model had home ${_pct(p.home!)}%, draw ${_pct(p.draw!)}%, '
        'away ${_pct(p.away!)}%. The $outcome (${_pct(actual)}%) was $how.',
      );
    }
    if (p.over25 != null) {
      final total = h + a;
      out.add(
        '$total goal${total == 1 ? '' : 's'} scored; the model rated '
        'Over 2.5 at ${_pct(p.over25!)}%.',
      );
    }
    if (p.btts != null) {
      final both = h > 0 && a > 0;
      out.add(
        'Both teams ${both ? 'scored' : 'did not both score'}; '
        'the model rated BTTS at ${_pct(p.btts!)}%.',
      );
    }

    // The team news that was known before kickoff.
    if (preIntel == null || preIntel.status != 'ok') {
      out.add(
        'No pre-match team news was saved for this match. Open its Insights '
        'before kickoff so lineups and injuries are captured for the recap.',
      );
      return out;
    }

    final lu = preIntel.lineups;
    if (lu.status == 'confirmed' && lu.alerts.isNotEmpty) {
      out.add('Lineup shifts flagged before kickoff: ${lu.alerts.take(2).join(' ')}');
    }

    String names(List<InjuryItem> list) => list
        .where((p) => p.status != 'doubt' && p.role != 'rotation')
        .take(3)
        .map((p) => p.pos.isEmpty ? p.name : '${p.name} (${p.pos})')
        .join(', ');
    final hOut = names(preIntel.injuries.home);
    final aOut = names(preIntel.injuries.away);
    if (hOut.isNotEmpty || aOut.isNotEmpty) {
      out.add(
        'Absences known before kickoff: '
        '${hOut.isNotEmpty ? '$home - $hOut' : ''}'
        '${hOut.isNotEmpty && aOut.isNotEmpty ? '; ' : ''}'
        '${aOut.isNotEmpty ? '$away - $aOut' : ''}.',
      );
    }

    final lg = preIntel.logistics;
    if (lg.status == 'ok') {
      final bits = <String>[];
      if (lg.home.restDays != null) bits.add('$home ${lg.home.restDays} days rest');
      if (lg.away.restDays != null) bits.add('$away ${lg.away.restDays} days rest');
      if (lg.away.travelKm != null) {
        bits.add('$away travelled about ${lg.away.travelKm!.round()} km');
      }
      if (bits.isNotEmpty) out.add('Schedule and travel: ${bits.join('; ')}.');
      final w = lg.weather;
      if (w != null && w.summary.isNotEmpty) {
        out.add('Kickoff conditions: ${w.summary}.');
      }
    }

    final flags = IntelFlags.of(preIntel);
    if (flags.any) {
      final f = <String>[
        if (flags.attackerOut) 'a starting forward missing',
        if (flags.congested) 'fixture congestion',
        if (flags.longTravel) 'a long away trip',
        if (flags.badWeather) 'poor weather',
      ];
      out.add('Context flagged before kickoff: ${f.join(', ')}.');
    }
    return out;
  }

  // ------------------------------------------------------------------ plan
  static int? _bestThreshold(List<LogEntry> settled) {
    for (var t = 55; t <= 85; t++) {
      var n = 0;
      var w = 0;
      for (final e in settled) {
        final p = e.tipProb;
        if (p == null || p < t) continue;
        n++;
        if (e.won == true) w++;
      }
      if (n >= 8 && w / n >= 0.6) return t;
    }
    return null;
  }

  /// Concrete adjustments worked out from how past tips really performed.
  static List<PlanItem> plan({
    required List<LogEntry> entries,
    required Map<String, MatchIntel> preIntel,
    LogEntry? focus,
  }) {
    final items = <PlanItem>[];
    final settled = entries
        .where((e) => e.settled && !e.isVoid && e.won != null)
        .toList();

    // 1. This miss.
    if (focus != null && focus.settled && !focus.isVoid && focus.won == false) {
      final intel = preIntel[focus.key];
      final flags = IntelFlags.of(intel);
      final market = PredictionLog.marketOf(focus.tip);
      final conf = focus.tipProb;
      final parts = <String>[];
      if (conf != null && conf >= 75) {
        parts.add('It was a high-confidence tip ($conf%), so check the bands below.');
      }
      if (flags.any) {
        parts.add('Flags before kickoff: '
            '${[
          if (flags.attackerOut) 'starting forward out',
          if (flags.congested) 'congestion',
          if (flags.longTravel) 'long trip',
          if (flags.badWeather) 'poor weather',
        ].join(', ')}. These feed the pattern counts below.');
      } else if (intel == null) {
        parts.add('No pre-match intel was saved, so the cause can not be '
            'checked. Open Insights before kickoff next time.');
      } else {
        parts.add('No warning flags were present, so this looks like normal variance.');
      }
      items.add(PlanItem(
        title: 'This miss: ${focus.tip} ($market)',
        action: parts.join(' '),
        evidence: 'Final score ${focus.score.isEmpty ? 'n/a' : focus.score}.',
        important: true,
      ));
    }

    // 2. Confidence calibration.
    final cal = PredictionLog.calibration(entries);
    if (cal != null && cal.count >= 10) {
      final claimed = cal.avgConfidence;
      final actual = cal.hitRate * 100;
      if (cal.gap < -8) {
        final factor = claimed == 0 ? 1.0 : actual / claimed;
        final threshold = _bestThreshold(settled);
        items.add(PlanItem(
          title: 'Recalibrate confidence',
          action: 'Show confidence about ${(100 * (1 - factor)).round()}% lower '
              '(multiply by ${factor.toStringAsFixed(2)})'
              '${threshold != null ? ' and only publish tips at $threshold% or higher' : ''}.',
          evidence:
              'Claimed ${claimed.toStringAsFixed(0)}% on average, won ${actual.toStringAsFixed(0)}% across ${cal.count} settled tips.',
          important: true,
        ));
      } else if (cal.gap > 8) {
        items.add(PlanItem(
          title: 'Confidence is conservative',
          action: 'No cut needed. The model is winning more than it claims.',
          evidence:
              'Claimed ${claimed.toStringAsFixed(0)}% on average, won ${actual.toStringAsFixed(0)}% across ${cal.count} settled tips.',
        ));
      }

      void band(String label, int? min, int? max) {
        final b = PredictionLog.calibration(
          entries,
          minProb: min ?? 0,
          maxProb: max ?? 100,
        );
        if (b != null && b.count >= 6 && b.gap < -12) {
          items.add(PlanItem(
            title: 'The $label confidence band is overrated',
            action: 'Treat tips in this band as roughly '
                '${b.hitRate * 100 > 0 ? (b.hitRate * 100).round() : 0}% likely, not '
                '${b.avgConfidence.round()}%.',
            evidence:
                '${(b.hitRate * 100).round()}% won against ${b.avgConfidence.round()}% claimed over ${b.count} tips.',
          ));
        }
      }

      band('below 65%', null, 64);
      band('65-74%', 65, 74);
      band('75%+', 75, null);
    }

    // 3. Markets and leagues.
    for (final m in PredictionLog.byMarket(entries)) {
      if (m.settled < 8) continue;
      final pct = (m.hitRate * 100).round();
      if (m.hitRate < 0.5) {
        items.add(PlanItem(
          title: 'Cut back on ${m.market}',
          action: 'Raise the minimum confidence for ${m.market} by 5 points '
              'until its hit rate is back above 55%.',
          evidence: '${m.wins}/${m.settled} won ($pct%).',
          important: true,
        ));
      } else if (m.hitRate >= 0.65) {
        items.add(PlanItem(
          title: 'Keep leaning on ${m.market}',
          action: 'This market is earning its place. No change.',
          evidence: '${m.wins}/${m.settled} won ($pct%).',
        ));
      }
    }
    for (final l in PredictionLog.byLeague(entries)) {
      if (l.settled < 8 || l.hitRate >= 0.5) continue;
      items.add(PlanItem(
        title: 'Raise the bar for ${l.league}',
        action: 'Require 5 more points of confidence for ${l.league} tips.',
        evidence: '${l.wins}/${l.settled} won (${(l.hitRate * 100).round()}%).',
      ));
    }

    // 4. Context patterns (need saved pre-match intel).
    final watching = <String>[];
    void tally({
      required String title,
      required String action,
      required bool Function(IntelFlags f) flagged,
      bool Function(LogEntry e)? applies,
    }) {
      var fw = 0, ft = 0, ow = 0, ot = 0;
      for (final e in settled) {
        final intel = preIntel[e.key];
        if (intel == null) continue;
        if (applies != null && !applies(e)) continue;
        if (flagged(IntelFlags.of(intel))) {
          ft++;
          if (e.won == true) fw++;
        } else {
          ot++;
          if (e.won == true) ow++;
        }
      }
      if (ft >= 4 && ot >= 4) {
        final fr = fw / ft;
        final orr = ow / ot;
        if (orr - fr >= 0.15) {
          final pts = ((orr - fr) * 100 / 2).round();
          items.add(PlanItem(
            title: title,
            action: action.replaceAll('{pts}', '$pts'),
            evidence:
                'With the flag: $fw/$ft (${(fr * 100).round()}%). Without: $ow/$ot (${(orr * 100).round()}%).',
            important: true,
          ));
        }
      } else if (ft > 0) {
        watching.add('$title ($ft so far, needs 4 with the flag and 4 without)');
      }
    }

    tally(
      title: 'Goal markets with a starting forward out',
      action: 'Treat Over and GG tips as high-variance when a starting '
          'forward is missing: cut their confidence by about {pts} points or skip them.',
      flagged: (f) => f.attackerOut,
      applies: (e) {
        final m = PredictionLog.marketOf(e.tip);
        return m.startsWith('Over') || m == 'GG';
      },
    );
    tally(
      title: 'Fixture congestion',
      action: 'Apply a congestion penalty of about {pts} points when a side '
          'has 3 days of rest or less, or 4+ matches in 14 days.',
      flagged: (f) => f.congested,
    );
    tally(
      title: 'Long away trips',
      action: 'Take about {pts} points off tips that back the away side '
          'after a long trip (600 km+ or across a border).',
      flagged: (f) => f.longTravel,
    );
    tally(
      title: 'Strong wind or heavy rain',
      action: 'Down-weight goal markets by about {pts} points in poor weather.',
      flagged: (f) => f.badWeather,
    );
    if (watching.isNotEmpty) {
      items.add(PlanItem(
        title: 'Patterns being tracked',
        action: watching.join('. '),
        evidence: 'These turn into rules once there are enough cases.',
      ));
    }

    if (items.isEmpty) {
      items.add(PlanItem(
        title: 'No clear weakness yet',
        action: 'Keep logging tips. The plan needs about 10 settled tips '
            '(and 8 per market) before it can recommend changes.',
        evidence: '${settled.length} settled tips so far.',
      ));
    }
    items.sort((a, b) =>
        (b.important ? 1 : 0).compareTo(a.important ? 1 : 0));
    return items;
  }
}

//=========================================================================
// 4. The unified Match Insights screen
//=========================================================================

/// Opens the hub from a fixture, a logged tip, or both.
Future<void> showMatchInsightsHub(
  BuildContext context, {
  FixtureModel? fixture,
  LogEntry? entry,
  VoidCallback? onOpenClassic,
  Map<String, int>? tablePositions,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => MatchInsightsHub(
        fixture: fixture,
        entry: entry,
        onOpenClassic: onOpenClassic,
        tablePositions: tablePositions,
      ),
    ),
  );
}

/// Opens the hub only for people with access (admins, the free waiver, or an
/// active subscription). Everyone else is shown the pay sheet, and the hub
/// opens after they pay. Use this everywhere the hub can be reached.
Future<void> openMatchInsightsGated(
  BuildContext context, {
  FixtureModel? fixture,
  LogEntry? entry,
  VoidCallback? onOpenClassic,
}) async {
  final SlipAccessStatus status = await SlipAccessManager.checkAccess();
  if (!context.mounted) return;
  if (status.hasAccess || status.isAdmin) {
    showMatchInsightsHub(
      context,
      fixture: fixture,
      entry: entry,
      onOpenClassic: onOpenClassic,
    );
    return;
  }
  showSlipSubscriptionSheet(context, () async {
    final SlipAccessStatus updated = await SlipAccessManager.checkAccess();
    if (!context.mounted) return;
    if (updated.hasAccess || updated.isAdmin) {
      showMatchInsightsHub(
        context,
        fixture: fixture,
        entry: entry,
        onOpenClassic: onOpenClassic,
      );
    }
  });
}

class _Subject {
  final String key;
  final String home;
  final String away;
  final String league;
  final String kickoffLabel;
  final DateTime? kickoff;
  final bool finished;
  final bool live;
  final String score;
  final FixtureModel? fixture;

  const _Subject({
    required this.key,
    required this.home,
    required this.away,
    required this.league,
    required this.kickoffLabel,
    required this.kickoff,
    required this.finished,
    required this.live,
    required this.score,
    required this.fixture,
  });

  factory _Subject.from(FixtureModel? f, LogEntry? e) {
    if (f != null) {
      return _Subject(
        key: f.key ?? e?.key ?? '',
        home: f.homeTeam,
        away: f.awayTeam,
        league: f.league,
        kickoffLabel: f.timeLabel,
        kickoff: f.kickoff?.toLocal() ?? DateTime.tryParse(f.utcDate)?.toLocal(),
        finished: f.effectiveIsFinished,
        live: f.effectiveIsLive,
        score: f.actualScore,
        fixture: f,
      );
    }
    final x = e!;
    return _Subject(
      key: x.key,
      home: x.home,
      away: x.away,
      league: x.league,
      kickoffLabel: x.kickoff,
      kickoff: DateTime.tryParse(x.utcDate)?.toLocal(),
      finished: x.score.isNotEmpty,
      live: false,
      score: x.score,
      fixture: null,
    );
  }
}

class MatchInsightsHub extends StatefulWidget {
  final FixtureModel? fixture;
  final LogEntry? entry;
  final VoidCallback? onOpenClassic;
  final Map<String, int>? tablePositions;

  const MatchInsightsHub({
    super.key,
    this.fixture,
    this.entry,
    this.onOpenClassic,
    this.tablePositions,
  }) : assert(fixture != null || entry != null);

  @override
  State<MatchInsightsHub> createState() => _MatchInsightsHubState();
}

class _MatchInsightsHubState extends State<MatchInsightsHub> {
  late final _Subject _s;
  late final Future<SourceLinks?> _links;
  LogEntry? _entry;
  List<LogEntry> _all = [];
  Map<String, MatchIntel> _pre = {};
  IntelResult? _result;
  bool _loading = true;
  int _polls = 0;
  Timer? _timer;

  static const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  @override
  void initState() {
    super.initState();
    _s = _Subject.from(widget.fixture, widget.entry);
    _links = loadSourceLinks(_s.fixture?.competitionCode ?? '');
    _entry = widget.entry;
    _init();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _init() async {
    final entries = await PredictionLog.load();
    final pre = await MatchIntelService.allPreMatch();
    LogEntry? found = widget.entry;
    if (found == null) {
      for (final e in entries) {
        if (e.key == _s.key) {
          found = e;
          break;
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _all = entries;
      _pre = pre;
      _entry = found;
    });
    await _loadIntel();
  }

  Future<void> _loadIntel({bool force = false, bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    final res = await MatchIntelService.load(
      key: _s.key,
      home: _s.home,
      away: _s.away,
      kickoff: _s.kickoff,
      league: _s.league,
      finished: _s.finished,
      force: force,
    );
    final pre = await MatchIntelService.allPreMatch();
    if (!mounted) return;
    setState(() {
      _result = res;
      _pre = pre;
      _loading = false;
    });

    // Manager briefings are generated on the server; check again shortly.
    final bool writing = res.intel?.scout.status == 'pending' ||
        res.intel?.briefings.status == 'pending';
    if (writing && _polls < 6) {
      _polls++;
      _timer?.cancel();
      _timer = Timer(const Duration(seconds: 15), () {
        if (mounted) _loadIntel(force: true, silent: true);
      });
    }
  }

  // --------------------------------------------------------------- helpers
  String _stamp(DateTime? dt) {
    if (dt == null) return '';
    final d = dt.toLocal();
    final hh = d.hour.toString().padLeft(2, '0');
    final mm = d.minute.toString().padLeft(2, '0');
    final now = DateTime.now();
    final sameDay =
        d.year == now.year && d.month == now.month && d.day == now.day;
    return 'Updated ${sameDay ? '' : '${_weekdays[d.weekday - 1]} '}$hh:$mm';
  }

  String _countdown() {
    final k = _s.kickoff;
    if (k == null) return '';
    final diff = k.difference(DateTime.now());
    if (diff.isNegative) return '';
    if (diff.inHours >= 24) return 'Kickoff in ${diff.inDays} days';
    if (diff.inHours >= 1) {
      return 'Kickoff in ${diff.inHours}h ${diff.inMinutes % 60}m';
    }
    return 'Kickoff in ${diff.inMinutes}m';
  }

  String _ordinal(int n) {
    if (n % 100 >= 11 && n % 100 <= 13) return '${n}th';
    switch (n % 10) {
      case 1:
        return '${n}st';
      case 2:
        return '${n}nd';
      case 3:
        return '${n}rd';
      default:
        return '${n}th';
    }
  }

  Widget _badge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withOpacity(0.18),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.bold,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  Widget _sectionTitle(String text, {DateTime? stamp}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: _teal,
                letterSpacing: 1.1,
              ),
            ),
          ),
          if (stamp != null)
            Text(
              _stamp(stamp),
              style: TextStyle(fontSize: 11, color: mutedText(context)),
            ),
        ],
      ),
    );
  }

  Widget _card({
    required String title,
    Widget? badge,
    required Widget child,
  }) {
    return Card(
      color: cardBg(context),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.bold),
                  ),
                ),
                if (badge != null) badge,
              ],
            ),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }

  Widget _empty(IconData icon, String text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: mutedText(context)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 12, height: 1.35, color: mutedText(context)),
          ),
        ),
      ],
    );
  }

  Widget _spinnerRow(String text) {
    return Row(
      children: [
        const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2, color: _teal),
        ),
        const SizedBox(width: 10),
        Text(text, style: const TextStyle(fontSize: 12)),
      ],
    );
  }

  Widget _kv(String k, String v, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 4,
            child: Text(k, style: TextStyle(fontSize: 12, color: mutedText(context))),
          ),
          Expanded(
            flex: 6,
            child: Text(
              v,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: valueColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _bullet(String text, {Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5, right: 8),
            child: Icon(Icons.circle, size: 6, color: color ?? _teal),
          ),
          Expanded(
            child: Text(text, style: const TextStyle(fontSize: 12.5, height: 1.35)),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- header
  Widget _headerCard() {
    String status;
    Color color;
    if (_s.finished) {
      status = 'FULL TIME${_s.score.isNotEmpty ? '  ${_s.score}' : ''}';
      color = Colors.blueGrey;
    } else if (_s.live) {
      status = 'LIVE';
      color = Colors.red;
    } else {
      status = 'UPCOMING';
      color = _teal;
    }
    final cd = _countdown();
    return Card(
      color: cardBg(context),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_s.home} vs ${_s.away}',
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
                _badge(status, color),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              [
                if (_s.league.isNotEmpty) _s.league,
                if (_s.kickoffLabel.isNotEmpty) _s.kickoffLabel,
                if (cd.isNotEmpty) cd,
              ].join('  |  '),
              style: TextStyle(fontSize: 12, color: mutedText(context)),
            ),
          ],
        ),
      ),
    );
  }

  // ----------------------------------------------------------- pre-match
  MatchIntel? get _intel => _result?.intel;

  /// Text with **bold** parts, as the scout report writes its key facts.
  Widget _rich(String text, {double size = 12.5}) {
    final parts = text.split('**');
    return Text.rich(
      TextSpan(
        style: TextStyle(
          fontSize: size,
          height: 1.4,
          color: Theme.of(context).textTheme.bodyMedium?.color,
        ),
        children: [
          for (var i = 0; i < parts.length; i++)
            TextSpan(
              text: parts[i],
              style: i.isOdd ? const TextStyle(fontWeight: FontWeight.bold) : null,
            ),
        ],
      ),
    );
  }

  Widget _sourceChips(List<IntelSource> sources) {
    final hosts = <String>[];
    for (final s in sources) {
      final h = Uri.tryParse(s.url)?.host.replaceFirst('www.', '') ?? '';
      if (h.isNotEmpty && !hosts.contains(h)) hosts.add(h);
    }
    if (hosts.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final h in hosts.take(8))
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: mutedText(context).withOpacity(0.12),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(h, style: TextStyle(fontSize: 10.5, color: mutedText(context))),
          ),
      ],
    );
  }

  /// Shows the server's own reason when intel could not be fetched, so the
  /// cause (for example a suspended data-provider account) is visible here.
  Widget _providerBanner() {
    final intel = _intel;
    if (intel == null || intel.status == 'ok') return const SizedBox.shrink();
    final String msg =
        intel.message.isNotEmpty ? intel.message : (_result?.error ?? '');
    if (msg.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.red.withOpacity(0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.red.shade400),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 18, color: Colors.red.shade400),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Intel server: $msg',
              style: const TextStyle(fontSize: 12, height: 1.35),
            ),
          ),
        ],
      ),
    );
  }

  Widget _scoutCard() {
    final intel = _intel;
    final sc = intel?.scout;
    Widget body;
    Widget? badge;

    if (_loading && intel == null) {
      body = _spinnerRow('Preparing the scout report...');
    } else if (sc == null) {
      body = _empty(Icons.cloud_off, _result?.error ?? 'The scout report could not be loaded.');
    } else if (sc.status == 'pending') {
      body = _spinnerRow('Scouts are researching this match. This takes about a minute...');
      badge = _badge('WORKING', Colors.orange);
    } else if (sc.status == 'not_configured') {
      body = _empty(Icons.settings_outlined,
          'Scout reports are switched off on the server (it needs an AI key).');
    } else if (sc.status != 'ok' || (sc.sections.isEmpty && sc.table.isEmpty)) {
      body = _empty(Icons.search_off,
          'No scout report yet. Reports are prepared within 3 days of kickoff.');
    } else {
      badge = _badge('AI SCOUT', _teal);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (sc.table.isNotEmpty)
            Table(
              columnWidths: const {
                0: FlexColumnWidth(2.2),
                1: FlexColumnWidth(3),
                2: FlexColumnWidth(3),
              },
              children: [
                TableRow(children: [
                  const SizedBox.shrink(),
                  _cell(_s.home, bold: true),
                  _cell(_s.away, bold: true),
                ]),
                for (final r in sc.table)
                  TableRow(children: [
                    _cell(r.label, muted: true),
                    _cell(r.home),
                    _cell(r.away),
                  ]),
              ],
            ),
          for (final sec in sc.sections) ...[
            const SizedBox(height: 14),
            Text(
              sec.title,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: _teal),
            ),
            const SizedBox(height: 4),
            for (final b in sec.bullets)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 6, right: 8),
                      child: Icon(Icons.circle, size: 6, color: _teal),
                    ),
                    Expanded(
                      child: _rich(b.label.isNotEmpty ? '**${b.label}:** ${b.text}' : b.text),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 10),
          _sourceChips(sc.sources),
          const SizedBox(height: 6),
          Text(
            'Written automatically from web reports. It can be incomplete or wrong, so check the sources.',
            style: TextStyle(fontSize: 10.5, color: mutedText(context)),
          ),
        ],
      );
    }
    return _card(
      title: 'Scout report',
      badge: badge,
      child: _withLink(body, 'scout'),
    );
  }

  Widget _cell(String text, {bool bold = false, bool muted = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: bold ? FontWeight.bold : FontWeight.normal,
          color: muted ? mutedText(context) : null,
        ),
      ),
    );
  }
  Widget _lineupsCard() {
    final intel = _intel;
    final lu = intel?.lineups;
    String badgeText = 'NOT AVAILABLE';
    Color badgeColor = Colors.grey;
    if (lu != null && lu.status == 'confirmed') {
      badgeText = 'CONFIRMED';
      badgeColor = _green;
    } else if (lu != null && lu.status == 'pending') {
      badgeText = 'PENDING';
      badgeColor = Colors.orange;
    }

    Widget body;
    if (_loading && intel == null) {
      body = _spinnerRow('Looking for team sheets...');
    } else if (intel == null || intel.status != 'ok') {
      body = _empty(
        Icons.cloud_off,
        intel?.status == 'unmatched'
            ? 'This match was not found at the lineup provider.'
            : ((intel != null && intel.message.isNotEmpty)
                ? 'Lineup provider problem: ${intel.message}'
                : (_result?.error ?? 'Lineups could not be loaded.')),
      );
    } else if (lu == null || lu.status == 'pending') {
      final cd = _countdown();
      body = _empty(
        Icons.schedule,
        'Team sheets are not out yet. They usually appear 60 to 90 minutes '
        'before kickoff.${cd.isNotEmpty ? ' $cd.' : ''}',
      );
    } else if (lu.status != 'confirmed' ||
        !(lu.home?.hasXI ?? false) && !(lu.away?.hasXI ?? false)) {
      body = _empty(Icons.info_outline, 'No lineup data for this match.');
    } else {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final a in lu.alerts)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.amber.withOpacity(0.15),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.amber.shade700),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.warning_amber_rounded,
                      size: 16, color: Colors.amber.shade700),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(a, style: const TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _xiColumn(_s.home, lu.home)),
              const SizedBox(width: 12),
              Expanded(child: _xiColumn(_s.away, lu.away)),
            ],
          ),
        ],
      );
    }

    return _card(
      title: 'Confirmed lineups',
      badge: _badge(badgeText, badgeColor),
      child: _withLink(body, 'lineups'),
    );
  }

  Widget _xiColumn(String team, TeamLineup? l) {
    if (l == null || !l.hasXI) {
      return _empty(Icons.schedule, '$team: not announced');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(team,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
        Text(
          [
            if (l.formation.isNotEmpty) l.formation,
            if (l.coach.isNotEmpty) l.coach,
          ].join('  |  '),
          style: TextStyle(fontSize: 11, color: mutedText(context)),
        ),
        const SizedBox(height: 4),
        for (final p in l.startXI)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 1),
            child: Text(
              '${p.number ?? ''}${p.number != null ? '  ' : ''}${p.name}'
              '${p.pos.isNotEmpty ? '  (${p.pos})' : ''}',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        if (l.bench.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            'Bench: ${l.bench.map((p) => p.name).join(', ')}',
            style: TextStyle(fontSize: 11, color: mutedText(context)),
          ),
        ],
      ],
    );
  }

  Widget _injuriesCard() {
    final intel = _intel;
    final inj = intel?.injuries;

    Widget body;
    Widget? badge;
    if (_loading && intel == null) {
      body = _spinnerRow('Checking injuries and suspensions...');
    } else if (intel == null || intel.status != 'ok' || inj == null ||
        inj.status != 'ok') {
      body = _empty(
        Icons.cloud_off,
        'No injury or suspension data for this match.',
      );
    } else if (inj.home.isEmpty && inj.away.isEmpty) {
      body = _empty(Icons.check_circle_outline,
          'No injuries or suspensions reported.');
      badge = _badge('ALL CLEAR', _green);
    } else {
      final starters = [...inj.home, ...inj.away]
          .where((p) => p.role == 'starter' && p.status != 'doubt')
          .length;
      badge = _badge(
        starters > 0 ? '$starters KEY STARTER${starters == 1 ? '' : 'S'}' : 'REPORTED',
        starters > 0 ? Colors.red : Colors.orange,
      );
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _injuryTeam(_s.home, inj.home),
          const SizedBox(height: 8),
          _injuryTeam(_s.away, inj.away),
        ],
      );
    }

    return _card(
      title: 'Injuries & suspensions',
      badge: badge,
      child: _withLink(body, 'injuries'),
    );
  }

  Widget _injuryTeam(String team, List<InjuryItem> list) {
    final sorted = [...list]..sort((a, b) {
        int rank(InjuryItem p) => p.role == 'starter' ? 0 : (p.role == 'unknown' ? 1 : 2);
        return rank(a).compareTo(rank(b));
      });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(team,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
        if (sorted.isEmpty)
          Text('None reported',
              style: TextStyle(fontSize: 12, color: mutedText(context))),
        for (final p in sorted)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                _badge(
                  p.status == 'suspended'
                      ? 'BAN'
                      : (p.status == 'doubt' ? 'DOUBT' : 'OUT'),
                  p.status == 'suspended'
                      ? Colors.purple
                      : (p.status == 'doubt' ? Colors.orange : Colors.red),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${p.name}${p.pos.isNotEmpty ? ' (${p.pos})' : ''}'
                    '${p.reason.isNotEmpty ? ' - ${p.reason}' : ''}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight:
                          p.role == 'starter' ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                ),
                if (p.role != 'unknown')
                  Text(
                    p.role == 'starter' ? 'Starter' : 'Rotation',
                    style: TextStyle(fontSize: 10, color: mutedText(context)),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _briefingsCard() {
    final intel = _intel;
    final b = intel?.briefings;
    Widget body;
    Widget? badge;

    if (_loading && intel == null) {
      body = _spinnerRow('Looking for manager comments...');
    } else if (b == null || intel?.status != 'ok') {
      body = _empty(Icons.cloud_off, 'Manager briefings could not be loaded.');
    } else if (b.status == 'pending') {
      body = _spinnerRow('Gathering what the managers said...');
      badge = _badge('WORKING', Colors.orange);
    } else if (b.status == 'not_configured') {
      body = _empty(Icons.settings_outlined,
          'Manager briefings are switched off on the server (it needs an AI key).');
    } else if (b.status != 'ok' || (b.home.isEmpty && b.away.isEmpty)) {
      body = _empty(Icons.mic_none,
          'Nothing found yet. Press-conference comments usually appear 1 to 2 days before kickoff.');
    } else {
      badge = _badge('AI SUMMARY', _teal);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (b.home.isNotEmpty) ...[
            Text(_s.home,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
            for (final x in b.home.take(4)) _bullet(x),
            const SizedBox(height: 6),
          ],
          if (b.away.isNotEmpty) ...[
            Text(_s.away,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
            for (final x in b.away.take(4)) _bullet(x),
          ],
          const SizedBox(height: 6),
          Text(
            'Summarised automatically from web reports. It can be incomplete or wrong, so check the sources.',
            style: TextStyle(fontSize: 10.5, color: mutedText(context)),
          ),
          for (final src in b.sources.take(4))
            Text(
              '${src.title.isNotEmpty ? src.title : 'Source'}: ${src.url}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: mutedText(context)),
            ),
        ],
      );
    }
    return _card(
      title: 'Manager briefings',
      badge: badge,
      child: _withLink(body, 'briefings'),
    );
  }

  Widget _logisticsCard() {
    final intel = _intel;
    final lg = intel?.logistics;

    Widget body;
    if (_loading && intel == null) {
      body = _spinnerRow('Working out travel and schedule...');
    } else if (intel == null || intel.status != 'ok' || lg == null ||
        lg.status != 'ok') {
      body = _empty(Icons.cloud_off,
          'No travel or schedule data for this match.');
    } else {
      String rest(TeamLogistics t) => t.restDays == null
          ? 'n/a'
          : '${t.restDays} days'
              '${t.matchesLast14 != null ? ' | ${t.matchesLast14} matches in 14 days' : ''}';
      final w = lg.weather;
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _kv('${_s.home} rest', rest(lg.home)),
          _kv('${_s.away} rest', rest(lg.away)),
          if (lg.away.travelKm != null)
            _kv(
              '${_s.away} travel',
              '~${lg.away.travelKm!.round()} km'
              '${lg.away.fromCity.isNotEmpty ? ' from ${lg.away.fromCity}' : ''}'
              '${lg.away.crossBorder ? ' (cross-border)' : ''}',
            ),
          if (lg.venueName.isNotEmpty)
            _kv(
              'Venue',
              '${lg.venueName}${lg.venueCity.isNotEmpty ? ', ${lg.venueCity}' : ''}'
              '${lg.surface.isNotEmpty ? ' | ${lg.surface}' : ''}'
              '${lg.capacity != null ? ' | ${lg.capacity} seats' : ''}',
            ),
          if (w != null && w.summary.isNotEmpty)
            _kv('Kickoff weather', w.summary),
          if (lg.notes.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final n in lg.notes)
              _bullet(n, color: Colors.amber.shade700),
          ],
        ],
      );
    }
    return _card(title: 'Travel & schedule', child: body);
  }
    // ------------------------------------------------------------ half-time & correct score
  Widget _halfTimeCard() {
    final FixtureModel? f = _s.fixture;
    if (f == null) return const SizedBox.shrink();
    if (f.halfTimeCorrectScores.isEmpty && f.htft.isEmpty) {
      return const SizedBox.shrink();
    }

    const Map<String, String> htftLabels = {
      'HH': 'Home / Home',
      'HD': 'Home / Draw',
      'HA': 'Home / Away',
      'DH': 'Draw / Home',
      'DD': 'Draw / Draw',
      'DA': 'Draw / Away',
      'AH': 'Away / Home',
      'AD': 'Away / Draw',
      'AA': 'Away / Away',
    };

    String pct(double v) => '${v.toStringAsFixed(1)}%';

    Widget line(String label, String value) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 3),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Text(label,
                  style: TextStyle(fontSize: 12, color: mutedText(context))),
            ),
            Text(value,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
          ],
        ),
      );
    }

    Widget heading(String text) {
      return Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 4),
        child: Text(text,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
      );
    }

    final List<MapEntry<String, double>> htftTop = f.htft.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final Map<String, double> ht = f.halfTime1x2;

    return _card(
      title: 'Half-time & correct score',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (ht.isNotEmpty) ...[
            heading('Half-time result'),
            line(f.homeTeam, pct(ht['home'] ?? 0)),
            line('Draw', pct(ht['draw'] ?? 0)),
            line(f.awayTeam, pct(ht['away'] ?? 0)),
          ],
          if (f.halfTimeCorrectScores.isNotEmpty) ...[
            heading('Most likely half-time scores'),
            for (final s in f.halfTimeCorrectScores) line(s.score, pct(s.prob)),
          ],
          if (f.fullTimeCorrectScores.isNotEmpty) ...[
            heading('Most likely full-time scores'),
            for (final s in f.fullTimeCorrectScores) line(s.score, pct(s.prob)),
          ],
          if (htftTop.isNotEmpty) ...[
            heading('Half-time / full-time'),
            for (final e in htftTop.take(3))
              line(htftLabels[e.key] ?? e.key, pct(e.value)),
          ],
          const SizedBox(height: 6),
          Text(
            f.htftSample > 0
                ? 'Half-time / full-time figures are measured from ${f.htftSample} finished matches in this league.'
                : 'Half-time / full-time figures: no finished matches measured for this league yet.',
            style: TextStyle(fontSize: 11, color: mutedText(context)),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ sources
  Widget _sourcesCard() {
    final String code = _s.fixture?.competitionCode ?? '';
    return FutureBuilder<SourceLinks?>(
      future: _links,
      builder: (context, snap) {
        final SourceLinks? links = snap.data;
        final List<Widget> rows = [];

        if (snap.connectionState == ConnectionState.waiting) {
          rows.add(Text(
            'Loading links...',
            style: TextStyle(fontSize: 13, color: mutedText(context)),
          ));
        } else if (links == null) {
          rows.add(Text(
            'No links for this competition yet.',
            style: TextStyle(fontSize: 13, color: mutedText(context)),
          ));
        } else {
          if (links.tableUrl != null) {
            rows.add(_linkTile(
              context,
              '${links.leagueName ?? 'League'} table',
              links.tableUrl!,
            ));
          }
          rows.add(_clubTile(context, _s.home, code, links));
          rows.add(_clubTile(context, _s.away, code, links));
        }

        return _card(
          title: 'Sources',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: rows,
          ),
        );
      },
    );
  }

  /// A club's official site when one is found, otherwise a team-news search.
  Widget _clubTile(
    BuildContext context,
    String team,
    String code,
    SourceLinks links,
  ) {
    return FutureBuilder<String?>(
      future: loadClubSite(team, code),
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(
              'Checking $team site...',
              style: TextStyle(fontSize: 13, color: mutedText(context)),
            ),
          );
        }
        final String? site = snap.data;
        if (site != null) {
          return _linkTile(context, '$team official site', site);
        }
        return _linkTile(context, 'Team news: $team', teamNewsUrl(links, team));
      },
    );
  }

  /// A section's own link, shown inside its card once a URL is set.
  Widget _sectionLink(String key) {
    return FutureBuilder<SourceLinks?>(
      future: _links,
      builder: (context, snap) {
        final SectionLink? link = snap.data?.section(key);
        if (link == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 8),
          child: _linkTile(context, link.name, link.url),
        );
      },
    );
  }

  Widget _withLink(Widget body, String key) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [body, _sectionLink(key)],
    );
  }

  Widget _linkTile(BuildContext context, String label, String url) {
    return InkWell(
      onTap: () => openSourceLink(context, url),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            const Icon(Icons.open_in_new, size: 16, color: Colors.blue),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                style: const TextStyle(
                  fontSize: 13,
                  color: Colors.blue,
                  decoration: TextDecoration.underline,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ prediction
  Widget _predictionCard() {
    final e = _entry;
    final f = _s.fixture;
    final probs = InsightEngine._probsOf(f, e);

    String tip = e?.tip ?? '';
    int? conf = e?.tipProb;
    final bool saved = e != null && tip.isNotEmpty;
    if (!saved && f != null) {
      tip = f.topTip;
      conf = f.tipProbInt;
    }

    if (tip.isEmpty) {
      return _card(
        title: 'Prediction snapshot',
        child: _empty(
          Icons.analytics_outlined,
          'No prediction was saved for this match, and the model has no clear '
          'tip for it yet.',
        ),
      );
    }

    final lowerTip = tip.toLowerCase();
    final bool homeWin = lowerTip.contains('win') &&
        lowerTip.contains(_s.home.toLowerCase());
    final double? bookOdds =
        (f != null && f.odds > 1.0 && homeWin) ? f.odds : null;
    final double? modelOdds = (conf != null && conf > 0) ? 100 / conf : null;

    final positions = widget.tablePositions ?? SuggestedSlipStore.tablePositions;
    final hp = positions?[_s.home.trim().toLowerCase()];
    final ap = positions?[_s.away.trim().toLowerCase()];

    String badgeText = 'PENDING';
    Color badgeColor = Colors.orange;
    if (e != null && e.settled) {
      badgeText = e.isVoid ? 'VOID' : (e.won == true ? 'WON' : 'LOST');
      badgeColor = e.isVoid ? Colors.grey : (e.won == true ? _green : Colors.red);
    }

    return _card(
      title: 'Prediction snapshot',
      badge: _badge(badgeText, badgeColor),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _kv('Selection', tip),
          _kv('Confidence', conf != null ? '$conf%' : 'not recorded'),
          _kv(
            'Model odds',
            modelOdds != null ? '${modelOdds.toStringAsFixed(2)} (100 / confidence)' : 'n/a',
          ),
          _kv(
            'Bookmaker odds',
            bookOdds != null
                ? bookOdds.toStringAsFixed(2)
                : 'n/a (only home-win prices are tracked)',
          ),
          if (bookOdds != null && conf != null)
            _kv(
              'Model vs bookmaker',
              '${(conf - 100 / bookOdds) >= 0 ? '+' : ''}${(conf - 100 / bookOdds).toStringAsFixed(1)} pts',
              valueColor: (conf - 100 / bookOdds) >= 0 ? _green : Colors.red,
            ),
          if (probs.home != null && probs.draw != null && probs.away != null)
            _kv(
              'Home / Draw / Away',
              '${probs.home!.round()}% / ${probs.draw!.round()}% / ${probs.away!.round()}%',
            ),
          if (f != null && f.homeForm.isNotEmpty)
            _kv('${_s.home} form', f.homeForm.join(' ')),
          if (f != null && f.awayForm.isNotEmpty)
            _kv('${_s.away} form', f.awayForm.join(' ')),
          InkWell(
            onTap: () => _openStandings(context),
            child: Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Table',
                    style: TextStyle(fontSize: 12, color: mutedText(context)),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        (hp != null || ap != null)
                            ? '${_s.home} ${hp != null ? _ordinal(hp) : 'n/a'} | ${_s.away} ${ap != null ? _ordinal(ap) : 'n/a'}'
                            : 'Check table',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Colors.blue,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                      const Icon(Icons.chevron_right, size: 16, color: Colors.blue),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (saved && f != null && !_s.finished && f.topTip.isNotEmpty &&
              f.topTip != tip)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'The model now leans to "${f.topTip}"${f.tipProbInt != null ? ' (${f.tipProbInt}%)' : ''}. Your saved tip is unchanged.',
                style: TextStyle(fontSize: 11.5, color: Colors.amber.shade700),
              ),
            ),
          if (e != null && e.detail.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Saved when the tip was made:',
              style: TextStyle(fontSize: 11, color: mutedText(context)),
            ),
            Text(e.detail, style: const TextStyle(fontSize: 11.5, height: 1.35)),
          ],
        ],
      ),
    );
  }

  // ------------------------------------------------------------ post-match
  Widget _recapCard() {
    if (!_s.finished) {
      return _card(
        title: 'What happened',
        child: _empty(
          Icons.hourglass_bottom,
          'The recap appears after full time and compares the result with the '
          'pre-match prediction and team news.',
        ),
      );
    }
    final lines = InsightEngine.recap(
      home: _s.home,
      away: _s.away,
      score: _s.score,
      entry: _entry,
      fixture: _s.fixture,
      preIntel: _pre[_s.key] ?? _intel,
    );
    if (lines.isEmpty) {
      return _card(
        title: 'What happened',
        child: _empty(Icons.info_outline, 'The final score is not available yet.'),
      );
    }
    return _card(
      title: 'What happened',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [for (final l in lines) _bullet(l)],
      ),
    );
  }

  Widget _planCard() {
    final settled = _all.where((e) => e.settled && !e.isVoid).length;
    if (settled == 0) {
      return _card(
        title: 'How it plans to overcome it',
        child: _empty(
          Icons.build_circle_outlined,
          'Not enough settled tips to build a plan yet. It starts once tips '
          'have results.',
        ),
      );
    }
    final items = InsightEngine.plan(entries: _all, preIntel: _pre, focus: _entry);
    return _card(
      title: 'How it plans to overcome it',
      badge: _badge('$settled TIPS', _teal),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final it in items)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        it.important ? Icons.flag : Icons.info_outline,
                        size: 15,
                        color: it.important ? Colors.red : _teal,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          it.title,
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(it.action,
                      style: const TextStyle(fontSize: 12.5, height: 1.35)),
                  const SizedBox(height: 2),
                  Text(
                    'Evidence: ${it.evidence}',
                    style: TextStyle(fontSize: 11, color: mutedText(context)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
   // ----------------------------------------------------------------- build
  @override
  Widget build(BuildContext context) {
    final e = _entry;
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Match Insights',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        actions: [
          if (widget.onOpenClassic != null || e != null)
            IconButton(
              tooltip: 'Classic insights',
              icon: const Icon(Icons.insights),
              onPressed: () {
                if (widget.onOpenClassic != null) {
                  widget.onOpenClassic!();
                } else if (e != null) {
                  PredictionInsightHelper.show(
                    context,
                    '${e.home} vs ${e.away}',
                    e.tip,
                    e.tipProb,
                    league: e.league,
                    kickoff: e.kickoff,
                    status: e.statusText,
                    score: e.score,
                    detail: e.detail,
                  );
                }
              },
            ),
          IconButton(
            tooltip: 'Refresh intel',
            icon: const Icon(Icons.refresh),
            onPressed: _loading
                ? null
                : () {
                    _polls = 0;
                    _loadIntel(force: true);
                  },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          _headerCard(),
          _providerBanner(),
          _sectionTitle('PRE-MATCH INTEL', stamp: _intel?.generatedAt),
          _scoutCard(),
          _lineupsCard(),
          _injuriesCard(),
          _briefingsCard(),
          _sourcesCard(),
          _logisticsCard(),
          _halfTimeCard(),
          _sectionTitle('PREDICTION BREAKDOWN'),
          _predictionCard(),
          _sectionTitle('POST-MATCH RECAP & PLAN'),
          _recapCard(),
          _planCard(),
          if (widget.onOpenClassic != null || e != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Center(
                child: TextButton.icon(
                  icon: const Icon(Icons.insights, size: 18),
                  label: const Text('Classic insights'),
                  onPressed: () {
                    if (widget.onOpenClassic != null) {
                      widget.onOpenClassic!();
                    } else if (e != null) {
                      PredictionInsightHelper.show(
                        context,
                        '${e.home} vs ${e.away}',
                        e.tip,
                        e.tipProb,
                        league: e.league,
                        kickoff: e.kickoff,
                        status: e.statusText,
                        score: e.score,
                        detail: e.detail,
                      );
                    }
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }
}
