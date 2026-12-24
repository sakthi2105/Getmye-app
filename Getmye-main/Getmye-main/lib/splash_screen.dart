import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'api_config.dart';
import 'theme/app_theme.dart';
import 'ppp.dart';
import 'homed.dart';
import 'dperson.dart';
import 'main.dart';
import 'services/app_update_service.dart';
import 'widgets/force_update_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _logoScaleAnimation;
  late Animation<double> _logoFadeAnimation;
  late Animation<double> _textFadeAnimation;
  late Animation<Offset> _textSlideAnimation;
  late Animation<double> _taglineFadeAnimation;
  late Animation<double> _footerFadeAnimation;
  late Animation<Offset> _footerSlideAnimation;

  @override
  void initState() {
    super.initState();

    // Fast, crisp reveal animation (optimized for elegant opening)
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 750),
    );

    // 1. Logo scales smoothly with slight bounce
    _logoScaleAnimation = Tween<double>(begin: 0.7, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.6, curve: Curves.easeOutBack),
      ),
    );

    _logoFadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.45, curve: Curves.easeIn),
      ),
    );

    // 2. "GETMYE" text slides up and reveals
    _textSlideAnimation =
        Tween<Offset>(begin: const Offset(0, 0.35), end: Offset.zero).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.2, 0.7, curve: Curves.easeOutCubic),
      ),
    );

    _textFadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.2, 0.65, curve: Curves.easeIn),
      ),
    );

    // 3. Tagline fades in
    _taglineFadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.45, 0.85, curve: Curves.easeIn),
      ),
    );

    // 4. "Proud product of" & Coderead logo slides & fades in (like Instagram from Meta)
    _footerFadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.35, 0.95, curve: Curves.easeIn),
      ),
    );
    _footerSlideAnimation = Tween<Offset>(
      begin: const Offset(0, 0.25),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.35, 0.95, curve: Curves.easeOutCubic),
      ),
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _controller.forward();
      }
    });
    _startTimerAndNavigate();
  }

  Future<void> _startTimerAndNavigate() async {
    bool isLoggedIn = false;
    String accountType = 'customer';
    AppUpdateResult? updateResult;

    // Check persistent session & forced update status in parallel while branded reveal plays (1200ms)
    await Future.wait([
      () async {
        try {
          final prefs = await SharedPreferences.getInstance();
          isLoggedIn = prefs.getBool('is_logged_in') ?? false;
          accountType = prefs.getString('account_type') ?? 'customer';
        } catch (e) {
          debugPrint('SplashScreen session check failed: $e');
        }
      }(),
      () async {
        updateResult = await AppUpdateService.instance.checkForUpdate();
      }(),
      Future.delayed(const Duration(milliseconds: 1200)),
    ]);

    if (!mounted) return;

    final Widget target;
    if (updateResult != null && updateResult!.updateRequired) {
      target = ForceUpdateScreen(updateResult: updateResult!);
    } else if (isLoggedIn) {
      if (accountType == 'partner') {
        Widget partnerTarget = const DeliveryHomePage();
        try {
          final prefs = await SharedPreferences.getInstance();
          final dpId = (prefs.getString('d_id') ?? '').trim();
          if (dpId.isNotEmpty) {
            String kycStatus = '';
            final res = await http
                .get(ApiConfig.partnerById(dpId))
                .timeout(const Duration(seconds: 5));
            if (res.statusCode == 200) {
              final data = jsonDecode(res.body);
              kycStatus = (data['know_your_partner_status'] ?? '')
                  .toString()
                  .toLowerCase()
                  .trim();
            }
            if (kycStatus.isEmpty) {
              final kycRes = await http
                  .get(ApiConfig.partnerKycDetails(dpId))
                  .timeout(const Duration(seconds: 5));
              if (kycRes.statusCode == 200) {
                final decoded = jsonDecode(kycRes.body);
                if (decoded is List && decoded.isNotEmpty && decoded[0] is Map) {
                  kycStatus = (decoded[0]['know_your_partner_status'] ?? '')
                      .toString()
                      .toLowerCase()
                      .trim();
                } else if (decoded is Map) {
                  kycStatus = (decoded['know_your_partner_status'] ?? '')
                      .toString()
                      .toLowerCase()
                      .trim();
                }
              }
            }
            if (kycStatus.isNotEmpty &&
                kycStatus != 'completed' &&
                kycStatus != 'approved') {
              await prefs.setBool('is_logged_in', false);
              await prefs.setBool('d_is_online', false);
              partnerTarget = PartnerApprovalWaitingPage(
                dpId: dpId,
                partnerName: (prefs.getString('d_name') ?? '').trim(),
                mobileNumber: (prefs.getString('d_phone') ?? '').trim(),
              );
            }
          }
        } catch (_) {}
        target = partnerTarget;
      } else {
        target = const HomePage();
      }
    } else {
      target = const LoginPage(initialIsSignUp: true);
    }

    // Cross-fade seamlessly into the destination screen
    Navigator.pushAndRemoveUntil(
      context,
      PageRouteBuilder(
        transitionDuration: const Duration(milliseconds: 250),
        pageBuilder: (_, animation, __) => FadeTransition(
          opacity: animation,
          child: target,
        ),
      ),
      (route) => false,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Stack(
          children: [
            // Center Brand Logo & Name
            Center(
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, child) {
                  return Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // Brand Logo Card with Spring Scale & Fade
                      FadeTransition(
                        opacity: _logoFadeAnimation,
                        child: ScaleTransition(
                          scale: _logoScaleAnimation,
                          child: Container(
                            height: 110,
                            width: 110,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(28),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(0xFF142B4A).withValues(alpha: 0.12),
                                  blurRadius: 26,
                                  offset: const Offset(0, 8),
                                ),
                              ],
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(20),
                              child: Image.asset(
                                'assets/G_LOGO.PNG',
                                fit: BoxFit.contain,
                              ),
                            ),
                          ),
                        ),
                      ),

                      const SizedBox(height: 24),

                      // "GETMYE" Typography Reveal
                      SlideTransition(
                        position: _textSlideAnimation,
                        child: FadeTransition(
                          opacity: _textFadeAnimation,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: const [
                              Text(
                                'GET',
                                style: TextStyle(
                                  fontSize: 34,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 1.2,
                                  color: AppColors.primaryDark,
                                ),
                              ),
                              Text(
                                'MYE',
                                style: TextStyle(
                                  fontSize: 34,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 1.2,
                                  color: Color(0xFFF96E14),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      const SizedBox(height: 8),

                      // Tagline
                      FadeTransition(
                        opacity: _taglineFadeAnimation,
                        child: const Text(
                          'Multi-Restaurant Food Delivery',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.3,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),

            // Bottom Footer: "Proud product of" + Coderead Logo (Instagram style)
            Positioned(
              bottom: 26 + MediaQuery.paddingOf(context).bottom,
              left: 0,
              right: 0,
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, child) {
                  return SlideTransition(
                    position: _footerSlideAnimation,
                    child: FadeTransition(
                      opacity: _footerFadeAnimation,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'Proud product of',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.6,
                              color: Color(0xFF94A3B8),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Image.asset(
                            'assets/coderead_logo.png',
                            height: 46,
                            fit: BoxFit.contain,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
