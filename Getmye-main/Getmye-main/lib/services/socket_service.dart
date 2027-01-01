import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import '../api_config.dart';
import 'alarm_service.dart';

/// Singleton Socket.IO client service for real-time order, tracking, and chat events.
class SocketService {
  SocketService._();
  static final SocketService instance = SocketService._();

  io.Socket? _socket;
  bool _isConnected = false;
  String? _currentBaseUrl;

  String? _joinedPartnerId;
  String? _joinedCustomerId;
  String? _joinedCustomerPhone;
  final Set<String> _joinedOrderIds = <String>{};
  String? _joinedTrackingPartnerId;

  bool get isConnected => _isConnected || (_socket?.connected ?? false);
  String? get joinedPartnerId => _joinedPartnerId;

  final StreamController<bool> _connectionController =
      StreamController<bool>.broadcast();
  final StreamController<Map<String, dynamic>> _partnerNewOrderController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _partnerOrderUnassignedController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _partnerOrderCancelledController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _orderStatusUpdatedController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _orderMessageController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _trackingUpdatedController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _partnerAvailableController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _offerStockUpdatedController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _adminNotificationController =
      StreamController<Map<String, dynamic>>.broadcast();

  Stream<bool> get onConnectionChanged => _connectionController.stream;
  Stream<Map<String, dynamic>> get onPartnerNewOrder =>
      _partnerNewOrderController.stream;
  Stream<Map<String, dynamic>> get onPartnerOrderUnassigned =>
      _partnerOrderUnassignedController.stream;
  Stream<Map<String, dynamic>> get onPartnerOrderCancelled =>
      _partnerOrderCancelledController.stream;
  Stream<Map<String, dynamic>> get onOrderStatusUpdated =>
      _orderStatusUpdatedController.stream;
  Stream<Map<String, dynamic>> get onOrderMessage =>
      _orderMessageController.stream;
  Stream<Map<String, dynamic>> get onTrackingUpdated =>
      _trackingUpdatedController.stream;
  Stream<Map<String, dynamic>> get onCustomerPartnerAvailable =>
      _partnerAvailableController.stream;
  Stream<Map<String, dynamic>> get onOfferStockUpdated =>
      _offerStockUpdatedController.stream;
  Stream<Map<String, dynamic>> get onCustomerAdminNotification =>
      _adminNotificationController.stream;

  void _ensureInitialized() {
    final targetUrl = ApiConfig.baseUrl;
    if (_socket != null && _currentBaseUrl == targetUrl) {
      if (!_socket!.connected) {
        _socket!.connect();
      }
      return;
    }

    _disposeSocketOnly();
    _currentBaseUrl = targetUrl;

    final socket = io.io(
      targetUrl,
      io.OptionBuilder()
          .setTransports(['websocket', 'polling'])
          .enableAutoConnect()
          .enableReconnection()
          .setReconnectionDelay(500)
          .setReconnectionDelayMax(3000)
          .setTimeout(8000)
          .build(),
    );

    socket.onConnect((_) {
      _isConnected = true;
      _connectionController.add(true);
      AlarmService.setSocketConnected(true);
      _rejoinAllRooms();
      debugPrint('🔌 [SocketService] Connected to $targetUrl');
    });

    socket.onReconnect((_) {
      _isConnected = true;
      _connectionController.add(true);
      AlarmService.setSocketConnected(true);
      _rejoinAllRooms();
      debugPrint('🔌 [SocketService] Reconnected to $targetUrl');
    });

    socket.onDisconnect((_) {
      _isConnected = false;
      _connectionController.add(false);
      AlarmService.setSocketConnected(false);
      debugPrint('🔌 [SocketService] Disconnected');
    });

    socket.onConnectError((err) {
      _isConnected = false;
      _connectionController.add(false);
      AlarmService.setSocketConnected(false);
      debugPrint('⚠️ [SocketService] Connect error: $err');
    });

    socket.on('partner:new_order', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _partnerNewOrderController.add(map);
    });

    socket.on('partner:order_unassigned', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _partnerOrderUnassignedController.add(map);
    });

    socket.on('partner:order_cancelled', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _partnerOrderCancelledController.add(map);
    });

    socket.on('order:status_updated', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _orderStatusUpdatedController.add(map);
    });

    socket.on('order:message', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _orderMessageController.add(map);
    });

    socket.on('tracking:location_updated', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _trackingUpdatedController.add(map);
    });

    socket.on('customer:partner_available', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _partnerAvailableController.add(map);
    });

    socket.on('offer_stock:updated', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _offerStockUpdatedController.add(map);
    });

    socket.on('customer:admin_notification', (data) {
      final map = _toMap(data);
      if (map.isNotEmpty) _adminNotificationController.add(map);
    });

    _socket = socket;
    socket.connect();
  }

  Map<String, dynamic> _toMap(dynamic data) {
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    return {};
  }

  void _rejoinAllRooms() {
    final socket = _socket;
    if (socket == null || !isConnected) return;

    if (_joinedPartnerId != null && _joinedPartnerId!.isNotEmpty) {
      socket.emit('join_partner', {'partnerId': _joinedPartnerId});
    }
    if ((_joinedCustomerId != null && _joinedCustomerId!.isNotEmpty) ||
        (_joinedCustomerPhone != null && _joinedCustomerPhone!.isNotEmpty)) {
      socket.emit('join_customer', {
        'userId': _joinedCustomerId ?? '',
        'phone': _joinedCustomerPhone ?? '',
      });
    }
    for (final orderId in _joinedOrderIds) {
      if (orderId.isNotEmpty) {
        socket.emit('join_order', {'orderId': orderId});
      }
    }
    if (_joinedTrackingPartnerId != null &&
        _joinedTrackingPartnerId!.isNotEmpty) {
      socket.emit('join_tracking_partner', {
        'partnerId': _joinedTrackingPartnerId,
      });
    }
  }

  Future<void> syncFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final bool isLoggedIn = prefs.getBool('is_logged_in') ?? false;
      final String accountType = prefs.getString('account_type') ?? 'customer';
      final String pId =
          (prefs.getString('d_id') ??
                  prefs.getString('partner_id') ??
                  prefs.getString('active_order_partner_id') ??
                  '')
              .trim();
      final bool isOnline = prefs.getBool('d_is_online') ?? true;

      if (!isLoggedIn && pId.isEmpty) {
        return;
      }

      _ensureInitialized();

      if (accountType == 'partner' && pId.isNotEmpty && isOnline) {
        joinPartner(pId);
      } else if (_joinedPartnerId != null && _joinedPartnerId!.isNotEmpty) {
        leavePartner(_joinedPartnerId!);
      }

      final String userId =
          (prefs.getString('user_id') ?? prefs.getString('mobile_number') ?? '')
              .trim();
      final String phone = (prefs.getString('mobile_number') ?? '').trim();
      if (userId.isNotEmpty || phone.isNotEmpty) {
        joinCustomer(userId: userId, phone: phone);
      }

      final String? activeOrderId = prefs.getString('active_order_id');
      if (activeOrderId != null && activeOrderId.trim().isNotEmpty) {
        joinOrder(activeOrderId.trim());
      }

      final String? trackingPartner =
          prefs.getString('active_order_partner_id');
      if (accountType != 'partner' &&
          trackingPartner != null &&
          trackingPartner.trim().isNotEmpty) {
        joinTrackingPartner(trackingPartner.trim());
      }
    } catch (e) {
      debugPrint('⚠️ [SocketService] syncFromPrefs error: $e');
    }
  }

  void joinPartner(String partnerId) {
    final clean = partnerId.trim();
    if (clean.isEmpty) return;
    _ensureInitialized();
    if (_joinedPartnerId != null &&
        _joinedPartnerId!.isNotEmpty &&
        _joinedPartnerId != clean) {
      _socket?.emit('leave_partner', {'partnerId': _joinedPartnerId});
    }
    _joinedPartnerId = clean;
    if (isConnected) {
      _socket?.emit('join_partner', {'partnerId': clean});
    }
  }

  void leavePartner(String partnerId) {
    final clean = partnerId.trim();
    if (clean.isEmpty) return;
    if (_joinedPartnerId == clean) {
      _joinedPartnerId = null;
    }
    if (isConnected) {
      _socket?.emit('leave_partner', {'partnerId': clean});
    }
  }

  void joinCustomer({required String userId, String phone = ''}) {
    final u = userId.trim();
    final p = phone.trim();
    if (u.isEmpty && p.isEmpty) return;
    _ensureInitialized();
    _joinedCustomerId = u;
    _joinedCustomerPhone = p;
    if (isConnected) {
      _socket?.emit('join_customer', {'userId': u, 'phone': p});
    }
  }

  void joinOrder(String orderId) {
    final clean = orderId.trim().toUpperCase();
    if (clean.isEmpty) return;
    _ensureInitialized();
    final bool isNew = _joinedOrderIds.add(clean);
    if (isConnected && (isNew || _socket?.connected == true)) {
      _socket?.emit('join_order', {'orderId': clean});
    }
  }

  void leaveOrder(String orderId) {
    final clean = orderId.trim().toUpperCase();
    if (clean.isEmpty) return;
    _joinedOrderIds.remove(clean);
    if (isConnected) {
      _socket?.emit('leave_order', {'orderId': clean});
    }
  }

  void joinTrackingPartner(String partnerId) {
    final clean = partnerId.trim();
    if (clean.isEmpty) return;
    _ensureInitialized();
    final bool changed = _joinedTrackingPartnerId != clean;
    _joinedTrackingPartnerId = clean;
    if (isConnected && changed) {
      _socket?.emit('join_tracking_partner', {'partnerId': clean});
    }
  }

  /// Sends live GPS coordinates directly over the open WebSocket for instant
  /// (~20ms) delivery to the customer map. Returns true if emitted via socket.
  bool emitTrackingUpdate({
    required String partnerId,
    String? orderId,
    required double latitude,
    required double longitude,
    double heading = 0.0,
    double speed = 0.0,
    String status = 'in_transit',
    bool isOnline = true,
    bool forceDb = false,
  }) {
    final clean = partnerId.trim();
    if (clean.isEmpty || !isConnected) return false;
    final payload = <String, dynamic>{
      'partner_id': clean,
      'order_id': orderId,
      'latitude': latitude,
      'longitude': longitude,
      'heading': heading,
      'speed': speed,
      'status': status,
      'is_online': isOnline,
      'force_db': forceDb,
    };
    _socket?.emit('tracking:update', payload);
    return true;
  }

  void emitHeartbeat(String partnerId, {double? latitude, double? longitude}) {
    final clean = partnerId.trim();
    if (clean.isEmpty || !isConnected) return;
    final payload = <String, dynamic>{'partnerId': clean};
    if (latitude != null && longitude != null) {
      payload['latitude'] = latitude;
      payload['longitude'] = longitude;
    }
    _socket?.emit('partner:heartbeat', payload);
  }

  void _disposeSocketOnly() {
    try {
      _socket?.dispose();
    } catch (_) {}
    _socket = null;
    _isConnected = false;
  }
}
