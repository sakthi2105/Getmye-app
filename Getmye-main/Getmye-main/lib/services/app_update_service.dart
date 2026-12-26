import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import '../api_config.dart';
import '../splash_screen.dart';
import '../widgets/force_update_screen.dart';

class AppVersionInfo {
  final String versionName;
  final int versionCode;

  const AppVersionInfo({
    required this.versionName,
    required this.versionCode,
  });
}

class AppUpdateResult {
  final bool updateRequired;
  final String currentVersion;
  final int currentBuild;
  final String latestVersion;
  final int latestBuild;
  final String playStoreUrl;
  final String title;
  final String message;

  const AppUpdateResult({
    required this.updateRequired,
    required this.currentVersion,
    required this.currentBuild,
    required this.latestVersion,
    required this.latestBuild,
    required this.playStoreUrl,
    required this.title,
    required this.message,
  });
}

class AppUpdateService {
  AppUpdateService._();
  static final AppUpdateService instance = AppUpdateService._();

  static const MethodChannel _channel = MethodChannel('com.getmye.alarm');
  static const String defaultPlayStoreUrl =
      'https://play.google.com/store/apps/details?id=com.getmye.app';
  static const String _marketUrl = 'market://details?id=com.getmye.app';
  static const String fallbackVersionName = '1.0.10';
  static const int fallbackVersionCode = 12;
  static const String defaultMinVersion = '1.0.10';
  static const int defaultMinBuild = 12;

  bool isForceUpdateUiActive = false;
  bool _lastServerCheckSucceeded = false;
  bool _isCheckingUpdate = false;
  DateTime? _lastResumeCheckAt;
  Timer? _periodicTimer;

  Future<AppVersionInfo> getInstalledVersion() async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
      if (result != null) {
        final name = (result['versionName'] ?? fallbackVersionName).toString().trim();
        final rawCode = result['versionCode'];
        final code = rawCode is int ? rawCode : int.tryParse('$rawCode') ?? fallbackVersionCode;
        return AppVersionInfo(
          versionName: name.isNotEmpty ? name : fallbackVersionName,
          versionCode: code > 0 ? code : fallbackVersionCode,
        );
      }
    } catch (e) {
      debugPrint('AppUpdateService.getInstalledVersion fallback: $e');
    }
    return const AppVersionInfo(
      versionName: fallbackVersionName,
      versionCode: fallbackVersionCode,
    );
  }

  static int compareSemver(String v1, String v2) {
    final p1 = v1.split('+').first.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final p2 = v2.split('+').first.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final len = [p1.length, p2.length, 3].reduce((a, b) => a > b ? a : b);
    for (int i = 0; i < len; i++) {
      final a = i < p1.length ? p1[i] : 0;
      final b = i < p2.length ? p2[i] : 0;
      if (a > b) return 1;
      if (a < b) return -1;
    }
    return 0;
  }

  AppUpdateResult _buildDefaultFallbackResult(AppVersionInfo installed) {
    final bool needsUpdate = installed.versionCode < defaultMinBuild ||
        compareSemver(installed.versionName, defaultMinVersion) < 0;
    return AppUpdateResult(
      updateRequired: needsUpdate,
      currentVersion: installed.versionName,
      currentBuild: installed.versionCode,
      latestVersion: defaultMinVersion,
      latestBuild: defaultMinBuild,
      playStoreUrl: defaultPlayStoreUrl,
      title: 'Update Available',
      message:
          'A newer version of Getmye is available on Google Play. Please update now to continue.',
    );
  }

  Future<AppUpdateResult?> checkForUpdate() async {
    final installed = await getInstalledVersion();
    try {
      if (!dotenv.isInitialized) {
        try {
          await dotenv.load(fileName: '.env');
        } catch (_) {}
      }
      final uri = ApiConfig.appVersionStatus(
        version: installed.versionName,
        build: installed.versionCode,
      );
      final res = await http.get(uri).timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) {
        _lastServerCheckSucceeded = false;
        return _buildDefaultFallbackResult(installed);
      }

      final data = jsonDecode(res.body) as Map<String, dynamic>;
      if (data['fallback'] == true) {
        _lastServerCheckSucceeded = false;
        return _buildDefaultFallbackResult(installed);
      }
      _lastServerCheckSucceeded = true;

      final forceUpdate = data['force_update'] == true;
      final minVersion = (data['min_version'] ?? defaultMinVersion).toString().trim();
      final latestVersion = (data['latest_version'] ?? minVersion).toString().trim();
      final minBuild = (data['min_build_number'] is int)
          ? data['min_build_number'] as int
          : int.tryParse('${data['min_build_number'] ?? defaultMinBuild}') ?? defaultMinBuild;
      final latestBuild = (data['latest_build_number'] is int)
          ? data['latest_build_number'] as int
          : int.tryParse('${data['latest_build_number'] ?? minBuild}') ?? minBuild;

      bool needsUpdate = data['update_required'] == true;
      if (forceUpdate && !needsUpdate) {
        if (minBuild > 0 && installed.versionCode < minBuild) {
          needsUpdate = true;
        } else if (compareSemver(installed.versionName, minVersion) < 0) {
          needsUpdate = true;
        }
      }

      final storeUrl = (data['play_store_url'] ?? '').toString().trim();
      return AppUpdateResult(
        updateRequired: forceUpdate && needsUpdate,
        currentVersion: installed.versionName,
        currentBuild: installed.versionCode,
        latestVersion: latestVersion,
        latestBuild: latestBuild,
        playStoreUrl: storeUrl.isNotEmpty ? storeUrl : defaultPlayStoreUrl,
        title: (data['title'] ?? 'Update Available').toString(),
        message: (data['message'] ??
                'A newer version of Getmye is available on Google Play. Please update now to continue.')
            .toString(),
      );
    } catch (e) {
      debugPrint('AppUpdateService.checkForUpdate error: $e');
      _lastServerCheckSucceeded = false;
      return _buildDefaultFallbackResult(installed);
    }
  }

  Future<void> openPlayStore([String? customUrl]) async {
    final playStoreUrl = (customUrl != null && customUrl.trim().isNotEmpty)
        ? customUrl.trim()
        : defaultPlayStoreUrl;
    final fallbackHttps = Uri.parse(playStoreUrl);
    final packageId = fallbackHttps.queryParameters['id']?.trim();
    final marketUri = Uri.parse(
      (packageId != null && packageId.isNotEmpty)
          ? 'market://details?id=$packageId'
          : _marketUrl,
    );

    try {
      if (await canLaunchUrl(marketUri)) {
        final launched = await launchUrl(marketUri, mode: LaunchMode.externalApplication);
        if (launched) return;
      }
    } catch (_) {}

    await launchUrl(fallbackHttps, mode: LaunchMode.externalApplication);
  }

  void startPeriodicEnforcement(GlobalKey<NavigatorState> navigatorKey) {
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (!isForceUpdateUiActive) {
        enforceIfUpdateRequired(navigatorKey);
      }
    });
  }

  void stopPeriodicEnforcement() {
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  Future<void> enforceIfUpdateRequired(GlobalKey<NavigatorState> navigatorKey) async {
    if (_isCheckingUpdate || isForceUpdateUiActive) return;
    _isCheckingUpdate = true;
    try {
      final result = await checkForUpdate();
      if (result == null || !result.updateRequired || isForceUpdateUiActive) return;

      final nav = navigatorKey.currentState;
      if (nav == null) return;

      isForceUpdateUiActive = true;
      nav.pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => ForceUpdateScreen(updateResult: result),
        ),
        (route) => false,
      );
    } finally {
      _isCheckingUpdate = false;
    }
  }

  Future<void> checkOnResume(GlobalKey<NavigatorState> navigatorKey) async {
    final now = DateTime.now();
    if (isForceUpdateUiActive) {
      final result = await checkForUpdate();
      if (_lastServerCheckSucceeded && result != null && !result.updateRequired) {
        final nav = navigatorKey.currentState;
        if (nav != null) {
          isForceUpdateUiActive = false;
          nav.pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const SplashScreen()),
            (route) => false,
          );
        }
      }
      return;
    }

    if (_lastServerCheckSucceeded &&
        _lastResumeCheckAt != null &&
        now.difference(_lastResumeCheckAt!).inSeconds < 15) {
      return;
    }
    _lastResumeCheckAt = now;
    await enforceIfUpdateRequired(navigatorKey);
  }
}
