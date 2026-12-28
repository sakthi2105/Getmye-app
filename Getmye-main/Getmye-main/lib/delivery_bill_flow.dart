import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'api_config.dart';
import 'services/alarm_service.dart';
import 'services/app_notification_service.dart';
import 'services/order_chat_sheet.dart';
import 'services/phone_call_service.dart';
import 'services/socket_service.dart';
import 'theme/app_theme.dart';
import 'widgets/delivery_bottom_nav_bar.dart';
import 'ppp.dart';
import 'homed.dart';
import 'services/route_service.dart';
import 'widgets/price_range_dialogs.dart';

class BillItem {
  String name;
  int quantity;
  double price;
  bool isCollected;
  String hotelName;

  BillItem({
    required this.name,
    required this.quantity,
    required this.price,
    this.isCollected = false,
    this.hotelName = '',
  });

  double get total => quantity * price;

  Map<String, dynamic> toJson() => {
        'name': name,
        'quantity': quantity,
        'price': price,
        'isCollected': isCollected,
        'hotel_name': hotelName,
      };

  factory BillItem.fromJson(Map<String, dynamic> json) => BillItem(
        name: json['name'] as String? ?? 'Item',
        quantity: (json['quantity'] as num?)?.toInt() ?? 1,
        price: (json['price'] as num?)?.toDouble() ?? 0.0,
        isCollected: json['isCollected'] as bool? ?? json['is_collected'] as bool? ?? true,
        hotelName: (json['hotel_name'] ?? json['hotelName'] ?? json['hotel'] ?? '').toString().trim(),
      );
}

class DeliveryOrder {
  final String orderId;
  final String customerName;
  final String customerPhone;
  final String deliveryAddress;
  final String restaurantName;
  final String restaurantAddress;
  final List<BillItem> items;
  final double deliveryFee;
  String status;
  final String? cancelReason;
  final double? customerLatitude;
  final double? customerLongitude;
  final String? currentAssignedPartnerId;
  final bool isWelcomeOffer;

  DeliveryOrder({
    required this.orderId,
    required this.customerName,
    required this.customerPhone,
    required this.deliveryAddress,
    required this.restaurantName,
    required this.restaurantAddress,
    required this.items,
    this.deliveryFee = 0.0,
    this.status = "Ready for Pickup",
    this.cancelReason,
    this.customerLatitude,
    this.customerLongitude,
    this.currentAssignedPartnerId,
    this.isWelcomeOffer = false,
  });

  double get subtotal => items.fold(0.0, (sum, item) => sum + item.total);
  double get itemTotal => subtotal;
  double get grandTotal => subtotal + deliveryFee;
}

/// Helper to comprehensively wipe active delivery order state from storage and stop alarms
Future<void> clearDeliveryPartnerActiveOrder({String? orderId}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('partner_active_order_id');
    await prefs.remove('active_order_id');
    await prefs.remove('active_order_status');
    await prefs.remove('active_order_customer_name');
    await prefs.remove('active_order_customer_phone');
    await prefs.remove('active_order_customer_address');
    await prefs.remove('active_order_customer_latitude');
    await prefs.remove('active_order_customer_longitude');
    await prefs.remove('active_order_item');
    await prefs.remove('active_order_budget');
    await prefs.remove('active_order_bill_sent');
    await prefs.remove('active_order_food_purchased');
    await prefs.remove('active_order_partner_accepted');
    await prefs.remove('active_order_restaurant');
    await prefs.remove('active_order_grand_total');
    await prefs.remove('active_order_items_json');
    await prefs.remove('active_order_is_welcome_offer');
    await prefs.remove('active_cod_otp');
    if (orderId != null && orderId.isNotEmpty) {
      final qIds = List<String>.from(prefs.getStringList('partner_queued_order_ids') ?? const []);
      qIds.remove(orderId);
      await prefs.setStringList('partner_queued_order_ids', qIds);
      if (qIds.isNotEmpty) {
        await prefs.setString('partner_queued_order_id', qIds.first);
      } else {
        await prefs.remove('partner_queued_order_id');
      }
      await prefs.setString('order_${orderId}_status', 'cancelled');
      final curDeclined = prefs.getStringList('partner_declined_order_ids') ?? [];
      if (!curDeclined.contains(orderId)) {
        curDeclined.add(orderId);
        await prefs.setStringList('partner_declined_order_ids', curDeclined);
      }
      AlarmService.silenceOrder(orderId);
    }
    AlarmService.stopAlarm();
    AppNotificationService.cancelNotification(999);
  } catch (_) {}
}

/// Shared helper to immediately clear partner active order, log cancellation in history, and show dialog.
Future<void> _showPartnerOrderCancelledDialog(
  BuildContext context, {
  required String orderId,
  required String reason,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final pId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? prefs.getString('active_order_partner_id') ?? '';
    final cName = prefs.getString('active_order_customer_name') ?? 'Customer';
    final cPhone = prefs.getString('active_order_customer_phone') ?? '';
    final cAddr = prefs.getString('active_order_customer_address') ?? 'Customer Delivery Location';
    final gTotal = prefs.getDouble('active_order_grand_total') ?? 0.0;
    final cancelledEntry = {
      'order_id': orderId,
      'item_name': 'Order #$orderId',
      'budget': gTotal,
      'grand_total': gTotal,
      'delivery_address': cAddr,
      'customer_name': cName,
      'customer_phone': cPhone,
      'status': 'cancelled',
      'cancel_reason': reason,
      'cancelled_at': DateTime.now().toIso8601String(),
    };
    final keys = <String>[
      'today_completed_deliveries',
      if (pId.isNotEmpty) '${pId}_today_completed_deliveries',
    ];
    for (final k in keys) {
      final raw = prefs.getString(k);
      List list = [];
      if (raw != null && raw.isNotEmpty) {
        try {
          list = jsonDecode(raw);
        } catch (_) {}
      }
      if (!list.any((e) => e is Map && e['order_id']?.toString() == orderId)) {
        list.insert(0, cancelledEntry);
        await prefs.setString(k, jsonEncode(list));
      }
    }
  } catch (_) {}

  await clearDeliveryPartnerActiveOrder(orderId: orderId);
  AppNotificationService.showOrderCancelledNotification(
    orderId: orderId,
    reason: reason,
  );
  if (!context.mounted) return;
  showDialog(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Row(
        children: [
          Icon(Icons.cancel_rounded, color: Color(0xFFDC2626)),
          SizedBox(width: 8),
          Text("Order Cancelled", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
        ],
      ),
      content: Text(
        "Customer has cancelled this order.\n\nReason: $reason",
        style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
      ),
      actions: [
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.primaryDark,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          onPressed: () {
            Navigator.pushAndRemoveUntil(
              context,
              MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
              (route) => false,
            );
          },
          child: const Text("Return to Home", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
        ),
      ],
    ),
  );
}

/// 1. New Orders Page for Delivery Partner
class NewOrdersPage extends StatefulWidget {
  const NewOrdersPage({super.key});

  @override
  State<NewOrdersPage> createState() => _NewOrdersPageState();
}

class _NewOrdersPageState extends State<NewOrdersPage> {
  final List<DeliveryOrder> _orders = [];
  final Set<String> _declinedOrderIds = {};
  final Set<String> _acceptedOrderIds = {};
  final Set<String> _acceptingOrderIds = {};
  final Set<String> _notifiedCancelledOrderIds = {};
  Timer? _pollingTimer;
  StreamSubscription<Map<String, dynamic>>? _socketNewOrderSub;
  StreamSubscription<Map<String, dynamic>>? _socketCancelledSub;
  StreamSubscription<Map<String, dynamic>>? _socketStatusSub;
  StreamSubscription<bool>? _socketConnSub;
  bool _isFetchingOrders = false;

  @override
  void initState() {
    super.initState();
    _fetchPendingOrders();
    _socketNewOrderSub = SocketService.instance.onPartnerNewOrder.listen((_) {
      if (mounted) _fetchPendingOrders();
    });
    _socketCancelledSub = SocketService.instance.onPartnerOrderCancelled.listen((_) {
      if (mounted) _fetchPendingOrders();
    });
    _socketStatusSub = SocketService.instance.onOrderStatusUpdated.listen((_) {
      if (mounted) _fetchPendingOrders();
    });
    _socketConnSub = SocketService.instance.onConnectionChanged.listen((connected) {
      if (connected && mounted) _fetchPendingOrders();
    });
    int newOrdersTick = 0;
    _pollingTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      newOrdersTick++;
      if (SocketService.instance.isConnected && (newOrdersTick % 3 != 0)) return;
      _fetchPendingOrders();
    });
  }

  @override
  void dispose() {
    _socketNewOrderSub?.cancel();
    _socketCancelledSub?.cancel();
    _socketStatusSub?.cancel();
    _socketConnSub?.cancel();
    _pollingTimer?.cancel();
    AlarmService.stopAlarm();
    super.dispose();
  }

  Future<void> _fetchPendingOrders() async {
    if (_isFetchingOrders) return;
    _isFetchingOrders = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final isOnline = prefs.getBool('d_is_online') ?? true;
      if (!isOnline) {
        if (mounted) {
          setState(() {
            _orders.clear();
            AlarmService.stopAlarm();
          });
        }
        return;
      }

      final savedDeclined = prefs.getStringList('partner_declined_order_ids') ?? [];
      _declinedOrderIds.addAll(savedDeclined);
      final activeSavedId = prefs.getString('partner_active_order_id');
      if (activeSavedId != null && activeSavedId.isNotEmpty) {
        _acceptedOrderIds.add(activeSavedId);
      }
      final savedQueuedIds = prefs.getStringList('partner_queued_order_ids') ?? [];
      _acceptedOrderIds.addAll(savedQueuedIds);
      final queuedSavedId = prefs.getString('partner_queued_order_id');
      if (queuedSavedId != null && queuedSavedId.isNotEmpty) {
        _acceptedOrderIds.add(queuedSavedId);
      }

      final pId = prefs.getString('active_order_partner_id') ?? prefs.getString('d_id') ?? 'DP001';
      final res = await http.get(Uri.parse("${ApiConfig.orderPending}?partner_id=$pId")).timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final List ordersList = data['orders'] ?? [];
        final List<DeliveryOrder> loaded = [];

        // Compute partner capacity strictly (max 3 orders; none once 3 active or past pre-bill)
        bool isPartnerMatch(String a, String b) {
          final sa = a.trim().toLowerCase();
          final sb = b.trim().toLowerCase();
          if (sa.isEmpty || sb.isEmpty) return false;
          if (sa == sb) return true;
          final daRaw = sa.replaceAll(RegExp(r'[^0-9]'), '');
          final dbRaw = sb.replaceAll(RegExp(r'[^0-9]'), '');
          if (daRaw.isNotEmpty && dbRaw.isNotEmpty) {
            final da = daRaw.replaceFirst(RegExp(r'^0+'), '');
            final db = dbRaw.replaceFirst(RegExp(r'^0+'), '');
            return (da.isNotEmpty ? da : '0') == (db.isNotEmpty ? db : '0');
          }
          return false;
        }

        const activeStatuses = {
          'accepted',
          'purchasing_food',
          'bill_sent',
          'picked_up',
          'in_transit',
          'queued_accepted',
        };
        const lateStatuses = {'bill_sent', 'picked_up', 'in_transit'};
        int activeOrderCount = 0;
        bool hasLateStageOrder = false;
        final List<String> detectedQueuedIds = [];
        for (final raw in ordersList) {
          if (raw is! Map) continue;
          final st = (raw['status'] ?? '').toString().toLowerCase().trim();
          if (!activeStatuses.contains(st)) continue;
          if (!isPartnerMatch((raw['partner_id'] ?? '').toString(), pId)) continue;
          activeOrderCount++;
          if (st == 'queued_accepted') {
            final qid = (raw['order_id'] ?? '').toString().trim();
            if (qid.isNotEmpty && !detectedQueuedIds.contains(qid)) {
              detectedQueuedIds.add(qid);
            }
          }
          if (lateStatuses.contains(st) || raw['bill_confirmed'] == true) {
            hasLateStageOrder = true;
          }
        }
        await prefs.setInt('partner_active_order_count', activeOrderCount);
        await prefs.setStringList('partner_queued_order_ids', detectedQueuedIds);
        if (detectedQueuedIds.isNotEmpty) {
          await prefs.setString('partner_queued_order_id', detectedQueuedIds.first);
          _acceptedOrderIds.addAll(detectedQueuedIds);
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

        if (!canAcceptNewOrder) {
          AlarmService.stopAlarm();
        }

        for (var o in ordersList) {
          final oId = o['order_id'] ?? '';
          final status = o['status'] ?? 'pending';
          final localStatus = prefs.getString('order_${oId}_status');
          final isDeliveredLocal = prefs.getBool('order_${oId}_completed') ?? false;

          final bool isOfferOrder = (o['is_welcome_offer'] == true) ||
              ((o['order_type']?.toString().toLowerCase().trim() ?? '') == 'welcome_offer') ||
              ((o['order_type']?.toString().toLowerCase().trim() ?? '') == 'offer');
          // 1. Handle Customer Order Cancellation
          if (status == 'cancelled' || localStatus == 'cancelled') {
            final cReason = o['cancel_reason']?.toString() ?? 'Cancelled by customer';
            final curActiveId = prefs.getString('partner_active_order_id') ?? prefs.getString('active_order_id');
            if (curActiveId == oId) {
              await clearDeliveryPartnerActiveOrder(orderId: oId);
            }
            if (!_notifiedCancelledOrderIds.contains(oId)) {
              _notifiedCancelledOrderIds.add(oId);
              AlarmService.silenceOrder(oId);
              AlarmService.stopAlarm();
              AppNotificationService.cancelNotification(999);
              AppNotificationService.showOrderCancelledNotification(
                orderId: oId,
                reason: cReason,
              );
              if (curActiveId == oId && mounted) {
                showDialog(
                  context: context,
                  barrierDismissible: false,
                  builder: (ctx) => AlertDialog(
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    title: const Row(
                      children: [
                        Icon(Icons.cancel_rounded, color: Color(0xFFDC2626)),
                        SizedBox(width: 8),
                        Expanded(
                          child: Text("Order Cancelled", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                        ),
                      ],
                    ),
                    content: Text(
                      "Customer has cancelled Order #$oId.\n\nReason: $cReason",
                      style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
                    ),
                    actions: [
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primaryDark,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                        ),
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text("OK", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                );
              }
            }

            // Save to today_completed_deliveries so it stays visible in Today Deliveries list
            final localJson = prefs.getString('today_completed_deliveries');
            List localList = [];
            if (localJson != null && localJson.isNotEmpty) {
              try {
                localList = jsonDecode(localJson);
              } catch (_) {}
            }
            if (!localList.any((e) => e['order_id'] == oId)) {
              localList.insert(0, {
                'order_id': oId,
                'item_name': o['item_name'] ?? 'Food Item',
                'budget': o['budget'] ?? (isOfferOrder ? 0 : 150),
                'grand_total': o['grand_total'] ?? o['budget'] ?? (isOfferOrder ? 0 : 150),
                'delivery_address': o['delivery_address'] ?? 'Customer Delivery Location',
                'customer_name': o['customer_name'] ?? 'Customer',
                'customer_phone': o['customer_phone'] ?? '',
                'status': 'cancelled',
                'cancel_reason': cReason,
                'cancelled_at': DateTime.now().toIso8601String(),
              });
              await prefs.setString('today_completed_deliveries', jsonEncode(localList));
            }

            // Do NOT show cancelled orders in the delivery partner accept/active orders list
            continue;
          }

          if (localStatus == 'delivered' || isDeliveredLocal || status == 'delivered') {
            continue;
          }

          // Strictly hide new pending orders when partner already has 2 orders / queued / late-stage
          if (!canAcceptNewOrder && status.toString().toLowerCase() == 'pending') {
            continue;
          }

          final cName = o['customer_name'] ?? 'Customer';
          final cPhone = o['customer_phone'] ?? '+91 98765 43210';
          final dAddr = o['delivery_address'] ?? 'Customer Delivery Location';
          final iName = o['item_name'] ?? 'Food Item';
          final bVal = (o['budget'] as num?)?.toDouble() ?? (isOfferOrder ? 0.0 : 150.0);
          final isQueuedOrder = status == 'queued_accepted';
          final isAccepted = !isQueuedOrder &&
              status != 'pending' &&
              (_acceptedOrderIds.contains(oId) ||
                  (activeSavedId != null && activeSavedId.isNotEmpty && oId == activeSavedId) ||
                  localStatus == 'accepted' ||
                  status == 'accepted' ||
                  status == 'purchasing_food' ||
                  status == 'bill_sent' ||
                  status == 'picked_up' ||
                  status == 'in_transit' ||
                  status == 'Accepted');
          final assignedPartner = (o['current_assigned_partner_id'] ?? '').toString().trim().toLowerCase();
          final assignedDigits = assignedPartner.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
          final myPId = pId.trim().toLowerCase();
          final myDigits = myPId.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
          final bool isAssignedToMe = assignedPartner.isNotEmpty && (
              assignedPartner == myPId ||
              (myDigits.isNotEmpty && assignedDigits.isNotEmpty && myDigits == assignedDigits)
          );
          final List declinedList = (o['declined_partners'] as List?)
              ?.map((e) => e.toString().toLowerCase().trim())
              .toList() ?? [];
          final bool isDeclinedInBackend = declinedList.contains(myPId) ||
              (myDigits.isNotEmpty && declinedList.any((d) => d.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '') == myDigits));

          if (isAssignedToMe && !isDeclinedInBackend && (_declinedOrderIds.contains(oId) || savedDeclined.contains(oId))) {
            _declinedOrderIds.remove(oId);
            savedDeclined.remove(oId);
            await prefs.setStringList('partner_declined_order_ids', savedDeclined);
            await prefs.remove('order_${oId}_status');
          }

          final isDeclined = !isAccepted &&
              (_declinedOrderIds.contains(oId) ||
                  isDeclinedInBackend ||
                  localStatus == 'declined' ||
                  status == 'declined' ||
                  status == 'rejected');

          int itemQty = int.tryParse(o['quantity']?.toString() ?? '') ?? 1;
          final iNameLower = iName.toLowerCase();
          if (itemQty <= 1 && bVal > 65 && (bVal.toInt() % 65 == 0) &&
              (iNameLower.contains('65') || iNameLower.contains('biriyani') || iNameLower.contains('biryani') || iNameLower.contains('briyani'))) {
            itemQty = (bVal / 65).round();
          }
          final double unitPrice = itemQty > 0 ? (bVal / itemQty) : bVal;

          List<BillItem> parsedBillItems = [];
          if (o['items'] is List && (o['items'] as List).isNotEmpty) {
            parsedBillItems = (o['items'] as List).map<BillItem>((it) {
              if (it is Map) {
                int q = (it['quantity'] as num?)?.toInt() ?? int.tryParse(it['quantity']?.toString() ?? '') ?? itemQty;
                double p = (it['price'] as num?)?.toDouble() ?? double.tryParse(it['price']?.toString() ?? '') ?? unitPrice;
                if (q <= 1 && itemQty > 1) {
                  q = itemQty;
                  p = unitPrice;
                }
                return BillItem(
                  name: it['name']?.toString() ?? iName,
                  quantity: q,
                  price: p,
                  isCollected: it['isCollected'] as bool? ?? it['is_collected'] as bool? ?? false,
                  hotelName: (it['hotel_name'] ?? it['hotelName'] ?? it['hotel'] ?? '').toString().trim(),
                );
              }
              return BillItem(name: it.toString(), quantity: itemQty, price: unitPrice);
            }).toList();
          }
          if (parsedBillItems.isEmpty) {
            parsedBillItems = [
              BillItem(name: iName, quantity: itemQty, price: unitPrice, isCollected: false),
            ];
          }

          loaded.add(
            DeliveryOrder(
              orderId: oId,
              customerName: cName,
              customerPhone: cPhone,
              deliveryAddress: dAddr,
              restaurantName: "Local Restaurant",
              restaurantAddress: "Pickup Point (Store)",
              items: parsedBillItems,
              deliveryFee: 0.0,
              status: isQueuedOrder
                  ? "Queued"
                  : (isAccepted ? "Accepted" : (isDeclined ? "declined" : "New Customer Order")),
              customerLatitude: (o['customer_latitude'] as num?)?.toDouble(),
              customerLongitude: (o['customer_longitude'] as num?)?.toDouble(),
              currentAssignedPartnerId: o['current_assigned_partner_id']?.toString(),
              isWelcomeOffer: isOfferOrder,
            ),
          );
        }

        // Keep any currently accepted or declined order in loaded so it stays visible, unless completed or cancelled
        for (var cur in _orders) {
          final isDone = (prefs.getString('order_${cur.orderId}_status') == 'delivered') ||
              (prefs.getString('order_${cur.orderId}_status') == 'cancelled') ||
              (prefs.getBool('order_${cur.orderId}_completed') ?? false);
          final isKeep = cur.status == "Accepted" || cur.status == "Queued" || cur.status == "declined" || cur.status == "rejected";
          if (isKeep && !isDone && !loaded.any((l) => l.orderId == cur.orderId)) {
            loaded.insert(0, cur);
          }
        }

        bool listChanged = _orders.length != loaded.length;
        if (!listChanged) {
          for (int i = 0; i < loaded.length; i++) {
            if (_orders[i].orderId != loaded[i].orderId ||
                _orders[i].status != loaded[i].status ||
                _orders[i].cancelReason != loaded[i].cancelReason) {
              listChanged = true;
              break;
            }
          }
        }

        if (listChanged && mounted) {
          setState(() {
            _orders.clear();
            _orders.addAll(loaded);
          });
        }

        // Ring alarm continuously only for unhandled pending orders when partner can still accept
        final hasPending = canAcceptNewOrder && _orders.any((o) {
          final assignedPartner = (o.currentAssignedPartnerId ?? '').trim();
          final bool isAssignedToMe = isPartnerMatch(assignedPartner, pId);

          return isAssignedToMe &&
              !_declinedOrderIds.contains(o.orderId) &&
              !_acceptedOrderIds.contains(o.orderId) &&
              !AlarmService.isOrderSilenced(o.orderId) &&
              o.status != "Accepted" &&
              o.status != "Queued" &&
              o.status != "declined" &&
              o.status != "rejected" &&
              o.status != "cancelled";
        });
        if (hasPending && isOnline) {
          final pendingOrder = _orders.firstWhere((o) {
            final assignedPartner = (o.currentAssignedPartnerId ?? '').trim();
            final bool isAssignedToMe = isPartnerMatch(assignedPartner, pId);

            return isAssignedToMe &&
                !_declinedOrderIds.contains(o.orderId) &&
                !_acceptedOrderIds.contains(o.orderId) &&
                !AlarmService.isOrderSilenced(o.orderId) &&
                o.status != "Accepted" &&
                o.status != "Queued" &&
                o.status != "declined" &&
                o.status != "rejected" &&
                o.status != "cancelled";
          });
          if (!AlarmService.isPlaying ||
              AlarmService.currentAlarmOrderId != pendingOrder.orderId) {
            AlarmService.startAlarm(
              orderId: pendingOrder.orderId,
              item: pendingOrder.items.isNotEmpty ? pendingOrder.items.first.name : 'Food Order',
              customerName: pendingOrder.customerName,
              address: pendingOrder.deliveryAddress,
              budget: pendingOrder.grandTotal,
            );
          }
        } else {
          AlarmService.stopAlarm();
        }
      }
    } catch (e) {
      debugPrint("Error fetching pending orders from backend: $e");
    } finally {
      _isFetchingOrders = false;
    }
  }

  Future<void> _showDeclineReasonDialog(DeliveryOrder order, int index) async {
    AlarmService.silenceOrder(order.orderId); // Stop sound immediately and permanently
    _declinedOrderIds.add(order.orderId);
    _acceptedOrderIds.remove(order.orderId);
    final prefs = await SharedPreferences.getInstance();
    final currentDeclined = prefs.getStringList('partner_declined_order_ids') ?? [];
    if (!currentDeclined.contains(order.orderId)) {
      currentDeclined.add(order.orderId);
      await prefs.setStringList('partner_declined_order_ids', currentDeclined);
    }
    String selectedReason = "Vehicle Breakdown / Issue";
    final TextEditingController customController = TextEditingController();

    final List<String> reasons = [
      "Vehicle Breakdown / Issue",
      "Distance Too Far / Heavy Traffic",
      "Heavy Rain / Bad Weather",
      "Shop Closed / Out of Stock",
      "Personal Emergency",
      "Other Reason"
    ];

    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              title: const Row(
                children: [
                  Icon(Icons.cancel_rounded, color: Color(0xFFDC2626), size: 24),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text("Decline Order", style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18)),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "Specify the reason for declining order ${order.orderId}:",
                      style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                    ),
                    const SizedBox(height: 14),
                    ...reasons.map((r) => RadioListTile<String>(
                          value: r,
                          groupValue: selectedReason,
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          activeColor: const Color(0xFFDC2626),
                          title: Text(r, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                          onChanged: (val) {
                            if (val != null) {
                              setDialogState(() => selectedReason = val);
                            }
                          },
                        )),
                    if (selectedReason == "Other Reason") ...[
                      const SizedBox(height: 8),
                      TextField(
                        controller: customController,
                        maxLines: 2,
                        decoration: InputDecoration(
                          hintText: "Enter specific reason...",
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
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text("Cancel", style: TextStyle(color: AppColors.textSecondary)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFDC2626),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text("Confirm Decline", style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ],
            );
          },
        );
      },
    );

    if (confirmed == true) {
      final finalReason = selectedReason == "Other Reason" && customController.text.trim().isNotEmpty
          ? customController.text.trim()
          : selectedReason;

      setState(() {
        order.status = "declined";
      });
      _declinedOrderIds.add(order.orderId);
      _acceptedOrderIds.remove(order.orderId);

      // Stop alarm continuously
      AlarmService.stopAlarm();

      // Send decline reason to MongoDB
      try {
        final prefs = await SharedPreferences.getInstance();
        final pId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? 'DP001';
        await http.post(
          ApiConfig.orderDecline,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'order_id': order.orderId,
            'decline_reason': finalReason,
            'partner_id': pId,
          }),
        );
        await prefs.setString('order_${order.orderId}_status', 'declined');
      } catch (e) {
        debugPrint("Error sending decline to DB: $e");
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.cancel_rounded, color: Colors.white, size: 18),
                const SizedBox(width: 8),
                Expanded(child: Text("Order ${order.orderId} rejected: $finalReason")),
              ],
            ),
            backgroundColor: const Color(0xFFDC2626),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
        );
      }
    }
  }

  void _handleBackNavigation() {
    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    } else {
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
        (route) => false,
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
          title: const Text(
            "New Orders",
            style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.w800),
          ),
          backgroundColor: Colors.white,
          elevation: 0,
          scrolledUnderElevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: AppColors.textPrimary),
            onPressed: _handleBackNavigation,
          ),
        ),
      body: _orders.isEmpty
          ? Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: const [
                  Icon(Icons.inbox_rounded, size: 64, color: AppColors.textMuted),
                  SizedBox(height: 12),
                  Text(
                    "No new orders at the moment",
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppColors.textSecondary),
                  ),
                ],
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: _orders.length,
              itemBuilder: (context, index) {
                final order = _orders[index];
                final isCancelled = order.status == "cancelled" || order.status == "CANCELLED";
                final bool isQueued = order.status == "Queued" || order.status == "queued_accepted";
                final isOfferQueued = isQueued && order.isWelcomeOffer;
                final isAccepted = !isQueued && (order.status == "Accepted" || order.status == "accepted" || order.status == "purchasing_food");
                final isDeclined = !isAccepted && !isQueued && (order.status == "declined" || order.status == "rejected" || order.status == "Declined" || order.status == "Rejected");
                final isReady = order.status == "Ready for Pickup" || isAccepted;
                // Compute queue sequence number (1 for active primary, 2/3 for queued orders)
                int? queueOrderNumber;
                if (isAccepted) {
                  queueOrderNumber = 1;
                } else if (isQueued) {
                  final queuedOnly = _orders.where((o) {
                    final st = o.status.toLowerCase();
                    return st == 'queued' || st == 'queued_accepted';
                  }).toList();
                  final qPos = queuedOnly.indexWhere((o) => o.orderId == order.orderId);
                  if (qPos != -1) {
                    queueOrderNumber = 2 + qPos;
                  }
                }
                return Container(
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: (isCancelled || isDeclined)
                          ? const Color(0xFFEF4444)
                          : (isOfferQueued
                              ? const Color(0xFFD97706)
                              : (isAccepted ? const Color(0xFF86EFAC) : AppColors.border)),
                      width: (isCancelled || isDeclined)
                          ? 1.8
                          : ((isAccepted || isOfferQueued) ? 1.5 : 1),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: isOfferQueued
                            ? const Color(0xFFF59E0B).withValues(alpha: 0.25)
                            : Colors.black.withValues(alpha: 0.04),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Header
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          gradient: isOfferQueued
                              ? const LinearGradient(
                                  colors: [
                                    Color(0xFFFFE066),
                                    Color(0xFFFFC107),
                                    Color(0xFFD97706),
                                  ],
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                )
                              : null,
                          color: isOfferQueued
                              ? null
                              : ((isCancelled || isDeclined)
                                  ? const Color(0xFFFEE2E2)
                                  : (isAccepted
                                      ? const Color(0xFFDCFCE7)
                                      : (isReady ? const Color(0xFFEFF6FF) : const Color(0xFFFEF3C7)))),
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
                        ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Icon(
                                  (isCancelled || isDeclined)
                                      ? Icons.cancel_rounded
                                      : (isOfferQueued
                                          ? Icons.local_offer_rounded
                                          : (isAccepted
                                              ? Icons.check_circle_rounded
                                              : (isReady ? Icons.local_shipping_rounded : Icons.hourglass_top_rounded))),
                                  size: 18,
                                  color: (isCancelled || isDeclined)
                                      ? const Color(0xFFDC2626)
                                      : (isOfferQueued
                                          ? const Color(0xFF78350F)
                                          : (isAccepted
                                              ? const Color(0xFF15803D)
                                              : (isReady ? const Color(0xFF2563EB) : const Color(0xFFB45309)))),
                                ),
                                if (queueOrderNumber != null) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    width: 22,
                                    height: 22,
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: isOfferQueued
                                          ? const Color(0xFF78350F)
                                          : (isAccepted
                                              ? const Color(0xFF15803D)
                                              : const Color(0xFF4F46E5)),
                                      shape: BoxShape.circle,
                                    ),
                                    child: Text(
                                      "$queueOrderNumber",
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    queueOrderNumber != null
                                        ? "Order $queueOrderNumber • ${order.orderId}"
                                        : order.orderId,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontWeight: FontWeight.w800,
                                      color: (isCancelled || isDeclined)
                                          ? const Color(0xFFDC2626)
                                          : (isOfferQueued
                                              ? const Color(0xFF451A03)
                                              : (isAccepted
                                                  ? const Color(0xFF15803D)
                                                  : (isReady ? const Color(0xFF2563EB) : const Color(0xFFB45309)))),
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: (isCancelled || isDeclined)
                                    ? const Color(0xFFDC2626)
                                    : (isOfferQueued ? const Color(0xFF78350F) : Colors.white),
                                borderRadius: BorderRadius.circular(8),
                                border: isOfferQueued
                                    ? Border.all(color: const Color(0xFFFFF3C4))
                                    : null,
                              ),
                              child: Text(
                                isCancelled
                                    ? "CANCELLED"
                                    : (isDeclined
                                        ? "REJECTED"
                                        : (isQueued
                                            ? "QUEUED (NEXT UP)"
                                            : (isAccepted ? "ACCEPTED" : order.status))),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: (isCancelled || isDeclined)
                                      ? Colors.white
                                      : (isOfferQueued
                                          ? const Color(0xFFFFF8E1)
                                          : (isQueued
                                              ? const Color(0xFF4338CA)
                                              : (isAccepted ? const Color(0xFF15803D) : AppColors.textPrimary))),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Restaurant Info
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Icon(Icons.storefront_rounded, size: 20, color: AppColors.primaryDark),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        order.restaurantName,
                                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: AppColors.textPrimary),
                                      ),
                                      Text(
                                        order.restaurantAddress,
                                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            // Customer Info
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Icon(Icons.location_on_rounded, size: 20, color: Color(0xFFEF4444)),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        "${order.customerName} (${order.customerPhone})",
                                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: AppColors.textPrimary),
                                      ),
                                      Text(
                                        order.deliveryAddress,
                                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const Divider(height: 24),
                            // Ordered Items Preview
                            const Text(
                              "Items Ordered:",
                              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppColors.textSecondary),
                            ),
                            const SizedBox(height: 4),
                            ...order.items.map((it) => Padding(
                              padding: const EdgeInsets.only(bottom: 2),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(child: Text("• ${it.quantity}× ${it.name}", style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                                  const SizedBox(width: 8),
                                  Text("₹${it.total.toStringAsFixed(0)}", style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                                ],
                              ),
                            )),
                            const SizedBox(height: 16),
                            // Total Row
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text("Estimated Total", style: TextStyle(fontSize: 11, color: AppColors.textSecondary)),
                                    Text(
                                      "₹${order.grandTotal.toStringAsFixed(0)}",
                                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                                    ),
                                  ],
                                ),
                                if (isAccepted)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFDCFCE7),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Text(
                                      "ACCEPTED",
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                        color: Color(0xFF15803D),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),

                            // Actions Row / Banner
                            if (isCancelled) ...[
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEE2E2),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: const Color(0xFFFCA5A5)),
                                ),
                                child: Row(
                                  children: [
                                    const Icon(Icons.cancel_rounded, size: 18, color: Color(0xFFDC2626)),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        order.cancelReason != null && order.cancelReason!.isNotEmpty
                                            ? "CANCELLED: ${order.cancelReason}"
                                            : "ORDER CANCELLED BY CUSTOMER",
                                        style: const TextStyle(
                                          color: Color(0xFFDC2626),
                                          fontWeight: FontWeight.w800,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ] else if (isDeclined) ...[
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEE2E2),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: const Color(0xFFFCA5A5)),
                                ),
                                child: const Row(
                                  children: [
                                    Icon(Icons.cancel_outlined, size: 18, color: Color(0xFFDC2626)),
                                    SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        "ORDER REJECTED",
                                        style: TextStyle(
                                          color: Color(0xFFDC2626),
                                          fontWeight: FontWeight.w800,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ] else if (isQueued) ...[
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFEEF2FF),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: const Color(0xFFA5B4FC)),
                                ),
                                child: const Row(
                                  children: [
                                    Icon(Icons.layers_rounded, size: 16, color: Color(0xFF4F46E5)),
                                    SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        "QUEUED • Complete your first order to proceed",
                                        style: TextStyle(
                                          color: Color(0xFF312E81),
                                          fontWeight: FontWeight.w800,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  IconButton.filled(
                                    style: IconButton.styleFrom(
                                      backgroundColor: AppColors.primaryLight,
                                      foregroundColor: AppColors.primary,
                                      minimumSize: const Size(42, 42),
                                    ),
                                    icon: const Icon(Icons.phone_rounded, size: 18),
                                    tooltip: "Call Customer",
                                    onPressed: () async {
                                      await PhoneCallService.callNumber(
                                        context,
                                        order.customerPhone,
                                        emptyMessage: "Customer contact number not available",
                                      );
                                    },
                                  ),
                                  const SizedBox(width: 8),
                                  IconButton.filled(
                                    style: IconButton.styleFrom(
                                      backgroundColor: const Color(0xFFFEF3C7),
                                      foregroundColor: const Color(0xFFD97706),
                                      minimumSize: const Size(42, 42),
                                    ),
                                    icon: const Icon(Icons.chat_bubble_rounded, size: 18),
                                    tooltip: "Chat with Customer",
                                    onPressed: () {
                                      OrderChatSheet.show(
                                        context,
                                        orderId: order.orderId,
                                        senderRole: 'partner',
                                        otherPartyName: order.customerName,
                                        otherPartyPhone: order.customerPhone,
                                      );
                                    },
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(minHeight: 44),
                                      child: ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: const Color(0xFF4F46E5),
                                          foregroundColor: Colors.white,
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                        ),
                                        icon: const Icon(Icons.visibility_rounded, size: 18),
                                        label: const Text(
                                          "View",
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                                        ),
                                        onPressed: () {
                                          Navigator.push(
                                            context,
                                            MaterialPageRoute(
                                              builder: (_) => DeliveryBillPostPage(
                                                order: order,
                                                isQueuedViewOnly: true,
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ] else if (isAccepted) ...[
                              Row(
                                children: [
                                  IconButton.filled(
                                    style: IconButton.styleFrom(
                                      backgroundColor: AppColors.primaryLight,
                                      foregroundColor: AppColors.primary,
                                      minimumSize: const Size(42, 42),
                                    ),
                                    icon: const Icon(Icons.phone_rounded, size: 18),
                                    tooltip: "Call Customer",
                                    onPressed: () async {
                                      await PhoneCallService.callNumber(
                                        context,
                                        order.customerPhone,
                                        emptyMessage: "Customer contact number not available",
                                      );
                                    },
                                  ),
                                  const SizedBox(width: 8),
                                  IconButton.filled(
                                    style: IconButton.styleFrom(
                                      backgroundColor: const Color(0xFFFEF3C7),
                                      foregroundColor: const Color(0xFFD97706),
                                      minimumSize: const Size(42, 42),
                                    ),
                                    icon: const Icon(Icons.chat_bubble_rounded, size: 18),
                                    tooltip: "Chat with Customer",
                                    onPressed: () {
                                      OrderChatSheet.show(
                                        context,
                                        orderId: order.orderId,
                                        senderRole: 'partner',
                                        otherPartyName: order.customerName,
                                        otherPartyPhone: order.customerPhone,
                                      );
                                    },
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(minHeight: 44),
                                      child: ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: const Color(0xFF047857),
                                          foregroundColor: Colors.white,
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                        ),
                                        icon: const Icon(Icons.shopping_bag_rounded, size: 18),
                                        label: const Text(
                                          "Buy Food & Bill",
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                                        ),
                                        onPressed: () async {
                                          if (!order.isWelcomeOffer) {
                                            bool isPriceRangeAccepted = false;
                                            try {
                                              final res = await http
                                                  .get(ApiConfig.orderById(order.orderId))
                                                  .timeout(const Duration(seconds: 3));
                                              if (res.statusCode == 200) {
                                                final data = jsonDecode(res.body);
                                                final ord = data['order'];
                                                if (ord != null) {
                                                  final prSt = (ord['price_range_status'] ?? '').toString().toLowerCase();
                                                  final ordSt = (ord['status'] ?? '').toString().toLowerCase();
                                                  final isOfferFromApi = (ord['is_welcome_offer'] == true) ||
                                                      ((ord['order_type'] ?? '').toString().toLowerCase() == 'welcome_offer') ||
                                                      ((ord['order_type'] ?? '').toString().toLowerCase() == 'offer');
                                                  if (isOfferFromApi ||
                                                      prSt == 'accepted' ||
                                                      ordSt == 'bill_sent' ||
                                                      ordSt == 'picked_up' ||
                                                      ordSt == 'in_transit') {
                                                    isPriceRangeAccepted = true;
                                                  }
                                                }
                                              }
                                            } catch (_) {}

                                            if (!isPriceRangeAccepted) {
                                              if (!context.mounted) return;
                                              final acceptedByCustomer = await showDialog<bool>(
                                                context: context,
                                                barrierDismissible: false,
                                                builder: (_) => DeliveryPartnerPriceRangeDialog(
                                                  orderId: order.orderId,
                                                  customerName: order.customerName,
                                                  customerPhone: order.customerPhone,
                                                  itemName: order.items.isNotEmpty ? order.items.first.name : 'Food Order',
                                                  budget: order.isWelcomeOffer
                                                      ? '0'
                                                      : (order.subtotal > 0 ? order.subtotal.toStringAsFixed(0) : '150'),
                                                  deliveryAddress: order.deliveryAddress,
                                                ),
                                              );
                                              if (!context.mounted) return;
                                              if (acceptedByCustomer != true) {
                                                if (acceptedByCustomer == false) {
                                                  Navigator.of(context).pushAndRemoveUntil(
                                                    MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
                                                    (route) => false,
                                                  );
                                                }
                                                return;
                                              }
                                            }
                                          }

                                          if (!context.mounted) return;
                                          Navigator.push(
                                            context,
                                            MaterialPageRoute(
                                              builder: (_) => DeliveryBillPostPage(order: order),
                                            ),
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ] else ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: SizedBox(
                                      height: 44,
                                      child: OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: const Color(0xFFDC2626),
                                          side: const BorderSide(color: Color(0xFFEF4444), width: 1.2),
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                        ),
                                        icon: const Icon(Icons.close_rounded, size: 16),
                                        label: const Text("Decline", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                                        onPressed: () => _showDeclineReasonDialog(order, index),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: SizedBox(
                                      height: 44,
                                      child: ElevatedButton.icon(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: AppColors.primary,
                                          foregroundColor: Colors.white,
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                        ),
                                        icon: _acceptingOrderIds.contains(order.orderId)
                                            ? const SizedBox(
                                                width: 16,
                                                height: 16,
                                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                              )
                                            : const Icon(Icons.check_circle_rounded, size: 18),
                                        label: Text(
                                          _acceptingOrderIds.contains(order.orderId) ? "Accepting..." : "Accept",
                                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                                        ),
                                        onPressed: _acceptingOrderIds.contains(order.orderId)
                                            ? null
                                            : () async {
                                          AlarmService.silenceOrder(order.orderId);
                                          AlarmService.stopAlarm();
                                          AppNotificationService.cancelNotification(999);
                                          setState(() {
                                            _acceptingOrderIds.add(order.orderId);
                                          });
                                          final prefs = await SharedPreferences.getInstance();
                                          final savedDeclined = prefs.getStringList('partner_declined_order_ids') ?? [];
                                          if (savedDeclined.contains(order.orderId)) {
                                            savedDeclined.remove(order.orderId);
                                            await prefs.setStringList('partner_declined_order_ids', savedDeclined);
                                          }
                                          String partnerName = prefs.getString('d_name') ?? prefs.getString('partner_name') ?? "";
                                          if (partnerName.trim().isEmpty) {
                                            partnerName = "Delivery Partner";
                                          }
                                          String partnerPhone = prefs.getString('d_phone') ?? prefs.getString('partner_phone') ?? "";
                                          String partnerId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? prefs.getString('active_order_partner_id') ?? "";
                                          final partnerPic = prefs.getString('d_profile_picture_base64');
                                          bool acceptSuccess = false;
                                          bool isQueuedBatchOrder = false;
                                          String? cancelReason;
                                          String? errorCode;
                                          String? serverMessage;
                                          bool isOfferOrder = order.isWelcomeOffer;
                                          int? nextCooldownUntilMs;
                                          try {
                                            final acceptRes = await http.post(
                                              ApiConfig.orderAccept,
                                              headers: {'Content-Type': 'application/json'},
                                              body: jsonEncode({
                                                'order_id': order.orderId,
                                                'partner_id': partnerId,
                                                'partner_name': partnerName,
                                                'partner_phone': partnerPhone,
                                                if (partnerPic != null && partnerPic.isNotEmpty) 'partner_profile_picture': partnerPic,
                                              }),
                                            ).timeout(const Duration(seconds: 10));
                                            if (acceptRes.statusCode == 200) {
                                              acceptSuccess = true;
                                              try {
                                                final resData = jsonDecode(acceptRes.body);
                                                final cooldownSec = (resData['next_order_cooldown_seconds'] as num?)?.toInt() ?? 60;
                                                nextCooldownUntilMs =
                                                    DateTime.now().millisecondsSinceEpoch + cooldownSec * 1000;
                                                final ordObj = resData['order'];
                                                if (ordObj is Map) {
                                                  final ordSt = (ordObj['status'] ?? '').toString().toLowerCase().trim();
                                                  final ordType = (ordObj['order_type'] ?? '').toString().toLowerCase().trim();
                                                  isQueuedBatchOrder = ordSt == 'queued_accepted' || ordObj['is_batch_order'] == true;
                                                  isOfferOrder = isOfferOrder ||
                                                      (ordObj['is_welcome_offer'] == true) ||
                                                      ordType == 'welcome_offer' ||
                                                      ordType == 'offer';
                                                }
                                              } catch (_) {}
                                            } else {
                                              try {
                                                final resData = jsonDecode(acceptRes.body);
                                                if (resData['cancelled'] == true || resData['error'] == 'ORDER_CANCELLED') {
                                                  cancelReason = (resData['cancel_reason'] ?? resData['message'] ?? 'Customer cancelled the order').toString();
                                                } else if (resData['error'] == 'ACCEPT_COOLDOWN_ACTIVE' && context.mounted) {
                                                  ScaffoldMessenger.of(context).showSnackBar(
                                                    SnackBar(
                                                      content: Text(
                                                        (resData['message'] ?? 'Please wait 60 seconds before accepting the next order.').toString(),
                                                      ),
                                                      backgroundColor: const Color(0xFFD97706),
                                                    ),
                                                  );
                                                  return;
                                                }
                                              } catch (_) {}
                                            }
                                          } catch (e) {
                                            debugPrint("Error accepting order on backend: $e");
                                            acceptSuccess = false;
                                          } finally {
                                            if (mounted) {
                                              setState(() {
                                                _acceptingOrderIds.remove(order.orderId);
                                              });
                                            }
                                          }

                                          if (!acceptSuccess) {
                                            _acceptedOrderIds.remove(order.orderId);
                                            await prefs.remove('order_${order.orderId}_status');
                                            if (!context.mounted) return;
                                            if (cancelReason != null) {
                                              showDialog(
                                                context: context,
                                                builder: (ctx) => AlertDialog(
                                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                                                  title: const Row(
                                                    children: [
                                                      Icon(Icons.cancel_rounded, color: Colors.red, size: 24),
                                                      SizedBox(width: 8),
                                                      Expanded(
                                                        child: Text("Order Cancelled", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                                                      ),
                                                    ],
                                                  ),
                                                  content: Text("The customer has cancelled this order.\nReason: $cancelReason"),
                                                  actions: [
                                                    ElevatedButton(
                                                      style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary),
                                                      onPressed: () => Navigator.pop(ctx),
                                                      child: const Text("OK", style: TextStyle(color: Colors.white)),
                                                    ),
                                                  ],
                                                ),
                                              );
                                            } else {
                                              final missMsg = errorCode == 'ORDER_NOT_AVAILABLE'
                                                  ? "Order timed out or was assigned to another partner."
                                                  : (serverMessage != null && serverMessage.trim().isNotEmpty
                                                      ? serverMessage
                                                      : "Order is no longer available.");
                                              ScaffoldMessenger.of(context).showSnackBar(
                                                SnackBar(
                                                  content: Text(missMsg),
                                                  backgroundColor: const Color(0xFFDC2626),
                                                ),
                                              );
                                            }
                                            _fetchPendingOrders();
                                            return;
                                          }

                                          if (nextCooldownUntilMs != null) {
                                            await prefs.setInt('partner_next_order_cooldown_until_ms', nextCooldownUntilMs);
                                          } else {
                                            await prefs.setInt(
                                              'partner_next_order_cooldown_until_ms',
                                              DateTime.now().millisecondsSinceEpoch + 60 * 1000,
                                            );
                                          }

                                          if (isQueuedBatchOrder) {
                                            await prefs.setString('order_${order.orderId}_status', 'queued_accepted');
                                            final qIds = List<String>.from(prefs.getStringList('partner_queued_order_ids') ?? const []);
                                            if (!qIds.contains(order.orderId)) {
                                              qIds.add(order.orderId);
                                            }
                                            final hasPrimary = (prefs.getString('partner_active_order_id') ?? '').trim().isNotEmpty;
                                            final totalActiveNow = (hasPrimary ? 1 : 0) + qIds.length;
                                            await prefs.setStringList('partner_queued_order_ids', qIds);
                                            await prefs.setString('partner_queued_order_id', qIds.first);
                                            await prefs.setInt('partner_active_order_count', totalActiveNow);
                                            await prefs.setBool('order_${order.orderId}_is_welcome_offer', isOfferOrder);
                                            await prefs.setString(
                                              'order_${order.orderId}_type',
                                              isOfferOrder ? 'welcome_offer' : 'regular',
                                            );
                                            _acceptedOrderIds.add(order.orderId);
                                            AlarmService.stopAlarm();
                                            AppNotificationService.cancelNotification(999);
                                            if (mounted) {
                                              setState(() {
                                                order.status = "Queued";
                                                if (totalActiveNow >= 3) {
                                                  _orders.removeWhere((item) =>
                                                      item.orderId != order.orderId &&
                                                      item.status == "New Customer Order");
                                                }
                                              });
                                            }
                                            if (context.mounted) {
                                              ScaffoldMessenger.of(context).showSnackBar(
                                                SnackBar(
                                                  content: Text("Order #${order.orderId} queued ($totalActiveNow/3) behind your active delivery!"),
                                                  backgroundColor: const Color(0xFF4F46E5),
                                                  behavior: SnackBarBehavior.floating,
                                                ),
                                              );
                                            }
                                            _fetchPendingOrders();
                                            return;
                                          }

                                          await prefs.setBool('active_order_partner_accepted', true);
                                          await prefs.setBool('active_order_is_welcome_offer', isOfferOrder);
                                          await prefs.setBool('order_${order.orderId}_is_welcome_offer', isOfferOrder);
                                          await prefs.setString(
                                            'order_${order.orderId}_type',
                                            isOfferOrder ? 'welcome_offer' : 'regular',
                                          );
                                          await prefs.setString('active_order_partner_id', partnerId);
                                          await prefs.setString('active_order_partner_name', partnerName);
                                          await prefs.setString('active_order_partner_phone', partnerPhone);
                                          await prefs.setBool('has_new_order_notification', false);
                                          await prefs.setString('active_order_id', order.orderId);
                                          await prefs.setString('active_order_status', 'accepted');
                                          await prefs.setString('active_order_customer_name', order.customerName);
                                          await prefs.setString('active_order_customer_phone', order.customerPhone);
                                          await prefs.setString('active_order_customer_address', order.deliveryAddress);
                                          await prefs.setString('active_order_restaurant', order.restaurantName);
                                          await prefs.setDouble('active_order_grand_total', order.grandTotal);
                                          if (!context.mounted) return;
                                          if (isOfferOrder) {
                                            Navigator.push(
                                              context,
                                              MaterialPageRoute(
                                                builder: (_) => DeliveryBillPostPage(order: order),
                                              ),
                                            );
                                          } else {
                                            final acceptedByCustomer = await showDialog<bool>(
                                              context: context,
                                              barrierDismissible: false,
                                              builder: (_) => DeliveryPartnerPriceRangeDialog(
                                                orderId: order.orderId,
                                                customerName: order.customerName,
                                                customerPhone: order.customerPhone,
                                                itemName: order.items.isNotEmpty ? order.items.first.name : 'Food Order',
                                                budget: order.isWelcomeOffer
                                                    ? '0'
                                                    : (order.subtotal > 0 ? order.subtotal.toStringAsFixed(0) : '150'),
                                                deliveryAddress: order.deliveryAddress,
                                              ),
                                            );

                                            if (context.mounted && acceptedByCustomer == true) {
                                              Navigator.push(
                                                context,
                                                MaterialPageRoute(
                                                  builder: (_) => DeliveryBillPostPage(order: order),
                                                ),
                                              );
                                            } else if (context.mounted) {
                                              Navigator.of(context).pushAndRemoveUntil(
                                                MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
                                                (route) => false,
                                              );
                                            }
                                          }
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
      bottomNavigationBar: const DeliveryBottomNavBar(currentIndex: 3),
    ),
  );
}
}

/// 2. Delivery Partner Page to Confirm Order and Post Food Bill Image with Items & Prices
class DeliveryBillPostPage extends StatefulWidget {
  final DeliveryOrder? order;
  final bool isQueuedViewOnly;
  const DeliveryBillPostPage({
    super.key,
    this.order,
    this.isQueuedViewOnly = false,
  });

  @override
  State<DeliveryBillPostPage> createState() => _DeliveryBillPostPageState();
}

class _DeliveryBillPostPageState extends State<DeliveryBillPostPage> {
  late DeliveryOrder _order;
  List<XFile> _billImages = [];
  final ImagePicker _picker = ImagePicker();
  late List<BillItem> _items;
  double _deliveryFee = 0.0;
  Timer? _statusCheckTimer;
  bool _isCheckingStatus = false;
  bool _isShowingCancelledDialog = false;
  List<Map<String, String>> _hotelOptions = List<Map<String, String>>.from(_defaultHotelOptions);
  bool _isLoadingHotels = false;
  StreamSubscription<Map<String, dynamic>>? _socketStatusSub;
  StreamSubscription<Map<String, dynamic>>? _socketCancelledSub;
  StreamSubscription<bool>? _socketConnSub;
  int _statusTickCount = 0;

  static const List<Map<String, String>> _defaultHotelOptions = [
    {'name': 'Hotel Saravana Bhavan', 'area': 'Kumbakonam'},
    {'name': 'Hotel A2B', 'area': 'Kumbakonam'},
    {'name': 'Hotel Aryaas', 'area': 'Kumbakonam'},
    {'name': 'Hotel Sri Balaji Bhavan', 'area': 'Kumbakonam'},
    {'name': 'Hotel Rayas', 'area': 'Kumbakonam'},
  ];

  @override
  void initState() {
    super.initState();
    _order = widget.order ?? DeliveryOrder(
      orderId: "ORD-8492",
      customerName: "Priya Sharma",
      customerPhone: "+91 98765 43210",
      deliveryAddress: "Customer Live Delivery Location",
      restaurantName: "Food Point Store",
      restaurantAddress: "Pickup Point (Store)",
      items: [
        BillItem(name: "Chicken Dum Biryani", quantity: 1, price: 180.0, isCollected: true),
        BillItem(name: "Chicken Shawarma Roll", quantity: 2, price: 80.0, isCollected: true),
      ],
      deliveryFee: 0.0,
    );
    _items = List.from(_order.items);
    if (_items.length == 1) {
      final first = _items.first;
      final double totalItemAmount = first.total > 0 ? first.total : (first.price * first.quantity);
      final fName = first.name.toLowerCase();
      if (first.quantity <= 1 && totalItemAmount > 65 && (totalItemAmount.toInt() % 65 == 0) &&
          (fName.contains('65') || fName.contains('biriyani') || fName.contains('biryani') || fName.contains('briyani'))) {
        first.quantity = (totalItemAmount / 65).round();
        first.price = 65.0;
      }
    }

    // Recover saved order quantity from SharedPreferences if missing or single
    SharedPreferences.getInstance().then((p) {
      final savedQty = p.getInt('order_${_order.orderId}_quantity') ??
          (widget.isQueuedViewOnly
              ? null
              : int.tryParse(p.getString('active_order_quantity') ?? ''));
      if (savedQty != null && savedQty > 1 && mounted) {
        setState(() {
          for (var item in _items) {
            if (item.quantity <= 1) {
              item.quantity = savedQty;
              if (item.price > 65 && (item.price.toInt() % savedQty == 0)) {
                item.price = item.price / savedQty;
              } else if (item.total > 0) {
                item.price = item.total / savedQty;
              }
            }
          }
        });
        if (!widget.isQueuedViewOnly) {
          _syncChecklistToBackend();
        }
      }
    });
    _deliveryFee = 0.0;

    if (!widget.isQueuedViewOnly) {
      // Notify backend that partner is at restaurant purchasing food
      try {
        http.post(
          ApiConfig.orderUpdateStatus,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'order_id': _order.orderId,
            'status': 'purchasing_food',
          }),
        );
      } catch (_) {}

      // Save active order ID so background monitors track it for cancellation alerts
      SharedPreferences.getInstance().then((p) {
        p.setString('partner_active_order_id', _order.orderId);
        p.setString('active_order_id', _order.orderId);
        p.setString('active_order_status', 'purchasing_food');
      });
    }

    SocketService.instance.joinOrder(_order.orderId);
    _socketStatusSub = SocketService.instance.onOrderStatusUpdated.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (!mounted || oid != _order.orderId.trim().toUpperCase()) return;
      final st = (payload['status'] ?? payload['order']?['status'] ?? '').toString().toLowerCase();
      if (st == 'cancelled') {
        final reason = (payload['cancel_reason'] ?? payload['order']?['cancel_reason'] ?? 'Customer cancelled the order').toString();
        _showImmediateCancelledDialog(reason);
      } else {
        _checkOrderCancelled();
      }
    });
    _socketCancelledSub = SocketService.instance.onPartnerOrderCancelled.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (!mounted || oid != _order.orderId.trim().toUpperCase()) return;
      final reason = (payload['cancel_reason'] ?? payload['order']?['cancel_reason'] ?? 'Customer cancelled the order').toString();
      _showImmediateCancelledDialog(reason);
    });
    _socketConnSub = SocketService.instance.onConnectionChanged.listen((connected) {
      if (connected && mounted) {
        _checkOrderCancelled();
      }
    });

    _statusCheckTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _statusTickCount++;
      if (SocketService.instance.isConnected && (_statusTickCount % 4 != 0)) {
        return;
      }
      _checkOrderCancelled();
    });
    _checkOrderCancelled();
    if (!widget.isQueuedViewOnly) {
      _loadHotelOptions();
      _syncChecklistToBackend();
      _loadSavedBillImage();
      _retrieveLostData();
    }
  }

  Future<void> _loadHotelOptions({VoidCallback? onUpdated}) async {
    if (_isLoadingHotels) return;
    _isLoadingHotels = true;
    try {
      final res = await http.get(ApiConfig.preferredHotelsActive).timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        if (data is Map<String, dynamic> && data['success'] == true && data['hotels'] is List) {
          final List<Map<String, String>> parsed = [];
          final Set<String> seen = {};
          for (final raw in (data['hotels'] as List)) {
            if (raw is Map) {
              final name = (raw['name'] ?? '').toString().trim();
              final area = (raw['area'] ?? '').toString().trim();
              if (name.isNotEmpty && seen.add(name.toLowerCase())) {
                parsed.add({'name': name, 'area': area});
              }
            }
          }
          if (parsed.isNotEmpty && mounted) {
            setState(() {
              _hotelOptions = parsed;
            });
            onUpdated?.call();
          }
        }
      }
    } catch (_) {
    } finally {
      _isLoadingHotels = false;
    }
  }

  @override
  void dispose() {
    _socketStatusSub?.cancel();
    _socketCancelledSub?.cancel();
    _socketConnSub?.cancel();
    _statusCheckTimer?.cancel();
    super.dispose();
  }

  Future<void> _syncChecklistToBackend({bool isItemAdded = false}) async {
    try {
      await http.post(
        ApiConfig.orderUpdateChecklist,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': _order.orderId,
          if (isItemAdded) 'item_added': true,
          'items': _items.map((i) => {
            'name': i.name,
            'hotel_name': i.hotelName,
            'quantity': i.quantity,
            'price': i.price,
            'is_collected': i.isCollected,
          }).toList(),
        }),
      ).timeout(const Duration(seconds: 3));
    } catch (e) {
      debugPrint("Error syncing checklist to backend: $e");
    }
  }


  Future<void> _showImmediateCancelledDialog(String reason) async {
    _statusCheckTimer?.cancel();
    if (_isShowingCancelledDialog) return;
    _isShowingCancelledDialog = true;
    if (widget.isQueuedViewOnly) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final qIds = List<String>.from(prefs.getStringList('partner_queued_order_ids') ?? const []);
        qIds.remove(_order.orderId);
        await prefs.setStringList('partner_queued_order_ids', qIds);
        if (qIds.isNotEmpty) {
          await prefs.setString('partner_queued_order_id', qIds.first);
        } else {
          await prefs.remove('partner_queued_order_id');
        }
        await prefs.setString('order_${_order.orderId}_status', 'cancelled');
        AlarmService.silenceOrder(_order.orderId);
      } catch (_) {}
      AppNotificationService.showOrderCancelledNotification(
        orderId: _order.orderId,
        reason: reason,
      );
      if (!mounted) return;
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.cancel_rounded, color: Color(0xFFDC2626)),
              SizedBox(width: 8),
              Text("Order Cancelled", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            ],
          ),
          content: Text(
            "Customer has cancelled this queued order.\n\nReason: $reason",
            style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primaryDark,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () {
                Navigator.pop(ctx);
                if (mounted && Navigator.canPop(context)) {
                  Navigator.pop(context);
                }
              },
              child: const Text("Back", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      );
      return;
    }
    await _showPartnerOrderCancelledDialog(
      context,
      orderId: _order.orderId,
      reason: reason,
    );
  }

  Future<void> _checkOrderCancelled() async {
    if (_isCheckingStatus) return;
    _isCheckingStatus = true;
    try {
      final res = await http.get(ApiConfig.orderById(_order.orderId)).timeout(const Duration(seconds: 3));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final orderData = data['order'] ?? data;
        int backendQty = int.tryParse(orderData['quantity']?.toString() ?? '') ?? 1;
        final double totalBudget = (orderData['budget'] as num?)?.toDouble() ?? 
            (orderData['grand_total'] as num?)?.toDouble() ?? 
            (orderData['item_total'] as num?)?.toDouble() ?? 
            (_items.isNotEmpty ? _items.first.total : 0.0);
        final fName = _items.isNotEmpty ? _items.first.name.toLowerCase() : '';
        if (backendQty <= 1 && totalBudget > 65 && (totalBudget.toInt() % 65 == 0) && 
            (_items.isNotEmpty && (fName.contains('65') || fName.contains('biriyani') || fName.contains('biryani') || fName.contains('briyani')))) {
          backendQty = (totalBudget / 65).round();
        }
        if (backendQty > 1 && _items.length == 1 && _items.first.quantity != backendQty) {
          if (mounted) {
            setState(() {
              _items.first.quantity = backendQty;
              _items.first.price = totalBudget > 0 ? (totalBudget / backendQty) : 65.0;
            });
            if (!widget.isQueuedViewOnly) {
              _syncChecklistToBackend();
            }
          }
        }
        // Incoming chat messages are tracked globally and deduplicated via AppNotificationService

        if (orderData['status'] == 'cancelled') {
          final reason = (orderData['cancel_reason'] ?? 'Customer cancelled the order').toString();
          await _showImmediateCancelledDialog(reason);
        }
      }
    } catch (_) {
    } finally {
      _isCheckingStatus = false;
    }
  }

  double get _subtotal => _order.isWelcomeOffer
      ? 0.0
      : _items.fold(0.0, (sum, item) => sum + item.total);
  double get _grandTotal => _order.isWelcomeOffer ? 0.0 : (_subtotal + _deliveryFee);

  Future<void> _loadSavedBillImage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedPaths = prefs.getStringList('order_${_order.orderId}_bill_images');
      if (savedPaths != null && savedPaths.isNotEmpty) {
        final existingFiles = savedPaths
            .where((p) => File(p).existsSync())
            .map((p) => XFile(p))
            .toList();
        if (existingFiles.isNotEmpty && mounted) {
          setState(() {
            _billImages = existingFiles;
          });
          return;
        }
      }
      final savedPath = prefs.getString('order_${_order.orderId}_bill_image');
      if (savedPath != null && File(savedPath).existsSync() && mounted) {
        setState(() {
          _billImages = [XFile(savedPath)];
        });
      }
    } catch (e) {
      debugPrint("Error loading cached bill images: $e");
    }
  }

  Future<void> _pickImage([ImageSource source = ImageSource.camera]) async {
    if (widget.isQueuedViewOnly) return;
    try {
      final status = await Permission.camera.request();
      if (status.isPermanentlyDenied && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Camera permission is required. Please enable it in Settings."),
            backgroundColor: AppColors.danger,
          ),
        );
        return;
      }
      final XFile? image = await _picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 75,
        maxWidth: 1200,
        maxHeight: 1200,
        preferredCameraDevice: CameraDevice.rear,
      );
      if (image != null) {
        final prefs = await SharedPreferences.getInstance();
        setState(() {
          _billImages.add(image);
        });
        await prefs.setStringList('order_${_order.orderId}_bill_images', _billImages.map((e) => e.path).toList());
        await prefs.setString('order_${_order.orderId}_bill_image', _billImages.first.path);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text("Bill receipt #${_billImages.length} attached ✓"),
              backgroundColor: const Color(0xFF047857),
              duration: const Duration(seconds: 2),
            ),
          );
        }
      }
    } catch (e) {
      debugPrint("Error picking bill image with camera: $e");
    }
  }

  Future<void> _retrieveLostData() async {
    try {
      final LostDataResponse response = await _picker.retrieveLostData();
      if (response.isEmpty) return;
      if (response.file != null && mounted) {
        final prefs = await SharedPreferences.getInstance();
        setState(() {
          if (!_billImages.any((img) => img.path == response.file!.path)) {
            _billImages.add(response.file!);
          }
        });
        await prefs.setStringList('order_${_order.orderId}_bill_images', _billImages.map((e) => e.path).toList());
        await prefs.setString('order_${_order.orderId}_bill_image', _billImages.first.path);
      }
    } catch (e) {
      debugPrint("Lost camera data error: $e");
    }
  }

  void _showAddFoodDialog() {
    if (widget.isQueuedViewOnly) return;
    final nameController = TextEditingController();
    final priceController = TextEditingController();
    final hotelNameController = TextEditingController();
    int qty = 1;
    String? dialogError;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          return Dialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
            insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Dialog Header
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: AppColors.primaryLight,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(Icons.lunch_dining_rounded, color: AppColors.primaryDark, size: 22),
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Text(
                                "Add Food Item",
                                style: TextStyle(fontWeight: FontWeight.w900, fontSize: 17, color: AppColors.textPrimary),
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded, size: 20, color: AppColors.textSecondary),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                  const Divider(height: 20),

                  // 1. Food Name Input
                  const Text("Food / Dish Name *", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppColors.textPrimary)),
                  const SizedBox(height: 6),
                  TextField(
                    controller: nameController,
                    textCapitalization: TextCapitalization.words,
                    decoration: InputDecoration(
                      hintText: "e.g. Chicken Dum Biryani, Parotta",
                      hintStyle: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                      prefixIcon: const Icon(Icons.fastfood_rounded, size: 18, color: AppColors.primary),
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.primary, width: 1.8)),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 2. Hotel Name Mandatory Text Input (no dropdown)
                  const Text("Hotel Name *", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppColors.textPrimary)),
                  const SizedBox(height: 6),
                  TextField(
                    controller: hotelNameController,
                    textCapitalization: TextCapitalization.words,
                    onChanged: (_) {
                      if (dialogError != null) {
                        setDialogState(() => dialogError = null);
                      }
                    },
                    decoration: InputDecoration(
                      hintText: "Type hotel / restaurant name",
                      hintStyle: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                      prefixIcon: const Icon(Icons.storefront_rounded, size: 18, color: AppColors.primary),
                      filled: true,
                      fillColor: const Color(0xFFF8FAFC),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
                      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.primary, width: 1.8)),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 3. Price Input & Quantity Counter Row
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Price (Takes available width)
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text("Price (₹) *", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppColors.textPrimary)),
                            const SizedBox(height: 6),
                            TextField(
                              controller: priceController,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              decoration: InputDecoration(
                                hintText: "e.g. 150",
                                hintStyle: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                                prefixText: "₹ ",
                                prefixStyle: const TextStyle(fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                                filled: true,
                                fillColor: const Color(0xFFF8FAFC),
                                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
                                enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.border)),
                                focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: AppColors.primary, width: 1.8)),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),

                      // Quantity Stepper (Dedicated fixed width, zero squishing)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text("Quantity", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppColors.textPrimary)),
                          const SizedBox(height: 6),
                          Container(
                            height: 48,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: AppColors.border),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                                  icon: const Icon(Icons.remove_rounded, size: 18, color: AppColors.primaryDark),
                                  onPressed: () {
                                    if (qty > 1) {
                                      setDialogState(() => qty--);
                                    }
                                  },
                                ),
                                Container(
                                  constraints: const BoxConstraints(minWidth: 24),
                                  alignment: Alignment.center,
                                  child: Text(
                                    "$qty",
                                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: AppColors.textPrimary),
                                  ),
                                ),
                                IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                                  icon: const Icon(Icons.add_rounded, size: 18, color: AppColors.primaryDark),
                                  onPressed: () {
                                    setDialogState(() => qty++);
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),

                  if (dialogError != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      dialogError!,
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.danger),
                    ),
                  ],

                  const SizedBox(height: 20),

                  // Actions
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            side: const BorderSide(color: AppColors.border),
                          ),
                          child: const Text("Cancel", style: TextStyle(fontWeight: FontWeight.w700, color: AppColors.textSecondary)),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed: () {
                            final name = nameController.text.trim();
                            final price = double.tryParse(priceController.text.trim()) ?? 0.0;
                            final String hotelName = hotelNameController.text.trim();

                            if (name.isEmpty) {
                              setDialogState(() => dialogError = "Please enter food name");
                              return;
                            }
                            if (hotelName.isEmpty) {
                              setDialogState(() => dialogError = "Please enter hotel name");
                              return;
                            }
                            if (price <= 0) {
                              setDialogState(() => dialogError = "Please enter valid price");
                              return;
                            }

                            setState(() {
                              _items.add(BillItem(
                                name: name,
                                quantity: qty,
                                price: price,
                                isCollected: true,
                                hotelName: hotelName,
                              ));
                            });
                            _syncChecklistToBackend(isItemAdded: true);
                            Navigator.pop(ctx);

                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text("Added '$name' ($hotelName, Qty: $qty) to bill ✓"),
                                backgroundColor: const Color(0xFF16A34A),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            elevation: 1,
                          ),
                          icon: const Icon(Icons.add_rounded, size: 18, color: Colors.white),
                          label: const Text("Add Food", style: TextStyle(fontWeight: FontWeight.w800, color: Colors.white)),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  bool get _allItemsCollected =>
      _items.isNotEmpty && _items.every((i) => i.isCollected);

  Future<void> _confirmAndSendBill() async {
    if (widget.isQueuedViewOnly) return;
    if (_items.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Please add at least one item to the bill")),
      );
      return;
    }
    if (!_allItemsCollected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Please check all item checkboxes before confirming and sending the bill."),
          backgroundColor: Color(0xFFDC2626),
        ),
      );
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    List<String> uploadedS3BillUrls = [];

    try {
      final currentPartnerId = prefs.getString('active_order_partner_id') ?? prefs.getString('d_id') ?? prefs.getString('partner_id') ?? 'DP001';
      final distinctHotels = _items
          .map((i) => i.hotelName.trim())
          .where((h) => h.isNotEmpty)
          .toSet()
          .toList();
      final resolvedShopName = distinctHotels.isNotEmpty
          ? distinctHotels.join(', ')
          : (_order.restaurantName.isNotEmpty ? _order.restaurantName : 'Restaurant');

      final request = http.MultipartRequest('POST', ApiConfig.billSubmit);
      request.fields['order_id'] = _order.orderId;
      request.fields['partner_id'] = currentPartnerId;
      request.fields['user_id'] = 'usr_001';
      request.fields['shop_name'] = resolvedShopName;
      request.fields['items'] = jsonEncode(_items.map((i) => {
        'name': i.name,
        'hotel_name': i.hotelName,
        'quantity': i.quantity,
        'price': i.price,
        'total': i.total,
      }).toList());
      request.fields['item_total'] = _subtotal.toString();
      request.fields['delivery_fee'] = '0.0';
      request.fields['grand_total'] = _grandTotal.toString();

      for (var img in _billImages) {
        if (File(img.path).existsSync()) {
          request.files.add(await http.MultipartFile.fromPath('bill_images', img.path));
        }
      }

      final streamed = await request.send().timeout(const Duration(seconds: 25));
      if (streamed.statusCode == 200 || streamed.statusCode == 201) {
        final respStr = await streamed.stream.bytesToString();
        final data = jsonDecode(respStr);
        if (data['bill_images'] is List) {
          uploadedS3BillUrls = (data['bill_images'] as List)
              .map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList();
        }
      }
    } catch (e) {
      debugPrint("Error submitting bill to backend: $e");
    }

    // Save active order & bill state in SharedPreferences scoped to order ID
    await prefs.setBool('active_order_bill_sent', true);
    await prefs.setBool('active_order_food_purchased', true);
    await prefs.setString('active_order_id', _order.orderId);
    await prefs.setString('active_order_customer_name', _order.customerName);
    await prefs.setString('active_order_customer_phone', _order.customerPhone);
    await prefs.setString('active_order_customer_address', _order.deliveryAddress);
    await prefs.setDouble('active_order_grand_total', _grandTotal);
    await prefs.setDouble('active_order_delivery_fee', 0.0);
    final billPaths = uploadedS3BillUrls.isNotEmpty
        ? uploadedS3BillUrls
        : _billImages.map((e) => e.path).toList();
    await prefs.setStringList('order_${_order.orderId}_bill_images', billPaths);
    await prefs.setStringList('active_order_bill_images', billPaths);
    if (billPaths.isNotEmpty) {
      await prefs.setString('order_${_order.orderId}_bill_image', billPaths.first);
      await prefs.setString('active_order_bill_image', billPaths.first);
    }
    final itemsJson = jsonEncode(_items.map((i) => i.toJson()).toList());
    await prefs.setString('active_order_items_json', itemsJson);

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text("Bill sent to customer! Opening GPS Navigation Map..."),
        backgroundColor: AppColors.primaryDark,
        duration: Duration(seconds: 2),
      ),
    );

    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => DeliveryNavigationMapPage(
          order: _order,
          billImage: _billImages.isNotEmpty ? _billImages.first : null,
          billImages: _billImages,
          items: List.from(_items),
          deliveryFee: _deliveryFee,
          totalAmount: _grandTotal,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(
          widget.isQueuedViewOnly
              ? "Order Bill (View Only)"
              : "Order & Customer Bill",
          style: const TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: AppColors.textPrimary),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(16.0, 16.0, 16.0, 16.0 + MediaQuery.paddingOf(context).bottom),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.isQueuedViewOnly) ...[
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 14),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  gradient: _order.isWelcomeOffer
                      ? const LinearGradient(
                          colors: [
                            Color(0xFFFFE066),
                            Color(0xFFFFC107),
                            Color(0xFFD97706),
                          ],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        )
                      : null,
                  color: _order.isWelcomeOffer ? null : const Color(0xFFEEF2FF),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: _order.isWelcomeOffer
                        ? const Color(0xFFD97706)
                        : const Color(0xFF6366F1),
                    width: _order.isWelcomeOffer ? 1.4 : 1.2,
                  ),
                  boxShadow: _order.isWelcomeOffer
                      ? [
                          BoxShadow(
                            color: const Color(0xFFF59E0B).withValues(alpha: 0.3),
                            blurRadius: 12,
                            offset: const Offset(0, 4),
                          ),
                        ]
                      : null,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      _order.isWelcomeOffer
                          ? Icons.local_offer_rounded
                          : Icons.lock_clock_rounded,
                      color: _order.isWelcomeOffer
                          ? const Color(0xFF78350F)
                          : const Color(0xFF4F46E5),
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            "Queued Order — View Only",
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13.5,
                              color: _order.isWelcomeOffer
                                  ? const Color(0xFF451A03)
                                  : const Color(0xFF312E81),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            "You can call or chat with the customer now. Checking items, editing food, uploading bill photos, and sending the bill will unlock after you complete your first order.",
                            style: TextStyle(
                              fontSize: 12,
                              color: _order.isWelcomeOffer
                                  ? const Color(0xFF78350F)
                                  : const Color(0xFF4338CA),
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
            // TOP SECTION: Customer Details & Destination
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: AppColors.border),
                boxShadow: [
                  BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 10, offset: const Offset(0, 3)),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: AppColors.primaryLight,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          _order.orderId,
                          style: const TextStyle(color: AppColors.primaryDark, fontWeight: FontWeight.w800, fontSize: 12),
                        ),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.chat_bubble_outline_rounded, color: AppColors.primaryDark),
                            tooltip: "Chat with Customer",
                            onPressed: () {
                              OrderChatSheet.show(
                                context,
                                orderId: _order.orderId,
                                senderRole: 'partner',
                                otherPartyName: _order.customerName,
                                otherPartyPhone: _order.customerPhone,
                              );
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.phone_in_talk_rounded, color: AppColors.primaryDark),
                            tooltip: "Call Customer",
                            onPressed: () async {
                              await PhoneCallService.callNumber(
                                context,
                                _order.customerPhone,
                                emptyMessage: "Customer contact number not available",
                              );
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Icon(Icons.person_rounded, size: 20, color: AppColors.primaryDark),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _order.customerName,
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: AppColors.textPrimary),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.location_on_rounded, size: 20, color: Color(0xFFEF4444)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _order.deliveryAddress,
                          style: const TextStyle(fontSize: 13, color: AppColors.textSecondary, height: 1.3),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const Icon(Icons.restaurant_rounded, size: 18, color: Color(0xFFF59E0B)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          "Pickup: ${_order.restaurantName}",
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppColors.textSecondary),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),

            // ORDERED ITEMS CHECKLIST
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        "Ordered Items Checklist",
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        "${_items.where((i) => i.isCollected).length}/${_items.length} Items Collected",
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.primaryDark),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  onPressed: widget.isQueuedViewOnly ? null : _showAddFoodDialog,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: const Color(0xFFE2E8F0),
                    disabledForegroundColor: const Color(0xFF94A3B8),
                    elevation: 2,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  icon: Icon(
                    Icons.add_circle_outline_rounded,
                    size: 16,
                    color: widget.isQueuedViewOnly ? const Color(0xFF94A3B8) : Colors.white,
                  ),
                  label: Text(
                    "Add Food",
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13,
                      color: widget.isQueuedViewOnly ? const Color(0xFF94A3B8) : Colors.white,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(
                children: _items.asMap().entries.map((entry) {
                  final index = entry.key;
                  final item = entry.value;
                  return CheckboxListTile(
                    activeColor: AppColors.primaryDark,
                    title: Text(item.name, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          "${item.quantity} × ₹${item.price.toStringAsFixed(0)}",
                          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                        ),
                        if (item.hotelName.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              const Icon(Icons.storefront_rounded, size: 13, color: AppColors.primaryDark),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  item.hotelName,
                                  style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppColors.primaryDark),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                    value: item.isCollected,
                    onChanged: widget.isQueuedViewOnly
                        ? null
                        : (val) {
                            setState(() {
                              _items[index].isCollected = val ?? false;
                            });
                            _syncChecklistToBackend();
                          },
                    secondary: Text(
                      "₹${item.total.toStringAsFixed(0)}",
                      style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
                    ),
                  );
                }).toList(),
              ),
            ),
            const SizedBox(height: 20),

            // Step 1: Upload Bill Photo (Multi-bill support, camera only, no gallery)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    _billImages.isEmpty
                        ? "Restaurant Bill Receipt Photo"
                        : "Restaurant Bill Receipts (${_billImages.length} attached)",
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                if (!widget.isQueuedViewOnly && _billImages.isNotEmpty)
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primaryLight,
                      foregroundColor: AppColors.primaryDark,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () => _pickImage(ImageSource.camera),
                    icon: const Icon(Icons.add_a_photo_rounded, size: 15, color: AppColors.primaryDark),
                    label: const Text("+ Add Bill", style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppColors.primaryDark)),
                  ),
              ],
            ),
            const SizedBox(height: 8),

            if (widget.isQueuedViewOnly)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
                width: double.infinity,
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0xFFCBD5E1), width: 1.2),
                ),
                child: const Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.lock_outline_rounded, color: Color(0xFF64748B), size: 28),
                    SizedBox(height: 8),
                    Text(
                      "Bill Photo Upload Locked",
                      textAlign: TextAlign.center,
                      style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: Color(0xFF475569)),
                    ),
                    SizedBox(height: 4),
                    Text(
                      "Complete your first active order to attach bill receipts",
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                    ),
                  ],
                ),
              )
            else if (_billImages.isEmpty)
              InkWell(
                onTap: () => _pickImage(ImageSource.camera),
                borderRadius: BorderRadius.circular(16),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 160),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.border, width: 1.5),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: const BoxDecoration(
                          color: AppColors.primaryLight,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.camera_alt_rounded, color: AppColors.primaryDark, size: 30),
                      ),
                      const SizedBox(height: 10),
                      const Text(
                        "Tap to Open Camera & Snap Bill Photo",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: AppColors.textPrimary),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        "Attach bill receipts for customer verification & transparency",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
                      ),
                    ],
                  ),
                ),
              )
            else
              SizedBox(
                height: 180,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _billImages.length + 1,
                  separatorBuilder: (_, __) => const SizedBox(width: 12),
                  itemBuilder: (context, index) {
                    if (index == _billImages.length) {
                      return InkWell(
                        onTap: () => _pickImage(ImageSource.camera),
                        borderRadius: BorderRadius.circular(16),
                        child: Container(
                          width: 130,
                          decoration: BoxDecoration(
                            color: const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: AppColors.primary.withValues(alpha: 0.4), width: 1.5),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: const BoxDecoration(
                                  color: AppColors.primaryLight,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.add_a_photo_rounded, color: AppColors.primaryDark, size: 22),
                              ),
                              const SizedBox(height: 8),
                              const Text(
                                "+ Add More",
                                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: AppColors.primaryDark),
                              ),
                              const Text(
                                "Snap Bill",
                                style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
                              ),
                            ],
                          ),
                        ),
                      );
                    }
                    final file = _billImages[index];
                    return Container(
                      width: 140,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AppColors.primary, width: 1.8),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.file(File(file.path), fit: BoxFit.cover),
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
                                  "Bill #${index + 1}",
                                  style: const TextStyle(color: Colors.white, fontSize: 10.5, fontWeight: FontWeight.bold),
                                ),
                              ),
                            ),
                            Positioned(
                              top: 6,
                              right: 6,
                              child: InkWell(
                                onTap: () {
                                  setState(() {
                                    _billImages.removeAt(index);
                                  });
                                },
                                child: Container(
                                  padding: const EdgeInsets.all(4),
                                  decoration: const BoxDecoration(
                                    color: Color(0xFFDC2626),
                                    shape: BoxShape.circle,
                                  ),
                                  child: const Icon(Icons.close_rounded, color: Colors.white, size: 14),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            const SizedBox(height: 20),

            // Step 2: Bill Item Breakdown & Custom Edits
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Text(
                    "Billing Summary",
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  onPressed: widget.isQueuedViewOnly ? null : _showAddFoodDialog,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: const Color(0xFFE2E8F0),
                    disabledForegroundColor: const Color(0xFF94A3B8),
                    elevation: 2,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  icon: Icon(
                    Icons.add_circle_outline_rounded,
                    size: 16,
                    color: widget.isQueuedViewOnly ? const Color(0xFF94A3B8) : Colors.white,
                  ),
                  label: Text(
                    "Add Food",
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13,
                      color: widget.isQueuedViewOnly ? const Color(0xFF94A3B8) : Colors.white,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(
                children: [
                  ..._items.asMap().entries.map((entry) {
                    final index = entry.key;
                    final item = entry.value;
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      decoration: BoxDecoration(
                        border: Border(bottom: BorderSide(color: AppColors.border.withValues(alpha: 0.5))),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(item.name, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                                Text("Qty: ${item.quantity} × ₹${item.price.toStringAsFixed(0)}", style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                                if (item.hotelName.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Row(
                                    children: [
                                      const Icon(Icons.storefront_rounded, size: 13, color: AppColors.primaryDark),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Text(
                                          item.hotelName,
                                          style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppColors.primaryDark),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                          Text("₹${item.total.toStringAsFixed(0)}", style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
                          const SizedBox(width: 8),
                          IconButton(
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              color: widget.isQueuedViewOnly ? const Color(0xFFCBD5E1) : Colors.red,
                              size: 20,
                            ),
                            onPressed: widget.isQueuedViewOnly
                                ? null
                                : () {
                                    setState(() {
                                      _items.removeAt(index);
                                    });
                                    _syncChecklistToBackend();
                                  },
                          ),
                        ],
                      ),
                    );
                  }),
                  // Delivery fee
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text("Delivery Partner Fee", style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                        const Text("FREE (₹0)", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: Color(0xFF16A34A))),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  // Total row
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: AppColors.primaryLight.withValues(alpha: 0.3),
                      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text("Total Bill Amount", style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: AppColors.textPrimary)),
                        Text("₹${_grandTotal.toStringAsFixed(0)}", style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 20, color: AppColors.primaryDark)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 28),

            // Confirm & Send Button (disabled until first order completes & all item checkboxes are checked)
            if (widget.isQueuedViewOnly) ...[
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  gradient: _order.isWelcomeOffer
                      ? const LinearGradient(
                          colors: [
                            Color(0xFFFFE066),
                            Color(0xFFFFC107),
                            Color(0xFFD97706),
                          ],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        )
                      : null,
                  color: _order.isWelcomeOffer ? null : const Color(0xFFEEF2FF),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _order.isWelcomeOffer
                        ? const Color(0xFFD97706)
                        : const Color(0xFFC7D2FE),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 17,
                      color: _order.isWelcomeOffer
                          ? const Color(0xFF78350F)
                          : const Color(0xFF4F46E5),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Finish your first active order first to tick items and send this bill.",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _order.isWelcomeOffer
                              ? const Color(0xFF451A03)
                              : const Color(0xFF312E81),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ] else if (!_allItemsCollected) ...[
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFDE68A)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.check_box_outline_blank_rounded, size: 17, color: Color(0xFFB45309)),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Please tick all ordered item checkboxes to confirm and send bill.",
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF92400E)),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size(double.infinity, 52),
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: const Color(0xFFCBD5E1),
                  disabledForegroundColor: const Color(0xFF64748B),
                  elevation: 1,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                ),
                onPressed: (!widget.isQueuedViewOnly && _allItemsCollected) ? _confirmAndSendBill : null,
                icon: Icon(widget.isQueuedViewOnly ? Icons.lock_rounded : Icons.navigation_rounded),
                label: Text(
                  widget.isQueuedViewOnly
                      ? "Complete First Order to Send Bill"
                      : "Confirm Order and Send to Bill",
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                ),
              ),
            ),
            const SizedBox(height: 20),
          ],
        ),
      ),
    );
  }
}

/// 3. In-App GPS Navigation Map Page (Opened automatically after confirming order & sending bill)
class DeliveryNavigationMapPage extends StatefulWidget {
  final DeliveryOrder order;
  final XFile? billImage;
  final List<XFile>? billImages;
  final List<BillItem> items;
  final double deliveryFee;
  final double totalAmount;

  const DeliveryNavigationMapPage({
    super.key,
    required this.order,
    this.billImage,
    this.billImages,
    required this.items,
    required this.deliveryFee,
    required this.totalAmount,
  });

  @override
  State<DeliveryNavigationMapPage> createState() => _DeliveryNavigationMapPageState();
}

class _DeliveryNavigationMapPageState extends State<DeliveryNavigationMapPage> {
  // Real GPS live location for driver
  LatLng _driverLocation = const LatLng(10.9601, 79.3845);
  LatLng _destinationLocation = const LatLng(10.9625, 79.3870);
  List<LatLng> _routePoints = [];
  RouteDetails? _routeDetails;
  RouteStep? _currentTurnStep;
  String? _partnerId;
  GoogleMapController? _navMapController;
  StreamSubscription<Position>? _gpsStreamSubscription;
  StreamSubscription<Map<String, dynamic>>? _socketStatusSub;
  StreamSubscription<Map<String, dynamic>>? _socketCancelledSub;
  StreamSubscription<bool>? _socketConnSub;
  Timer? _trackingTimer;
  int _trackingTickCount = 0;
  bool _isBroadcasting = false;
  bool _isCheckingCancel = false;
  double _liveGrandTotal = 0.0;
  bool _isCustomerOnlinePaid = false;
  String _onlinePaymentMethod = 'Cashfree Gateway';
  StateSetter? _arrivedSheetSetState;
  bool _hasShownOnlinePaidAlert = false;
  bool _isShowingCancelledDialog = false;

  bool _checkIsOnlinePaid(dynamic orderData) {
    if (orderData is! Map) return false;
    final pStatus = (orderData['payment_status'] ?? '').toString().toLowerCase().trim();
    final pMethod = (orderData['payment_method'] ?? '').toString().toLowerCase().trim();
    final bool isPaidStatus =
        pStatus == 'paid' || pStatus == 'success' || orderData['is_paid'] == true;
    final bool isCodMethod =
        pMethod.contains('cod') || pMethod.contains('cash on delivery');
    return isPaidStatus && !isCodMethod;
  }

  void _refreshArrivedSheetIfOpen() {
    try {
      _arrivedSheetSetState?.call(() {});
    } catch (_) {
      _arrivedSheetSetState = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _liveGrandTotal = widget.totalAmount;
    _loadPartnerId();
    _initCustomerLocation();
    _initRealGpsNavigation();

    // Save active order ID for background monitoring
    SharedPreferences.getInstance().then((p) {
      p.setString('partner_active_order_id', widget.order.orderId);
      p.setString('active_order_id', widget.order.orderId);
      p.setString('active_order_status', 'in_transit');
    });

    // Update order status to in_transit
    http.post(
      ApiConfig.orderUpdateStatus,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'order_id': widget.order.orderId,
        'status': 'in_transit',
      }),
    ).catchError((_) => http.Response('', 500));

    SocketService.instance.joinOrder(widget.order.orderId);
    _socketStatusSub = SocketService.instance.onOrderStatusUpdated.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (!mounted || oid != widget.order.orderId.trim().toUpperCase()) return;
      final rawOrder = payload['order'];
      if (rawOrder is Map && _checkIsOnlinePaid(rawOrder)) {
        final method = (rawOrder['payment_method'] ?? 'Cashfree Gateway').toString().trim();
        if (!_isCustomerOnlinePaid || _onlinePaymentMethod != method) {
          setState(() {
            _isCustomerOnlinePaid = true;
            if (method.isNotEmpty) _onlinePaymentMethod = method;
          });
          _refreshArrivedSheetIfOpen();
        }
      }
      final st = (payload['status'] ?? payload['order']?['status'] ?? '').toString().toLowerCase();
      if (st == 'cancelled') {
        final reason = (payload['cancel_reason'] ?? payload['order']?['cancel_reason'] ?? 'Customer cancelled the order').toString();
        _showImmediateMapCancelledDialog(reason);
      } else {
        _checkOrderCancelled();
      }
    });
    _socketCancelledSub = SocketService.instance.onPartnerOrderCancelled.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (!mounted || oid != widget.order.orderId.trim().toUpperCase()) return;
      final reason = (payload['cancel_reason'] ?? payload['order']?['cancel_reason'] ?? 'Customer cancelled the order').toString();
      _showImmediateMapCancelledDialog(reason);
    });
    _socketConnSub = SocketService.instance.onConnectionChanged.listen((connected) {
      if (connected && mounted) {
        _checkOrderCancelled();
      }
    });

    // Broadcast live location to backend (every 4s + instant on 15m move); order status/cancel via Socket.IO + fallback
    _broadcastLocation();
    _checkOrderCancelled();
    _trackingTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _trackingTickCount++;
      if (_trackingTickCount % 2 == 0) {
        _broadcastLocation();
      }
      if (!SocketService.instance.isConnected || (_trackingTickCount % 4 == 0)) {
        _checkOrderCancelled();
      }
    });
  }

  Future<void> _loadPartnerId() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() {
        _partnerId = prefs.getString('active_order_partner_id') ?? prefs.getString('d_id') ?? prefs.getString('partner_id') ?? 'DP001';
      });
    }
  }

  void _initCustomerLocation() {
    if (widget.order.customerLatitude != null &&
        widget.order.customerLongitude != null &&
        widget.order.customerLatitude != 0.0) {
      _destinationLocation = LatLng(widget.order.customerLatitude!, widget.order.customerLongitude!);
    }
  }

  Future<void> _fetchRoadRoute() async {
    try {
      final details = await RouteService.getDetailedRoute(_driverLocation, _destinationLocation);
      if (mounted && details.points.isNotEmpty) {
        setState(() {
          _routeDetails = details;
          _routePoints = details.points;
          _currentTurnStep = details.currentStep;
        });
      }
    } catch (_) {}
  }

  /// 🚀 Opens Turn-by-Turn Voice Navigation directly in Google Maps
  Future<void> _openGoogleMapsNavigation() async {
    final lat = _destinationLocation.latitude;
    final lng = _destinationLocation.longitude;

    // 1. Native Google Maps intent for two-wheeler / bike voice navigation (mode=l)
    final nativeUri = Uri.parse('google.navigation:q=$lat,$lng&mode=l');
    // 2. Fallback universal directions URL for two-wheeler
    final webUri = Uri.parse('https://www.google.com/maps/dir/?api=1&destination=$lat,$lng&travelmode=two_wheeler');

    try {
      if (await canLaunchUrl(nativeUri)) {
        await launchUrl(nativeUri, mode: LaunchMode.externalApplication);
      } else if (await canLaunchUrl(webUri)) {
        await launchUrl(webUri, mode: LaunchMode.externalApplication);
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text("Could not open Google Maps navigation"),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint("Error opening Google Maps navigation: $e");
    }
  }

  Future<void> _initRealGpsNavigation() async {
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.whileInUse || permission == LocationPermission.always) {
        final pos = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 5),
        );
        if (mounted) {
          setState(() {
            _driverLocation = LatLng(pos.latitude, pos.longitude);
            if (widget.order.customerLatitude != null &&
                widget.order.customerLongitude != null &&
                widget.order.customerLatitude != 0.0) {
              _destinationLocation = LatLng(widget.order.customerLatitude!, widget.order.customerLongitude!);
            } else {
              _destinationLocation = LatLng(pos.latitude + 0.003, pos.longitude + 0.003);
            }
          });
          _fetchRoadRoute();
          _navMapController?.animateCamera(
            CameraUpdate.newLatLngZoom(_driverLocation, 16.0),
          );
        }
      }
    } catch (e) {
      debugPrint("Driver GPS init error: $e");
    }

    _gpsStreamSubscription = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 15,
      ),
    ).listen((Position pos) {
      if (mounted) {
        final newLoc = LatLng(pos.latitude, pos.longitude);
        final dLat = (newLoc.latitude - _driverLocation.latitude).abs();
        final dLng = (newLoc.longitude - _driverLocation.longitude).abs();
        if (dLat > 0.0001 || dLng > 0.0001) {
          setState(() {
            _driverLocation = newLoc;
          });
          _broadcastLocation();
        }
      }
    });
  }

  @override
  void dispose() {
    _gpsStreamSubscription?.cancel();
    _socketStatusSub?.cancel();
    _socketCancelledSub?.cancel();
    _socketConnSub?.cancel();
    _trackingTimer?.cancel();
    super.dispose();
  }

  void _broadcastLocation() {
    if (_isBroadcasting) return;
    _isBroadcasting = true;
    http.post(
      ApiConfig.trackingUpdate,
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'partner_id': _partnerId ?? 'DP001',
        'order_id': widget.order.orderId,
        'latitude': _driverLocation.latitude,
        'longitude': _driverLocation.longitude,
        'heading': 45.0,
        'speed': 25.0,
        'status': 'in_transit',
      }),
    ).timeout(const Duration(seconds: 3)).catchError((_) => http.Response('', 500)).whenComplete(() {
      _isBroadcasting = false;
    });
  }

  Future<void> _showImmediateMapCancelledDialog(String reason) async {
    _trackingTimer?.cancel();
    if (_isShowingCancelledDialog) return;
    _isShowingCancelledDialog = true;
    await _showPartnerOrderCancelledDialog(
      context,
      orderId: widget.order.orderId,
      reason: reason,
    );
  }

  Future<void> _checkOrderCancelled() async {
    if (_isCheckingCancel) return;
    _isCheckingCancel = true;
    try {
      final res = await http.get(ApiConfig.orderById(widget.order.orderId)).timeout(const Duration(seconds: 3));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final orderData = data['order'] ?? data;

        // Check if customer live GPS is available
        if (orderData['customer_latitude'] != null && orderData['customer_longitude'] != null) {
          final cLat = (orderData['customer_latitude'] as num).toDouble();
          final cLng = (orderData['customer_longitude'] as num).toDouble();
          if (cLat != 0.0 && (_destinationLocation.latitude != cLat || _destinationLocation.longitude != cLng)) {
            if (mounted) {
              setState(() {
                _destinationLocation = LatLng(cLat, cLng);
              });
              _fetchRoadRoute();
            }
          }
        }

        // Live Grand Total sync (incorporating customer tips in real-time)
        if (orderData['grand_total'] != null && (orderData['grand_total'] as num) > 0) {
          final gTot = (orderData['grand_total'] as num).toDouble();
          if (mounted && _liveGrandTotal != gTot) {
            setState(() {
              _liveGrandTotal = gTot;
            });
          }
        }

        // Real-time detection when customer completes online payment (Cashfree Gateway / UPI)
        final bool paidOnlineNow = _checkIsOnlinePaid(orderData);
        final String method = (orderData['payment_method'] ?? 'Cashfree Gateway').toString().trim();
        if (mounted && (_isCustomerOnlinePaid != paidOnlineNow || (paidOnlineNow && method.isNotEmpty && _onlinePaymentMethod != method))) {
          setState(() {
            _isCustomerOnlinePaid = paidOnlineNow;
            if (paidOnlineNow && method.isNotEmpty) {
              _onlinePaymentMethod = method;
            }
          });
          _refreshArrivedSheetIfOpen();
        }
        if (paidOnlineNow && !_hasShownOnlinePaidAlert) {
          _hasShownOnlinePaidAlert = true;
          final num? bGrand = orderData['grand_total'];
          final double paidAmt = bGrand != null && bGrand > 0 ? bGrand.toDouble() : widget.totalAmount;
          final String effectiveMethod = method.isNotEmpty ? method : 'Cashfree Gateway';

          final curOrdId = widget.order.orderId;
          final prefs = await SharedPreferences.getInstance();
          final bool alreadyNotified = prefs.getBool('has_notified_partner_payment_$curOrdId') ?? false;
          if (!alreadyNotified) {
            await prefs.setBool('has_notified_partner_payment_$curOrdId', true);

            // 🔔 Play instant confirmation sound on delivery partner device
            AlarmService.playPaymentSuccessSound();

            // Heads-up notification for delivery partner (strictly single time)
            await AppNotificationService.showNotification(
              id: 8877,
              title: "💰 Payment Received: ₹${paidAmt.toStringAsFixed(0)}",
              body: "Customer successfully paid via $effectiveMethod! Delivery OTP will be provided upon arrival.",
            );
          }

          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Row(
                  children: [
                    const Icon(Icons.check_circle_rounded, color: Colors.white, size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        "Payment Successful! Customer paid ₹${paidAmt.toStringAsFixed(0)} via $effectiveMethod.",
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ),
                  ],
                ),
                backgroundColor: const Color(0xFF059669),
                duration: const Duration(seconds: 5),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        }
        // Incoming chat messages are tracked globally and deduplicated via AppNotificationService

        if (orderData['status'] == 'cancelled') {
          final reason = (orderData['cancel_reason'] ?? 'Customer cancelled the order').toString();
          await _showImmediateMapCancelledDialog(reason);
        }
      }
    } catch (_) {
    } finally {
      _isCheckingCancel = false;
    }
  }

  void _showArrivedBottomSheet() {
    // Refresh live payment status immediately when sheet opens
    _checkOrderCancelled();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          _arrivedSheetSetState = setSheetState;
          final bool onlinePaid = _isCustomerOnlinePaid;
          return SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.85),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.primaryLight,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.pin_drop_rounded, color: AppColors.primaryDark, size: 24),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text("Arrived at Destination", style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                        Text(
                          onlinePaid
                              ? "Online payment completed — verify OTP to finish"
                              : "Waiting for online payment or collect Cash on Delivery",
                          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.background,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      onlinePaid ? "Bill Amount (Paid Online)" : "Bill Amount to Collect",
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                    ),
                    Text("₹${(_liveGrandTotal > 0 ? _liveGrandTotal : widget.totalAmount).toStringAsFixed(0)}", style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 20, color: AppColors.primaryDark)),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // Online Payment stays completely closed/hidden by default and ONLY opens once customer completes online payment.
              // Once online payment opens, COD automatically closes/hides.
              if (onlinePaid) ...[
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 52),
                      backgroundColor: const Color(0xFF047857),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    ),
                    icon: const Icon(Icons.verified_user_rounded),
                    label: const Text(
                      "Verify Online Payment OTP",
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                    onPressed: () async {
                      if (!_isCustomerOnlinePaid) return;
                      Navigator.pop(ctx);
                      final prefs = await SharedPreferences.getInstance();
                      String? savedOtp = prefs.getString('active_cod_otp');
                      if (savedOtp == null || savedOtp.isEmpty) {
                        final random = Random();
                        savedOtp = (1000 + random.nextInt(9000)).toString();
                        await prefs.setString('active_cod_otp', savedOtp);
                      }
                      if (!mounted) return;
                      final effectiveTot = _liveGrandTotal > 0 ? _liveGrandTotal : widget.totalAmount;
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => DeliveryCodVerificationPage(
                            order: widget.order,
                            totalAmount: effectiveTot,
                            expectedOtp: savedOtp!,
                            isOnlinePayment: true,
                            paymentMethod: _onlinePaymentMethod.isNotEmpty
                                ? _onlinePaymentMethod
                                : "Online Payment",
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ] else ...[
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 52),
                      backgroundColor: const Color(0xFFD97706),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    ),
                    icon: const Icon(Icons.payments_rounded),
                    label: const Text(
                      "Collect Cash on Delivery (COD)",
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                    onPressed: () async {
                      if (_isCustomerOnlinePaid) return;
                      Navigator.pop(ctx);
                      final prefs = await SharedPreferences.getInstance();
                      String? savedOtp = prefs.getString('active_cod_otp');
                      if (savedOtp == null || savedOtp.isEmpty) {
                        final random = Random();
                        savedOtp = (1000 + random.nextInt(9000)).toString();
                        await prefs.setString('active_cod_otp', savedOtp);
                      }
                      final effectiveTot = _liveGrandTotal > 0 ? _liveGrandTotal : widget.totalAmount;
                      await prefs.setDouble('active_cod_amount', effectiveTot);
                      await prefs.setBool('is_cod_selected', true);

                      if (!mounted || _isCustomerOnlinePaid) return;
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => DeliveryCodVerificationPage(
                            order: widget.order,
                            totalAmount: effectiveTot,
                            expectedOtp: savedOtp!,
                            isOnlinePayment: false,
                            paymentMethod: "Cash on Delivery (COD)",
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(height: 10),
              // Option 3: View Customer Bill Details
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(double.infinity, 48),
                    side: const BorderSide(color: AppColors.primaryDark, width: 1.5),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  icon: const Icon(Icons.receipt_long_rounded, color: AppColors.primaryDark),
                  label: const Text("View Customer Bill Details", style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: AppColors.primaryDark)),
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => CustomerBillViewPage(
                          order: widget.order,
                          orderId: widget.order.orderId,
                          customerName: widget.order.customerName,
                          customerPhone: widget.order.customerPhone,
                          billImage: widget.billImage,
                          billImages: widget.billImages,
                          items: widget.items,
                          deliveryFee: widget.deliveryFee,
                          totalAmount: widget.totalAmount,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        ),
      );
        },
      ),
    ).whenComplete(() => _arrivedSheetSetState = null);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: const Text("Turn-by-Turn GPS Navigation", style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold, fontSize: 16)),
        backgroundColor: Colors.white,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: AppColors.textPrimary),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.receipt_long_rounded, color: AppColors.primaryDark),
            tooltip: "View Customer Bill Details",
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => CustomerBillViewPage(
                    order: widget.order,
                    orderId: widget.order.orderId,
                    customerName: widget.order.customerName,
                    customerPhone: widget.order.customerPhone,
                    billImage: widget.billImage,
                    billImages: widget.billImages,
                    items: widget.items,
                    deliveryFee: widget.deliveryFee,
                    totalAmount: widget.totalAmount,
                  ),
                ),
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.chat_bubble_outline_rounded, color: AppColors.primaryDark),
            tooltip: "Chat with Customer",
            onPressed: () {
              OrderChatSheet.show(
                context,
                orderId: widget.order.orderId,
                senderRole: 'partner',
                otherPartyName: widget.order.customerName,
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.phone_in_talk_rounded, color: AppColors.primaryDark),
            tooltip: "Call Customer",
            onPressed: () async {
              await PhoneCallService.callNumber(
                context,
                widget.order.customerPhone,
                emptyMessage: "Customer contact number not available",
              );
            },
          ),
        ],
      ),
      body: Stack(
        children: [
          // Google Map Navigation
          RepaintBoundary(
            child: GoogleMap(
              initialCameraPosition: CameraPosition(
                target: _driverLocation,
                zoom: 16.0,
              ),
              onMapCreated: (ctrl) => _navMapController = ctrl,
              zoomControlsEnabled: false,
              myLocationEnabled: true,
              myLocationButtonEnabled: false,
              markers: {
                Marker(
                  markerId: const MarkerId('driver'),
                  position: _driverLocation,
                  icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure),
                  infoWindow: const InfoWindow(title: 'Your Location (Rider)'),
                ),
                Marker(
                  markerId: const MarkerId('customer'),
                  position: _destinationLocation,
                  icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
                  infoWindow: InfoWindow(title: widget.order.customerName, snippet: widget.order.deliveryAddress),
                ),
              },
              polylines: {
                Polyline(
                  polylineId: const PolylineId('nav_route'),
                  points: _routePoints.isNotEmpty ? _routePoints : [
                    _driverLocation,
                    _destinationLocation,
                  ],
                  color: const Color(0xFF15803D),
                  width: 5,
                ),
              },
            ),
          ),

          // Top Turn Instruction Card (Powered by OSRM real turn steps)
          Positioned(
            top: 16,
            left: 16,
            right: 16,
            child: SafeArea(
              bottom: false,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F172A),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 12, offset: const Offset(0, 4)),
                  ],
                ),
                child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF2563EB), Color(0xFF1D4ED8)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      _currentTurnStep?.turnIcon ?? Icons.navigation_rounded,
                      color: Colors.white,
                      size: 26,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _currentTurnStep?.instruction ?? (_routeDetails != null ? "Follow highlighted road" : "Calculating turn route..."),
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                            height: 1.25,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            const Icon(Icons.access_time_rounded, size: 12, color: Color(0xFF94A3B8)),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                "${_routeDetails?.formattedDistance ?? '...'} • ${_routeDetails?.formattedDuration ?? '...'} remaining",
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12, fontWeight: FontWeight.w500),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  // Quick Google Maps Direct Launch Button
                  InkWell(
                    onTap: _openGoogleMapsNavigation,
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E293B),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFF38BDF8).withValues(alpha: 0.4)),
                      ),
                      child: const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.directions_rounded, color: Color(0xFF38BDF8), size: 20),
                          SizedBox(height: 2),
                          Text(
                            "Maps",
                            style: TextStyle(color: Color(0xFF38BDF8), fontSize: 10, fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Bottom Area: Floating Google Navigation Button directly docked above Destination Card
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  // Floating Button: Start Voice Navigation in Google Maps (Swiggy / Zomato style)
                  Padding(
                    padding: const EdgeInsets.only(right: 16, bottom: 12),
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTap: _openGoogleMapsNavigation,
                        borderRadius: BorderRadius.circular(30),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [Color(0xFF0F172A), Color(0xFF1E293B)],
                            ),
                            borderRadius: BorderRadius.circular(30),
                            border: Border.all(color: const Color(0xFF38BDF8).withValues(alpha: 0.5), width: 1.5),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.3),
                                blurRadius: 10,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.two_wheeler_rounded, color: Color(0xFF38BDF8), size: 18),
                              SizedBox(width: 8),
                              Text(
                                "Google Navigation",
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  letterSpacing: 0.2,
                                ),
                              ),
                              SizedBox(width: 4),
                              Icon(Icons.open_in_new_rounded, color: Color(0xFF94A3B8), size: 14),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Bottom Destination Card & Arrived Button
                  Container(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(context).height * 0.42,
                    ),
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                      boxShadow: [
                        BoxShadow(color: Colors.black.withValues(alpha: 0.15), blurRadius: 16, offset: const Offset(0, -4)),
                      ],
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.order.customerName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: AppColors.textPrimary),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    "Order ${widget.order.orderId} • ₹${widget.totalAmount.toStringAsFixed(0)}",
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                              decoration: BoxDecoration(
                                color: AppColors.primaryLight,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.near_me_rounded, size: 14, color: AppColors.primaryDark),
                                  const SizedBox(width: 4),
                                  Text(
                                    _routeDetails?.formattedDistance ?? "Calculating...",
                                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: AppColors.primaryDark),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          widget.order.deliveryAddress,
                          style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 16),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              minimumSize: const Size(double.infinity, 52),
                              backgroundColor: AppColors.primary,
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                            ),
                            icon: const Icon(Icons.check_circle_rounded),
                            label: const Text(
                              "I have Arrived at Delivery Address",
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onPressed: _showArrivedBottomSheet,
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
        ],
      ),
    );
  }
}

/// 4. Delivery OTP Verification Page for Delivery Partner (Supports Online & COD)
class DeliveryCodVerificationPage extends StatefulWidget {
  final DeliveryOrder order;
  final double totalAmount;
  final String expectedOtp;
  final bool isOnlinePayment;
  final String paymentMethod;

  const DeliveryCodVerificationPage({
    super.key,
    required this.order,
    required this.totalAmount,
    required this.expectedOtp,
    this.isOnlinePayment = false,
    this.paymentMethod = "Cash on Delivery (COD)",
  });

  @override
  State<DeliveryCodVerificationPage> createState() => _DeliveryCodVerificationPageState();
}

class _DeliveryCodVerificationPageState extends State<DeliveryCodVerificationPage> {
  final TextEditingController _otpController = TextEditingController();
  bool _isVerifying = false;
  String _effectiveOtp = "";
  Timer? _refreshTimer;
  StreamSubscription<Map<String, dynamic>>? _socketStatusSub;
  StreamSubscription<Map<String, dynamic>>? _socketCancelledSub;
  StreamSubscription<bool>? _socketConnSub;
  int _refreshTickCount = 0;
  double _liveFoodPrice = 0.0;
  double _liveTipAmount = 0.0;
  double _liveTotalAmount = 0.0;
  bool _hasPlayedOnlineSound = false;

  // 5-minute customer wait timer before cancellation is permitted
  int _cancelTimerSeconds = 5 * 60; // 300 seconds (5 minutes)
  Timer? _fifteenMinuteTimer;
  bool _canCancel = false;
  bool _isCancelling = false;

  @override
  void initState() {
    super.initState();
    _effectiveOtp = widget.expectedOtp;
    _liveFoodPrice = widget.order.itemTotal > 0 ? widget.order.itemTotal : (widget.totalAmount);
    _liveTotalAmount = widget.totalAmount;
    _loadSavedOtp();
    _initArrivalWaitTimer();
    SocketService.instance.joinOrder(widget.order.orderId);
    _socketStatusSub = SocketService.instance.onOrderStatusUpdated.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (mounted && oid == widget.order.orderId.trim().toUpperCase()) {
        _loadSavedOtp();
      }
    });
    _socketCancelledSub = SocketService.instance.onPartnerOrderCancelled.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (mounted && oid == widget.order.orderId.trim().toUpperCase()) {
        _loadSavedOtp();
      }
    });
    _socketConnSub = SocketService.instance.onConnectionChanged.listen((connected) {
      if (connected && mounted) {
        _loadSavedOtp();
      }
    });
    _refreshTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      _refreshTickCount++;
      if (SocketService.instance.isConnected && (_refreshTickCount % 3 != 0)) {
        return;
      }
      _loadSavedOtp();
    });
  }

  @override
  void dispose() {
    _socketStatusSub?.cancel();
    _socketCancelledSub?.cancel();
    _socketConnSub?.cancel();
    _refreshTimer?.cancel();
    _fifteenMinuteTimer?.cancel();
    _otpController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedOtp() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('active_cod_otp');
    if (saved != null && saved.isNotEmpty && _effectiveOtp.isEmpty) {
      if (mounted) {
        setState(() {
          _effectiveOtp = saved;
        });
      }
    }
    // Cross-device sync: Fetch live OTP and tip/bill breakdown from backend
    try {
      final res = await http.get(ApiConfig.orderById(widget.order.orderId));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final order = data['order'];
        if (order != null) {
          final ordStatus = (order['status'] ?? '').toString().toLowerCase();
          if (ordStatus == 'cancelled') {
            _refreshTimer?.cancel();
            final reason = order['cancel_reason'] ?? 'Customer cancelled the order';
            await clearDeliveryPartnerActiveOrder(orderId: widget.order.orderId);
            AppNotificationService.showOrderCancelledNotification(
              orderId: widget.order.orderId,
              reason: reason,
            );
            if (mounted) {
              showDialog(
                context: context,
                barrierDismissible: false,
                builder: (ctx) => AlertDialog(
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  title: const Row(
                    children: [
                      Icon(Icons.cancel_rounded, color: Color(0xFFDC2626)),
                      SizedBox(width: 8),
                      Text("Order Cancelled", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                    ],
                  ),
                  content: Text(
                    "Customer has cancelled this order.\n\nReason: $reason",
                    style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
                  ),
                  actions: [
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primaryDark,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () {
                        Navigator.pushAndRemoveUntil(
                          context,
                          MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
                          (route) => false,
                        );
                      },
                      child: const Text("Return to Home", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              );
            }
            return;
          }

          final backendOtp = order['cod_otp']?.toString();
          final num? bFood = order['item_total'] ?? order['budget'];
          final num? bTip = order['tip_amount'];
          final num? bGrand = order['grand_total'];

          double food = bFood != null && bFood > 0
              ? bFood.toDouble()
              : (widget.order.itemTotal > 0 ? widget.order.itemTotal : widget.totalAmount);
          double tip = bTip != null ? bTip.toDouble() : 0.0;
          double total = bGrand != null && bGrand > 0 ? bGrand.toDouble() : (food + tip);

          if (mounted) {
            final hasOtpChanged = (backendOtp != null && backendOtp.isNotEmpty && backendOtp != _effectiveOtp);
            final hasPriceChanged = (_liveFoodPrice != food || _liveTipAmount != tip || _liveTotalAmount != total);
            if (hasOtpChanged || hasPriceChanged) {
              setState(() {
                if (hasOtpChanged) {
                  _effectiveOtp = backendOtp;
                }
                _liveFoodPrice = food;
                _liveTipAmount = tip;
                _liveTotalAmount = total;
              });
            }
          }

          final pStatus = (order['payment_status'] ?? '').toString().toLowerCase();
          if ((pStatus == 'paid' || pStatus == 'success') && !_hasPlayedOnlineSound) {
            _hasPlayedOnlineSound = true;
            AlarmService.playPaymentSuccessSound();
          }
        }
      }
    } catch (e) {
      debugPrint("Error fetching OTP and bill from backend: $e");
    }
  }

  Future<void> _verifyOtp() async {
    if (_isVerifying) return;
    final enteredOtp = _otpController.text.trim();
    if (enteredOtp.length != 4) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Please enter the complete 4-digit OTP provided by customer")),
      );
      return;
    }

    setState(() => _isVerifying = true);

    // Always confirm OTP & persist 'delivered' on backend FIRST (with retry)
    // so partner never shows "Order Completed" when the server failed to save during peak load.
    bool isValid = false;
    bool isWrongOtp = false;
    bool isCancelled = false;
    String errorMessage = "Server busy or network issue. Could not confirm delivery — please try again.";

    const int maxAttempts = 2;
    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        final verifyRes = await http
            .post(
              ApiConfig.orderVerifyDeliveryOtp,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'order_id': widget.order.orderId,
                'entered_otp': enteredOtp,
                'payment_method': widget.paymentMethod,
              }),
            )
            .timeout(const Duration(seconds: 10));

        if (verifyRes.statusCode == 200) {
          isValid = true;
          break;
        }

        Map<String, dynamic>? errBody;
        try {
          final decoded = jsonDecode(verifyRes.body);
          if (decoded is Map) errBody = Map<String, dynamic>.from(decoded);
        } catch (_) {}

        if (verifyRes.statusCode == 400) {
          if (errBody?['cancelled'] == true || errBody?['error'] == 'ORDER_CANCELLED') {
            isCancelled = true;
            errorMessage = (errBody?['message'] ?? 'Order was cancelled by customer').toString();
          } else {
            isWrongOtp = true;
          }
          break;
        }

        if (verifyRes.statusCode == 404) {
          errorMessage = "Order not found on server. Please refresh and try again.";
          break;
        }
        // Retry once on 5xx peak-time errors
        if (attempt < maxAttempts) {
          await Future.delayed(const Duration(milliseconds: 800));
        }
      } catch (_) {
        if (attempt < maxAttempts) {
          await Future.delayed(const Duration(milliseconds: 800));
        }
      }
    }

    if (isValid) {
      _refreshTimer?.cancel();
      // Update delivery counts & milestone once per order (no hardcoded ₹75 payout)
      final prefs = await SharedPreferences.getInstance();
      final pId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? prefs.getString('active_order_partner_id') ?? '';
      final totalDelivKey = pId.isNotEmpty ? '${pId}_total_deliveries' : 'total_deliveries';
      final todayDelivKey = pId.isNotEmpty ? '${pId}_today_deliveries' : 'today_deliveries';
      final completedKey = pId.isNotEmpty ? '${pId}_today_completed_deliveries' : 'today_completed_deliveries';
      final milestoneKey = pId.isNotEmpty ? '${pId}_partner_milestone_touchpoints' : 'partner_milestone_touchpoints';
      final lastResetKey = pId.isNotEmpty ? '${pId}_partner_milestone_last_reset_time' : 'partner_milestone_last_reset_time';

      final String completedFlagKey = 'order_${widget.order.orderId}_completed';
      final bool alreadyCompleted = prefs.getBool(completedFlagKey) ?? false;
      if (!alreadyCompleted) {
        await prefs.setBool(completedFlagKey, true);
        await prefs.setString('order_${widget.order.orderId}_status', 'delivered');

        int totalDeliveries = prefs.getInt(totalDelivKey) ?? 0;
        int todayDeliveries = prefs.getInt(todayDelivKey) ?? 0;

        await prefs.setInt(totalDelivKey, totalDeliveries + 1);
        await prefs.setInt(todayDelivKey, todayDeliveries + 1);

        // Milestone increment upon order completion with 24-hour cycle check
        final lastResetStr = prefs.getString(lastResetKey);
        int touchpoints = prefs.getInt(milestoneKey) ?? 0;
        final nowTime = DateTime.now();
        if (lastResetStr != null && lastResetStr.isNotEmpty) {
          final lastReset = DateTime.tryParse(lastResetStr) ?? nowTime;
          if (nowTime.difference(lastReset).inHours >= 24) {
            touchpoints = 0;
            await prefs.setString(lastResetKey, nowTime.toIso8601String());
          }
        } else {
          await prefs.setString(lastResetKey, nowTime.toIso8601String());
        }
        await prefs.setInt(milestoneKey, (touchpoints + 4).clamp(0, 40));

        // Save to today_completed_deliveries for Today Deliveries / Delivery History
        final localJson = prefs.getString(completedKey);
        List<dynamic> localList = [];
        if (localJson != null && localJson.isNotEmpty) {
          try {
            localList = jsonDecode(localJson);
          } catch (_) {}
        }
        if (!localList.any((e) => e is Map && e['order_id']?.toString() == widget.order.orderId)) {
          final now = DateTime.now();
          localList.insert(0, {
            'order_id': widget.order.orderId,
            'customer_name': widget.order.customerName,
            'customer_phone': widget.order.customerPhone,
            'delivery_address': widget.order.deliveryAddress,
            'restaurant_name': widget.order.restaurantName,
            'item_name': widget.order.items.isNotEmpty ? widget.order.items.first.name : 'Food Package',
            'budget': widget.totalAmount,
            'total_amount': widget.totalAmount,
            'payment_method': widget.paymentMethod,
            'status': 'delivered',
            'delivered_at': now.toIso8601String(),
          });
          await prefs.setString(completedKey, jsonEncode(localList));
        }
      }
      await prefs.setBool('active_order_bill_sent', false);
      await prefs.setString('active_order_status', 'Delivered & Paid');

      // Backend already persisted 'delivered' & emitted socket/FCM inside /verify-delivery-otp (no duplicate /update-status call).

      // Trigger delivery completed notification for partner
      final bool alreadyNotifiedPartner =
          prefs.getBool('partner_notified_delivered_${widget.order.orderId}') ?? false;
      if (!alreadyNotifiedPartner) {
        await prefs.setBool('partner_notified_delivered_${widget.order.orderId}', true);
        await AppNotificationService.showOrderDeliveredPartnerNotification(
          orderId: widget.order.orderId,
          customerName: widget.order.customerName,
        );
      }

      setState(() => _isVerifying = false);

      if (!mounted) return;
      final double finalSuccessAmount = _liveTotalAmount > 0 ? _liveTotalAmount : widget.totalAmount;
      // Show full-screen green Payment Successful celebration screen without overlapping
      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (_) => FullScreenPaymentSuccessScreen(
            orderId: widget.order.orderId,
            totalAmount: finalSuccessAmount,
            foodPrice: _liveFoodPrice,
            tipAmount: _liveTipAmount,
            paymentMethod: widget.paymentMethod,
            isDeliveryPartner: true,
          ),
        ),
        (route) => false,
      );
    } else {
      setState(() => _isVerifying = false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            isWrongOtp
                ? "Invalid OTP ($enteredOtp)! Ask customer for the 4-digit OTP displayed on their screen."
                : errorMessage,
          ),
          backgroundColor: isCancelled ? Colors.red : (isWrongOtp ? Colors.red : const Color(0xFFD97706)),
        ),
      );
    }
  }

  Future<void> _initArrivalWaitTimer() async {
    final prefs = await SharedPreferences.getInstance();
    final partnerId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? '';
    final orderId = widget.order.orderId;

    if (orderId.isNotEmpty) {
      try {
        final res = await http.post(
          ApiConfig.orderArrivedAtLocation,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'order_id': orderId,
            'partner_id': partnerId,
          }),
        ).timeout(const Duration(seconds: 5));

        if (res.statusCode == 200) {
          final data = jsonDecode(res.body);
          final remaining = (data['seconds_remaining'] as num?)?.toInt() ?? (5 * 60);
          final canCancel = data['can_cancel'] as bool? ?? (remaining <= 0);
          if (mounted) {
            setState(() {
              _cancelTimerSeconds = remaining;
              _canCancel = canCancel;
            });
          }
        }
      } catch (_) {}
    }

    _fifteenMinuteTimer?.cancel();
    _fifteenMinuteTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_cancelTimerSeconds > 0) {
        if (mounted) {
          setState(() {
            _cancelTimerSeconds--;
            if (_cancelTimerSeconds <= 0) {
              _canCancel = true;
              timer.cancel();
            }
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _canCancel = true;
          });
        }
        timer.cancel();
      }
    });
  }

  String _formatWaitTimer(int totalSecs) {
    final m = (totalSecs ~/ 60).toString().padLeft(2, '0');
    final s = (totalSecs % 60).toString().padLeft(2, '0');
    return "$m:$s";
  }

  void _showCancelConfirmationDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 26),
            SizedBox(width: 8),
            Expanded(
              child: Text("Cancel Order", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            ),
          ],
        ),
        content: const Text(
          "Customer unavailable. Do you want to cancel this order?",
          style: TextStyle(fontSize: 15, color: AppColors.textPrimary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("Go Back", style: TextStyle(color: AppColors.textSecondary, fontWeight: FontWeight.bold)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () {
              Navigator.pop(ctx);
              _executeCancelOrder();
            },
            child: const Text("Confirm Cancellation", style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Future<void> _executeCancelOrder() async {
    setState(() => _isCancelling = true);
    final prefs = await SharedPreferences.getInstance();
    final orderId = widget.order.orderId;
    final partnerId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? '';

    try {
      final res = await http.post(
        ApiConfig.orderCancel,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': orderId,
          'cancelled_by': 'partner',
          'cancel_reason': 'Customer unavailable',
          'partner_id': partnerId,
        }),
      ).timeout(const Duration(seconds: 8));

      final data = jsonDecode(res.body);
      if (res.statusCode == 200 && data['success'] == true) {
        await clearDeliveryPartnerActiveOrder(orderId: orderId);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Order cancelled: Customer unavailable. You are now available for new orders."),
            backgroundColor: Color(0xFF15803D),
          ),
        );
        Navigator.pushAndRemoveUntil(
          context,
          MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
          (route) => false,
        );
      } else {
        final errorMsg = data['error'] ?? "Failed to cancel order";
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(errorMsg), backgroundColor: Colors.red),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Network error: $e"), backgroundColor: Colors.red),
      );
    } finally {
      if (mounted) setState(() => _isCancelling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isOnline = widget.isOnlinePayment;
    final double displayTotal = _liveTotalAmount > 0 ? _liveTotalAmount : widget.totalAmount;
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: Text(isOnline ? "Verify Online Delivery OTP" : "Verify COD Delivery OTP", style: const TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold)),
        backgroundColor: Colors.white,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: AppColors.textPrimary),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.paddingOf(context).bottom),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.border),
                boxShadow: [
                  BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 12, offset: const Offset(0, 4)),
                ],
              ),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: isOnline ? const Color(0xFFECFDF5) : const Color(0xFFFEF3C7),
                      shape: BoxShape.circle,
                      border: Border.all(color: isOnline ? const Color(0xFFA7F3D0) : const Color(0xFFFDE68A)),
                    ),
                    child: Icon(
                      isOnline ? Icons.verified_user_rounded : Icons.currency_rupee_rounded,
                      size: 40,
                      color: isOnline ? const Color(0xFF047857) : const Color(0xFFD97706),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    isOnline ? "Customer Paid Online" : "Collect Cash from Customer",
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    isOnline
                        ? "Customer paid ₹${displayTotal.toStringAsFixed(0)} online.\nAsk customer for their 4-digit Delivery OTP"
                        : "Ask customer for ₹${displayTotal.toStringAsFixed(0)} cash and their 4-digit Delivery OTP",
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    decoration: BoxDecoration(
                      color: isOnline ? const Color(0xFFECFDF5) : AppColors.primaryLight,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      isOnline
                          ? "Online Paid: ₹${displayTotal.toStringAsFixed(0)}"
                          : "Amount to Collect: ₹${displayTotal.toStringAsFixed(0)}",
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w900,
                        color: isOnline ? const Color(0xFF047857) : AppColors.primaryDark,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Dedicated Live Bill & Tip Breakdown Card (Food Price + Customer Tips + Total)
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.border),
                boxShadow: [
                  BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 10, offset: const Offset(0, 3)),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Expanded(
                        child: Row(
                          children: [
                            Icon(Icons.receipt_long_rounded, color: AppColors.primaryDark, size: 20),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                "Bill Breakdown",
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (_liveTipAmount > 0) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFF86EFAC)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.volunteer_activism_rounded, size: 14, color: Color(0xFF16A34A)),
                              const SizedBox(width: 4),
                              Text(
                                "Tip Added! +₹${_liveTipAmount.toStringAsFixed(0)}",
                                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: Color(0xFF16A34A)),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 14),
                  const Divider(height: 1, thickness: 1),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        "Food Price",
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.textSecondary),
                      ),
                      Text(
                        "₹${_liveFoodPrice.toStringAsFixed(0)}",
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          const Text(
                            "Customer Tips",
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.textSecondary),
                          ),
                          if (_liveTipAmount > 0) ...[
                            const SizedBox(width: 6),
                            const Icon(Icons.favorite_rounded, size: 14, color: Color(0xFFEA580C)),
                          ],
                        ],
                      ),
                      Text(
                        "₹${_liveTipAmount.toStringAsFixed(0)}",
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: _liveTipAmount > 0 ? const Color(0xFF16A34A) : AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Divider(height: 1, thickness: 1),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        "Total Amount",
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: AppColors.textPrimary),
                      ),
                      Text(
                        "₹${displayTotal.toStringAsFixed(0)}",
                        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),

            // OTP Input Field
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text("Enter Customer's 4-Digit Delivery OTP", style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _otpController,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w900, letterSpacing: 8),
                    decoration: InputDecoration(
                      hintText: "••••",
                      counterText: "",
                      hintStyle: const TextStyle(letterSpacing: 8, color: AppColors.textMuted),
                      filled: true,
                      fillColor: AppColors.background,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: AppColors.border)),
                      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: AppColors.primary, width: 2)),
                    ),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      ),
                      onPressed: _isVerifying ? null : _verifyOtp,
                      child: _isVerifying
                          ? const CircularProgressIndicator(color: Colors.white)
                          : Text(isOnline ? "Verify OTP & Complete Delivery" : "Verify OTP & Confirm Delivery", style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                    ),
                  ),
                  const SizedBox(height: 14),
                  if (!_canCancel) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: Colors.amber.shade50,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.amber.shade200),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.timer_outlined, color: Colors.amber.shade800, size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              "Customer unavailable? Cancellation unlocks in ${_formatWaitTimer(_cancelTimerSeconds)} (5-min wait rule)",
                              style: TextStyle(fontSize: 12, color: Colors.amber.shade900, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _canCancel && !_isCancelling ? _showCancelConfirmationDialog : null,
                      icon: _isCancelling
                          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFDC2626)))
                          : Icon(
                              Icons.cancel_outlined,
                              color: _canCancel ? const Color(0xFFDC2626) : Colors.grey.shade400,
                              size: 20,
                            ),
                      label: Text(
                        _canCancel
                            ? "Cancel Order (Customer Unavailable)"
                            : "Cancel Order (Available in ${_formatWaitTimer(_cancelTimerSeconds)})",
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                          color: _canCancel ? const Color(0xFFDC2626) : Colors.grey.shade400,
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _canCancel ? const Color(0xFFDC2626) : Colors.grey.shade400,
                        side: BorderSide(
                          color: _canCancel ? const Color(0xFFDC2626) : Colors.grey.shade300,
                          width: 1.5,
                        ),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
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
}

/// 5. COD Confirmed Confirmation Screen
class CodConfirmedScreen extends StatelessWidget {
  final DeliveryOrder order;
  final double totalAmount;
  final double earnedAmount;

  const CodConfirmedScreen({
    super.key,
    required this.order,
    required this.totalAmount,
    required this.earnedAmount,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 90,
                    height: 90,
                    decoration: const BoxDecoration(
                      color: AppColors.primaryLight,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.check_circle_rounded, color: AppColors.primary, size: 56),
                  ),
                  const SizedBox(height: 20),
                  const Text("COD Confirmed!", style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: AppColors.textPrimary)),
                  const SizedBox(height: 8),
                  const Text(
                    "Cash collected and delivery completed successfully.",
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: AppColors.textSecondary),
                  ),
                  const SizedBox(height: 24),
                  Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: AppColors.background,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: Column(
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text("Cash Collected", style: TextStyle(fontSize: 14, color: AppColors.textSecondary)),
                            Text("₹${totalAmount.toStringAsFixed(0)}", style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                          ],
                        ),
                        const Divider(height: 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text("Your Earnings Added", style: TextStyle(fontSize: 14, color: Color(0xFF15803D), fontWeight: FontWeight.w700)),
                            Text("+₹${earnedAmount.toStringAsFixed(0)}", style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: Color(0xFF15803D))),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 36),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      ),
                      onPressed: () {
                        Navigator.of(context).popUntil((route) => route.isFirst);
                      },
                      child: const Text("Return to Home", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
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

/// 6. Customer Bill Details Page (Delivery Partner Side)
class CustomerBillViewPage extends StatefulWidget {
  final DeliveryOrder? order;
  final String? orderId;
  final String? customerName;
  final String? otherPartyName;
  final String? customerPhone;
  final XFile? billImage;
  final List<XFile>? billImages;
  final List<BillItem> items;
  final double deliveryFee;
  final double totalAmount;

  const CustomerBillViewPage({
    super.key,
    this.order,
    this.orderId,
    this.customerName,
    this.otherPartyName,
    this.customerPhone,
    this.billImage,
    this.billImages,
    required this.items,
    required this.deliveryFee,
    required this.totalAmount,
  });

  @override
  State<CustomerBillViewPage> createState() => _CustomerBillViewPageState();
}

class _CustomerBillViewPageState extends State<CustomerBillViewPage> {
  String _customerName = "Customer";
  String _customerPhone = "+91 98765 43210";
  List<BillItem> _displayItems = [];
  double _displayDeliveryFee = 0.0;
  double _displayTotal = 0.0;
  List<String> _billImagePaths = [];
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    _loadBillData();
  }

  Future<void> _loadBillData() async {
    final prefs = await SharedPreferences.getInstance();

    // 1. Resolve customer name & phone
    String cName = widget.customerName ??
        widget.otherPartyName ??
        widget.order?.customerName ??
        prefs.getString('active_order_customer_name') ??
        '';
    String cPhone = widget.customerPhone ??
        widget.order?.customerPhone ??
        prefs.getString('active_order_customer_phone') ??
        '';

    if (cName.isEmpty || cName == 'Customer' || cPhone.isEmpty) {
      final userMobile = prefs.getString('mobile_number') ?? prefs.getString('user_mobile');
      final userName = prefs.getString('user_name');
      if (cName.isEmpty && userName != null && userName.isNotEmpty) {
        cName = userName;
      }
      if (cPhone.isEmpty && userMobile != null && userMobile.isNotEmpty) {
        cPhone = userMobile;
      }
    }

    // Try backend order lookup to ensure freshest customer details
    final activeOrderId = widget.orderId ??
        widget.order?.orderId ??
        prefs.getString('active_order_id') ??
        'ORD-8492';

    try {
      final res = await http.get(ApiConfig.orderById(activeOrderId));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final orderObj = data['order'];
        if (orderObj != null) {
          final ordSt = (orderObj['status'] ?? '').toString().toLowerCase();
          if (ordSt == 'cancelled') {
            await clearDeliveryPartnerActiveOrder(orderId: activeOrderId);
          }
          if (orderObj['customer_name'] != null &&
              orderObj['customer_name'].toString().trim().isNotEmpty) {
            cName = orderObj['customer_name'];
          }
          if (orderObj['customer_phone'] != null &&
              orderObj['customer_phone'].toString().trim().isNotEmpty) {
            cPhone = orderObj['customer_phone'];
          }
        }
      }
    } catch (_) {}

    if (cName.isEmpty) cName = "Customer";
    if (cPhone.isEmpty) cPhone = "+91 98765 43210";

    // 2. Load items
    List<BillItem> loadedItems = List.from(widget.items);
    final itemsJson = prefs.getString('active_order_items_json');
    if (itemsJson != null && itemsJson.isNotEmpty) {
      try {
        final List<dynamic> decoded = jsonDecode(itemsJson);
        final parsed = decoded
            .map((e) => BillItem.fromJson(Map<String, dynamic>.from(e)))
            .toList();
        if (parsed.isNotEmpty) {
          loadedItems = parsed;
        }
      } catch (_) {}
    }

    if (loadedItems.isEmpty) {
      loadedItems = [
        BillItem(name: "Chicken Dum Biryani", quantity: 1, price: 180.0, isCollected: true),
        BillItem(name: "Chicken Shawarma Roll", quantity: 2, price: 80.0, isCollected: true),
      ];
    }

    for (var item in loadedItems) {
      item.isCollected = true;
    }

    // 3. Load all bill image paths
    List<String> imgPaths = [];
    if (widget.billImages != null && widget.billImages!.isNotEmpty) {
      imgPaths = widget.billImages!.map((f) => f.path).toList();
    } else {
      final savedList = prefs.getStringList('order_${activeOrderId}_bill_images');
      if (savedList != null && savedList.isNotEmpty) {
        imgPaths = List<String>.from(savedList);
      } else if (widget.billImage?.path != null) {
        imgPaths = [widget.billImage!.path];
      } else {
        final single = prefs.getString('order_${activeOrderId}_bill_image');
        if (single != null && single.isNotEmpty) imgPaths = [single];
      }
    }

    double savedFee = 0.0;
    double subtotal = loadedItems.fold(0.0, (s, i) => s + i.total);
    double total = subtotal > 0 ? (subtotal + savedFee) : widget.totalAmount;

    if (mounted) {
      setState(() {
        _customerName = cName;
        _customerPhone = cPhone;
        _displayItems = loadedItems;
        _displayDeliveryFee = 0.0;
        _displayTotal = total;
        _billImagePaths = imgPaths;
      });
    }
  }

  void _callCustomer() async {
    await PhoneCallService.callNumber(
      context,
      _customerPhone,
      emptyMessage: "Customer contact number not available",
    );
  }

  Future<void> _pickImage([ImageSource source = ImageSource.camera]) async {
    try {
      final status = await Permission.camera.request();
      if (status.isPermanentlyDenied && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Camera permission is required. Please enable it in Settings."),
            backgroundColor: AppColors.danger,
          ),
        );
        return;
      }
      final XFile? image = await _picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 75,
        maxWidth: 1200,
        maxHeight: 1200,
        preferredCameraDevice: CameraDevice.rear,
      );
      if (image != null) {
        final prefs = await SharedPreferences.getInstance();
        final activeOrderId = widget.orderId ??
            widget.order?.orderId ??
            prefs.getString('active_order_id') ??
            'ORD-8492';

        setState(() {
          _billImagePaths.add(image.path);
        });

        await prefs.setStringList('order_${activeOrderId}_bill_images', _billImagePaths);
        await prefs.setStringList('active_order_bill_images', _billImagePaths);
        await prefs.setString('order_${activeOrderId}_bill_image', image.path);
        await prefs.setString('active_order_bill_image', image.path);

        // Sync immediately to backend S3 + MongoDB so customer sees the new receipts in real time
        try {
          final request = http.MultipartRequest('POST', ApiConfig.billUploadImage);
          request.fields['order_id'] = activeOrderId;
          final existingUrls = _billImagePaths.where((p) => p.startsWith('http')).toList();
          if (existingUrls.isNotEmpty) {
            request.fields['bill_image_url'] = jsonEncode(existingUrls);
          }
          for (var p in _billImagePaths) {
            if (!p.startsWith('http') && File(p).existsSync()) {
              request.files.add(await http.MultipartFile.fromPath('bill_images', p));
            }
          }
          final streamed = await request.send().timeout(const Duration(seconds: 25));
          if (streamed.statusCode == 200) {
            final respStr = await streamed.stream.bytesToString();
            final data = jsonDecode(respStr);
            if (data['bill_images'] is List && (data['bill_images'] as List).isNotEmpty) {
              final s3Urls = (data['bill_images'] as List).map((e) => e.toString()).toList();
              await prefs.setStringList('order_${activeOrderId}_bill_images', s3Urls);
              await prefs.setStringList('active_order_bill_images', s3Urls);
              await prefs.setString('order_${activeOrderId}_bill_image', s3Urls.first);
              await prefs.setString('active_order_bill_image', s3Urls.first);
            }
          }
        } catch (syncErr) {
          debugPrint("Error syncing bill image to backend: $syncErr");
        }

        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text("Bill receipt #${_billImagePaths.length} photo attached and synced to customer ✓"),
              backgroundColor: const Color(0xFF047857),
              duration: const Duration(seconds: 2),
            ),
          );
        }
      }
    } catch (e) {
      debugPrint("Error picking bill image: $e");
    }
  }

  void _showFullReceiptDialog(String path) {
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
              // Dedicated Header Bar - Zero Overlap
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                  border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: AppColors.primaryLight,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Icon(Icons.receipt_long_rounded, color: AppColors.primaryDark, size: 20),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            "Restaurant Bill Receipt",
                            style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: AppColors.textPrimary),
                          ),
                          Text(
                            "Pinch or double-tap to zoom in",
                            style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 22, color: AppColors.textSecondary),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),

              // Image Area with Zoom
              Container(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.55,
                  minHeight: 160,
                ),
                width: double.infinity,
                color: const Color(0xFF0F172A),
                child: InteractiveViewer(
                  panEnabled: true,
                  minScale: 0.8,
                  maxScale: 4.5,
                  child: Center(
                    child: File(path).existsSync()
                        ? Image.file(File(path), fit: BoxFit.contain)
                        : path.startsWith('data:image')
                            ? Image.memory(base64Decode(path.split(',').last), fit: BoxFit.contain)
                            : Image.network(path, cacheWidth: 800, fit: BoxFit.contain),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        title: const Text(
          "Customer Bill Details",
          style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold, fontSize: 18),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20, color: AppColors.textPrimary),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(16.0, 16.0, 16.0, 16.0 + MediaQuery.paddingOf(context).bottom),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. Customer Name, Mobile Number & Action Buttons (Zero-overlap responsive layout)
            Container(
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
                        padding: const EdgeInsets.all(10),
                        decoration: const BoxDecoration(
                          color: Color(0xFFEFF6FF),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.person_rounded, color: Color(0xFF2563EB), size: 24),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _customerName,
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: AppColors.textPrimary),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 3),
                            Text(
                              _customerPhone,
                              style: const TextStyle(fontSize: 13, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: AppColors.primaryLight,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          widget.orderId ?? widget.order?.orderId ?? 'ORD-8492',
                          style: const TextStyle(color: AppColors.primaryDark, fontWeight: FontWeight.w800, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                  const Divider(height: 20),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.primaryDark,
                            side: const BorderSide(color: Color(0xFFBFDBFE)),
                            backgroundColor: const Color(0xFFEFF6FF),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            padding: const EdgeInsets.symmetric(vertical: 10),
                          ),
                          icon: const Icon(Icons.chat_bubble_outline_rounded, size: 18),
                          label: const Text("Chat", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                          onPressed: () {
                            final oId = widget.orderId ?? widget.order?.orderId ?? 'ORD-8492';
                            OrderChatSheet.show(
                              context,
                              orderId: oId,
                              senderRole: 'partner',
                              otherPartyName: _customerName,
                            );
                          },
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF16A34A),
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            padding: const EdgeInsets.symmetric(vertical: 10),
                          ),
                          icon: const Icon(Icons.phone_rounded, size: 18),
                          label: const Text("Call Customer", style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                          onPressed: _callCustomer,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),

            // 2. Bill Details & Food Items (up to Grand Total)
            const Text(
              "Order Bill Details",
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
            ),
            const SizedBox(height: 8),
            Container(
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
                  ..._displayItems.map((item) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8.0),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    "${item.quantity}× ${item.name}",
                                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                                  ),
                                  if (item.hotelName.isNotEmpty)
                                    Text(
                                      item.hotelName,
                                      style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary, fontWeight: FontWeight.w500),
                                    ),
                                ],
                              ),
                            ),
                            Text(
                              "₹${item.total.toStringAsFixed(0)}",
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                            ),
                          ],
                        ),
                      )),
                  const Divider(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text("Delivery Charges", style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                      Text(
                        _displayDeliveryFee == 0.0 ? "FREE (₹0)" : "₹${_displayDeliveryFee.toStringAsFixed(0)}",
                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: Color(0xFF16A34A)),
                      ),
                    ],
                  ),
                  const Divider(height: 20),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text("Grand Total", style: TextStyle(fontWeight: FontWeight.w900, fontSize: 18, color: AppColors.textPrimary)),
                      Text(
                        "₹${_displayTotal.toStringAsFixed(0)}",
                        style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 22, color: AppColors.primaryDark),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),

            // 3. Uploaded Hotel Food Bill Receipts (Multi-receipt support, camera only)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    _billImagePaths.isEmpty
                        ? "Uploaded Hotel Food Bill Receipt"
                        : "Uploaded Hotel Food Bill Receipts (${_billImagePaths.length})",
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: () => _pickImage(ImageSource.camera),
                  icon: const Icon(Icons.camera_alt_rounded, size: 16, color: AppColors.primaryDark),
                  label: Text(
                    _billImagePaths.isEmpty ? "Take Photo" : "+ Add Bill",
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: AppColors.primaryDark),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            if (_billImagePaths.isEmpty)
              InkWell(
                onTap: () => _pickImage(ImageSource.camera),
                borderRadius: BorderRadius.circular(16),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 170),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
                  width: double.infinity,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.border, width: 1.5),
                    color: Colors.white,
                  ),
                  child: const Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.camera_alt_rounded, size: 44, color: Color(0xFF94A3B8)),
                      SizedBox(height: 10),
                      Text(
                        "Capture Hotel Food Bill Photo",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: AppColors.textPrimary),
                      ),
                      SizedBox(height: 4),
                      Text(
                        "Tap to open camera & snap bill photo for customer",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                      ),
                    ],
                  ),
                ),
              )
            else
              SizedBox(
                height: 185,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _billImagePaths.length + 1,
                  separatorBuilder: (_, __) => const SizedBox(width: 12),
                  itemBuilder: (context, index) {
                    if (index == _billImagePaths.length) {
                      return InkWell(
                        onTap: () => _pickImage(ImageSource.camera),
                        borderRadius: BorderRadius.circular(16),
                        child: Container(
                          width: 130,
                          decoration: BoxDecoration(
                            color: const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: AppColors.primary.withValues(alpha: 0.4), width: 1.5),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: const BoxDecoration(
                                  color: AppColors.primaryLight,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.add_a_photo_rounded, color: AppColors.primaryDark, size: 22),
                              ),
                              const SizedBox(height: 8),
                              const Text(
                                "+ Add More",
                                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: AppColors.primaryDark),
                              ),
                              const Text(
                                "Snap Bill",
                                style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
                              ),
                            ],
                          ),
                        ),
                      );
                    }
                    final path = _billImagePaths[index];
                    return GestureDetector(
                      onTap: () => _showFullReceiptDialog(path),
                      child: Container(
                        width: 140,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: AppColors.primary, width: 1.8),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              File(path).existsSync()
                                  ? Image.file(File(path), fit: BoxFit.cover)
                                  : (path.startsWith('data:image')
                                      ? Image.memory(base64Decode(path.split(',').last), fit: BoxFit.cover)
                                      : Image.network(path, cacheWidth: 800, fit: BoxFit.cover)),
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
                                    "Bill #${index + 1}",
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
            const SizedBox(height: 30),
            SizedBox(height: MediaQuery.paddingOf(context).bottom),
          ],
        ),
      ),
    );
  }
}

/// 7. Customer Module: Order Success Celebration Screen
class OrderSuccessScreen extends StatelessWidget {
  final double totalAmount;
  final String orderId;

  const OrderSuccessScreen({
    super.key,
    required this.totalAmount,
    this.orderId = "ORD-8492",
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const SizedBox(height: 20),
              // 3D Animated Celebration Food Box Illustration
              Container(
                height: 240,
                width: 240,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(28),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.primary.withValues(alpha: 0.15),
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(28),
                  child: Image.asset(
                    'assets/order_success_box.jpg',
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const Center(
                      child: Icon(Icons.celebration_rounded, color: AppColors.primary, size: 80),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),

              // Celebration Heading
              const Text(
                "Order Placed Successfully!",
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w900,
                  color: AppColors.textPrimary,
                  letterSpacing: -0.5,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              const Text(
                "Your delicious food is being prepared & packed with care. Rider will arrive soon!",
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: AppColors.textSecondary, height: 1.4),
              ),
              const SizedBox(height: 24),

              // Order Summary Badge Card
              Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: AppColors.background,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: AppColors.border),
                ),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text("Order Reference", style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                        Text(orderId, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: AppColors.textPrimary)),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text("Estimated Arrival", style: TextStyle(color: AppColors.textSecondary, fontSize: 13)),
                        const Row(
                          children: [
                            Icon(Icons.timer_outlined, size: 16, color: AppColors.primaryDark),
                            SizedBox(width: 4),
                            Text("20–25 mins", style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: AppColors.primaryDark)),
                          ],
                        ),
                      ],
                    ),
                    const Divider(height: 20),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text("Paid Amount", style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                        Text("₹${totalAmount.toStringAsFixed(0)}", style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 20, color: AppColors.primaryDark)),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 30),

              // Track Order on Live Map Button
              SizedBox(
                width: double.infinity,
                height: 52,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  ),
                  icon: const Icon(Icons.map_rounded),
                  label: const Text("Track Order on Live Map", style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                  onPressed: () {
                    Navigator.pushAndRemoveUntil(
                      context,
                      MaterialPageRoute(builder: (_) => const HomePage()),
                      (route) => false,
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),

              // Back to Home Text Button
              TextButton(
                onPressed: () {
                  Navigator.pushAndRemoveUntil(
                    context,
                    MaterialPageRoute(builder: (_) => const HomePage()),
                    (route) => false,
                  );
                },
                child: const Text("Back to Home Screen", style: TextStyle(color: AppColors.textSecondary, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 8. Full-Screen Green Payment Success Celebration Screen / Popup
class FullScreenPaymentSuccessScreen extends StatefulWidget {
  final double totalAmount;
  final String orderId;
  final String paymentMethod;
  final bool isDeliveryPartner;
  final double? earnedAmount;
  final double? foodPrice;
  final double? tipAmount;

  const FullScreenPaymentSuccessScreen({
    super.key,
    required this.totalAmount,
    this.orderId = "ORD-8492",
    this.paymentMethod = "Payment Successful",
    this.isDeliveryPartner = false,
    this.earnedAmount,
    this.foodPrice,
    this.tipAmount,
  });

  @override
  State<FullScreenPaymentSuccessScreen> createState() => _FullScreenPaymentSuccessScreenState();
}

class _FullScreenPaymentSuccessScreenState extends State<FullScreenPaymentSuccessScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  late Animation<double> _scaleAnimation;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();
    _triggerPaymentAlertOnce();

    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _scaleAnimation = CurvedAnimation(
      parent: _animController,
      curve: Curves.elasticOut,
    );
    _fadeAnimation = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeIn,
    );
    _animController.forward();
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  Future<void> _triggerPaymentAlertOnce() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final String dedupKey = widget.isDeliveryPartner
          ? 'has_notified_partner_payment_${widget.orderId}'
          : 'has_notified_payment_success_${widget.orderId}';
      final bool alreadyNotified = prefs.getBool(dedupKey) ?? false;
      if (!alreadyNotified) {
        await prefs.setBool(dedupKey, true);
        AlarmService.playPaymentSuccessSound();
        await AppNotificationService.showNotification(
          id: 8877,
          title: widget.isDeliveryPartner
              ? "💰 Payment Received: ₹${widget.totalAmount.toStringAsFixed(0)}"
              : "✅ Payment Successful: ₹${widget.totalAmount.toStringAsFixed(0)}",
          body: widget.isDeliveryPartner
              ? "Payment of ₹${widget.totalAmount.toStringAsFixed(0)} for order ${widget.orderId} verified and completed successfully!"
              : "Your payment of ₹${widget.totalAmount.toStringAsFixed(0)} for order ${widget.orderId} was successful! Order complete 🎉",
        );
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        width: double.infinity,
        height: double.infinity,
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFF047857), // Deep emerald green
              Color(0xFF059669), // Vivid emerald green
              Color(0xFF10B981), // Lush bright green
            ],
          ),
        ),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              return SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: constraints.maxHeight,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const SizedBox(height: 8),

                        // Animated White Circle with Vibrant Green Checkmark
                        ScaleTransition(
                          scale: _scaleAnimation,
                          child: Container(
                            width: 86,
                            height: 86,
                            decoration: BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.22),
                                  blurRadius: 24,
                                  offset: const Offset(0, 8),
                                ),
                              ],
                            ),
                            child: const Icon(
                              Icons.check_rounded,
                              size: 54,
                              color: Color(0xFF059669),
                            ),
                          ),
                        ),

                        const SizedBox(height: 16),

                        // Title: PAYMENT SUCCESSFUL & ORDER COMPLETE
                        FadeTransition(
                          opacity: _fadeAnimation,
                          child: Column(
                            children: [
                              const Text(
                                "Payment Successful!",
                                style: TextStyle(
                                  fontSize: 27,
                                  fontWeight: FontWeight.w900,
                                  color: Colors.white,
                                  letterSpacing: -0.5,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 8),

                              // Order Complete Banner
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.22),
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(color: Colors.white.withValues(alpha: 0.45), width: 1.5),
                                ),
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.check_circle_rounded, color: Colors.white, size: 18),
                                    SizedBox(width: 6),
                                    Text(
                                      "Order Complete 🎉",
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 14,
                                        fontWeight: FontWeight.w900,
                                        letterSpacing: 0.3,
                                      ),
                                    ),
                                  ],
                                ),
                              ),

                              const SizedBox(height: 8),
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                child: Text(
                                  widget.isDeliveryPartner
                                      ? "Delivery OTP verified! Payment and order completed successfully."
                                      : "Delivery OTP verified by delivery partner! Your order has been delivered.",
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: Colors.white.withValues(alpha: 0.92),
                                    fontWeight: FontWeight.w500,
                                    height: 1.3,
                                  ),
                                  textAlign: TextAlign.center,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),

                        const SizedBox(height: 18),

                        // Frosted Glassmorphic Payment Details Card
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(18),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.35),
                              width: 1.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.1),
                                blurRadius: 16,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: Column(
                            children: [
                              Text(
                                "₹${widget.totalAmount.toStringAsFixed(0)}",
                                style: const TextStyle(
                                  fontSize: 34,
                                  fontWeight: FontWeight.w900,
                                  color: Colors.white,
                                  letterSpacing: -1,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.25),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  widget.paymentMethod,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ),
                              if (widget.tipAmount != null && widget.tipAmount! > 0) ...[
                                const SizedBox(height: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.22),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: Colors.white.withValues(alpha: 0.35)),
                                  ),
                                  child: Text(
                                    "Food Price: ₹${(widget.foodPrice ?? (widget.totalAmount - widget.tipAmount!)).toStringAsFixed(0)}  •  Tip: ₹${widget.tipAmount!.toStringAsFixed(0)}",
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: 0.2,
                                    ),
                                    textAlign: TextAlign.center,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 14),
                              Divider(color: Colors.white.withValues(alpha: 0.25), height: 1),
                              const SizedBox(height: 12),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Text("Order ID", style: TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: 13)),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      widget.orderId,
                                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13),
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.end,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Text("Status", style: TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: 13)),
                                  const SizedBox(width: 8),
                                  const Flexible(
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.verified_rounded, color: Colors.white, size: 16),
                                        SizedBox(width: 4),
                                        Flexible(
                                          child: Text(
                                            "Verified & Completed",
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 13),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              if (widget.isDeliveryPartner && widget.earnedAmount != null) ...[
                                const SizedBox(height: 8),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text("Partner Payout", style: TextStyle(color: Colors.white.withValues(alpha: 0.8), fontSize: 13)),
                                    const SizedBox(width: 8),
                                    Text("+₹${widget.earnedAmount!.toStringAsFixed(0)}", style: const TextStyle(color: Color(0xFFFEF08A), fontWeight: FontWeight.w900, fontSize: 15)),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),

                        const SizedBox(height: 20),

                        // Click to Home Primary Button
                        SizedBox(
                          width: double.infinity,
                          height: 52,
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.white,
                              foregroundColor: const Color(0xFF047857),
                              elevation: 4,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                            onPressed: () async {
                              final prefs = await SharedPreferences.getInstance();
                              if (!widget.isDeliveryPartner) {
                                await prefs.setBool('has_active_order', false);
                                await prefs.remove('active_order_id');
                                await prefs.setString('active_order_status', 'delivered');
                                await prefs.remove('order_${widget.orderId}_chat_messages');
                                await prefs.remove('active_cod_otp');
                                await prefs.remove('is_online_paid');
                                await prefs.remove('is_cod_selected');
                              } else {
                                await prefs.remove('order_${widget.orderId}_chat_messages');
                                await prefs.remove('active_order_id');
                              }

                              if (!context.mounted) return;
                              if (widget.isDeliveryPartner) {
                                Navigator.pushAndRemoveUntil(
                                  context,
                                  MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
                                  (route) => false,
                                );
                              } else {
                                Navigator.pushAndRemoveUntil(
                                  context,
                                  MaterialPageRoute(builder: (_) => const HomePage()),
                                  (route) => false,
                                );
                              }
                            },
                            child: const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(Icons.home_rounded, size: 22),
                                SizedBox(width: 8),
                                Text(
                                  "Click to Home",
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: 0.2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
