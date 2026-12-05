import 'package:flutter/material.dart';

import 'fixture_model.dart';

const Color _h2hTeal = Color(0xFF008080);
const Color _winGreen = Color(0xFF3AA335);
const Color _lossRed = Color(0xFFC62828);

/// Head-to-head block for the Match Insights sheet.
/// Reads fixture.h2h: the previous meetings the server found in the season's
/// finished matches. Results are shown from the fixture's home team's side.
class H2HSection extends StatelessWidget {
  final FixtureModel fixture;

  const H2HSection({super.key, required this.fixture});

  /// Most recent meetings to show.
  static const int _maxRows = 5;

  /// Words that do not identify a club, so "Arsenal FC" matches "Arsenal".
  static const Set<String> _stopWords = {
    'fc', 'afc', 'cf', 'sc', 'ac', 'cd', 'ca', 'club', 'the',
  };

  /// Reads a score such as "2-1" into (home goals, away goals).
  (int, int)? _parse(String score) {
    final parts = score.replaceAll(RegExp(r'\s'), '').split('-');
    if (parts.length != 2) return null;
    final int? h = int.tryParse(parts[0]);
    final int? a = int.tryParse(parts[1]);
    if (h == null || a == null) return null;
    return (h, a);
  }

  /// Lower-case name with punctuation and club words removed.
  String _key(String name) {
    final String clean =
        name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    return clean
        .split(' ')
        .where((w) => w.isNotEmpty && !_stopWords.contains(w))
        .join(' ');
  }

  /// True when two names refer to the same club, allowing for short forms.
  bool _sameTeam(String a, String b) {
    final String x = _key(a);
    final String y = _key(b);
    if (x.isEmpty || y.isEmpty) return false;
    return x == y || x.contains(y) || y.contains(x);
  }

  /// Goals for and against the fixture's home team in one meeting, or null
  /// when that meeting's teams don't include the fixture's home team.
  (int, int)? _forHome(H2HEntry m) {
    final goals = _parse(m.score);
    if (goals == null) return null;
    if (_sameTeam(m.home, fixture.homeTeam)) return goals;
    if (_sameTeam(m.away, fixture.homeTeam)) return (goals.$2, goals.$1);
    return null;
  }

  Color _resultColor((int, int)? forHome) {
    if (forHome == null) return _h2hTeal;
    if (forHome.$1 > forHome.$2) return _winGreen;
    if (forHome.$1 == forHome.$2) return Colors.grey;
    return _lossRed;
  }

  Widget _row(H2HEntry m) {
    final Color color = _resultColor(_forHome(m));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          SizedBox(
            width: 76,
            child: Text(
              m.date,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, color: Colors.grey),
            ),
          ),
          Expanded(
            child: Text(
              '${m.home} vs ${m.away}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: color.withOpacity(0.18),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: color),
            ),
            child: Text(
              m.score,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<H2HEntry> shown = fixture.h2h.take(_maxRows).toList();

    const Widget title = Padding(
      padding: EdgeInsets.only(top: 24, bottom: 10),
      child: Text(
        'HEAD TO HEAD',
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.bold,
          color: _h2hTeal,
          letterSpacing: 0.8,
        ),
      ),
    );

    if (shown.isEmpty) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          title,
          Text(
            "No previous meetings found in this season's finished matches.",
            style: TextStyle(fontSize: 13, color: Colors.grey),
          ),
        ],
      );
    }

    int wins = 0;
    int draws = 0;
    int losses = 0;
    int totalGoals = 0;
    int bothScored = 0;
    int counted = 0;
    for (final m in shown) {
      final goals = _parse(m.score);
      if (goals == null) continue;
      counted++;
      totalGoals += goals.$1 + goals.$2;
      if (goals.$1 > 0 && goals.$2 > 0) bothScored++;

      final forHome = _forHome(m);
      if (forHome == null) continue;
      if (forHome.$1 > forHome.$2) {
        wins++;
      } else if (forHome.$1 == forHome.$2) {
        draws++;
      } else {
        losses++;
      }
    }

    final double avg = counted == 0 ? 0.0 : totalGoals / counted;
    final int mapped = wins + draws + losses;
    final String plural = shown.length == 1 ? '' : 's';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        title,
        if (mapped > 0)
          Text(
            '${fixture.homeTeam}: $wins W  $draws D  $losses L in '
            'last ${shown.length} meeting$plural',
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        Text(
          'Avg ${avg.toStringAsFixed(1)} goals | both teams scored in '
          '$bothScored of $counted',
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 10),
        for (final m in shown) _row(m),
      ],
    );
  }
}
