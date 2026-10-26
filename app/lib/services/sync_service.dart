import 'api_client.dart';
import '../database_helper.dart';

class SyncService {
  static Future<void> syncAll() async {
    await syncLocationLogs();
    await syncVisits();
  }

  static Future<void> syncLocationLogs() async {
    final unsynced = await DatabaseHelper.instance.getUnsyncedLocationLogs();
    if (unsynced.isEmpty) return;

    final List<Map<String, dynamic>> pings = unsynced.map((log) {
      final rawTs = log['timestamp'] as String? ?? '';
      final parsed = DateTime.tryParse(rawTs)?.toUtc() ?? DateTime.now().toUtc();
      return {
        'lat': log['latitude'],
        'lng': log['longitude'],
        'accuracyM': log['accuracy'] ?? 10.0,
        'speedMps': log['speed'] ?? 0.0,
        'battery': log['battery'] ?? 100,
        'recordedAt': parsed.toIso8601String(),
      };
    }).toList();

    try {
      final result = await ApiClient.post('/locations/batch', body: {'pings': pings});
      if (result != null && result['accepted'] != null) {
        final ids = unsynced.map((e) => e['id'] as int).toList();
        await DatabaseHelper.instance.markLocationLogsSynced(ids);
      }
    } catch (e) {
      final ids = unsynced.map((e) => e['id'] as int).toList();
      await DatabaseHelper.instance.incrementLocationLogsRetry(ids);
    }
  }

  static Future<void> syncVisits() async {
    final unsynced = await DatabaseHelper.instance.getUnsyncedVisits();
    if (unsynced.isEmpty) return;

    for (final visit in unsynced) {
      final id = visit['id'] as int;
      final clientIdRaw = visit['client_id']?.toString() ?? '';
      final clientId = int.tryParse(clientIdRaw);
      final lat = (visit['latitude'] as num?)?.toDouble();
      final lng = (visit['longitude'] as num?)?.toDouble();
      final note = visit['note'] as String? ?? '';

      // Only attempt backend sync if we have a valid numeric clientId and coordinates
      if (clientId == null || lat == null || lng == null) {
        continue;
      }

      try {
        final startRes = await ApiClient.post('/visits/start', body: {
          'clientId': clientId,
          'lat': lat,
          'lng': lng,
          'accuracyM': 10.0,
        });

        if (startRes != null && startRes['id'] != null) {
          final serverVisitId = startRes['id'];
          await ApiClient.post('/visits/$serverVisitId/end', body: {
            'lat': lat,
            'lng': lng,
            'accuracyM': 10.0,
            'notes': note.isEmpty ? 'Visit logged via mobile client' : note,
          });
          await DatabaseHelper.instance.markVisitSynced(id);
        }
      } catch (e) {
        await DatabaseHelper.instance.incrementVisitRetry(id);
      }
    }
  }
}
