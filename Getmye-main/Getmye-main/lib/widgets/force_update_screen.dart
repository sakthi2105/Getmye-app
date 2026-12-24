import 'package:flutter/material.dart';
import '../services/app_update_service.dart';
import '../splash_screen.dart';
import '../theme/app_theme.dart';

class ForceUpdateScreen extends StatefulWidget {
  final AppUpdateResult updateResult;

  const ForceUpdateScreen({
    super.key,
    required this.updateResult,
  });

  @override
  State<ForceUpdateScreen> createState() => _ForceUpdateScreenState();
}

class _ForceUpdateScreenState extends State<ForceUpdateScreen> {
  bool _isOpeningStore = false;
  bool _isRechecking = false;

  @override
  void initState() {
    super.initState();
    AppUpdateService.instance.isForceUpdateUiActive = true;
  }

  @override
  void dispose() {
    AppUpdateService.instance.isForceUpdateUiActive = false;
    super.dispose();
  }

  Future<void> _handleRecheck() async {
    if (_isRechecking) return;
    setState(() => _isRechecking = true);
    try {
      final result = await AppUpdateService.instance.checkForUpdate();
      if (!mounted) return;
      if (result != null && !result.updateRequired) {
        AppUpdateService.instance.isForceUpdateUiActive = false;
        Navigator.pushAndRemoveUntil(
          context,
          MaterialPageRoute(builder: (_) => const SplashScreen()),
          (route) => false,
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Please update to v${widget.updateResult.latestVersion} on Google Play to continue.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isRechecking = false);
    }
  }

  Future<void> _handleUpdateTap() async {
    if (_isOpeningStore) return;
    setState(() => _isOpeningStore = true);
    try {
      await AppUpdateService.instance.openPlayStore(widget.updateResult.playStoreUrl);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Unable to open Google Play Store. Please update Getmye manually.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isOpeningStore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = widget.updateResult;
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: AppColors.background,
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Container(
                width: double.infinity,
                constraints: const BoxConstraints(maxWidth: 400),
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: AppColors.border),
                  boxShadow: AppColors.floatingShadow,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 88,
                      height: 88,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(22),
                        border: Border.all(color: AppColors.border),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(0xFF142B4A).withValues(alpha: 0.14),
                            blurRadius: 18,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: Image.asset(
                          'assets/G_LOGO.PNG',
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      info.title,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      info.message,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 14,
                        height: 1.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: AppColors.primarySubtle,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Current: v${info.currentVersion} (${info.currentBuild})',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const Icon(Icons.arrow_forward_rounded, size: 16, color: AppColors.primary),
                          Text(
                            'Latest: v${info.latestVersion} (${info.latestBuild})',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: AppColors.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        onPressed: _isOpeningStore ? null : _handleUpdateTap,
                        icon: _isOpeningStore
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.shop_rounded, size: 20),
                        label: Text(
                          _isOpeningStore ? 'Opening Play Store...' : 'Update Now',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextButton.icon(
                      onPressed: _isRechecking ? null : _handleRecheck,
                      icon: _isRechecking
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh_rounded, size: 16),
                      label: Text(
                        _isRechecking ? 'Checking...' : 'Check Update Status',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
