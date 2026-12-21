import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

/// Launches the device phone dialer reliably across Android 11+ (with <queries>) and iOS.
class PhoneCallService {
  PhoneCallService._();

  static String normalizeDialNumber(String rawPhone) {
    final trimmed = rawPhone.trim();
    if (trimmed.isEmpty) return '';
    final hasLeadingPlus = trimmed.startsWith('+');
    final digitsOnly = trimmed.replaceAll(RegExp(r'\D'), '');
    if (digitsOnly.isEmpty) return '';
    return hasLeadingPlus ? '+$digitsOnly' : digitsOnly;
  }

  static Future<void> callNumber(
    BuildContext context,
    String rawPhone, {
    String emptyMessage = 'Contact number not available yet',
  }) async {
    final cleanPhone = normalizeDialNumber(rawPhone);
    if (cleanPhone.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(emptyMessage),
            backgroundColor: const Color(0xFFDC2626),
          ),
        );
      }
      return;
    }

    final uri = Uri(scheme: 'tel', path: cleanPhone);
    bool launched = false;
    try {
      // Call launchUrl directly with externalApplication so OEM ROMs where
      // canLaunchUrl is overly conservative still open the dialer.
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      launched = false;
    }

    if (!launched) {
      try {
        if (await canLaunchUrl(uri)) {
          launched = await launchUrl(uri);
        }
      } catch (_) {
        launched = false;
      }
    }

    if (!launched && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not launch phone dialer for $rawPhone'),
          backgroundColor: const Color(0xFFDC2626),
        ),
      );
    }
  }
}
