import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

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
      return AppUpdateCheck(info, current < info.minBuildNumber);
    } catch (e) {
      debugPrint('Update check skipped: $e');
      return null;
    }
  }

  /// Checks once and shows the update dialog if there is an update.
  static Future<void> promptIfNeeded(BuildContext context) async {
    final AppUpdateCheck? result = await check();
    if (result == null || !context.mounted) return;

    await showDialog<void>(
      context: context,
      barrierDismissible: !result.forced,
      builder: (_) => _UpdateDialog(check: result),
    );
  }

  /// Downloads the APK from the backend into the app's cache, then opens
  /// Android's installer. [onProgress] receives values from 0 to 1.
  static Future<void> downloadAndInstall(
    AppUpdateInfo info,
    void Function(double) onProgress,
  ) async {
    final String? url = info.apkUrl;
    if (url == null) throw Exception('No download is available yet.');

    final Directory dir = await getTemporaryDirectory();
    final File file = File('${dir.path}/update.apk');

    final http.Client client = http.Client();
    try {
      final http.StreamedResponse res = await client
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(const Duration(minutes: 2));
      if (res.statusCode != 200) {
        throw Exception('the server returned ${res.statusCode}');
      }

      final int total = res.contentLength ?? 0;
      int received = 0;
      final IOSink sink = file.openWrite();
      try {
        await for (final chunk in res.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) onProgress(received / total);
        }
      } finally {
        await sink.close();
      }
    } finally {
      client.close();
    }

    final OpenResult result = await OpenFilex.open(
      file.path,
      type: 'application/vnd.android.package-archive',
    );
    if (result.type != ResultType.done) {
      throw Exception(result.message);
    }
  }
}

/// The update dialog. It shows download progress and then hands over to
/// Android's installer.
class _UpdateDialog extends StatefulWidget {
  final AppUpdateCheck check;

  const _UpdateDialog({required this.check});

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  bool _busy = false;
  double _progress = 0;
  String? _error;

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _error = null;
      _progress = 0;
    });
    try {
      await AppUpdate.downloadAndInstall(widget.check.info, (p) {
        if (mounted) setState(() => _progress = p);
      });
      if (mounted) setState(() => _busy = false);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Update failed: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool forced = widget.check.forced;
    final AppUpdateInfo info = widget.check.info;

    return PopScope(
      canPop: !forced && !_busy,
      child: AlertDialog(
        title: Text(forced ? 'Update required' : 'Update available'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Version ${info.latestVersionName} is ready to install.'),
            if (info.releaseNotes.trim().isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(info.releaseNotes),
            ],
            if (_busy) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(
                value: _progress == 0 ? null : _progress,
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: const TextStyle(color: Colors.red)),
            ],
          ],
        ),
        actions: [
          if (!forced && !_busy)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Later'),
            ),
          ElevatedButton(
            onPressed: _busy ? null : _start,
            child: Text(_busy ? 'Downloading...' : 'Download & install'),
          ),
        ],
      ),
    );
  }
}
