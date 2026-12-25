import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import '../config/api_config.dart';
import '../theme/admin_theme.dart';
import '../widgets/env_switcher_button.dart';

class CustomersManagementPage extends StatefulWidget {
  const CustomersManagementPage({super.key});

  @override
  State<CustomersManagementPage> createState() => _CustomersManagementPageState();
}

class _CustomersManagementPageState extends State<CustomersManagementPage> {
  List<dynamic> customers = [];
  int _visibleLimit = 30;
  bool isLoading = true;
  String searchQuery = '';
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    fetchCustomers();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> fetchCustomers() async {
    setState(() => isLoading = true);
    try {
      final response = await http
          .get(AdminApiConfig.customersAll)
          .timeout(const Duration(seconds: 12));
      if (response.statusCode == 200) {
        final decoded = json.decode(response.body);
        if (mounted && decoded is Map<String, dynamic> && decoded['customers'] is List) {
          setState(() {
            customers = decoded['customers'] as List;
            _visibleLimit = 30;
          });
        }
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  List<dynamic> get filteredCustomers {
    if (searchQuery.trim().isEmpty) return customers;
    final q = searchQuery.toLowerCase().trim();
    return customers.where((c) {
      final name = (c['name'] ?? '').toString().toLowerCase();
      final mobile = (c['mobile_number'] ?? '').toString().toLowerCase();
      final email = (c['email'] ?? '').toString().toLowerCase();
      final userId = (c['user_id'] ?? '').toString().toLowerCase();
      return name.contains(q) || mobile.contains(q) || email.contains(q) || userId.contains(q);
    }).toList();
  }

  Future<void> _confirmAndDeleteCustomer(String userId, String name) async {
    final displayName = name.trim().isEmpty ? userId : name;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Icon(Icons.person_remove_rounded, color: AdminColors.danger),
            const SizedBox(width: 8),
            Expanded(child: Text('Delete "$displayName"?')),
          ],
        ),
        content: Text(
          'This will permanently delete customer #$userId, their saved addresses, and notifications from the database. This action cannot be undone.',
          style: const TextStyle(fontSize: 13, color: AdminColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AdminColors.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      final res = await http.delete(AdminApiConfig.customerDelete(userId));
      if (!mounted) return;
      if (res.statusCode == 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Customer #$userId deleted from database'),
            backgroundColor: AdminColors.success,
          ),
        );
        await fetchCustomers();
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
            content: Text('Failed to delete customer: $errMsg'),
            backgroundColor: AdminColors.danger,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Delete failed: $e'),
          backgroundColor: AdminColors.danger,
        ),
      );
    }
  }

  String _formatDate(dynamic ts) {
    if (ts == null) return 'Unknown';
    try {
      final dt = DateTime.parse(ts.toString()).toLocal();
      return DateFormat('dd MMM yyyy').format(dt);
    } catch (_) {
      return 'Unknown';
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = filteredCustomers;
    return Scaffold(
      backgroundColor: AdminColors.background,
      appBar: AppBar(
        title: const Text('Customers Directory'),
        actions: [
          EnvSwitcherButton(onEnvironmentChanged: fetchCustomers),
          const SizedBox(width: 6),
          IconButton(
            tooltip: 'Refresh customers',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: fetchCustomers,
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
        onRefresh: fetchCustomers,
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: AdminColors.border),
                    ),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(9),
                          decoration: BoxDecoration(
                            color: AdminColors.primaryLight,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Icon(Icons.people_rounded, color: AdminColors.primaryDark, size: 22),
                        ),
                        const SizedBox(width: 12),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${customers.length} Registered Customers',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: AdminColors.textPrimary,
                              ),
                            ),
                            const Text(
                              'Search or permanently remove customer accounts from database',
                              style: TextStyle(fontSize: 12, color: AdminColors.textSecondary),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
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
                        hintText: 'Search by customer name, mobile, email, or User ID...',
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
                  const SizedBox(height: 16),
                  if (isLoading && customers.isEmpty)
                    const Center(
                      child: Padding(
                        padding: EdgeInsets.all(40),
                        child: CircularProgressIndicator(color: AdminColors.primary),
                      ),
                    )
                  else if (list.isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(40),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AdminColors.border),
                      ),
                      child: const Column(
                        children: [
                          Icon(Icons.person_off_outlined, size: 44, color: AdminColors.textMuted),
                          SizedBox(height: 10),
                          Text(
                            'No customers found',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AdminColors.textPrimary),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: list.length > _visibleLimit ? _visibleLimit : list.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 12),
                      itemBuilder: (context, index) => _buildCustomerCard(list[index]),
                    ),
                    if (list.length > _visibleLimit) ...[
                      const SizedBox(height: 16),
                      Center(
                        child: OutlinedButton.icon(
                          onPressed: () => setState(() => _visibleLimit += 30),
                          icon: const Icon(Icons.expand_more_rounded),
                          label: Text(
                            'Load More (${list.length - _visibleLimit} remaining)',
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

  Widget _buildCustomerCard(dynamic c) {
    final userId = (c['user_id'] ?? '').toString();
    final name = (c['name'] ?? '').toString().trim();
    final displayName = name.isEmpty ? 'Customer' : name;
    final mobile = (c['mobile_number'] ?? 'Not provided').toString();
    final email = (c['email'] ?? '').toString();
    final ordersCount = c['orders_count'] ?? 0;
    final joinedStr = _formatDate(c['created_at']);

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
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: AdminColors.primaryLight,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AdminColors.primarySubtle),
            ),
            child: Center(
              child: Text(
                displayName[0].toUpperCase(),
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: AdminColors.primaryDark,
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        displayName,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: AdminColors.textPrimary,
                        ),
                      ),
                    ),
                    if (userId.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '#$userId',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AdminColors.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  email.isNotEmpty ? '$mobile  •  $email' : mobile,
                  style: const TextStyle(fontSize: 12, color: AdminColors.textSecondary),
                ),
                const SizedBox(height: 4),
                Text(
                  'Orders: $ordersCount  •  Joined: $joinedStr',
                  style: const TextStyle(fontSize: 11, color: AdminColors.textMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton.icon(
            onPressed: userId.isEmpty ? null : () => _confirmAndDeleteCustomer(userId, displayName),
            icon: const Icon(Icons.delete_outline_rounded, size: 16),
            label: const Text('Delete'),
            style: OutlinedButton.styleFrom(
              foregroundColor: AdminColors.danger,
              side: const BorderSide(color: Color(0xFFFECACA)),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            ),
          ),
        ],
      ),
    );
  }
}
