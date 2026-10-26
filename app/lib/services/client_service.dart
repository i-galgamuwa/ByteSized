import 'dart:math' as math;
import 'api_client.dart';

class ClientModel {
  const ClientModel({
    required this.id,
    required this.name,
    required this.address,
    required this.lat,
    required this.lng,
    required this.radiusM,
    this.distanceM,
  });

  final int id;
  final String name;
  final String address;
  final double lat;
  final double lng;
  final int radiusM;
  final double? distanceM;

  factory ClientModel.fromJson(Map<String, dynamic> json) {
    return ClientModel(
      id: (json['id'] as num).toInt(),
      name: json['name'] as String? ?? 'Client',
      address: json['address'] as String? ?? '',
      lat: (json['lat'] as num).toDouble(),
      lng: (json['lng'] as num).toDouble(),
      radiusM: (json['radiusM'] as num?)?.toInt() ?? 100,
      distanceM: (json['distanceM'] as num?)?.toDouble(),
    );
  }

  ClientModel copyWithDistance(double distM) {
    return ClientModel(
      id: id,
      name: name,
      address: address,
      lat: lat,
      lng: lng,
      radiusM: radiusM,
      distanceM: distM,
    );
  }
}

class ClientService {
  /// Haversine distance in meters between two lat/lng points.
  static double calculateDistanceMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const r = 6371000.0; // Earth radius in meters
    final dLat = (lat2 - lat1) * (math.pi / 180.0);
    final dLon = (lon2 - lon1) * (math.pi / 180.0);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * (math.pi / 180.0)) *
            math.cos(lat2 * (math.pi / 180.0)) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return r * c;
  }

  /// Whether user coordinate is within the client's circular geofence.
  static bool isInsideGeofence(double userLat, double userLng, ClientModel client) {
    final dist = calculateDistanceMeters(userLat, userLng, client.lat, client.lng);
    return dist <= client.radiusM;
  }

  /// Fetch all active clients from backend.
  Future<List<ClientModel>> getClients() async {
    try {
      final dynamic res = await ApiClient.get('/clients');
      if (res is List) {
        return res
            .map((item) => ClientModel.fromJson(item as Map<String, dynamic>))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  /// Fetch clients near given coordinates, ordered by proximity.
  Future<List<ClientModel>> getNearbyClients(
    double lat,
    double lng, {
    int limit = 15,
  }) async {
    try {
      final dynamic res = await ApiClient.get(
        '/clients/nearby?lat=$lat&lng=$lng&limit=$limit',
      );
      if (res is List) {
        return res
            .map((item) => ClientModel.fromJson(item as Map<String, dynamic>))
            .toList();
      }
    } catch (_) {}

    // Fallback: fetch all and compute local distances
    final all = await getClients();
    final withDistances = all.map((c) {
      final dist = calculateDistanceMeters(lat, lng, c.lat, c.lng);
      return c.copyWithDistance(dist);
    }).toList();
    withDistances.sort((a, b) => (a.distanceM ?? 0).compareTo(b.distanceM ?? 0));
    return withDistances.take(limit).toList();
  }
}
