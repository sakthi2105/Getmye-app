import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import '../config/api_config.dart';
import '../theme/admin_theme.dart';
import '../widgets/env_switcher_button.dart';

class ScheduledNotificationsPage extends StatefulWidget {
  const ScheduledNotificationsPage({super.key});

  @override
  State<ScheduledNotificationsPage> createState() =>
      _ScheduledNotificationsPageState();
}

class _ScheduledNotificationsPageState
    extends State<ScheduledNotificationsPage> {
  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _bodyController = TextEditingController();
  final TextEditingController _customerSearchController =
      TextEditingController();

  String _targetType = 'all'; // 'all' | 'selected'
  final Set<String> _selectedUserIds = {};
  String _scheduleMode = 'single'; // 'single' | 'range'
  DateTime _scheduledDateTime = _defaultNoonToday();

  // Date Range schedule state
  DateTime _rangeStartDate = _dateOnly(DateTime.now());
  DateTime _rangeEndDate = _dateOnly(DateTime.now().add(const Duration(days: 6)));
  final List<TimeOfDay> _rangeTimes = [const TimeOfDay(hour: 12, minute: 0)];

  List<dynamic> _customers = [];
  List<dynamic> _scheduledList = [];
  bool _isLoadingCustomers = false;
  bool _isLoadingList = true;
  bool _isSubmitting = false;
  String _customerSearch = '';

  static DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  static DateTime _defaultNoonToday() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day, 12, 0);
  }

  @override
  void initState() {
    super.initState();
    _fetchAll();
  }

  @override
  void dispose() {
    _titleController.dispose();
    _bodyController.dispose();
    _customerSearchController.dispose();
    super.dispose();
  }

  Future<void> _fetchAll() async {
    await Future.wait([
      _fetchScheduledNotifications(),
      _fetchCustomers(),
    ]);
  }

  Future<void> _fetchScheduledNotifications() async {
    setState(() => _isLoadingList = true);
    try {
      final res = await http
          .get(AdminApiConfig.scheduledNotificationsList)
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body);
        if (mounted &&
            decoded is Map<String, dynamic> &&
            decoded['notifications'] is List) {
          setState(() {
            _scheduledList = decoded['notifications'] as List;
          });
        }
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _isLoadingList = false);
    }
  }

  Future<void> _fetchCustomers() async {
    setState(() => _isLoadingCustomers = true);
    try {
      final res = await http
          .get(AdminApiConfig.customersAll)
          .timeout(const Duration(seconds: 12));
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body);
        if (mounted &&
            decoded is Map<String, dynamic> &&
            decoded['customers'] is List) {
          setState(() {
            _customers = decoded['customers'] as List;
          });
        }
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _isLoadingCustomers = false);
    }
  }

  List<dynamic> get _filteredCustomers {
    if (_customerSearch.trim().isEmpty) return _customers;
    final q = _customerSearch.toLowerCase().trim();
    return _customers.where((c) {
      final name = (c['name'] ?? '').toString().toLowerCase();
      final mobile = (c['mobile_number'] ?? '').toString().toLowerCase();
      final userId = (c['user_id'] ?? '').toString().toLowerCase();
      return name.contains(q) || mobile.contains(q) || userId.contains(q);
    }).toList();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _scheduledDateTime,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _scheduledDateTime = DateTime(
        picked.year,
        picked.month,
        picked.day,
        _scheduledDateTime.hour,
        _scheduledDateTime.minute,
      );
    });
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_scheduledDateTime),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _scheduledDateTime = DateTime(
        _scheduledDateTime.year,
        _scheduledDateTime.month,
        _scheduledDateTime.day,
        picked.hour,
        picked.minute,
      );
    });
  }

  Future<void> _pickRangeStartDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _rangeStartDate,
      firstDate: _dateOnly(DateTime.now()),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _rangeStartDate = _dateOnly(picked);
      if (_rangeEndDate.isBefore(_rangeStartDate)) {
        _rangeEndDate = _rangeStartDate;
      }
    });
  }

  Future<void> _pickRangeEndDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _rangeEndDate.isBefore(_rangeStartDate)
          ? _rangeStartDate
          : _rangeEndDate,
      firstDate: _rangeStartDate,
      lastDate: _rangeStartDate.add(const Duration(days: 364)),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _rangeEndDate = _dateOnly(picked);
    });
  }

  Future<void> _editRangeTime(int index) async {
    final picked = await showTimePicker(
      context: context,
      initialTime: _rangeTimes[index],
    );
    if (picked == null || !mounted) return;
    setState(() {
      _rangeTimes[index] = picked;
    });
  }

  Future<void> _addRangeTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 18, minute: 0),
    );
    if (picked == null || !mounted) return;
    final exists = _rangeTimes.any(
      (t) => t.hour == picked.hour && t.minute == picked.minute,
    );
    if (exists) {
      _showSnack('This time is already added', isError: true);
      return;
    }
    setState(() {
      _rangeTimes.add(picked);
      _rangeTimes.sort((a, b) {
        final am = a.hour * 60 + a.minute;
        final bm = b.hour * 60 + b.minute;
        return am.compareTo(bm);
      });
    });
  }

  String _formatTimeOfDay(TimeOfDay t) {
    final now = DateTime.now();
    final dt = DateTime(now.year, now.month, now.day, t.hour, t.minute);
    return DateFormat('hh:mm a').format(dt);
  }

  String _toHHmm(TimeOfDay t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  int get _rangeDaysCount =>
      _rangeEndDate.difference(_rangeStartDate).inDays + 1;

  Future<void> _scheduleNotification() async {
    final title = _titleController.text.trim();
    final body = _bodyController.text.trim();

    if (title.isEmpty) {
      _showSnack('Please enter a notification title', isError: true);
      return;
    }
    if (body.isEmpty) {
      _showSnack('Please enter a notification body', isError: true);
      return;
    }
    if (_targetType == 'selected' && _selectedUserIds.isEmpty) {
      _showSnack('Please select at least one customer', isError: true);
      return;
    }

    setState(() => _isSubmitting = true);
    try {
      if (_scheduleMode == 'range') {
        if (_rangeTimes.isEmpty) {
          _showSnack('Please add at least one schedule time', isError: true);
          return;
        }
        final res = await http
            .post(
              AdminApiConfig.scheduledNotificationsRangeCreate,
              headers: {'Content-Type': 'application/json'},
              body: json.encode({
                'title': title,
                'body': body,
                'target_type': _targetType,
                'target_user_ids':
                    _targetType == 'selected' ? _selectedUserIds.toList() : [],
                'start_date': DateFormat('yyyy-MM-dd').format(_rangeStartDate),
                'end_date': DateFormat('yyyy-MM-dd').format(_rangeEndDate),
                'times': _rangeTimes.map(_toHHmm).toList(),
                'timezone_offset_minutes':
                    DateTime.now().timeZoneOffset.inMinutes,
              }),
            )
            .timeout(const Duration(seconds: 15));

        if (!mounted) return;
        if (res.statusCode == 201 || res.statusCode == 200) {
          final decoded = json.decode(res.body);
          final createdCount = decoded is Map ? (decoded['created_count'] ?? 0) : 0;
          final skippedCount = decoded is Map ? (decoded['skipped_past_count'] ?? 0) : 0;
          _titleController.clear();
          _bodyController.clear();
          setState(() {
            _selectedUserIds.clear();
          });
          final skippedNote = skippedCount > 0
              ? ' ($skippedCount past slot(s) skipped)'
              : '';
          _showSnack(
            'Scheduled $createdCount notification(s) from ${DateFormat('dd MMM').format(_rangeStartDate)} to ${DateFormat('dd MMM').format(_rangeEndDate)}$skippedNote',
          );
          await _fetchScheduledNotifications();
        } else {
          String err = 'HTTP ${res.statusCode}';
          try {
            final d = json.decode(res.body);
            if (d is Map && d['error'] != null) err = d['error'].toString();
          } catch (_) {}
          _showSnack('Failed: $err', isError: true);
        }
      } else {
        final res = await http
            .post(
              AdminApiConfig.scheduledNotificationsCreate,
              headers: {'Content-Type': 'application/json'},
              body: json.encode({
                'title': title,
                'body': body,
                'target_type': _targetType,
                'target_user_ids':
                    _targetType == 'selected' ? _selectedUserIds.toList() : [],
                'scheduled_at': _scheduledDateTime.toUtc().toIso8601String(),
              }),
            )
            .timeout(const Duration(seconds: 12));

        if (!mounted) return;
        if (res.statusCode == 201 || res.statusCode == 200) {
          _titleController.clear();
          _bodyController.clear();
          setState(() {
            _selectedUserIds.clear();
          });
          _showSnack(
            'Notification scheduled for ${DateFormat('dd MMM, hh:mm a').format(_scheduledDateTime)}',
          );
          await _fetchScheduledNotifications();
        } else {
          String err = 'HTTP ${res.statusCode}';
          try {
            final d = json.decode(res.body);
            if (d is Map && d['error'] != null) err = d['error'].toString();
          } catch (_) {}
          _showSnack('Failed: $err', isError: true);
        }
      }
    } catch (_) {
      if (mounted) {
        _showSnack('Server unreachable (${AdminApiConfig.baseUrl})', isError: true);
      }
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  Future<void> _deleteScheduledNotification(String id) async {
    try {
      final res = await http
          .delete(AdminApiConfig.scheduledNotificationsDelete(id))
          .timeout(const Duration(seconds: 8));
      if (!mounted) return;
      if (res.statusCode == 200) {
        _showSnack('Scheduled notification removed');
        await _fetchScheduledNotifications();
      } else {
        _showSnack('Failed to delete notification', isError: true);
      }
    } catch (_) {
      if (mounted) _showSnack('Delete failed', isError: true);
    }
  }

  Future<void> _deleteBatchNotifications(String batchId) async {
    try {
      final res = await http
          .delete(AdminApiConfig.scheduledNotificationsBatchDelete(batchId))
          .timeout(const Duration(seconds: 10));
      if (!mounted) return;
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body);
        final count = decoded is Map ? (decoded['deleted_count'] ?? 0) : 0;
        _showSnack('Removed $count notification(s) from date range batch');
        await _fetchScheduledNotifications();
      } else {
        _showSnack('Failed to delete batch', isError: true);
      }
    } catch (_) {
      if (mounted) _showSnack('Batch delete failed', isError: true);
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError ? AdminColors.danger : AdminColors.success,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AdminColors.background,
      appBar: AppBar(
        title: const Text('Customer Notifications Scheduler'),
        actions: [
          EnvSwitcherButton(onEnvironmentChanged: _fetchAll),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _fetchAll,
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
        onRefresh: _fetchAll,
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 960),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildComposerCard(),
                  const SizedBox(height: 20),
                  _buildHistorySection(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildComposerCard() {
    final formattedSchedule =
        DateFormat('dd MMM yyyy, hh:mm a').format(_scheduledDateTime);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AdminColors.border),
        boxShadow: const [
          BoxShadow(
              color: Color(0x05000000), blurRadius: 8, offset: Offset(0, 3)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: AdminColors.primaryLight,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.notifications_active_rounded,
                    color: AdminColors.primaryDark, size: 20),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Schedule Customer Notification',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: AdminColors.textPrimary,
                      ),
                    ),
                    Text(
                      'Set a custom title, body, target customers, and delivery time (e.g. 12:00 PM).',
                      style: TextStyle(
                          fontSize: 12, color: AdminColors.textSecondary),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // Title
          TextField(
            controller: _titleController,
            decoration: InputDecoration(
              labelText: 'Notification Title',
              hintText: 'e.g. Lunch Special Offer!',
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          const SizedBox(height: 12),

          // Body
          TextField(
            controller: _bodyController,
            maxLines: 3,
            decoration: InputDecoration(
              labelText: 'Notification Body / Message',
              hintText:
                  'e.g. Order your favorite lunch now & enjoy fast delivery!',
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          const SizedBox(height: 16),

          // Target Audience
          const Text(
            'Target Audience',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AdminColors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: Text('All Customers (${_customers.length})'),
                selected: _targetType == 'all',
                selectedColor: AdminColors.primary,
                labelStyle: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: _targetType == 'all'
                      ? Colors.white
                      : AdminColors.textSecondary,
                ),
                onSelected: (v) {
                  if (v) setState(() => _targetType = 'all');
                },
              ),
              ChoiceChip(
                label: Text('Selected Customers (${_selectedUserIds.length})'),
                selected: _targetType == 'selected',
                selectedColor: AdminColors.primary,
                labelStyle: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: _targetType == 'selected'
                      ? Colors.white
                      : AdminColors.textSecondary,
                ),
                onSelected: (v) {
                  if (v) setState(() => _targetType = 'selected');
                },
              ),
            ],
          ),

          if (_targetType == 'selected') ...[
            const SizedBox(height: 12),
            _buildCustomerPicker(),
          ],

          const SizedBox(height: 16),

          // Schedule Mode
          const Text(
            'Schedule Mode',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AdminColors.textPrimary,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: const Text('Single Date & Time'),
                selected: _scheduleMode == 'single',
                selectedColor: AdminColors.primary,
                labelStyle: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: _scheduleMode == 'single'
                      ? Colors.white
                      : AdminColors.textSecondary,
                ),
                onSelected: (v) {
                  if (v) setState(() => _scheduleMode = 'single');
                },
              ),
              ChoiceChip(
                label: const Text('Start & End Date Range'),
                selected: _scheduleMode == 'range',
                selectedColor: AdminColors.primary,
                labelStyle: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: _scheduleMode == 'range'
                      ? Colors.white
                      : AdminColors.textSecondary,
                ),
                onSelected: (v) {
                  if (v) setState(() => _scheduleMode = 'range');
                },
              ),
            ],
          ),
          const SizedBox(height: 16),

          if (_scheduleMode == 'single') ...[
            // Schedule Time (Single)
            const Text(
              'Schedule Date & Time',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AdminColors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: _pickDate,
                  icon: const Icon(Icons.calendar_today_rounded, size: 16),
                  label: Text(DateFormat('dd MMM yyyy').format(_scheduledDateTime)),
                ),
                OutlinedButton.icon(
                  onPressed: _pickTime,
                  icon: const Icon(Icons.access_time_rounded, size: 16),
                  label: Text(DateFormat('hh:mm a').format(_scheduledDateTime)),
                ),
                ActionChip(
                  avatar: const Icon(Icons.wb_sunny_outlined, size: 16),
                  label: const Text('Today 12:00 PM'),
                  onPressed: () {
                    final now = DateTime.now();
                    setState(() {
                      _scheduledDateTime =
                          DateTime(now.year, now.month, now.day, 12, 0);
                    });
                  },
                ),
                ActionChip(
                  avatar: const Icon(Icons.event_rounded, size: 16),
                  label: const Text('Tomorrow 12:00 PM'),
                  onPressed: () {
                    final tmr = DateTime.now().add(const Duration(days: 1));
                    setState(() {
                      _scheduledDateTime =
                          DateTime(tmr.year, tmr.month, tmr.day, 12, 0);
                    });
                  },
                ),
                ActionChip(
                  avatar: const Icon(Icons.flash_on_rounded, size: 16),
                  label: const Text('Send Now'),
                  onPressed: () {
                    setState(() => _scheduledDateTime = DateTime.now());
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Scheduled for: $formattedSchedule',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AdminColors.primaryDark,
              ),
            ),
          ] else ...[
            // Date Range & Times
            const Text(
              'Start Date & End Date',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AdminColors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: _pickRangeStartDate,
                  icon: const Icon(Icons.date_range_rounded, size: 16),
                  label: Text(
                    'Start: ${DateFormat('dd MMM yyyy').format(_rangeStartDate)}',
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: _pickRangeEndDate,
                  icon: const Icon(Icons.event_available_rounded, size: 16),
                  label: Text(
                    'End: ${DateFormat('dd MMM yyyy').format(_rangeEndDate)}',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            const Text(
              'Daily Notification Time(s)',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AdminColors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (int i = 0; i < _rangeTimes.length; i++)
                  Container(
                    key: ValueKey('range_time_${_rangeTimes[i].hour}_${_rangeTimes[i].minute}'),
                    decoration: BoxDecoration(
                      color: AdminColors.primaryLight,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: AdminColors.primary.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => _editRangeTime(i),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 7),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.access_time_rounded,
                                    size: 16, color: AdminColors.primaryDark),
                                const SizedBox(width: 6),
                                Text(
                                  _formatTimeOfDay(_rangeTimes[i]),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 13,
                                    color: AdminColors.primaryDark,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_rangeTimes.length > 1)
                          InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () => setState(() => _rangeTimes.removeAt(i)),
                            child: const Padding(
                              padding: EdgeInsets.only(
                                  left: 2, right: 8, top: 7, bottom: 7),
                              child: Icon(Icons.close_rounded,
                                  size: 16, color: AdminColors.primaryDark),
                            ),
                          ),
                      ],
                    ),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.add_alarm_rounded, size: 16),
                  label: const Text('Add Time'),
                  onPressed: _addRangeTime,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Auto-schedule for $_rangeDaysCount day(s) × ${_rangeTimes.length} time(s)/day (up to ${_rangeDaysCount * _rangeTimes.length} notifications)',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AdminColors.primaryDark,
              ),
            ),
          ],
          const SizedBox(height: 16),

          SizedBox(
            width: double.infinity,
            height: 46,
            child: ElevatedButton.icon(
              onPressed: _isSubmitting ? null : _scheduleNotification,
              style: ElevatedButton.styleFrom(
                backgroundColor: AdminColors.primaryDark,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              icon: _isSubmitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.schedule_send_rounded),
              label: Text(
                _isSubmitting
                    ? 'Scheduling...'
                    : (_scheduleMode == 'range'
                        ? 'Schedule Date Range Notifications'
                        : 'Schedule Notification'),
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCustomerPicker() {
    final list = _filteredCustomers;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AdminColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _customerSearchController,
                  onChanged: (v) => setState(() => _customerSearch = v),
                  decoration: InputDecoration(
                    hintText: 'Search customer by name, mobile, or ID...',
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    isDense: true,
                    filled: true,
                    fillColor: Colors.white,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: () {
                  setState(() {
                    for (final c in list) {
                      final uid = (c['user_id'] ?? '').toString().trim();
                      if (uid.isNotEmpty) _selectedUserIds.add(uid);
                    }
                  });
                },
                child: const Text('Select All'),
              ),
              TextButton(
                onPressed: () => setState(() => _selectedUserIds.clear()),
                child: const Text('Clear'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_isLoadingCustomers)
            const Center(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else if (list.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('No customers found',
                  style: TextStyle(color: AdminColors.textSecondary)),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: list.length > 100 ? 100 : list.length,
                itemBuilder: (ctx, idx) {
                  final c = list[idx];
                  final uid = (c['user_id'] ?? '').toString().trim();
                  final name = (c['name'] ?? '').toString().trim();
                  final mobile = (c['mobile_number'] ?? '').toString().trim();
                  final isChecked = _selectedUserIds.contains(uid);
                  return CheckboxListTile(
                    dense: true,
                    value: isChecked,
                    activeColor: AdminColors.primaryDark,
                    onChanged: (val) {
                      if (uid.isEmpty) return;
                      setState(() {
                        if (val == true) {
                          _selectedUserIds.add(uid);
                        } else {
                          _selectedUserIds.remove(uid);
                        }
                      });
                    },
                    title: Text(
                      name.isEmpty ? 'Customer ($uid)' : name,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text(
                      '$mobile • $uid',
                      style: const TextStyle(
                          fontSize: 11, color: AdminColors.textSecondary),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHistorySection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Scheduled & Sent Notifications (${_scheduledList.length})',
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                color: AdminColors.textPrimary,
              ),
            ),
            if (_isLoadingList)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: AdminColors.primary),
              ),
          ],
        ),
        const SizedBox(height: 10),
        if (_scheduledList.isEmpty && !_isLoadingList)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AdminColors.border),
            ),
            child: const Center(
              child: Text(
                'No scheduled notifications yet.',
                style: TextStyle(color: AdminColors.textSecondary),
              ),
            ),
          )
        else
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: _scheduledList.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (ctx, idx) {
              final item = _scheduledList[idx];
              final id = (item['schedule_id'] ?? item['_id'] ?? '').toString();
              final title = (item['title'] ?? '').toString();
              final body = (item['body'] ?? '').toString();
              final status = (item['status'] ?? 'pending').toString().toLowerCase();
              final targetType = (item['target_type'] ?? 'all').toString();
              final targetIds = (item['target_user_ids'] is List)
                  ? (item['target_user_ids'] as List).length
                  : 0;
              final sentCount = item['sent_count'] ?? 0;
              final batchId = (item['batch_id'] ?? '').toString().trim();

              String timeStr = '';
              try {
                final dt =
                    DateTime.parse(item['scheduled_at'].toString()).toLocal();
                timeStr = DateFormat('dd MMM yyyy, hh:mm a').format(dt);
              } catch (_) {}

              Color badgeColor = const Color(0xFFB45309);
              Color badgeBg = const Color(0xFFFEF3C7);
              String statusLabel = status.toUpperCase();
              if (status == 'sent') {
                badgeColor = const Color(0xFF047857);
                badgeBg = const Color(0xFFDCFCE7);
                statusLabel = 'SENT ($sentCount)';
              } else if (status == 'failed') {
                badgeColor = AdminColors.danger;
                badgeBg = AdminColors.dangerLight;
              }

              return Container(
                key: ValueKey(id.isNotEmpty ? id : 'sched_$idx'),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AdminColors.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: badgeBg,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            statusLabel,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: badgeColor,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (batchId.isNotEmpty) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: AdminColors.primaryLight,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Text(
                              'RANGE',
                              style: TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w800,
                                color: AdminColors.primaryDark,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Text(
                          targetType == 'all'
                              ? 'All Customers'
                              : '$targetIds Selected Customers',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: AdminColors.primaryDark,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          timeStr,
                          style: const TextStyle(
                            fontSize: 11,
                            color: AdminColors.textSecondary,
                          ),
                        ),
                        if (batchId.isNotEmpty)
                          IconButton(
                            key: ValueKey('batch_del_$id'),
                            icon: const Icon(Icons.delete_sweep_outlined,
                                size: 18, color: AdminColors.warning),
                            onPressed: () => _deleteBatchNotifications(batchId),
                          ),
                        IconButton(
                          key: ValueKey('del_$id'),
                          icon: const Icon(Icons.delete_outline_rounded,
                              size: 18, color: AdminColors.danger),
                          onPressed: id.isEmpty
                              ? null
                              : () => _deleteScheduledNotification(id),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: AdminColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      body,
                      style: const TextStyle(
                        fontSize: 13,
                        color: AdminColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }
}
