import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../theme/app_theme.dart';
import '../ppp.dart';
import '../profile.dart';
import '../options.dart';
import '../pay.dart';

class CustomerBottomNavBar extends StatefulWidget {
  final int currentIndex;

  const CustomerBottomNavBar({
    super.key,
    required this.currentIndex,
  });

  @override
  State<CustomerBottomNavBar> createState() => _CustomerBottomNavBarState();
}

class _CustomerBottomNavBarState extends State<CustomerBottomNavBar> {
  bool _hasActiveOrder = false;

  @override
  void initState() {
    super.initState();
    _checkActiveOrder();
  }

  Future<void> _checkActiveOrder() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final hasOrder = prefs.getBool('has_active_order') ?? false;
      final activeId = prefs.getString('active_order_id');
      if (mounted) {
        setState(() {
          _hasActiveOrder = hasOrder || (activeId != null && activeId.isNotEmpty);
        });
      }
    } catch (_) {}
  }

  void _onItemTapped(BuildContext context, int index) {
    if (index == widget.currentIndex) return;

    if (index == 0) {
      if (Navigator.canPop(context)) {
        Navigator.popUntil(context, (route) => route.isFirst);
      } else {
        Navigator.pushAndRemoveUntil(
          context,
          PageRouteBuilder(
            pageBuilder: (_, __, ___) => const HomePage(),
            transitionDuration: Duration.zero,
          ),
          (route) => false,
        );
      }
      return;
    }

    Widget destination;
    switch (index) {
      case 1:
        destination = const ProfilePage();
        break;
      case 2:
        destination = const PaymentPage();
        break;
      case 3:
        destination = const OptionsPage(isDarkMode: false);
        break;
      default:
        destination = const HomePage();
    }

    final route = PageRouteBuilder(
      pageBuilder: (_, __, ___) => destination,
      transitionDuration: Duration.zero,
    );

    if (widget.currentIndex == 0) {
      Navigator.push(context, route);
    } else {
      Navigator.pushReplacement(context, route);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: AppColors.border, width: 1)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 60,
          child: Row(
            children: [
              _buildNavItem(
                context: context,
                index: 0,
                icon: Icons.home_outlined,
                activeIcon: Icons.home_rounded,
                label: 'Home',
              ),
              _buildNavItem(
                context: context,
                index: 1,
                icon: Icons.person_outline_rounded,
                activeIcon: Icons.person_rounded,
                label: 'Profile',
              ),
              _buildNavItem(
                context: context,
                index: 2,
                icon: Icons.delivery_dining_outlined,
                activeIcon: Icons.delivery_dining_rounded,
                label: 'Orders',
                showBadge: _hasActiveOrder,
              ),
              _buildNavItem(
                context: context,
                index: 3,
                icon: Icons.menu_rounded,
                activeIcon: Icons.menu_rounded,
                label: 'Options',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNavItem({
    required BuildContext context,
    required int index,
    required IconData icon,
    required IconData activeIcon,
    required String label,
    bool showBadge = false,
  }) {
    final isSelected = index == widget.currentIndex;

    Widget iconWidget = Icon(
      isSelected ? activeIcon : icon,
      color: isSelected ? AppColors.primaryDark : AppColors.textSecondary,
      size: 24,
    );

    if (showBadge) {
      iconWidget = Stack(
        clipBehavior: Clip.none,
        children: [
          iconWidget,
          Positioned(
            right: -2,
            top: -2,
            child: Container(
              width: 9,
              height: 9,
              decoration: const BoxDecoration(
                color: Color(0xFF10B981),
                shape: BoxShape.circle,
              ),
            ),
          ),
        ],
      );
    }

    return Expanded(
      child: InkWell(
        onTap: () => _onItemTapped(context, index),
        borderRadius: BorderRadius.circular(12),
        child: Center(
          child: isSelected
              ? Container(
                  padding: const EdgeInsets.all(8),
                  decoration: const BoxDecoration(
                    color: AppColors.primaryLight,
                    shape: BoxShape.circle,
                  ),
                  child: iconWidget,
                )
              : iconWidget,
        ),
      ),
    );
  }
}
