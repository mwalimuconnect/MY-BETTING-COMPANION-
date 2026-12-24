import 'api_service.dart';
import 'fixture_model.dart';
import 'first_half_tracker.dart';

/// One fixtures request for the whole app.
///
/// Calls within [ttl] reuse the last result, and calls made while a request
/// is already running wait for that same request instead of starting another.
/// Pass force: true for a pull-to-refresh.
class FixturesCache {
  static const Duration ttl = Duration(seconds: 90);

  static List<FixtureModel>? _data;
  static DateTime? _fetchedAt;
  static Future<List<FixtureModel>>? _inFlight;

  static Future<List<FixtureModel>> get({bool force = false}) {
    final DateTime now = DateTime.now();
    final bool fresh = _data != null &&
        _fetchedAt != null &&
        now.difference(_fetchedAt!) < ttl;

    if (!force && fresh) return Future.value(_data);
    if (_inFlight != null) return _inFlight!;

    _inFlight = ApiService.fetchFixtures().then((list) {
      _data = list;
      _fetchedAt = DateTime.now();
      FirstHalfTracker.update(list); // records and settles, runs in the background
      return list;
    }).whenComplete(() {
      _inFlight = null;
    });
    return _inFlight!;
  }
}
