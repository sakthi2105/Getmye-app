import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_application_1/services/geofence_service.dart';

void main() {
  group('GeofenceService (5 km around Mahamaham Tank)', () {
    test('accepts Mahamaham Tank center (0 km)', () {
      expect(
        GeofenceService.distanceKmFromCenter(
          GeofenceService.mahamahamTankLat,
          GeofenceService.mahamahamTankLng,
        ),
        0.0,
      );
      expect(
        GeofenceService.isWithinServiceArea(
          GeofenceService.mahamahamTankLat,
          GeofenceService.mahamahamTankLng,
        ),
        isTrue,
      );
    });

    test('accepts locations within 5 km (e.g. Kumbakonam town, Darasuram)', () {
      expect(GeofenceService.isWithinServiceArea(10.9601, 79.3845), isTrue);
      expect(GeofenceService.isWithinServiceArea(10.9500, 79.3550), isTrue);
    });

    test('rejects locations beyond 5 km (e.g. Swamimalai, Thanjavur, Chennai)', () {
      expect(GeofenceService.isWithinServiceArea(10.9550, 79.3250), isFalse);
      expect(GeofenceService.isWithinServiceArea(10.7870, 79.1378), isFalse);
      expect(GeofenceService.isWithinServiceArea(13.0827, 80.2707), isFalse);
    });

    test('rejects null, zero, and NaN coordinates', () {
      expect(GeofenceService.isWithinServiceArea(null, null), isFalse);
      expect(GeofenceService.isWithinServiceArea(0.0, 0.0), isFalse);
      expect(GeofenceService.isWithinServiceArea(double.nan, 79.3820), isFalse);
    });
  });
}
