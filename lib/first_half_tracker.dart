import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixture_model.dart';
import 'suggested_slip_store.dart' show WriteQueue;

/// One tracked prediction. Nothing here is staked.
class FirstHalfPick {
  final String id; // fixtureKey|market, plus |selection when there is one
  final String fixtureKey;
  final String market;
  final String selection; // e.g. "HH", "1-0", "H". Empty for simple markets.
  final String match;
  final double prob; // model probability, in percent
  final DateTime recordedAt;
  final bool? won; // null until the result is known

  const FirstHalfPick({
    required this.id,
    required this.fixtureKey,
    required this.market,
    this.selection = '',
    required this.match,
    required this.prob,
    required this.recordedAt,
    required this.won,
  });

  FirstHalfPick withResult(bool result) => FirstHalfPick(
        id: id,
        fixtureKey: fixtureKey,
        market: market,
        selection: selection,
        match: match,
        prob: prob,
        recordedAt: recordedAt,
        won: result,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'fixtureKey': fixtureKey,
        'market': market,
        'selection': selection,
        'match': match,
        'prob': prob,
        'recordedAt': recordedAt.toIso8601String(),
        'won': won,
      };

  factory FirstHalfPick.fromJson(Map<String, dynamic> j) => FirstHalfPick(
        id: j['id']?.toString() ?? '',
        fixtureKey: j['fixtureKey']?.toString() ?? '',
        market: j['market']?.toString() ?? '',
        selection: j['selection']?.toString() ?? '',
        match: j['match']?.toString() ?? '',
        prob: (j['prob'] as num?)?.toDouble() ?? 0,
        recordedAt: DateTime.tryParse(j['recordedAt']?.toString() ?? '') ??
            DateTime.now(),
        won: j['won'] is bool ? j['won'] as bool : null,
      );
}

/// A prediction the model made for one match, before it is recorded.
class _Candidate {
  final String market;
  final String selection;
  final double prob;

  const _Candidate(this.market, this.selection, this.prob);
}

/// Every prediction the app makes for a match that the tracker follows.
List<_Candidate> _candidatesFor(FixtureModel f) {
  final out = <_Candidate>[];
  void add(String market, String selection, double? prob) {
    if (prob != null) out.add(_Candidate(market, selection, prob));
  }

  add('1H Over 0.5', '', f.firstHalfOver05Prob);
  add('1H Over 1.5', '', f.firstHalfOver15Prob);
  add('1H BTTS', '', f.firstHalfBttsProb);

  final ht = f.halfTime1x2;
  if (ht.isNotEmpty) {
    add('HT result', 'H', ht['home']);
    add('HT result', 'D', ht['draw']);
    add('HT result', 'A', ht['away']);
  }
  for (final e in f.htft.entries) {
    add('HT/FT', e.key, e.value);
  }
  for (final s in f.halfTimeCorrectScores) {
    add('HT score', s.score, s.prob);
  }
  for (final s in f.fullTimeCorrectScores) {
    add('FT score', s.score, s.prob);
  }
  return out;
}

String _outcome(int a, int b) => a > b ? 'H' : (a == b ? 'D' : 'A');

/// Whether a tracked prediction came true, given the half-time and final scores.
bool _resolve(String market, String selection, (int, int) ht, (int, int) ft) {
  switch (market) {
    case '1H Over 0.5':
      return ht.$1 + ht.$2 >= 1;
    case '1H Over 1.5':
      return ht.$1 + ht.$2 >= 2;
    case '1H BTTS':
      return ht.$1 >= 1 && ht.$2 >= 1;
    case 'HT result':
      return _outcome(ht.$1, ht.$2) == selection;
    case 'HT/FT':
      return selection.length == 2 &&
          _outcome(ht.$1, ht.$2) == selection[0] &&
          _outcome(ft.$1, ft.$2) == selection[1];
    case 'HT score':
      return selection == '${ht.$1}-${ht.$2}';
    case 'FT score':
      return selection == '${ft.$1}-${ft.$2}';
  }
  return false;
}

/// The final score from the fixture, or null if the match has not finished.
(int, int)? _finalScore(FixtureModel f) {
  final parts = f.actualScore.split('-');
  if (parts.length != 2) return null;
  final int? h = int.tryParse(parts[0].trim());
  final int? a = int.tryParse(parts[1].trim());
  if (h == null || a == null) return null;
  return (h, a);
}

String _pickId(String key, String market, String selection) =>
    selection.isEmpty ? '$key|$market' : '$key|$market|$selection';

class FirstHalfTracker {
  static const String _key = 'first_half_picks_v1';
  static const int _maxKept = 20000;
  static final WriteQueue _queue = WriteQueue();

  static Future<List<FirstHalfPick>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return [
        for (final e in decoded)
          if (e is Map) FirstHalfPick.fromJson(Map<String, dynamic>.from(e)),
      ];
    } catch (e) {
      debugPrint('Could not load tracked predictions: $e');
      return [];
    }
  }

  static Future<void> _save(List<FirstHalfPick> picks) async {
    final prefs = await SharedPreferences.getInstance();
    final kept = picks.length > _maxKept
        ? picks.sublist(picks.length - _maxKept)
        : picks;
    await prefs.setString(
      _key,
      jsonEncode([for (final p in kept) p.toJson()]),
    );
  }

  /// Called whenever fixtures load. Records each upcoming match's predictions
  /// once, before kickoff, then settles any finished match.
  static Future<void> update(List<FixtureModel> fixtures) {
    return _queue.run(() async {
      try {
        final picks = await load();
        final now = DateTime.now();
        final known = {for (final p in picks) p.id};

        for (final f in fixtures) {
          final String? key = f.key;
          if (key == null || f.effectiveIsFinished) continue;
          final DateTime? kickoff = f.kickoff;
          if (kickoff == null || !kickoff.isAfter(now)) continue;

          for (final c in _candidatesFor(f)) {
            final String id = _pickId(key, c.market, c.selection);
            if (known.contains(id)) continue;
            picks.add(FirstHalfPick(
              id: id,
              fixtureKey: key,
              market: c.market,
              selection: c.selection,
              match: '${f.homeTeam} vs ${f.awayTeam}',
              prob: c.prob,
              recordedAt: now,
              won: null,
            ));
            known.add(id);
          }
        }

        final byKey = {
          for (final f in fixtures)
            if (f.key != null) f.key!: f,
        };
        for (var i = 0; i < picks.length; i++) {
          final p = picks[i];
          if (p.won != null) continue;
          final FixtureModel? f = byKey[p.fixtureKey];
          if (f == null || !f.effectiveIsFinished) continue;
          final (int, int)? ht = f.halfTimeGoals;
          final (int, int)? ft = _finalScore(f);
          if (ht == null || ft == null) continue;
          picks[i] = p.withResult(_resolve(p.market, p.selection, ht, ft));
        }

        await _save(picks);
      } catch (e) {
        debugPrint('Tracker update failed: $e');
      }
    });
  }
}

/// Hit rate per market, and the model's average stated probability for it.
class FirstHalfSummary {
  final String market;
  final int settled;
  final int wins;
  final double avgProb;

  const FirstHalfSummary(this.market, this.settled, this.wins, this.avgProb);

  double get hitRate => settled == 0 ? 0 : wins / settled * 100;
}

const List<String> _trackedMarkets = [
  '1H Over 0.5',
  '1H Over 1.5',
  '1H BTTS',
  'HT result',
  'HT/FT',
  'HT score',
  'FT score',
];

List<FirstHalfSummary> summarise(List<FirstHalfPick> picks) {
  final out = <FirstHalfSummary>[];
  for (final name in _trackedMarkets) {
    final mine = picks.where((p) => p.market == name).toList();
    final settled = mine.where((p) => p.won != null).toList();
    final wins = settled.where((p) => p.won == true).length;
    final avg = mine.isEmpty
        ? 0.0
        : mine.map((p) => p.prob).reduce((a, b) => a + b) / mine.length;
    out.add(FirstHalfSummary(name, settled.length, wins, avg));
  }
  return out;
}

/// The tracked markets, grouped into folders on the card.
const Map<String, List<String>> _marketGroups = {
  'First half': ['1H Over 0.5', '1H Over 1.5', '1H BTTS'],
  'Half-time': ['HT result', 'HT/FT', 'HT score'],
  'Full time': ['FT score'],
};

/// The prediction in words, e.g. "Draw leading at half-time".
String _selectionText(FirstHalfPick p) {
  final sel = p.selection;
  if (sel.isEmpty) return p.market;
  final teams = p.match.split(' vs ');
  final home = teams.isNotEmpty ? teams.first : 'Home';
  final away = teams.length > 1 ? teams[1] : 'Away';
  String side(String c) => c == 'H' ? home : (c == 'A' ? away : 'Draw');
  switch (p.market) {
    case 'HT result':
      return sel == 'D' ? 'Draw at half-time' : '${side(sel)} leading at half-time';
    case 'HT/FT':
      return 'Half-time ${side(sel[0])}, full-time ${side(sel[1])}';
    case 'HT score':
      return 'Half-time $sel';
    case 'FT score':
      return 'Full-time $sel';
  }
  return p.market;
}

/// The card for the Prolific list: folders of markets, each with a results
/// table. Tap a market to see its predictions.
class FirstHalfTrackerCard extends StatelessWidget {
  const FirstHalfTrackerCard({super.key});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<FirstHalfPick>>(
      future: FirstHalfTracker.load(),
      builder: (context, snap) {
        final picks = snap.data ?? const <FirstHalfPick>[];
        final byMarket = {for (final r in summarise(picks)) r.market: r};

        const headerStyle = TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.bold,
          color: Color(0xFF008080),
        );
        const cellStyle = TextStyle(fontSize: 13);

        Widget cell(String text,
            {TextStyle style = cellStyle, TextAlign align = TextAlign.left}) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
            child: Text(text, style: style, textAlign: align),
          );
        }

        Widget tap(Widget child, String market) {
          return InkWell(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => MarketPicksScreen(market: market, picks: picks),
            )),
            child: child,
          );
        }

        TableRow marketRow(String name) {
          final r = byMarket[name]!;
          final none = r.settled == 0;
          return TableRow(children: [
            tap(cell(name), name),
            tap(cell(none ? '–' : '${r.settled}', align: TextAlign.right), name),
            tap(cell(none ? '–' : '${r.wins}', align: TextAlign.right), name),
            tap(cell(none ? '–' : '${r.hitRate.toStringAsFixed(0)}%',
                align: TextAlign.right), name),
            tap(cell(r.avgProb == 0 ? '–' : '${r.avgProb.toStringAsFixed(0)}%',
                align: TextAlign.right), name),
          ]);
        }

        Widget groupTable(List<String> names) {
          return Table(
            columnWidths: const {
              0: FlexColumnWidth(2.4),
              1: FlexColumnWidth(1),
              2: FlexColumnWidth(1),
              3: FlexColumnWidth(1.2),
              4: FlexColumnWidth(1.3),
            },
            border: TableBorder(
              horizontalInside: BorderSide(color: Colors.grey.withOpacity(0.3)),
            ),
            children: [
              TableRow(children: [
                cell('Market', style: headerStyle),
                cell('Settled', style: headerStyle, align: TextAlign.right),
                cell('Wins', style: headerStyle, align: TextAlign.right),
                cell('Hit rate', style: headerStyle, align: TextAlign.right),
                cell('Model avg', style: headerStyle, align: TextAlign.right),
              ]),
              for (final name in names)
                if (byMarket[name] != null) marketRow(name),
            ],
          );
        }

        return Card(
          margin: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'PREDICTIONS TRACKER (no stakes)',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF008080),
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => FirstHalfTrackerScreen(picks: picks),
                        ),
                      ),
                      child: const Text('List'),
                    ),
                  ],
                ),
                for (final group in _marketGroups.entries)
                  ExpansionTile(
                    title: Text(
                      group.key,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(bottom: 8),
                    children: [groupTable(group.value)],
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Every prediction recorded for one market, with the teams and the result.
class MarketPicksScreen extends StatelessWidget {
  final String market;
  final List<FirstHalfPick> picks;

  const MarketPicksScreen({super.key, required this.market, required this.picks});

  @override
  Widget build(BuildContext context) {
    final mine = picks.where((p) => p.market == market).toList()
      ..sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    final settled = mine.where((p) => p.won != null).toList();
    final wins = settled.where((p) => p.won == true).length;
    final summary = settled.isEmpty
        ? '${mine.length} recorded, none settled yet'
        : '$wins of ${settled.length} hit '
            '(${(wins / settled.length * 100).toStringAsFixed(0)}%)';

    return Scaffold(
      appBar: AppBar(title: Text(market)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(summary,
                style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
          Expanded(
            child: mine.isEmpty
                ? const Center(child: Text('No predictions recorded for this market yet.'))
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    itemCount: mine.length,
                    itemBuilder: (context, i) {
                      final p = mine[i];
                      final String status = p.won == null
                          ? 'PENDING'
                          : (p.won! ? 'WON' : 'LOST');
                      final Color color = p.won == null
                          ? Colors.orange
                          : (p.won! ? Colors.green : Colors.red);
                      return ListTile(
                        dense: true,
                        title: Text(p.match),
                        subtitle: Text(
                          '${_selectionText(p)}  |  model '
                          '${p.prob.toStringAsFixed(1)}%  |  recorded '
                          '${p.recordedAt.day}/${p.recordedAt.month}',
                        ),
                        trailing: Text(
                          status,
                          style: TextStyle(color: color, fontWeight: FontWeight.bold),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// Every tracked prediction, newest first.
class FirstHalfTrackerScreen extends StatelessWidget {
  final List<FirstHalfPick> picks;

  const FirstHalfTrackerScreen({super.key, required this.picks});

  @override
  Widget build(BuildContext context) {
    final sorted = [...picks]
      ..sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    return Scaffold(
      appBar: AppBar(title: const Text('Predictions tracker')),
      body: sorted.isEmpty
          ? const Center(child: Text('No predictions tracked yet.'))
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: sorted.length,
              itemBuilder: (context, i) {
                final p = sorted[i];
                final String status = p.won == null
                    ? 'PENDING'
                    : (p.won! ? 'WON' : 'LOST');
                final Color color = p.won == null
                    ? Colors.orange
                    : (p.won! ? Colors.green : Colors.red);
                final String label = p.selection.isEmpty
                    ? p.market
                    : '${p.market} ${p.selection}';
                return ListTile(
                  dense: true,
                  title: Text('${p.match}  |  $label'),
                  subtitle: Text(
                    'Model ${p.prob.toStringAsFixed(1)}%  |  recorded '
                    '${p.recordedAt.day}/${p.recordedAt.month}',
                  ),
                  trailing: Text(
                    status,
                    style: TextStyle(color: color, fontWeight: FontWeight.bold),
                  ),
                );
              },
            ),
    );
  }
}
