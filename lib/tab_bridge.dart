import 'package:flutter/foundation.dart';

/// Lets screens outside the home screen ask it to switch tabs.
/// The value is the tab index. null means there is no request.
final ValueNotifier<int?> requestedHomeTab = ValueNotifier<int?>(null);

/// Index of the Standings tab in the bottom bar.
const int kStandingsTab = 4;
