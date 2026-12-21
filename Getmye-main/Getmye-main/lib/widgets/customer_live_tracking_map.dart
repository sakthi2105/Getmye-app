import 'dart:math';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import '../services/route_service.dart';
import '../theme/app_theme.dart';

/// Swiggy/Zomato-style live customer tracking map showing:
/// - Smoothly moving delivery partner scooter marker & home pin
/// - Clean travel path polyline + live road ETA & distance pill
/// - No Google Maps directions toolbar or turn-by-turn navigation clutter
class CustomerLiveTrackingMap extends StatefulWidget {
  final LatLng riderLocation;
  final LatLng customerLocation;
  final String partnerName;
  final String customerAddress;
  final String statusLabel;
  final double height;
  final BorderRadius borderRadius;
  final bool showBottomAddressBar;

  const CustomerLiveTrackingMap({
    super.key,
    required this.riderLocation,
    required this.customerLocation,
    required this.partnerName,
    this.customerAddress = '',
    this.statusLabel = 'Live Tracking',
    this.height = 290,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.showBottomAddressBar = false,
  });

  @override
  State<CustomerLiveTrackingMap> createState() =>
      _CustomerLiveTrackingMapState();
}

class _CustomerLiveTrackingMapState extends State<CustomerLiveTrackingMap>
    with SingleTickerProviderStateMixin {
  GoogleMapController? _mapController;
  late AnimationController _moveController;
  late LatLng _fromRiderPos;
  late LatLng _toRiderPos;
  late final ValueNotifier<LatLng> _animatedRiderNotifier;

  List<LatLng> _routePoints = [];
  double? _routeDistanceMeters;
  double? _routeDurationSeconds;
  LatLng? _lastRouteOrigin;
  LatLng? _lastRouteDest;
  LatLng? _lastFittedRiderPos;
  bool _isFetchingRoute = false;
  bool _autoFollowCamera = true;
  bool _isProgrammaticCameraMove = false;
  String _cachedEtaText = 'Calculating ETA...';
  bool _cachedHasArrived = false;

  static BitmapDescriptor? _cachedRiderIcon;
  static BitmapDescriptor? _cachedHomeIcon;
  BitmapDescriptor? _riderIcon;
  BitmapDescriptor? _homeIcon;

  @override
  void initState() {
    super.initState();
    _fromRiderPos = widget.riderLocation;
    _toRiderPos = widget.riderLocation;
    _animatedRiderNotifier = ValueNotifier<LatLng>(widget.riderLocation);
    _recomputeDistanceSummary();

    _moveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 650),
    )..addListener(() {
        if (!mounted) return;
        final t = Curves.easeOutCubic.transform(_moveController.value);
        _animatedRiderNotifier.value = LatLng(
          _fromRiderPos.latitude +
              (_toRiderPos.latitude - _fromRiderPos.latitude) * t,
          _fromRiderPos.longitude +
              (_toRiderPos.longitude - _fromRiderPos.longitude) * t,
        );
      });

    _initCustomMarkers();
    _refreshRouteIfNeeded(force: true);
  }

  @override
  void didUpdateWidget(covariant CustomerLiveTrackingMap oldWidget) {
    super.didUpdateWidget(oldWidget);

    final riderMoved =
        oldWidget.riderLocation.latitude != widget.riderLocation.latitude ||
        oldWidget.riderLocation.longitude != widget.riderLocation.longitude;
    final customerMoved =
        oldWidget.customerLocation.latitude != widget.customerLocation.latitude ||
        oldWidget.customerLocation.longitude != widget.customerLocation.longitude;

    if (riderMoved) {
      _fromRiderPos = _animatedRiderNotifier.value;
      _toRiderPos = widget.riderLocation;
      _moveController.forward(from: 0.0);
    }

    if (riderMoved || customerMoved) {
      _recomputeDistanceSummary();
      _refreshRouteIfNeeded();
      if (_autoFollowCamera) {
        final bool movedEnoughForFit =
            customerMoved ||
            _lastFittedRiderPos == null ||
            Geolocator.distanceBetween(
                  _lastFittedRiderPos!.latitude,
                  _lastFittedRiderPos!.longitude,
                  widget.riderLocation.latitude,
                  widget.riderLocation.longitude,
                ) >=
                20;
        if (movedEnoughForFit) {
          _fitBounds();
        }
      }
    }
  }

  @override
  void dispose() {
    _moveController.dispose();
    _animatedRiderNotifier.dispose();
    _mapController?.dispose();
    super.dispose();
  }

  Future<void> _initCustomMarkers() async {
    if (_cachedRiderIcon != null && _cachedHomeIcon != null) {
      if (mounted) {
        setState(() {
          _riderIcon = _cachedRiderIcon;
          _homeIcon = _cachedHomeIcon;
        });
      }
      return;
    }

    try {
      final results = await Future.wait([
        _createPinBitmap(
          icon: Icons.two_wheeler_rounded,
          bgColor: const Color(0xFF047857),
        ),
        _createPinBitmap(
          icon: Icons.home_rounded,
          bgColor: const Color(0xFFDC2626),
        ),
      ]);
      _cachedRiderIcon = results[0];
      _cachedHomeIcon = results[1];
      if (mounted) {
        setState(() {
          _riderIcon = _cachedRiderIcon;
          _homeIcon = _cachedHomeIcon;
        });
      }
    } catch (_) {}
  }

  Future<BitmapDescriptor> _createPinBitmap({
    required IconData icon,
    required Color bgColor,
  }) async {
    const double size = 104;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    const center = Offset(size / 2, size / 2);

    // Soft outer halo shadow
    canvas.drawCircle(
      center,
      44,
      Paint()..color = bgColor.withValues(alpha: 0.20),
    );
    // Crisp white border ring
    canvas.drawCircle(center, 36, Paint()..color = Colors.white);
    // Colored circular badge
    canvas.drawCircle(center, 31, Paint()..color = bgColor);

    final textPainter = TextPainter(textDirection: TextDirection.ltr);
    textPainter.text = TextSpan(
      text: String.fromCharCode(icon.codePoint),
      style: TextStyle(
        fontSize: 34,
        fontFamily: icon.fontFamily,
        package: icon.fontPackage,
        color: Colors.white,
      ),
    );
    textPainter.layout();
    textPainter.paint(
      canvas,
      Offset(
        center.dx - textPainter.width / 2,
        center.dy - textPainter.height / 2,
      ),
    );

    final picture = recorder.endRecording();
    final image = await picture.toImage(size.toInt(), size.toInt());
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    return BitmapDescriptor.fromBytes(byteData!.buffer.asUint8List());
  }

  Future<void> _refreshRouteIfNeeded({bool force = false}) async {
    if (_isFetchingRoute) return;

    if (!force && _lastRouteOrigin != null && _lastRouteDest != null) {
      final riderDelta = Geolocator.distanceBetween(
        _lastRouteOrigin!.latitude,
        _lastRouteOrigin!.longitude,
        widget.riderLocation.latitude,
        widget.riderLocation.longitude,
      );
      final destDelta = Geolocator.distanceBetween(
        _lastRouteDest!.latitude,
        _lastRouteDest!.longitude,
        widget.customerLocation.latitude,
        widget.customerLocation.longitude,
      );
      if (riderDelta < 25 && destDelta < 25) {
        return;
      }
    }

    _isFetchingRoute = true;
    try {
      final details = await RouteService.getDetailedRoute(
        widget.riderLocation,
        widget.customerLocation,
      );
      _lastRouteOrigin = widget.riderLocation;
      _lastRouteDest = widget.customerLocation;
      if (mounted) {
        setState(() {
          if (details.points.isNotEmpty) {
            _routePoints = details.points;
          }
          _routeDistanceMeters = details.totalDistanceMeters;
          _routeDurationSeconds = details.totalDurationSeconds;
          _recomputeDistanceSummary();
        });
      }
    } catch (_) {
    } finally {
      _isFetchingRoute = false;
    }
  }

  void _fitBounds({bool force = false}) {
    final ctrl = _mapController;
    if (ctrl == null) return;
    if (!force && !_autoFollowCamera) return;

    final currentRiderPos = _animatedRiderNotifier.value;
    _lastFittedRiderPos = widget.riderLocation;

    final allPoints = <LatLng>[
      currentRiderPos,
      widget.customerLocation,
      ..._routePoints,
    ];
    double minLat = allPoints.first.latitude;
    double maxLat = allPoints.first.latitude;
    double minLng = allPoints.first.longitude;
    double maxLng = allPoints.first.longitude;

    for (final pt in allPoints) {
      if (pt.latitude < minLat) minLat = pt.latitude;
      if (pt.latitude > maxLat) maxLat = pt.latitude;
      if (pt.longitude < minLng) minLng = pt.longitude;
      if (pt.longitude > maxLng) maxLng = pt.longitude;
    }

    _isProgrammaticCameraMove = true;
    if ((maxLat - minLat).abs() < 0.0004 && (maxLng - minLng).abs() < 0.0004) {
      ctrl.animateCamera(
        CameraUpdate.newLatLngZoom(widget.customerLocation, 16.0),
      );
      return;
    }

    try {
      final bounds = LatLngBounds(
        southwest: LatLng(minLat, minLng),
        northeast: LatLng(maxLat, maxLng),
      );
      ctrl.animateCamera(CameraUpdate.newLatLngBounds(bounds, 56));
    } catch (_) {
      ctrl.animateCamera(CameraUpdate.newLatLng(currentRiderPos));
    }
  }

  void _recomputeDistanceSummary() {
    final double dist = _routeDistanceMeters ??
        Geolocator.distanceBetween(
          widget.riderLocation.latitude,
          widget.riderLocation.longitude,
          widget.customerLocation.latitude,
          widget.customerLocation.longitude,
        );
    if (dist <= 60) {
      _cachedHasArrived = true;
      _cachedEtaText = 'Arrived at your location';
      return;
    }
    _cachedHasArrived = false;
    final double durSec = _routeDurationSeconds ?? (dist / 6.5);
    final int mins = max(1, (durSec / 60).round());
    final String etaStr = mins == 1 ? '1 min' : '$mins mins';
    final String distStr = dist < 1000
        ? '${dist.round()} m'
        : '${(dist / 1000).toStringAsFixed(1)} km';
    _cachedEtaText = 'Arriving in $etaStr • $distStr';
  }

  @override
  Widget build(BuildContext context) {
    final bool hasArrived = _cachedHasArrived;
    final bool hasRoadRoute = _routePoints.length >= 2;
    final Marker destinationMarker = Marker(
      markerId: const MarkerId('destination'),
      position: widget.customerLocation,
      anchor: const Offset(0.5, 0.5),
      icon: _homeIcon ??
          BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueRed,
          ),
      infoWindow: InfoWindow(
        title: 'Delivery Address',
        snippet: widget.customerAddress.isNotEmpty
            ? widget.customerAddress
            : 'Your Location',
      ),
    );
    final Set<Polyline>? staticPolylines = hasRoadRoute
        ? {
            Polyline(
              polylineId: const PolylineId('route_halo'),
              points: _routePoints,
              color: AppColors.primary.withValues(alpha: 0.18),
              width: 8,
              startCap: Cap.roundCap,
              endCap: Cap.roundCap,
              jointType: JointType.round,
            ),
            Polyline(
              polylineId: const PolylineId('route_main'),
              points: _routePoints,
              color: hasArrived
                  ? const Color(0xFF047857)
                  : AppColors.primaryDark,
              width: 4,
              startCap: Cap.roundCap,
              endCap: Cap.roundCap,
              jointType: JointType.round,
            ),
          }
        : null;

    return SizedBox(
      height: widget.height,
      width: double.infinity,
      child: ClipRRect(
        borderRadius: widget.borderRadius,
        child: Stack(
          children: [
            RepaintBoundary(
              child: ValueListenableBuilder<LatLng>(
                valueListenable: _animatedRiderNotifier,
                builder: (context, riderPos, _) {
                  final pathPoints =
                      hasRoadRoute
                          ? _routePoints
                          : <LatLng>[riderPos, widget.customerLocation];
                  return GoogleMap(
                    initialCameraPosition: CameraPosition(
                      target: widget.customerLocation,
                      zoom: 15.0,
                    ),
                    onMapCreated: (ctrl) {
                      _mapController = ctrl;
                      _fitBounds(force: true);
                    },
                    onCameraMoveStarted: () {
                      if (!_isProgrammaticCameraMove) {
                        _autoFollowCamera = false;
                      }
                    },
                    onCameraIdle: () {
                      _isProgrammaticCameraMove = false;
                    },
                    mapToolbarEnabled: false,
                    compassEnabled: false,
                    myLocationButtonEnabled: false,
                    zoomControlsEnabled: false,
                    gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
                      Factory<OneSequenceGestureRecognizer>(
                        () => EagerGestureRecognizer(),
                      ),
                    },
                    markers: {
                      Marker(
                        markerId: const MarkerId('rider'),
                        position: riderPos,
                        anchor: const Offset(0.5, 0.5),
                        icon: _riderIcon ??
                            BitmapDescriptor.defaultMarkerWithHue(
                              BitmapDescriptor.hueGreen,
                            ),
                        infoWindow: InfoWindow(
                          title: widget.partnerName.isNotEmpty
                              ? widget.partnerName
                              : 'Delivery Partner',
                          snippet: widget.statusLabel,
                        ),
                      ),
                      destinationMarker,
                    },
                    polylines: staticPolylines ??
                        {
                          Polyline(
                            polylineId: const PolylineId('route_halo'),
                            points: pathPoints,
                            color: AppColors.primary.withValues(alpha: 0.18),
                            width: 8,
                            startCap: Cap.roundCap,
                            endCap: Cap.roundCap,
                            jointType: JointType.round,
                          ),
                          Polyline(
                            polylineId: const PolylineId('route_main'),
                            points: pathPoints,
                            color: hasArrived
                                ? const Color(0xFF047857)
                                : AppColors.primaryDark,
                            width: 4,
                            startCap: Cap.roundCap,
                            endCap: Cap.roundCap,
                            jointType: JointType.round,
                          ),
                        },
                  );
                },
              ),
            ),

            // Top-left Swiggy/Zomato-style Live ETA & Status Pill
            Positioned(
              top: 10,
              left: 10,
              right: 54,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.96),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: hasArrived
                          ? const Color(0xFF86EFAC)
                          : AppColors.border,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.12),
                        blurRadius: 8,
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
                          color: hasArrived
                              ? const Color(0xFF16A34A)
                              : const Color(0xFF10B981),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _cachedEtaText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: hasArrived
                                    ? const Color(0xFF047857)
                                    : AppColors.textPrimary,
                              ),
                            ),
                            if (widget.statusLabel.isNotEmpty)
                              Text(
                                widget.statusLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.textSecondary,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Top-right Recenter button
            Positioned(
              top: 10,
              right: 10,
              child: Material(
                color: Colors.white.withValues(alpha: 0.95),
                shape: const CircleBorder(),
                elevation: 3,
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: () {
                    _autoFollowCamera = true;
                    _fitBounds(force: true);
                  },
                  child: const Padding(
                    padding: EdgeInsets.all(8),
                    child: Icon(
                      Icons.my_location_rounded,
                      size: 18,
                      color: AppColors.primaryDark,
                    ),
                  ),
                ),
              ),
            ),

            // Optional Destination Address Footer
            if (widget.showBottomAddressBar &&
                widget.customerAddress.trim().isNotEmpty)
              Positioned(
                bottom: 8,
                left: 10,
                right: 10,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.95),
                    borderRadius: BorderRadius.circular(10),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.location_on_rounded,
                        color: Color(0xFFDC2626),
                        size: 15,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          widget.customerAddress,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textPrimary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
