import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api_service.dart' show kApiBase;

/// What the server reports about the latest release.
class AppUpdateInfo {
  final int latestBuildNumber;
  final int minBuildNumber;
  final String latestVersionName;
  final String? apkUrl;
  final String releaseNotes;

  const AppUpdateInfo({
    required this.latestBuildNumber,
    required this.minBuildNumber,
    required this.latestVersionName,
    required this.apkUrl,
    required this.releaseNotes,
  });

  factory AppUpdateInfo.fromJson(Map<String, dynamic> j) => AppUpdateInfo(
        latestBuildNumber: (j['latestBuildNumber'] as num?)?.toInt() ?? 0,
        minBuildNumber: (j['minBuildNumber'] as num?)?.toInt() ?? 0,
        latestVersionName: j['latestVersionName']?.toString() ?? '',
        apkUrl: j['apkUrl']?.toString(),
        releaseNotes: j['releaseNotes']?.toString() ?? '',
      );
}

/// A newer build that the app should offer, and whether it is mandatory.
class AppUpdateCheck {
  final AppUpdateInfo info;
  final bool forced;

  const AppUpdateCheck(this.info, this.forced);
}

class AppUpdate {
  /// Returns an update when the server has a newer build than this one.
  /// Any failure returns null, so an update check never blocks the app.
  static Future<AppUpdateCheck?> check() async {
    try {
      final PackageInfo pkg = await PackageInfo.fromPlatform();
      final int current = int.tryParse(pkg.buildNumber) ?? 0;

      final http.Response res = await http
          .get(Uri.parse('$kApiBase/api/app-version'))
          .timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) return null;

      final decoded = jsonDecode(res.body);
      if (decoded is! Map<String, dynamic>) return null;
      final AppUpdateInfo info = AppUpdateInfo.fromJson(decoded);

      if (info.latestBuildNumber <= current || info.apkUrl == null) {
        return null;
      }
      // Below the minimum build, the update is mandatory.
      return AppUpdateCheck(info, current < info.minBuildNumber);
    } catch (e) {
      debugPrint('Update check skipped: $e');
      return null;
    }
  }

  /// Checks once and shows a dialog if there is an update.
  static Future<void> promptIfNeeded(BuildContext context) async {
    final AppUpdateCheck? result = await check();
    if (result == null || !context.mounted) return;

    final AppUpdateInfo info = result.info;
    final bool forced = result.forced;
    final String notes =
        info.releaseNotes.trim().isEmpty ? '' : '\n\n${info.releaseNotes}';

    await showDialog<void>(
      context: context,
      barrierDismissible: !forced,
      builder: (ctx) => PopScope(
        canPop: !forced,
        child: AlertDialog(
          title: Text(forced ? 'Update required' : 'Update available'),
          content: Text(
            'Version ${info.latestVersionName} is ready to install.$notes',
          ),
          actions: [
            if (!forced)
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Later'),
              ),
            ElevatedButton(
              onPressed: () => _download(info.apkUrl),
              child: const Text('Download'),
            ),
          ],
        ),
      ),
    );
  }

  /// Opens the APK in the browser. Android then asks the user to install it.
  static Future<void> _download(String? url) async {
    if (url == null) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }
}
