import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import '../config/api_config.dart';
import '../theme/admin_theme.dart';
import '../widgets/env_switcher_button.dart';

class OrdersManagementPage extends StatefulWidget {
  final ValueNotifier<Map<String, dynamic>>? timeframeSignal;
  const OrdersManagementPage({this.timeframeSignal, super.key});

  @override
  State<OrdersManagementPage> createState() => _OrdersManagementPageState();
}

class _OrdersManagementPageState extends State<OrdersManagementPage> {
  List<dynamic> orders = [];
  int _todayOrdersCount = 0;
  int _todayRemainingCount = 0;
  int _todayDeliveredCount = 0;
  int _todayCancelledCount = 0;
  int _weeklyOrdersCount = 0;
  int _monthlyOrdersCount = 0;
  int _totalOrdersAllTimeCount = 0;
  int _visibleLimit = 25;
  String? _fetchError;
  bool isLoading = true;
  String selectedSide = 'today'; // 'today', 'week', 'month', 'total'
  String selectedFilter = 'all';
  String selectedDeliveredType = 'all'; // 'all', 'regular', 'offer'
  String searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  final Set<String> _expandedOrderIds = {};
  int _regularVisibleLimit = 25;
  int _offerVisibleLimit = 25;

  int get todayOrdersCount => _todayOrdersCount;
  int get todayRemainingCount => _todayRemainingCount;
  int get todayDeliveredCount => _todayDeliveredCount;
  int get todayCancelledCount => _todayCancelledCount;
  int get weeklyOrdersCount => _weeklyOrdersCount;
  int get monthlyOrdersCount => _monthlyOrdersCount;
  int get totalOrdersAllTimeCount => _totalOrdersAllTimeCount;

  static const Set<String> _remainingStatuses = {
    'accepted',
    'queued_accepted',
    'purchasing_food',
    'bill_sent',
    'picked_up',
    'in_transit',
  };

  String _orderStatus(dynamic ord) {
    return (ord is Map ? (ord['status'] ?? '') : '').toString().toLowerCase();
  }

  bool _isOfferOrder(dynamic ord) {
    if (ord is! Map) return false;
    final isWelcome = ord['is_welcome_offer'];
    if (isWelcome == true || isWelcome?.toString().toLowerCase() == 'true') {
      return true;
    }
    final orderType = (ord['order_type'] ?? '').toString().toLowerCase();
    if (orderType == 'welcome_offer') return true;
    final itemName = (ord['item_name'] ?? '').toString().toLowerCase();
    if (RegExp(r'welcome\s*offer|crushing\s*offer').hasMatch(itemName)) {
      return true;
    }
    return false;
  }

  bool _isPartnerAccepted(dynamic ord) {
    if (ord is! Map) return false;
    final acceptedAt = _parseTimestamp(ord['accepted_at']);
    if (acceptedAt != null) return true;

    final status = _orderStatus(ord);
    if (_remainingStatuses.contains(status) || status == 'delivered') {
      return true;
    }

    final partnerId = (ord['partner_id'] ?? '').toString().trim();
    final partnerName = (ord['partner_name'] ?? '').toString().trim();
    return partnerId.isNotEmpty &&
        partnerId.toLowerCase() != 'null' &&
        partnerName.isNotEmpty &&
        partnerName.toLowerCase() != 'null';
  }

  @override
  void initState() {
    super.initState();
    final initialTf = widget.timeframeSignal?.value['timeframe']?.toString();
    if (initialTf != null && initialTf.isNotEmpty) {
      selectedSide = initialTf;
    }
    widget.timeframeSignal?.addListener(_onTimeframeSignal);
    fetchOrders();
  }

  void _onTimeframeSignal() {
    final tf = widget.timeframeSignal?.value['timeframe']?.toString();
    if (tf == null || tf.isEmpty || !mounted) return;
    setState(() {
      selectedSide = tf;
      selectedFilter = 'all';
      selectedDeliveredType = 'all';
      _visibleLimit = 25;
      _regularVisibleLimit = 25;
      _offerVisibleLimit = 25;
    });
    fetchOrders();
  }

  @override
  void dispose() {
    widget.timeframeSignal?.removeListener(_onTimeframeSignal);
    _searchController.dispose();
    super.dispose();
  }

  Future<void> fetchOrders() async {
    setState(() {
      isLoading = true;
      _fetchError = null;
    });
    try {
      final timeframe = selectedSide == 'total' ? null : selectedSide;
      // Fetch active, delivered, and recent cancelled orders in parallel with bounded limits
      // so large volumes of unassigned cancelled orders never stall the browser.
      final responses = await Future.wait([
        http
            .get(AdminApiConfig.ordersAll(status: 'accepted', timeframe: timeframe, limit: 1000))
            .timeout(const Duration(seconds: 10)),
        http
            .get(AdminApiConfig.ordersAll(status: 'delivered', timeframe: timeframe, limit: 1000))
            .timeout(const Duration(seconds: 10)),
        http
            .get(AdminApiConfig.ordersAll(status: 'cancelled', timeframe: timeframe, limit: 500))
            .timeout(const Duration(seconds: 10)),
      ]);

      final Map<String, dynamic> byId = {};
      bool anySuccess = false;
      for (final res in responses) {
        if (res.statusCode == 200) {
          anySuccess = true;
          final decoded = json.decode(res.body);
          if (decoded is Map<String, dynamic> && decoded['orders'] is List) {
            for (final raw in (decoded['orders'] as List)) {
              if (raw is Map && _isPartnerAccepted(raw)) {
                final id = (raw['order_id'] ?? raw['_id'] ?? '').toString();
                if (id.isNotEmpty) byId[id] = raw;
              }
            }
          }
        }
      }

      if (!mounted) return;
      if (!anySuccess) {
        setState(() => _fetchError = 'Server returned an error. Tap refresh to retry.');
        return;
      }

      final acceptedOrders = byId.values.toList()
        ..sort((a, b) {
          final da = _parseTimestamp(a['created_at']) ?? DateTime.fromMillisecondsSinceEpoch(0);
          final db = _parseTimestamp(b['created_at']) ?? DateTime.fromMillisecondsSinceEpoch(0);
          return db.compareTo(da);
        });

      orders = acceptedOrders;
      _visibleLimit = 25;

      if (selectedSide == 'today') {
        _todayOrdersCount = acceptedOrders.length;
        _todayRemainingCount = acceptedOrders
            .where((o) => _remainingStatuses.contains(_orderStatus(o)))
            .length;
        _todayDeliveredCount = acceptedOrders
            .where((o) => _orderStatus(o) == 'delivered')
            .length;
        _todayCancelledCount = acceptedOrders
            .where((o) => _orderStatus(o) == 'cancelled')
            .length;
      } else if (selectedSide == 'week') {
        _weeklyOrdersCount = acceptedOrders.length;
      } else if (selectedSide == 'month') {
        _monthlyOrdersCount = acceptedOrders.length;
      } else if (selectedSide == 'total') {
        _totalOrdersAllTimeCount = acceptedOrders.length;
      }
    } catch (e) {
      if (mounted) {
        setState(() => _fetchError = 'Request timed out or server unreachable.');
      }
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  Future<void> _confirmAndDeleteOrder(String orderId) async {
    final selectedAction = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Icon(Icons.swap_horiz_rounded, color: AdminColors.primaryDark),
            const SizedBox(width: 8),
            Expanded(child: Text('Update Order #$orderId')),
          ],
        ),
        content: const Text(
          'Choose a category for this order. The order will remain in the database and move to the selected category.',
          style: TextStyle(fontSize: 13, color: AdminColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: const Text('Back'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AdminColors.success,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx, 'delivered'),
            child: const Text('Delivered'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AdminColors.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx, 'cancelled'),
            child: const Text('Cancelled'),
          ),
        ],
      ),
    );

    if (selectedAction == null) return;

    try {
      final http.Response res;
      if (selectedAction == 'delivered') {
        res = await http
            .post(
              AdminApiConfig.orderUpdateStatus,
              headers: {'Content-Type': 'application/json'},
              body: json.encode({
                'order_id': orderId,
                'status': 'delivered',
              }),
            )
            .timeout(const Duration(seconds: 8));
      } else {
        res = await http
            .post(
              AdminApiConfig.orderCancel,
              headers: {'Content-Type': 'application/json'},
              body: json.encode({
                'order_id': orderId,
                'cancelled_by': 'admin',
                'cancel_reason': 'Cancelled by admin',
              }),
            )
            .timeout(const Duration(seconds: 8));
      }

      if (!mounted) return;
      if (res.statusCode == 200) {
        final label = selectedAction == 'delivered' ? 'Delivered' : 'Cancelled';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Order #$orderId added to $label'),
            backgroundColor: AdminColors.success,
          ),
        );
        await fetchOrders();
      } else {
        String errMsg = 'HTTP ${res.statusCode}';
        try {
          final decoded = json.decode(res.body);
          if (decoded is Map && decoded['error'] != null) {
            errMsg = decoded['error'].toString();
          }
        } catch (_) {}
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to update order: $errMsg'),
            backgroundColor: AdminColors.danger,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Action failed: Server unreachable (${AdminApiConfig.baseUrl})'),
          backgroundColor: AdminColors.danger,
        ),
      );
    }
  }

  bool _matchesSearch(dynamic ord) {
    if (searchQuery.trim().isEmpty) return true;
    final q = searchQuery.toLowerCase().trim();
    final id = (ord['order_id'] ?? '').toString().toLowerCase();
    final customer = (ord['customer_name'] ?? '').toString().toLowerCase();
    final phone = (ord['customer_phone'] ?? '').toString().toLowerCase();
    final item = (ord['item_name'] ?? '').toString().toLowerCase();
    final partner = (ord['partner_name'] ?? '').toString().toLowerCase();
    return id.contains(q) || customer.contains(q) || phone.contains(q) || item.contains(q) || partner.contains(q);
  }

  List<dynamic> get deliveredOrders {
    return orders.where((ord) => _orderStatus(ord) == 'delivered' && _matchesSearch(ord)).toList();
  }

  List<dynamic> get regularDeliveredOrders {
    return deliveredOrders.where((ord) => !_isOfferOrder(ord)).toList();
  }

  List<dynamic> get offerDeliveredOrders {
    return deliveredOrders.where((ord) => _isOfferOrder(ord)).toList();
  }

  double _orderAmount(dynamic ord) {
    if (ord is! Map) return 0;
    final raw = ord['grand_total'] ?? ord['budget'] ?? 0;
    if (raw is num) return raw.toDouble();
    return double.tryParse(raw.toString()) ?? 0;
  }

  double _sumOrderAmounts(List<dynamic> list) {
    return list.fold<double>(0, (sum, ord) => sum + _orderAmount(ord));
  }

  String _formatRupees(double amount) {
    if (amount == amount.roundToDouble()) {
      return NumberFormat('#,##,##0', 'en_IN').format(amount.round());
    }
    return NumberFormat('#,##,##0.##', 'en_IN').format(amount);
  }

  List<dynamic> get filteredOrders {
    if (selectedFilter == 'delivered') {
      if (selectedDeliveredType == 'regular') return regularDeliveredOrders;
      if (selectedDeliveredType == 'offer') return offerDeliveredOrders;
      return deliveredOrders;
    }

    final statusFiltered = orders.where((ord) {
      if (selectedFilter == 'all') return true;
      final status = _orderStatus(ord);
      if (selectedFilter == 'remaining' || selectedFilter == 'accepted') {
        return _remainingStatuses.contains(status);
      }
      return status == selectedFilter;
    });

    return statusFiltered.where(_matchesSearch).toList();
  }

  String _formatDate(dynamic timestamp) {
    if (timestamp == null) return '';
    try {
      final dt = DateTime.parse(timestamp.toString()).toLocal();
      return DateFormat('dd MMM, hh:mm a').format(dt);
    } catch (_) {
      return '';
    }
  }

  DateTime? _parseTimestamp(dynamic timestamp) {
    if (timestamp == null) return null;
    try {
      return DateTime.parse(timestamp.toString()).toLocal();
    } catch (_) {
      return null;
    }
  }

  String _formatDetailedTime(DateTime? dt) {
    if (dt == null) return 'Pending';
    return DateFormat('hh:mm:ss a • dd MMM').format(dt);
  }

  String _formatDuration(Duration duration) {
    if (duration.isNegative) return '0s';
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    if (hours > 0) return '${hours}h ${minutes}m ${seconds}s';
    if (minutes > 0) return '${minutes}m ${seconds}s';
    return '${seconds}s';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AdminColors.background,
      appBar: AppBar(
        title: const Text('Live Customer Orders Management'),
        actions: [
          EnvSwitcherButton(onEnvironmentChanged: fetchOrders),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Refresh orders',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: fetchOrders,
          ),
          const SizedBox(width: 8),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(color: AdminColors.border, height: 1),
        ),
      ),
      body: RefreshIndicator(
        color: AdminColors.primary,
        onRefresh: fetchOrders,
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 1. Period Tab Switcher (Today | This Week | This Month | All-Time)
                  Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AdminColors.border),
                    ),
                    padding: const EdgeInsets.all(4),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _buildTimeframeTab(
                            id: 'today',
                            label: 'Today',
                            count: todayOrdersCount,
                            icon: Icons.today_rounded,
                            activeColor: AdminColors.primaryDark,
                            badgeBg: AdminColors.primaryLight,
                          ),
                          const SizedBox(width: 4),
                          _buildTimeframeTab(
                            id: 'week',
                            label: 'This Week',
                            count: weeklyOrdersCount,
                            icon: Icons.date_range_rounded,
                            activeColor: const Color(0xFF2563EB),
                            badgeBg: const Color(0xFFEFF6FF),
                          ),
                          const SizedBox(width: 4),
                          _buildTimeframeTab(
                            id: 'month',
                            label: 'This Month',
                            count: monthlyOrdersCount,
                            icon: Icons.calendar_month_rounded,
                            activeColor: const Color(0xFF7C3AED),
                            badgeBg: const Color(0xFFF5F3FF),
                          ),
                          const SizedBox(width: 4),
                          _buildTimeframeTab(
                            id: 'total',
                            label: 'All-Time',
                            count: totalOrdersAllTimeCount,
                            icon: Icons.inventory_2_rounded,
                            activeColor: const Color(0xFF0F766E),
                            badgeBg: const Color(0xFFF0FDFA),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 2. Today's Orders Summary Bar with "Remaining Orders" Showcase
                  if (selectedSide == 'today') ...[
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AdminColors.border),
                        boxShadow: const [
                          BoxShadow(color: Color(0x04000000), blurRadius: 8, offset: Offset(0, 3)),
                        ],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(7),
                                    decoration: BoxDecoration(
                                      color: AdminColors.primaryLight,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Icon(Icons.speed_rounded, color: AdminColors.primaryDark, size: 18),
                                  ),
                                  const SizedBox(width: 8),
                                  const Text(
                                    "Today's Live Order Pipeline",
                                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AdminColors.textPrimary),
                                  ),
                                ],
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                decoration: BoxDecoration(
                                  color: todayRemainingCount > 0 ? const Color(0xFFFEF3C7) : const Color(0xFFDCFCE7),
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: todayRemainingCount > 0 ? const Color(0xFFFCD34D) : const Color(0xFF86EFAC),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    CircleAvatar(
                                      radius: 4,
                                      backgroundColor: todayRemainingCount > 0 ? const Color(0xFFD97706) : const Color(0xFF16A34A),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      todayRemainingCount > 0
                                          ? '$todayRemainingCount Orders Remaining'
                                          : 'All Orders Delivered',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w800,
                                        color: todayRemainingCount > 0 ? const Color(0xFFB45309) : const Color(0xFF15803D),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          Row(
                            children: [
                              _buildMiniMetric(
                                title: "Today Placed",
                                value: '$todayOrdersCount',
                                icon: Icons.receipt_long_rounded,
                                color: AdminColors.primaryDark,
                                bgColor: AdminColors.primaryLight,
                              ),
                              const SizedBox(width: 10),
                              _buildMiniMetric(
                                title: "Remaining Active",
                                value: '$todayRemainingCount',
                                icon: Icons.pending_actions_rounded,
                                color: const Color(0xFFB45309),
                                bgColor: const Color(0xFFFEF3C7),
                                isHighlighted: true,
                              ),
                              const SizedBox(width: 10),
                              _buildMiniMetric(
                                title: "Delivered",
                                value: '$todayDeliveredCount',
                                icon: Icons.check_circle_rounded,
                                color: const Color(0xFF047857),
                                bgColor: const Color(0xFFDCFCE7),
                              ),
                              const SizedBox(width: 10),
                              _buildMiniMetric(
                                title: "Cancelled",
                                value: '$todayCancelledCount',
                                icon: Icons.cancel_rounded,
                                color: AdminColors.danger,
                                bgColor: AdminColors.dangerLight,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],

                  // 3. Search Bar
                  Container(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AdminColors.border),
                    ),
                    child: TextField(
                      controller: _searchController,
                      onChanged: (val) => setState(() => searchQuery = val),
                      style: const TextStyle(fontSize: 14, color: AdminColors.textPrimary),
                      decoration: InputDecoration(
                        hintText: selectedSide == 'today'
                            ? "Search today's orders by ID, Customer Name, Mobile, Item..."
                            : 'Search all-time orders by ID, Customer, Mobile, Partner...',
                        hintStyle: const TextStyle(color: AdminColors.textMuted, fontSize: 13),
                        prefixIcon: const Icon(Icons.search_rounded, color: AdminColors.primaryDark, size: 20),
                        suffixIcon: searchQuery.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear_rounded, size: 18),
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() => searchQuery = '');
                                },
                              )
                            : null,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 4. Filter Chips
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: selectedSide == 'today'
                          ? [
                              _buildFilterChip('all', 'All Today ($todayOrdersCount)'),
                              const SizedBox(width: 8),
                              _buildFilterChip('remaining', '⏳ Remaining Orders ($todayRemainingCount)'),
                              const SizedBox(width: 8),
                              _buildFilterChip('delivered', '✅ Delivered ($todayDeliveredCount)'),
                              const SizedBox(width: 8),
                              _buildFilterChip('cancelled', '❌ Cancelled ($todayCancelledCount)'),
                            ]
                          : [
                              _buildFilterChip(
                                'all',
                                'All Orders (${selectedSide == 'week' ? weeklyOrdersCount : selectedSide == 'month' ? monthlyOrdersCount : totalOrdersAllTimeCount})',
                              ),
                              const SizedBox(width: 8),
                              _buildFilterChip('accepted', 'Accepted / In Transit'),
                              const SizedBox(width: 8),
                              _buildFilterChip('delivered', '✅ Delivered (${orders.where((o) => _orderStatus(o) == 'delivered').length})'),
                              const SizedBox(width: 8),
                              _buildFilterChip('cancelled', 'Cancelled'),
                            ],
                    ),
                  ),
                  if (selectedFilter == 'delivered') ...[
                    const SizedBox(height: 12),
                    _buildDeliveredSplitBar(),
                  ],
                  const SizedBox(height: 16),

                  // Header with Count
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        selectedSide == 'today'
                            ? "Today's Orders List (${filteredOrders.length})"
                            : selectedSide == 'week'
                                ? "This Week's Orders (${filteredOrders.length})"
                                : selectedSide == 'month'
                                    ? "This Month's Orders (${filteredOrders.length})"
                                    : 'All-Time Orders Archive (${filteredOrders.length})',
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          color: AdminColors.textPrimary,
                        ),
                      ),
                      if (isLoading)
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: AdminColors.primary),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),

                  // Orders List
                  if (_fetchError != null && orders.isEmpty)
                    Center(
                      child: Container(
                        margin: const EdgeInsets.symmetric(vertical: 24),
                        padding: const EdgeInsets.all(24),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: AdminColors.border),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.cloud_off_rounded, size: 36, color: AdminColors.danger),
                            const SizedBox(height: 10),
                            Text(
                              _fetchError!,
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 12),
                            ElevatedButton.icon(
                              onPressed: fetchOrders,
                              icon: const Icon(Icons.refresh_rounded, size: 18),
                              label: const Text('Retry'),
                            ),
                          ],
                        ),
                      ),
                    )
                  else if (isLoading && orders.isEmpty)
                    const Center(
                      child: Padding(
                        padding: EdgeInsets.all(40),
                        child: CircularProgressIndicator(color: AdminColors.primary),
                      ),
                    )
                  else if (filteredOrders.isEmpty)
                    Center(
                      child: Container(
                        margin: const EdgeInsets.symmetric(vertical: 24),
                        padding: const EdgeInsets.all(28),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: AdminColors.border),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.inventory_2_outlined, size: 36, color: AdminColors.textMuted),
                            const SizedBox(height: 10),
                            Text(
                              selectedSide == 'today' && selectedFilter == 'all' && searchQuery.trim().isEmpty
                                  ? "No Orders Placed Today"
                                  : 'No Orders Found',
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              selectedSide == 'today' && selectedFilter == 'all' && searchQuery.trim().isEmpty
                                  ? 'New orders received today will automatically appear here.'
                                  : 'No customer orders match this filter or search criteria.',
                              style: const TextStyle(fontSize: 12, color: AdminColors.textSecondary),
                            ),
                          ],
                        ),
                      ),
                    )
                  else if (selectedFilter == 'delivered' && selectedDeliveredType == 'all') ...[
                    _buildDeliveredSeparatedSection(
                      title: 'Regular Home Page Orders',
                      subtitle: 'Orders placed from the regular home page',
                      icon: Icons.home_rounded,
                      accentColor: const Color(0xFF2563EB),
                      bgColor: const Color(0xFFEFF6FF),
                      borderColor: const Color(0xFFBFDBFE),
                      sectionOrders: regularDeliveredOrders,
                      visibleLimit: _regularVisibleLimit,
                      onLoadMore: () => setState(() => _regularVisibleLimit += 25),
                      emptyText: 'No regular home page orders delivered in this period.',
                    ),
                    const SizedBox(height: 20),
                    _buildDeliveredSeparatedSection(
                      title: '0₹ Offer Page Orders',
                      subtitle: 'Orders placed from the 0₹ welcome/crushing offer page',
                      icon: Icons.local_offer_rounded,
                      accentColor: const Color(0xFFB45309),
                      bgColor: const Color(0xFFFEF3C7),
                      borderColor: const Color(0xFFFCD34D),
                      sectionOrders: offerDeliveredOrders,
                      visibleLimit: _offerVisibleLimit,
                      onLoadMore: () => setState(() => _offerVisibleLimit += 25),
                      emptyText: 'No 0₹ offer page orders delivered in this period.',
                    ),
                  ] else ...[
                    ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: filteredOrders.length > _visibleLimit ? _visibleLimit : filteredOrders.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 12),
                      itemBuilder: (context, index) {
                        final ord = filteredOrders[index];
                        return _buildOrderCard(ord);
                      },
                    ),
                    if (filteredOrders.length > _visibleLimit) ...[
                      const SizedBox(height: 16),
                      Center(
                        child: OutlinedButton.icon(
                          onPressed: () => setState(() => _visibleLimit += 25),
                          icon: const Icon(Icons.expand_more_rounded),
                          label: Text(
                            'Load More (${filteredOrders.length - _visibleLimit} remaining)',
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMiniMetric({
    required String title,
    required String value,
    required IconData icon,
    required Color color,
    required Color bgColor,
    bool isHighlighted = false,
  }) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: isHighlighted ? bgColor : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isHighlighted ? color.withValues(alpha: 0.35) : AdminColors.border,
            width: isHighlighted ? 1.5 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 13, color: color),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: isHighlighted ? color : AdminColors.textSecondary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              value,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w900,
                color: isHighlighted ? color : AdminColors.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterChip(String filter, String label) {
    final isSelected = selectedFilter == filter;
    return ChoiceChip(
      label: Text(label),
      selected: isSelected,
      onSelected: (val) {
        if (val) {
          setState(() {
            selectedFilter = filter;
            selectedDeliveredType = 'all';
            _visibleLimit = 25;
            _regularVisibleLimit = 25;
            _offerVisibleLimit = 25;
          });
        }
      },
      selectedColor: AdminColors.primary,
      backgroundColor: Colors.white,
      labelStyle: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w700,
        color: isSelected ? Colors.white : AdminColors.textSecondary,
      ),
      side: BorderSide(color: isSelected ? AdminColors.primary : AdminColors.border),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    );
  }

  Widget _buildDeliveredSplitBar() {
    final totalCount = deliveredOrders.length;
    final regularCount = regularDeliveredOrders.length;
    final offerCount = offerDeliveredOrders.length;

    final totalAmount = _formatRupees(_sumOrderAmounts(deliveredOrders));
    final regularAmount = _formatRupees(_sumOrderAmounts(regularDeliveredOrders));
    final offerAmount = _formatRupees(_sumOrderAmounts(offerDeliveredOrders));

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AdminColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Delivered Order Source',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w800,
              color: AdminColors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _buildDeliveredTypeChip(
                  type: 'all',
                  label: 'All Separated ($totalCount • ₹$totalAmount)',
                  icon: Icons.view_agenda_rounded,
                  activeColor: AdminColors.primaryDark,
                  activeBg: AdminColors.primaryLight,
                ),
                const SizedBox(width: 8),
                _buildDeliveredTypeChip(
                  type: 'regular',
                  label: 'Regular Home Page ($regularCount • ₹$regularAmount)',
                  icon: Icons.home_rounded,
                  activeColor: const Color(0xFF2563EB),
                  activeBg: const Color(0xFFEFF6FF),
                ),
                const SizedBox(width: 8),
                _buildDeliveredTypeChip(
                  type: 'offer',
                  label: '0₹ Offer Page ($offerCount • ₹$offerAmount)',
                  icon: Icons.local_offer_rounded,
                  activeColor: const Color(0xFFB45309),
                  activeBg: const Color(0xFFFEF3C7),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeliveredTypeChip({
    required String type,
    required String label,
    required IconData icon,
    required Color activeColor,
    required Color activeBg,
  }) {
    final isSelected = selectedDeliveredType == type;
    return InkWell(
      onTap: () {
        if (selectedDeliveredType != type) {
          setState(() {
            selectedDeliveredType = type;
            _visibleLimit = 25;
          });
        }
      },
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected ? activeBg : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? activeColor : AdminColors.border,
            width: isSelected ? 1.5 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: isSelected ? activeColor : AdminColors.textSecondary),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: isSelected ? activeColor : AdminColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDeliveredSeparatedSection({
    required String title,
    required String subtitle,
    required IconData icon,
    required Color accentColor,
    required Color bgColor,
    required Color borderColor,
    required List<dynamic> sectionOrders,
    required int visibleLimit,
    required VoidCallback onLoadMore,
    required String emptyText,
  }) {
    final displayCount = sectionOrders.length > visibleLimit ? visibleLimit : sectionOrders.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: borderColor),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: accentColor),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: accentColor,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AdminColors.textSecondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: borderColor),
                ),
                child: Text(
                  '${sectionOrders.length} • ₹${_formatRupees(_sumOrderAmounts(sectionOrders))}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    color: accentColor,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        if (sectionOrders.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AdminColors.border),
            ),
            child: Text(
              emptyText,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12.5, color: AdminColors.textSecondary),
            ),
          )
        else ...[
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: displayCount,
            separatorBuilder: (_, __) => const SizedBox(height: 12),
            itemBuilder: (context, index) => _buildOrderCard(sectionOrders[index]),
          ),
          if (sectionOrders.length > visibleLimit) ...[
            const SizedBox(height: 12),
            Center(
              child: OutlinedButton.icon(
                onPressed: onLoadMore,
                icon: const Icon(Icons.expand_more_rounded),
                label: Text(
                  'Load More $title (${sectionOrders.length - visibleLimit} remaining)',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildOrderCard(dynamic ord) {
    final orderId = ord['order_id'] ?? '#ORD';
    final customer = ord['customer_name'] ?? 'Customer';
    final phone = ord['customer_phone'] ?? 'N/A';
    final address = ord['delivery_address'] ?? 'Kumbakonam';
    final itemName = ord['item_name'] ?? 'Food items';
    final quantity = ord['quantity'] ?? 1;
    final grandTotal = ord['grand_total'] ?? (ord['budget'] ?? 0);
    final status = (ord['status'] ?? 'pending').toString().toLowerCase();
    final partnerName = ord['partner_name'];
    final partnerId = ord['partner_id'];
    final codOtp = ord['cod_otp'] ?? '----';
    final dateStr = _formatDate(ord['created_at']);

    Color statusColor;
    Color statusBg;
    if (status == 'delivered') {
      statusColor = AdminColors.success;
      statusBg = AdminColors.primaryLight;
    } else if (status == 'cancelled') {
      statusColor = AdminColors.danger;
      statusBg = AdminColors.dangerLight;
    } else if (status == 'pending') {
      statusColor = const Color(0xFFB45309);
      statusBg = AdminColors.warningLight;
    } else {
      statusColor = AdminColors.primaryDark;
      statusBg = AdminColors.primaryLight;
    }

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AdminColors.border),
        boxShadow: const [
          BoxShadow(color: Color(0x05000000), blurRadius: 8, offset: Offset(0, 3)),
        ],
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Order Header
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: AdminColors.primaryLight,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(Icons.receipt_long_rounded, color: AdminColors.primaryDark, size: 18),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    orderId,
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: AdminColors.textPrimary,
                    ),
                  ),
                  if (dateStr.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      '•  $dateStr',
                      style: const TextStyle(fontSize: 11, color: AdminColors.textMuted),
                    ),
                  ],
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: _isOfferOrder(ord) ? const Color(0xFFFEF3C7) : const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      _isOfferOrder(ord) ? '0₹ OFFER' : 'HOME PAGE',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: _isOfferOrder(ord) ? const Color(0xFFB45309) : const Color(0xFF2563EB),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(color: statusBg, borderRadius: BorderRadius.circular(12)),
                    child: Text(
                      status.toUpperCase(),
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: statusColor,
                      ),
                    ),
                  ),
                  if (status != 'cancelled' && status != 'delivered' && status != 'completed') ...[
                    const SizedBox(width: 6),
                    IconButton(
                      tooltip: 'Mark Delivered or Cancelled',
                      onPressed: orderId.isEmpty ? null : () => _confirmAndDeleteOrder(orderId),
                      icon: const Icon(Icons.delete_outline_rounded, color: AdminColors.danger, size: 20),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    ),
                  ],
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Order Items & Grand Total
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '$quantity x $itemName',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: AdminColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        const Icon(Icons.location_on_outlined, size: 13, color: AdminColors.textMuted),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            address,
                            style: const TextStyle(fontSize: 12, color: AdminColors.textSecondary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    '₹$grandTotal',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w900,
                      color: AdminColors.primaryDark,
                    ),
                  ),
                  Text(
                    'OTP: $codOtp',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: AdminColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Divider(height: 1, color: AdminColors.borderLight),
          const SizedBox(height: 10),

          // Customer and Partner metadata
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Customer: $customer ($phone)',
                  style: const TextStyle(fontSize: 12, color: AdminColors.textSecondary, fontWeight: FontWeight.w500),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                partnerName != null ? 'Partner: $partnerName (#$partnerId)' : 'Partner: Not Assigned',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: partnerName != null ? AdminColors.primaryDark : AdminColors.warning,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Order Tracking & Timings Section
          _buildOrderTrackingSection(ord),
        ],
      ),
    );
  }

  Widget _buildOrderTrackingSection(dynamic ord) {
    final orderId = (ord['order_id'] ?? '').toString();
    final isExpanded = _expandedOrderIds.contains(orderId);
    final status = (ord['status'] ?? '').toString().toLowerCase();

    final createdAt = _parseTimestamp(ord['created_at']);
    final acceptedAt = _parseTimestamp(ord['accepted_at']);
    final itemAddedAt = _parseTimestamp(ord['item_added_at']);
    final billSentAt = _parseTimestamp(ord['bill_sent_at'] ?? ord['delivery_fee_locked_at']);
    final arrivedAt = _parseTimestamp(ord['arrived_at_customer_at']);
    final deliveredAt = _parseTimestamp(ord['delivered_at']);

    final steps = <({String label, DateTime? time, IconData icon})>[
      (label: '1. Partner Accepted', time: acceptedAt, icon: Icons.how_to_reg_rounded),
      (label: '2. Add Item Clicked', time: itemAddedAt, icon: Icons.add_shopping_cart_rounded),
      (label: '3. Send Bill Clicked', time: billSentAt, icon: Icons.receipt_rounded),
      (label: '4. I Have Reached', time: arrivedAt, icon: Icons.location_on_rounded),
      (label: '5. Delivery Completed', time: deliveredAt, icon: Icons.check_circle_rounded),
    ];

    final completedCount = steps.where((s) => s.time != null).length;

    String? totalDurationLabel;
    String? partnerDurationLabel;
    if (createdAt != null && deliveredAt != null) {
      totalDurationLabel = _formatDuration(deliveredAt.difference(createdAt));
    } else if (createdAt != null && status != 'cancelled' && status != 'declined' && status != 'rejected') {
      totalDurationLabel = 'Elapsed ${_formatDuration(DateTime.now().difference(createdAt))}';
    }
    if (acceptedAt != null && deliveredAt != null) {
      partnerDurationLabel = _formatDuration(deliveredAt.difference(acceptedAt));
    }

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AdminColors.border),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              setState(() {
                if (isExpanded) {
                  _expandedOrderIds.remove(orderId);
                } else {
                  _expandedOrderIds.add(orderId);
                }
              });
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.timeline_rounded, size: 16, color: AdminColors.primaryDark),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Order Tracking ($completedCount/5 steps)',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: AdminColors.textPrimary,
                      ),
                    ),
                  ),
                  if (totalDurationLabel != null) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: deliveredAt != null ? AdminColors.primaryLight : const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.timer_outlined,
                            size: 12,
                            color: deliveredAt != null ? AdminColors.primaryDark : const Color(0xFFB45309),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            deliveredAt != null ? 'Total: $totalDurationLabel' : totalDurationLabel,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: deliveredAt != null ? AdminColors.primaryDark : const Color(0xFFB45309),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Icon(
                    isExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: AdminColors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
          if (isExpanded) ...[
            const Divider(height: 1, color: AdminColors.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (createdAt != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Row(
                        children: [
                          const Icon(Icons.schedule_rounded, size: 13, color: AdminColors.textMuted),
                          const SizedBox(width: 6),
                          Text(
                            'Order Placed: ${_formatDetailedTime(createdAt)}',
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: AdminColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ...List.generate(steps.length, (i) {
                    final step = steps[i];
                    final isDone = step.time != null;
                    final isLast = i == steps.length - 1;

                    // Compute delta from previous known timestamp (or created_at for step 0)
                    DateTime? prevTime = i == 0 ? createdAt : null;
                    if (i > 0) {
                      for (int j = i - 1; j >= 0; j--) {
                        if (steps[j].time != null) {
                          prevTime = steps[j].time;
                          break;
                        }
                      }
                      prevTime ??= createdAt;
                    }
                    String? deltaText;
                    if (isDone && prevTime != null) {
                      deltaText = '+${_formatDuration(step.time!.difference(prevTime))}';
                    }

                    return IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 22,
                            child: Column(
                              children: [
                                Container(
                                  width: 18,
                                  height: 18,
                                  decoration: BoxDecoration(
                                    color: isDone ? AdminColors.primary : const Color(0xFFE2E8F0),
                                    shape: BoxShape.circle,
                                  ),
                                  child: Icon(
                                    step.icon,
                                    size: 11,
                                    color: isDone ? Colors.white : AdminColors.textMuted,
                                  ),
                                ),
                                if (!isLast)
                                  Expanded(
                                    child: Container(
                                      width: 2,
                                      color: isDone ? AdminColors.primaryLight : const Color(0xFFE2E8F0),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(bottom: isLast ? 4 : 12),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          step.label,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            color: isDone ? AdminColors.textPrimary : AdminColors.textMuted,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          _formatDetailedTime(step.time),
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: isDone ? FontWeight.w600 : FontWeight.w500,
                                            color: isDone ? AdminColors.textSecondary : AdminColors.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (deltaText != null)
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(color: AdminColors.border),
                                      ),
                                      child: Text(
                                        deltaText,
                                        style: const TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w800,
                                          color: AdminColors.primaryDark,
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
                  }),
                  if (partnerDurationLabel != null || (deliveredAt != null && totalDurationLabel != null)) ...[
                    const Divider(height: 14, color: AdminColors.border),
                    Wrap(
                      spacing: 12,
                      runSpacing: 6,
                      children: [
                        if (deliveredAt != null && totalDurationLabel != null)
                          Text(
                            'Order Placed → Delivered: $totalDurationLabel',
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                              color: AdminColors.primaryDark,
                            ),
                          ),
                        if (partnerDurationLabel != null)
                          Text(
                            'Accept → Delivered: $partnerDurationLabel',
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: AdminColors.textSecondary,
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTimeframeTab({
    required String id,
    required String label,
    required int count,
    required IconData icon,
    required Color activeColor,
    required Color badgeBg,
  }) {
    final isSelected = selectedSide == id;
    return InkWell(
      onTap: () {
        if (selectedSide != id) {
          setState(() {
            selectedSide = id;
            selectedFilter = 'all';
            selectedDeliveredType = 'all';
            _visibleLimit = 25;
            _regularVisibleLimit = 25;
            _offerVisibleLimit = 25;
          });
          fetchOrders();
        }
      },
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
        decoration: BoxDecoration(
          color: isSelected ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          boxShadow: isSelected
              ? [const BoxShadow(color: Color(0x0A000000), blurRadius: 6, offset: Offset(0, 2))]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: isSelected ? activeColor : AdminColors.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
                color: isSelected ? activeColor : AdminColors.textSecondary,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: isSelected ? badgeBg : const Color(0xFFE2E8F0),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: isSelected ? activeColor : AdminColors.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

