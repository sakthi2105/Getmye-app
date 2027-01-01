import 'package:flutter_dotenv/flutter_dotenv.dart';

class CashfreeConfig {
  static String get appId => dotenv.env['CASHFREE_APP_ID'] ?? '';
  static String get apiVersion => dotenv.env['CASHFREE_API_VERSION'] ?? '2023-08-01';
  static String get environment => dotenv.env['CASHFREE_ENV'] ?? (appId.startsWith('TEST') ? 'SANDBOX' : 'PRODUCTION');
  static String get baseUrl => dotenv.env['CASHFREE_BASE_URL'] ?? 
      (environment.toUpperCase() == 'PRODUCTION' ? 'https://api.cashfree.com/pg' : 'https://sandbox.cashfree.com/pg');
}

class ApiConfig {
  // Cashfree Native Payment Gateway Endpoints (Backend-driven)
  static Uri get cashfreeCreateOrder => Uri.parse('$baseUrl/api/payment/cashfree/create-order');
  static Uri get cashfreeVerifyOrder => Uri.parse('$baseUrl/api/payment/cashfree/verify-order');
  static Uri cashfreeOrderStatus(String orderId) => Uri.parse('$baseUrl/api/payment/cashfree/status/$orderId');
  static Uri get cashfreeConfig => Uri.parse('$baseUrl/api/payment/cashfree/config');

  // Base server URL loaded dynamically from .env (Supports LIVE and LOCAL switching)
  static String get baseUrl {
    try {
      if (dotenv.isInitialized) {
        final mode = (dotenv.env['APP_ENV'] ?? 'LIVE').trim().toUpperCase();
        String? url;
        if (mode == 'LOCAL') {
          url = dotenv.env['LOCAL_API_URL'] ?? dotenv.env['BACKEND_API_URL'];
        } else {
          url = dotenv.env['BACKEND_API_URL'] ?? dotenv.env['API_BASE_URL'];
        }
        if (url != null && url.trim().isNotEmpty) {
          String trimmed = url.trim();
          while (trimmed.endsWith('/')) {
            trimmed = trimmed.substring(0, trimmed.length - 1);
          }
          // Fix if port was separated by slash e.g. 192.168.29.196/5000 -> 192.168.29.196:5000
          trimmed = trimmed.replaceAllMapped(
            RegExp(r'(\d+\.\d+\.\d+\.\d+)/(\d+)'),
            (m) => '${m[1]}:${m[2]}',
          );
          // If scheme is missing, automatically prepend http://
          if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
            trimmed = 'http://$trimmed';
          }
          return trimmed;
        }
      }
    } catch (_) {}
    return 'https://api.getmye.com';
  }

  // Order Endpoints
  static Uri get orderCreate => Uri.parse('$baseUrl/api/order/create');
  static Uri get orderPending => Uri.parse('$baseUrl/api/order/pending');
  static Uri get orderAccept => Uri.parse('$baseUrl/api/order/accept');
  static Uri get orderDecline => Uri.parse('$baseUrl/api/order/decline');
  static Uri get orderUpdateStatus => Uri.parse('$baseUrl/api/order/update-status');
  static Uri get orderVerifyDeliveryOtp => Uri.parse('$baseUrl/api/order/verify-delivery-otp');
  static Uri get orderActivateQueued => Uri.parse('$baseUrl/api/order/activate-queued');
  static Uri orderById(String id) => Uri.parse('$baseUrl/api/order/$id');
  static Uri orderActive(String userId) => Uri.parse('$baseUrl/api/order/active/$userId');
  static Uri orderUser(String userId) => Uri.parse('$baseUrl/api/order/user/$userId');
  static Uri orderDailyOfferStatus(String userId, {String? mobile}) {
    final safeId = userId.trim().isNotEmpty ? userId.trim() : 'guest';
    final uri = Uri.parse('$baseUrl/api/order/daily-offer-status/$safeId');
    if (mobile != null && mobile.trim().isNotEmpty) {
      return uri.replace(queryParameters: {'mobile': mobile.trim()});
    }
    return uri;
  }
  static Uri orderPartner(
    String partnerId, {
    DateTime? startDate,
    DateTime? endDate,
    int? limit,
  }) {
    final uri = Uri.parse('$baseUrl/api/order/partner/$partnerId');
    final params = <String, String>{};
    if (startDate != null) {
      params['start_date'] = startDate.toUtc().toIso8601String();
    }
    if (endDate != null) {
      params['end_date'] = endDate.toUtc().toIso8601String();
    }
    if (limit != null && limit > 0) {
      params['limit'] = limit.toString();
    }
    return params.isNotEmpty ? uri.replace(queryParameters: params) : uri;
  }
  static Uri get orderCancel => Uri.parse('$baseUrl/api/order/cancel');
  static Uri get orderArrivedAtLocation => Uri.parse('$baseUrl/api/order/arrived-at-location');
  static Uri orderMessages(String orderId) => Uri.parse('$baseUrl/api/order/$orderId/messages');
  static Uri orderSendMessage(String orderId) => Uri.parse('$baseUrl/api/order/$orderId/message');
  static Uri get orderSendPriceRange => Uri.parse('$baseUrl/api/order/price-range/send');
  static Uri get orderRespondPriceRange => Uri.parse('$baseUrl/api/order/price-range/respond');
  static Uri get orderUpdateChecklist => Uri.parse('$baseUrl/api/order/checklist/update');
  static Uri get orderWaitingCustomer => Uri.parse('$baseUrl/api/order/waiting-customer');
  static Uri orderNotifications(String userId, {String? phone}) {
    final uri = Uri.parse('$baseUrl/api/order/notifications/$userId');
    if (phone != null && phone.trim().isNotEmpty) {
      return uri.replace(queryParameters: {'phone': phone.trim()});
    }
    return uri;
  }
  static Uri orderNotificationsAll(String userId, {String? phone}) {
    final params = <String, String>{'all': 'true'};
    if (phone != null && phone.trim().isNotEmpty) {
      params['phone'] = phone.trim();
    }
    return Uri.parse('$baseUrl/api/order/notifications/$userId')
        .replace(queryParameters: params);
  }
  static Uri get orderNotificationsMarkRead => Uri.parse('$baseUrl/api/order/notifications/mark-read');
  static Uri orderNotificationsClear(String userId) => Uri.parse('$baseUrl/api/order/notifications/clear/$userId');
  static Uri orderNotificationDelete(String notificationId) => Uri.parse('$baseUrl/api/order/notifications/item/$notificationId');
  static Uri scheduledNotificationsPending(String userId) =>
      Uri.parse('$baseUrl/api/scheduled-notifications/pending/${Uri.encodeComponent(userId)}');

  // Bill Endpoints
  static Uri get billSubmit => Uri.parse('$baseUrl/api/bill/submit');
  static Uri get billTip => Uri.parse('$baseUrl/api/bill/tip');
  static Uri get billUploadImage => Uri.parse('$baseUrl/api/bill/upload-image');
  static Uri billByOrder(String orderId) => Uri.parse('$baseUrl/api/bill/$orderId');

  // Live Location Tracking Endpoints
  static Uri get trackingUpdate => Uri.parse('$baseUrl/api/tracking/update');
  static Uri trackingByPartner(String partnerId) => Uri.parse('$baseUrl/api/tracking/$partnerId');

  // Address Endpoints
  static Uri addressList(String userId) => Uri.parse('$baseUrl/api/address/list?user_id=$userId');
  static Uri get addressAdd => Uri.parse('$baseUrl/api/address/add');
  static Uri get addressUpdate => Uri.parse('$baseUrl/api/address/update');
  static Uri addressDelete(String addId) => Uri.parse('$baseUrl/api/address/delete/$addId');
  static Uri get addressSetDefault => Uri.parse('$baseUrl/api/address/set-default');

  // Profile & Auth Endpoints
  static Uri get profile => Uri.parse('$baseUrl/api/profile');
  static Uri get profileRegister => Uri.parse('$baseUrl/api/profile/register');
  static Uri get profileLogin => Uri.parse('$baseUrl/api/profile/login');
  static Uri profileByMobile(String mobile) => Uri.parse('$baseUrl/api/profile/$mobile');
  static Uri profileOtp(String mobile) => Uri.parse('$baseUrl/api/profile/otp/$mobile');
  static Uri get profileVerifyOtp => Uri.parse('$baseUrl/api/profile/verify-otp');
  static Uri get profileUpdate => Uri.parse('$baseUrl/api/editp/update');
  static Uri get profileForgotPasswordSendOtp => Uri.parse('$baseUrl/api/profile/forgot-password/send-otp');
  static Uri get profileForgotPasswordVerifyOtp => Uri.parse('$baseUrl/api/profile/forgot-password/verify-otp');
  static Uri get profileForgotPasswordReset => Uri.parse('$baseUrl/api/profile/forgot-password/reset-password');
  static Uri get profileFcmToken => Uri.parse('$baseUrl/api/profile/fcm-token');

  // Delivery Partner Auth & Status Endpoints
  static Uri get partnerRegister => Uri.parse('$baseUrl/api/deliveryperson/register');
  static Uri get partnerLogin => Uri.parse('$baseUrl/api/deliveryperson/login');
  static Uri get partnerAdd => Uri.parse('$baseUrl/api/deliveryperson/add');
  static Uri get registeredDeliveryPersonAdd => Uri.parse('$baseUrl/api/deliveryperson/add');
  static Uri get registeredDeliveryPersons => Uri.parse('$baseUrl/api/deliveryperson/registered/all');
  static Uri get partnerStatus => Uri.parse('$baseUrl/api/deliveryperson/status');
  static Uri get partnerFcmToken => Uri.parse('$baseUrl/api/deliveryperson/fcm-token');
  static Uri partnerById(String id) => Uri.parse('$baseUrl/api/deliveryperson/$id');
  static Uri partnerKycDetails(String dpId) => Uri.parse('$baseUrl/api/getPendingKYC/$dpId');
  static Uri get partnerUpdate => Uri.parse('$baseUrl/api/deliveryperson/update');
  static String partnerPhotoUrl(String id) => '$baseUrl/api/deliveryperson/photo/$id';
  static Uri orderPendingWithParams({String? partnerId, double? latitude, double? longitude}) {
    final query = <String, String>{};
    if (partnerId != null && partnerId.isNotEmpty) query['partner_id'] = partnerId;
    if (latitude != null) query['latitude'] = latitude.toString();
    if (longitude != null) query['longitude'] = longitude.toString();
    return Uri.parse('$baseUrl/api/order/pending').replace(queryParameters: query.isNotEmpty ? query : null);
  }

  // Support Endpoints (Bug Report, Complaint, Feedback)
  static Uri get supportBugReport => Uri.parse('$baseUrl/api/support/bug-report');
  static Uri get supportComplaint => Uri.parse('$baseUrl/api/support/complaint');
  static Uri get supportFeedback => Uri.parse('$baseUrl/api/support/feedback');

  // Offer Banner Endpoints
  static Uri get bannerActive => Uri.parse('$baseUrl/api/banner/active');
  static Uri get bannerUpload => Uri.parse('$baseUrl/api/banner/upload');
  static Uri get bannerSlidingActive => Uri.parse('$baseUrl/api/banner/sliding/active');
  static Uri get bannerWaitingActive => Uri.parse('$baseUrl/api/banner/waiting/active');
  static Uri get quickCravingsActive => Uri.parse('$baseUrl/api/quick-cravings/active');
  static Uri get preferredHotelsActive => Uri.parse('$baseUrl/api/preferred-hotels/active');
  static Uri get foodSuggestionsActive => Uri.parse('$baseUrl/api/food-suggestions/active');

  // App Operational Schedule Endpoint (Store Online / Offline Window)
  static Uri get scheduleStatus => Uri.parse('$baseUrl/api/app-schedule/status');
  static Uri scheduleStatusFor({String? userId, String? phone}) {
    final query = <String, String>{};
    if (userId != null && userId.trim().isNotEmpty) {
      query['user_id'] = userId.trim();
    }
    if (phone != null && phone.trim().isNotEmpty) {
      query['phone'] = phone.trim();
    }
    return Uri.parse('$baseUrl/api/app-schedule/status').replace(
      queryParameters: query.isNotEmpty ? query : null,
    );
  }

  // App Version & Forced Update Check Endpoint
  static Uri appVersionStatus({String? version, int? build}) {
    final query = <String, String>{};
    if (version != null && version.isNotEmpty) query['version'] = version;
    if (build != null && build > 0) query['build'] = build.toString();
    return Uri.parse('$baseUrl/api/app-version/status').replace(
      queryParameters: query.isNotEmpty ? query : null,
    );
  }
}
