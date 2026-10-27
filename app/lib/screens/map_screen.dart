import 'dart:async';
import 'dart:math' as math;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import '../services/shift_schedule_service.dart';
import 'package:latlong2/latlong.dart';

import '../background_tracking_service.dart';
import '../database_helper.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/client_service.dart';
import '../services/location_permissions.dart';
import '../services/map_config.dart';
import '../services/route_metrics.dart';
import '../services/sync_service.dart';
import '../theme/app_colors.dart';
import '../widgets/cream_button.dart';

class MapScreen extends StatefulWidget {
  const MapScreen({super.key, required this.user});

  final AuthUser user;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  static const _fallback = LatLng(6.9271, 79.8612); // Colombo center fallback

  final MapController _mapController = MapController();
  final ClientService _clientService = ClientService();
  final List<Map<String, dynamic>> _locationLogs = [];
  final List<LatLng> _route = [];
  final List<Map<String, dynamic>> _visits = [];
  List<ClientModel> _clients = [];

  StreamSubscription<Map<String, dynamic>?>? _serviceSub;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _timer;

  LatLng _current = _fallback;
  DateTime? _shiftStart;
  int? _shiftId;
  Duration _elapsed = Duration.zero;
  bool _mapReady = false;
  bool _follow = true;
  bool _busy = false;
  bool _offlineTiles = false;
  bool _offlineMode = false;
  bool _stopping = false;
  bool _hasFix = false;
  double _heading = 0;
  String? _hint;
  final ShiftScheduleService _scheduleService = ShiftScheduleService();
  List<ScheduledShift> _assignments = [];
  ClientModel? _targetClient;
  List<LatLng> _navigationPath = [];
  Timer? _syncTimer;
  Timer? _routeRefreshTimer;
  DateTime? _dwellStartTime;
  ClientModel? _activeVisitClient;
  int? _activeVisitLocalId;
  int? _activeVisitServerId;
  String? _autoVisitBanner;

  @override
  void initState() {
    super.initState();
    unawaited(_restoreShift());
    unawaited(_loadClients());
    unawaited(_watchConnectivity());
    try {
      _serviceSub = FlutterBackgroundService()
          .on(locationUpdateMethod)
          .listen(_onServiceLocation);
    } catch (_) {
      // Service is not running in widget tests / desktop.
    }
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _syncTimer = Timer.periodic(const Duration(seconds: 6), (_) => _syncPendingLogs());
    _routeRefreshTimer = Timer.periodic(const Duration(seconds: 30), (_) => _refreshNavigationRoute());
  }

  Future<void> _loadClients() async {
    try {
      final clients = await _clientService.getClients();
      List<ScheduledShift> assignments = [];
      try {
        assignments = await _scheduleService.getUpcomingShifts();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _clients = clients;
        _assignments = assignments;
        _updateTargetClient();
      });
      _refreshNavigationRoute();
    } catch (_) {}
  }

  void _updateTargetClient() {
    if (_clients.isEmpty) return;

    for (final a in _assignments) {
      if (a.clientId != null) {
        final visited = _visits.any((v) => v['client_id'] == a.clientId);
        if (!visited) {
          final match = _clients.cast<ClientModel?>().firstWhere(
            (c) => c?.id == a.clientId,
            orElse: () => null,
          );
          if (match != null) {
            _targetClient = match;
            return;
          }
        }
      }
    }

    final unvisited = _clients.where((c) => !_visits.any((v) => v['client_id'] == c.id)).toList();
    if (unvisited.isNotEmpty) {
      unvisited.sort((a, b) {
        final dA = ClientService.calculateDistanceMeters(_current.latitude, _current.longitude, a.lat, a.lng);
        final dB = ClientService.calculateDistanceMeters(_current.latitude, _current.longitude, b.lat, b.lng);
        return dA.compareTo(dB);
      });
      _targetClient = unvisited.first;
    } else {
      _targetClient = _clients.first;
    }
  }

  void _setManualTargetClient(ClientModel client) {
    setState(() {
      _targetClient = client;
    });
    _refreshNavigationRoute();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Target route set to ${client.name}')),
    );
  }

  Future<void> _refreshNavigationRoute() async {
    final target = _targetClient;
    if (target == null || !_hasFix) return;

    final sLat = _current.latitude;
    final sLng = _current.longitude;
    final eLat = target.lat;
    final eLng = target.lng;

    // 1. Try backend routing proxy first (reliable over USB cable adb reverse)
    try {
      final res = await ApiClient.get(
        '/routing/directions?startLat=' + sLat.toString() + '&startLng=' + sLng.toString() + '&endLat=' + eLat.toString() + '&endLng=' + eLng.toString(),
      );
      if (res != null && res['coordinates'] is List) {
        final rawCoords = res['coordinates'] as List;
        if (rawCoords.isNotEmpty) {
          final path = rawCoords.map<LatLng>((c) {
            final lng = (c[0] as num).toDouble();
            final lat = (c[1] as num).toDouble();
            return LatLng(lat, lng);
          }).toList();

          if (mounted) {
            setState(() {
              _navigationPath = path;
            });
          }
          return;
        }
      }
    } catch (e) {
      debugPrint('Backend routing proxy error: ' + e.toString());
    }

    // 2. Fallback to direct OSRM with proper User-Agent
    try {
      final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/' + sLng.toString() + ',' + sLat.toString() + ';' + eLng.toString() + ',' + eLat.toString() + '?overview=full&geometries=geojson',
      );
      final res = await http.get(
        url,
        headers: {'User-Agent': 'ByteSizedTracker/1.0'},
      ).timeout(const Duration(seconds: 4));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final routes = data['routes'] as List?;
        if (routes != null && routes.isNotEmpty) {
          final geometry = routes[0]['geometry'];
          final coords = geometry['coordinates'] as List?;
          if (coords != null && coords.isNotEmpty) {
            final path = coords.map<LatLng>((c) {
              final lng = (c[0] as num).toDouble();
              final lat = (c[1] as num).toDouble();
              return LatLng(lat, lng);
            }).toList();

            if (mounted) {
              setState(() {
                _navigationPath = path;
              });
            }
            return;
          }
        }
      }
    } catch (_) {}

    // 3. Fallback to straight line if both routing methods fail
    if (mounted) {
      setState(() {
        _navigationPath = [_current, LatLng(eLat, eLng)];
      });
    }
  }

  Future<void> _openGoogleMapsNavigation(ClientModel client) async {
    final lat = client.lat;
    final lng = client.lng;
    final navUri = Uri.parse('google.navigation:q=$lat,$lng&mode=d');
    final webUri = Uri.parse('https://www.google.com/maps/dir/?api=1&destination=$lat,$lng');

    try {
      if (await canLaunchUrl(navUri)) {
        await launchUrl(navUri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {}

    try {
      if (await canLaunchUrl(webUri)) {
        await launchUrl(webUri, mode: LaunchMode.externalApplication);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open navigation: $e')),
        );
      }
    }
  }

  Future<void> _checkGeofenceAndAutoVisit(LatLng pos) async {
    final target = _targetClient;
    if (target == null) return;

    final dist = ClientService.calculateDistanceMeters(
      pos.latitude,
      pos.longitude,
      target.lat,
      target.lng,
    );

    final isInside = dist <= (target.radiusM + 30.0);

    if (isInside && _activeVisitClient == null) {
      _dwellStartTime ??= DateTime.now();
      final dwellSeconds = DateTime.now().difference(_dwellStartTime!).inSeconds;

      if (dwellSeconds >= 8) {
        await _autoStartVisit(target);
      } else {
        if (_autoVisitBanner == null && mounted) {
          setState(() {
            _autoVisitBanner = 'Arrived at ${target.name}. Checking in... (${8 - dwellSeconds}s)';
          });
        }
      }
    } else if (!isInside && _activeVisitClient == null) {
      _dwellStartTime = null;
      if (_autoVisitBanner != null && mounted) {
        setState(() {
          _autoVisitBanner = null;
        });
      }
    }

    if (_activeVisitClient != null && dist > (target.radiusM + 50.0)) {
      await _autoEndVisit(_activeVisitClient!);
    }
  }

  Future<void> _autoStartVisit(ClientModel client) async {
    if (_activeVisitClient != null) return;
    try {
      final loggedAt = DateTime.now().toIso8601String();
      final visitId = await DatabaseHelper.instance.insertVisit(
        driverId: widget.user.driverId,
        timestamp: loggedAt,
        clientId: client.id,
        latitude: _current.latitude,
        longitude: _current.longitude,
        shiftId: _shiftId,
        note: 'Auto-logged on arrival',
      );

      _activeVisitLocalId = visitId;
      _activeVisitClient = client;

      try {
        final visit = await ApiClient.post('/visits/start', body: {
          'clientId': client.id,
          'lat': _current.latitude,
          'lng': _current.longitude,
          'accuracyM': 10.0,
        });
        if (visit != null && visit['id'] != null) {
          _activeVisitServerId = visit['id'];
        }
      } catch (e) {
        debugPrint('Backend visit start: ');
      }

      if (!mounted) return;
      setState(() {
        _autoVisitBanner = '📍 Visited ${client.name} (In Progress)';
        _visits.add({
          'client_id': client.id,
          'latitude': _current.latitude,
          'longitude': _current.longitude,
          'timestamp': loggedAt,
          'note': '${client.name} (Auto-logged)',
        });
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.green.shade800,
          content: Text('📍 Arrived at ${client.name} — Visit started automatically!'),
        ),
      );
    } catch (e) {
      debugPrint('Auto start visit error: ');
    }
  }

  Future<void> _autoEndVisit(ClientModel client) async {
    if (_activeVisitClient == null) return;
    final serverId = _activeVisitServerId;
    final localId = _activeVisitLocalId;

    try {
      if (serverId != null) {
        try {
          await ApiClient.post('/visits/$serverId/end', body: {
            'lat': _current.latitude,
            'lng': _current.longitude,
            'accuracyM': 10.0,
            'notes': 'Completed visit (auto-checkout on departure)',
          });
          if (localId != null) {
            await DatabaseHelper.instance.markVisitSynced(localId);
          }
        } catch (_) {}
      }

      final name = client.name;
      _activeVisitClient = null;
      _activeVisitServerId = null;
      _activeVisitLocalId = null;
      _dwellStartTime = null;

      if (!mounted) return;
      setState(() {
        _autoVisitBanner = null;
        _updateTargetClient();
      });
      _refreshNavigationRoute();

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.blue.shade800,
          content: Text('✅ Left $name — Visit completed & verified!'),
        ),
      );
    } catch (e) {
      debugPrint('Auto end visit error: $e');
    }
  }

  Future<void> _syncPendingLogs() async {
    if (_stopping) return;
    try {
      await SyncService.syncLocationLogs();
    } catch (_) {}
  }

  Future<void> _restoreShift() async {
    try {
      final shift = await DatabaseHelper.instance.getActiveShift(
        driverId: widget.user.driverId,
      );
      if (shift != null) {
        _shiftId = shift['id'] as int?;
        _shiftStart = DateTime.tryParse(shift['start_time'] as String? ?? '');
      }

      if (_shiftId != null) {
        final logs = await DatabaseHelper.instance.getLogsForShift(_shiftId!);
        final visits = await DatabaseHelper.instance.getVisitsForShift(_shiftId!);
        final acceptedLogs = RouteMetrics.acceptedLocationLogs(logs);
        _locationLogs
          ..clear()
          ..addAll(logs);
        _route
          ..clear()
          ..addAll(RouteMetrics.routePointsFromLogs(logs));
        _visits
          ..clear()
          ..addAll(visits);
        if (_route.isNotEmpty) {
          _current = _route.last;
          _hasFix = true;
        }
        if (acceptedLogs.isNotEmpty) {
          _heading = (acceptedLogs.last['heading'] as num?)?.toDouble() ?? 0;
        }
      }
    } catch (error) {
      debugPrint('Could not restore saved route: $error');
    }

    if (_route.isEmpty) {
      try {
        final last = await Geolocator.getLastKnownPosition();
        if (last != null &&
            last.accuracy <= RouteMetrics.maximumAccuracyMeters) {
          _current = LatLng(last.latitude, last.longitude);
          _heading = last.heading;
          _hasFix = true;
        }
      } catch (_) {}
    }

    if (!_hasFix) {
      try {
        final fresh = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 4),
        );
        _current = LatLng(fresh.latitude, fresh.longitude);
        _heading = fresh.heading;
        _hasFix = true;
      } catch (_) {}
    }

    try {
      final permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        _hint = LocationPermissions.permissionMessage(permission);
      } else if (!kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          permission != LocationPermission.always) {
        _hint =
            'Allow location access all the time in app settings to resume background tracking.';
      } else if (!_hasFix) {
        _hint =
            'Waiting for a fresh GPS location. The route will appear once GPS is ready.';
      }
    } catch (_) {}

    try {
      await ApiClient.post('/shifts/start');
    } catch (_) {}

    if (!mounted) return;
    setState(() {});
    _moveIfFollowing();
    if (_hasFix) {
      _checkGeofenceAndAutoVisit(_current);
    }
  }

  Future<void> _watchConnectivity() async {
    final connectivity = Connectivity();
    try {
      _setConnectionState(await connectivity.checkConnectivity());
      _connectivitySub = connectivity.onConnectivityChanged.listen(
        _setConnectionState,
        onError: (_) => _setConnectionState(const [ConnectivityResult.none]),
      );
    } catch (_) {}
  }

  void _setConnectionState(List<ConnectivityResult> results) {
    if (!mounted) return;
    final offline = results.isEmpty ||
        results.every((r) => r == ConnectivityResult.none);
    setState(() => _offlineMode = offline);
  }

  void _onServiceLocation(Map<String, dynamic>? data) {
    if (data == null || !mounted) return;
    final lat = (data['latitude'] as num?)?.toDouble();
    final lng = (data['longitude'] as num?)?.toDouble();
    if (lat == null || lng == null) return;

    final candidate = <String, dynamic>{
      'latitude': lat,
      'longitude': lng,
      'timestamp': data['timestamp'] ?? DateTime.now().toIso8601String(),
      'accuracy': (data['accuracy'] as num?)?.toDouble(),
      'speed': (data['speed'] as num?)?.toDouble(),
      'heading': (data['heading'] as num?)?.toDouble(),
    };

    final lastAccepted =
        _locationLogs.isEmpty ? null : _locationLogs.last;
    if (!RouteMetrics.isNextPointAcceptable(lastAccepted, candidate)) {
      return;
    }

    final point = LatLng(lat, lng);
    setState(() {
      _current = point;
      _hasFix = true;
      _heading = candidate['heading'] ?? _heading;
      _locationLogs.add(candidate);
      _route.add(point);
      _hint = null;
    });

    _moveIfFollowing();
    _checkGeofenceAndAutoVisit(point);
    unawaited(_syncPendingLogs());
  }

  void _tick() {
    if (!mounted) return;
    final start = _shiftStart;
    if (start != null) {
      setState(() => _elapsed = DateTime.now().difference(start));
    }
  }

  void _moveIfFollowing() {
    if (!_mapReady || !_follow) return;
    _mapController.move(_current, _mapController.camera.zoom);
  }

  Future<void> _showClientDetails(ClientModel client) async {
    final distM = ClientService.calculateDistanceMeters(
      _current.latitude,
      _current.longitude,
      client.lat,
      client.lng,
    );
    final isInside = distM <= client.radiusM;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.storefront, color: AppColors.gold, size: 28),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    client.name,
                    style: const TextStyle(
                      color: AppColors.cream,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              client.address,
              style: const TextStyle(color: AppColors.muted, fontSize: 14),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: isInside
                        ? Colors.green.withValues(alpha: 0.2)
                        : Colors.orange.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: isInside ? Colors.green : Colors.orange,
                    ),
                  ),
                  child: Text(
                    isInside
                        ? 'Inside Geofence (${distM.round()} m)'
                        : 'Outside Geofence (${distM.round()} m away)',
                    style: TextStyle(
                      color: isInside ? Colors.greenAccent : Colors.orangeAccent,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'Radius: ${client.radiusM}m',
                  style: const TextStyle(color: AppColors.muted, fontSize: 12),
                ),
              ],
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.navigation, size: 18),
                    label: const Text('Set Target', style: TextStyle(fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF2563EB),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      _setManualTargetClient(client);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.check_circle_outline, size: 18),
                    label: const Text('Log Visit', style: TextStyle(fontWeight: FontWeight.bold)),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFE5A93C),
                      foregroundColor: const Color(0xFF1A0F0A),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    ),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      _logVisit(preselectedClient: client);
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _logVisit({ClientModel? preselectedClient}) async {
    if (_clients.isEmpty) {
      await _loadClients();
    }

    ClientModel? chosenClient = preselectedClient;
    if (chosenClient == null && _clients.isNotEmpty) {
      // Sort clients by distance
      final sorted = List<ClientModel>.from(_clients);
      sorted.sort((a, b) {
        final distA = ClientService.calculateDistanceMeters(
          _current.latitude,
          _current.longitude,
          a.lat,
          a.lng,
        );
        final distB = ClientService.calculateDistanceMeters(
          _current.latitude,
          _current.longitude,
          b.lat,
          b.lng,
        );
        return distA.compareTo(distB);
      });
      chosenClient = sorted.first;
    }

    final noteController = TextEditingController();
    final clientNotifier = ValueNotifier<ClientModel?>(chosenClient);

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        return Padding(
          padding: EdgeInsets.fromLTRB(
            24,
            20,
            24,
            MediaQuery.of(ctx).viewInsets.bottom + 24,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Log Client Visit',
                style: TextStyle(
                  color: AppColors.cream,
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 12),
              if (_clients.isNotEmpty) ...[
                const Text(
                  'Select Client:',
                  style: TextStyle(color: AppColors.gold, fontSize: 13, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                ValueListenableBuilder<ClientModel?>(
                  valueListenable: clientNotifier,
                  builder: (context, selected, _) {
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        color: AppColors.cardHighlight,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<ClientModel>(
                          isExpanded: true,
                          value: selected,
                          dropdownColor: AppColors.card,
                          style: const TextStyle(color: AppColors.cream),
                          items: _clients.map((c) {
                            final dist = ClientService.calculateDistanceMeters(
                              _current.latitude,
                              _current.longitude,
                              c.lat,
                              c.lng,
                            );
                            final inGeofence = dist <= c.radiusM;
                            return DropdownMenuItem<ClientModel>(
                              value: c,
                              child: Text(
                                '${c.name} (${dist.round()}m ${inGeofence ? "✓" : ""})',
                                overflow: TextOverflow.ellipsis,
                              ),
                            );
                          }).toList(),
                          onChanged: (val) {
                            clientNotifier.value = val;
                          },
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 16),
              ],
              TextField(
                controller: noteController,
                maxLength: 120,
                maxLines: 2,
                style: const TextStyle(color: AppColors.cream),
                decoration: const InputDecoration(
                  hintText: 'Visit note (optional)',
                  hintStyle: TextStyle(color: AppColors.muted),
                  filled: true,
                  fillColor: AppColors.cardHighlight,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(14)),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: CreamButton(
                  label: 'Save & Complete Visit',
                  onPressed: () => Navigator.of(ctx).pop(true),
                ),
              ),
            ],
          ),
        );
      },
    );

    final finalClient = clientNotifier.value;
    final note = noteController.text.trim();
    noteController.dispose();
    clientNotifier.dispose();

    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      final loggedAt = DateTime.now().toIso8601String();
      final clientId = finalClient?.id ?? 1;

      final visitId = await DatabaseHelper.instance.insertVisit(
        driverId: widget.user.driverId,
        timestamp: loggedAt,
        clientId: clientId,
        latitude: _current.latitude,
        longitude: _current.longitude,
        shiftId: _shiftId,
        note: note.isEmpty ? null : note,
      );

      // Attempt immediate backend check-in/out
      try {
        final visit = await ApiClient.post('/visits/start', body: {
          'clientId': clientId,
          'lat': _current.latitude,
          'lng': _current.longitude,
          'accuracyM': 10.0,
        });

        if (visit != null && visit['id'] != null) {
          final serverId = visit['id'];
          await ApiClient.post('/visits/$serverId/end', body: {
            'lat': _current.latitude,
            'lng': _current.longitude,
            'accuracyM': 10.0,
            'notes': note.isEmpty ? 'Visit completed' : note,
          });
          await DatabaseHelper.instance.markVisitSynced(visitId);
        }
      } catch (e) {
        debugPrint('Offline visit saved, sync will retry: $e');
        await DatabaseHelper.instance.incrementVisitRetry(visitId);
      }

      if (!mounted) return;
      setState(() {
        _visits.add({
          'client_id': clientId,
          'latitude': _current.latitude,
          'longitude': _current.longitude,
          'timestamp': loggedAt,
          'note': note.isEmpty ? (finalClient?.name ?? 'Visit') : '${finalClient?.name ?? ""}: $note',
        });
        _busy = false;
        _hint = null;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Visit logged for ${finalClient?.name ?? "Client"}')),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _hint = 'Could not log visit: $error';
      });
    }
  }

  Future<void> _stopTracking() async {
    if (_stopping) return;
    final shouldStop = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.card,
        title: const Text(
          'Stop tracking?',
          style: TextStyle(color: AppColors.cream),
        ),
        content: const Text(
          'This will upload any buffered data, end your shift on the backend, and stop GPS tracking.',
          style: TextStyle(color: AppColors.muted),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            style: TextButton.styleFrom(
              foregroundColor: AppColors.muted,
            ),
            child: const Text('Keep tracking', style: TextStyle(fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFC0392B),
              foregroundColor: Colors.white,
              elevation: 2,
            ),
            child: const Text('Stop tracking', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    if (shouldStop != true || !mounted) return;

    setState(() => _stopping = true);
    await stopBackgroundTracking();

    // Flush any pending GPS logs and visits to backend BEFORE closing the shift
    try {
      await SyncService.syncAll();
    } catch (_) {}

    // End backend shift
    try {
      await ApiClient.post('/shifts/end');
    } catch (_) {}

    // Close local shift
    if (_shiftId != null) {
      await DatabaseHelper.instance.endShift(_shiftId!);
    } else {
      await DatabaseHelper.instance.endActiveShift(widget.user.driverId);
    }

    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _syncTimer?.cancel();
    _routeRefreshTimer?.cancel();
    _serviceSub?.cancel();
    _connectivitySub?.cancel();
    _mapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final distanceKm = RouteMetrics.distanceKmFromLogs(_locationLogs);

    return Scaffold(
      backgroundColor: AppColors.background,
      body: Stack(
        children: [
          FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              backgroundColor: AppColors.background,
              initialCenter: _current,
              initialZoom: 15,
              onMapReady: () {
                _mapReady = true;
                _moveIfFollowing();
              },
              onPositionChanged: (position, hasGesture) {
                if (hasGesture && _follow) {
                  setState(() => _follow = false);
                }
              },
            ),
            children: [
              if (!_offlineMode && !_offlineTiles)
                TileLayer(
                  urlTemplate: LiveMapConfig.tileUrl,
                  subdomains: LiveMapConfig.tileSubdomains,
                  userAgentPackageName: LiveMapConfig.userAgentPackageName,
                  errorTileCallback: (tile, error, stackTrace) {
                    if (!_offlineTiles && mounted) {
                      setState(() {
                        _offlineTiles = true;
                        _offlineMode = true;
                      });
                    }
                  },
                ),
              if (!_offlineMode && !_offlineTiles)
                PolygonLayer(
                  polygons: [
                    Polygon(
                      points: const [
                        LatLng(-85, -180),
                        LatLng(-85, 180),
                        LatLng(85, 180),
                        LatLng(85, -180),
                      ],
                      color: LiveMapConfig.mapTint,
                      borderStrokeWidth: 0,
                    ),
                  ],
                ),
              // Circular geofence overlays for each client
              CircleLayer(
                circles: [
                  for (final client in _clients)
                    CircleMarker(
                      point: LatLng(client.lat, client.lng),
                      radius: client.radiusM.toDouble(),
                      useRadiusInMeter: true,
                      color: AppColors.gold.withValues(alpha: 0.12),
                      borderColor: AppColors.gold.withValues(alpha: 0.6),
                      borderStrokeWidth: 1.5,
                    ),
                ],
              ),
              // Navigation Path (Google Maps style path to destination)
              if (_navigationPath.length >= 2)
                PolylineLayer(
                  polylines: [
                    Polyline(
                      points: _navigationPath,
                      color: const Color(0x662563EB),
                      strokeWidth: 8.0,
                    ),
                    Polyline(
                      points: _navigationPath,
                      color: const Color(0xFF2563EB),
                      strokeWidth: 4.5,
                    ),
                  ],
                ),
              // Route polylines
              if (_route.length >= 2)
                PolylineLayer(
                  polylines: [
                    Polyline(
                      points: _route,
                      color: LiveMapConfig.routeGlowColor,
                      strokeWidth: LiveMapConfig.routeGlowWidth,
                    ),
                    Polyline(
                      points: _route,
                      color: LiveMapConfig.routeColor,
                      strokeWidth: LiveMapConfig.routeWidth,
                    ),
                  ],
                ),
              // Markers: Clients, visits, and current GPS position
              MarkerLayer(
                markers: [
                  // Active Navigation Target Pin Highlight
                  if (_targetClient != null)
                    Marker(
                      point: LatLng(_targetClient!.lat, _targetClient!.lng),
                      width: 52,
                      height: 52,
                      child: Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF2563EB),
                          border: Border.all(color: Colors.white, width: 2.5),
                          boxShadow: const [
                            BoxShadow(color: Colors.black54, blurRadius: 8),
                          ],
                        ),
                        child: const Icon(
                          Icons.flag,
                          color: Colors.white,
                          size: 26,
                        ),
                      ),
                    ),
                  // Client Pins
                  for (final client in _clients)
                    Marker(
                      point: LatLng(client.lat, client.lng),
                      width: 44,
                      height: 44,
                      child: GestureDetector(
                        onTap: () => _showClientDetails(client),
                        child: Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: AppColors.card.withValues(alpha: 0.9),
                            border: Border.all(color: AppColors.gold, width: 2),
                            boxShadow: const [
                              BoxShadow(color: Colors.black45, blurRadius: 4),
                            ],
                          ),
                          child: const Icon(
                            Icons.storefront,
                            color: AppColors.gold,
                            size: 22,
                          ),
                        ),
                      ),
                    ),
                  // Logged Visits Pins
                  for (final visit in _visits)
                    if (visit['latitude'] is num && visit['longitude'] is num)
                      Marker(
                        point: LatLng(
                          (visit['latitude'] as num).toDouble(),
                          (visit['longitude'] as num).toDouble(),
                        ),
                        width: 38,
                        height: 38,
                        child: GestureDetector(
                          onTap: () => _showVisitNote(visit),
                          child: Container(
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: Colors.green,
                              boxShadow: [
                                BoxShadow(color: Colors.black45, blurRadius: 4),
                              ],
                            ),
                            child: const Icon(
                              Icons.check,
                              color: Colors.white,
                              size: 22,
                            ),
                          ),
                        ),
                      ),
                  // Current Driver GPS Position
                  if (_hasFix)
                    Marker(
                      point: _current,
                      width: 52,
                      height: 52,
                      child: Transform.rotate(
                        angle: _heading * math.pi / 180,
                        child: const Icon(
                          Icons.directions_car_filled,
                          color: AppColors.cream,
                          size: 38,
                          shadows: [
                            Shadow(
                              color: Colors.black87,
                              blurRadius: 10,
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
              RichAttributionWidget(
                attributions: [
                  TextSourceAttribution(
                    '© OpenStreetMap contributors',
                  ),
                ],
              ),
            ],
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
              child: Column(
                children: [
                  Row(
                    children: [
                      if (_offlineMode || _offlineTiles)
                        const _HudChip(
                          icon: Icons.wifi_off,
                          label: 'Offline mode',
                        ),
                      const Spacer(),
                      IconButton(
                        tooltip: 'Close map',
                        onPressed: () => Navigator.of(context).maybePop(),
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.card.withValues(alpha: 0.94),
                          foregroundColor: AppColors.cream,
                        ),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  if (_hint != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.card.withValues(alpha: 0.96),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        _hint!,
                        style: const TextStyle(color: AppColors.cream),
                      ),
                    ),
                  ],
                  if (_autoVisitBanner != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E7E34),
                        borderRadius: BorderRadius.circular(14),
                        boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 6)],
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.check_circle, color: Colors.greenAccent, size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _autoVisitBanner!,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (_targetClient != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.card.withValues(alpha: 0.96),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFF2563EB), width: 1.5),
                        boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 6)],
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: const Color(0xFF2563EB).withValues(alpha: 0.2),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.navigation, color: Color(0xFF38BDF8), size: 20),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Next Stop: ${_targetClient!.name}',
                                  style: const TextStyle(
                                    color: AppColors.cream,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  '${(ClientService.calculateDistanceMeters(_current.latitude, _current.longitude, _targetClient!.lat, _targetClient!.lng) / 1000).toStringAsFixed(1)} km away · Auto-logs on arrival',
                                  style: const TextStyle(color: AppColors.muted, fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                          ElevatedButton.icon(
                            onPressed: () => _openGoogleMapsNavigation(_targetClient!),
                            icon: const Icon(Icons.map, size: 15),
                            label: const Text('Maps', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF2563EB),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const Spacer(),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FloatingActionButton.small(
                      heroTag: 'follow_me',
                      backgroundColor:
                          _follow ? AppColors.gold : AppColors.cardHighlight,
                      foregroundColor:
                          _follow ? AppColors.buttonText : AppColors.cream,
                      onPressed: () async {
                        setState(() => _follow = true);
                        if (!_hasFix) {
                          try {
                            final pos = await Geolocator.getCurrentPosition(
                              desiredAccuracy: LocationAccuracy.high,
                              timeLimit: const Duration(seconds: 4),
                            );
                            _current = LatLng(pos.latitude, pos.longitude);
                            _hasFix = true;
                          } catch (_) {}
                        }
                        _moveIfFollowing();
                      },
                      child: const Icon(Icons.my_location),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: _MetricCard(
                          label: 'TIME',
                          value: RouteMetrics.formatElapsed(_elapsed),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _MetricCard(
                          label: 'DISTANCE',
                          value: '${distanceKm.toStringAsFixed(2)} km',
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 92,
                        height: 62,
                        child: ElevatedButton(
                          onPressed: _busy || _stopping ? null : () => _logVisit(),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFFE5A93C),
                            foregroundColor: const Color(0xFF1A0F0A),
                            disabledBackgroundColor: const Color(0xFF5A4430),
                            elevation: 4,
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                          child: const Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.add_location_alt, size: 22, color: Color(0xFF1A0F0A)),
                              SizedBox(height: 2),
                              Text(
                                'Log Visit',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                  color: Color(0xFF1A0F0A),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    height: 54,
                    child: FilledButton.icon(
                      onPressed: _stopping ? null : _stopTracking,
                      icon: _stopping
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.stop_circle_outlined, size: 22, color: Colors.white),
                      label: Text(
                        _stopping ? 'Stopping Shift...' : 'Stop Tracking',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                          letterSpacing: 0.5,
                        ),
                      ),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFC0392B),
                        foregroundColor: Colors.white,
                        disabledBackgroundColor: const Color(0xFF6B221B),
                        elevation: 3,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(28),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showVisitNote(Map<String, dynamic> visit) async {
    final note = (visit['note'] as String?)?.trim();
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.card,
        title: const Text(
          'Completed Visit',
          style: TextStyle(color: AppColors.cream),
        ),
        content: Text(
          note == null || note.isEmpty ? 'Visit recorded on map.' : note,
          style: const TextStyle(color: AppColors.muted),
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFE5A93C),
              foregroundColor: const Color(0xFF1A0F0A),
            ),
            child: const Text('Close', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.card.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: AppColors.muted,
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.8,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: const TextStyle(
              color: AppColors.cream,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }
}

class _HudChip extends StatelessWidget {
  const _HudChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.card.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: AppColors.gold, size: 16),
          const SizedBox(width: 6),
          Text(
            label,
            style: const TextStyle(
              color: AppColors.cream,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}
