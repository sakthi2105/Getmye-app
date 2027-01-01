import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;
import '../api_config.dart';
import 'alarm_service.dart';
import 'fcm_push_service.dart';
import 'socket_service.dart';

class AppNotificationService {
  static final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();
  static bool _isInitialized = false;
  static GlobalKey<NavigatorState>? navigatorKey;

  static final StreamController<Map<String, dynamic>>
  _partnerAvailableStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static Stream<Map<String, dynamic>> get partnerAvailableStream =>
      _partnerAvailableStreamController.stream;

  // Track chat state so notifications don't spam if user is actively looking at the chat sheet
  static bool isChatOpen = false;
  static String? activeChatOrderId;
  static bool isPartnerDashboardActive = false;
  static bool isAppInForeground = true;
  static bool _socketListenersAttached = false;
  // Shared guard so PaymentPage and HomePage never stack duplicate completion screens
  // and whichever listener receives 'delivered' first always shows the screen immediately.
  static String? lastDeliveredScreenOrderId;

  static Timer? _globalChatPollingTimer;
  static int _lastCustomerNotifPollMs = 0;

  static void resetWaitingNotifThrottle() {
    _lastCustomerNotifPollMs = 0;
  }

  static const String _pendingPromptPrefsKey =
      'pending_partner_available_prompt';
  static const String _shownNotifIdsPrefsKey =
      'shown_partner_available_notif_ids';
  static const String _shownOrderIdsPrefsKey =
      'shown_partner_available_order_ids';
  static const String _shownIstDatePrefsKey =
      'partner_available_shown_ist_date';

  static String _todayIstDateKey() {
    final ist = DateTime.now().toUtc().add(
      const Duration(hours: 5, minutes: 30),
    );
    final y = ist.year.toString().padLeft(4, '0');
    final m = ist.month.toString().padLeft(2, '0');
    final d = ist.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  static Future<bool> hasShownPartnerAvailablePrompt({
    String notificationId = '',
    String orderId = '',
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final String shownDate = prefs.getString(_shownIstDatePrefsKey) ?? '';
      if (shownDate == _todayIstDateKey()) {
        return true;
      }
      final shownNotifs = prefs.getStringList(_shownNotifIdsPrefsKey) ?? const [];
      final shownOrders = prefs.getStringList(_shownOrderIdsPrefsKey) ?? const [];
      final n = notificationId.trim();
      final o = orderId.trim();
      if (n.isNotEmpty && shownNotifs.contains(n)) return true;
      if (o.isNotEmpty && shownOrders.contains(o)) return true;
    } catch (_) {}
    return false;
  }

  static Future<void> markPartnerAvailablePromptShown({
    String notificationId = '',
    String orderId = '',
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_shownIstDatePrefsKey, _todayIstDateKey());
      final n = notificationId.trim();
      final o = orderId.trim();
      if (n.isNotEmpty) {
        final shownNotifs = List<String>.from(
          prefs.getStringList(_shownNotifIdsPrefsKey) ?? const [],
        );
        if (!shownNotifs.contains(n)) {
          shownNotifs.add(n);
          if (shownNotifs.length > 50) {
            shownNotifs.removeRange(0, shownNotifs.length - 50);
          }
          await prefs.setStringList(_shownNotifIdsPrefsKey, shownNotifs);
        }
      }
      if (o.isNotEmpty) {
        final shownOrders = List<String>.from(
          prefs.getStringList(_shownOrderIdsPrefsKey) ?? const [],
        );
        if (!shownOrders.contains(o)) {
          shownOrders.add(o);
          if (shownOrders.length > 50) {
            shownOrders.removeRange(0, shownOrders.length - 50);
          }
          await prefs.setStringList(_shownOrderIdsPrefsKey, shownOrders);
        }
      }
    } catch (_) {}
  }

  static Future<void> persistPartnerAvailablePrompt(
    Map<String, dynamic> notifData, {
    bool emitStream = true,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final Map<String, dynamic> snapshot =
          notifData['order_snapshot'] is Map
              ? Map<String, dynamic>.from(notifData['order_snapshot'] as Map)
              : <String, dynamic>{};

      final String notifId =
          (notifData['notification_id'] ?? '').toString().trim();
      final String rawOrderId =
          (snapshot['order_id'] ?? notifData['order_id'] ?? '').toString().trim();

      if (await hasShownPartnerAvailablePrompt(
        notificationId: notifId,
        orderId: rawOrderId,
      )) {
        return;
      }

      final String itemName =
          (snapshot['item_name'] ??
                  notifData['item_name'] ??
                  prefs.getString('waiting_last_item_name') ??
                  '')
              .toString()
              .trim();
      final String budget =
          (snapshot['budget'] ??
                  notifData['budget'] ??
                  prefs.getString('waiting_last_budget') ??
                  '')
              .toString()
              .trim();
      final String qty =
          (snapshot['quantity'] ??
                  notifData['quantity'] ??
                  prefs.getString('waiting_last_quantity') ??
                  '1')
              .toString()
              .trim();
      final String orderId =
          (snapshot['order_id'] ??
                  notifData['order_id'] ??
                  prefs.getString('waiting_last_order_id') ??
                  '')
              .toString()
              .trim();
      final String address =
          (snapshot['delivery_address'] ??
                  notifData['delivery_address'] ??
                  prefs.getString('waiting_last_address') ??
                  '')
              .toString()
              .trim();
      final bool isWelcomeOffer =
          snapshot['is_welcome_offer'] == true ||
          notifData['is_welcome_offer'] == true ||
          (prefs.getBool('waiting_last_is_welcome_offer') ?? false);

      if (itemName.isNotEmpty) {
        await prefs.setString('waiting_last_item_name', itemName);
      }
      if (budget.isNotEmpty) {
        await prefs.setString('waiting_last_budget', budget);
      }
      if (qty.isNotEmpty) {
        await prefs.setString('waiting_last_quantity', qty);
      }
      if (orderId.isNotEmpty) {
        await prefs.setString('waiting_last_order_id', orderId);
      }
      if (address.isNotEmpty) {
        await prefs.setString('waiting_last_address', address);
      }
      await prefs.setBool('waiting_last_is_welcome_offer', isWelcomeOffer);

      final Map<String, dynamic> promptPayload = {
        'type': 'partner_available',
        'notification_id': (notifData['notification_id'] ?? '').toString(),
        'title':
            (notifData['title'] ?? '🛵 Delivery Partner Available Now!')
                .toString(),
        'message':
            (notifData['message'] ??
                    'A delivery partner is now available! Would you like to continue your previous order?')
                .toString(),
        'order_id': orderId,
        'item_name': itemName,
        'budget': budget,
        'quantity': qty,
        'delivery_address': address,
        'is_welcome_offer': isWelcomeOffer,
        'saved_at': DateTime.now().millisecondsSinceEpoch,
      };

      await prefs.setString(_pendingPromptPrefsKey, jsonEncode(promptPayload));
      if (emitStream) {
        _partnerAvailableStreamController.add(promptPayload);
      }
    } catch (e) {
      debugPrint("⚠️ Error persisting partner available prompt: $e");
    }
  }

  static Future<void> _handleNotificationTap(String? payload) async {
    debugPrint("🔔 Notification clicked with payload: $payload");
    if (payload == null || payload.trim().isEmpty) return;
    try {
      Map<String, dynamic>? parsed;
      if (payload.trim().startsWith('{')) {
        final decoded = jsonDecode(payload);
        if (decoded is Map) {
          parsed = Map<String, dynamic>.from(decoded);
        }
      } else if (payload.contains('partner_available')) {
        parsed = {'type': 'partner_available'};
      }

      if (parsed != null &&
          (parsed['type'] == 'partner_available' ||
              payload.contains('partner_available'))) {
        await persistPartnerAvailablePrompt(parsed, emitStream: true);
        navigatorKey?.currentState?.popUntil((route) => route.isFirst);
      }
    } catch (e) {
      debugPrint("⚠️ Notification tap parse error: $e");
    }
  }

  static Future<void> init() async {
    if (_isInitialized) return;
    try {
      tz.initializeTimeZones();
      tz.setLocalLocation(tz.getLocation('Asia/Kolkata'));
      const AndroidInitializationSettings androidSettings =
          AndroidInitializationSettings('@drawable/ic_notification');
      const DarwinInitializationSettings iosSettings =
          DarwinInitializationSettings(
            requestAlertPermission: true,
            requestBadgePermission: true,
            requestSoundPermission: true,
          );
      const InitializationSettings initSettings = InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      );

      await _notificationsPlugin.initialize(
        initSettings,
        onDidReceiveNotificationResponse: (NotificationResponse response) {
          _handleNotificationTap(response.payload);
        },
      );

      try {
        final launchDetails =
            await _notificationsPlugin.getNotificationAppLaunchDetails();
        if (launchDetails?.didNotificationLaunchApp == true) {
          await _handleNotificationTap(
            launchDetails?.notificationResponse?.payload,
          );
        }
      } catch (_) {}

      final androidPlugin =
          _notificationsPlugin
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >();
      await androidPlugin?.requestNotificationsPermission();

      const AndroidNotificationChannel channel = AndroidNotificationChannel(
        'getmye_alerts_v2',
        'Getmye Alerts',
        description: 'Real-time alerts for orders, chat, and sign-in OTP',
        importance: Importance.max,
        playSound: true,
        enableVibration: true,
      );
      await androidPlugin?.createNotificationChannel(channel);

      // Clean up previous channel IDs so Android updates sound and importance cleanly
      try {
        await androidPlugin?.deleteNotificationChannel(
          'getmye_orders_emergency_channel_v3',
        );
        await androidPlugin?.deleteNotificationChannel(
          'getmye_orders_emergency_channel_v2',
        );
      } catch (_) {}

      final AndroidNotificationChannel
      orderChannel = AndroidNotificationChannel(
        'getmye_order_alarm_high_v7',
        '🚨 New Order Alerts & Alarm',
        description:
            'Loud alarm, vibration, and banner for incoming delivery orders',
        importance: Importance.max,
        playSound: true,
        enableVibration: true,
        vibrationPattern: Int64List.fromList([0, 1000, 500, 1000, 500, 1000]),
        sound: const RawResourceAndroidNotificationSound('order_alarm'),
        audioAttributesUsage: AudioAttributesUsage.alarm,
      );
      await androidPlugin?.createNotificationChannel(orderChannel);

      _isInitialized = true;
      debugPrint(
        "✅ AppNotificationService initialized successfully with permissions",
      );
    } catch (e) {
      debugPrint("⚠️ AppNotificationService init error: $e");
    }
  }

  static Future<void> showNotification({
    required int id,
    required String title,
    required String body,
    String? payload,
    String? tag,
  }) async {
    try {
      if (!_isInitialized) {
        await init();
      }

      final AndroidNotificationDetails androidDetails =
          AndroidNotificationDetails(
            'getmye_alerts_v2',
            'Getmye Alerts',
            channelDescription:
                'Real-time alerts for orders, chat, and sign-in OTP',
            importance: Importance.max,
            priority: Priority.high,
            visibility: NotificationVisibility.public,
            playSound: true,
            enableVibration: true,
            icon: '@drawable/ic_notification',
            color: const Color(0xFF142B4A),
            largeIcon: DrawableResourceAndroidBitmap('ic_getmye_logo'),
            styleInformation: BigTextStyleInformation(body),
            tag: (tag != null && tag.isNotEmpty) ? tag : null,
          );

      const DarwinNotificationDetails iosDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      );

      final NotificationDetails platformDetails = NotificationDetails(
        android: androidDetails,
        iOS: iosDetails,
      );

      final int effectiveId = (tag != null && tag.isNotEmpty) ? 0 : id;
      await _notificationsPlugin.show(
        effectiveId,
        title,
        body,
        platformDetails,
        payload: payload,
      );
    } catch (e) {
      debugPrint("⚠️ Error showing notification: $e");
    }
  }

  // 1. Sign-In OTP Notification (shown on target device)
  static Future<void> showOtpNotification(
    String otp, {
    String? targetMobile,
  }) async {
    final subText =
        targetMobile != null && targetMobile.isNotEmpty
            ? "Your OTP for +91 $targetMobile is $otp"
            : "Your GETMYE verification code is $otp";
    await showNotification(
      id: 1001,
      title: '🔐 GETMYE Sign-In OTP',
      body: '$subText. Valid for 5 minutes. Do not share.',
    );
  }

  // 2. Chat Message Notification (Customer & Delivery Partner)
  static Future<void> showChatMessageNotification({
    required String senderName,
    required String message,
  }) async {
    final uniqueId = DateTime.now().millisecondsSinceEpoch % 100000;
    await showNotification(
      id: uniqueId,
      title: '💬 Message from $senderName',
      body: message,
    );
  }

  // 3. Customer / Admin Order Cancelled Notification for Delivery Partner
  static Future<void> showOrderCancelledNotification({
    required String orderId,
    String? reason,
    String? cancelledBy,
  }) async {
    final bool isAdminCancel =
        (cancelledBy ?? '').trim().toLowerCase() == 'admin' ||
        (reason ?? '').toLowerCase().contains('cancelled by admin');
    final rText =
        reason != null && reason.trim().isNotEmpty
            ? "Reason: $reason"
            : (isAdminCancel ? "Order was cancelled by admin" : "Order was cancelled by customer");
    await showNotification(
      id: 3003,
      title: isAdminCancel ? '🚨 Order Cancelled by Admin!' : '🚨 Order Cancelled!',
      body: isAdminCancel
          ? 'Order $orderId was cancelled by admin. $rText'
          : 'Order $orderId has been cancelled. $rText',
      tag: 'partner_cancel_$orderId',
    );
  }

  // 3b. Delivery Partner Accepted Order Notification for Customer
  static Future<void> showOrderAcceptedNotification({
    required String orderId,
    required String partnerName,
    String? partnerPhone,
    bool isQueued = false,
  }) async {
    final phoneInfo =
        (partnerPhone != null && partnerPhone.trim().isNotEmpty)
            ? " (Contact: $partnerPhone)"
            : "";
    await showNotification(
      id: 2002,
      title:
          isQueued
              ? '🛵 Delivery Partner Assigned!'
              : '🎉 Delivery Partner Assigned!',
      body:
          isQueued
              ? '$partnerName$phoneInfo has been assigned to your order #$orderId. Please wait until their previous order is completed.'
              : '$partnerName$phoneInfo has accepted your order #$orderId and is heading to the store.',
      payload: 'order:$orderId',
      tag: 'order_accepted_$orderId',
    );
  }

  // Price range notification disabled per user requirement (only accept, bill, payment success allowed)
  static Future<void> showPriceRangeAcknowledgementNotification({
    required String orderId,
    required String priceRange,
    String? partnerName,
  }) async {
    // No-op
    return;
  }

  // 3d. Store Bill Acknowledgement / Upload Notification for Customer
  static Future<void> showBillAcknowledgementNotification({
    required String orderId,
    String? partnerName,
    double? grandTotal,
    int? itemCount,
  }) async {
    final pName =
        (partnerName != null && partnerName.trim().isNotEmpty)
            ? partnerName
            : "Delivery Partner";
    final amountText =
        (grandTotal != null && grandTotal > 0)
            ? " (₹${grandTotal.toStringAsFixed(0)})"
            : "";
    final itemsText =
        (itemCount != null && itemCount > 0)
            ? " with $itemCount item${itemCount > 1 ? 's' : ''}"
            : "";

    await showNotification(
      id: 2004,
      title: '🧾 Order Confirmed & Bill Sent$amountText',
      body:
          '$pName has confirmed your order and sent the bill$amountText$itemsText for Order #$orderId. Tap to verify and proceed to pay!',
      payload: 'bill:$orderId',
      tag: 'bill_sent_$orderId',
    );
  }

  // 3f. Payment Successful Notification for Customer
  static Future<void> showPaymentSuccessNotification({
    required String orderId,
    required double amount,
    String? otp,
    String? partnerName,
    String? paymentMethod,
  }) async {
    final methodStr =
        (paymentMethod != null && paymentMethod.trim().isNotEmpty)
            ? " via $paymentMethod"
            : "";
    final otpStr =
        (otp != null && otp.trim().isNotEmpty)
            ? " Share Delivery OTP $otp with your partner upon food arrival."
            : " Your delivery partner will hand over your order shortly.";

    await showNotification(
      id: 2006,
      title: '✅ Payment Successful: ₹${amount.toStringAsFixed(0)}',
      body:
          'Payment of ₹${amount.toStringAsFixed(0)}$methodStr was successful for Order #$orderId.$otpStr',
      payload: 'payment_success:$orderId',
      tag: 'payment_success_$orderId',
    );
  }

  // 3g. Order Delivered Notification for Customer
  static Future<void> showOrderDeliveredCustomerNotification({
    required String orderId,
    String? partnerName,
  }) async {
    final pName =
        (partnerName != null && partnerName.trim().isNotEmpty)
            ? partnerName
            : "Delivery Partner";
    await showNotification(
      id: 2005,
      title: '🎉 Order Delivered Successfully!',
      body:
          '$pName has delivered your order #$orderId. Enjoy your meal! Thank you for choosing GETMYE.',
      payload: 'delivered:$orderId',
      tag: 'delivered_$orderId',
    );
  }

  // 3h. Order Delivered Notification for Delivery Partner
  static Future<void> showOrderDeliveredPartnerNotification({
    required String orderId,
    String? customerName,
  }) async {
    final cName =
        (customerName != null && customerName.trim().isNotEmpty)
            ? " to $customerName"
            : "";
    await showNotification(
      id: 3006,
      title: '✅ Delivery Completed!',
      body: 'Order #$orderId has been successfully delivered$cName. Great job!',
      payload: 'partner_delivered:$orderId',
    );
  }

  // 3e. Customer Price Range Response Notification
  static Future<void> showCustomerAckResponseNotification({
    required String orderId,
    required bool isAccepted,
    String? reason,
  }) async {
    if (isAccepted) {
      await showNotification(
        id: 3004,
        title: '✅ Customer Accepted Price Range!',
        body:
            'Customer approved your price acknowledgement for Order #$orderId. You can now proceed to purchase.',
        payload: 'ack_accepted:$orderId',
      );
    } else {
      final rText =
          (reason != null && reason.trim().isNotEmpty)
              ? reason
              : 'Customer declined the price range acknowledgement';
      await showNotification(
        id: 3005,
        title: '❌ Acknowledgement Declined by Customer',
        body: 'Order #$orderId: $rText.',
        payload: 'ack_declined:$orderId',
      );
    }
  }

  static Future<void> checkAndNotifyCollectedItems({
    required String orderId,
    required List items,
    String? partnerName,
  }) async {
    // Disabled per user request: only order accept, bill upload, and payment success notifications are sent
    return;
  }

  static String? _activeIncomingOrderNotifId;

  // 4. Incoming Delivery Order Alert Notification (Maximum priority, alarm sound & banner)
  static Future<void> showIncomingOrderNotification({
    required String orderId,
    String? item,
    String? customerName,
    String? address,
    double? budget,
    bool isOffer = false,
  }) async {
    try {
      // Strict 60s queue cooldown guard: never display incoming order notification during cooldown
      final prefs = await SharedPreferences.getInstance();
      final cooldownUntilMs =
          prefs.getInt('partner_next_order_cooldown_until_ms') ?? 0;
      if (cooldownUntilMs > 0 &&
          DateTime.now().millisecondsSinceEpoch < cooldownUntilMs) {
        return;
      }

      // Avoid repeating notification sound/banner every 2-5s for the exact same active order
      if (orderId.isNotEmpty && _activeIncomingOrderNotifId == orderId) {
        return;
      }

      if (!_isInitialized) {
        await init();
      }

      _activeIncomingOrderNotifId = orderId;

      final bodyBuffer = StringBuffer();
      if (item != null && item.isNotEmpty) {
        bodyBuffer.write("Item: $item");
      }
      if (budget != null && budget > 0) {
        bodyBuffer.write(" (₹${budget.toStringAsFixed(0)})");
      }
      if (customerName != null && customerName.isNotEmpty) {
        bodyBuffer.write(" • $customerName");
      }
      if (address != null && address.isNotEmpty) {
        bodyBuffer.write("\n📍 $address");
      }
      bodyBuffer.write(
        isOffer
            ? "\n🎁 New Offer Order waiting! Tap to accept now."
            : "\n⚡ New regular order waiting! Tap to accept now.",
      );

      final AndroidNotificationDetails
      orderAlarmDetails = AndroidNotificationDetails(
        'getmye_order_alarm_high_v7',
        '🚨 New Order Alerts & Alarm',
        channelDescription:
            'Loud alarm, vibration, and banner for incoming delivery orders',
        importance: Importance.max,
        priority: Priority.max,
        sound: const RawResourceAndroidNotificationSound('order_alarm'),
        playSound: true,
        enableVibration: true,
        vibrationPattern: Int64List.fromList([0, 1000, 500, 1000, 500, 1000]),
        fullScreenIntent: true,
        ongoing: true,
        autoCancel: false,
        onlyAlertOnce: true,
        category: AndroidNotificationCategory.alarm,
        visibility: NotificationVisibility.public,
        ticker: isOffer ? '🎁 NEW OFFER ORDER!' : '🚨 NEW DELIVERY ORDER!',
        audioAttributesUsage: AudioAttributesUsage.alarm,
        icon: '@drawable/ic_notification',
        color: isOffer ? const Color(0xFFD97706) : const Color(0xFF142B4A),
        largeIcon: DrawableResourceAndroidBitmap('ic_getmye_logo'),
        styleInformation: BigTextStyleInformation(bodyBuffer.toString()),
        tag: 'new_order_$orderId',
      );

      const DarwinNotificationDetails iosDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
        sound: 'order_alarm.mp3',
        interruptionLevel: InterruptionLevel.timeSensitive,
      );

      final NotificationDetails platformDetails = NotificationDetails(
        android: orderAlarmDetails,
        iOS: iosDetails,
      );

      await _notificationsPlugin.show(
        0,
        isOffer
            ? '🎁 NEW OFFER ORDER: #$orderId'
            : '🚨 NEW REGULAR ORDER: #$orderId',
        bodyBuffer.toString(),
        platformDetails,
        payload: 'order:$orderId',
      );
    } catch (e) {
      debugPrint("⚠️ Error showing incoming order notification: $e");
    }
  }

  static Future<void> cancelIncomingOrderNotification({String? orderId}) async {
    final targetId = (orderId != null && orderId.isNotEmpty)
        ? orderId
        : _activeIncomingOrderNotifId;
    final prevActiveId = _activeIncomingOrderNotifId;
    _activeIncomingOrderNotifId = null;
    try {
      if (targetId != null && targetId.isNotEmpty) {
        await _notificationsPlugin.cancel(0, tag: 'new_order_$targetId');
      }
      if (prevActiveId != null &&
          prevActiveId.isNotEmpty &&
          prevActiveId != targetId) {
        await _notificationsPlugin.cancel(0, tag: 'new_order_$prevActiveId');
      }
      await _notificationsPlugin.cancel(999);
    } catch (_) {}
  }

  static Future<void> cancelNotification(int id, {String? tag}) async {
    try {
      await _notificationsPlugin.cancel(id, tag: tag);
    } catch (_) {}
  }

  static bool _isCheckingMessages = false;

  // 4. Global Background Chat Polling System for Both Models (Customer & Partner)
  static void startGlobalChatPolling() {
    attachSocketListeners();
    _globalChatPollingTimer?.cancel();
    _globalChatPollingTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) async {
        // Pure event-driven when Socket.IO is connected; HTTP fallback runs only if socket drops
        if (SocketService.instance.isConnected) return;
        await checkAndNotifyNewMessages();
      },
    );
  }

  // Set of message signature keys that have already shown a system notification
  static final Set<String> _notifiedMessageKeys = {};

  /// Checks whether a message has already been notified on this device.
  /// If NOT, marks it as notified and returns true. If already notified, returns false.
  static Future<bool> shouldNotifyMessage(String uniqueKey) async {
    if (_notifiedMessageKeys.contains(uniqueKey)) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final List<String> saved =
          prefs.getStringList('notified_chat_message_keys') ?? [];
      if (saved.contains(uniqueKey)) {
        _notifiedMessageKeys.add(uniqueKey);
        return false;
      }
      _notifiedMessageKeys.add(uniqueKey);
      saved.add(uniqueKey);
      if (saved.length > 250) {
        saved.removeRange(0, saved.length - 250);
      }
      await prefs.setStringList('notified_chat_message_keys', saved);
      return true;
    } catch (_) {
      return true;
    }
  }

  /// Generates a unique signature for a message
  static String getMessageKey(String orderId, Map msg, int index) {
    final sender = msg['sender']?.toString() ?? '';
    final text = msg['text']?.toString() ?? '';
    final time = msg['time']?.toString() ?? '';
    final timestamp = msg['timestamp']?.toString() ?? '';
    return '${orderId}_${sender}_${index}_${timestamp.isNotEmpty ? timestamp : time}_${text.hashCode}';
  }

  static Future<void> checkAndNotifyNewMessages() async {
    if (_isCheckingMessages) return;
    _isCheckingMessages = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final bool isLoggedIn = prefs.getBool('is_logged_in') ?? false;
      if (!isLoggedIn) return;

      final String accountType = prefs.getString('account_type') ?? 'customer';
      final String? activeOrderId = prefs.getString('active_order_id');
      // If user has no active order in progress, no chat messages exist to poll
      if (activeOrderId == null || activeOrderId.isEmpty) return;

      // Query latest messages for the active order
      final msgRes = await http
          .get(ApiConfig.orderMessages(activeOrderId))
          .timeout(const Duration(seconds: 3));
      if (msgRes.statusCode != 200) return;

      final data = jsonDecode(msgRes.body);
      final List remoteMessages = data['messages'] ?? [];
      if (remoteMessages.isEmpty) return;

      final String countKey =
          'global_last_seen_msg_count_${accountType}_$activeOrderId';
      final int lastSeenCount = prefs.getInt(countKey) ?? -1;

      // First time observing this order in this login session / account:
      // Establish baseline and pre-mark existing messages so NO notifications fire on login!
      if (lastSeenCount == -1) {
        for (int i = 0; i < remoteMessages.length; i++) {
          final m = remoteMessages[i];
          if (m is Map) {
            final key = getMessageKey(activeOrderId, m, i);
            _notifiedMessageKeys.add(key);
          }
        }
        await prefs.setInt(countKey, remoteMessages.length);
        return;
      }

      if (remoteMessages.length > lastSeenCount) {
        for (int i = lastSeenCount; i < remoteMessages.length; i++) {
          final msg = remoteMessages[i];
          if (msg is! Map) continue;
          final sender = msg['sender']?.toString();
          final text = msg['text']?.toString() ?? '';

          if (text.trim().isEmpty) continue;

          // Unique message key for deduplication across restarts and logins
          final key = getMessageKey(activeOrderId, msg, i);
          final canNotify = await shouldNotifyMessage(key);
          if (!canNotify) continue;

          // When FCM token is synced and app is in background, FCM handles chat notifications
          // (avoiding duplicate Socket/polling + FCM alerts).
          if (!isAppInForeground && FcmPushService.hasSyncedToken) {
            continue;
          }

          // 1. Customer receives message from Partner
          if (accountType == 'customer' && sender == 'partner') {
            // Only suppress if user currently has this exact chat sheet open on screen
            if (!isChatOpen || activeChatOrderId != activeOrderId) {
              final pName =
                  prefs.getString('active_order_partner_name') ??
                  'Delivery Partner';
              await showChatMessageNotification(
                senderName: pName,
                message: text,
              );
            }
          }

          // 2. Partner receives message from Customer
          if (accountType == 'partner' && sender == 'customer') {
            // Only suppress if user currently has this exact chat sheet open on screen
            if (!isChatOpen || activeChatOrderId != activeOrderId) {
              final cName =
                  prefs.getString('active_order_customer_name') ?? 'Customer';
              await showChatMessageNotification(
                senderName: cName,
                message: text,
              );
            }
          }
        }

        await prefs.setInt(countKey, remoteMessages.length);
      }
    } catch (_) {
    } finally {
      _isCheckingMessages = false;
    }
  }

  // 5. Global Partner Order Alerts Poller (Guarantees <3s incoming order alerts!)
  static final StreamController<Map<String, dynamic>>
  _newOrderStreamController =
      StreamController<Map<String, dynamic>>.broadcast();
  static Stream<Map<String, dynamic>> get onNewOrderReceived =>
      _newOrderStreamController.stream;

  static final Set<String> _globalKnownOrderIds = {};
  static Timer? _globalPartnerOrderPollingTimer;
  static bool _isPollingPartnerOrders = false;

  static void registerOrderAsKnown(String orderId) {
    if (orderId.isNotEmpty) {
      _globalKnownOrderIds.add(orderId);
    }
  }

  static void attachSocketListeners() {
    if (_socketListenersAttached) return;
    _socketListenersAttached = true;

    SocketService.instance.onConnectionChanged.listen((connected) async {
      if (connected) {
        await checkAndNotifyPendingOrders();
        await checkAndNotifyCustomerOrderStatus();
        await checkAndNotifyNewMessages();
      }
    });

    SocketService.instance.onPartnerNewOrder.listen((payload) async {
      final rawOrder = payload['order'];
      if (rawOrder is! Map) return;
      final order = Map<String, dynamic>.from(rawOrder);
      await _handlePartnerIncomingOrderEvent(order);
    });

    SocketService.instance.onPartnerOrderCancelled.listen((payload) async {
      final orderId = (payload['order_id'] ?? '').toString().trim();
      final cancelledBy = (payload['cancelled_by'] ?? payload['order']?['cancelled_by'] ?? '').toString().trim();
      final reason = (payload['cancel_reason'] ??
              payload['order']?['cancel_reason'] ??
              (cancelledBy.toLowerCase() == 'admin' ? 'Cancelled by admin' : 'Order was cancelled by customer'))
          .toString();
      if (orderId.isEmpty) return;
      final bool wasRinging = AlarmService.isPlaying &&
          (AlarmService.currentAlarmOrderId ?? '').trim().toUpperCase() == orderId.toUpperCase();
      if (wasRinging) {
        AlarmService.stopAlarm();
        AlarmService.silenceOrder(orderId);
      }
      final prefs = await SharedPreferences.getInstance();
      final accountType = prefs.getString('account_type') ?? 'customer';
      final partnerActiveId = (prefs.getString('partner_active_order_id') ?? prefs.getString('active_order_id') ?? '').trim();
      final partnerQueuedId = (prefs.getString('partner_queued_order_id') ?? '').trim();
      final bool wasPartnerActive = accountType == 'partner' &&
          partnerActiveId.isNotEmpty &&
          partnerActiveId.toUpperCase() == orderId.toUpperCase();
      final bool wasPartnerQueued = accountType == 'partner' &&
          ((partnerQueuedId.isNotEmpty && partnerQueuedId.toUpperCase() == orderId.toUpperCase()) ||
           prefs.getString('order_${orderId}_status') == 'queued_accepted');
      if (wasPartnerActive) {
        await prefs.setString('active_order_status', 'cancelled');
        await prefs.remove('partner_active_order_id');
      }
      if (wasPartnerQueued) {
        await prefs.remove('partner_queued_order_id');
        await prefs.remove('order_${orderId}_status');
      }
      if (wasRinging || wasPartnerActive || wasPartnerQueued) {
        await showOrderCancelledNotification(
          orderId: orderId,
          reason: reason,
          cancelledBy: cancelledBy,
        );
      }
    });

    SocketService.instance.onPartnerOrderUnassigned.listen((payload) {
      final orderId = (payload['order_id'] ?? '').toString();
      if (orderId.isEmpty) return;
      if (AlarmService.isPlaying && AlarmService.currentAlarmOrderId == orderId) {
        AlarmService.stopAlarm();
        AlarmService.silenceOrder(orderId);
      }
    });

    SocketService.instance.onOrderMessage.listen((payload) async {
      final orderId = (payload['order_id'] ?? '').toString();
      final rawMsg = payload['message'];
      if (orderId.isEmpty || rawMsg is! Map) return;
      await _handleIncomingSocketChatMessage(orderId, Map<String, dynamic>.from(rawMsg));
    });

    SocketService.instance.onOrderStatusUpdated.listen((payload) async {
      final rawOrder = payload['order'];
      final preloadedOrder =
          rawOrder is Map ? Map<String, dynamic>.from(rawOrder) : null;
      await checkAndNotifyCustomerOrderStatus(preloadedOrder: preloadedOrder);
    });

    SocketService.instance.onCustomerPartnerAvailable.listen((payload) async {
      await checkAndNotifyCustomerOrderStatus();
    });

    SocketService.instance.onCustomerAdminNotification.listen((payload) async {
      await _handleCustomerAdminNotification(payload);
    });
  }

  static final Set<String> _shownAdminNotifIds = <String>{};
  static int _lastAdminNotifPollMs = 0;
  static int _lastGlobalOrderSyncMs = 0;

  static Future<void> _handleCustomerAdminNotification(Map<String, dynamic> payload) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('is_logged_in') ?? false)) return;
      if ((prefs.getString('account_type') ?? 'customer') != 'customer') return;

      final nId = (payload['notification_id'] ?? '').toString().trim();
      final title = (payload['title'] ?? 'Getmye').toString().trim();
      final message = (payload['message'] ?? '').toString().trim();
      if (message.isEmpty && title.isEmpty) return;
      if (nId.isNotEmpty && !_shownAdminNotifIds.add(nId)) return;

      if (isAppInForeground || !FcmPushService.hasSyncedToken) {
        await showNotification(
          id: nId.isNotEmpty ? (nId.hashCode & 0x7fffffff) : (DateTime.now().millisecondsSinceEpoch % 100000),
          title: title.isNotEmpty ? title : 'Getmye Update',
          body: message,
          tag: nId.isNotEmpty ? 'admin_$nId' : null,
        );
      }

      if (nId.isNotEmpty) {
        final userId = prefs.getString('user_id') ?? prefs.getString('mobile_number') ?? '';
        final phone = prefs.getString('mobile_number') ?? '';
        http.post(
          ApiConfig.orderNotificationsMarkRead,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'notification_ids': [nId],
            'user_id': userId,
            'phone': phone,
          }),
        ).timeout(const Duration(seconds: 3)).catchError((_) => http.Response('', 500));
      }
    } catch (_) {}
  }

  static Future<void> _handleIncomingSocketChatMessage(
    String orderId,
    Map<String, dynamic> msg,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('is_logged_in') ?? false)) return;
      final String accountType = prefs.getString('account_type') ?? 'customer';
      final String? activeOrderId = prefs.getString('active_order_id');
      if (activeOrderId == null || activeOrderId != orderId) return;

      final sender = msg['sender']?.toString() ?? '';
      final text = msg['text']?.toString() ?? '';
      if (text.trim().isEmpty) return;

      final key = getMessageKey(orderId, msg, text.hashCode);
      final canNotify = await shouldNotifyMessage(key);
      if (!canNotify) return;

      // In background with active FCM, let FCM display the single chat notification
      if (!isAppInForeground && FcmPushService.hasSyncedToken) return;

      if (accountType == 'customer' && sender == 'partner') {
        if (!isChatOpen || activeChatOrderId != orderId) {
          final pName = prefs.getString('active_order_partner_name') ?? 'Delivery Partner';
          await showChatMessageNotification(senderName: pName, message: text);
        }
      } else if (accountType == 'partner' && sender == 'customer') {
        if (!isChatOpen || activeChatOrderId != orderId) {
          final cName = prefs.getString('active_order_customer_name') ?? 'Customer';
          await showChatMessageNotification(senderName: cName, message: text);
        }
      }
    } catch (_) {}
  }

  static String _canonicalPartnerDigits(String id) {
    final clean = id.trim().toLowerCase();
    if (clean.isEmpty) return '';
    final digits = clean.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isNotEmpty) {
      final stripped = digits.replaceFirst(RegExp(r'^0+'), '');
      return stripped.isNotEmpty ? stripped : '0';
    }
    return '';
  }

  static bool _isPartnerIdEqual(String id1, String id2) {
    final a = id1.trim().toLowerCase();
    final b = id2.trim().toLowerCase();
    if (a.isEmpty || b.isEmpty) return false;
    if (a == b) return true;
    final da = _canonicalPartnerDigits(a);
    final db = _canonicalPartnerDigits(b);
    return da.isNotEmpty && db.isNotEmpty && da == db;
  }

  static const Set<String> _activeOrderStatuses = {
    'accepted',
    'purchasing_food',
    'bill_sent',
    'picked_up',
    'in_transit',
    'queued_accepted',
  };

  static const Set<String> _lateStageStatuses = {
    'bill_sent',
    'picked_up',
    'in_transit',
  };

  static Future<void> _handlePartnerIncomingOrderEvent(Map<String, dynamic> order) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final String accountType = prefs.getString('account_type') ?? 'customer';
      final pId = (prefs.getString('d_id') ?? prefs.getString('partner_id') ?? prefs.getString('active_order_partner_id') ?? '').trim();
      final bool isOnline = prefs.getBool('d_is_online') ?? true;
      if (accountType != 'partner' || !isOnline || pId.isEmpty) return;

      // Strictly block any incoming order alert when partner already has 3 orders
      // or an active order past pre-bill stage.
      final List<String> queuedIds = List<String>.from(
        prefs.getStringList('partner_queued_order_ids') ?? const [],
      );
      final String singleQueuedId = (prefs.getString('partner_queued_order_id') ?? '').trim();
      if (singleQueuedId.isNotEmpty && !queuedIds.contains(singleQueuedId)) {
        queuedIds.add(singleQueuedId);
      }
      final int activeCount = prefs.getInt('partner_active_order_count') ?? 0;
      final String activeStatus = (prefs.getString('active_order_status') ?? '').trim().toLowerCase();
      final int cooldownUntilMs = prefs.getInt('partner_next_order_cooldown_until_ms') ?? 0;
      final bool inAcceptCooldown =
          cooldownUntilMs > 0 && DateTime.now().millisecondsSinceEpoch < cooldownUntilMs;
      if (activeCount >= 3 || _lateStageStatuses.contains(activeStatus) || inAcceptCooldown) {
        AlarmService.stopAlarm();
        return;
      }

      final declinedIds = prefs.getStringList('partner_declined_order_ids') ?? [];
      final partnerActiveId = prefs.getString('partner_active_order_id');
      if (!_isOrderEligibleForPartnerAlert(order, pId, declinedIds, partnerActiveId, partnerQueuedIds: queuedIds)) {
        return;
      }
      _triggerIncomingAlarmAndStream(order);
    } catch (_) {}
  }

  static bool _isOrderEligibleForPartnerAlert(
    Map<String, dynamic> o,
    String pId,
    List<String> declinedIds,
    String? partnerActiveId, {
    List<String>? partnerQueuedIds,
  }) {
    final id = o['order_id']?.toString() ?? '';
    final status = (o['status']?.toString() ?? '').toLowerCase();
    final assignedPartner = (o['current_assigned_partner_id'] ?? '').toString().trim();
    final bool isAssignedToMe = _isPartnerIdEqual(assignedPartner, pId);
    final bool isAlreadyQueued = partnerQueuedIds != null && partnerQueuedIds.contains(id);

    return isAssignedToMe &&
        !declinedIds.contains(id) &&
        !AlarmService.isOrderSilenced(id) &&
        (partnerActiveId == null || partnerActiveId.isEmpty || id != partnerActiveId) &&
        !isAlreadyQueued &&
        status == 'pending';
  }

  static void _triggerIncomingAlarmAndStream(Map<String, dynamic> order) {
    if (!AlarmService.isPlaying) {
      final orderId = order['order_id']?.toString() ?? '';
      final itemName = order['item_name']?.toString() ?? 'Food Order';
      final custName = order['customer_name']?.toString() ?? 'Customer';
      final address = order['delivery_address']?.toString() ?? '';
      final type = (order['order_type'] ?? '').toString().toLowerCase().trim();
      final rawWelcome = order['is_welcome_offer'];
      final bool isOfferOrder =
          rawWelcome == true ||
          rawWelcome?.toString().toLowerCase().trim() == 'true' ||
          type == 'welcome_offer' ||
          type == 'offer' ||
          RegExp(r'welcome\s*offer|crushing\s*offer', caseSensitive: false)
              .hasMatch(itemName);
      final budget =
          (order['budget'] as num?)?.toDouble() ?? (isOfferOrder ? 0.0 : 150.0);

      AlarmService.startAlarm(
        orderId: orderId,
        item: itemName,
        customerName: custName,
        address: address,
        budget: budget,
        isOffer: isOfferOrder,
      );
    }
    _newOrderStreamController.add(Map<String, dynamic>.from(order));
  }

  static void startGlobalPartnerOrderPolling() {
    attachSocketListeners();
    _globalPartnerOrderPollingTimer?.cancel();
    // Pure event-driven when Socket.IO is connected; fallback polls every 3s only when socket drops
    _globalPartnerOrderPollingTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) async {
        if (SocketService.instance.isConnected) return;
        await checkAndNotifyPendingOrders();
      },
    );
  }

  static Future<void> checkAndNotifyPendingOrders() async {
    if (_isPollingPartnerOrders) return;
    _isPollingPartnerOrders = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final String accountType = prefs.getString('account_type') ?? 'customer';
      final hasPartnerSession =
          accountType == 'partner' ||
          (prefs.getString('d_id') != null &&
              prefs.getString('d_id')!.isNotEmpty) ||
          (prefs.getString('d_phone') != null &&
              prefs.getString('d_phone')!.isNotEmpty) ||
          (prefs.getBool('d_is_online') == true);
      if (!hasPartnerSession) return;

      final bool isOnline = prefs.getBool('d_is_online') ?? true;
      if (!isOnline) {
        AlarmService.stopAlarm();
        return;
      }

      final pId =
          (prefs.getString('d_id') ??
                  prefs.getString('partner_id') ??
                  prefs.getString('active_order_partner_id') ??
                  '')
              .trim();
      if (pId.isEmpty) return;
      final uri = Uri.parse('${ApiConfig.orderPending}?partner_id=$pId');
      final res = await http
          .get(uri)
          .timeout(const Duration(milliseconds: 2000));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final List orders = data['orders'] ?? [];
        final List cancelledOrders = data['cancelled_orders'] ?? [];
        final declinedIds =
            prefs.getStringList('partner_declined_order_ids') ?? [];
        final partnerActiveId = prefs.getString('partner_active_order_id');

        // Count active/queued/late-stage orders belonging to this partner
        int activeOrderCount = 0;
        bool hasLateStageOrder = false;
        final List<String> detectedQueuedIds = [];
        for (final raw in orders) {
          if (raw is! Map) continue;
          final st = (raw['status']?.toString() ?? '').toLowerCase().trim();
          if (!_activeOrderStatuses.contains(st)) continue;
          final oPartner = (raw['partner_id'] ?? '').toString().trim();
          if (!_isPartnerIdEqual(oPartner, pId)) continue;
          activeOrderCount++;
          if (st == 'queued_accepted') {
            final qid = (raw['order_id'] ?? '').toString().trim();
            if (qid.isNotEmpty && !detectedQueuedIds.contains(qid)) {
              detectedQueuedIds.add(qid);
            }
          }
          if (_lateStageStatuses.contains(st) || raw['bill_confirmed'] == true) {
            hasLateStageOrder = true;
          }
        }
        await prefs.setInt('partner_active_order_count', activeOrderCount);
        await prefs.setStringList('partner_queued_order_ids', detectedQueuedIds);
        if (detectedQueuedIds.isNotEmpty) {
          await prefs.setString('partner_queued_order_id', detectedQueuedIds.first);
        } else {
          await prefs.remove('partner_queued_order_id');
        }
        final int cooldownRemainingSeconds =
            (data['cooldown_remaining_seconds'] as num?)?.toInt() ?? 0;
        final int nowMs = DateTime.now().millisecondsSinceEpoch;
        final int existingCooldownUntilMs =
            prefs.getInt('partner_next_order_cooldown_until_ms') ?? 0;
        int cooldownUntilMs = existingCooldownUntilMs;
        if (cooldownRemainingSeconds > 0 && activeOrderCount > 0) {
          // Use relative duration from server so device clock skew cannot cut cooldown short
          cooldownUntilMs = nowMs + cooldownRemainingSeconds * 1000;
          await prefs.setInt(
            'partner_next_order_cooldown_until_ms',
            cooldownUntilMs,
          );
        } else if (activeOrderCount == 0 ||
            (cooldownRemainingSeconds <= 0 && nowMs >= existingCooldownUntilMs)) {
          cooldownUntilMs = 0;
          await prefs.remove('partner_next_order_cooldown_until_ms');
        }
        final bool inAcceptCooldown =
            cooldownRemainingSeconds > 0 ||
            (cooldownUntilMs > 0 && nowMs < cooldownUntilMs);

        final bool backendCanAccept = data['can_accept_new_order'] != false;
        final bool canAcceptNewOrder =
            backendCanAccept &&
            activeOrderCount < 3 &&
            !hasLateStageOrder &&
            !inAcceptCooldown;

        // 🚨 1. CANCELLATION DETECTOR: Stop alarm immediately if ringing order is cancelled by customer!
        final ringingId = AlarmService.currentAlarmOrderId;
        if (AlarmService.isPlaying &&
            ringingId != null &&
            ringingId.isNotEmpty) {
          bool isOrderCancelled = false;
          String cancelReason = 'Order was cancelled by customer';
          String? cancelledBy;

          // Check in cancelled_orders list
          for (final co in cancelledOrders) {
            if (co is Map && co['order_id']?.toString() == ringingId) {
              isOrderCancelled = true;
              final r = co['cancel_reason']?.toString();
              if (r != null && r.isNotEmpty) cancelReason = r;
              cancelledBy = co['cancelled_by']?.toString();
              break;
            }
          }

          // Check in orders list
          if (!isOrderCancelled) {
            for (final o in orders) {
              if (o is Map && o['order_id']?.toString() == ringingId) {
                if ((o['status']?.toString() ?? '').toLowerCase() ==
                    'cancelled') {
                  isOrderCancelled = true;
                  final r = o['cancel_reason']?.toString();
                  if (r != null && r.isNotEmpty) cancelReason = r;
                  cancelledBy = o['cancelled_by']?.toString();
                  break;
                }
              }
            }
          }

          // Also check: is it no longer pending in orders? (Timed out, reassigned, or cancelled)
          bool disappearedFromPending = false;
          if (!isOrderCancelled) {
            final stillPending = orders.any(
              (o) =>
                  o is Map &&
                  o['order_id']?.toString() == ringingId &&
                  (o['status']?.toString() ?? '').toLowerCase() == 'pending',
            );
            if (!stillPending) {
              disappearedFromPending = true;
            }
          }

          if (isOrderCancelled || disappearedFromPending) {
            AlarmService.stopAlarm();
            AlarmService.silenceOrder(ringingId);
            if (isOrderCancelled) {
              await showOrderCancelledNotification(
                orderId: ringingId,
                reason: cancelReason,
                cancelledBy: cancelledBy,
              );
            }
          }
        }

        if (!canAcceptNewOrder) {
          await AlarmService.stopAlarm();
          return;
        }

        final unhandledOrders =
            orders.where((o) {
              if (o is! Map) return false;
              return _isOrderEligibleForPartnerAlert(
                Map<String, dynamic>.from(o),
                pId,
                declinedIds,
                partnerActiveId,
                partnerQueuedIds: detectedQueuedIds,
              );
            }).toList();

        // 🚨 Trigger loud alarm for unhandled pending orders
        if (unhandledOrders.isNotEmpty && !AlarmService.isPlaying) {
          final firstOrder = unhandledOrders.first;
          if (firstOrder is Map) {
            _triggerIncomingAlarmAndStream(Map<String, dynamic>.from(firstOrder));
          }
        }
      }
    } catch (e) {
      debugPrint("Global partner orders check error: $e");
    } finally {
      _isPollingPartnerOrders = false;
    }
  }

  // 6. Global Customer Order Status Poller
  static Timer? _globalCustomerOrderPollingTimer;
  static bool _isPollingCustomerOrder = false;

  static void startGlobalCustomerOrderPolling() {
    attachSocketListeners();
    syncPendingScheduledNotifications();
    _checkAdminScheduledNotifications();
    _globalCustomerOrderPollingTimer?.cancel();
    _globalCustomerOrderPollingTimer = Timer.periodic(
      const Duration(milliseconds: 2500),
      (_) async {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - _lastScheduledSyncMs >= 15000) {
          syncPendingScheduledNotifications();
          _checkAdminScheduledNotifications();
        }
        // Pure event-driven when Socket.IO is connected; keep a lightweight 25s safety fallback for active orders
        if (SocketService.instance.isConnected) {
          if (nowMs - _lastGlobalOrderSyncMs < 25000) return;
          _lastGlobalOrderSyncMs = nowMs;
        }
        await checkAndNotifyCustomerOrderStatus();
      },
    );
  }

  static Future<void> _checkAdminScheduledNotifications() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('is_logged_in') ?? false)) return;
      if ((prefs.getString('account_type') ?? 'customer') != 'customer') return;
      final userId = (prefs.getString('user_id') ?? prefs.getString('mobile_number') ?? '').trim();
      final phone = (prefs.getString('mobile_number') ?? '').trim();
      if (userId.isEmpty) return;

      final notifRes = await http
          .get(ApiConfig.orderNotifications(userId, phone: phone))
          .timeout(const Duration(milliseconds: 2500));
      if (notifRes.statusCode != 200) return;

      final notifData = jsonDecode(notifRes.body);
      final notifs = notifData is Map ? notifData['notifications'] : null;
      if (notifs is! List || notifs.isEmpty) return;

      for (final raw in notifs) {
        if (raw is! Map) continue;
        final nType = (raw['type'] ?? '').toString().toLowerCase();
        if (nType == 'admin_scheduled') {
          await _handleCustomerAdminNotification(Map<String, dynamic>.from(raw));
        }
      }
    } catch (_) {}
  }

  static final Set<String> _locallyScheduledIds = <String>{};
  static int _lastScheduledSyncMs = 0;

  /// Fetches upcoming admin-scheduled notifications and registers them with the OS
  /// AlarmManager via zonedSchedule so they fire even if the app is closed.
  static Future<void> syncPendingScheduledNotifications() async {
    if (kIsWeb) return;
    // When FCM is registered for this device, backend delivers scheduled notifications
    // via FCM even when closed — skip local AlarmManager scheduling to prevent duplicates.
    if (FcmPushService.hasSyncedToken) return;
    _lastScheduledSyncMs = DateTime.now().millisecondsSinceEpoch;
    try {
      await init();
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('is_logged_in') ?? false)) return;
      if ((prefs.getString('account_type') ?? 'customer') != 'customer') return;

      final userId = (prefs.getString('user_id') ?? '').trim();
      if (userId.isEmpty) return;

      final res = await http
          .get(ApiConfig.scheduledNotificationsPending(userId))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return;

      final decoded = jsonDecode(res.body);
      final list = decoded is Map ? decoded['notifications'] : null;
      if (list is! List) return;

      final AndroidNotificationDetails androidDetails = AndroidNotificationDetails(
        'getmye_alerts_v2',
        'Getmye Alerts',
        channelDescription: 'Real-time alerts for orders, chat, and sign-in OTP',
        importance: Importance.max,
        priority: Priority.high,
        visibility: NotificationVisibility.public,
        playSound: true,
        enableVibration: true,
        icon: '@drawable/ic_notification',
        color: const Color(0xFF142B4A),
        largeIcon: DrawableResourceAndroidBitmap('ic_getmye_logo'),
      );
      const DarwinNotificationDetails iosDetails = DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      );

      for (final raw in list) {
        if (raw is! Map) continue;
        final scheduleId = (raw['schedule_id'] ?? raw['_id'] ?? '').toString().trim();
        final title = (raw['title'] ?? '').toString().trim();
        final body = (raw['body'] ?? '').toString().trim();
        final scheduledAtRaw = raw['scheduled_at']?.toString();
        if (scheduleId.isEmpty || scheduledAtRaw == null) continue;
        if (_locallyScheduledIds.contains(scheduleId)) continue;

        final dt = DateTime.tryParse(scheduledAtRaw)?.toLocal();
        if (dt == null || !dt.isAfter(DateTime.now())) continue;

        final tzTime = tz.TZDateTime.from(dt, tz.local);
        final notifId = scheduleId.hashCode & 0x7fffffff;
        final NotificationDetails details = NotificationDetails(
          android: AndroidNotificationDetails(
            androidDetails.channelId,
            androidDetails.channelName,
            channelDescription: androidDetails.channelDescription,
            importance: Importance.max,
            priority: Priority.high,
            visibility: NotificationVisibility.public,
            playSound: true,
            enableVibration: true,
            icon: '@drawable/ic_notification',
            color: const Color(0xFF142B4A),
            largeIcon: DrawableResourceAndroidBitmap('ic_getmye_logo'),
            styleInformation: BigTextStyleInformation(body),
          ),
          iOS: iosDetails,
        );
        try {
          await _notificationsPlugin.zonedSchedule(
            notifId,
            title.isNotEmpty ? title : 'Getmye Update',
            body,
            tzTime,
            details,
            androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
            uiLocalNotificationDateInterpretation:
                UILocalNotificationDateInterpretation.absoluteTime,
          );
        } catch (_) {
          await _notificationsPlugin.zonedSchedule(
            notifId,
            title.isNotEmpty ? title : 'Getmye Update',
            body,
            tzTime,
            details,
            androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
            uiLocalNotificationDateInterpretation:
                UILocalNotificationDateInterpretation.absoluteTime,
          );
        }
        _locallyScheduledIds.add(scheduleId);
      }
    } catch (e) {
      debugPrint('⚠️ syncPendingScheduledNotifications error: $e');
    }
  }

  static Future<void> checkAndNotifyCustomerOrderStatus({
    Map<String, dynamic>? preloadedOrder,
  }) async {
    final String preloadedStatus =
        (preloadedOrder?['status'] ?? '').toString().toLowerCase().trim();
    final bool isTerminalPreload =
        preloadedStatus == 'delivered' ||
        preloadedStatus == 'completed' ||
        preloadedStatus == 'cancelled';
    if (_isPollingCustomerOrder && !isTerminalPreload) return;
    if (!isTerminalPreload) _isPollingCustomerOrder = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final bool isLoggedIn = prefs.getBool('is_logged_in') ?? false;
      if (!isLoggedIn) return;

      final String accountType = prefs.getString('account_type') ?? 'customer';
      if (accountType != 'customer') return;

      // Fast-path when Socket.IO already pushed the order payload (no extra HTTP GET needed)
      if (preloadedOrder != null) {
        final String preloadedOrderId =
            (preloadedOrder['order_id'] ?? prefs.getString('active_order_id') ?? '')
                .toString()
                .trim();
        if (preloadedOrderId.isNotEmpty) {
          final st = preloadedStatus;
          final pName =
              (preloadedOrder['partner_name'] != null &&
                      preloadedOrder['partner_name'].toString().trim().isNotEmpty)
                  ? preloadedOrder['partner_name'].toString().trim()
                  : 'Delivery Partner';
          final pPhone =
              (preloadedOrder['partner_phone'] != null &&
                      preloadedOrder['partner_phone'].toString().trim().isNotEmpty)
                  ? preloadedOrder['partner_phone'].toString().trim()
                  : '';

          if (st == 'delivered' || st == 'completed') {
            final bool alreadyNotifiedDelivered =
                prefs.getBool('has_notified_delivered_$preloadedOrderId') ?? false;
            if (!alreadyNotifiedDelivered) {
              await prefs.setBool(
                'has_notified_delivered_$preloadedOrderId',
                true,
              );
              await showOrderDeliveredCustomerNotification(
                orderId: preloadedOrderId,
                partnerName: pName,
              );
            }
            await AlarmService.stopCustomerOrderListeningService();
            return;
          } else if (st == 'cancelled') {
            await AlarmService.stopCustomerOrderListeningService();
            return;
          } else if (st == 'accepted' ||
              st == 'purchasing_food' ||
              st == 'bill_sent' ||
              st == 'picked_up' ||
              st == 'in_transit') {
            final bool alreadyNotifiedAccepted =
                prefs.getBool('has_notified_partner_accepted_$preloadedOrderId') ??
                false;
            if (!alreadyNotifiedAccepted) {
              await prefs.setBool(
                'has_notified_partner_accepted_$preloadedOrderId',
                true,
              );
              await prefs.setBool('active_order_partner_accepted', true);
              await prefs.setString('active_order_status', st);
              await prefs.setString('active_order_partner_name', pName);
              if (pPhone.isNotEmpty) {
                await prefs.setString('active_order_partner_phone', pPhone);
              }
              await showOrderAcceptedNotification(
                orderId: preloadedOrderId,
                partnerName: pName,
                partnerPhone: pPhone,
              );
            }
            if (st == 'bill_sent' &&
                ((preloadedOrder['bill_confirmed'] == true) ||
                    (preloadedOrder['bill_image_url'] != null &&
                        preloadedOrder['bill_image_url'].toString().trim().isNotEmpty) ||
                    (preloadedOrder['bill_images'] is List &&
                        (preloadedOrder['bill_images'] as List).isNotEmpty))) {
              final bool alreadyNotifiedBill =
                  prefs.getBool('has_notified_bill_ack_$preloadedOrderId') ?? false;
              if (!alreadyNotifiedBill) {
                await prefs.setBool('has_notified_bill_ack_$preloadedOrderId', true);
                final num? gTot =
                    preloadedOrder['grand_total'] ?? preloadedOrder['total_amount'];
                final List? itms =
                    preloadedOrder['items'] is List ? preloadedOrder['items'] : null;
                await showBillAcknowledgementNotification(
                  orderId: preloadedOrderId,
                  partnerName: pName,
                  grandTotal: gTot?.toDouble(),
                  itemCount: itms?.length,
                );
              }
            }
            return;
          }
        }
      }

      // Check for waiting customer notifications ONLY when waiting for a partner (every 1s for fast alert)
      final bool isWaitingPartner =
          prefs.getBool('is_waiting_for_partner') ?? false;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      final String? userId =
          prefs.getString('user_id') ?? prefs.getString('mobile_number');
      final String phone = prefs.getString('mobile_number') ?? '';
      if (!isWaitingPartner &&
          userId != null &&
          userId.isNotEmpty &&
          (nowMs - _lastAdminNotifPollMs >= 30000)) {
        _lastAdminNotifPollMs = nowMs;
        try {
          final notifRes = await http
              .get(ApiConfig.orderNotifications(userId, phone: phone))
              .timeout(const Duration(milliseconds: 2500));
          if (notifRes.statusCode == 200) {
            final notifData = jsonDecode(notifRes.body);
            final notifs = notifData['notifications'];
            if (notifs is List && notifs.isNotEmpty) {
              for (final raw in notifs) {
                if (raw is! Map) continue;
                final nType = (raw['type'] ?? '').toString().toLowerCase();
                if (nType == 'admin_scheduled') {
                  await _handleCustomerAdminNotification(Map<String, dynamic>.from(raw));
                }
              }
            }
          }
        } catch (_) {}
      }
      if (isWaitingPartner &&
          userId != null &&
          userId.isNotEmpty &&
          (nowMs - _lastCustomerNotifPollMs >= 900)) {
        _lastCustomerNotifPollMs = nowMs;
        try {
          final notifRes = await http
              .get(ApiConfig.orderNotifications(userId, phone: phone))
              .timeout(const Duration(milliseconds: 2500));
          if (notifRes.statusCode == 200) {
            final notifData = jsonDecode(notifRes.body);
            final notifs = notifData['notifications'];
            if (notifs is List && notifs.isNotEmpty) {
              final List<String> idsToMark = [];
              bool handledOneInBatch = false;
              for (final raw in notifs) {
                if (raw is! Map) continue;
                final n = Map<String, dynamic>.from(raw);
                final String nId = n['notification_id']?.toString() ?? '';
                final String nType = (n['type'] ?? '').toString().toLowerCase();
                final String nTitle = n['title']?.toString() ?? '';
                final String nMsg = n['message']?.toString() ?? '';
                final bool isPartnerAvailable =
                    nType == 'partner_available' ||
                    nTitle.toLowerCase().contains('partner available');

                if (!isPartnerAvailable) continue;

                if (nId.isNotEmpty) idsToMark.add(nId);
                final String nOrderId = (n['order_id'] ?? '').toString().trim();
                final bool alreadyShown = await hasShownPartnerAvailablePrompt(
                  notificationId: nId,
                  orderId: nOrderId,
                );
                if (alreadyShown || handledOneInBatch) continue;
                handledOneInBatch = true;

                await persistPartnerAvailablePrompt(n, emitStream: true);

                final payloadStr = jsonEncode({
                  'type': 'partner_available',
                  'notification_id': nId,
                  'title': nTitle,
                  'message': nMsg,
                  'order_id': nOrderId,
                  'order_snapshot': n['order_snapshot'],
                });

                if (isAppInForeground || !FcmPushService.hasSyncedToken) {
                  await showNotification(
                    id: nId.isNotEmpty ? nId.hashCode : 4010,
                    title:
                        nTitle.isNotEmpty
                            ? nTitle
                            : '🛵 Delivery Partner Available Now!',
                    body:
                        nMsg.isNotEmpty
                            ? nMsg
                            : 'A delivery partner is now available! Tap to continue your previous order.',
                    payload: payloadStr,
                    tag: nId.isNotEmpty ? 'partner_avail_$nId' : 'partner_avail',
                  );
                }
              }
              if (idsToMark.isNotEmpty) {
                await http
                    .post(
                      ApiConfig.orderNotificationsMarkRead,
                      headers: {'Content-Type': 'application/json'},
                      body: jsonEncode({
                        'notification_ids': idsToMark,
                        'user_id': userId,
                        'phone': phone,
                      }),
                    )
                    .timeout(const Duration(seconds: 3));
              }
            }
          }
        } catch (_) {}
      }

      final String? activeOrderId = prefs.getString('active_order_id');
      if (activeOrderId == null || activeOrderId.isEmpty) return;

      final res = await http
          .get(ApiConfig.orderById(activeOrderId))
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final order = data['order'];
        if (order != null) {
          final st = (order['status']?.toString() ?? '').toLowerCase();
          final pName =
              (order['partner_name'] != null &&
                      order['partner_name'].toString().trim().isNotEmpty)
                  ? order['partner_name'].toString().trim()
                  : 'Delivery Partner';
          final pPhone =
              (order['partner_phone'] != null &&
                      order['partner_phone'].toString().trim().isNotEmpty)
                  ? order['partner_phone'].toString().trim()
                  : '';

          // 1. Order Accepted Notification (ONLY order accept notification)
          final bool isAccepted =
              (st == 'accepted' ||
                  st == 'purchasing_food' ||
                  st == 'bill_sent' ||
                  st == 'picked_up' ||
                  st == 'in_transit');

          final bool alreadyNotifiedAccepted =
              prefs.getBool('has_notified_partner_accepted_$activeOrderId') ??
              false;

          if (isAccepted && !alreadyNotifiedAccepted) {
            await prefs.setBool(
              'has_notified_partner_accepted_$activeOrderId',
              true,
            );
            await prefs.setBool('active_order_partner_accepted', true);
            await prefs.setString('active_order_status', st);
            await prefs.setString('active_order_partner_name', pName);
            if (pPhone.isNotEmpty) {
              await prefs.setString('active_order_partner_phone', pPhone);
            }

            await showOrderAcceptedNotification(
              orderId: activeOrderId,
              partnerName: pName,
              partnerPhone: pPhone,
            );
          }

          // 2. Store Bill Upload Notification (ONLY when status is bill_sent)
          final bool hasBill =
              (st == 'bill_sent') &&
              ((order['bill_confirmed'] == true) ||
                  (order['bill_image_url'] != null &&
                      order['bill_image_url'].toString().trim().isNotEmpty) ||
                  (order['bill_images'] is List &&
                      (order['bill_images'] as List).isNotEmpty));
          if (hasBill) {
            final bool alreadyNotifiedBill =
                prefs.getBool('has_notified_bill_ack_$activeOrderId') ?? false;
            if (!alreadyNotifiedBill) {
              await prefs.setBool('has_notified_bill_ack_$activeOrderId', true);
              final num? gTot = order['grand_total'] ?? order['total_amount'];
              final List? itms = order['items'] is List ? order['items'] : null;
              await showBillAcknowledgementNotification(
                orderId: activeOrderId,
                partnerName: pName,
                grandTotal: gTot?.toDouble(),
                itemCount: itms?.length,
              );
            }
          }

          // 3. Payment Successful Notification
          final String payStatus =
              (order['payment_status'] ?? '').toString().toLowerCase().trim();
          final bool isPaid =
              payStatus == 'paid' ||
              payStatus == 'success' ||
              order['is_paid'] == true;
          if (isPaid) {
            final bool alreadyNotifiedPayment =
                prefs.getBool('has_notified_payment_success_$activeOrderId') ??
                false;
            if (!alreadyNotifiedPayment) {
              await prefs.setBool(
                'has_notified_payment_success_$activeOrderId',
                true,
              );
              final num? gTot = order['grand_total'] ?? order['total_amount'];
              final String pMethod =
                  (order['payment_method'] ?? 'Online').toString();
              final String codOtp = (order['cod_otp'] ?? '').toString();
              await showPaymentSuccessNotification(
                orderId: activeOrderId,
                amount: (gTot?.toDouble()) ?? 0.0,
                otp: codOtp,
                partnerName: pName,
                paymentMethod: pMethod,
              );
            }
          }

          // 4. Order Delivered Notification for Customer
          final bool isDelivered = (st == 'delivered' || st == 'completed');
          if (isDelivered) {
            final bool alreadyNotifiedDelivered =
                prefs.getBool('has_notified_delivered_$activeOrderId') ?? false;
            if (!alreadyNotifiedDelivered) {
              await prefs.setBool(
                'has_notified_delivered_$activeOrderId',
                true,
              );
              await showOrderDeliveredCustomerNotification(
                orderId: activeOrderId,
                partnerName: pName,
              );
            }
            await AlarmService.stopCustomerOrderListeningService();
          } else if (st == 'cancelled') {
            final reasonRaw = (order['cancel_reason'] ?? '').toString();
            final reasonLower = reasonRaw.toLowerCase();
            final cancelledBy = (order['cancelled_by'] ?? '').toString().toLowerCase();
            final bool isNoPartnerCancel =
                cancelledBy == 'system_no_partner' ||
                reasonLower.contains('zero_online') ||
                reasonLower.contains('all_busy') ||
                reasonLower.contains('no_partner') ||
                reasonLower.contains('no delivery partner') ||
                reasonLower.contains('partners busy') ||
                reasonLower.contains('partner unavailable');
            if (isNoPartnerCancel) {
              final alreadyNotifiedNoPartner =
                  prefs.getBool('has_notified_no_partner_$activeOrderId') ?? false;
              if (!alreadyNotifiedNoPartner) {
                await prefs.setBool('has_notified_no_partner_$activeOrderId', true);
                final bool isBusy = reasonLower.contains('busy');
                final String friendlyTitle =
                    isBusy ? 'All Delivery Partners Busy' : 'No Delivery Partners Available';
                final String friendlyBody =
                    reasonLower.contains('zero_online')
                        ? 'No delivery partners are currently online in your area. We will notify you as soon as a delivery partner becomes available.'
                        : (isBusy
                            ? 'All our delivery partners are currently busy with ongoing deliveries. We will notify you once a partner becomes available.'
                            : 'None of our delivery partners were able to accept your order right now. We will notify you as soon as a delivery partner becomes available.');
                await showNotification(
                  id: 3008,
                  title: friendlyTitle,
                  body: friendlyBody,
                  payload: 'no_partner:$activeOrderId',
                  tag: 'no_partner_$activeOrderId',
                );
              }
            }
            await AlarmService.stopCustomerOrderListeningService();
          } else {
            AlarmService.startCustomerOrderListeningService(
              baseUrl: ApiConfig.baseUrl,
              orderId: activeOrderId,
            );
          }
        }
      }
    } catch (_) {
    } finally {
      if (!isTerminalPreload) _isPollingCustomerOrder = false;
    }
  }
}
