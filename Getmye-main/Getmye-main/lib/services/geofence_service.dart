import 'dart:math';
import 'package:flutter/material.dart';
import '../theme/app_theme.dart';

/// Shared 5 km service-area geofence centered on Kumbakonam Mahamaham Tank.
class GeofenceService {
  static const double mahamahamTankLat = 10.9585;
  static const double mahamahamTankLng = 79.3820;
  static const double maxRadiusKm = 5.0;

  static const String unavailableMessage =
      "Sorry, our service is currently unavailable in your location. We currently deliver within 5 km of Kumbakonam Mahamaham Tank.";

  static bool isValidCoordinate(double? lat, double? lng) {
    if (lat == null || lng == null) return false;
    if (lat.isNaN || lng.isNaN) return false;
    return lat != 0.0 || lng != 0.0;
  }

  /// Calculates Haversine distance in km from Mahamaham Tank (rounded to 2 decimals, matching backend).
  static double distanceKmFromCenter(double lat, double lng) {
    if (!isValidCoordinate(lat, lng)) return double.infinity;

    const double earthRadiusKm = 6371.0;
    final double dLat = (lat - mahamahamTankLat) * pi / 180.0;
    final double dLng = (lng - mahamahamTankLng) * pi / 180.0;
    final double lat1Rad = mahamahamTankLat * pi / 180.0;
    final double lat2Rad = lat * pi / 180.0;

    final double a =
        sin(dLat / 2) * sin(dLat / 2) +
        cos(lat1Rad) * cos(lat2Rad) * sin(dLng / 2) * sin(dLng / 2);
    final double c = 2 * atan2(sqrt(a), sqrt(1 - a));
    return double.parse((earthRadiusKm * c).toStringAsFixed(2));
  }

  static bool isWithinServiceArea(double? lat, double? lng) {
    if (!isValidCoordinate(lat, lng)) return false;
    return distanceKmFromCenter(lat!, lng!) <= maxRadiusKm;
  }

  static Future<void> showServiceUnavailableDialog(
    BuildContext context, {
    String? message,
  }) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder:
          (ctx) => AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            backgroundColor: Colors.white,
            contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
            title: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEF4444).withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.location_off_rounded,
                    color: Color(0xFFEF4444),
                    size: 28,
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    "Service Area Alert",
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
            content: Text(
              message ?? unavailableMessage,
              style: const TextStyle(
                fontSize: 14,
                height: 1.5,
                color: AppColors.textPrimary,
                fontWeight: FontWeight.w500,
              ),
            ),
            actions: [
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    elevation: 0,
                  ),
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text(
                    "Got it",
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                ),
              ),
            ],
          ),
    );
  }
}
