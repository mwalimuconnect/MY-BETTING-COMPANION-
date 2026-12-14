import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'api_service.dart' show kApiBase;
import 'app_settings.dart';

/// Opens the team sheet: the team's last five matches with goals, cards and
/// corners, and the attack and defence ratings behind the model's view.
Future<void> showTeamSheet(
  BuildContext context,
  String team,
  String competitionCode,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _TeamSheet(team: team, competition: competitionCode),
  );
}

class _TeamSheet extends StatefulWidget {
  final String team;
  final String competition;

  const _TeamSheet({required this.team, required this.competition});

  @override
  State<_TeamSheet> createState() => _TeamSheetState();
}

class _TeamSheetState extends State<_TeamSheet> {
  late final Future<Map<String, dynamic>> _future = _load();

  Future<Map<String, dynamic>> _load() async {
    final Uri uri = Uri.parse('$kApiBase/api/team/recent').replace(
      queryParameters: {'name': widget.team, 'code': widget.competition},
    );
    final http.Response res =
        await http.get(uri).timeout(const Duration(seconds: 25));
    if (res.statusCode != 200) {
      throw Exception('Team form is not available for ${widget.team} yet.');
    }
    final decoded = jsonDecode(res.body);
    if (decoded is! Map<String, dynamic>) {
      throw Exception('The server sent team form in an unexpected format.');
    }
    return decoded;
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: SingleChildScrollView(
          child: FutureBuilder<Map<String, dynamic>>(
            future: _future,
            builder: (context, snap) {
              if (snap.connectionState == ConnectionState.waiting) {
                return const SizedBox(
                  height: 200,
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              if (snap.hasError || !snap.hasData) {
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    '${snap.error ?? 'Could not load team form.'}',
                    style: const TextStyle(color: Colors.red),
                  ),
                );
              }
              return _content(context, snap.data!);
            },
          ),
        ),
      ),
    );
  }

  Widget _title(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 18, bottom: 8),
      child: Text(
        text,
        style: const TextStyle(
          fontWeight: FontWeight.bold,
          fontSize: 14,
          color: Color(0xFF008080),
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _content(BuildContext context, Map<String, dynamic> d) {
    final String shownName = (d['team'] as String?) ?? '';
    final String name = shownName.isEmpty ? widget.team : shownName;
    final double attack = (d['attackRating'] as num?)?.toDouble() ?? 1;
    final double defence = (d['defenceRating'] as num?)?.toDouble() ?? 1;
    final double gfAvg = (d['avgGoalsFor'] as num?)?.toDouble() ?? 0;
    final double gaAvg = (d['avgGoalsAgainst'] as num?)?.toDouble() ?? 0;
    final int played = (d['matchesPlayed'] as num?)?.toInt() ?? 0;
    final List<Map<String, dynamic>> last5 = ((d['last5'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .toList();

    final String attackText = attack >= 1.05
        ? 'Scores more than the league average: ${gfAvg.toStringAsFixed(2)} goals a game (attack ${attack.toStringAsFixed(2)}).'
        : attack <= 0.95
            ? 'Scores fewer goals than the league average: ${gfAvg.toStringAsFixed(2)} a game (attack ${attack.toStringAsFixed(2)}).'
            : 'Scores about the league average: ${gfAvg.toStringAsFixed(2)} a game (attack ${attack.toStringAsFixed(2)}).';
    final String defenceText = defence <= 0.95
        ? 'Concedes fewer goals than the league average: ${gaAvg.toStringAsFixed(2)} a game (defence ${defence.toStringAsFixed(2)}).'
        : defence >= 1.05
            ? 'Concedes more than the league average: ${gaAvg.toStringAsFixed(2)} a game (defence ${defence.toStringAsFixed(2)}).'
            : 'Concedes about the league average: ${gaAvg.toStringAsFixed(2)} a game (defence ${defence.toStringAsFixed(2)}).';

    int wins = 0, draws = 0, losses = 0, scored = 0, conceded = 0;
    for (final m in last5) {
      final String r = (m['result'] ?? '').toString();
      if (r == 'W') {
        wins++;
      } else if (r == 'D') {
        draws++;
      } else {
        losses++;
      }
      scored += (m['goalsFor'] as num?)?.toInt() ?? 0;
      conceded += (m['goalsAgainst'] as num?)?.toInt() ?? 0;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          name,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        Text(
          '${widget.competition}  |  $played matches this season',
          style: TextStyle(fontSize: 12, color: mutedText(context)),
        ),
        _title(context, 'WHY THE MODEL RATES THEM THIS WAY'),
        _bullet(attackText),
        _bullet(defenceText),
        _bullet(
          'Ratings are pulled toward the league average for teams with few '
          'matches, so early-season numbers move less.',
        ),
        _title(context, 'LAST FIVE MATCHES'),
        if (last5.isEmpty)
          Text(
            'No finished matches found for this team yet.',
            style: TextStyle(fontSize: 13, color: mutedText(context)),
          )
        else ...[
          Text(
            'Last five: ${wins}W ${draws}D ${losses}L, scored $scored, conceded $conceded',
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          for (final m in last5) _matchRow(context, m),
        ],
        const SizedBox(height: 16),
        Text(
          'Cards and corners show N/A until a stats source is restored.',
          style: TextStyle(fontSize: 11, color: mutedText(context)),
        ),
      ],
    );
  }

  Widget _bullet(String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 6, right: 8),
            child: Icon(Icons.circle, size: 6, color: Color(0xFF008080)),
          ),
          Expanded(
            child: Text(text, style: const TextStyle(fontSize: 13, height: 1.35)),
          ),
        ],
      ),
    );
  }

  Widget _matchRow(BuildContext context, Map<String, dynamic> m) {
    final String result = (m['result'] ?? '').toString();
    final Color color = result == 'W'
        ? Colors.green
        : result == 'D'
            ? Colors.grey
            : Colors.red;
    final String venue = m['venue'] == 'H' ? 'H' : 'A';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 74,
                child: Text(
                  '${m['date'] ?? ''}',
                  style: TextStyle(fontSize: 11, color: mutedText(context)),
                ),
              ),
              SizedBox(
                width: 20,
                child: Text(
                  venue,
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                ),
              ),
              Expanded(
                child: Text(
                  '${m['opponent'] ?? ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              Text(
                '${m['score'] ?? ''}',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
              ),
              const SizedBox(width: 8),
              Container(
                width: 22,
                height: 22,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                child: Text(
                  result,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 94, top: 2),
            child: Text(
              'Cards ${m['cards'] ?? 'N/A'}   Corners ${m['corners'] ?? 'N/A'}',
              style: TextStyle(fontSize: 11, color: mutedText(context)),
            ),
          ),
        ],
      ),
    );
  }
}
