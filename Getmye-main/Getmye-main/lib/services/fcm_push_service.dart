import 'dart:async';
import 'dart:convert';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../api_config.dart';
import 'app_notification_service.dart';
import 'socket_service.dart';

/// Top-level background handler invoked when an FCM message arrives while the
/// app is in background or terminated.
/// Note: OS already displays `notification` payloads on the configured channel
/// (`getmye_alerts_v2` / `getmye_order_alarm_high_v7`) even if app is killed.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp();
    debugPrint('📩 [FCM Background] type=${message.data['type']} id=${message.messageId}');
  } catch (e) {
    debugPrint('⚠️ [FCM Background] init error: $e');
  }
}

class FcmPushService {
  FcmPushService._();

  static bool _isInitialized = false;
  static bool _isFirebaseReady = false;
  static bool _hasSyncedToken = false;
  static String? _cachedToken;
  static StreamSubscription<String>? _tokenRefreshSub;
  static StreamSubscription<RemoteMessage>? _onMessageSub;
  static StreamSubscription<RemoteMessage>? _onMessageOpenedSub;

  static const String _lastSyncedKeyPrefs = 'fcm_last_synced_signature';

  /// True once this logged-in session has successfully registered an FCM token
  /// with the backend. Used to suppress duplicate background/scheduled local popups.
  static bool get hasSyncedToken => _hasSyncedToken;

  static Future<void> init() async {
    if (_isInitialized || kIsWeb) return;
    _isInitialized = true;

    try {
      await Firebase.initializeApp();
      _isFirebaseReady = true;
    } catch (e) {
      debugPrint('⚠️ [FCM] Firebase.initializeApp failed (non-fatal): $e');
      return;
    }

    try {
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

      final messaging = FirebaseMessaging.instance;
      await messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );

      // Keep foreground handling clean so Socket.IO + local notifications don't duplicate
      await messaging.setForegroundNotificationPresentationOptions(
        alert: false,
        badge: true,
        sound: false,
      );

      _cachedToken = await messaging.getToken();
      await syncTokenWithBackend();

      _tokenRefreshSub?.cancel();
      _tokenRefreshSub = messaging.onTokenRefresh.listen((newToken) {
        _cachedToken = newToken;
        syncTokenWithBackend(force: true, overrideToken: newToken);
      });

      _onMessageSub?.cancel();
      _onMessageSub = FirebaseMessaging.onMessage.listen(_handleForegroundMessage);

      _onMessageOpenedSub?.cancel();
      _onMessageOpenedSub = FirebaseMessaging.onMessageOpenedApp.listen(_handleNotificationOpen);

      final initialMessage = await messaging.getInitialMessage();
      if (initialMessage != null) {
        unawaited(_handleNotificationOpen(initialMessage));
      }

      debugPrint('✅ [FCM] FcmPushService initialized');
    } catch (e) {
      debugPrint('⚠️ [FCM] FcmPushService init error (non-fatal): $e');
    }
  }

  static Future<void> _handleForegroundMessage(RemoteMessage message) async {
    final data = message.data;
    final type = (data['type'] ?? '').toString().toLowerCase().trim();
    debugPrint('📩 [FCM Foreground] type=$type');

    // Socket.IO handles live foreground events without duplicates.
    // Still check order status on terminal pushes ('delivered' / 'cancelled') in case socket missed/lagged during peak load.
    final bool isTerminalPush = type == 'delivered' || type == 'cancelled';
    if (SocketService.instance.isConnected && !isTerminalPush) return;

    if (type == 'partner_new_order' || type == 'partner_order_cancelled') {
      await AppNotificationService.checkAndNotifyPendingOrders();
    } else if (type == 'chat_message') {
      await AppNotificationService.checkAndNotifyNewMessages();
    } else if (type == 'partner_available') {
      AppNotificationService.resetWaitingNotifThrottle();
      await AppNotificationService.checkAndNotifyCustomerOrderStatus();
    } else if (type == 'admin_scheduled') {
      await AppNotificationService.showNotification(
        id: (data['notification_id'] ?? '').toString().isNotEmpty
            ? (data['notification_id'].toString().hashCode & 0x7fffffff)
            : (DateTime.now().millisecondsSinceEpoch % 100000),
        title: (data['title'] ?? message.notification?.title ?? 'Getmye Update').toString(),
        body: (data['body'] ?? message.notification?.body ?? '').toString(),
      );
    } else {
      await AppNotificationService.checkAndNotifyCustomerOrderStatus();
    }
  }

  static Future<void> _handleNotificationOpen(RemoteMessage message) async {
    try {
      final data = Map<String, dynamic>.from(message.data);
      final type = (data['type'] ?? '').toString().toLowerCase().trim();
      debugPrint('🔔 [FCM Opened] type=$type');

      if (type == 'partner_available') {
        Map<String, dynamic> snapshot = {};
        final rawSnap = data['order_snapshot'];
        if (rawSnap is String && rawSnap.trim().startsWith('{')) {
          try {
            final decoded = jsonDecode(rawSnap);
            if (decoded is Map) {
              snapshot = Map<String, dynamic>.from(decoded);
            }
          } catch (_) {}
        } else if (rawSnap is Map) {
          snapshot = Map<String, dynamic>.from(rawSnap);
        }

        await AppNotificationService.persistPartnerAvailablePrompt({
          'type': 'partner_available',
          'notification_id': (data['notification_id'] ?? '').toString(),
          'title': (data['title'] ?? message.notification?.title ?? '🛵 Delivery Partner Available Now!').toString(),
          'message': (data['body'] ?? message.notification?.body ?? '').toString(),
          'order_id': (data['order_id'] ?? '').toString(),
          'order_snapshot': snapshot,
        }, emitStream: true);
        AppNotificationService.navigatorKey?.currentState?.popUntil((route) => route.isFirst);
      } else if (type == 'partner_new_order') {
        await AppNotificationService.checkAndNotifyPendingOrders();
      } else {
        await AppNotificationService.checkAndNotifyCustomerOrderStatus();
      }
    } catch (e) {
      debugPrint('⚠️ [FCM] open handler error: $e');
    }
  }

  static Future<void> syncTokenWithBackend({
    bool force = false,
    String? overrideToken,
  }) async {
    if (kIsWeb || !_isFirebaseReady) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final bool isLoggedIn = prefs.getBool('is_logged_in') ?? false;
      if (!isLoggedIn) return;

      final token = (overrideToken ?? _cachedToken ?? await FirebaseMessaging.instance.getToken() ?? '').trim();
      if (token.isEmpty) return;
      _cachedToken = token;

      final String accountType = (prefs.getString('account_type') ?? 'customer').trim().toLowerCase();

      if (accountType == 'partner') {
        final partnerId = (prefs.getString('d_id') ??
                prefs.getString('partner_id') ??
                prefs.getString('active_order_partner_id') ??
                '')
            .trim();
        final mobile = (prefs.getString('d_phone') ?? prefs.getString('partner_phone') ?? '').trim();
        if (partnerId.isEmpty && mobile.isEmpty) return;

        final signature = 'partner:$partnerId:$mobile:$token';
        if (!force && prefs.getString(_lastSyncedKeyPrefs) == signature) {
          _hasSyncedToken = true;
          return;
        }

        final res = await http
            .post(
              ApiConfig.partnerFcmToken,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'partner_id': partnerId,
                'mobile_number': mobile,
                'fcm_token': token,
              }),
            )
            .timeout(const Duration(seconds: 6));
        if (res.statusCode == 200) {
          await prefs.setString(_lastSyncedKeyPrefs, signature);
          _hasSyncedToken = true;
          debugPrint('✅ [FCM] Synced partner token for $partnerId');
        }
      } else {
        final userId = (prefs.getString('user_id') ?? '').trim();
        final mobile = (prefs.getString('mobile_number') ?? '').trim();
        if (userId.isEmpty && mobile.isEmpty) return;

        final signature = 'customer:$userId:$mobile:$token';
        if (!force && prefs.getString(_lastSyncedKeyPrefs) == signature) {
          _hasSyncedToken = true;
          return;
        }

        final res = await http
            .post(
              ApiConfig.profileFcmToken,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'user_id': userId,
                'mobile_number': mobile,
                'fcm_token': token,
              }),
            )
            .timeout(const Duration(seconds: 6));
        if (res.statusCode == 200) {
          await prefs.setString(_lastSyncedKeyPrefs, signature);
          _hasSyncedToken = true;
          debugPrint('✅ [FCM] Synced customer token for $userId');
        }
      }
    } catch (e) {
      debugPrint('⚠️ [FCM] syncTokenWithBackend error (non-fatal): $e');
    }
  }

  static Future<void> unregisterTokenBeforeLogout({
    required String accountType,
    String accountId = '',
  }) async {
    _hasSyncedToken = false;
    if (kIsWeb || !_isFirebaseReady) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = (_cachedToken ?? await FirebaseMessaging.instance.getToken() ?? '').trim();
      await prefs.remove(_lastSyncedKeyPrefs);
      if (token.isEmpty) return;

      final isPartner = accountType.trim().toLowerCase() == 'partner';
      final uri = isPartner ? ApiConfig.partnerFcmToken : ApiConfig.profileFcmToken;
      final body = isPartner
          ? {'partner_id': accountId, 'fcm_token': token}
          : {'user_id': accountId, 'fcm_token': token};

      await http
          .delete(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
  }
}
