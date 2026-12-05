import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'fixture_model.dart';

/// Base address of your Render server.
const String kApiBase = 'https://my-betting-companion.onrender.com';

/// An error whose message can be shown to the user as it is.
class ApiException implements Exception {
  final String message;

  const ApiException(this.message);

  @override
  String toString() => message;
}

void _log(String message) {
  if (kDebugMode) debugPrint(message);
}

class ApiService {
  static const String apiUrl = '$kApiBase/api/fixtures';

  // Render's free plan sleeps when idle and can take about 50 seconds to wake,
  // so the fixtures call waits longer than the other calls.
  static const Duration _fixturesTimeout = Duration(seconds: 60);
  static const Duration _shortTimeout = Duration(seconds: 25);

  static bool _isNetworkError(Object e) =>
      e is TimeoutException ||
      e is SocketException ||
      e is http.ClientException;

  /// Turns any failure into an ApiException with a message the user can act on.
  static ApiException _asApiException(Object e, String what) {
    if (e is ApiException) return e;
    if (e is TimeoutException) {
      return ApiException('The server took too long to send $what. Tap Retry.');
    }
    if (e is SocketException || e is http.ClientException) {
      return ApiException(
        'Cannot reach the server for $what. Check your internet connection, '
        'VPN or private DNS.',
      );
    }
    return ApiException('Could not load $what.');
  }

  static dynamic _decode(String body, String what) {
    try {
      return jsonDecode(body);
    } on FormatException {
      throw ApiException('The server sent invalid $what data.');
    }
  }

  /// Fetches fixtures. If the server was asleep and the first try fails on the
  /// network, one retry is made automatically.
  static Future<List<FixtureModel>> fetchFixtures() async {
    try {
      return await _getFixtures();
    } catch (e) {
      if (!_isNetworkError(e)) throw _asApiException(e, 'fixtures');
      _log('Fixtures request failed ($e). Retrying once.');
    }
    try {
      return await _getFixtures();
    } catch (e) {
      throw _asApiException(e, 'fixtures');
    }
  }

  static Future<List<FixtureModel>> _getFixtures() async {
    _log('Fetching fixtures from: $apiUrl');
    final response =
        await http.get(Uri.parse(apiUrl)).timeout(_fixturesTimeout);
    _log('Fixtures status: ${response.statusCode}');

    if (response.statusCode != 200) {
      throw ApiException(
        'The server returned an error (${response.statusCode}). Tap Retry.',
      );
    }

    final decoded = _decode(response.body, 'fixtures');
    if (decoded is! List) {
      throw const ApiException(
        'The server sent fixtures in an unexpected format.',
      );
    }

    // One malformed row is skipped instead of failing the whole list.
    final List<FixtureModel> fixtures = [];
    for (final row in decoded) {
      if (row is! Map) continue;
      try {
        fixtures.add(FixtureModel.fromJson(Map<String, dynamic>.from(row)));
      } catch (e) {
        _log('Skipped a fixture that could not be read: $e');
      }
    }
    return fixtures;
  }

  /// Fetches team insights, injuries and squad news.
  static Future<Map<String, dynamic>> fetchTeamInsights(String teamName) async {
    final url =
        '$kApiBase/api/team-insights?team=${Uri.encodeComponent(teamName)}';
    _log('Fetching team insights from: $url');

    try {
      final response =
          await http.get(Uri.parse(url)).timeout(_shortTimeout);
      _log('Team insights status: ${response.statusCode}');

      if (response.statusCode != 200) {
        throw ApiException(
          'Team insights are unavailable right now (${response.statusCode}).',
        );
      }

      final decoded = _decode(response.body, 'team insights');
      if (decoded is Map<String, dynamic>) return decoded;
      throw const ApiException(
        'The server sent team insights in an unexpected format.',
      );
    } catch (e) {
      throw _asApiException(e, 'team insights');
    }
  }

  /// Fetches bookmaker odds for a sport key. Odds are optional, so a failure
  /// returns an empty list and the app falls back to model prices.
  static Future<List<dynamic>> fetchOdds(String sportKey) async {
    final url = '$kApiBase/api/odds/${Uri.encodeComponent(sportKey)}';
    _log('Fetching odds from: $url');

    try {
      final response =
          await http.get(Uri.parse(url)).timeout(_shortTimeout);
      _log('Odds status: ${response.statusCode}');

      if (response.statusCode != 200) return [];
      final decoded = _decode(response.body, 'odds');
      return decoded is List ? decoded : [];
    } catch (e) {
      _log('Odds unavailable for $sportKey: $e');
      return [];
    }
  }
}
