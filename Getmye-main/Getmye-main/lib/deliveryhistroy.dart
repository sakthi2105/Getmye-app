import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'api_config.dart';
import 'theme/app_theme.dart';

enum _HistoryPeriod { today, weekly, monthly }

enum _StatusTab { all, delivered, cancelled }

class DeliveryListPage extends StatefulWidget {
  final bool isTodayOnly;
  const DeliveryListPage({super.key, this.isTodayOnly = false});

  @override
  State<DeliveryListPage> createState() => _DeliveryListPageState();
}

class _DeliveryListPageState extends State<DeliveryListPage> {
  bool _isLoading = true;
  bool _isRefreshing = false;
  int _fetchSeq = 0;

  // Full in-memory cache + covered date ranges so switching Today/Weekly/Monthly
  // and previously loaded dates is instant (0ms, zero redundant HTTP calls).
  final Map<String, Map<String, dynamic>> _cachedOrdersById = {};
  final List<DateTimeRange> _coveredRanges = [];
  bool _seededFromLocal = false;
  List<Map<String, dynamic>> _allOrders = [];
  String _partnerId = '';

  // Today's Deliveries 2-option filter: Delivered / Cancelled
  _StatusTab _todayTab = _StatusTab.delivered;

  // Total Deliveries period, per-period remembered dates, and clickable status filter
  _HistoryPeriod _selectedPeriod = _HistoryPeriod.today;
  _StatusTab _totalStatusTab = _StatusTab.all;
  late DateTime _dailyDate;
  late DateTime _weeklyDate;
  late DateTime _monthlyDate;

  DateTime get _selectedDate {
    switch (_selectedPeriod) {
      case _HistoryPeriod.today:
        return _dailyDate;
      case _HistoryPeriod.weekly:
        return _weeklyDate;
      case _HistoryPeriod.monthly:
        return _monthlyDate;
    }
  }

  set _selectedDate(DateTime value) {
    switch (_selectedPeriod) {
      case _HistoryPeriod.today:
        _dailyDate = value;
        break;
      case _HistoryPeriod.weekly:
        _weeklyDate = value;
        break;
      case _HistoryPeriod.monthly:
        _monthlyDate = DateTime(value.year, value.month, 1);
        break;
    }
  }

  @override
  void initState() {
    super.initState();
    final today = _dateOnly(DateTime.now());
    _dailyDate = today;
    _weeklyDate = today;
    _monthlyDate = DateTime(today.year, today.month, 1);
    _fetchOrders(forceShowLoader: true);
  }

  static DateTime _dateOnly(DateTime dt) => DateTime(dt.year, dt.month, dt.day);

  /// Returns `[startInclusive, endInclusive]` in local time for the active filter.
  List<DateTime> _activeRange() {
    final now = _dateOnly(DateTime.now());
    if (widget.isTodayOnly) {
      return [
        DateTime(now.year, now.month, now.day, 0, 0, 0),
        DateTime(now.year, now.month, now.day, 23, 59, 59, 999),
      ];
    }

    switch (_selectedPeriod) {
      case _HistoryPeriod.today:
        final d = _dateOnly(_selectedDate);
        return [
          DateTime(d.year, d.month, d.day, 0, 0, 0),
          DateTime(d.year, d.month, d.day, 23, 59, 59, 999),
        ];
      case _HistoryPeriod.weekly:
        final d = _dateOnly(_selectedDate);
        final monday = d.subtract(Duration(days: d.weekday - 1));
        final sunday = monday.add(const Duration(days: 6));
        return [
          DateTime(monday.year, monday.month, monday.day, 0, 0, 0),
          DateTime(sunday.year, sunday.month, sunday.day, 23, 59, 59, 999),
        ];
      case _HistoryPeriod.monthly:
        final firstDay = DateTime(_selectedDate.year, _selectedDate.month, 1, 0, 0, 0);
        final lastDay = DateTime(_selectedDate.year, _selectedDate.month + 1, 0, 23, 59, 59, 999);
        return [firstDay, lastDay];
    }
  }

  DateTime? _parseEventDate(Map<String, dynamic> order) {
    final status = (order['status'] ?? '').toString().toLowerCase().trim();
    final dynamic raw = status == 'cancelled'
        ? (order['cancelled_at'] ?? order['created_at'] ?? order['updated_at'])
        : (status == 'delivered' || status == 'completed' || status.startsWith('delivered'))
            ? (order['delivered_at'] ?? order['created_at'] ?? order['updated_at'])
            : (order['created_at'] ?? order['updated_at']);
    if (raw == null) return null;
    final parsed = DateTime.tryParse(raw.toString());
    return parsed?.toLocal();
  }

  bool _isInRange(Map<String, dynamic> order, DateTime start, DateTime end) {
    final dt = _parseEventDate(order);
    if (dt == null) return false;
    return !dt.isBefore(start) && !dt.isAfter(end);
  }

  void _recomputeVisibleFromCache() {
    final range = _activeRange();
    final rangeStart = range[0];
    final rangeEnd = range[1];
    final filtered = _cachedOrdersById.values
        .where((o) => _isInRange(o, rangeStart, rangeEnd))
        .toList();

    filtered.sort((a, b) {
      final dtA = _parseEventDate(a) ?? DateTime(2000);
      final dtB = _parseEventDate(b) ?? DateTime(2000);
      return dtB.compareTo(dtA);
    });

    _allOrders = filtered;
  }

  bool _isRangeCovered(DateTime start, DateTime end) {
    for (final r in _coveredRanges) {
      if (!start.isBefore(r.start) && !end.isAfter(r.end)) {
        return true;
      }
    }
    return false;
  }

  Future<void> _fetchOrders({
    bool forceShowLoader = false,
    bool forceNetwork = false,
  }) async {
    final range = _activeRange();
    final rangeStart = range[0];
    final rangeEnd = range[1];

    // Instant 0ms switch if this date range is already cached in memory
    if (!forceNetwork && _isRangeCovered(rangeStart, rangeEnd)) {
      if (mounted) {
        setState(() {
          _recomputeVisibleFromCache();
          _isLoading = false;
          _isRefreshing = false;
        });
      }
      return;
    }

    final int mySeq = ++_fetchSeq;

    // Immediately show any cached orders for the newly selected range (no empty flash!)
    if (mounted) {
      setState(() {
        _recomputeVisibleFromCache();
        if (forceShowLoader && _cachedOrdersById.isEmpty) {
          _isLoading = true;
        } else {
          _isRefreshing = true;
        }
      });
    }

    final prefs = await SharedPreferences.getInstance();
    if (mySeq != _fetchSeq) return;

    _partnerId = (prefs.getString('d_id') ??
            prefs.getString('partner_id') ??
            prefs.getString('active_order_partner_id') ??
            prefs.getString('d_phone') ??
            '')
        .trim();

    // Seed cache from SharedPreferences only once (or on manual pull-to-refresh)
    if (!_seededFromLocal || forceNetwork) {
      _seededFromLocal = true;
      final localKeys = <String>{
        if (_partnerId.isNotEmpty) '${_partnerId}_today_completed_deliveries',
        'today_completed_deliveries',
      };
      for (final key in localKeys) {
        final localJson = prefs.getString(key);
        if (localJson != null && localJson.isNotEmpty) {
          try {
            final List localList = jsonDecode(localJson);
            for (final raw in localList) {
              if (raw is Map) {
                final map = Map<String, dynamic>.from(raw);
                final id = (map['order_id'] ?? '').toString().trim();
                if (id.isNotEmpty && !_cachedOrdersById.containsKey(id)) {
                  _cachedOrdersById[id] = map;
                }
              }
            }
          } catch (_) {}
        }
      }
    }

    // On initial Total Deliveries load, preload the last 35 days in one fast query
    // so Today, Weekly, and Monthly toggles are all instant with zero extra HTTP calls!
    DateTime queryStart = rangeStart.subtract(const Duration(days: 1));
    DateTime queryEnd = rangeEnd.add(const Duration(days: 1));
    DateTime recordCoverStart = rangeStart;
    DateTime recordCoverEnd = rangeEnd;

    if (!widget.isTodayOnly && _coveredRanges.isEmpty) {
      final now = _dateOnly(DateTime.now());
      final preloadStart = now.subtract(const Duration(days: 35));
      if (preloadStart.isBefore(queryStart)) {
        queryStart = preloadStart;
        recordCoverStart = preloadStart;
      }
      if (now.add(const Duration(days: 1)).isAfter(queryEnd)) {
        queryEnd = DateTime(now.year, now.month, now.day, 23, 59, 59, 999)
            .add(const Duration(days: 1));
        recordCoverEnd = DateTime(now.year, now.month, now.day, 23, 59, 59, 999);
      }
    }

    try {
      if (_partnerId.isNotEmpty) {
        final uri = ApiConfig.orderPartner(
          _partnerId,
          startDate: queryStart,
          endDate: queryEnd,
          limit: widget.isTodayOnly ? 200 : 500,
        );
        final res = await http.get(uri).timeout(const Duration(seconds: 10));
        // Ignore stale responses if the user switched period/date again while this was in flight
        if (mySeq != _fetchSeq) return;

        if (res.statusCode == 200) {
          final data = jsonDecode(res.body);
          final List orders = data['orders'] ?? [];
          for (final raw in orders) {
            if (raw is Map) {
              final map = Map<String, dynamic>.from(raw);
              final id = (map['order_id'] ?? '').toString().trim();
              if (id.isNotEmpty) {
                _cachedOrdersById[id] = map;
              }
            }
          }
          // Only mark range covered when server didn't truncate at the limit
          if (orders.length < (widget.isTodayOnly ? 200 : 500)) {
            if (forceNetwork) _coveredRanges.clear();
            _coveredRanges.add(
              DateTimeRange(start: recordCoverStart, end: recordCoverEnd),
            );
          }
        }
      }
    } catch (e) {
      debugPrint("Error fetching delivery history from API: $e");
    }

    if (mySeq != _fetchSeq || !mounted) return;
    setState(() {
      _recomputeVisibleFromCache();
      _isLoading = false;
      _isRefreshing = false;
    });
  }

  bool _isDeliveredStatus(dynamic rawStatus) {
    final st = (rawStatus ?? '').toString().toLowerCase().trim();
    return st == 'delivered' || st == 'completed' || st.startsWith('delivered');
  }

  List<Map<String, dynamic>> get _todayDeliveredOrders =>
      _allOrders.where((o) => _isDeliveredStatus(o['status'])).toList();

  List<Map<String, dynamic>> get _todayCancelledOrders => _allOrders.where((o) {
        final st = (o['status'] ?? '').toString().toLowerCase().trim();
        return st == 'cancelled';
      }).toList();

  List<Map<String, dynamic>> get _visibleOrders {
    if (widget.isTodayOnly) {
      return _todayTab == _StatusTab.delivered
          ? _todayDeliveredOrders
          : _todayCancelledOrders;
    }
    switch (_totalStatusTab) {
      case _StatusTab.delivered:
        return _todayDeliveredOrders;
      case _StatusTab.cancelled:
        return _todayCancelledOrders;
      case _StatusTab.all:
        return _allOrders;
    }
  }

  String _headerDatePillLabel() {
    final now = _dateOnly(DateTime.now());
    switch (_selectedPeriod) {
      case _HistoryPeriod.today:
        final d = _dateOnly(_selectedDate);
        final yearSuffix = d.year == now.year ? '' : " '${(d.year % 100).toString().padLeft(2, '0')}";
        return "${d.day.toString().padLeft(2, '0')} ${_getMonth(d.month)}$yearSuffix";
      case _HistoryPeriod.weekly:
        final range = _activeRange();
        final s = range[0];
        final e = range[1];
        if (s.month == e.month && s.year == e.year) {
          return "${s.day.toString().padLeft(2, '0')}–${e.day.toString().padLeft(2, '0')} ${_getMonth(e.month)}";
        }
        return "${s.day.toString().padLeft(2, '0')} ${_getMonth(s.month)}–${e.day.toString().padLeft(2, '0')} ${_getMonth(e.month)}";
      case _HistoryPeriod.monthly:
        return "${_getMonth(_selectedDate.month)} ${_selectedDate.year}";
    }
  }

  Future<void> _openDatePicker() async {
    final now = _dateOnly(DateTime.now());
    if (_selectedPeriod == _HistoryPeriod.monthly) {
      await _openMonthYearPicker(now);
      return;
    }

    final initial = _selectedDate.isAfter(now) ? now : _dateOnly(_selectedDate);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2024, 1, 1),
      lastDate: now,
      helpText: _selectedPeriod == _HistoryPeriod.weekly
          ? 'Pick any date in the week'
          : 'Select delivery date',
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: const ColorScheme.light(
              primary: AppColors.primary,
              onPrimary: Colors.white,
              onSurface: AppColors.textPrimary,
            ),
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
    );

    if (picked != null && mounted) {
      setState(() {
        _selectedDate = _dateOnly(picked);
      });
      _fetchOrders();
    }
  }

  Future<void> _openMonthYearPicker(DateTime now) async {
    int tempYear = _selectedDate.year;
    int tempMonth = _selectedDate.month;
    const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return AlertDialog(
            backgroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
            contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
            title: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  "Select Month",
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                ),
                Row(
                  children: [
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.chevron_left_rounded),
                      onPressed: tempYear > 2024
                          ? () => setDialogState(() => tempYear--)
                          : null,
                    ),
                    Text(
                      "$tempYear",
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: AppColors.primaryDark),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.chevron_right_rounded),
                      onPressed: tempYear < now.year
                          ? () => setDialogState(() {
                                tempYear++;
                                if (tempYear == now.year && tempMonth > now.month) {
                                  tempMonth = now.month;
                                }
                              })
                          : null,
                    ),
                  ],
                ),
              ],
            ),
            content: SizedBox(
              width: 300,
              child: GridView.builder(
                shrinkWrap: true,
                itemCount: 12,
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 2.1,
                ),
                itemBuilder: (_, idx) {
                  final m = idx + 1;
                  final disabled = tempYear > now.year || (tempYear == now.year && m > now.month);
                  final selected = tempMonth == m;
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: disabled ? null : () => setDialogState(() => tempMonth = m),
                    child: Container(
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: selected
                            ? AppColors.primary
                            : (disabled ? const Color(0xFFF1F5F9) : AppColors.primarySubtle),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: selected ? AppColors.primary : AppColors.border,
                        ),
                      ),
                      child: Text(
                        months[idx],
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: selected
                              ? Colors.white
                              : (disabled ? AppColors.textMuted : AppColors.textPrimary),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text("Cancel", style: TextStyle(color: AppColors.textSecondary)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text("Apply", style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ],
          );
        },
      ),
    );

    if (confirmed == true && mounted) {
      setState(() {
        _selectedDate = DateTime(tempYear, tempMonth, 1);
      });
      _fetchOrders();
    }
  }

  String _periodRangeLabel() {
    final now = _dateOnly(DateTime.now());
    switch (_selectedPeriod) {
      case _HistoryPeriod.today:
        final d = _dateOnly(_selectedDate);
        if (d == now) return "Today, ${d.day.toString().padLeft(2, '0')} ${_getMonth(d.month)} ${d.year}";
        if (d == now.subtract(const Duration(days: 1))) {
          return "Yesterday, ${d.day.toString().padLeft(2, '0')} ${_getMonth(d.month)} ${d.year}";
        }
        return "${d.day.toString().padLeft(2, '0')} ${_getMonth(d.month)} ${d.year}";
      case _HistoryPeriod.weekly:
        final range = _activeRange();
        final s = range[0];
        final e = range[1];
        if (s.year == e.year) {
          return "${s.day.toString().padLeft(2, '0')} ${_getMonth(s.month)} – ${e.day.toString().padLeft(2, '0')} ${_getMonth(e.month)} ${e.year}";
        }
        return "${s.day.toString().padLeft(2, '0')} ${_getMonth(s.month)} ${s.year} – ${e.day.toString().padLeft(2, '0')} ${_getMonth(e.month)} ${e.year}";
      case _HistoryPeriod.monthly:
        return "${_getFullMonth(_selectedDate.month)} ${_selectedDate.year}";
    }
  }

  String _formatDate(dynamic dateVal) {
    if (dateVal == null) return "Recent Date";
    try {
      final dt = DateTime.parse(dateVal.toString()).toLocal();
      final now = DateTime.now();
      if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
        return "Today, ${dt.day} ${_getMonth(dt.month)}";
      }
      final yesterday = now.subtract(const Duration(days: 1));
      if (dt.year == yesterday.year && dt.month == yesterday.month && dt.day == yesterday.day) {
        return "Yesterday, ${dt.day} ${_getMonth(dt.month)}";
      }
      return "${dt.day.toString().padLeft(2, '0')} ${_getMonth(dt.month)} ${dt.year}";
    } catch (_) {
      return dateVal.toString().split('T').first;
    }
  }

  String _formatTime(dynamic dateVal) {
    if (dateVal == null) return "--:--";
    try {
      final dt = DateTime.parse(dateVal.toString()).toLocal();
      final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
      final m = dt.minute.toString().padLeft(2, '0');
      final ampm = dt.hour >= 12 ? 'PM' : 'AM';
      return "$h:$m $ampm";
    } catch (_) {
      return "";
    }
  }

  String _getMonth(int month) {
    const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    return months[(month - 1).clamp(0, 11)];
  }

  String _getFullMonth(int month) {
    const months = [
      "January",
      "February",
      "March",
      "April",
      "May",
      "June",
      "July",
      "August",
      "September",
      "October",
      "November",
      "December"
    ];
    return months[(month - 1).clamp(0, 11)];
  }

  void _openOrderDetails(Map<String, dynamic> order) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => DeliveryOrderDetailPage(orderSummary: Map<String, dynamic>.from(order)),
      ),
    );
  }

  Widget _buildTodayFilterBar() {
    final deliveredCount = _todayDeliveredOrders.length;
    final cancelledCount = _todayCancelledOrders.length;

    Widget buildTab({
      required _StatusTab tab,
      required String label,
      required int count,
      required Color activeColor,
      required Color activeBg,
      required IconData icon,
    }) {
      final isSelected = _todayTab == tab;
      return Expanded(
        child: GestureDetector(
          onTap: () {
            if (_todayTab != tab) {
              setState(() => _todayTab = tab);
            }
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 12),
            decoration: BoxDecoration(
              color: isSelected ? activeBg : Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isSelected ? activeColor : AppColors.border,
                width: isSelected ? 1.5 : 1,
              ),
              boxShadow: isSelected
                  ? [
                      BoxShadow(
                        color: activeColor.withValues(alpha: 0.14),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 17, color: isSelected ? activeColor : AppColors.textSecondary),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: isSelected ? activeColor : AppColors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: isSelected ? activeColor : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    "$count",
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: isSelected ? Colors.white : AppColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
      child: Row(
        children: [
          buildTab(
            tab: _StatusTab.delivered,
            label: "Delivered",
            count: deliveredCount,
            activeColor: const Color(0xFF15803D),
            activeBg: const Color(0xFFF0FDF4),
            icon: Icons.check_circle_rounded,
          ),
          const SizedBox(width: 10),
          buildTab(
            tab: _StatusTab.cancelled,
            label: "Cancelled",
            count: cancelledCount,
            activeColor: const Color(0xFFDC2626),
            activeBg: const Color(0xFFFEF2F2),
            icon: Icons.cancel_rounded,
          ),
        ],
      ),
    );
  }

  Widget _buildTotalFilterBar() {
    Widget buildPeriodChip(_HistoryPeriod period, String label) {
      final isSelected = _selectedPeriod == period;
      return Expanded(
        child: GestureDetector(
          onTap: () {
            if (_selectedPeriod != period) {
              setState(() {
                _selectedPeriod = period;
                _recomputeVisibleFromCache();
              });
              _fetchOrders();
            }
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(vertical: 8),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: isSelected ? AppColors.primary : Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isSelected ? AppColors.primary : AppColors.border,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
                color: isSelected ? Colors.white : AppColors.textSecondary,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
      child: Row(
        children: [
          buildPeriodChip(_HistoryPeriod.today, "Today"),
          const SizedBox(width: 8),
          buildPeriodChip(_HistoryPeriod.weekly, "Weekly"),
          const SizedBox(width: 8),
          buildPeriodChip(_HistoryPeriod.monthly, "Monthly"),
        ],
      ),
    );
  }

  /// Template 1: Left order count + right compact status dropdown pill (`● All ▾`).
  Widget _buildTotalStatusDropdownRow(int visibleCount) {
    final totalCount = _allOrders.length;
    final deliveredCount = _todayDeliveredOrders.length;
    final cancelledCount = _todayCancelledOrders.length;

    final String activeLabel = _totalStatusTab == _StatusTab.delivered
        ? "Delivered"
        : (_totalStatusTab == _StatusTab.cancelled ? "Cancelled" : "All");
    final Color activeDotColor = _totalStatusTab == _StatusTab.delivered
        ? const Color(0xFF15803D)
        : (_totalStatusTab == _StatusTab.cancelled
            ? const Color(0xFFDC2626)
            : AppColors.primary);

    PopupMenuItem<_StatusTab> buildMenuItem({
      required _StatusTab value,
      required String label,
      required int count,
      required Color dotColor,
    }) {
      final isSelected = _totalStatusTab == value;
      return PopupMenuItem<_StatusTab>(
        value: value,
        height: 40,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                ),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                    color: isSelected ? dotColor : AppColors.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(width: 14),
            Text(
              "$count",
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: isSelected ? dotColor : AppColors.textSecondary,
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            "$visibleCount ${visibleCount == 1 ? 'order' : 'orders'}",
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: AppColors.textSecondary,
            ),
          ),
          PopupMenuButton<_StatusTab>(
            tooltip: "Filter by status",
            position: PopupMenuPosition.under,
            offset: const Offset(0, 6),
            elevation: 6,
            color: Colors.white,
            surfaceTintColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: const BorderSide(color: AppColors.border),
            ),
            constraints: const BoxConstraints(minWidth: 165),
            onSelected: (tab) {
              if (_totalStatusTab != tab) {
                setState(() => _totalStatusTab = tab);
              }
            },
            itemBuilder: (_) => [
              buildMenuItem(
                value: _StatusTab.all,
                label: "All",
                count: totalCount,
                dotColor: AppColors.primary,
              ),
              buildMenuItem(
                value: _StatusTab.delivered,
                label: "Delivered",
                count: deliveredCount,
                dotColor: const Color(0xFF15803D),
              ),
              buildMenuItem(
                value: _StatusTab.cancelled,
                label: "Cancelled",
                count: cancelledCount,
                dotColor: const Color(0xFFDC2626),
              ),
            ],
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: AppColors.border),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: activeDotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    activeLabel,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 2),
                  const Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 16,
                    color: AppColors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    String title = "No Deliveries Yet";
    String subtitle = "Orders matching your selected filter will appear here.";
    IconData icon = Icons.delivery_dining_rounded;
    Color iconColor = AppColors.primaryDark;
    Color iconBg = AppColors.primaryLight;

    if (widget.isTodayOnly) {
      if (_todayTab == _StatusTab.delivered) {
        title = "No Delivered Orders Today";
        subtitle = "Orders you complete and verify today will appear here.";
      } else {
        title = "No Cancelled Orders Today";
        subtitle = "Any orders cancelled today will appear here.";
        icon = Icons.cancel_outlined;
        iconColor = const Color(0xFFDC2626);
        iconBg = const Color(0xFFFEF2F2);
      }
    } else if (_totalStatusTab == _StatusTab.delivered) {
      title = "No Delivered Orders";
      subtitle = "No delivered orders found for ${_periodRangeLabel()}.";
    } else if (_totalStatusTab == _StatusTab.cancelled) {
      title = "No Cancelled Orders";
      subtitle = "No cancelled orders found for ${_periodRangeLabel()}.";
      icon = Icons.cancel_outlined;
      iconColor = const Color(0xFFDC2626);
      iconBg = const Color(0xFFFEF2F2);
    } else {
      title = "No Orders Found";
      subtitle = "No deliveries or cancellations found for ${_periodRangeLabel()}.";
    }

    return ListView(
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
                  color: iconBg,
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, size: 50, color: iconColor),
              ),
              const SizedBox(height: 16),
              Text(
                title,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(
                  subtitle,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildOrderCard(Map<String, dynamic> order) {
    final orderId = (order['order_id'] ?? 'ORD-000').toString();
    final food = (order['item_name'] ?? 'Food items').toString();
    final location = (order['delivery_address'] ?? 'Customer Address').toString();
    final cName = (order['customer_name'] ?? 'Customer').toString();
    final cPhone = (order['customer_phone'] ?? '').toString();
    final num grandTotal = order['grand_total'] ?? order['budget'] ?? 0;
    final status = (order['status'] ?? 'delivered').toString().toUpperCase();
    final eventDate = _parseEventDate(order);
    final payMethod = (order['payment_method'] ?? 'COD').toString();
    final cancelReason = (order['cancel_reason'] ?? order['cancellation_reason'] ?? '').toString();

    final isCancelled = status == 'CANCELLED';
    final isDelivered = status == 'DELIVERED' || status == 'COMPLETED';

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isCancelled
              ? const Color(0xFFF87171)
              : (isDelivered ? const Color(0xFF86EFAC) : AppColors.border),
          width: (isCancelled || isDelivered) ? 1.4 : 1,
        ),
        boxShadow: [
          BoxShadow(
            color: isCancelled
                ? const Color(0xFFEF4444).withValues(alpha: 0.06)
                : Colors.black.withValues(alpha: 0.03),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => _openOrderDetails(order),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Prominent Date & Time Banner
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: isCancelled ? const Color(0xFFFEF2F2) : AppColors.primarySubtle,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: isCancelled ? const Color(0xFFFECACA) : AppColors.border,
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.calendar_month_rounded,
                              size: 15,
                              color: isCancelled ? const Color(0xFFDC2626) : AppColors.primary,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                _formatDate(eventDate?.toIso8601String()),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: isCancelled ? const Color(0xFFDC2626) : AppColors.primaryDark,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.access_time_rounded,
                            size: 14,
                            color: isCancelled ? const Color(0xFFDC2626) : AppColors.textSecondary,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _formatTime(eventDate?.toIso8601String()),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: isCancelled ? const Color(0xFFDC2626) : AppColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),

                // Top row: Order ID, Status badge & Amount
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: isCancelled ? const Color(0xFFFEE2E2) : AppColors.primaryLight,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                orderId,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                  color: isCancelled ? const Color(0xFFDC2626) : AppColors.primaryDark,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: isCancelled
                                  ? const Color(0xFFFEE2E2)
                                  : (isDelivered ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7)),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              status,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                color: isCancelled
                                    ? const Color(0xFFDC2626)
                                    : (isDelivered ? const Color(0xFF15803D) : const Color(0xFFB45309)),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      "₹${grandTotal.toStringAsFixed(0)}",
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w900,
                        color: isCancelled ? const Color(0xFF9CA3AF) : AppColors.primaryDark,
                        decoration: isCancelled ? TextDecoration.lineThrough : null,
                      ),
                    ),
                  ],
                ),
                if (isCancelled) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF2F2),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFFECACA)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.cancel_rounded, size: 15, color: Color(0xFFDC2626)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            cancelReason.isNotEmpty
                                ? "Cancelled: $cancelReason"
                                : "Order Cancelled",
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFFDC2626),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),

                // Food item
                Row(
                  children: [
                    const Icon(Icons.fastfood_rounded, size: 16, color: AppColors.primaryDark),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        food,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),

                // Customer name & phone
                Row(
                  children: [
                    const Icon(Icons.person_rounded, size: 16, color: AppColors.textSecondary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 6,
                        children: [
                          Text(
                            cName,
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textPrimary),
                          ),
                          if (cPhone.isNotEmpty)
                            Text(
                              "($cPhone)",
                              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),

                // Delivery address
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.location_on_rounded, size: 16, color: Color(0xFFEF4444)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        location,
                        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 20),

                // Bottom row: payment mode & view details hint
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          const Icon(Icons.payments_outlined, size: 15, color: AppColors.textMuted),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              payMethod,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12, color: AppColors.textSecondary, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          "View Details",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: isCancelled ? const Color(0xFFDC2626) : AppColors.primaryDark,
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 16,
                          color: isCancelled ? const Color(0xFFDC2626) : AppColors.primaryDark,
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ordersToShow = _visibleOrders;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        iconTheme: const IconThemeData(color: AppColors.textPrimary),
        title: Text(
          widget.isTodayOnly ? "Today's Deliveries" : "Delivery History",
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.w700, fontSize: 17),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
          onPressed: () => Navigator.pop(context),
        ),
        actions: widget.isTodayOnly
            ? null
            : [
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Center(
                    child: Material(
                      color: AppColors.primary,
                      borderRadius: BorderRadius.circular(999),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: _openDatePicker,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.calendar_month_rounded, size: 15, color: Colors.white),
                              const SizedBox(width: 5),
                              Text(
                                _headerDatePillLabel(),
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(width: 1),
                              const Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: Colors.white),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
      ),
      body: Column(
        children: [
          if (widget.isTodayOnly) _buildTodayFilterBar() else _buildTotalFilterBar(),
          if (_isRefreshing)
            const LinearProgressIndicator(minHeight: 2, color: AppColors.primary, backgroundColor: AppColors.border)
          else
            const Divider(height: 1, color: AppColors.border),
          if (!widget.isTodayOnly && !_isLoading)
            _buildTotalStatusDropdownRow(ordersToShow.length),
          Expanded(
            child: _isLoading
                ? const Center(child: CircularProgressIndicator(color: AppColors.primary))
                : RefreshIndicator(
                    onRefresh: () => _fetchOrders(forceNetwork: true),
                    color: AppColors.primary,
                    child: ordersToShow.isEmpty
                        ? _buildEmptyState()
                        : ListView.builder(
                            physics: const AlwaysScrollableScrollPhysics(),
                            padding: EdgeInsets.fromLTRB(
                              16,
                              widget.isTodayOnly ? 12 : 6,
                              16,
                              12 + MediaQuery.paddingOf(context).bottom,
                            ),
                            itemCount: ordersToShow.length,
                            itemBuilder: (context, index) => _buildOrderCard(ordersToShow[index]),
                          ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// Full order details view with items, pricing breakdown, timestamps, and zoomable bill image(s).
class DeliveryOrderDetailPage extends StatefulWidget {
  final Map<String, dynamic> orderSummary;
  const DeliveryOrderDetailPage({super.key, required this.orderSummary});

  @override
  State<DeliveryOrderDetailPage> createState() => _DeliveryOrderDetailPageState();
}

class _DeliveryOrderDetailPageState extends State<DeliveryOrderDetailPage> {
  late Map<String, dynamic> _order;
  Map<String, dynamic>? _bill;
  bool _isLoadingDetails = true;

  @override
  void initState() {
    super.initState();
    _order = Map<String, dynamic>.from(widget.orderSummary);
    _fetchFullDetails();
  }

  Future<void> _fetchFullDetails() async {
    final orderId = (_order['order_id'] ?? '').toString().trim();
    if (orderId.isEmpty) {
      if (mounted) setState(() => _isLoadingDetails = false);
      return;
    }

    try {
      final results = await Future.wait([
        http.get(ApiConfig.orderById(orderId)).timeout(const Duration(seconds: 8)).catchError((_) => http.Response('', 500)),
        http.get(ApiConfig.billByOrder(orderId)).timeout(const Duration(seconds: 8)).catchError((_) => http.Response('', 500)),
      ]);

      final orderRes = results[0];
      final billRes = results[1];

      Map<String, dynamic>? freshOrder;
      Map<String, dynamic>? freshBill;

      if (orderRes.statusCode == 200) {
        final decoded = jsonDecode(orderRes.body);
        if (decoded is Map && decoded['order'] is Map) {
          freshOrder = Map<String, dynamic>.from(decoded['order'] as Map);
        }
      }
      if (billRes.statusCode == 200) {
        final decoded = jsonDecode(billRes.body);
        if (decoded is Map && decoded['bill'] is Map) {
          freshBill = Map<String, dynamic>.from(decoded['bill'] as Map);
        }
      }

      if (mounted) {
        setState(() {
          if (freshOrder != null) {
            _order = {..._order, ...freshOrder};
          }
          if (freshBill != null) {
            _bill = freshBill;
          }
          _isLoadingDetails = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingDetails = false);
    }
  }

  List<String> _collectBillImages() {
    final Set<String> urls = {};
    void addFrom(dynamic value) {
      if (value == null) return;
      if (value is List) {
        for (final item in value) {
          final s = item?.toString().trim() ?? '';
          if (s.isNotEmpty) urls.add(s);
        }
      } else {
        final s = value.toString().trim();
        if (s.isNotEmpty) {
          if (s.startsWith('[')) {
            try {
              final parsed = jsonDecode(s);
              if (parsed is List) {
                for (final item in parsed) {
                  final u = item?.toString().trim() ?? '';
                  if (u.isNotEmpty) urls.add(u);
                }
                return;
              }
            } catch (_) {}
          }
          urls.add(s);
        }
      }
    }

    addFrom(_bill?['bill_images']);
    addFrom(_bill?['bill_image_url']);
    addFrom(_order['bill_images']);
    addFrom(_order['bill_image_url']);
    return urls.toList();
  }

  List<Map<String, dynamic>> _collectItems() {
    final rawBillItems = _bill?['items'];
    if (rawBillItems is List && rawBillItems.isNotEmpty) {
      return rawBillItems
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    final rawOrderItems = _order['items'];
    if (rawOrderItems is List && rawOrderItems.isNotEmpty) {
      return rawOrderItems
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    return [
      {
        'name': _order['item_name'] ?? 'Food Item',
        'quantity': _order['quantity'] ?? 1,
        'price': _order['item_total'] ?? _order['budget'] ?? 0,
      }
    ];
  }

  double _toDouble(dynamic val) {
    if (val is num) return val.toDouble();
    return double.tryParse(val?.toString() ?? '') ?? 0.0;
  }

  String _formatDateTime(dynamic raw) {
    if (raw == null) return '';
    final dt = DateTime.tryParse(raw.toString())?.toLocal();
    if (dt == null) return '';
    const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final m = dt.minute.toString().padLeft(2, '0');
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    return "${dt.day.toString().padLeft(2, '0')} ${months[dt.month - 1]} ${dt.year}, $h:$m $ampm";
  }

  Widget _buildBillImageWidget(String source, {BoxFit fit = BoxFit.cover}) {
    if (source.startsWith('http://') || source.startsWith('https://')) {
      return Image.network(
        source,
        fit: fit,
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;
          return const Center(
            child: CircularProgressIndicator(strokeWidth: 2.2, color: AppColors.primary),
          );
        },
        errorBuilder: (_, __, ___) => const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.broken_image_rounded, color: AppColors.textMuted, size: 32),
              SizedBox(height: 6),
              Text("Unable to load bill image", style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
            ],
          ),
        ),
      );
    }

    try {
      final cleanBase64 = source.contains(',') ? source.split(',').last : source;
      final Uint8List bytes = base64Decode(cleanBase64.trim());
      return Image.memory(
        bytes,
        fit: fit,
        errorBuilder: (_, __, ___) => const Center(
          child: Icon(Icons.broken_image_rounded, color: AppColors.textMuted, size: 32),
        ),
      );
    } catch (_) {
      return const Center(
        child: Icon(Icons.broken_image_rounded, color: AppColors.textMuted, size: 32),
      );
    }
  }

  void _openFullScreenImage(List<String> images, int initialIndex) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _BillImageViewerPage(
          images: images,
          initialIndex: initialIndex,
          imageBuilder: (src) => _buildBillImageWidget(src, fit: BoxFit.contain),
        ),
      ),
    );
  }

  Widget _buildSectionCard({
    required String title,
    required IconData icon,
    required Widget child,
    Color? accentColor,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: accentColor ?? AppColors.primaryDark),
              const SizedBox(width: 8),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w800,
                  color: AppColors.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }

  Widget _buildKeyValueRow(String label, String value, {bool bold = false, Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: bold ? 14 : 13,
              fontWeight: bold ? FontWeight.w800 : FontWeight.w500,
              color: bold ? AppColors.textPrimary : AppColors.textSecondary,
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: bold ? 15 : 13,
                fontWeight: bold ? FontWeight.w900 : FontWeight.w700,
                color: valueColor ?? AppColors.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final orderId = (_order['order_id'] ?? 'ORD-000').toString();
    final status = (_order['status'] ?? 'delivered').toString().toUpperCase();
    final isCancelled = status == 'CANCELLED';
    final isDelivered = status == 'DELIVERED' || status == 'COMPLETED';

    final cName = (_order['customer_name'] ?? 'Customer').toString();
    final cPhone = (_order['customer_phone'] ?? '').toString();
    final address = (_order['delivery_address'] ?? 'Customer Address').toString();
    final shopName = (_bill?['shop_name'] ?? '').toString().trim();

    final items = _collectItems();
    final billImages = _collectBillImages();

    final double itemTotal = _toDouble(_bill?['item_total'] ?? _order['item_total'] ?? _order['budget']);
    final double deliveryFee = _toDouble(_bill?['delivery_fee'] ?? _order['delivery_fee']);
    final double tipAmount = _toDouble(_bill?['tip_amount'] ?? _order['tip_amount']);
    final double grandTotal = _toDouble(_bill?['grand_total'] ?? _order['grand_total'] ?? (itemTotal + deliveryFee + tipAmount));
    final String paymentMethod = (_order['payment_method'] ?? 'COD').toString();
    final String paymentStatus = (_order['payment_status'] ?? '').toString().toUpperCase();
    final String cancelReason = (_order['cancel_reason'] ?? _order['cancellation_reason'] ?? '').toString();
    final String cancelledBy = (_order['cancelled_by'] ?? '').toString();

    final timelineEntries = <MapEntry<String, String>>[];
    void addTimeline(String label, dynamic rawTs) {
      final formatted = _formatDateTime(rawTs);
      if (formatted.isNotEmpty) timelineEntries.add(MapEntry(label, formatted));
    }

    addTimeline("Order Placed", _order['created_at']);
    addTimeline("Accepted", _order['accepted_at']);
    addTimeline("Bill Sent", _order['bill_sent_at'] ?? _bill?['created_at']);
    addTimeline("Picked Up", _order['picked_up_at']);
    if (isDelivered) addTimeline("Delivered", _order['delivered_at']);
    if (isCancelled) addTimeline("Cancelled", _order['cancelled_at']);

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        iconTheme: const IconThemeData(color: AppColors.textPrimary),
        title: Text(
          "Order #$orderId",
          style: const TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.w800, fontSize: 17),
        ),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(16, 14, 16, 20 + MediaQuery.paddingOf(context).bottom),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Status Header Card
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: isCancelled
                    ? const Color(0xFFFEF2F2)
                    : (isDelivered ? const Color(0xFFF0FDF4) : AppColors.primarySubtle),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isCancelled
                      ? const Color(0xFFFECACA)
                      : (isDelivered ? const Color(0xFF86EFAC) : AppColors.border),
                  width: 1.4,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: isCancelled
                          ? const Color(0xFFFEE2E2)
                          : (isDelivered ? const Color(0xFFDCFCE7) : AppColors.primaryLight),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      isCancelled
                          ? Icons.cancel_rounded
                          : (isDelivered ? Icons.check_circle_rounded : Icons.local_shipping_rounded),
                      color: isCancelled
                          ? const Color(0xFFDC2626)
                          : (isDelivered ? const Color(0xFF15803D) : AppColors.primaryDark),
                      size: 26,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isCancelled
                              ? "Order Cancelled"
                              : (isDelivered ? "Order Delivered" : status),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w900,
                            color: isCancelled
                                ? const Color(0xFFDC2626)
                                : (isDelivered ? const Color(0xFF15803D) : AppColors.primaryDark),
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isCancelled && cancelReason.isNotEmpty
                              ? "Reason: $cancelReason${cancelledBy.isNotEmpty ? ' ($cancelledBy)' : ''}"
                              : "$paymentMethod${paymentStatus.isNotEmpty ? ' • $paymentStatus' : ''}",
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: isCancelled ? const Color(0xFFB91C1C) : AppColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            if (_isLoadingDetails)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: LinearProgressIndicator(minHeight: 3, color: AppColors.primary),
              ),

            // Customer Details
            _buildSectionCard(
              title: "Customer Details",
              icon: Icons.person_rounded,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildKeyValueRow("Name", cName),
                  if (cPhone.isNotEmpty) _buildKeyValueRow("Phone", cPhone),
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.location_on_rounded, size: 16, color: Color(0xFFEF4444)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          address,
                          style: const TextStyle(fontSize: 13, color: AppColors.textPrimary, fontWeight: FontWeight.w500),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // Ordered Items
            _buildSectionCard(
              title: shopName.isNotEmpty ? "Items • $shopName" : "Order Items",
              icon: Icons.restaurant_menu_rounded,
              child: Column(
                children: items.map((it) {
                  final name = (it['name'] ?? 'Item').toString();
                  final hotel = (it['hotel_name'] ?? it['hotelName'] ?? it['hotel'] ?? '').toString().trim();
                  final qty = int.tryParse(it['quantity']?.toString() ?? '') ?? 1;
                  final price = _toDouble(it['price']);
                  final lineTotal = _toDouble(it['total']) > 0 ? _toDouble(it['total']) : (price * qty);
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: AppColors.primaryLight,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            "${qty}x",
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: AppColors.primaryDark),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
                              ),
                              if (hotel.isNotEmpty)
                                Text(
                                  hotel,
                                  style: const TextStyle(fontSize: 11.5, color: AppColors.textSecondary),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          lineTotal > 0 ? "₹${lineTotal.toStringAsFixed(0)}" : "-",
                          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: AppColors.textPrimary),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),

            // Price Breakdown
            _buildSectionCard(
              title: "Payment Summary",
              icon: Icons.receipt_long_rounded,
              child: Column(
                children: [
                  _buildKeyValueRow("Item Total", "₹${itemTotal.toStringAsFixed(0)}"),
                  _buildKeyValueRow(
                    "Delivery Fee",
                    deliveryFee > 0 ? "₹${deliveryFee.toStringAsFixed(0)}" : "FREE",
                  ),
                  if (tipAmount > 0) _buildKeyValueRow("Tip", "₹${tipAmount.toStringAsFixed(0)}"),
                  const Divider(height: 18),
                  _buildKeyValueRow(
                    "Grand Total",
                    "₹${grandTotal.toStringAsFixed(0)}",
                    bold: true,
                    valueColor: isCancelled ? const Color(0xFF9CA3AF) : AppColors.primaryDark,
                  ),
                  const SizedBox(height: 6),
                  _buildKeyValueRow("Payment Method", paymentMethod),
                  if (paymentStatus.isNotEmpty) _buildKeyValueRow("Payment Status", paymentStatus),
                ],
              ),
            ),

            // Bill Images
            _buildSectionCard(
              title: billImages.isNotEmpty ? "Bill Image${billImages.length > 1 ? 's' : ''} (${billImages.length})" : "Bill Image",
              icon: Icons.photo_library_rounded,
              child: billImages.isEmpty
                  ? Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            _isLoadingDetails ? Icons.hourglass_top_rounded : Icons.receipt_outlined,
                            color: AppColors.textMuted,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            _isLoadingDetails
                                ? "Checking for uploaded bill image..."
                                : "No bill image uploaded for this order",
                            style: const TextStyle(fontSize: 13, color: AppColors.textMuted, fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    )
                  : Column(
                      children: List.generate(billImages.length, (index) {
                        final src = billImages[index];
                        return GestureDetector(
                          onTap: () => _openFullScreenImage(billImages, index),
                          child: Container(
                            margin: EdgeInsets.only(bottom: index == billImages.length - 1 ? 0 : 12),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: AppColors.border),
                              color: const Color(0xFFF8FAFC),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: Column(
                              children: [
                                SizedBox(
                                  width: double.infinity,
                                  height: 230,
                                  child: _buildBillImageWidget(src, fit: BoxFit.cover),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  color: AppColors.primarySubtle,
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        "Bill ${index + 1}",
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.primaryDark,
                                        ),
                                      ),
                                      const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.zoom_in_rounded, size: 16, color: AppColors.primaryDark),
                                          SizedBox(width: 4),
                                          Text(
                                            "Tap to zoom",
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w700,
                                              color: AppColors.primaryDark,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }),
                    ),
            ),

            // Timeline
            if (timelineEntries.isNotEmpty)
              _buildSectionCard(
                title: "Order Timeline",
                icon: Icons.schedule_rounded,
                child: Column(
                  children: timelineEntries
                      .map((entry) => _buildKeyValueRow(entry.key, entry.value))
                      .toList(),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _BillImageViewerPage extends StatefulWidget {
  final List<String> images;
  final int initialIndex;
  final Widget Function(String source) imageBuilder;

  const _BillImageViewerPage({
    required this.images,
    required this.initialIndex,
    required this.imageBuilder,
  });

  @override
  State<_BillImageViewerPage> createState() => _BillImageViewerPageState();
}

class _BillImageViewerPageState extends State<_BillImageViewerPage> {
  late PageController _pageController;
  late int _currentIndex;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageController = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        iconTheme: const IconThemeData(color: Colors.white),
        title: Text(
          widget.images.length > 1
              ? "Bill Image ${_currentIndex + 1} / ${widget.images.length}"
              : "Bill Image",
          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
        ),
      ),
      body: PageView.builder(
        controller: _pageController,
        itemCount: widget.images.length,
        onPageChanged: (idx) => setState(() => _currentIndex = idx),
        itemBuilder: (context, idx) {
          return InteractiveViewer(
            minScale: 0.8,
            maxScale: 4.5,
            child: Center(child: widget.imageBuilder(widget.images[idx])),
          );
        },
      ),
    );
  }
}
