import 'package:flutter/foundation.dart';

enum AdminMode {
  local,
  lan,
  live,
  custom,
}

class AdminApiConfig {
  // Preset Server URLs
  static const String defaultLocalhostUrl = 'http://127.0.0.1:5000';
  static const String defaultLanUrl = 'http://192.168.29.164:5000';
  static const String defaultLiveCustomDomain = 'https://api.getmye.com';

  // Optional compile-time overrides via --dart-define
  static const String _envAdminMode =
      String.fromEnvironment('ADMIN_MODE', defaultValue: '');
  static const String _envApiBaseUrl =
      String.fromEnvironment('API_BASE_URL', defaultValue: '');

  static AdminMode _resolveInitialMode() {
    switch (_envAdminMode.trim().toLowerCase()) {
      case 'live':
        return AdminMode.live;
      case 'lan':
        return AdminMode.lan;
      case 'custom':
        return AdminMode.custom;
      case 'local':
        return AdminMode.local;
      default:
        return _envApiBaseUrl.trim().isNotEmpty
            ? AdminMode.live
            : AdminMode.local;
    }
  }

  static String _normalizeUrl(String newUrl) {
    String trimmed = newUrl.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'http://$trimmed';
    }
    return trimmed;
  }

  static String get liveBaseUrl => _envApiBaseUrl.trim().isNotEmpty
      ? _normalizeUrl(_envApiBaseUrl)
      : defaultLiveCustomDomain;

  static String _resolveInitialBaseUrl() {
    if (_envApiBaseUrl.trim().isNotEmpty) {
      return _normalizeUrl(_envApiBaseUrl);
    }
    switch (_resolveInitialMode()) {
      case AdminMode.lan:
        return defaultLanUrl;
      case AdminMode.live:
        return defaultLiveCustomDomain;
      case AdminMode.local:
      case AdminMode.custom:
        return defaultLocalhostUrl;
    }
  }

  // Default mode starts as LOCAL unless overridden via --dart-define
  static AdminMode _currentMode = _resolveInitialMode();
  static String _baseUrl = _resolveInitialBaseUrl();

  static final ValueNotifier<AdminMode> modeNotifier =
      ValueNotifier<AdminMode>(_currentMode);

  static AdminMode get currentMode => _currentMode;
  static String get baseUrl => _baseUrl;
  static bool get isLocal => _currentMode == AdminMode.local || _currentMode == AdminMode.lan;
  static bool get isLive => _currentMode == AdminMode.live;

  static String get modeLabel {
    switch (_currentMode) {
      case AdminMode.local:
        return 'LOCAL (127.0.0.1)';
      case AdminMode.lan:
        return 'LOCAL LAN (Wi-Fi)';
      case AdminMode.live:
        return 'LIVE CLOUD';
      case AdminMode.custom:
        return 'CUSTOM';
    }
  }

  static void setMode(AdminMode mode, {String? customUrl}) {
    _currentMode = mode;
    switch (mode) {
      case AdminMode.local:
        _baseUrl = defaultLocalhostUrl;
        break;
      case AdminMode.lan:
        _baseUrl = defaultLanUrl;
        break;
      case AdminMode.live:
        _baseUrl = customUrl != null ? _normalizeUrl(customUrl) : liveBaseUrl;
        break;
      case AdminMode.custom:
        if (customUrl != null) setBaseUrl(customUrl);
        break;
    }
    modeNotifier.value = mode;
  }

  static void setBaseUrl(String newUrl) {
    _baseUrl = _normalizeUrl(newUrl);
    modeNotifier.value = _currentMode;
  }

  // Health Check
  static Uri get health => Uri.parse('$_baseUrl/api/health');

  // KYC Endpoints
  static Uri get pendingKYC => Uri.parse('$_baseUrl/api/getPendingKYC/pendingkyc');
  static Uri dpDetails(String dpId) => Uri.parse('$_baseUrl/api/getPendingKYC/$dpId');
  static Uri get updateKYCStatus => Uri.parse('$_baseUrl/api/getPendingKYC/updateKYCStatus');

  // Offer Banner Endpoints (Customer Home Page Banner Upload)
  static Uri get bannerActive => Uri.parse('$_baseUrl/api/banner/active');
  static Uri get bannerAll => Uri.parse('$_baseUrl/api/banner/all');
  static Uri get bannerUpload => Uri.parse('$_baseUrl/api/banner/upload');
  static Uri get bannerStock => Uri.parse('$_baseUrl/api/banner/stock');
  static Uri bannerToggle(String id) => Uri.parse('$_baseUrl/api/banner/toggle/$id');

  // Regular Sliding Banners Endpoints (Homepage Carousel)
  static Uri get bannerSlidingActive => Uri.parse('$_baseUrl/api/banner/sliding/active');
  static Uri get bannerSlidingAll => Uri.parse('$_baseUrl/api/banner/sliding/all');
  static Uri get bannerSlidingUpload => Uri.parse('$_baseUrl/api/banner/sliding/upload');
  static Uri bannerSlidingUpdate(String id) => Uri.parse('$_baseUrl/api/banner/sliding/$id');
  static Uri bannerSlidingDelete(String id) => Uri.parse('$_baseUrl/api/banner/sliding/$id');
  static Uri bannerSlidingToggle(String id) => Uri.parse('$_baseUrl/api/banner/sliding/toggle/$id');

  // Waiting Page Banners Endpoints (Customer Delivery Partner Waiting Screen)
  static Uri get bannerWaitingActive => Uri.parse('$_baseUrl/api/banner/waiting/active');
  static Uri get bannerWaitingAll => Uri.parse('$_baseUrl/api/banner/waiting/all');
  static Uri get bannerWaitingUpload => Uri.parse('$_baseUrl/api/banner/waiting/upload');
  static Uri bannerWaitingUpdate(String id) => Uri.parse('$_baseUrl/api/banner/waiting/$id');
  static Uri bannerWaitingDelete(String id) => Uri.parse('$_baseUrl/api/banner/waiting/$id');
  static Uri bannerWaitingToggle(String id) => Uri.parse('$_baseUrl/api/banner/waiting/toggle/$id');

  // Quick Cravings Endpoints (Homepage Food Suggestions)
  static Uri get quickCravingsActive => Uri.parse('$_baseUrl/api/quick-cravings/active');
  static Uri get quickCravingsAll => Uri.parse('$_baseUrl/api/quick-cravings/all');
  static Uri get quickCravingsUpload => Uri.parse('$_baseUrl/api/quick-cravings/upload');
  static Uri quickCravingsUpdate(String id) => Uri.parse('$_baseUrl/api/quick-cravings/$id');
  static Uri quickCravingsDelete(String id) => Uri.parse('$_baseUrl/api/quick-cravings/$id');
  static Uri quickCravingsToggle(String id) => Uri.parse('$_baseUrl/api/quick-cravings/toggle/$id');

  // Preferred Hotels Endpoints (Homepage Dropdown List)
  static Uri get preferredHotelsActive => Uri.parse('$_baseUrl/api/preferred-hotels/active');
  static Uri get preferredHotelsAll => Uri.parse('$_baseUrl/api/preferred-hotels/all');
  static Uri get preferredHotelsAdd => Uri.parse('$_baseUrl/api/preferred-hotels/add');
  static Uri preferredHotelsUpdate(String id) => Uri.parse('$_baseUrl/api/preferred-hotels/$id');
  static Uri preferredHotelsDelete(String id) => Uri.parse('$_baseUrl/api/preferred-hotels/$id');
  static Uri preferredHotelsToggle(String id) => Uri.parse('$_baseUrl/api/preferred-hotels/toggle/$id');

  // Food Suggestions Endpoints (Customer App Food Name Dropdown by Category)
  static Uri get foodSuggestionsActive => Uri.parse('$_baseUrl/api/food-suggestions/active');
  static Uri get foodSuggestionsAll => Uri.parse('$_baseUrl/api/food-suggestions/all');
  static Uri get foodSuggestionsAdd => Uri.parse('$_baseUrl/api/food-suggestions/add');
  static Uri foodSuggestionsUpdate(String id) => Uri.parse('$_baseUrl/api/food-suggestions/$id');
  static Uri foodSuggestionsDelete(String id) => Uri.parse('$_baseUrl/api/food-suggestions/$id');
  static Uri foodSuggestionsToggle(String id) => Uri.parse('$_baseUrl/api/food-suggestions/toggle/$id');

  // Support Endpoints (Bug Reports, Complaints, Feedback)
  static Uri get supportBugReports => Uri.parse('$_baseUrl/api/support/bug-reports');
  static Uri get supportComplaints => Uri.parse('$_baseUrl/api/support/complaints');
  static Uri get supportFeedbacks => Uri.parse('$_baseUrl/api/support/feedbacks');
  static Uri get supportStats => Uri.parse('$_baseUrl/api/support/stats');
  static Uri updateBugStatus(String id) => Uri.parse('$_baseUrl/api/support/bug-report/$id/status');
  static Uri updateComplaintStatus(String id) => Uri.parse('$_baseUrl/api/support/complaint/$id/status');

  // Orders Management Endpoints
  static Uri ordersAll({String? status, String? timeframe, int limit = 200}) {
    final query = <String, String>{
      'limit': limit.toString(),
    };
    if (status != null && status.isNotEmpty && status != 'all') {
      query['status'] = status;
    }
    if (timeframe != null && timeframe.isNotEmpty && timeframe != 'all') {
      query['timeframe'] = timeframe;
    }
    return Uri.parse('$_baseUrl/api/order/admin/all').replace(queryParameters: query);
  }
  static Uri get ordersOverview => Uri.parse('$_baseUrl/api/order/admin/overview');
  static Uri get activeFleet => Uri.parse('$_baseUrl/api/order/admin/active-fleet');
  static Uri get ordersPending => Uri.parse('$_baseUrl/api/order/pending');
  static Uri orderById(String orderId) => Uri.parse('$_baseUrl/api/order/$orderId');
  static Uri orderDelete(String orderId) => Uri.parse('$_baseUrl/api/order/admin/${Uri.encodeComponent(orderId)}');
  static Uri get orderUpdateStatus => Uri.parse('$_baseUrl/api/order/update-status');
  static Uri get orderCancel => Uri.parse('$_baseUrl/api/order/cancel');

  // Customers & Delivery Partners Admin Management Endpoints
  static Uri get customersAll => Uri.parse('$_baseUrl/api/profile/admin/all');
  static Uri customerDelete(String userId) => Uri.parse('$_baseUrl/api/profile/admin/${Uri.encodeComponent(userId)}');
  static Uri get deliveryPersonsAll => Uri.parse('$_baseUrl/api/deliveryperson/admin/all');
  static Uri deliveryPersonDelete(String dpId) => Uri.parse('$_baseUrl/api/deliveryperson/admin/${Uri.encodeComponent(dpId)}');

  // App Operational Schedule Endpoints (Store Online / Offline Window)
  static Uri get scheduleStatus => Uri.parse('$_baseUrl/api/app-schedule/status');
  static Uri get scheduleConfig => Uri.parse('$_baseUrl/api/app-schedule/config');
  static Uri get scheduleUpdate => Uri.parse('$_baseUrl/api/app-schedule/update');

  // App Version & Forced Update Endpoints
  static Uri get appVersionConfig => Uri.parse('$_baseUrl/api/app-version/config');
  static Uri get appVersionUpdate => Uri.parse('$_baseUrl/api/app-version/update');

  // Scheduled Customer Notifications Endpoints
  static Uri get scheduledNotificationsList => Uri.parse('$_baseUrl/api/scheduled-notifications');
  static Uri get scheduledNotificationsCreate => Uri.parse('$_baseUrl/api/scheduled-notifications');
  static Uri get scheduledNotificationsRangeCreate =>
      Uri.parse('$_baseUrl/api/scheduled-notifications/range');
  static Uri scheduledNotificationsDelete(String id) =>
      Uri.parse('$_baseUrl/api/scheduled-notifications/${Uri.encodeComponent(id)}');
  static Uri scheduledNotificationsBatchDelete(String batchId) =>
      Uri.parse('$_baseUrl/api/scheduled-notifications/batch/${Uri.encodeComponent(batchId)}');
}
