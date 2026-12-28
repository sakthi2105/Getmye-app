import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../api_config.dart';
import '../homed.dart';
import '../services/alarm_service.dart';
import '../services/app_notification_service.dart';
import '../services/order_chat_sheet.dart';
import '../services/phone_call_service.dart';
import '../services/socket_service.dart';

/// Popup dialog shown to the Delivery Person right after accepting an order.
/// Includes:
/// 1. Top-right close icon (returns to home page without cancelling)
/// 2. Customer name, food item, and delivery address
/// 3. Call Customer button & Chat icon button
/// 4. Price range input box with quick suggestions
/// 5. Send to Customer button
/// 6. Waiting state that polls for customer acknowledgement
/// 7. Cancel Order button with reason selection (No answer / Wrong number / Cancelled by customer)
/// 8. Automatically completes when customer accepts so the caller can open the Order & Bill page
class DeliveryPartnerPriceRangeDialog extends StatefulWidget {
  static final Set<String> _dismissedAutoOpenOrderIds = <String>{};

  static bool isDismissedForAutoOpen(String orderId) {
    final key = orderId.trim().toUpperCase();
    return key.isNotEmpty && _dismissedAutoOpenOrderIds.contains(key);
  }

  static void markDismissedForAutoOpen(String orderId) {
    final key = orderId.trim().toUpperCase();
    if (key.isNotEmpty) {
      _dismissedAutoOpenOrderIds.add(key);
    }
  }

  static void clearDismissedForAutoOpen(String orderId) {
    final key = orderId.trim().toUpperCase();
    if (key.isNotEmpty) {
      _dismissedAutoOpenOrderIds.remove(key);
    }
  }

  final String orderId;
  final String customerName;
  final String customerPhone;
  final String itemName;
  final String budget;
  final String deliveryAddress;

  const DeliveryPartnerPriceRangeDialog({
    super.key,
    required this.orderId,
    required this.customerName,
    required this.customerPhone,
    required this.itemName,
    required this.budget,
    this.deliveryAddress = '',
  });

  @override
  State<DeliveryPartnerPriceRangeDialog> createState() =>
      _DeliveryPartnerPriceRangeDialogState();
}

class _DeliveryPartnerPriceRangeDialogState
    extends State<DeliveryPartnerPriceRangeDialog> {
  late TextEditingController _priceRangeController;
  bool _isSending = false;
  bool _isCancelling = false;
  bool _isSent = false;
  bool _isCustomerAccepted = false;
  bool _isHandlingExit = false;
  Timer? _statusCheckTimer;
  StreamSubscription<Map<String, dynamic>>? _socketStatusSub;
  StreamSubscription<Map<String, dynamic>>? _socketCancelledSub;
  StreamSubscription<bool>? _socketConnSub;
  int _pollTickCount = 0;
  bool _isCheckingStatusOnce = false;
  String? _errorMessage;
  late String _resolvedDeliveryAddress;

  static const List<String> _cancelReasons = [
    'No answer',
    'Wrong number',
    'Cancelled by customer',
  ];

  final List<String> _quickRanges = [
    '100 - 200',
    '200 - 300',
    '300 - 500',
    '500 - 800',
  ];

  @override
  void initState() {
    super.initState();
    _resolvedDeliveryAddress = widget.deliveryAddress.trim();
    final double? b = double.tryParse(widget.budget);
    if (b != null && b > 0) {
      final int minB = (b * 0.9).round();
      final int maxB = (b * 1.2).round();
      _priceRangeController = TextEditingController(text: '$minB - $maxB');
    } else {
      _priceRangeController = TextEditingController(text: '150 - 250');
    }
    _attachSocketListeners();
    _checkInitialOrderStatus();
    _startPollingCustomerResponse();
  }

  void _attachSocketListeners() {
    final targetOrderId = widget.orderId.trim().toUpperCase();
    SocketService.instance.joinOrder(widget.orderId);

    _socketStatusSub = SocketService.instance.onOrderStatusUpdated.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (!mounted || oid != targetOrderId) return;
      final st = (payload['status'] ?? payload['order']?['status'] ?? '').toString().toLowerCase().trim();
      final event = (payload['event'] ?? '').toString().toLowerCase().trim();
      if (st == 'cancelled' || event == 'cancelled') {
        final reason = (payload['cancel_reason'] ?? payload['order']?['cancel_reason'] ?? '').toString().trim();
        _handleOrderCancelledOrReassigned(
          wasReassigned: false,
          cancelReason: reason,
        );
        return;
      }
      final orderPayload = payload['order'];
      if (orderPayload is Map) {
        _processOrderStatusSnapshot(Map<String, dynamic>.from(orderPayload));
      } else {
        _checkCustomerResponseOnce();
      }
    });

    _socketCancelledSub = SocketService.instance.onPartnerOrderCancelled.listen((payload) {
      final oid = (payload['order_id'] ?? '').toString().trim().toUpperCase();
      if (!mounted || oid != targetOrderId) return;
      final reason = (payload['cancel_reason'] ?? payload['order']?['cancel_reason'] ?? '').toString().trim();
      _handleOrderCancelledOrReassigned(
        wasReassigned: false,
        cancelReason: reason,
      );
    });

    _socketConnSub = SocketService.instance.onConnectionChanged.listen((connected) {
      if (connected && mounted && !_isCustomerAccepted && !_isHandlingExit) {
        _checkCustomerResponseOnce();
      }
    });
  }

  Future<void> _checkInitialOrderStatus() async {
    try {
      final res = await http.get(ApiConfig.orderById(widget.orderId)).timeout(const Duration(seconds: 3));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final order = data['order'];
        if (order != null) {
          final String prStatus = (order['price_range_status'] ?? '').toString().toLowerCase();
          final String pr = (order['price_range'] ?? '').toString();
          final String ordStatus = (order['status'] ?? '').toString().toLowerCase();
          final String fetchedAddress = (order['delivery_address'] ?? '').toString().trim();
          if (_resolvedDeliveryAddress.isEmpty && fetchedAddress.isNotEmpty && mounted) {
            setState(() {
              _resolvedDeliveryAddress = fetchedAddress;
            });
          }
          final String assignedPartnerId = (order['partner_id'] ?? '').toString().toLowerCase();
          final List declinedList = (order['declined_partners'] as List?)
              ?.map((e) => e.toString().toLowerCase().trim())
              .toList() ?? [];

          final prefs = await SharedPreferences.getInstance();
          final myPId = (prefs.getString('d_id') ?? prefs.getString('active_order_partner_id') ?? 'dp001')
              .trim()
              .toLowerCase();
          final numPart = myPId.replaceAll(RegExp(r'[^0-9]'), '');
          final numClean = numPart.replaceFirst(RegExp(r'^0+'), '');
          final assignedClean = assignedPartnerId.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
          final bool isSamePartner = assignedPartnerId == myPId ||
              (numClean.isNotEmpty && assignedClean.isNotEmpty && numClean == assignedClean);
          final bool isDeclinedForMe = declinedList.contains(myPId) ||
              (numClean.isNotEmpty &&
                  declinedList.any((d) =>
                      d.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '') == numClean));

          if (ordStatus == 'cancelled') {
            if (mounted) {
              await _handleOrderCancelledOrReassigned(
                wasReassigned: false,
                cancelReason: (order['cancel_reason'] ?? '').toString().trim(),
              );
            }
            return;
          }

          if (isDeclinedForMe || (assignedPartnerId.isNotEmpty && !isSamePartner)) {
            if (mounted) {
              await _handleOrderCancelledOrReassigned(wasReassigned: true);
            }
            return;
          }

          if (prStatus == 'accepted') {
            DeliveryPartnerPriceRangeDialog.clearDismissedForAutoOpen(widget.orderId);
            if (mounted) {
              setState(() {
                _isCustomerAccepted = true;
              });
              await Future.delayed(const Duration(milliseconds: 600));
              if (mounted) {
                Navigator.of(context).pop(true);
              }
            }
          } else if (prStatus == 'pending' && pr.isNotEmpty) {
            if (mounted) {
              setState(() {
                _priceRangeController.text = pr;
                _isSent = true;
              });
              _startPollingCustomerResponse();
            }
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _handleOrderCancelledOrReassigned({
    required bool wasReassigned,
    String cancelReason = '',
  }) async {
    if (_isHandlingExit) return;
    _isHandlingExit = true;
    _statusCheckTimer?.cancel();
    DeliveryPartnerPriceRangeDialog.clearDismissedForAutoOpen(widget.orderId);
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedActive = (prefs.getString('partner_active_order_id') ?? prefs.getString('active_order_id') ?? '').trim();
      if (savedActive.isEmpty || savedActive.toUpperCase() == widget.orderId.trim().toUpperCase()) {
        await prefs.remove('partner_active_order_id');
        await prefs.remove('active_order_id');
        await prefs.remove('active_order_status');
        await prefs.remove('active_order_customer_name');
        await prefs.remove('active_order_customer_phone');
        await prefs.remove('active_order_customer_address');
        await prefs.remove('active_order_item');
        await prefs.remove('active_order_budget');
        await prefs.remove('active_order_bill_sent');
        await prefs.remove('active_order_food_purchased');
        await prefs.remove('active_order_partner_accepted');
        await prefs.remove('active_order_restaurant');
        await prefs.remove('active_order_grand_total');
      }
      await prefs.setString('order_${widget.orderId}_status', 'cancelled');

      final curDeclined = prefs.getStringList('partner_declined_order_ids') ?? [];
      if (!curDeclined.contains(widget.orderId)) {
        curDeclined.add(widget.orderId);
        await prefs.setStringList('partner_declined_order_ids', curDeclined);
      }

      AlarmService.silenceOrder(widget.orderId);
      AlarmService.stopAlarm();
      AppNotificationService.cancelNotification(999);
    } catch (e) {
      debugPrint('Error cleaning up active order state: $e');
    }

    if (!mounted) return;
    final cleanReason = cancelReason.trim();
    final String titleText = wasReassigned ? "Order Reassigned" : "Order Cancelled by Customer";
    final String messageText = wasReassigned
        ? "Customer requested another delivery partner for Order #${widget.orderId}."
        : (cleanReason.isNotEmpty
            ? "Customer has cancelled Order #${widget.orderId}.\n\nReason: $cleanReason"
            : "Customer has cancelled Order #${widget.orderId}.");

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: [
            const Icon(Icons.cancel_rounded, color: Color(0xFFDC2626), size: 24),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                titleText,
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 16.5,
                  color: Color(0xFFDC2626),
                ),
              ),
            ),
          ],
        ),
        content: Text(
          messageText,
          style: const TextStyle(
            fontSize: 14,
            color: Color(0xFF1F2937),
            height: 1.4,
          ),
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              onPressed: () {
                Navigator.of(ctx).pop();
              },
              child: const Text(
                "OK, Got It",
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
          ),
        ],
      ),
    );

    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
      (route) => false,
    );
  }

  @override
  void dispose() {
    _socketStatusSub?.cancel();
    _socketCancelledSub?.cancel();
    _socketConnSub?.cancel();
    _statusCheckTimer?.cancel();
    _priceRangeController.dispose();
    super.dispose();
  }

  Future<void> _makeCustomerCall() async {
    await PhoneCallService.callNumber(
      context,
      widget.customerPhone,
      emptyMessage: 'Customer phone number is not available',
    );
  }

  void _openCustomerChat() {
    OrderChatSheet.show(
      context,
      orderId: widget.orderId,
      senderRole: 'partner',
      otherPartyName: widget.customerName.isNotEmpty ? widget.customerName : 'Customer',
      otherPartyPhone: widget.customerPhone,
    );
  }

  void _closeToHome() {
    if (_isSending || _isCancelling || _isCustomerAccepted) return;
    DeliveryPartnerPriceRangeDialog.markDismissedForAutoOpen(widget.orderId);
    _statusCheckTimer?.cancel();
    Navigator.of(context).pop(false);
  }

  Future<void> _confirmAndCancelOrder() async {
    if (_isCancelling || _isCustomerAccepted) return;
    String? selectedReason;
    final chosenReason = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) {
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.transparent,
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 24),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    "Cancel Order",
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: Color(0xFF111827)),
                  ),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    "Select a reason to cancel Order #${widget.orderId}:",
                    style: const TextStyle(fontSize: 13.5, color: Color(0xFF4B5563), height: 1.4),
                  ),
                  const SizedBox(height: 14),
                  ..._cancelReasons.map((reason) {
                    final isSelected = selectedReason == reason;
                    return InkWell(
                      onTap: () {
                        setDialogState(() {
                          selectedReason = reason;
                        });
                      },
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        decoration: BoxDecoration(
                          color: isSelected ? const Color(0xFFFEE2E2) : const Color(0xFFF9FAFB),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: isSelected ? const Color(0xFFDC2626) : const Color(0xFFE5E7EB),
                            width: isSelected ? 1.5 : 1.0,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              isSelected
                                  ? Icons.radio_button_checked_rounded
                                  : Icons.radio_button_off_rounded,
                              size: 20,
                              color: isSelected ? const Color(0xFFDC2626) : const Color(0xFF6B7280),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                reason,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                                  color: isSelected ? const Color(0xFF991B1B) : const Color(0xFF1F2937),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text(
                  "Go Back",
                  style: TextStyle(color: Color(0xFF6B7280), fontWeight: FontWeight.w700),
                ),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFDC2626),
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: const Color(0xFFFCA5A5),
                  disabledForegroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: selectedReason == null
                    ? null
                    : () => Navigator.of(ctx).pop(selectedReason),
                child: const Text(
                  "Cancel Order",
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ],
          );
        },
      ),
    );
    if (chosenReason == null || chosenReason.isEmpty || !mounted) return;

    setState(() {
      _isCancelling = true;
      _errorMessage = null;
    });

    try {
      final prefs = await SharedPreferences.getInstance();
      final pId = prefs.getString('d_id') ?? prefs.getString('partner_id') ?? '';
      final res = await http
          .post(
            ApiConfig.orderCancel,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'order_id': widget.orderId,
              'cancelled_by': 'partner',
              'cancel_reason': chosenReason,
              'partner_id': pId,
            }),
          )
          .timeout(const Duration(seconds: 8));

      final data = jsonDecode(res.body);
      if (res.statusCode == 200 && data['success'] == true) {
        _statusCheckTimer?.cancel();
        DeliveryPartnerPriceRangeDialog.clearDismissedForAutoOpen(widget.orderId);
        await prefs.remove('partner_active_order_id');
        await prefs.remove('active_order_id');
        await prefs.remove('active_order_status');
        await prefs.remove('active_order_customer_name');
        await prefs.remove('active_order_customer_phone');
        await prefs.remove('active_order_customer_address');
        await prefs.remove('active_order_item');
        await prefs.remove('active_order_budget');
        await prefs.remove('active_order_bill_sent');
        await prefs.remove('active_order_food_purchased');
        await prefs.remove('active_order_partner_accepted');
        await prefs.remove('active_order_restaurant');
        await prefs.remove('active_order_grand_total');
        await prefs.setString('order_${widget.orderId}_status', 'cancelled');

        final curDeclined = prefs.getStringList('partner_declined_order_ids') ?? [];
        if (!curDeclined.contains(widget.orderId)) {
          curDeclined.add(widget.orderId);
          await prefs.setStringList('partner_declined_order_ids', curDeclined);
        }

        AlarmService.silenceOrder(widget.orderId);
        AlarmService.stopAlarm();
        AppNotificationService.cancelNotification(999);

        if (mounted) {
          Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const DeliveryHomePage()),
            (route) => false,
          );
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                "Order #${widget.orderId} cancelled successfully.",
                style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.white),
              ),
              backgroundColor: const Color(0xFFDC2626),
              duration: const Duration(seconds: 3),
            ),
          );
        }
      } else {
        if (mounted) {
          setState(() {
            _isCancelling = false;
            _errorMessage = data['error']?.toString() ?? 'Could not cancel order. Please try again.';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isCancelling = false;
          _errorMessage = 'Network error while cancelling order: $e';
        });
      }
    }
  }

  Future<void> _sendPriceRange() async {
    final rangeText = _priceRangeController.text.trim();
    if (rangeText.isEmpty) {
      setState(() {
        _errorMessage = 'Please enter estimated price range';
      });
      return;
    }

    setState(() {
      _isSending = true;
      _errorMessage = null;
    });

    try {
      final res = await http.post(
        ApiConfig.orderSendPriceRange,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': widget.orderId,
          'price_range': rangeText,
        }),
      ).timeout(const Duration(seconds: 6));

      if (res.statusCode == 200) {
        if (mounted) {
          setState(() {
            _isSending = false;
            _isSent = true;
          });
          _startPollingCustomerResponse();
        }
      } else {
        if (mounted) {
          setState(() {
            _isSending = false;
            _errorMessage = 'Failed to send price range. Please try again.';
          });
        }
      }
    } catch (e) {
      debugPrint('Error sending price range: $e');
      if (mounted) {
        setState(() {
          _isSending = false;
          _errorMessage = 'Network error: $e';
        });
      }
    }
  }

  void _startPollingCustomerResponse() {
    _statusCheckTimer?.cancel();
    _pollTickCount = 0;
    _statusCheckTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      _pollTickCount++;
      // Instant updates via Socket.IO; poll every 2s if socket drops, or 10s safety check
      if (SocketService.instance.isConnected && (_pollTickCount % 5 != 0)) {
        return;
      }
      await _checkCustomerResponseOnce();
    });
  }

  Future<void> _checkCustomerResponseOnce() async {
    if (_isCheckingStatusOnce || _isCustomerAccepted || _isHandlingExit) return;
    _isCheckingStatusOnce = true;
    try {
      final res = await http
          .get(ApiConfig.orderById(widget.orderId))
          .timeout(const Duration(seconds: 3));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final order = data['order'];
        if (order is Map) {
          await _processOrderStatusSnapshot(Map<String, dynamic>.from(order));
        }
      }
    } catch (e) {
      debugPrint('Polling error: $e');
    } finally {
      _isCheckingStatusOnce = false;
    }
  }

  Future<void> _processOrderStatusSnapshot(Map<String, dynamic> order) async {
    if (_isCustomerAccepted || _isHandlingExit) return;
    final String prStatus = (order['price_range_status'] ?? '').toString().toLowerCase();
    final String ordStatus = (order['status'] ?? '').toString().toLowerCase();
    final String assignedPartnerId = (order['partner_id'] ?? '').toString().toLowerCase();
    final List declinedList = (order['declined_partners'] as List?)
        ?.map((e) => e.toString().toLowerCase().trim())
        .toList() ?? [];

    final prefs = await SharedPreferences.getInstance();
    final myPId = (prefs.getString('d_id') ?? prefs.getString('active_order_partner_id') ?? 'dp001')
        .trim()
        .toLowerCase();
    final numPart = myPId.replaceAll(RegExp(r'[^0-9]'), '');
    final numClean = numPart.replaceFirst(RegExp(r'^0+'), '');
    final assignedClean = assignedPartnerId.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '');
    final bool isSamePartner = assignedPartnerId == myPId ||
        (numClean.isNotEmpty && assignedClean.isNotEmpty && numClean == assignedClean);

    final bool isDeclinedForMe = declinedList.contains(myPId) ||
        (numClean.isNotEmpty &&
            declinedList.any((d) =>
                d.replaceAll(RegExp(r'[^0-9]'), '').replaceFirst(RegExp(r'^0+'), '') == numClean));

    if (ordStatus == 'cancelled') {
      _statusCheckTimer?.cancel();
      final notifKey = 'partner_notified_ack_dec_${widget.orderId}';
      if (prefs.getBool(notifKey) != true) {
        await prefs.setBool(notifKey, true);
        await AppNotificationService.showCustomerAckResponseNotification(
          orderId: widget.orderId,
          isAccepted: false,
          reason: order['cancel_reason'] ?? 'Order cancelled by customer',
        );
      }
      if (mounted) {
        await _handleOrderCancelledOrReassigned(
          wasReassigned: false,
          cancelReason: (order['cancel_reason'] ?? '').toString().trim(),
        );
      }
      return;
    }

    if (isDeclinedForMe ||
        (ordStatus == 'pending' && _isSent) ||
        (assignedPartnerId.isNotEmpty && !isSamePartner) ||
        (assignedPartnerId.isEmpty && ordStatus != 'accepted' && ordStatus != 'purchasing_food')) {
      _statusCheckTimer?.cancel();
      final notifKey = 'partner_notified_ack_dec_${widget.orderId}';
      if (prefs.getBool(notifKey) != true) {
        await prefs.setBool(notifKey, true);
        await AppNotificationService.showCustomerAckResponseNotification(
          orderId: widget.orderId,
          isAccepted: false,
          reason: 'Customer declined price range and requested another delivery partner',
        );
      }
      if (mounted) {
        await _handleOrderCancelledOrReassigned(wasReassigned: true);
      }
      return;
    }

    if (!_isSent) return;

    if (prStatus == 'accepted') {
      _statusCheckTimer?.cancel();
      DeliveryPartnerPriceRangeDialog.clearDismissedForAutoOpen(widget.orderId);
      final notifKey = 'partner_notified_ack_acc_${widget.orderId}';
      if (prefs.getBool(notifKey) != true) {
        await prefs.setBool(notifKey, true);
        await AppNotificationService.showCustomerAckResponseNotification(
          orderId: widget.orderId,
          isAccepted: true,
        );
      }
      if (mounted) {
        setState(() {
          _isCustomerAccepted = true;
        });
        await Future.delayed(const Duration(milliseconds: 900));
        if (mounted) {
          Navigator.of(context).pop(true);
        }
      }
    } else if (prStatus == 'rejected') {
      _statusCheckTimer?.cancel();
      final notifKey = 'partner_notified_ack_dec_${widget.orderId}';
      if (prefs.getBool(notifKey) != true) {
        await prefs.setBool(notifKey, true);
        await AppNotificationService.showCustomerAckResponseNotification(
          orderId: widget.orderId,
          isAccepted: false,
          reason: 'Customer declined this price range',
        );
      }
      if (mounted) {
        setState(() {
          _errorMessage = 'Customer declined this price range. Please call customer to renegotiate.';
          _isSent = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Please wait for customer approval before continuing."),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      },
      child: Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: Stack(
          children: [
            SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(22),
                child: _isSent ? _buildWaitingView() : _buildInputView(),
              ),
            ),
            if (!_isCustomerAccepted)
              Positioned(
                top: 8,
                right: 8,
                child: IconButton(
                  onPressed: (_isSending || _isCancelling) ? null : _closeToHome,
                  tooltip: 'Close',
                  style: IconButton.styleFrom(
                    backgroundColor: const Color(0xFFF3F4F6),
                    foregroundColor: const Color(0xFF4B5563),
                    minimumSize: const Size(36, 36),
                    padding: EdgeInsets.zero,
                  ),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildInputView() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Header
        Padding(
          padding: const EdgeInsets.only(right: 32),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF16A34A).withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.handshake_rounded,
                  color: Color(0xFF16A34A),
                  size: 26,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      "Order Accepted!",
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF1F2937),
                      ),
                    ),
                    Text(
                      "Order ID: #${widget.orderId}",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Colors.grey.shade600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        // Customer Info Card
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFFF9FAFB),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFE5E7EB)),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  const Icon(Icons.person_rounded, size: 20, color: Color(0xFF374151)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.customerName.isNotEmpty ? widget.customerName : 'Customer',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF111827),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.shopping_bag_outlined, size: 18, color: Color(0xFF6B7280)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.itemName,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: Color(0xFF4B5563),
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.location_on_outlined, size: 18, color: Color(0xFFDC2626)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _resolvedDeliveryAddress.isNotEmpty
                          ? _resolvedDeliveryAddress
                          : 'Delivery address not available',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: _resolvedDeliveryAddress.isNotEmpty
                            ? const Color(0xFF4B5563)
                            : Colors.grey.shade500,
                        height: 1.35,
                      ),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Call Customer & Chat Buttons
        Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: _makeCustomerCall,
                icon: const Icon(Icons.phone_in_talk_rounded, color: Colors.white, size: 20),
                label: Text(
                  widget.customerPhone.isNotEmpty
                      ? "Call Customer (${widget.customerPhone})"
                      : "Call Customer",
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                    fontSize: 14,
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF16A34A),
                  foregroundColor: Colors.white,
                  elevation: 0,
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            IconButton.filled(
              onPressed: _openCustomerChat,
              tooltip: "Chat with Customer",
              style: IconButton.styleFrom(
                backgroundColor: const Color(0xFFFEF3C7),
                foregroundColor: const Color(0xFFD97706),
                minimumSize: const Size(48, 48),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: const BorderSide(color: Color(0xFFFCD34D)),
                ),
              ),
              icon: const Icon(Icons.chat_bubble_rounded, size: 21),
            ),
          ],
        ),
        const SizedBox(height: 18),

        // Divider with hint
        Row(
          children: [
            Expanded(child: Divider(color: Colors.grey.shade300)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Text(
                "PRICE ACKNOWLEDGEMENT",
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: Colors.grey.shade500,
                  letterSpacing: 0.8,
                ),
              ),
            ),
            Expanded(child: Divider(color: Colors.grey.shade300)),
          ],
        ),
        const SizedBox(height: 14),

        // Price Range Input Box
        const Text(
          "Enter Price Range (₹)",
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: Color(0xFF374151),
          ),
        ),
        const SizedBox(height: 6),
        TextFormField(
          controller: _priceRangeController,
          keyboardType: TextInputType.text,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: Color(0xFF111827),
          ),
          decoration: InputDecoration(
            prefixText: "₹ ",
            prefixStyle: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: Color(0xFF16A34A),
            ),
            hintText: "e.g. 150 - 250",
            hintStyle: TextStyle(color: Colors.grey.shade400, fontSize: 14),
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            filled: true,
            fillColor: const Color(0xFFF9FAFB),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: Colors.grey.shade300),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: Color(0xFF16A34A), width: 2),
            ),
          ),
        ),
        const SizedBox(height: 10),

        // Quick Range Chips
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: _quickRanges.map((range) {
            return InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: () {
                setState(() {
                  _priceRangeController.text = range;
                });
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: _priceRangeController.text == range
                      ? const Color(0xFF16A34A).withValues(alpha: 0.15)
                      : const Color(0xFFF3F4F6),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: _priceRangeController.text == range
                        ? const Color(0xFF16A34A)
                        : const Color(0xFFE5E7EB),
                  ),
                ),
                child: Text(
                  "₹$range",
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: _priceRangeController.text == range
                        ? const Color(0xFF16A34A)
                        : const Color(0xFF4B5563),
                  ),
                ),
              ),
            );
          }).toList(),
        ),

        if (_errorMessage != null) ...[
          const SizedBox(height: 12),
          Text(
            _errorMessage!,
            style: const TextStyle(
              color: Color(0xFFDC2626),
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],

        const SizedBox(height: 20),

        // Send to Customer Button
        ElevatedButton(
          onPressed: (_isSending || _isCancelling) ? null : _sendPriceRange,
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF2563EB),
            foregroundColor: Colors.white,
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 15),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
          child: _isSending
              ? const SizedBox(
                  height: 20,
                  width: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.5,
                    valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                  ),
                )
              : const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.send_rounded, size: 18, color: Colors.white),
                    SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        "Send to Customer",
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
        const SizedBox(height: 10),

        // Cancel Order Button (for normal deliveries during acknowledgement)
        OutlinedButton.icon(
          onPressed: (_isSending || _isCancelling) ? null : _confirmAndCancelOrder,
          icon: _isCancelling
              ? const SizedBox(
                  height: 18,
                  width: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFDC2626)),
                  ),
                )
              : const Icon(Icons.cancel_outlined, size: 19, color: Color(0xFFDC2626)),
          label: Text(
            _isCancelling ? "Cancelling..." : "Cancel Order",
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: Color(0xFFDC2626),
            ),
          ),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFFDC2626),
            side: const BorderSide(color: Color(0xFFDC2626), width: 1.4),
            padding: const EdgeInsets.symmetric(vertical: 13),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildWaitingView() {
    if (_isCustomerAccepted) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF16A34A).withValues(alpha: 0.15),
              shape: BoxShape.circle,
            ),
            child: const Icon(
              Icons.check_circle_rounded,
              color: Color(0xFF16A34A),
              size: 54,
            ),
          ),
          const SizedBox(height: 16),
          const Text(
            "Customer Accepted!",
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w900,
              color: Color(0xFF111827),
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            "Opening order & bill page...",
            style: TextStyle(
              fontSize: 14,
              color: Color(0xFF6B7280),
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 20),
        Center(
          child: Stack(
            alignment: Alignment.center,
            children: [
              SizedBox(
                width: 68,
                height: 68,
                child: CircularProgressIndicator(
                  strokeWidth: 3.5,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    const Color(0xFF2563EB),
                  ),
                ),
              ),
              const Icon(
                Icons.hourglass_top_rounded,
                color: Color(0xFF2563EB),
                size: 30,
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        const Text(
          "Waiting for Customer Acknowledgement",
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w800,
            color: Color(0xFF111827),
          ),
        ),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: const Color(0xFFEFF6FF),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFBFDBFE)),
          ),
          child: Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            runSpacing: 4,
            children: [
              const Text(
                "Estimated Range Sent: ",
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF1E40AF),
                ),
              ),
              Text(
                "₹${_priceRangeController.text}",
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF1E3A8A),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(
          "Customer is reviewing the price range in their app. Once they accept, this page will automatically open the Bill page.",
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            color: Colors.grey.shade600,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 20),

        // Option to call or chat with customer again
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _isCancelling ? null : _makeCustomerCall,
                icon: const Icon(Icons.phone_rounded, size: 18, color: Color(0xFF16A34A)),
                label: const Text(
                  "Call Customer Again",
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF16A34A),
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: Color(0xFF16A34A), width: 1.5),
                  minimumSize: const Size(0, 46),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
            const SizedBox(width: 10),
            IconButton.filled(
              onPressed: _isCancelling ? null : _openCustomerChat,
              tooltip: "Chat with Customer",
              style: IconButton.styleFrom(
                backgroundColor: const Color(0xFFFEF3C7),
                foregroundColor: const Color(0xFFD97706),
                minimumSize: const Size(46, 46),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: const BorderSide(color: Color(0xFFFCD34D)),
                ),
              ),
              icon: const Icon(Icons.chat_bubble_rounded, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // Cancel Order Button while waiting for customer acknowledgement
        OutlinedButton.icon(
          onPressed: _isCancelling ? null : _confirmAndCancelOrder,
          icon: _isCancelling
              ? const SizedBox(
                  height: 18,
                  width: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFDC2626)),
                  ),
                )
              : const Icon(Icons.cancel_outlined, size: 18, color: Color(0xFFDC2626)),
          label: Text(
            _isCancelling ? "Cancelling..." : "Cancel Order",
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: Color(0xFFDC2626),
            ),
          ),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFFDC2626),
            side: const BorderSide(color: Color(0xFFDC2626), width: 1.4),
            padding: const EdgeInsets.symmetric(vertical: 12),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: 10),
          Text(
            _errorMessage!,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Color(0xFFDC2626),
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        const SizedBox(height: 14),

        // Locked notice: strictly locked until customer approves
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: const Color(0xFFF3F4F6),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFE5E7EB)),
          ),
          child: const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.lock_rounded, size: 18, color: Color(0xFF4B5563)),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  "Order & Customer Bill page is locked until customer approves the price range.",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF374151),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Popup dialog shown to the Customer when the Delivery Partner sends the estimated price range.
/// Customer can accept:
/// - Sends acknowledgement to backend
/// - Navigates customer to the Order Tracking page
class CustomerPriceRangeDialog extends StatefulWidget {
  final String orderId;
  final String partnerName;
  final String partnerPhone;
  final String? partnerPhoto;
  final String priceRange;
  final VoidCallback onAccepted;
  final VoidCallback onFindAnotherPartner;
  final VoidCallback onStopOrder;
  final VoidCallback? onDeclined;

  const CustomerPriceRangeDialog({
    super.key,
    required this.orderId,
    required this.partnerName,
    required this.partnerPhone,
    this.partnerPhoto,
    required this.priceRange,
    required this.onAccepted,
    required this.onFindAnotherPartner,
    required this.onStopOrder,
    this.onDeclined,
  });

  @override
  State<CustomerPriceRangeDialog> createState() =>
      _CustomerPriceRangeDialogState();
}

class _CustomerPriceRangeDialogState extends State<CustomerPriceRangeDialog> {
  bool _isResponding = false;

  Future<void> _respond(String action) async {
    setState(() {
      _isResponding = true;
    });

    try {
      await http.post(
        ApiConfig.orderRespondPriceRange,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'order_id': widget.orderId,
          'action': action,
        }),
      ).timeout(const Duration(seconds: 5));

      if (mounted) {
        Navigator.of(context).pop();
        if (action == 'accept') {
          widget.onAccepted();
        } else {
          widget.onDeclined?.call();
        }
      }
    } catch (e) {
      debugPrint("Error responding to price range: $e");
      if (mounted) {
        Navigator.of(context).pop();
        if (action == 'accept') {
          widget.onAccepted();
        }
      }
    }
  }

  void _showDeclineOptionsDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (optCtx) {
        bool optLoading = false;
        String? loadingAction;
        return StatefulBuilder(
          builder: (context, setOptState) {
            return Dialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
              backgroundColor: Colors.white,
              insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
              child: SingleChildScrollView(
                child: Padding(
                  padding: const EdgeInsets.all(22),
                  child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Header
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEE2E2),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Icon(Icons.do_not_disturb_on_rounded, color: Color(0xFFDC2626), size: 24),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Text(
                            "Price Range Declined",
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF111827),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      "Estimated price ₹${widget.priceRange} was declined. How would you like to proceed?",
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey.shade600,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 20),

                    // Button 1: Find Another Delivery Partner
                    ElevatedButton.icon(
                      onPressed: optLoading
                          ? null
                          : () async {
                              setOptState(() {
                                optLoading = true;
                                loadingAction = 'find_another';
                              });
                              try {
                                await http.post(
                                  ApiConfig.orderRespondPriceRange,
                                  headers: {'Content-Type': 'application/json'},
                                  body: jsonEncode({
                                    'order_id': widget.orderId,
                                    'action': 'find_another',
                                  }),
                                ).timeout(const Duration(seconds: 5));
                              } catch (e) {
                                debugPrint("Error finding another partner: $e");
                              }
                              if (context.mounted) {
                                Navigator.of(optCtx).pop(); // close decline options
                                Navigator.of(context).pop(); // close price range dialog
                                widget.onFindAnotherPartner();
                              }
                            },
                      icon: (optLoading && loadingAction == 'find_another')
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation(Colors.white)),
                            )
                          : const Icon(Icons.person_search_rounded, color: Colors.white, size: 20),
                      label: const Text(
                        "Find Another Delivery Partner",
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13.5),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF2563EB),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        elevation: 0,
                      ),
                    ),
                    const SizedBox(height: 10),

                    // Button 2: Stop Order
                    ElevatedButton.icon(
                      onPressed: optLoading
                          ? null
                          : () async {
                              setOptState(() {
                                optLoading = true;
                                loadingAction = 'stop_order';
                              });
                              try {
                                await http.post(
                                  ApiConfig.orderRespondPriceRange,
                                  headers: {'Content-Type': 'application/json'},
                                  body: jsonEncode({
                                    'order_id': widget.orderId,
                                    'action': 'stop_order',
                                  }),
                                ).timeout(const Duration(seconds: 5));
                              } catch (e) {
                                debugPrint("Error stopping order: $e");
                              }
                              if (context.mounted) {
                                Navigator.of(optCtx).pop(); // close decline options
                                Navigator.of(context).pop(); // close price range dialog
                                widget.onStopOrder();
                              }
                            },
                      icon: (optLoading && loadingAction == 'stop_order')
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation(Colors.white)),
                            )
                          : const Icon(Icons.highlight_off_rounded, color: Colors.white, size: 20),
                      label: const Text(
                        "Stop Order",
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13.5),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFDC2626),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        elevation: 0,
                      ),
                    ),
                    const SizedBox(height: 10),

                    // Button 3: Cancel (Go back to Delivery Partner Acknowledgement popup)
                    OutlinedButton(
                      onPressed: optLoading
                          ? null
                          : () {
                              Navigator.of(optCtx).pop(); // closes only this options modal
                            },
                      style: OutlinedButton.styleFrom(
                        side: BorderSide(color: Colors.grey.shade300, width: 1.2),
                        padding: const EdgeInsets.symmetric(vertical: 13),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      ),
                      child: Text(
                        "Cancel",
                        style: TextStyle(
                          color: Colors.grey.shade700,
                          fontWeight: FontWeight.w700,
                          fontSize: 13.5,
                        ),
                      ),
                    ),
                  ],
                ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _callPartner() async {
    await PhoneCallService.callNumber(
      context,
      widget.partnerPhone,
      emptyMessage: 'Delivery partner contact number not available yet',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Top Badge
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: const Color(0xFFFCD34D)),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.bolt_rounded, size: 16, color: Color(0xFFD97706)),
                    SizedBox(width: 4),
                    Text(
                      "Delivery Partner Acknowledgement",
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF92400E),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),

            // Title
            const Text(
              "Estimated Price Range",
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w900,
                color: Color(0xFF111827),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              "Your delivery partner has reviewed your order and estimated the following price range:",
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: Colors.grey.shade600,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 18),

            // Price Range Highlight Card
            Container(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFF0FDF4), Color(0xFFDCFCE7)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xFF86EFAC), width: 1.5),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF16A34A).withValues(alpha: 0.08),
                    blurRadius: 10,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                children: [
                  const Text(
                    "ESTIMATED BUDGET",
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF15803D),
                      letterSpacing: 1.0,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    "₹ ${widget.priceRange}",
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w900,
                      color: Color(0xFF14532D),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Partner details row
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF9FAFB),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFE5E7EB)),
              ),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 20,
                    backgroundColor: const Color(0xFF16A34A).withValues(alpha: 0.15),
                    backgroundImage: (widget.partnerPhoto != null && widget.partnerPhoto!.isNotEmpty)
                        ? ResizeImage(NetworkImage(widget.partnerPhoto!), width: 120)
                        : null,
                    child: (widget.partnerPhoto == null || widget.partnerPhoto!.isEmpty)
                        ? const Icon(Icons.two_wheeler_rounded, color: Color(0xFF16A34A), size: 22)
                        : null,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.partnerName.isNotEmpty ? widget.partnerName : 'Delivery Partner',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF111827),
                          ),
                        ),
                        const Text(
                          "Ready to purchase items",
                          style: TextStyle(fontSize: 12, color: Color(0xFF6B7280)),
                        ),
                      ],
                    ),
                  ),
                  if (widget.partnerPhone.isNotEmpty)
                    IconButton(
                      icon: const Icon(Icons.phone_rounded, color: Color(0xFF16A34A)),
                      onPressed: _callPartner,
                      tooltip: "Call Partner",
                    ),
                ],
              ),
            ),
            const SizedBox(height: 22),

            // Action Buttons
            ElevatedButton(
              onPressed: _isResponding ? null : () => _respond('accept'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF16A34A),
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              child: _isResponding
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                      ),
                    )
                  : const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.check_circle_rounded, color: Colors.white, size: 20),
                        SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            "Accept & Track Order",
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
            const SizedBox(height: 8),

            TextButton(
              onPressed: _isResponding ? null : _showDeclineOptionsDialog,
              child: Text(
                "Decline Price Range",
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: Colors.grey.shade600,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  }
}
