import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixture_model.dart';
import 'suggested_slip_store.dart' show WriteQueue;

/// One tracked first-half prediction. Nothing here is staked.
class FirstHalfPick {
  final String id; // fixtureKey|market, one per match and market
  final String fixtureKey;
  final String market;
  final String match;
  final double prob; // model probability, in percent
  final DateTime recordedAt;
  final bool? won; // null until the half-time score is known

  const FirstHalfPick({
    required this.id,
    required this.fixtureKey,
    required this.market,
    required this.match,
    required this.prob,
    required this.recordedAt,
    required this.won,
  });

  FirstHalfPick withResult(bool result) => FirstHalfPick(
        id: id,
        fixtureKey: fixtureKey,
        market: market,
        match: match,
        prob: prob,
        recordedAt: recordedAt,
        won: result,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'fixtureKey': fixtureKey,
        'market': market,
        'match': match,
        'prob': prob,
        'recordedAt': recordedAt.toIso8601String(),
        'won': won,
      };

  factory FirstHalfPick.fromJson(Map<String, dynamic> j) => FirstHalfPick(
        id: j['id']?.toString() ?? '',
        fixtureKey: j['fixtureKey']?.toString() ?? '',
        market: j['market']?.toString() ?? '',
        match: j['match']?.toString() ?? '',
        prob: (j['prob'] as num?)?.toDouble() ?? 0,
        recordedAt: DateTime.tryParse(j['recordedAt']?.toString() ?? '') ??
            DateTime.now(),
        won: j['won'] is bool ? j['won'] as bool : null,
      );
}

/// The three first-half markets the app tracks.
class _Market {
  final String name;
  final double? Function(FixtureModel f) prob;
  final bool Function(int home, int away) won;

  const _Market(this.name, this.prob, this.won);
}

final List<_Market> _markets = [
  _Market('1H Over 0.5', (f) => f.firstHalfOver05Prob,
      (h, a) => h + a >= 1),
  _Market('1H Over 1.5', (f) => f.firstHalfOver15Prob,
      (h, a) => h + a >= 2),
  _Market('1H BTTS', (f) => f.firstHalfBttsProb,
      (h, a) => h >= 1 && a >= 1),
];

class FirstHalfTracker {
  static const String _key = 'first_half_picks_v1';
  static const int _maxKept = 3000;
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
      debugPrint('Could not load first-half picks: $e');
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

  /// Called whenever fixtures load. Records each upcoming match's first-half
  /// predictions once, before kickoff, then settles any finished match.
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

          for (final m in _markets) {
            final double? prob = m.prob(f);
            final String id = '$key|${m.name}';
            if (prob == null || known.contains(id)) continue;
            picks.add(FirstHalfPick(
              id: id,
              fixtureKey: key,
              market: m.name,
              match: '${f.homeTeam} vs ${f.awayTeam}',
              prob: prob,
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
          final (int, int)? ht = f?.halfTimeGoals;
          if (f == null || !f.effectiveIsFinished || ht == null) continue;
          final _Market market =
              _markets.firstWhere((x) => x.name == p.market);
          picks[i] = p.withResult(market.won(ht.$1, ht.$2));
        }

        await _save(picks);
      } catch (e) {
        debugPrint('First-half tracker update failed: $e');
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

List<FirstHalfSummary> summarise(List<FirstHalfPick> picks) {
  final out = <FirstHalfSummary>[];
  for (final m in _markets) {
    final mine = picks.where((p) => p.market == m.name).toList();
    final settled = mine.where((p) => p.won != null).toList();
    final wins = settled.where((p) => p.won == true).length;
    final avg = mine.isEmpty
        ? 0.0
        : mine.map((p) => p.prob).reduce((a, b) => a + b) / mine.length;
    out.add(FirstHalfSummary(m.name, settled.length, wins, avg));
  }
  return out;
}

/// A card for the Prolific list: hit rate by market, tap for the full list.
class FirstHalfTrackerCard extends StatelessWidget {
  const FirstHalfTrackerCard({super.key});

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<FirstHalfPick>>(
      future: FirstHalfTracker.load(),
      builder: (context, snap) {
        final picks = snap.data ?? const <FirstHalfPick>[];
        final rows = summarise(picks);
        return Card(
          margin: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: InkWell(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => FirstHalfTrackerScreen(picks: picks),
            )),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'FIRST-HALF TRACKER (no stakes)',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF008080),
                    ),
                  ),
                  const SizedBox(height: 8),
                  for (final r in rows)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        r.settled == 0
                            ? '${r.market}: waiting for results'
                            : '${r.market}: ${r.wins}/${r.settled} hit '
                                '(${r.hitRate.toStringAsFixed(0)}%), '
                                'model said ${r.avgProb.toStringAsFixed(0)}%',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Every tracked first-half prediction, newest first.
class FirstHalfTrackerScreen extends StatelessWidget {
  final List<FirstHalfPick> picks;

  const FirstHalfTrackerScreen({super.key, required this.picks});

  @override
  Widget build(BuildContext context) {
    final sorted = [...picks]
      ..sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    return Scaffold(
      appBar: AppBar(title: const Text('First-half tracker')),
      body: sorted.isEmpty
          ? const Center(child: Text('No first-half predictions tracked yet.'))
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
                return ListTile(
                  dense: true,
                  title: Text('${p.match}  |  ${p.market}'),
                  subtitle: Text(
                    'Model ${p.prob.toStringAsFixed(0)}%  |  recorded '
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
