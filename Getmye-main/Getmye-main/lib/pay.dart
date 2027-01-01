import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'api_config.dart';
import 'delivery_bill_flow.dart';
import 'services/alarm_service.dart';
import 'services/app_notification_service.dart';
import 'services/order_chat_sheet.dart';
import 'services/phone_call_service.dart';
import 'services/socket_service.dart';
import 'services/upi_payment_service.dart';
import 'package:flutter_cashfree_pg_sdk/api/cferrorresponse/cferrorresponse.dart';
import 'services/cashfree_sdk_service.dart';
import 'ppp.dart';
import 'widgets/customer_bottom_nav_bar.dart';
import 'widgets/customer_live_tracking_map.dart';
import 'widgets/price_range_dialogs.dart';
import 'theme/app_theme.dart';

/// Resolves the existing 4-digit delivery OTP for the active order so selecting
/// COD or Online Payment never overwrites the OTP already shown during tracking.
Future<String> _resolveConsistentOrderOtp(
  SharedPreferences prefs, {
  String? currentOtp,
  String? orderId,
}) async {
  final cur = (currentOtp ?? '').trim();
  if (cur.isNotEmpty && cur != '----' && RegExp(r'^\d{4,}$').hasMatch(cur)) {
    await prefs.setString('active_cod_otp', cur);
    return cur;
  }

  final savedActive = (prefs.getString('active_cod_otp') ?? '').trim();
  if (savedActive.isNotEmpty && savedActive != '----') {
    return savedActive;
  }

  final fixedOtp = (prefs.getString('customer_fixed_order_otp') ?? '').trim();
  if (fixedOtp.isNotEmpty) {
    await prefs.setString('active_cod_otp', fixedOtp);
    return fixedOtp;
  }

  final cleanOrderId = (orderId ?? prefs.getString('active_order_id') ?? '').trim();
  if (cleanOrderId.isNotEmpty) {
    try {
      final res = await http
          .get(ApiConfig.orderById(cleanOrderId))
          .timeout(const Duration(seconds: 3));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final serverOtp = (data['order']?['cod_otp'] ?? '').toString().trim();
        if (serverOtp.isNotEmpty && serverOtp != '----') {
          await prefs.setString('active_cod_otp', serverOtp);
          return serverOtp;
        }
      }
    } catch (_) {}
  }

  final fallbackOtp = (1000 + Random().nextInt(9000)).toString();
  await prefs.setString('active_cod_otp', fallbackOtp);
  return fallbackOtp;
}

class PaymentPage extends StatefulWidget {
  final bool autoOpenCashfree;
  final double? autoAmount;

  const PaymentPage({
    super.key,
    this.autoOpenCashfree = false,
    this.autoAmount,
  });

  @override
  State<PaymentPage> createState() => _PaymentPageState();
}

class _PaymentPageState extends State<PaymentPage> {
  final CashfreeSdkService _cashfreeSdk = CashfreeSdkService();
  bool _isCashfreeProcessing = false;
  String? _currentCfOrderId;
  bool _isPaymentSuccessShown = false;
  bool hasActiveOrder = false;
  bool isPartnerAccepted = false;
  bool isFoodPurchased = false;
  bool isBillSent = false;
  String orderStatus = 'pending';
  String orderId = "";
  String itemName = "";
  int orderQuantity = 1;
  String customerName = "Customer";
  String customerAddress = "Live Delivery Location";
  String partnerName = "";
  String partnerPhone = "";
  String? partnerId;
  String? partnerProfilePicture;
  String? activeOtp;
  String paymentMethod = "Cash on Delivery (COD)";
  bool isOnlinePaid = false;

  List<Map<String, dynamic>> billItems = [];
  List<Map<String, dynamic>> checklistItems = [];
  bool isBillConfirmed = false;
  double itemTotal = 0.0;
  double deliveryEarnings = 0.0; // Delivery charges removed as requested
  double tipAmount = 0.0;
  String? uploadedBillImageUrl;
  List<String> uploadedBillImages = [];
  Timer? _pollTimer;
  StreamSubscription<Map<String, dynamic>>? _socketOrderStatusSub;
  StreamSubscription<Map<String, dynamic>>? _socketTrackingSub;
  StreamSubscription<bool>? _socketConnSub;
  int _pollTickCount = 0;

  String? agreedPriceRange;
  bool _isShowingPriceRangeDialog = false;
  String? _lastPromptedPriceRange;

  void _checkAndShowCustomerPriceRangeDialog({
    required String orderId,
    required String partnerName,
    required String partnerPhone,
    String? partnerPhoto,
    required String priceRange,
    String partnerId = '',
  }) {
    if (!mounted || _isShowingPriceRangeDialog) return;
    final promptKey = '${orderId}_${partnerId}_$priceRange';
    if (_lastPromptedPriceRange == promptKey) return;

    _isShowingPriceRangeDialog = true;
    _lastPromptedPriceRange = promptKey;

    AppNotificationService.showPriceRangeAcknowledgementNotification(
      orderId: orderId,
      priceRange: priceRange,
      partnerName: partnerName,
    );

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => CustomerPriceRangeDialog(
        orderId: orderId,
        partnerName: partnerName,
        partnerPhone: partnerPhone,
        partnerPhoto: partnerPhoto,
        priceRange: priceRange,
        onAccepted: () {
          _isShowingPriceRangeDialog = false;
          if (mounted) {
            setState(() {
              agreedPriceRange = priceRange;
            });
          }
        },
        onFindAnotherPartner: () async {
          _isShowingPriceRangeDialog = false;
          _lastPromptedPriceRange = null;
          final p = await SharedPreferences.getInstance();
          await p.setBool('active_order_partner_accepted', false);
          await p.remove('has_notified_partner_accepted_$orderId');
          await p.remove('active_order_partner_name');
          await p.remove('active_order_partner_phone');
          await p.remove('active_order_partner_id');
          await p.remove('active_order_partner_image');
          await p.remove('active_order_partner_pic');
          await p.setString('active_order_status', 'pending');
          if (mounted) {
            Navigator.of(context).pop(); // redirect back to Home where search resumes!
          }
        },
        onStopOrder: () async {
          _isShowingPriceRangeDialog = false;
          _lastPromptedPriceRange = null;
          final p = await SharedPreferences.getInstance();
          await p.setBool('has_active_order', false);
          await p.remove('active_order_id');
          await p.setString('active_order_status', 'cancelled');
          await p.remove('active_order_partner_accepted');
          await p.remove('active_order_partner_name');
          await p.remove('active_order_partner_phone');
          await p.remove('active_order_partner_id');
          if (mounted) {
            Navigator.of(context).pop(); // redirect back to Home!
          }
        },
        onDeclined: () {
          _isShowingPriceRangeDialog = false;
        },
      ),
    ).then((_) {
      _isShowingPriceRangeDialog = false;
    });
  }

  // Live Tracking coordinates
  LatLng _partnerLocation = const LatLng(10.9620, 79.3860);
  LatLng _customerLocation = const LatLng(10.9601, 79.3845);
  bool _isPollingBackend = false;

  // Delivered orders list & date filter (shown when no active order)
  bool _isLoadingDeliveredOrders = true;
  bool _isRefreshingDeliveredOrders = false;
  List<dynamic> _deliveredOrders = [];
  dynamic _selectedDeliveredOrder;
  String _selectedDateFilter = 'all'; // 'all', 'today', 'yesterday', 'custom'
  DateTime? _customFilterDate;

  double get totalAmount => itemTotal + deliveryEarnings + tipAmount;

  Future<void> _updateTipAmount(double newTip) async {
    final sanitizedTip = newTip < 0 ? 0.0 : newTip;
    setState(() => tipAmount = sanitizedTip);
    final prefs = await SharedPreferences.getInstance();
    final targetOrderId = orderId.isNotEmpty
        ? orderId
        : (prefs.getString('active_order_id') ?? '');
    if (targetOrderId.isNotEmpty) {
      await prefs.setDouble('order_${targetOrderId}_tip', sanitizedTip);
    }
    final newTotal = itemTotal + deliveryEarnings + sanitizedTip;
    if (targetOrderId.isEmpty) return;
    try {
      await http.post(
        ApiConfig.billTip,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': targetOrderId,
          'tip_amount': sanitizedTip,
        }),
      );
      await http.post(
        ApiConfig.orderUpdateStatus,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': targetOrderId,
          'grand_total': newTotal,
          'tip_amount': sanitizedTip,
          'item_total': itemTotal,
        }),
      );
    } catch (_) {}
  }



  @override
  void dispose() {
    _socketOrderStatusSub?.cancel();
    _socketTrackingSub?.cancel();
    _socketConnSub?.cancel();
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadInitialPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final activeId = prefs.getString('active_order_id');
    final activeItem = prefs.getString('active_order_item');
    final rawPName = prefs.getString('active_order_partner_name') ?? prefs.getString('partner_name') ?? "";
    final pName = (rawPName.isNotEmpty && rawPName != "Delivery Partner") ? rawPName : "Delivery Partner";
    final rawPPhone = prefs.getString('active_order_partner_phone') ?? prefs.getString('partner_phone') ?? "";
    final pPhone = rawPPhone.isNotEmpty ? rawPPhone : "";
    String cAddress = prefs.getString('active_order_customer_address') ?? prefs.getString('customer_address_full') ?? "Live Delivery Location";
    final savedOtp = prefs.getString('active_cod_otp') ?? prefs.getString('customer_fixed_order_otp');
    final savedMethod = prefs.getString('payment_method');
    final onlinePaid = prefs.getBool('is_online_paid') ?? false;

    final savedCustLat =
        prefs.getDouble('active_order_customer_latitude') ??
        prefs.getDouble('customer_latitude');
    final savedCustLng =
        prefs.getDouble('active_order_customer_longitude') ??
        prefs.getDouble('customer_longitude');
    if (savedCustLat != null &&
        savedCustLng != null &&
        savedCustLat != 0.0 &&
        savedCustLng != 0.0 &&
        mounted) {
      setState(() {
        _customerLocation = LatLng(savedCustLat, savedCustLng);
      });
    }

    final String effectiveCurrentId = activeId ?? (orderId.isNotEmpty ? orderId : '');
    final savedBillImgs = effectiveCurrentId.isNotEmpty
        ? prefs.getStringList('order_${effectiveCurrentId}_bill_images')
        : null;
    final savedBillImg = effectiveCurrentId.isNotEmpty
        ? prefs.getString('order_${effectiveCurrentId}_bill_image')
        : null;
    List<String> initialImgs = [];
    if (savedBillImgs != null && savedBillImgs.isNotEmpty) {
      initialImgs = List<String>.from(savedBillImgs);
    } else if (savedBillImg != null && savedBillImg.isNotEmpty) {
      initialImgs = [savedBillImg];
    }
    final savedTip = effectiveCurrentId.isNotEmpty ? (prefs.getDouble('order_${effectiveCurrentId}_tip') ?? 0.0) : 0.0;

    final activeStatus = prefs.getString('active_order_status');
    final isDone = activeStatus == 'delivered' || activeStatus == 'completed';
    final hasOrder = (prefs.getBool('has_active_order') ?? false) && activeId != null && !isDone;
    final accepted = (prefs.getBool('active_order_partner_accepted') ?? false) && !isDone;

    if (mounted) {
      setState(() {
        hasActiveOrder = hasOrder;
        isPartnerAccepted = accepted;
        if (activeId != null) orderId = activeId;
        if (activeItem != null) itemName = activeItem;
        orderQuantity = int.tryParse(prefs.getString('active_order_quantity') ?? '') ?? 1;
        partnerName = pName;
        final savedPartnerPic = prefs.getString('active_order_partner_pic') ??
            prefs.getString('active_order_partner_image');
        final savedPartnerId = prefs.getString('active_order_partner_id') ?? '';
        partnerProfilePicture = (savedPartnerPic != null && savedPartnerPic.trim().isNotEmpty)
            ? savedPartnerPic.trim()
            : null;
        if (savedPartnerId.isNotEmpty) partnerId = savedPartnerId;
        partnerPhone = pPhone;
        customerAddress = cAddress;
        if (savedOtp != null && savedOtp.isNotEmpty) activeOtp = savedOtp;
        if (savedMethod != null) paymentMethod = savedMethod;
        isOnlinePaid = onlinePaid;
        uploadedBillImageUrl = savedBillImg ?? (initialImgs.isNotEmpty ? initialImgs.first : null);
        uploadedBillImages = initialImgs;
        tipAmount = savedTip >= 0 ? savedTip : 0.0;
      });
    }
  }

  Future<void> _pollFromBackend({Map<String, dynamic>? preloadedOrder}) async {
    final String preloadedStatus =
        (preloadedOrder?['status'] ?? '').toString().toLowerCase().trim();
    final bool isTerminalPreload =
        preloadedStatus == 'delivered' ||
        preloadedStatus == 'completed' ||
        preloadedStatus == 'cancelled';
    if (_isPollingBackend && !isTerminalPreload) return;
    if (!isTerminalPreload) _isPollingBackend = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final currentOrderId = prefs.getString('active_order_id') ?? (orderId.isNotEmpty ? orderId : null);
      final activeStatus = prefs.getString('active_order_status');

      // If there is no active order ID or order is already delivered, do not poll
      if (currentOrderId == null || currentOrderId.isEmpty || activeStatus == 'delivered' || activeStatus == 'completed') {
        return;
      }

      SocketService.instance.joinOrder(currentOrderId);

      // 1. Fetch Order Status from backend MongoDB (skip HTTP GET when Socket.IO already pushed the order payload)
      String? orderBillImg;
      try {
        dynamic order = preloadedOrder;
        if (order == null) {
          final orderRes = await http.get(ApiConfig.orderById(currentOrderId)).timeout(const Duration(seconds: 8));
          if (orderRes.statusCode == 200) {
            final orderData = jsonDecode(orderRes.body);
            order = orderData['order'];
          }
        }
        if (order != null) {
          {
          final status = order['status'] ?? 'pending';
          final rawName = order['partner_name']?.toString() ?? '';
          final pName = (rawName.isNotEmpty && rawName != 'Delivery Partner')
              ? rawName
              : (partnerName.isNotEmpty && partnerName != 'Delivery Partner'
                  ? partnerName
                  : (prefs.getString('active_order_partner_name') ?? 'Delivery Partner'));

          final rawPhone = order['partner_phone']?.toString() ?? '';
          final pPhone = rawPhone.isNotEmpty
              ? rawPhone
              : (partnerPhone.isNotEmpty
                  ? partnerPhone
                  : (prefs.getString('active_order_partner_phone') ?? ''));

          final dAddr = order['delivery_address'] ?? customerAddress;
          final oLat = (order['customer_latitude'] as num?)?.toDouble();
          final oLng = (order['customer_longitude'] as num?)?.toDouble();
          if (oLat != null && oLng != null && oLat != 0.0 && oLng != 0.0) {
            await prefs.setDouble('active_order_customer_latitude', oLat);
            await prefs.setDouble('active_order_customer_longitude', oLng);
            if (mounted &&
                (_customerLocation.latitude != oLat ||
                    _customerLocation.longitude != oLng)) {
              setState(() {
                _customerLocation = LatLng(oLat, oLng);
              });
            }
          }
          final iName = order['item_name'] ?? itemName;
          int oQty = int.tryParse(order['quantity']?.toString() ?? '') ?? orderQuantity;
          final num gTot = order['grand_total'] ?? 0;
          final double bBudget = (order['budget'] as num?)?.toDouble() ?? (order['item_total'] as num?)?.toDouble() ?? gTot.toDouble();
          if (oQty <= 1 && bBudget > 65 && (bBudget.toInt() % 65 == 0) && (iName.toLowerCase().contains('65') || itemName.toLowerCase().contains('65'))) {
            oQty = (bBudget / 65).round();
          }
          final bOtp = order['cod_otp']?.toString();
          final bMethod = order['payment_method']?.toString();
          final bPayStatus = order['payment_status']?.toString();
          orderBillImg = order['bill_image_url']?.toString();

          final oldStatus = orderStatus;

          // If order is cancelled:
          if (status == 'cancelled') {
            AlarmService.stopCustomerOrderListeningService();
            await prefs.setBool('has_active_order', false);
            await prefs.remove('active_order_id');
            await prefs.setString('active_order_status', 'cancelled');
            if (mounted) {
              setState(() {
                hasActiveOrder = false;
                orderStatus = 'cancelled';
              });
            }
            return;
          }

          // If order is completed/delivered:
          if (status == 'delivered' || status == 'completed') {
            AlarmService.stopCustomerOrderListeningService();
            final bool alreadyNotifiedDelivered =
                prefs.getBool('has_notified_delivered_$currentOrderId') ?? false;
            if (!alreadyNotifiedDelivered) {
              await prefs.setBool('has_notified_delivered_$currentOrderId', true);
              await AppNotificationService.showOrderDeliveredCustomerNotification(
                orderId: currentOrderId,
                partnerName: pName,
              );
            }

            // Fallback decrement for biryani remaining stock (primary decrement now happens on partner accept)
            final bool alreadyReduced = prefs.getBool('biryani_reduced_$currentOrderId') ?? false;
            final String orderTypeStr = (order['order_type'] ?? '').toString().toLowerCase().trim();
            final bool isWelcomeOfferOrder =
                order['is_welcome_offer'] == true || orderTypeStr == 'welcome_offer';
            if (!alreadyReduced && isWelcomeOfferOrder) {
              await prefs.setBool('biryani_reduced_$currentOrderId', true);
              final int currentStock = prefs.getInt('remaining_biryani_count') ?? 25;
              if (currentStock > 0) {
                // Only the offer order itself (1 unit) counts toward Holding On;
                // extra items added via "Add Item" must not reduce offer stock.
                final int newStock = (currentStock - 1).clamp(0, 100);
                await prefs.setInt('remaining_biryani_count', newStock);
                await prefs.setInt('cached_banner_stock_remaining', newStock);
              }
            }

            await prefs.setBool('has_active_order', false);
            await prefs.remove('active_order_id');
            await prefs.setString('active_order_status', 'delivered');

            if (oldStatus != 'delivered' && !_isPaymentSuccessShown) {
              _isPaymentSuccessShown = true;
              _pollTimer?.cancel();
              if (mounted) {
                Navigator.pushReplacement(
                  context,
                  MaterialPageRoute(
                    builder: (_) => FullScreenPaymentSuccessScreen(
                      orderId: currentOrderId,
                      totalAmount: (gTot > 0) ? gTot.toDouble() : (totalAmount > 0 ? totalAmount : 0.0),
                      foodPrice: itemTotal,
                      tipAmount: tipAmount,
                      paymentMethod: paymentMethod.isNotEmpty ? paymentMethod : "Payment Successful",
                      isDeliveryPartner: false,
                    ),
                  ),
                );
              }
            } else {
              if (mounted) {
                setState(() {
                  hasActiveOrder = false;
                  orderStatus = 'delivered';
                });
              }
            }
            return;
          }

          // Order chat messages are tracked globally and deduplicated via AppNotificationService

          final pId = order['partner_id']?.toString() ?? partnerId ?? prefs.getString('active_order_partner_id');
          if (pId != null && pId.isNotEmpty) {
            SocketService.instance.joinTrackingPartner(pId);
          }
          if (pId != null && pId.isNotEmpty && prefs.getString('active_order_partner_id') != pId) {
            prefs.setString('active_order_partner_id', pId);
          }
          final rawPic = (order['partner_profile_picture'] != null && order['partner_profile_picture'].toString().trim().isNotEmpty)
              ? order['partner_profile_picture'].toString().trim()
              : (order['partner_photo_url']?.toString().trim());
          final pPic = (rawPic != null && rawPic.isNotEmpty) ? rawPic : null;
          if (pPic != null) {
            if (prefs.getString('active_order_partner_pic') != pPic) {
              prefs.setString('active_order_partner_pic', pPic);
              prefs.setString('active_order_partner_image', pPic);
            }
          } else {
            prefs.remove('active_order_partner_pic');
            prefs.remove('active_order_partner_image');
          }
          if (pName.isNotEmpty && pName != 'Delivery Partner' && prefs.getString('active_order_partner_name') != pName) {
            prefs.setString('active_order_partner_name', pName);
          }
          if (pPhone.isNotEmpty && prefs.getString('active_order_partner_phone') != pPhone) {
            prefs.setString('active_order_partner_phone', pPhone);
          }

          AlarmService.startCustomerOrderListeningService(
            baseUrl: ApiConfig.baseUrl,
            orderId: currentOrderId,
          );

          final rawChecklist = order['items'];
          List<Map<String, dynamic>> parsedChecklist = [];
          if (rawChecklist is List && rawChecklist.isNotEmpty) {
            parsedChecklist = rawChecklist.map((e) => {
              'name': (e['name'] ?? 'Item').toString(),
              'hotel': (e['hotel_name'] ?? e['hotelName'] ?? e['hotel'] ?? '').toString(),
              'quantity': (e['quantity'] as num?)?.toInt() ?? 1,
              'price': (e['price'] as num?)?.toDouble() ?? 0.0,
              'is_collected': e['is_collected'] == true,
            }).toList();
            if (parsedChecklist.length == 1 && parsedChecklist.first['quantity'] == 1 && oQty > 1) {
              parsedChecklist.first['quantity'] = oQty;
              parsedChecklist.first['price'] = bBudget > 0 ? (bBudget / oQty) : 65.0;
            }
          }

          List<String> parsedOrderImgs = [];
          if (order['bill_images'] is List) {
            parsedOrderImgs = (order['bill_images'] as List)
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toList();
          } else if (orderBillImg != null && orderBillImg.isNotEmpty) {
            parsedOrderImgs = [orderBillImg];
          }

          final bool billConfirmedFromBackend = (status == 'bill_sent' ||
                  status == 'in_transit' ||
                  status == 'delivered') ||
              (order['bill_confirmed'] == true);

          final bool checklistChanged = parsedChecklist.isNotEmpty && jsonEncode(parsedChecklist) != jsonEncode(checklistItems);
          final bool billConfirmedChanged = isBillConfirmed != billConfirmedFromBackend;

          final bool imgsChanged = parsedOrderImgs.isNotEmpty &&
              (parsedOrderImgs.length != uploadedBillImages.length ||
               (uploadedBillImages.isNotEmpty && parsedOrderImgs.first != uploadedBillImages.first));

          final bool hasChanged = orderStatus != status ||
              partnerName != pName ||
              partnerPhone != pPhone ||
              (pId != null && pId.isNotEmpty && partnerId != pId) ||
              partnerProfilePicture != pPic ||
              customerAddress != dAddr ||
              itemName != iName ||
              (bOtp != null && bOtp.isNotEmpty && activeOtp != bOtp) ||
              checklistChanged ||
              billConfirmedChanged ||
              imgsChanged ||
              (orderBillImg != null && uploadedBillImageUrl != orderBillImg);

          final String orderType = (order['order_type'] ?? '').toString().toLowerCase().trim();
          final bool isWelcomeOffer = order['is_welcome_offer'] == true || orderType == 'welcome_offer';
          final String pr = (order['price_range'] ?? '').toString().trim();
          final String prStatus = (order['price_range_status'] ?? '').toString().toLowerCase().trim();
          if (!isWelcomeOffer && pr.isNotEmpty && agreedPriceRange != pr) {
            agreedPriceRange = pr;
          }
          if (!isWelcomeOffer && pr.isNotEmpty && prStatus == 'pending') {
            _checkAndShowCustomerPriceRangeDialog(
              orderId: currentOrderId,
              partnerName: pName,
              partnerPhone: pPhone,
              partnerPhoto: pPic,
              priceRange: pr,
              partnerId: pId ?? '',
            );
          }

          // 🚨 Customer Notification: Delivery Partner confirmed order and sent bill (ONLY when status is bill_sent)
          final bool hasBillUploaded = status == 'bill_sent' &&
              (billConfirmedFromBackend ||
               (orderBillImg != null && orderBillImg.isNotEmpty) ||
               parsedOrderImgs.isNotEmpty);
          if (hasBillUploaded) {
            final bool alreadyNotifiedBill =
                prefs.getBool('has_notified_bill_ack_$currentOrderId') ?? false;
            if (!alreadyNotifiedBill) {
              await prefs.setBool('has_notified_bill_ack_$currentOrderId', true);
              await AppNotificationService.showBillAcknowledgementNotification(
                orderId: currentOrderId,
                partnerName: pName,
                grandTotal: (gTot > 0) ? gTot.toDouble() : null,
                itemCount: parsedChecklist.isNotEmpty ? parsedChecklist.length : null,
              );
            }
          }

          if (mounted && hasChanged) {
            setState(() {
              orderStatus = status;
              orderId = currentOrderId;
              itemName = iName;
              orderQuantity = oQty;
              customerAddress = dAddr;
              partnerName = pName;
              partnerPhone = pPhone;
              hasActiveOrder = true;
              isPartnerAccepted = status != 'pending';
              isFoodPurchased = status == 'purchasing_food' || status == 'bill_sent' || status == 'in_transit' || status == 'delivered';
              if (parsedChecklist.isNotEmpty) {
                checklistItems = parsedChecklist;
              }
              isBillConfirmed = billConfirmedFromBackend;
              if (billConfirmedFromBackend || status == 'bill_sent' || status == 'in_transit' || status == 'delivered') {
                isBillSent = true;
              }
              if (gTot > 0 && billItems.isEmpty) {
                itemTotal = gTot.toDouble();
              }
              if (bOtp != null && bOtp.isNotEmpty) {
                activeOtp = bOtp;
              }
              if (bMethod != null && bMethod.isNotEmpty) {
                paymentMethod = bMethod;
              }
              if (bPayStatus == 'paid' || bPayStatus == 'success' || (bMethod != null && bMethod.contains('UPI'))) {
                isOnlinePaid = true;
              }
              if (pId != null && pId.isNotEmpty) {
                partnerId = pId;
              }
              partnerProfilePicture = pPic;
              if (parsedOrderImgs.isNotEmpty) {
                uploadedBillImages = parsedOrderImgs;
                uploadedBillImageUrl = parsedOrderImgs.first;
              } else if (orderBillImg != null && orderBillImg.isNotEmpty) {
                uploadedBillImageUrl = orderBillImg;
                uploadedBillImages = [orderBillImg];
              }
            });
            if (bOtp != null && bOtp.isNotEmpty && prefs.getString('active_cod_otp') != bOtp) {
              await prefs.setString('active_cod_otp', bOtp);
            }
            if (uploadedBillImages.isNotEmpty) {
              await prefs.setStringList('order_${currentOrderId}_bill_images', uploadedBillImages);
              await prefs.setStringList('active_order_bill_images', uploadedBillImages);
              await prefs.setString('order_${currentOrderId}_bill_image', uploadedBillImages.first);
              await prefs.setString('active_order_bill_image', uploadedBillImages.first);
            }
          }
        }
      }
    } catch (e) {
      debugPrint("Error polling order from backend: $e");
    }

    // 2. Fetch Bill Data from backend MongoDB
    try {
      final billRes = await http.get(ApiConfig.billByOrder(currentOrderId)).timeout(const Duration(seconds: 5));
      if (billRes.statusCode == 200) {
        final billData = jsonDecode(billRes.body);
        final bill = billData['bill'];
        if (bill != null) {
          final List rawItems = bill['items'] ?? [];
          final double subTot = (bill['item_total'] as num?)?.toDouble() ?? 120.0;
          final double tip = (bill['tip_amount'] as num?)?.toDouble() ?? 0.0;
          final double? savedTip = prefs.getDouble('order_${currentOrderId}_tip');
          final double effectiveTip = savedTip ?? (tip >= 0 ? tip : 0.0);
          final String shop = bill['shop_name'] ?? 'Restaurant';
          final String? billImg = bill['bill_image_url'] ?? orderBillImg ?? prefs.getString('order_${currentOrderId}_bill_image');

          final parsedItems = rawItems.map((e) {
            final itemHotel = (e['hotel_name'] ?? e['hotelName'] ?? e['hotel'] ?? '').toString().trim();
            return {
              'name': e['name'] ?? 'Item',
              'hotel': itemHotel.isNotEmpty ? itemHotel : shop,
              'price': (e['price'] as num?)?.toDouble() ?? 0.0,
              'quantity': (e['quantity'] as num?)?.toInt() ?? 1,
            };
          }).toList();

          List<String> billParsedImgs = [];
          if (bill['bill_images'] is List) {
            billParsedImgs = (bill['bill_images'] as List)
                .map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList();
          }
          final effectiveImgs = billParsedImgs.isNotEmpty
              ? billParsedImgs
              : (billImg != null && billImg.isNotEmpty ? [billImg] : <String>[]);

          final bool isBillPhase = (orderStatus == 'bill_sent' || orderStatus == 'in_transit' || orderStatus == 'delivered' || isBillConfirmed || isBillSent);
          final bool shouldConfirmBill = isBillPhase || (bill != null);

          final bool billItemsChanged = jsonEncode(billItems) != jsonEncode(parsedItems);
          final bool totalChanged = itemTotal != subTot || tipAmount != effectiveTip;
          final bool billImagesChanged = effectiveImgs.length != uploadedBillImages.length ||
              (effectiveImgs.isNotEmpty && uploadedBillImages.isNotEmpty && effectiveImgs.first != uploadedBillImages.first);
          final bool shouldUpdateBill = billItemsChanged || totalChanged || billImagesChanged || (isBillConfirmed != shouldConfirmBill) || !isBillConfirmed;

          if (mounted && shouldUpdateBill) {
            setState(() {
              isBillSent = true;
              isBillConfirmed = true;
              billItems = parsedItems.isNotEmpty ? parsedItems : (checklistItems.isNotEmpty ? checklistItems : billItems);
              itemTotal = subTot > 0 ? subTot : itemTotal;
              deliveryEarnings = 0.0;
              tipAmount = effectiveTip;
              if (effectiveImgs.isNotEmpty) {
                uploadedBillImageUrl = effectiveImgs.first;
                uploadedBillImages = effectiveImgs;
              } else if (billImg != null && billImg.isNotEmpty) {
                uploadedBillImageUrl = billImg;
                uploadedBillImages = [billImg];
              }
            });
            if (uploadedBillImages.isNotEmpty && billImagesChanged) {
              await prefs.setStringList('order_${currentOrderId}_bill_images', uploadedBillImages);
              await prefs.setString('order_${currentOrderId}_bill_image', uploadedBillImages.first);
            }
          }
        }
      }
    } catch (e) {
      debugPrint("Error polling bill from backend: $e");
    }

    // 3. Fetch Live Tracking Location once partner has accepted or is on the road
    if (orderStatus == 'accepted' ||
        orderStatus == 'purchasing_food' ||
        orderStatus == 'bill_sent' ||
        orderStatus == 'picked_up' ||
        orderStatus == 'in_transit') {
      try {
        final effectivePid = partnerId ?? prefs.getString('active_order_partner_id') ?? 'DP001';
        final locRes = await http.get(ApiConfig.trackingByPartner(effectivePid)).timeout(const Duration(seconds: 2));
        if (locRes.statusCode == 200) {
          final locData = jsonDecode(locRes.body);
          final loc = locData['location'];
          if (loc != null && loc['latitude'] != null && loc['longitude'] != null) {
            final newLoc = LatLng(
              (loc['latitude'] as num).toDouble(),
              (loc['longitude'] as num).toDouble(),
            );
            if (mounted && (_partnerLocation.latitude != newLoc.latitude || _partnerLocation.longitude != newLoc.longitude)) {
              setState(() {
                _partnerLocation = newLoc;
              });
            }
          }
        }
      } catch (e) {
        debugPrint("Error polling tracking from backend: $e");
      }
    }
  } finally {
    if (!isTerminalPreload) _isPollingBackend = false;
  }
}

  // Authentic Payment App Brand Logos
  Widget _buildCashfreeLogo() {
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF0C1B30), Color(0xFF142B4A)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF142B4A).withValues(alpha: 0.25),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Center(
        child: RichText(
          text: const TextSpan(
            children: [
              TextSpan(
                text: "cash",
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w900,
                  fontSize: 10,
                  letterSpacing: -0.5,
                ),
              ),
              TextSpan(
                text: "free",
                style: TextStyle(
                  color: Color(0xFF60A5FA),
                  fontWeight: FontWeight.w900,
                  fontSize: 10,
                  letterSpacing: -0.5,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCodLogo() {
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFFF59E0B), Color(0xFFD97706)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFD97706).withValues(alpha: 0.25),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: const Center(
        child: Icon(Icons.payments_rounded, color: Colors.white, size: 22),
      ),
    );
  }

  void _showPaymentOptions() {
    final payAmount = totalAmount > 0 ? totalAmount : 0.0;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      backgroundColor: Colors.white,
      builder: (BuildContext ctx) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: EdgeInsets.only(
              left: 20,
              right: 20,
              top: 14,
              bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 44,
                    height: 5,
                    decoration: BoxDecoration(
                      color: AppColors.border,
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text("Choose Payment Method", style: AppTypography.screenHeading),
                          SizedBox(height: 2),
                          Text("Cashfree Online Gateway or Cash on Delivery", style: AppTypography.secondary),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        "₹ ${payAmount.toStringAsFixed(0)}",
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // 1. Cashfree Payment Gateway Card
                InkWell(
                  onTap: _isCashfreeProcessing
                      ? null
                      : () {
                          Navigator.pop(ctx);
                          _handleCashfreePayment(payAmount);
                        },
                  borderRadius: BorderRadius.circular(18),
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF0C1B30), Color(0xFF142B4A)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF142B4A).withValues(alpha: 0.28),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        _buildCashfreeLogo(),
                        const SizedBox(width: 14),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      "Cashfree Payment Gateway",
                                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 15),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  SizedBox(width: 6),
                                  Icon(Icons.verified_rounded, color: Color(0xFF60A5FA), size: 16),
                                ],
                              ),
                              SizedBox(height: 3),
                              Text(
                                "UPI (GPay, PhonePe, Paytm), Cards, NetBanking",
                                style: TextStyle(color: Color(0xFFDBEAFE), fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [Color(0xFF2563EB), Color(0xFF1D4ED8)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            borderRadius: BorderRadius.circular(20),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFF2563EB).withValues(alpha: 0.35),
                                blurRadius: 6,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: const Text(
                            "Pay Online",
                            style: TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w900,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                const SizedBox(height: 16),

                // 2. Cash on Delivery (COD) Card
                InkWell(
                  onTap: () {
                    Navigator.pop(ctx);
                    _handleCodSelection();
                  },
                  borderRadius: BorderRadius.circular(18),
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7).withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.6), width: 1.2),
                    ),
                    child: Row(
                      children: [
                        _buildCodLogo(),
                        const SizedBox(width: 14),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                "Cash on Delivery (COD)",
                                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: Color(0xFF92400E)),
                              ),
                              SizedBox(height: 3),
                              Text(
                                "Pay cash upon delivery • Generates verification OTP",
                                style: TextStyle(fontSize: 12, color: Color(0xFFB45309)),
                              ),
                            ],
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                          decoration: BoxDecoration(
                            color: const Color(0xFFD97706),
                            borderRadius: BorderRadius.circular(20),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFFD97706).withValues(alpha: 0.3),
                                blurRadius: 4,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: const Text(
                            "Select COD",
                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // Direct online payment handler (fallback)
  Future<void> _handleDirectOnlinePayment(String appName, double amount) async {
    if (appName == "Google Pay") {
      await UpiPaymentService.openGooglePay(context, amount: amount, note: 'Order $orderId');
    } else if (appName == "PhonePe") {
      await UpiPaymentService.openPhonePe(context, amount: amount, note: 'Order $orderId');
    } else if (appName == "Paytm") {
      await UpiPaymentService.openPaytm(context, amount: amount, note: 'Order $orderId');
    } else if (appName == "CRED") {
      await UpiPaymentService.openCred(context, amount: amount, note: 'Order $orderId');
    } else if (appName == "BHIM") {
      await UpiPaymentService.openBhim(context, amount: amount, note: 'Order $orderId');
    } else {
      await UpiPaymentService.openAnyUpi(context, amount: amount, note: 'Order $orderId');
    }

    if (!mounted) return;
    _showPaymentConfirmationDialog(appName, amount);
  }

  // Cashfree Native SDK Payment Integration (Drop Checkout)
  Future<void> _handleCashfreePayment(double amount) async {
    if (_isCashfreeProcessing) return; // Prevent multiple simultaneous clicks
    if (isOnlinePaid) {
      _showOnlinePaymentSuccessDialog(amount, activeOtp ?? '----');
      return;
    }
    if (amount <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Total payable is ₹0. Online payment is not needed — please select Cash on Delivery (COD) to get your delivery OTP."),
          backgroundColor: AppColors.primary,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    final rawPhoneCandidates = [
      prefs.getString('mobile_number'),
      prefs.getString('active_order_customer_phone'),
      prefs.getString('user_phone'),
    ];
    String userPhone = '';
    for (final candidate in rawPhoneCandidates) {
      var digits = (candidate ?? '').replaceAll(RegExp(r'\D'), '');
      if (digits.length > 10) digits = digits.substring(digits.length - 10);
      if (digits.length == 10 && digits != '9999999999') {
        userPhone = digits;
        break;
      }
    }
    final rawName = (prefs.getString('user_name') ?? '').trim();
    final userName = rawName.isNotEmpty ? rawName : 'GetMye Customer';
    final rawEmail = (prefs.getString('user_email') ?? '').trim();
    final userEmail = rawEmail.isNotEmpty
        ? rawEmail
        : '${userPhone.isNotEmpty ? userPhone : "cust"}@getmye.com';
    final rawUserId = (prefs.getString('user_id') ?? '').trim();
    final userId = rawUserId.isNotEmpty ? rawUserId : 'USER001';

    setState(() {
      _isCashfreeProcessing = true;
    });

    // Show loading indicator
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: Dialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 48,
                  height: 48,
                  child: CircularProgressIndicator(
                    strokeWidth: 3.5,
                    valueColor: AlwaysStoppedAnimation<Color>(AppColors.primary),
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  "Initializing Secure Checkout",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  "Connecting to Cashfree Gateway for ₹${amount.toStringAsFixed(0)}...",
                  style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    try {
      // Step 1: Securely create order on backend and get payment_session_id
      final orderResult = await _cashfreeSdk.createBackendOrder(
        orderId: orderId,
        amount: amount,
        customerId: userId,
        customerName: userName,
        customerPhone: userPhone,
        customerEmail: userEmail,
      );

      if (mounted) Navigator.pop(context); // Dismiss loading dialog

      if (orderResult.alreadyPaid) {
        setState(() {
          _isCashfreeProcessing = false;
          isOnlinePaid = true;
          if (orderResult.deliveryOtp != null) activeOtp = orderResult.deliveryOtp;
          paymentMethod = 'Cashfree Gateway';
        });
        _showOnlinePaymentSuccessDialog(amount, activeOtp ?? '----');
        return;
      }

      if (!orderResult.success || orderResult.paymentSessionId == null) {
        setState(() {
          _isCashfreeProcessing = false;
        });
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(orderResult.errorMessage ?? "Failed to initialize Cashfree payment."),
              backgroundColor: AppColors.danger,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
        return;
      }

      _currentCfOrderId = orderResult.cfOrderId;

      // Step 2: Launch Cashfree Official Native SDK Drop Checkout
      final isProd = orderResult.environment.toUpperCase() == 'PRODUCTION';
      final launched = await _cashfreeSdk.startNativeDropCheckout(
        orderId: orderResult.cfOrderId ?? orderId,
        paymentSessionId: orderResult.paymentSessionId!,
        isProduction: isProd,
      );

      if (!launched) {
        setState(() {
          _isCashfreeProcessing = false;
        });
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text("Could not launch Cashfree Checkout. Please try again."),
              backgroundColor: AppColors.danger,
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) Navigator.pop(context); // Dismiss loading dialog if open
      setState(() {
        _isCashfreeProcessing = false;
      });
      debugPrint("Exception in _handleCashfreePayment: $e");
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text("Error initializing payment: $e"),
            backgroundColor: AppColors.danger,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  // Callback triggered when Cashfree Native SDK completes checkout successfully
  Future<void> _onCashfreeNativeSuccess(String cfOrderId) async {
    debugPrint("[Cashfree Native] SDK verify triggered for: $cfOrderId");
    if (!mounted) return;

    // Show verification dialog
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: Dialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24, vertical: 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 48,
                  height: 48,
                  child: CircularProgressIndicator(
                    strokeWidth: 3.5,
                    valueColor: AlwaysStoppedAnimation<Color>(AppColors.primary),
                  ),
                ),
                SizedBox(height: 20),
                Text(
                  "Verifying Payment...",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                ),
                SizedBox(height: 8),
                Text(
                  "Confirming transaction securely with server...",
                  style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final verifyOrderId = _currentCfOrderId ?? cfOrderId;
    final verifyResult = await _cashfreeSdk.verifyPaymentWithBackend(
      orderId: orderId,
      cfOrderId: verifyOrderId,
    );

    if (mounted) Navigator.pop(context); // Dismiss verification dialog

    if (verifyResult.isPaid) {
      if (mounted) {
        setState(() {
          _isCashfreeProcessing = false;
          isOnlinePaid = true;
          if (verifyResult.deliveryOtp != null && verifyResult.deliveryOtp!.isNotEmpty) {
            activeOtp = verifyResult.deliveryOtp!;
          }
          paymentMethod = 'Cashfree Gateway';
        });
        _showOnlinePaymentSuccessDialog(
          verifyResult.amount > 0 ? verifyResult.amount : totalAmount,
          activeOtp ?? '----',
        );
      }
    } else if (verifyResult.isPending) {
      setState(() {
        _isCashfreeProcessing = false;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Payment status is pending with the bank. It will update shortly."),
            backgroundColor: Color(0xFFD97706),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } else {
      setState(() {
        _isCashfreeProcessing = false;
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(verifyResult.message.isNotEmpty ? verifyResult.message : "Payment verification failed."),
            backgroundColor: AppColors.danger,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  // Callback triggered when Cashfree Native SDK encounters failure or cancellation
  void _onCashfreeNativeError(CFErrorResponse error, String cfOrderId) {
    debugPrint("[Cashfree Native] SDK error: ${error.getMessage()} (${error.getCode()}) for $cfOrderId");
    if (!mounted) return;

    setState(() {
      _isCashfreeProcessing = false;
    });

    final errorMsg = error.getMessage() ?? 'Payment was not completed.';
    final isCancelled = errorMsg.toLowerCase().contains('cancel') ||
        errorMsg.toLowerCase().contains('back') ||
        (error.getCode()?.toLowerCase().contains('cancel') ?? false);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          isCancelled
              ? "Payment was cancelled. You can retry whenever you are ready."
              : "Payment failed: $errorMsg",
        ),
        backgroundColor: isCancelled ? const Color(0xFF475569) : AppColors.danger,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 4),
      ),
    );
  }

  void _showOnlinePaymentSuccessDialog(double amount, String otp) {
    // 🔔 Instant confirmation sound & vibration on customer device!
    AlarmService.playPaymentSuccessSound();
    final String oId = orderId;
    if (oId.isNotEmpty) {
      SharedPreferences.getInstance().then((p) => p.setBool('has_notified_payment_success_$oId', true));
    }
    AppNotificationService.showPaymentSuccessNotification(
      orderId: oId,
      amount: amount,
      otp: otp,
      partnerName: partnerName,
      paymentMethod: 'Cashfree Gateway',
    );

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: const BoxDecoration(
                color: Color(0xFFDCFCE7),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.check_circle_rounded, color: Color(0xFF15803D), size: 48),
            ),
            const SizedBox(height: 16),
            const Text(
              "Payment Successful!",
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: AppColors.textPrimary),
            ),
            const SizedBox(height: 6),
            Text(
              "Paid ₹${amount.toStringAsFixed(0)} via Cashfree Gateway",
              style: const TextStyle(fontSize: 14, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFECFDF5),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFA7F3D0)),
              ),
              child: Column(
                children: [
                  const Text(
                    "YOUR DELIVERY OTP",
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: Color(0xFF047857), letterSpacing: 0.5),
                  ),
                  const SizedBox(height: 6),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      otp,
                      maxLines: 1,
                      style: const TextStyle(fontSize: 32, fontWeight: FontWeight.w900, letterSpacing: 8, color: Color(0xFF047857)),
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    "Share with delivery partner upon food arrival",
                    style: TextStyle(fontSize: 11, color: Color(0xFF059669)),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF047857),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () => Navigator.pop(ctx),
              child: const Text("View Order Tracking", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
            ),
          ),
        ],
      ),
    );
  }



  void _showPaymentConfirmationDialog(String appName, double amount) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      backgroundColor: Colors.white,
      builder: (BuildContext sheetCtx) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 44,
                  height: 4,
                  decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(10)),
                ),
                const SizedBox(height: 18),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: const Color(0xFFECFDF5),
                    shape: BoxShape.circle,
                    border: Border.all(color: const Color(0xFFA7F3D0), width: 1.5),
                  ),
                  child: const Icon(Icons.payment_rounded, size: 36, color: Color(0xFF059669)),
                ),
                const SizedBox(height: 14),
                Text(
                  "Paying via $appName",
                  style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w900, color: AppColors.textPrimary),
                ),
                const SizedBox(height: 6),
                Text(
                  "Amount: ₹${amount.toStringAsFixed(0)}",
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppColors.primary),
                ),
                const SizedBox(height: 10),
                const Text(
                  "Once you have completed the payment in your app, tap the button below to get your Delivery Verification OTP.",
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: AppColors.textSecondary, height: 1.4),
                ),
                const SizedBox(height: 22),
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF047857),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      elevation: 2,
                    ),
                    icon: const Icon(Icons.check_circle_rounded, color: Colors.white),
                    label: const Text(
                      "✓ I Have Completed Payment",
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    onPressed: () {
                      Navigator.pop(sheetCtx);
                      _confirmOnlinePayment(appName, amount);
                    },
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: AppColors.border),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        icon: const Icon(Icons.refresh_rounded, size: 16, color: AppColors.textPrimary),
                        label: const Text(
                          "Re-open App",
                          style: TextStyle(fontSize: 13, color: AppColors.textPrimary, fontWeight: FontWeight.w700),
                        ),
                        onPressed: () {
                          Navigator.pop(sheetCtx);
                          _handleDirectOnlinePayment(appName, amount);
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Color(0xFFF59E0B)),
                          backgroundColor: const Color(0xFFFEF3C7).withValues(alpha: 0.3),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        icon: const Icon(Icons.payments_rounded, size: 16, color: Color(0xFFB45309)),
                        label: const Text(
                          "Pay COD Instead",
                          style: TextStyle(fontSize: 13, color: Color(0xFFB45309), fontWeight: FontWeight.w800),
                        ),
                        onPressed: () {
                          Navigator.pop(sheetCtx);
                          _handleCodSelection();
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _confirmOnlinePayment(String appName, double amount) async {
    final prefs = await SharedPreferences.getInstance();
    final onlineOtp = await _resolveConsistentOrderOtp(
      prefs,
      currentOtp: activeOtp,
      orderId: orderId,
    );
    await prefs.setString('active_cod_otp', onlineOtp);
    await prefs.setString('payment_method', appName);
    await prefs.setBool('is_online_paid', true);
    await prefs.setBool('is_cod_selected', false);

    setState(() {
      activeOtp = onlineOtp;
      paymentMethod = appName;
      isOnlinePaid = true;
    });

    // Sync to MongoDB backend so delivery partner can verify OTP
    try {
      await http.post(
        ApiConfig.orderUpdateStatus,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': orderId,
          'cod_otp': onlineOtp,
          'payment_method': appName,
          'payment_status': 'paid',
        }),
      );
    } catch (_) {}

    if (!mounted) return;

    // 🔔 Instant confirmation sound & vibration on customer device!
    AlarmService.playPaymentSuccessSound();
    final String oId = orderId;
    if (oId.isNotEmpty) {
      SharedPreferences.getInstance().then((p) => p.setBool('has_notified_payment_success_$oId', true));
    }
    AppNotificationService.showPaymentSuccessNotification(
      orderId: oId,
      amount: amount,
      otp: onlineOtp,
      partnerName: partnerName,
      paymentMethod: appName,
    );

    // Show success dialog with delivery OTP
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.check_circle_rounded, color: AppColors.primary, size: 28),
            SizedBox(width: 8),
            Expanded(
              child: Text("Payment Received!", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              "Paid ₹${amount.toStringAsFixed(0)} via $appName.",
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
            ),
            const SizedBox(height: 10),
            const Text(
              "Share this 4-digit Delivery OTP with your delivery partner when they arrive to receive your food:",
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
            ),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFFECFDF5),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFA7F3D0), width: 1.5),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  onlineOtp,
                  maxLines: 1,
                  style: const TextStyle(
                    fontSize: 34,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 8,
                    color: Color(0xFF047857),
                  ),
                ),
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF047857),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text("Track Delivery"),
          ),
        ],
      ),
    );
  }

  Future<void> _handleCodSelection() async {
    if (isOnlinePaid) return;
    final prefs = await SharedPreferences.getInstance();
    final codOtp = await _resolveConsistentOrderOtp(
      prefs,
      currentOtp: activeOtp,
      orderId: orderId,
    );
    await prefs.setString('active_cod_otp', codOtp);
    await prefs.setString('payment_method', 'Cash on Delivery (COD)');
    await prefs.setBool('is_cod_selected', true);
    await prefs.setBool('is_online_paid', false);

    setState(() {
      activeOtp = codOtp;
      paymentMethod = 'Cash on Delivery (COD)';
      isOnlinePaid = false;
    });

    // Sync OTP to backend MongoDB so Delivery Partner on Device 2 can verify it
    http.post(
      ApiConfig.orderUpdateStatus,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'order_id': orderId,
        'cod_otp': codOtp,
        'payment_method': 'Cash on Delivery (COD)',
        'payment_status': 'pending',
      }),
    ).catchError((_) => http.Response('', 500));

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.vpn_key_rounded, color: Color(0xFFB45309)),
            SizedBox(width: 8),
            Expanded(
              child: Text("Your COD OTP", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text("Share this 4-digit OTP with your delivery partner once you pay cash to receive food:"),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(12),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  codOtp,
                  maxLines: 1,
                  style: const TextStyle(fontSize: 32, fontWeight: FontWeight.w900, letterSpacing: 8, color: Color(0xFFB45309)),
                ),
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primary,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text("OK, I Will Share OTP"),
          ),
        ],
      ),
    );
  }



  void _handleBackNavigation() {
    if (_selectedDeliveredOrder != null) {
      setState(() => _selectedDeliveredOrder = null);
      return;
    }
    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    } else {
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const HomePage()),
        (route) => false,
      );
    }
  }

  void _attachSocketListeners() {
    SocketService.instance.syncFromPrefs();
    if (orderId.isNotEmpty) {
      SocketService.instance.joinOrder(orderId);
    }

    _socketOrderStatusSub = SocketService.instance.onOrderStatusUpdated.listen((payload) {
      if (!mounted) return;
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (orderId.isEmpty || oid == orderId.trim().toUpperCase()) {
        final rawOrder = payload['order'];
        final preloadedOrder =
            rawOrder is Map ? Map<String, dynamic>.from(rawOrder) : null;
        _pollFromBackend(preloadedOrder: preloadedOrder);
      }
    });

    _socketTrackingSub = SocketService.instance.onTrackingUpdated.listen((payload) {
      if (!mounted) return;
      final loc = payload['location'];
      if (loc is! Map) return;
      if (loc['latitude'] == null || loc['longitude'] == null) return;
      final locPid = (loc['partner_id'] ?? payload['partner_id'] ?? '').toString().trim().toLowerCase();
      if (partnerId != null && partnerId!.isNotEmpty && locPid.isNotEmpty) {
        final myDigits = partnerId!.toLowerCase().replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
        final evDigits = locPid.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
        if (locPid != partnerId!.toLowerCase() && (myDigits.isEmpty || evDigits.isEmpty || myDigits != evDigits)) {
          return;
        }
      }
      final newLoc = LatLng(
        (loc['latitude'] as num).toDouble(),
        (loc['longitude'] as num).toDouble(),
      );
      if (_partnerLocation.latitude != newLoc.latitude || _partnerLocation.longitude != newLoc.longitude) {
        setState(() {
          _partnerLocation = newLoc;
        });
      }
    });

    _socketConnSub = SocketService.instance.onConnectionChanged.listen((connected) {
      if (connected && mounted) {
        _pollFromBackend();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _cashfreeSdk.initCallbacks(
      onSuccess: _onCashfreeNativeSuccess,
      onError: _onCashfreeNativeError,
    );
    _loadInitialPrefs();
    _fetchDeliveredOrders();
    _attachSocketListeners();
    _pollFromBackend();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      _pollTickCount++;
      // Event-driven via Socket.IO when connected; poll every 2.5s if socket drops, or 15s safety sync
      if (SocketService.instance.isConnected && (_pollTickCount % 6 != 0)) {
        return;
      }
      _pollFromBackend();
    });
    // Auto open Cashfree if requested
    if (widget.autoOpenCashfree) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final amount = widget.autoAmount ?? totalAmount;
        _handleCashfreePayment(amount);
      });
    }
  }



  @override
  Widget build(BuildContext context) {
    final bool isOrderActive =
        hasActiveOrder &&
        orderStatus != 'delivered' &&
        orderStatus != 'completed' &&
        orderStatus != 'cancelled';
    final bool isShowingLiveTracking = isOrderActive && isPartnerAccepted;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackNavigation();
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                "Order Tracking & Bill",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.toolbarTitle,
              ),
              Text(
                orderId,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
              ),
            ],
          ),
          backgroundColor: Colors.white,
          elevation: 0,
          scrolledUnderElevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: AppColors.textPrimary),
            onPressed: _handleBackNavigation,
          ),
      ),
      body: !isOrderActive
          ? _buildDeliveredOrdersView()
          : (!isPartnerAccepted
              ? _buildWaitingForPartnerView()
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Order Status Badge Card
                      _buildOrderStatusHeaderCard(),
                      const SizedBox(height: 16),

                      // LIVE LOCATION MAP (Customer tracks delivery person's live location)
                      _buildLiveLocationMapCard(),
                      const SizedBox(height: 16),

                      // Delivery Partner Profile Card
                      _buildDeliveryPartnerInfoCard(),
                      const SizedBox(height: 16),

                      // ORDERED ITEMS CHECKLIST (Live synced as partner checks items)
                      _buildOrderedItemsChecklistCard(),
                      const SizedBox(height: 16),

                      // Order Steps Timeline
                      _buildOrderTimelineCard(),
                      const SizedBox(height: 16),

                      // CONDITIONAL BILL CONTAINER (Shown as soon as delivery partner confirms and sends bill)
                      if (!isBillConfirmed && !isBillSent && orderStatus != 'bill_sent' && orderStatus != 'in_transit' && orderStatus != 'delivered')
                        _buildWaitingForBillCard()
                      else
                        _buildBillDetailsCard(),

                      const SizedBox(height: 16),

                      // ORDER OTP CARD (Shown below the customer bill and above the cancel button)
                      _buildOrderOtpCard(),

                      const SizedBox(height: 16),

                      // Cancel Order button for customer (Active if not delivered)
                      if (orderStatus != 'delivered' && orderStatus != 'cancelled')
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: OutlinedButton.icon(
                            onPressed: _cancelOrderFromCustomer,
                            icon: const Icon(Icons.cancel_outlined, size: 18, color: AppColors.danger),
                            label: const Text(
                              "Cancel Order",
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppColors.danger),
                            ),
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: Color(0xFFFCA5A5), width: 1.2),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                              backgroundColor: const Color(0xFFFEF2F2),
                            ),
                          ),
                        ),

                      const SizedBox(height: 100),
                    ],
                  ),
                )),
      bottomNavigationBar: isShowingLiveTracking
          ? _buildPayBottomBar()
          : const CustomerBottomNavBar(currentIndex: 2),
    ),
  );
}

  // Customer cancels active order with cancellation reasons
  Future<void> _cancelOrderFromCustomer() async {
    String selectedReason = "Placed order by mistake";
    final TextEditingController reasonController = TextEditingController();
    final List<String> reasons = [
      "Placed order by mistake",
      "Wait time is too long",
      "Wrong delivery location / items",
      "Change of mind",
      "Other reason",
    ];

    final reasonConfirmed = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(
              children: [
                Icon(Icons.cancel_rounded, color: AppColors.danger, size: 22),
                SizedBox(width: 8),
                Expanded(
                  child: Text('Cancel Order', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "Please select a reason for cancelling this order:",
                    style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
                  ),
                  const SizedBox(height: 14),
                  ...reasons.map((r) {
                    final isSel = selectedReason == r;
                    return InkWell(
                      onTap: () {
                        setDialogState(() {
                          selectedReason = r;
                        });
                      },
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: isSel ? const Color(0xFFFEE2E2) : const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: isSel ? const Color(0xFFEF4444) : const Color(0xFFE2E8F0),
                            width: isSel ? 1.5 : 1.0,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              isSel ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                              size: 18,
                              color: isSel ? const Color(0xFFDC2626) : AppColors.textSecondary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                r,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: isSel ? FontWeight.w700 : FontWeight.w500,
                                  color: isSel ? const Color(0xFF991B1B) : AppColors.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                  if (selectedReason == "Other reason") ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: reasonController,
                      maxLines: 2,
                      decoration: InputDecoration(
                        hintText: 'Enter specific reason...',
                        hintStyle: const TextStyle(fontSize: 12),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                        contentPadding: const EdgeInsets.all(10),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                child: const Text('Keep Order', style: TextStyle(color: AppColors.textSecondary, fontWeight: FontWeight.w600)),
                onPressed: () => Navigator.pop(dlgCtx, false),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.danger,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                ),
                child: const Text('Confirm Cancel', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                onPressed: () => Navigator.pop(dlgCtx, true),
              ),
            ],
          );
        },
      ),
    );

    if (reasonConfirmed != true) return;

    final finalReason = selectedReason == "Other reason" && reasonController.text.trim().isNotEmpty
        ? reasonController.text.trim()
        : selectedReason;

    try {
      final res = await http.post(
        ApiConfig.orderCancel,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': orderId,
          'cancel_reason': finalReason,
          'cancelled_by': 'customer',
        }),
      );
      if (res.statusCode == 400) {
        final data = jsonDecode(res.body);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(data['error'] ?? 'Order cannot be cancelled once accepted.'),
              backgroundColor: AppColors.danger,
            ),
          );
        }
        return;
      }
    } catch (_) {}

    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('has_active_order', false);
    await prefs.remove('active_order_id');
    await prefs.setString('active_order_status', 'cancelled');
    await prefs.setBool('active_order_partner_accepted', false);

    if (mounted) {
      setState(() {
        hasActiveOrder = false;
        orderStatus = 'cancelled';
        isPartnerAccepted = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.cancel_rounded, color: Colors.white, size: 20),
              const SizedBox(width: 8),
              Expanded(child: Text("Order $orderId cancelled: $finalReason")),
            ],
          ),
          backgroundColor: AppColors.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _fetchDeliveredOrders() async {
    final prefs = await SharedPreferences.getInstance();
    final mobile = prefs.getString('mobile_number') ?? prefs.getString('user_mobile') ?? '';
    final userId = prefs.getString('user_id') ?? (mobile.isNotEmpty ? mobile : 'USR-001');
    final cacheKey = 'cached_delivered_orders_$userId';

    // Load cached delivered orders immediately so UI renders without waiting for network
    if (_deliveredOrders.isEmpty) {
      final cachedJson = prefs.getString(cacheKey);
      if (cachedJson != null && cachedJson.isNotEmpty) {
        try {
          final List decoded = jsonDecode(cachedJson);
          if (mounted) {
            setState(() {
              _deliveredOrders = decoded;
              _isLoadingDeliveredOrders = false;
            });
          }
        } catch (_) {}
      }
    }

    if (mounted && _deliveredOrders.isEmpty) {
      setState(() => _isLoadingDeliveredOrders = true);
    } else if (mounted) {
      setState(() => _isRefreshingDeliveredOrders = true);
    }

    try {
      final res = await http
          .get(ApiConfig.orderUser(userId))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final List orders = data['orders'] ?? [];
        final delivered = orders.where((o) {
          final st = (o['status'] ?? '').toString().trim().toLowerCase();
          return st == 'delivered';
        }).toList();
        await prefs.setString(cacheKey, jsonEncode(delivered));
        if (mounted) {
          setState(() {
            _deliveredOrders = delivered;
            _isLoadingDeliveredOrders = false;
            _isRefreshingDeliveredOrders = false;
          });
        }
        return;
      }
    } catch (e) {
      debugPrint("Error fetching delivered orders: $e");
    }

    if (mounted) {
      setState(() {
        _isLoadingDeliveredOrders = false;
        _isRefreshingDeliveredOrders = false;
      });
    }
  }

  String _formatHistoryDateTime(dynamic dateVal) {
    if (dateVal == null) return "Recent Order";
    try {
      final dt = DateTime.parse(dateVal.toString()).toLocal();
      const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
      final mName = months[dt.month - 1];
      final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
      final m = dt.minute.toString().padLeft(2, '0');
      final ampm = dt.hour >= 12 ? 'PM' : 'AM';
      return "${dt.day.toString().padLeft(2, '0')} $mName ${dt.year}, $h:$m $ampm";
    } catch (_) {
      return dateVal.toString();
    }
  }

  String _formatShortDate(DateTime dt) {
    const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    return "${dt.day.toString().padLeft(2, '0')} ${months[dt.month - 1]} ${dt.year}";
  }

  bool _isSameCalendarDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  List<dynamic> _getFilteredDeliveredOrders() {
    if (_selectedDateFilter == 'all') return _deliveredOrders;

    final now = DateTime.now();
    DateTime? targetDate;
    if (_selectedDateFilter == 'today') {
      targetDate = now;
    } else if (_selectedDateFilter == 'yesterday') {
      targetDate = now.subtract(const Duration(days: 1));
    } else if (_selectedDateFilter == 'custom' && _customFilterDate != null) {
      targetDate = _customFilterDate;
    }

    if (targetDate == null) return _deliveredOrders;

    return _deliveredOrders.where((order) {
      final rawDate = order['delivered_at'] ?? order['created_at'];
      if (rawDate == null) return false;
      try {
        final dt = DateTime.parse(rawDate.toString()).toLocal();
        return _isSameCalendarDay(dt, targetDate!);
      } catch (_) {
        return false;
      }
    }).toList();
  }

  Future<void> _pickCustomFilterDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _customFilterDate ?? now,
      firstDate: DateTime(2024),
      lastDate: now,
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: const ColorScheme.light(
              primary: AppColors.primary,
              onPrimary: Colors.white,
              onSurface: AppColors.textPrimary,
            ),
          ),
          child: child!,
        );
      },
    );
    if (picked != null && mounted) {
      setState(() {
        _customFilterDate = picked;
        _selectedDateFilter = 'custom';
      });
    }
  }

  // 1. Delivered Orders View with Date Filter (Shown when no active order is running)
  Widget _buildDeliveredOrdersView() {
    if (_selectedDeliveredOrder != null) {
      return _buildDeliveredOrderFullDetailsView(_selectedDeliveredOrder);
    }

    final filteredOrders = _getFilteredDeliveredOrders();

    return Column(
      children: [
        // Date Filter Bar (Always stays visible, even while refreshing)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(bottom: BorderSide(color: AppColors.border, width: 1)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    "Delivered Orders",
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_isRefreshingDeliveredOrders) ...[
                        const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: AppColors.primary,
                          ),
                        ),
                        const SizedBox(width: 8),
                      ],
                      Text(
                        "${filteredOrders.length} ${filteredOrders.length == 1 ? 'order' : 'orders'}",
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _buildDateFilterChip(
                      label: "All",
                      isSelected: _selectedDateFilter == 'all',
                      onTap: () => setState(() => _selectedDateFilter = 'all'),
                    ),
                    const SizedBox(width: 8),
                    _buildDateFilterChip(
                      label: "Today",
                      isSelected: _selectedDateFilter == 'today',
                      onTap: () => setState(() => _selectedDateFilter = 'today'),
                    ),
                    const SizedBox(width: 8),
                    _buildDateFilterChip(
                      label: "Yesterday",
                      isSelected: _selectedDateFilter == 'yesterday',
                      onTap: () => setState(() => _selectedDateFilter = 'yesterday'),
                    ),
                    const SizedBox(width: 8),
                    _buildDateFilterChip(
                      label: _selectedDateFilter == 'custom' && _customFilterDate != null
                          ? _formatShortDate(_customFilterDate!)
                          : "Pick Date",
                      icon: Icons.calendar_today_rounded,
                      isSelected: _selectedDateFilter == 'custom',
                      onTap: _pickCustomFilterDate,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),

        // Delivered Orders List (Order History design template)
        Expanded(
          child: (_isLoadingDeliveredOrders && _deliveredOrders.isEmpty)
              ? const Center(child: CircularProgressIndicator(color: AppColors.primary))
              : RefreshIndicator(
            onRefresh: _fetchDeliveredOrders,
            color: AppColors.primary,
            child: filteredOrders.isEmpty
                ? ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    children: [
                      SizedBox(height: MediaQuery.of(context).size.height * 0.18),
                      Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(20),
                              decoration: BoxDecoration(
                                color: AppColors.primaryLight,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.receipt_long_rounded,
                                size: 54,
                                color: AppColors.primaryDark,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              _selectedDateFilter == 'all'
                                  ? "No Delivered Orders Yet"
                                  : "No Orders Found",
                              style: const TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w800,
                                color: AppColors.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 32),
                              child: Text(
                                _selectedDateFilter == 'all'
                                    ? "Your delivered food orders will be displayed here."
                                    : "No delivered orders found for the selected date.",
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: AppColors.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  )
                : ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: EdgeInsets.fromLTRB(
                      16,
                      16,
                      16,
                      16 + MediaQuery.paddingOf(context).bottom,
                    ),
                    itemCount: filteredOrders.length,
                    itemBuilder: (context, index) {
                      final order = filteredOrders[index];
                      final orderIdText = order['order_id'] ?? 'ORD-000';
                      final food = order['item_name'] ?? 'Food item';
                      final num grandTotal = order['grand_total'] ?? order['budget'] ?? 0;
                      final partner = order['partner_name'] ?? 'Delivery Partner';
                      final status = (order['status'] ?? 'delivered').toString().toUpperCase();
                      final isDelivered = status == 'DELIVERED';
                      final createdAt = order['delivered_at'] ?? order['created_at'];

                      return InkWell(
                        onTap: () {
                          setState(() {
                            _selectedDeliveredOrder = order;
                          });
                        },
                        borderRadius: BorderRadius.circular(18),
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 16),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: isDelivered ? const Color(0xFF86EFAC) : AppColors.border,
                            width: isDelivered ? 1.2 : 1,
                          ),
                          boxShadow: AppColors.subtleShadow,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Row(
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                          decoration: BoxDecoration(
                                            color: isDelivered ? const Color(0xFFDCFCE7) : AppColors.primaryLight,
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          child: Text(
                                            status,
                                            style: TextStyle(
                                              color: isDelivered ? const Color(0xFF15803D) : AppColors.primaryDark,
                                              fontWeight: FontWeight.w800,
                                              fontSize: 10,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Flexible(
                                          child: Text(
                                            orderIdText,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                              color: AppColors.textSecondary,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    "₹${grandTotal.toStringAsFixed(0)}",
                                    style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w900,
                                      color: AppColors.primaryDark,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              Text(
                                food,
                                style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  const Icon(Icons.two_wheeler_rounded, size: 16, color: AppColors.textSecondary),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      "Rider: $partner",
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        color: AppColors.textSecondary,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const Divider(height: 20),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Text(
                                      _formatHistoryDateTime(createdAt),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 11, color: AppColors.textMuted),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: AppColors.background,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      order['payment_method'] ?? 'COD',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.textSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                    },
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildOrderDetailRow(
    String label,
    String value, {
    bool isBold = false,
    Color? valueColor,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: isBold ? FontWeight.w700 : FontWeight.w500,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: isBold ? 15 : 13,
                fontWeight: isBold ? FontWeight.w800 : FontWeight.w600,
                color: valueColor ?? AppColors.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeliveredOrderFullDetailsView(dynamic order) {
    final String orderIdText = (order['order_id'] ?? 'ORD-000').toString();
    final String food = (order['item_name'] ?? 'Food item').toString();
    final int qty = int.tryParse(order['quantity']?.toString() ?? '') ?? 1;
    final String hotel = (order['preferred_hotel'] ?? order['hotel_name'] ?? '').toString().trim();
    final String partner = (order['partner_name'] ?? 'Delivery Partner').toString();
    final String partnerPhone = (order['partner_phone'] ?? '').toString().trim();
    final String address = (order['delivery_address'] ?? '').toString().trim();
    final String paymentMethod = (order['payment_method'] ?? 'COD').toString();
    final String paymentStatus = (order['payment_status'] ?? 'paid').toString().toUpperCase();
    final num grandTotal = order['grand_total'] ?? order['budget'] ?? 0;
    final num itemTotal = order['item_total'] ?? order['budget'] ?? grandTotal;
    final num deliveryFee = order['delivery_fee'] ?? order['delivery_earnings'] ?? 0;
    final num tip = order['tip_amount'] ?? 0;
    final dynamic createdAt = order['created_at'];
    final dynamic deliveredAt = order['delivered_at'];
    final String billImgUrl = (order['bill_image_url'] ?? '').toString().trim();
    final List<dynamic> orderedItems =
        order['ordered_items'] is List ? (order['ordered_items'] as List) : [];

    return Column(
      children: [
        // Top Bar to return to Delivered Orders list
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: const BoxDecoration(
            color: Colors.white,
            border: Border(bottom: BorderSide(color: AppColors.border, width: 1)),
          ),
          child: InkWell(
            onTap: () => setState(() => _selectedDeliveredOrder = null),
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Row(
                children: [
                  const Icon(Icons.arrow_back_rounded, size: 20, color: AppColors.primaryDark),
                  const SizedBox(width: 8),
                  const Text(
                    'All Delivered Orders',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppColors.primaryDark,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    orderIdText,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Full-Page Customer-Friendly Order Details
        Expanded(
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
              16,
              16,
              16,
              24 + MediaQuery.paddingOf(context).bottom,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 1. Delivered Status Hero Card
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF0FDF4),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: const Color(0xFF86EFAC), width: 1.2),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 46,
                        height: 46,
                        decoration: const BoxDecoration(
                          color: Color(0xFF16A34A),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.check_rounded, color: Colors.white, size: 26),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Order Delivered',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w800,
                                color: Color(0xFF15803D),
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              deliveredAt != null
                                  ? 'Delivered on ${_formatHistoryDateTime(deliveredAt)}'
                                  : (createdAt != null
                                      ? 'Ordered on ${_formatHistoryDateTime(createdAt)}'
                                      : orderIdText),
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF166534),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // 2. What You Ordered
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AppColors.border),
                    boxShadow: AppColors.subtleShadow,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.restaurant_menu_rounded, size: 18, color: AppColors.primaryDark),
                          SizedBox(width: 8),
                          Text(
                            'Your Order',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 20),
                      Text(
                        qty > 1 ? '$food (x$qty)' : food,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      if (hotel.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            const Icon(Icons.storefront_rounded, size: 15, color: AppColors.textSecondary),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                hotel,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: AppColors.textSecondary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (orderedItems.isNotEmpty) ...[
                        const Divider(height: 18),
                        ...orderedItems.map((it) {
                          final name = (it is Map ? (it['name'] ?? it['item_name'] ?? '') : it).toString();
                          final iQty = it is Map ? (it['quantity'] ?? 1) : 1;
                          final iPrice = it is Map ? (it['price'] ?? it['amount']) : null;
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Text(
                                    '$name  x$iQty',
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                ),
                                if (iPrice != null)
                                  Text(
                                    '₹$iPrice',
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                              ],
                            ),
                          );
                        }),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // 3. Delivery Partner & Address
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AppColors.border),
                    boxShadow: AppColors.subtleShadow,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.two_wheeler_rounded, size: 18, color: AppColors.primaryDark),
                          SizedBox(width: 8),
                          Text(
                            'Delivery Details',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 20),
                      _buildOrderDetailRow('Delivery Partner', partner),
                      if (partnerPhone.isNotEmpty)
                        _buildOrderDetailRow('Partner Phone', partnerPhone),
                      if (address.isNotEmpty)
                        _buildOrderDetailRow('Delivered To', address),
                      if (createdAt != null)
                        _buildOrderDetailRow('Order Time', _formatHistoryDateTime(createdAt)),
                      if (deliveredAt != null)
                        _buildOrderDetailRow('Delivered Time', _formatHistoryDateTime(deliveredAt)),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // 4. Bill & Payment Summary
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AppColors.border),
                    boxShadow: AppColors.subtleShadow,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.receipt_long_rounded, size: 18, color: AppColors.primaryDark),
                          SizedBox(width: 8),
                          Text(
                            'Bill Summary',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ],
                      ),
                      const Divider(height: 20),
                      _buildOrderDetailRow('Item Total', '₹${itemTotal.toStringAsFixed(0)}'),
                      _buildOrderDetailRow(
                        'Delivery Fee',
                        deliveryFee > 0 ? '₹${deliveryFee.toStringAsFixed(0)}' : 'FREE',
                        valueColor: deliveryFee > 0 ? null : const Color(0xFF15803D),
                      ),
                      if (tip > 0)
                        _buildOrderDetailRow('Rider Tip', '₹${tip.toStringAsFixed(0)}'),
                      const Divider(height: 18),
                      _buildOrderDetailRow(
                        'Total Paid',
                        '₹${grandTotal.toStringAsFixed(0)}',
                        isBold: true,
                        valueColor: AppColors.primaryDark,
                      ),
                      const SizedBox(height: 6),
                      _buildOrderDetailRow('Payment Mode', paymentMethod),
                      _buildOrderDetailRow(
                        'Payment Status',
                        paymentStatus,
                        valueColor: const Color(0xFF15803D),
                      ),
                    ],
                  ),
                ),

                if (billImgUrl.startsWith('http')) ...[
                  const SizedBox(height: 16),
                  InkWell(
                    onTap: () {
                      showDialog<void>(
                        context: context,
                        builder: (dlgCtx) => Dialog(
                          backgroundColor: Colors.black,
                          insetPadding: const EdgeInsets.all(12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Stack(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(16),
                                child: InteractiveViewer(
                                  child: Image.network(
                                    billImgUrl,
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, __, ___) => const Padding(
                                      padding: EdgeInsets.all(24),
                                      child: Text(
                                        'Unable to load receipt',
                                        style: TextStyle(color: Colors.white),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 8,
                                right: 8,
                                child: CircleAvatar(
                                  backgroundColor: Colors.black54,
                                  child: IconButton(
                                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                                    onPressed: () => Navigator.pop(dlgCtx),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                    borderRadius: BorderRadius.circular(18),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: AppColors.border),
                        boxShadow: AppColors.subtleShadow,
                      ),
                      child: Row(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.network(
                              billImgUrl,
                              width: 68,
                              height: 68,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                width: 68,
                                height: 68,
                                color: AppColors.background,
                                child: const Icon(Icons.receipt_long_rounded, color: AppColors.textSecondary),
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Bill Receipt',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.textPrimary,
                                  ),
                                ),
                                SizedBox(height: 4),
                                Text(
                                  'Tap to view full receipt',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: AppColors.textSecondary,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Icon(
                            Icons.open_in_full_rounded,
                            size: 18,
                            color: AppColors.primaryDark,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDateFilterChip({
    required String label,
    required bool isSelected,
    required VoidCallback onTap,
    IconData? icon,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected ? AppColors.primary : AppColors.background,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? AppColors.primary : AppColors.border,
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 13,
                color: isSelected ? Colors.white : AppColors.textSecondary,
              ),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: isSelected ? Colors.white : AppColors.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 2. Waiting State: Order Placed, Waiting for Partner to Accept
  Widget _buildWaitingForPartnerView() {
    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 84,
                height: 84,
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFFBFDBFE), width: 2),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF3B82F6).withValues(alpha: 0.15),
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: const Center(
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: CircularProgressIndicator(
                      strokeWidth: 3.5,
                      color: Color(0xFF2563EB),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                "Connecting to your delivery person...",
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 19,
                  fontWeight: FontWeight.w900,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                "Order $orderId placed successfully!\nSearching and connecting to a nearby delivery partner...",
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 13,
                  color: AppColors.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 20),

              // Item and Address summary card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.03), blurRadius: 10, offset: const Offset(0, 3)),
                  ],
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEF3C7),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(Icons.restaurant_rounded, color: Color(0xFFD97706), size: 18),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text("Food Ordered", style: TextStyle(fontSize: 11, color: AppColors.textSecondary, fontWeight: FontWeight.w600)),
                              const SizedBox(height: 2),
                              Text(itemName, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 20, thickness: 0.8),
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: AppColors.primaryLight,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(Icons.location_on_rounded, color: AppColors.primaryDark, size: 18),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text("Delivery Address", style: TextStyle(fontSize: 11, color: AppColors.textSecondary, fontWeight: FontWeight.w600)),
                              const SizedBox(height: 2),
                              Text(
                                customerAddress,
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // Info banner with Expanded so it never overflows
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.info_outline_rounded, size: 16, color: AppColors.textSecondary),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Rider details & tracking map will appear once partner accepts",
                        style: TextStyle(fontSize: 12, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // Cancel Order button
              SizedBox(
                width: double.infinity,
                height: 48,
                child: OutlinedButton.icon(
                  onPressed: _cancelOrderFromCustomer,
                  icon: const Icon(Icons.cancel_outlined, size: 18, color: AppColors.danger),
                  label: const Text(
                    "Cancel Order",
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppColors.danger),
                  ),
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: Color(0xFFFCA5A5), width: 1.2),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    backgroundColor: const Color(0xFFFEF2F2),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Status Header
  Widget _buildOrderStatusHeaderCard() {
    Color bg;
    Color fg;
    String statusText;
    IconData icon;

    if (orderStatus == 'delivered') {
      bg = const Color(0xFFDCFCE7);
      fg = const Color(0xFF15803D);
      statusText = "Order Delivered • Payment Verified";
      icon = Icons.check_circle_rounded;
    } else if (orderStatus == 'in_transit' || (isBillSent && orderStatus != 'delivered')) {
      bg = const Color(0xFFDCFCE7);
      fg = const Color(0xFF15803D);
      statusText = "Bill Ready • Out for Delivery";
      icon = Icons.two_wheeler_rounded;
    } else if (orderStatus == 'queued_accepted') {
      bg = const Color(0xFFEEF2FF);
      fg = const Color(0xFF4338CA);
      statusText = "Partner Assigned • Completing Previous Order";
      icon = Icons.layers_rounded;
    } else if (orderStatus == 'purchasing_food') {
      bg = const Color(0xFFFEF3C7);
      fg = const Color(0xFFB45309);
      statusText = "Partner Purchasing Food at Restaurant";
      icon = Icons.shopping_basket_rounded;
    } else if (isPartnerAccepted) {
      bg = const Color(0xFFFEF3C7);
      fg = const Color(0xFFB45309);
      statusText = "Delivery Partner Connected • Heading to Shop";
      icon = Icons.storefront_rounded;
    } else {
      bg = const Color(0xFFEFF6FF);
      fg = const Color(0xFF2563EB);
      statusText = "Connecting Delivery Partner...";
      icon = Icons.hourglass_top_rounded;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: fg.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          Icon(icon, color: fg, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  statusText,
                  style: TextStyle(fontWeight: FontWeight.w800, color: fg, fontSize: 13),
                ),
                Text(
                  "Item: $itemName",
                  style: TextStyle(fontSize: 12, color: fg.withValues(alpha: 0.8)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // Live Location GPS Tracking Map Card
  Widget _buildLiveLocationMapCard() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.border),
        boxShadow: AppColors.subtleShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Row(
                    children: [
                      Icon(Icons.location_on_rounded, color: Color(0xFFEA580C), size: 20),
                      SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          "Delivery Person Live Location",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: AppColors.primaryLight,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.radar_rounded, color: AppColors.primary, size: 12),
                      SizedBox(width: 4),
                      Text(
                        "LIVE GPS",
                        style: TextStyle(color: AppColors.primary, fontSize: 10, fontWeight: FontWeight.w900),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),

          // Swiggy/Zomato-style Live Delivery Partner Tracking Map
          CustomerLiveTrackingMap(
            riderLocation: _partnerLocation,
            customerLocation: _customerLocation,
            partnerName: partnerName,
            customerAddress: customerAddress,
            statusLabel: orderStatus == 'in_transit'
                ? 'Out for delivery to you'
                : (orderStatus == 'bill_sent' || orderStatus == 'picked_up'
                    ? 'Picked up • Heading to you'
                    : (orderStatus == 'queued_accepted'
                        ? 'Assigned • Please wait until previous order completes'
                        : (isPartnerAccepted
                            ? 'Partner is picking up your order'
                            : 'Connecting delivery partner...'))),
            height: (MediaQuery.sizeOf(context).height * 0.52).clamp(380.0, 500.0),
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(20)),
            showBottomAddressBar: true,
          ),
        ],
      ),
    );
  }

  Widget _buildPartnerAvatarImage() {
    String? img = partnerProfilePicture?.trim();
    if (img != null && img.isNotEmpty) {
      if (img.startsWith('/')) {
        img = '${ApiConfig.baseUrl}$img';
      }
      if (img.startsWith('http://') || img.startsWith('https://')) {
        return Image.network(
          img,
          cacheWidth: 200,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _buildFallbackPartnerAvatar(),
        );
      } else if (img.startsWith('file:') || img.contains('\\') || (!img.contains('/') && File(img).existsSync())) {
        final f = File(img);
        if (f.existsSync()) {
          return Image.file(
            f,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => _buildFallbackPartnerAvatar(),
          );
        }
      }
      try {
        final b64 = img.contains(',') ? img.split(',').last.trim() : img;
        final bytes = base64Decode(b64);
        return Image.memory(
          bytes,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => _buildFallbackPartnerAvatar(),
        );
      } catch (_) {}
    }
    return _buildFallbackPartnerAvatar();
  }

  Widget _buildFallbackPartnerAvatar() {
    return Container(
      color: AppColors.primaryLight,
      alignment: Alignment.center,
      child: const Icon(Icons.person_rounded, color: AppColors.primaryDark, size: 30),
    );
  }

  // Delivery Partner Information Card
  Widget _buildDeliveryPartnerInfoCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
        boxShadow: AppColors.subtleShadow,
      ),
      child: Row(
        children: [
          // Partner Profile Avatar
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xFF10B981), width: 2),
            ),
            child: ClipOval(
              child: _buildPartnerAvatarImage(),
            ),
          ),
          const SizedBox(width: 14),

          // Partner Details
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  (partnerName.isNotEmpty && partnerName != 'Delivery Partner') ? partnerName : "Delivery Partner",
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: AppColors.textPrimary),
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    ...List.generate(
                      5,
                      (_) => const Icon(Icons.star_rounded, color: Color(0xFFF59E0B), size: 14),
                    ),
                    const SizedBox(width: 4),
                    const Flexible(
                      child: Text(
                        "4.9 • Verified Partner",
                        style: TextStyle(fontSize: 11, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                if (partnerPhone.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    partnerPhone,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: AppColors.primaryDark, fontWeight: FontWeight.w700),
                  ),
                ],
                if (agreedPriceRange != null && agreedPriceRange!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCFCE7),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFF86EFAC)),
                    ),
                    child: Text(
                      "Agreed Budget: ₹$agreedPriceRange",
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF166534),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),

          // Call Button
          IconButton.filled(
            style: IconButton.styleFrom(
              backgroundColor: AppColors.primaryLight,
              foregroundColor: AppColors.primary,
            ),
            icon: const Icon(Icons.phone_rounded, size: 20),
            tooltip: 'Call Partner',
            onPressed: () async {
              await PhoneCallService.callNumber(
                context,
                partnerPhone,
                emptyMessage: "Delivery partner contact number not available yet",
              );
            },
          ),
          const SizedBox(width: 8),
          // Chat Button
          IconButton.filled(
            style: IconButton.styleFrom(
              backgroundColor: const Color(0xFFFEF3C7),
              foregroundColor: const Color(0xFFD97706),
            ),
            icon: const Icon(Icons.chat_bubble_rounded, size: 20),
            tooltip: 'Chat with Partner',
            onPressed: () {
              OrderChatSheet.show(
                context,
                orderId: orderId,
                senderRole: 'customer',
                otherPartyName: partnerName,
                otherPartyPhone: partnerPhone,
              );
            },
          ),
        ],
      ),
    );
  }


  // ORDERED ITEMS CHECKLIST CARD (Live synced as delivery partner picks up items at the restaurant)
  Widget _buildOrderedItemsChecklistCard() {
    final displayItems = checklistItems.isNotEmpty
        ? checklistItems
        : [
            {
              'name': itemName,
              'quantity': orderQuantity,
              'price': itemTotal > 0 ? (itemTotal / (orderQuantity > 0 ? orderQuantity : 1)) : 150.0,
              'is_collected': isBillConfirmed || isBillSent,
            }
          ];

    final collectedCount = displayItems.where((i) => i['is_collected'] == true).length;
    final totalCount = displayItems.length;
    final isAllCollected = totalCount > 0 && collectedCount == totalCount;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: isAllCollected ? const Color(0xFF10B981) : const Color(0xFFF59E0B).withValues(alpha: 0.5),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: isAllCollected ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        isAllCollected ? Icons.checklist_rtl_rounded : Icons.fact_check_outlined,
                        size: 20,
                        color: isAllCollected ? const Color(0xFF166534) : const Color(0xFFB45309),
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Flexible(
                      child: Text(
                        "Ordered Items Checklist",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: isAllCollected ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isAllCollected ? const Color(0xFF86EFAC) : const Color(0xFFFDE68A),
                  ),
                ),
                child: Text(
                  "$collectedCount/$totalCount Collected",
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: isAllCollected ? const Color(0xFF166534) : const Color(0xFFB45309),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Divider(height: 1),
          const SizedBox(height: 10),

          // Items list with real-time collected badges
          ...displayItems.asMap().entries.map((entry) {
            final item = entry.value;
            final bool isCollected = item['is_collected'] == true;
            final String name = item['name'] ?? 'Item';
            final String hotel = (item['hotel'] ?? item['hotel_name'] ?? '').toString().trim();
            final int qty = (item['quantity'] as num?)?.toInt() ?? 1;
            final double price = (item['price'] as num?)?.toDouble() ?? 0.0;

            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: isCollected ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isCollected ? const Color(0xFFBBF7D0) : const Color(0xFFE2E8F0),
                ),
              ),
              child: Row(
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 300),
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isCollected ? const Color(0xFF10B981) : Colors.transparent,
                      border: Border.all(
                        color: isCollected ? const Color(0xFF10B981) : const Color(0xFF94A3B8),
                        width: 1.5,
                      ),
                    ),
                    child: Icon(
                      isCollected ? Icons.check : Icons.circle_outlined,
                      size: 14,
                      color: isCollected ? Colors.white : Colors.transparent,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "$qty × $name",
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: isCollected ? const Color(0xFF14532D) : AppColors.textPrimary,
                          ),
                        ),
                        if (hotel.isNotEmpty)
                          Text(
                            hotel,
                            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppColors.primaryDark),
                          ),
                        if (price > 0)
                          Text(
                            "₹${price.toStringAsFixed(0)} each",
                            style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                          ),
                      ],
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: isCollected ? const Color(0xFFDCFCE7) : const Color(0xFFFFF7ED),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: isCollected ? const Color(0xFF86EFAC) : const Color(0xFFFFEDD5),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!isCollected) ...[
                          const SizedBox(
                            width: 8,
                            height: 8,
                            child: CircularProgressIndicator(strokeWidth: 1.5, color: Color(0xFFEA580C)),
                          ),
                          const SizedBox(width: 4),
                        ],
                        Text(
                          isCollected ? "Collected" : "Collecting...",
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: isCollected ? const Color(0xFF15803D) : const Color(0xFFC2410C),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          }),

          const SizedBox(height: 6),
          Row(
            children: [
              const Icon(Icons.sync_rounded, size: 13, color: AppColors.textSecondary),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  isAllCollected
                      ? "All items collected by $partnerName ✓"
                      : "Live synced with $partnerName's device as items are picked up",
                  style: const TextStyle(fontSize: 11, color: AppColors.textSecondary),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

    // Stepper Timeline (Activity-Driven Milestones)
  Widget _buildOrderTimelineCard() {
    final bool s2Done = isPartnerAccepted;
    final bool s3Done = orderStatus == 'bill_sent' || orderStatus == 'in_transit' || orderStatus == 'delivered';
    final bool s4Done = isBillSent || orderStatus == 'in_transit' || orderStatus == 'delivered';
    final bool s5Done = orderStatus == 'delivered';
    final bool s6Done = orderStatus == 'delivered';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("Live Delivery Progress", style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
          const SizedBox(height: 12),
          _buildStepRow(1, "Order Placed", "Item: $itemName", isDone: true),
          _buildStepRow(
            2,
            "Partner Connected",
            orderStatus == 'queued_accepted'
                ? "$partnerName assigned • Completing previous order"
                : (s2Done ? "$partnerName accepted your order" : "Waiting for nearby delivery partner to accept..."),
            isDone: s2Done,
            isCurrent: !s2Done,
          ),
          _buildStepRow(
            3,
            "Purchasing Food at Restaurant",
            s3Done
                ? "Items purchased from store ✓"
                : (orderStatus == 'queued_accepted'
                    ? "Waiting until partner finishes their previous order"
                    : (orderStatus == 'purchasing_food' ? "Partner is currently at restaurant purchasing food" : "Partner heading to food stall")),
            isDone: s3Done,
            isCurrent: !s3Done && s2Done,
          ),
          _buildStepRow(
            4,
            "Food Purchased & Bill Uploaded",
            s4Done ? "Verified Bill: ₹${totalAmount.toStringAsFixed(0)} uploaded ✓" : "Waiting for partner to upload purchase bill...",
            isDone: s4Done,
            isCurrent: !s4Done && (orderStatus == 'purchasing_food' || orderStatus == 'accepted'),
          ),
          _buildStepRow(
            5,
            "Out for Delivery",
            s5Done
                ? "Delivered to your address ✓"
                : (orderStatus == 'in_transit' ? "Partner on the way to your location" : "Ready for dispatch"),
            isDone: s5Done,
            isCurrent: !s5Done && (orderStatus == 'in_transit' || isBillSent),
          ),
          _buildStepRow(
            6,
            "Delivered & Verified",
            s6Done ? "Order delivered successfully! 🎉" : "Pending food arrival & OTP verification",
            isDone: s6Done,
            isCurrent: s6Done,
            isLast: true,
          ),
        ],
      ),
    );
  }

  Widget _buildStepRow(int number, String title, String subtitle, {bool isDone = false, bool isCurrent = false, bool isLast = false}) {
    Color color = isDone ? const Color(0xFF15803D) : (isCurrent ? const Color(0xFFEA580C) : const Color(0xFF9CA3AF));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Column(
          children: [
            Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: isDone ? const Color(0xFFDCFCE7) : (isCurrent ? const Color(0xFFFFEDD5) : const Color(0xFFF3F4F6)),
                shape: BoxShape.circle,
                border: Border.all(color: color, width: 1.5),
              ),
              child: Center(
                child: isDone
                    ? Icon(Icons.check, size: 14, color: color)
                    : Text(
                        "$number",
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: color),
                      ),
              ),
            ),
            if (!isLast)
              Container(
                width: 2,
                height: 24,
                color: isDone ? const Color(0xFF86EFAC) : const Color(0xFFE5E7EB),
              ),
          ],
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: isDone || isCurrent ? AppColors.textPrimary : AppColors.textSecondary)),
                Text(subtitle, style: const TextStyle(fontSize: 11, color: AppColors.textSecondary)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // WAITING CARD (When delivery person has NOT clicked Proceed Bill yet)
  Widget _buildWaitingForBillCard() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.4), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFF59E0B).withValues(alpha: 0.06),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: const BoxDecoration(
              color: Color(0xFFFEF3C7),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.hourglass_top_rounded, color: Color(0xFFB45309), size: 36),
          ),
          const SizedBox(height: 14),
          Text(
            orderStatus == 'queued_accepted'
                ? "Partner Assigned • Completing Previous Order"
                : "Waiting for Delivery Partner's Purchase Bill",
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: AppColors.textPrimary),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          Text(
            orderStatus == 'queued_accepted'
                ? "Respected delivery partner ($partnerName) has been assigned to your order ($itemName). Please wait until their previous order is completed — your order will start right after!"
                : "$partnerName is currently at the local store/restaurant purchasing your requested food ($itemName). Once the partner uploads the purchase receipt and taps 'Proceed Bill', the official bill will immediately show here for you to verify and pay!",
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary, height: 1.4),
          ),
          const SizedBox(height: 16),
          const SizedBox(
            width: 140,
            child: LinearProgressIndicator(
              backgroundColor: Color(0xFFFEF3C7),
              color: Color(0xFFD97706),
              minHeight: 4,
            ),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFFFEF3C7),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: const Color(0xFFD97706).withValues(alpha: 0.3)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFD97706)),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    "Real-time synced with $partnerName's device",
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFFB45309)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // OFFICIAL VERIFIED BILL CARD (Shown ONLY after partner clicks Proceed Bill)
  Widget _buildBillDetailsCard() {
    final displayBillItems = billItems.isNotEmpty
        ? billItems
        : (checklistItems.isNotEmpty ? checklistItems : <Map<String, dynamic>>[]);

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFF10B981), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF10B981).withValues(alpha: 0.08),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header
          Container(
            padding: const EdgeInsets.all(16),
            decoration: const BoxDecoration(
              color: AppColors.primaryLight,
              borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Row(
                    children: [
                      Icon(Icons.check_circle_rounded, color: AppColors.primary, size: 20),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          "Official Purchase Bill",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16, color: AppColors.primary),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    "VERIFIED",
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: AppColors.primary),
                  ),
                ),
              ],
            ),
          ),

          Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  "Items Purchased by Partner:",
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textSecondary),
                ),
                const SizedBox(height: 8),
                if (displayBillItems.isNotEmpty)
                  ...displayBillItems.map((it) {
                    final name = it['name'] ?? 'Item';
                    final hotel = it['hotel'] ?? 'Local Shop';
                    final price = (it['price'] as num?)?.toDouble() ?? 0.0;
                    final qty = (it['quantity'] as num?)?.toInt() ?? 1;
                    return _buildBillItem("$qty× $name", hotel, price > 0 ? (price * qty) : (itemTotal > 0 ? itemTotal : totalAmount));
                  })
                else
                  _buildBillItem("$orderQuantity× ${itemName.isNotEmpty ? itemName : 'Food Order'}", "Local Restaurant", itemTotal > 0 ? itemTotal : totalAmount),
                const Divider(thickness: 1, height: 24),
                _buildRow("Item Subtotal", "₹ ${itemTotal.toStringAsFixed(0)}"),
                const SizedBox(height: 6),
                _buildRow("Delivery Charges", "FREE (₹0)"),
                if (tipAmount > 0) ...[
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        "Rider Tip (Optional)",
                        style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            "₹ ${tipAmount.toStringAsFixed(0)}",
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: AppColors.primaryDark,
                            ),
                          ),
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: () => _updateTipAmount(0.0),
                            borderRadius: BorderRadius.circular(6),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                              child: Text(
                                "Remove",
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.redAccent,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                const Divider(height: 1),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Expanded(
                      child: Text(
                        "Total Payable",
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: AppColors.textPrimary),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      "₹ ${totalAmount.toStringAsFixed(0)}",
                      style: AppTypography.price.copyWith(fontSize: 22, color: AppColors.primaryDark),
                    ),
                  ],
                ),
                // Uploaded Food Bill Receipts (Support multiple receipts with zero overlap)
                if (uploadedBillImages.isNotEmpty || (uploadedBillImageUrl != null && uploadedBillImageUrl!.isNotEmpty)) ...[
                  Builder(
                    builder: (context) {
                      final allImgs = uploadedBillImages.isNotEmpty
                          ? uploadedBillImages
                          : [uploadedBillImageUrl!];
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 16),
                          const Divider(height: 1),
                          const SizedBox(height: 14),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Row(
                                  children: [
                                    const Icon(Icons.receipt_long_rounded, size: 18, color: AppColors.primaryDark),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        allImgs.length > 1
                                            ? "Official Restaurant Bills (${allImgs.length} attached)"
                                            : "Official Restaurant Bill Receipt",
                                        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              if (allImgs.length == 1)
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    backgroundColor: const Color(0xFFEFF6FF),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                  ),
                                  onPressed: () => _showFullReceiptDialog(allImgs.first),
                                  icon: const Icon(Icons.fullscreen_rounded, size: 16, color: AppColors.primaryDark),
                                  label: const Text("View Full", style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.primaryDark)),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          if (allImgs.length == 1)
                            GestureDetector(
                              onTap: () => _showFullReceiptDialog(allImgs.first),
                              child: Container(
                                height: 200,
                                width: double.infinity,
                                decoration: BoxDecoration(
                                  color: const Color(0xFF0F172A),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(color: const Color(0xFFCBD5E1), width: 1.2),
                                  boxShadow: [
                                    BoxShadow(color: Colors.black.withValues(alpha: 0.08), blurRadius: 8, offset: const Offset(0, 3)),
                                  ],
                                ),
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(13),
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      _buildBillReceiptWidget(allImgs.first, fit: BoxFit.contain),
                                      Positioned(
                                        bottom: 0,
                                        left: 0,
                                        right: 0,
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
                                          decoration: BoxDecoration(
                                            gradient: LinearGradient(
                                              colors: [Colors.transparent, Colors.black.withValues(alpha: 0.75)],
                                              begin: Alignment.topCenter,
                                              end: Alignment.bottomCenter,
                                            ),
                                          ),
                                          child: const Row(
                                            mainAxisAlignment: MainAxisAlignment.center,
                                            children: [
                                              Icon(Icons.zoom_in_rounded, color: Colors.white, size: 15),
                                              SizedBox(width: 5),
                                              Flexible(
                                                child: Text(
                                                  "Tap to expand & inspect full receipt",
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            )
                          else
                            SizedBox(
                              height: 205,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: allImgs.length,
                                separatorBuilder: (_, __) => const SizedBox(width: 12),
                                itemBuilder: (context, idx) {
                                  final imgUrl = allImgs[idx];
                                  return GestureDetector(
                                    onTap: () => _showFullReceiptDialog(imgUrl),
                                    child: Container(
                                      width: 160,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF0F172A),
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(color: const Color(0xFFCBD5E1), width: 1.2),
                                        boxShadow: [
                                          BoxShadow(color: Colors.black.withValues(alpha: 0.08), blurRadius: 8, offset: const Offset(0, 3)),
                                        ],
                                      ),
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(13),
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            _buildBillReceiptWidget(imgUrl, fit: BoxFit.contain),
                                            Positioned(
                                              top: 6,
                                              left: 6,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                                decoration: BoxDecoration(
                                                  color: Colors.black.withValues(alpha: 0.75),
                                                  borderRadius: BorderRadius.circular(8),
                                                ),
                                                child: Text(
                                                  "Bill #${idx + 1}",
                                                  style: const TextStyle(color: Colors.white, fontSize: 10.5, fontWeight: FontWeight.bold),
                                                ),
                                              ),
                                            ),
                                            Positioned(
                                              bottom: 0,
                                              left: 0,
                                              right: 0,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(vertical: 4),
                                                color: Colors.black.withValues(alpha: 0.6),
                                                child: const Row(
                                                  mainAxisAlignment: MainAxisAlignment.center,
                                                  children: [
                                                    Icon(Icons.zoom_in_rounded, color: Colors.white, size: 12),
                                                    SizedBox(width: 4),
                                                    Text("Tap to zoom", style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold)),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ],
                const SizedBox(height: 16),

                // Tip Chips
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text("Rider Tip (Optional):", style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textSecondary)),
                    if (tipAmount > 0)
                      InkWell(
                        onTap: () => _updateTipAmount(0.0),
                        borderRadius: BorderRadius.circular(8),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.close_rounded, size: 14, color: Colors.redAccent),
                              SizedBox(width: 3),
                              Text(
                                "Remove Tip",
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.redAccent,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                LayoutBuilder(
                  builder: (context, constraints) {
                    const tipOptions = [0.0, 10.0, 20.0, 30.0, 50.0];
                    if (constraints.maxWidth >= 260) {
                      return Row(
                        children: List.generate(tipOptions.length, (idx) {
                          final t = tipOptions[idx];
                          final isSelected = tipAmount == t;
                          return Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(right: idx == tipOptions.length - 1 ? 0 : 6),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(10),
                                onTap: () async {
                                  final newTip = (t == 0.0 || isSelected) ? 0.0 : t;
                                  await _updateTipAmount(newTip);
                                },
                                child: Container(
                                  height: 36,
                                  padding: const EdgeInsets.symmetric(horizontal: 4),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: isSelected ? AppColors.primaryLight : AppColors.background,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: isSelected ? AppColors.primary : AppColors.border,
                                      width: isSelected ? 1.3 : 1.0,
                                    ),
                                  ),
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      t == 0.0 ? "No Tip" : "₹${t.toInt()}",
                                      maxLines: 1,
                                      style: TextStyle(
                                        color: isSelected ? AppColors.primaryDark : AppColors.textPrimary,
                                        fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        }),
                      );
                    }
                    return Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: tipOptions.map((t) {
                        final isSelected = tipAmount == t;
                        return ChoiceChip(
                          label: Text(t == 0.0 ? "No Tip" : "₹${t.toInt()}"),
                          selected: isSelected,
                          selectedColor: AppColors.primaryLight,
                          backgroundColor: AppColors.background,
                          labelStyle: TextStyle(
                            color: isSelected ? AppColors.primaryDark : AppColors.textPrimary,
                            fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                            fontSize: 12,
                          ),
                          side: BorderSide(color: isSelected ? AppColors.primary : AppColors.border),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          onSelected: (val) async {
                            final newTip = (t == 0.0 || !val) ? 0.0 : t;
                            await _updateTipAmount(newTip);
                          },
                        );
                      }).toList(),
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ORDER DELIVERY OTP CARD (Shown below Customer Bill & above Cancel Button)
  Widget _buildOrderOtpCard() {
    final otpValue = (activeOtp ?? '').trim();
    final hasValidOtp = otpValue.isNotEmpty;
    final digits = hasValidOtp ? otpValue.split('') : ['-', '-', '-', '-'];

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.2), width: 1.4),
        boxShadow: AppColors.subtleShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: AppColors.primaryLight,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.vpn_key_rounded, color: AppColors.primary, size: 20),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "Order Delivery OTP",
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      "Share this code with your delivery partner on arrival",
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSecondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              if (orderId.isNotEmpty) ...[
                const SizedBox(width: 8),
                Flexible(
                  flex: 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppColors.primarySubtle,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: Text(
                      orderId,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
            decoration: BoxDecoration(
              color: const Color(0xFFECFDF5),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFA7F3D0), width: 1.3),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final digitCount = digits.length;
                final gap = constraints.maxWidth < 260 ? 6.0 : 10.0;
                final totalGapWidth = gap * (digitCount - 1);
                final maxBoxesWidth = constraints.maxWidth - totalGapWidth;
                final boxWidth = (maxBoxesWidth / digitCount).clamp(32.0, 52.0);
                final boxHeight = (boxWidth * 1.1).clamp(40.0, 54.0);
                final digitFontSize = (boxWidth * 0.48).clamp(17.0, 22.0);

                return Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(digitCount, (idx) {
                    return Container(
                      width: boxWidth,
                      height: boxHeight,
                      margin: EdgeInsets.only(right: idx == digitCount - 1 ? 0 : gap),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF6EE7B7), width: 1.4),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(0xFF047857).withValues(alpha: 0.08),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          digits[idx],
                          style: TextStyle(
                            fontSize: digitFontSize,
                            fontWeight: FontWeight.w900,
                            color: const Color(0xFF047857),
                          ),
                        ),
                      ),
                    );
                  }),
                );
              },
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const Icon(Icons.verified_user_outlined, size: 14, color: Color(0xFF047857)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  hasValidOtp
                      ? (isOnlinePaid
                          ? "Payment verified • Give this OTP to $partnerName upon delivery"
                          : "Keep this OTP handy • Tell $partnerName to complete delivery")
                      : "Fetching verification OTP for this order...",
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBillReceiptWidget(String pathOrUrl, {BoxFit fit = BoxFit.cover}) {
    if (pathOrUrl.startsWith('data:image')) {
      final commaIndex = pathOrUrl.indexOf(',');
      final base64Data = commaIndex != -1 ? pathOrUrl.substring(commaIndex + 1) : pathOrUrl;
      try {
        return Image.memory(
          base64Decode(base64Data),
          fit: fit,
          errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image_rounded, size: 36, color: AppColors.textMuted)),
        );
      } catch (_) {
        return const Center(child: Icon(Icons.broken_image_rounded, size: 36, color: AppColors.textMuted));
      }
    } else if (pathOrUrl.startsWith('http://') || pathOrUrl.startsWith('https://')) {
      return Image.network(
        pathOrUrl,
        cacheWidth: 800,
        fit: fit,
        errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image_rounded, size: 36, color: AppColors.textMuted)),
      );
    } else {
      final file = File(pathOrUrl);
      if (file.existsSync()) {
        return Image.file(
          file,
          fit: fit,
          errorBuilder: (_, __, ___) => const Center(child: Icon(Icons.broken_image_rounded, size: 36, color: AppColors.textMuted)),
        );
      }
      return const Center(child: Icon(Icons.receipt_long_rounded, size: 36, color: AppColors.textMuted));
    }
  }

  void _showFullReceiptDialog(String pathOrUrl) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 20, offset: const Offset(0, 8)),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Clean non-overlapping Header bar
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                decoration: const BoxDecoration(
                  color: Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                  border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Expanded(
                      child: Row(
                        children: [
                          Icon(Icons.receipt_long_rounded, color: AppColors.primaryDark, size: 20),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              "Restaurant Bill Receipt",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15, color: AppColors.textPrimary),
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: AppColors.textSecondary, size: 22),
                      tooltip: "Close",
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),

              // Non-overlapping receipt viewer with pan & pinch-to-zoom
              Container(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
                  minHeight: 160,
                ),
                color: const Color(0xFF0F172A),
                child: InteractiveViewer(
                  minScale: 0.8,
                  maxScale: 5.0,
                  child: Center(
                    child: _buildBillReceiptWidget(pathOrUrl, fit: BoxFit.contain),
                  ),
                ),
              ),

              // Footer guidance bar
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: const BoxDecoration(
                  color: Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.vertical(bottom: Radius.circular(20)),
                  border: Border(top: BorderSide(color: Color(0xFFE2E8F0))),
                ),
                child: const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.pinch_rounded, size: 16, color: AppColors.textSecondary),
                    SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        "Pinch or double-tap to zoom & pan receipt items",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.textSecondary),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Bottom Navigation Pay Button (Locked until delivery partner confirms order & sends bill)
  Widget _buildPayBottomBar() {
    final payAmount = totalAmount > 0 ? totalAmount : itemTotal;
    final isPaid = isOnlinePaid;
    final bool isUnlocked = isBillConfirmed || isBillSent || orderStatus == 'bill_sent' || orderStatus == 'in_transit' || orderStatus == 'delivered';

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
        decoration: BoxDecoration(
          color: Colors.white,
          border: const Border(top: BorderSide(color: AppColors.border, width: 1)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 10,
              offset: const Offset(0, -3),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!isUnlocked && !isPaid) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFDE68A)),
                ),
                child: const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.lock_rounded, size: 14, color: Color(0xFFB45309)),
                    SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        "Pay button unlocks once partner confirms order & bill",
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFFB45309)),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (isPaid)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 16),
                decoration: BoxDecoration(
                  color: const Color(0xFFECFDF5),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0xFFA7F3D0), width: 1.5),
                ),
                child: const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.check_circle_rounded,
                      color: Color(0xFF047857),
                      size: 22,
                    ),
                    SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        "Payment Completed",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF047857),
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              ElevatedButton(
                onPressed: (!isUnlocked || _isCashfreeProcessing)
                    ? (isUnlocked ? null : () {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Row(
                              children: [
                                const Icon(Icons.lock_outline_rounded, color: Colors.white, size: 18),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    "Payment will unlock as soon as $partnerName taps 'Confirm Order and Send to Bill' at the restaurant.",
                                  ),
                                ),
                              ],
                            ),
                            backgroundColor: const Color(0xFFB45309),
                            behavior: SnackBarBehavior.floating,
                            duration: const Duration(seconds: 3),
                          ),
                        );
                      })
                    : _showPaymentOptions,
                style: ElevatedButton.styleFrom(
                  backgroundColor: isUnlocked ? AppColors.primary : const Color(0xFFCBD5E1),
                  foregroundColor: isUnlocked ? Colors.white : const Color(0xFF64748B),
                  elevation: isUnlocked ? 3 : 0,
                  shadowColor: AppColors.primary.withValues(alpha: 0.35),
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
                child: _isCashfreeProcessing
                    ? const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2.5),
                          ),
                          SizedBox(width: 12),
                          Text(
                            "Connecting to Cashfree...",
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Colors.white),
                          ),
                        ],
                      )
                    : Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            isUnlocked ? Icons.payment_rounded : Icons.lock_rounded,
                            color: isUnlocked ? Colors.white : const Color(0xFF64748B),
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              isUnlocked
                                  ? "Pay ₹ ${payAmount.toStringAsFixed(0)}"
                                  : "Waiting for Bill Confirmation • Locked",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: isUnlocked ? 17 : 14,
                                fontWeight: FontWeight.w900,
                                color: isUnlocked ? Colors.white : const Color(0xFF64748B),
                                letterSpacing: 0.3,
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRow(String label, String value, {bool isTip = false}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(child: Text(label, style: const TextStyle(fontSize: 13, color: AppColors.textSecondary))),
        const SizedBox(width: 8),
        Text(
          value,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: isTip ? AppColors.primaryDark : AppColors.textPrimary,
          ),
        ),
      ],
    );
  }

  Widget _buildBillItem(String name, String hotel, double price) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
                if (hotel.trim().isNotEmpty)
                  Text(hotel, style: const TextStyle(fontSize: 11, color: AppColors.textSecondary)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text("₹ ${price.toStringAsFixed(0)}", style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
        ],
      ),
    );
  }
}


// GPay Page
class GPayPage extends StatefulWidget {
  final double amount;
  final String orderId;
  const GPayPage({super.key, this.amount = 0.0, this.orderId = "ORD-8492"});

  @override
  State<GPayPage> createState() => _GPayPageState();
}

class _GPayPageState extends State<GPayPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      UpiPaymentService.openGooglePay(context, amount: widget.amount);
    });
  }

  void _handleBackNavigation() {
    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    } else {
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => const PaymentPage()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackNavigation();
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          title: const Text("Google Pay UPI", style: AppTypography.screenHeading),
          backgroundColor: Colors.white,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
            onPressed: _handleBackNavigation,
          ),
        ),
      body: SafeArea(
        top: false,
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(22),
                decoration: BoxDecoration(
                  color: const Color(0xFF2563EB).withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.account_balance_wallet_rounded, size: 58, color: Color(0xFF2563EB)),
              ),
              Text("Pay ₹${widget.amount.toStringAsFixed(2)}", style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
              const SizedBox(height: 8),
              InkWell(
                onTap: () {
                  Clipboard.setData(ClipboardData(text: UpiPaymentService.defaultVpa));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('UPI ID copied: ${UpiPaymentService.defaultVpa}'),
                      backgroundColor: AppColors.primary,
                      behavior: SnackBarBehavior.floating,
                      duration: const Duration(seconds: 2),
                    ),
                  );
                },
                borderRadius: BorderRadius.circular(20),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2563EB).withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: const Color(0xFF2563EB).withValues(alpha: 0.2)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.verified_user_rounded, size: 16, color: Color(0xFF2563EB)),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          "To UPI: ${UpiPaymentService.defaultVpa}",
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF1D4ED8)),
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(Icons.copy_rounded, size: 14, color: Color(0xFF2563EB)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              const Text("Connecting to Google Pay app...", style: AppTypography.cardTitle),
              const SizedBox(height: 6),
              const Text(
                "If the Google Pay app does not open automatically, please tap the button below.",
                textAlign: TextAlign.center,
                style: AppTypography.secondary,
              ),
              const SizedBox(height: 28),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  onPressed: () {
                    UpiPaymentService.openGooglePay(context, amount: widget.amount);
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF2563EB),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    elevation: 1,
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, color: Colors.white),
                  label: const Text("Open Google Pay App", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: OutlinedButton(
                  onPressed: () async {
                    final prefs = await SharedPreferences.getInstance();
                    final onlineOtp = await _resolveConsistentOrderOtp(
                      prefs,
                      orderId: widget.orderId,
                    );
                    await prefs.setString('active_cod_otp', onlineOtp);
                    await prefs.setString('payment_method', 'Google Pay UPI');
                    await prefs.setBool('is_online_paid', true);

                    // Sync to MongoDB
                    try {
                      await http.post(
                        ApiConfig.orderUpdateStatus,
                        headers: {'Content-Type': 'application/json'},
                        body: jsonEncode({
                          'order_id': widget.orderId,
                          'cod_otp': onlineOtp,
                          'payment_method': 'Google Pay UPI',
                          'payment_status': 'paid',
                        }),
                      );
                    } catch (_) {}

                    if (!context.mounted) return;
                    showDialog(
                      context: context,
                      barrierDismissible: false,
                      builder: (ctx) => AlertDialog(
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                        title: const Row(
                          children: [
                            Icon(Icons.check_circle_rounded, color: AppColors.primary, size: 28),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text("Payment Received!", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                            ),
                          ],
                        ),
                        content: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              "Paid ₹${widget.amount.toStringAsFixed(0)} via Google Pay UPI.",
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              "Tell this 4-digit Delivery OTP to your delivery partner when they arrive to complete delivery:",
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
                            ),
                            const SizedBox(height: 16),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                              decoration: BoxDecoration(
                                color: const Color(0xFFECFDF5),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: const Color(0xFFA7F3D0), width: 1.5),
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  onlineOtp,
                                  maxLines: 1,
                                  style: const TextStyle(
                                    fontSize: 34,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 8,
                                    color: Color(0xFF047857),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        actions: [
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF047857),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            ),
                            onPressed: () {
                              Navigator.pop(ctx);
                              Navigator.pop(context, true);
                            },
                            child: const Text("Track Delivery"),
                          ),
                        ],
                      ),
                    );
                  },
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: AppColors.border),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text("I Have Completed Payment", style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.w700)),
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    ),
  );
}
}

// PhonePe Page
class PhonePePage extends StatefulWidget {
  final double amount;
  final String orderId;
  const PhonePePage({super.key, this.amount = 0.0, this.orderId = "ORD-8492"});

  @override
  State<PhonePePage> createState() => _PhonePePageState();
}

class _PhonePePageState extends State<PhonePePage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      UpiPaymentService.openPhonePe(context, amount: widget.amount);
    });
  }

  void _handleBackNavigation() {
    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    } else {
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => const PaymentPage()),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackNavigation();
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        appBar: AppBar(
          title: const Text("PhonePe UPI", style: AppTypography.screenHeading),
          backgroundColor: Colors.white,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
            onPressed: _handleBackNavigation,
          ),
        ),
      body: SafeArea(
        top: false,
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(22),
                decoration: BoxDecoration(
                  color: const Color(0xFF7C3AED).withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.phone_android_rounded, size: 58, color: Color(0xFF7C3AED)),
              ),
              Text("Pay ₹${widget.amount.toStringAsFixed(2)}", style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
              const SizedBox(height: 8),
              InkWell(
                onTap: () {
                  Clipboard.setData(ClipboardData(text: UpiPaymentService.defaultVpa));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('UPI ID copied: ${UpiPaymentService.defaultVpa}'),
                      backgroundColor: AppColors.primary,
                      behavior: SnackBarBehavior.floating,
                      duration: const Duration(seconds: 2),
                    ),
                  );
                },
                borderRadius: BorderRadius.circular(20),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  decoration: BoxDecoration(
                    color: const Color(0xFF7C3AED).withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: const Color(0xFF7C3AED).withValues(alpha: 0.2)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.verified_user_rounded, size: 16, color: Color(0xFF7C3AED)),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          "To UPI: ${UpiPaymentService.defaultVpa}",
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF6D28D9)),
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(Icons.copy_rounded, size: 14, color: Color(0xFF7C3AED)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              const Text("Connecting to PhonePe app...", style: AppTypography.cardTitle),
              const SizedBox(height: 6),
              const Text(
                "If PhonePe does not open automatically, please tap the button below.",
                textAlign: TextAlign.center,
                style: AppTypography.secondary,
              ),
              const SizedBox(height: 28),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  onPressed: () {
                    UpiPaymentService.openPhonePe(context, amount: widget.amount);
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF7C3AED),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    elevation: 1,
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, color: Colors.white),
                  label: const Text("Open PhonePe App", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: OutlinedButton(
                  onPressed: () async {
                    final prefs = await SharedPreferences.getInstance();
                    final onlineOtp = await _resolveConsistentOrderOtp(
                      prefs,
                      orderId: widget.orderId,
                    );
                    await prefs.setString('active_cod_otp', onlineOtp);
                    await prefs.setString('payment_method', 'PhonePe UPI');
                    await prefs.setBool('is_online_paid', true);

                    // Sync to MongoDB
                    try {
                      await http.post(
                        ApiConfig.orderUpdateStatus,
                        headers: {'Content-Type': 'application/json'},
                        body: jsonEncode({
                          'order_id': widget.orderId,
                          'cod_otp': onlineOtp,
                          'payment_method': 'PhonePe UPI',
                          'payment_status': 'paid',
                        }),
                      );
                    } catch (_) {}

                    if (!context.mounted) return;
                    showDialog(
                      context: context,
                      barrierDismissible: false,
                      builder: (ctx) => AlertDialog(
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                        title: const Row(
                          children: [
                            Icon(Icons.check_circle_rounded, color: AppColors.primary, size: 28),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text("Payment Received!", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                            ),
                          ],
                        ),
                        content: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              "Paid ₹${widget.amount.toStringAsFixed(0)} via PhonePe UPI.",
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              "Tell this 4-digit Delivery OTP to your delivery partner when they arrive to complete delivery:",
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
                            ),
                            const SizedBox(height: 16),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                              decoration: BoxDecoration(
                                color: const Color(0xFFECFDF5),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: const Color(0xFFA7F3D0), width: 1.5),
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  onlineOtp,
                                  maxLines: 1,
                                  style: const TextStyle(
                                    fontSize: 34,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 8,
                                    color: Color(0xFF047857),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        actions: [
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF047857),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            ),
                            onPressed: () {
                              Navigator.pop(ctx);
                              Navigator.pop(context, true);
                            },
                            child: const Text("Track Delivery"),
                          ),
                        ],
                      ),
                    );
                  },
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: AppColors.border),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: const Text("I Have Completed Payment", style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.w700)),
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    ),
  );
}
}
