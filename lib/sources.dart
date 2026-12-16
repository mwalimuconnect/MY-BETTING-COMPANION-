import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import 'api_service.dart' show kApiBase;

/// Links for one competition, as the server returns them.
class SourceLinks {
  final String? tableUrl;
  final String? leagueName;
  final String teamSearch;

  const SourceLinks({
    required this.tableUrl,
    required this.leagueName,
    required this.teamSearch,
  });

  factory SourceLinks.fromJson(Map<String, dynamic> j) {
    final league = j['league'] as Map<String, dynamic>?;
    return SourceLinks(
      tableUrl: league?['table']?.toString(),
      leagueName: league?['name']?.toString(),
      teamSearch: j['teamSearch']?.toString() ?? '',
    );
  }
}

/// Fetches the links for a competition code. Returns null if unavailable.
Future<SourceLinks?> loadSourceLinks(String competitionCode) async {
  final String code = competitionCode.toUpperCase();
  if (code.isEmpty) return null;
  try {
    final res = await http
        .get(Uri.parse('$kApiBase/api/links?code=$code'))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) return null;
    final decoded = jsonDecode(res.body);
    return decoded is Map<String, dynamic> ? SourceLinks.fromJson(decoded) : null;
  } catch (_) {
    return null;
  }
}

/// The club's official website, or null if none was found.
Future<String?> loadClubSite(String team, String competitionCode) async {
  try {
    final Uri uri = Uri.parse('$kApiBase/api/club-site').replace(
      queryParameters: {'name': team, 'code': competitionCode},
    );
    final res = await http.get(uri).timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) return null;
    final decoded = jsonDecode(res.body);
    final website = decoded is Map<String, dynamic> ? decoded['website'] : null;
    return website is String && website.isNotEmpty ? website : null;
  } catch (_) {
    return null;
  }
}

/// A news search for one team, with the team name URL-encoded.
String teamNewsUrl(SourceLinks links, String team) =>
    '${links.teamSearch}${Uri.encodeQueryComponent('$team team news injuries')}';

/// Opens a link in the phone's browser.
Future<void> openSourceLink(BuildContext context, String url) async {
  bool opened = false;
  try {
    opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
  } catch (_) {
    opened = false;
  }
  if (!opened && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Could not open that link.')),
    );
  }
}
