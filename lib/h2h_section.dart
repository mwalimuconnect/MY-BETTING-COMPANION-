import 'package:flutter/material.dart';

import 'fixture_model.dart';

const Color _h2hTeal = Color(0xFF008080);

/// Head-to-head block for the Match Insights sheet.
/// Reads fixture.h2h, the previous meetings the server found in the season's
/// finished matches. Shows an empty-state line when there are none.
class H2HSection extends StatelessWidget {
  final FixtureModel fixture;

  const H2HSection({super.key, required this.fixture});

  /// Reads a score such as "2-1" into (home goals, away goals).
  (int, int)? _parse(String score) {
    final parts = score.replaceAll(RegExp(r'\s'), '').split('-');
    if (parts.length != 2) return null;
    final int? h = int.tryParse(parts[0]);
    final int? a = int.tryParse(parts[1]);
    if (h == null || a == null) return null;
    return (h, a);
  }

  @override
  Widget build(BuildContext context) {
    final meetings = fixture.h2h;
    const Color muted = Colors.grey;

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

    if (meetings.isEmpty) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          title,
          Text(
            "No previous meetings found in this season's finished matches.",
            style: TextStyle(fontSize: 13, color: muted),
          ),
        ],
      );
    }

    int totalGoals = 0;
    int bothScored = 0;
    int counted = 0;
    for (final m in meetings) {
      final goals = _parse(m.score);
      if (goals == null) continue;
      counted++;
      totalGoals += goals.$1 + goals.$2;
      if (goals.$1 > 0 && goals.$2 > 0) bothScored++;
    }
    final double avg = counted == 0 ? 0.0 : totalGoals / counted;
    final String plural = meetings.length == 1 ? '' : 's';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        title,
        Text(
          'Last ${meetings.length} meeting$plural: avg '
          '${avg.toStringAsFixed(1)} goals, both teams scored in '
          '$bothScored of $counted.',
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        for (final m in meetings)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(
              children: [
                SizedBox(
                  width: 76,
                  child: Text(
                    m.date,
                    style: const TextStyle(fontSize: 11, color: muted),
                  ),
                ),
                Expanded(
                  child: Text(
                    '${m.home}  vs  ${m.away}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: _h2hTeal.withOpacity(0.18),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: _h2hTeal),
                  ),
                  child: Text(
                    m.score,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
