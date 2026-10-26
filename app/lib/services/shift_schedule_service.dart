import 'api_client.dart';

class ScheduledShift {
  const ScheduledShift({
    required this.title,
    required this.start,
    required this.end,
    this.id,
    this.clientId,
    this.clientName,
    this.clientAddress,
    this.clientLat,
    this.clientLng,
    this.clientRadiusM,
    this.priority,
    this.status,
    this.note,
    this.isSample = false,
  });

  final String title;
  final DateTime start;
  final DateTime end;
  final int? id;
  final int? clientId;
  final String? clientName;
  final String? clientAddress;
  final double? clientLat;
  final double? clientLng;
  final int? clientRadiusM;
  final String? priority;
  final String? status;
  final String? note;
  final bool isSample;
}

class ShiftScheduleService {
  Future<List<ScheduledShift>> getUpcomingShifts() async {
    try {
      final dynamic jsonList = await ApiClient.get('/assignments/mine');
      if (jsonList is List) {
        return jsonList.map((item) {
          final json = item as Map<String, dynamic>;
          final dateStr = json['scheduledDate'] as String? ?? DateTime.now().toIso8601String().split('T').first;
          final timeStr = (json['scheduledTime'] as String?) ?? '09:00:00';

          DateTime start;
          try {
            start = DateTime.parse('${dateStr}T$timeStr');
          } catch (_) {
            start = DateTime.now();
          }
          final end = start.add(const Duration(hours: 1));
          final clientName = json['clientName'] as String? ?? 'Assigned Client';
          final note = json['note'] as String? ?? '';

          return ScheduledShift(
            id: (json['id'] as num?)?.toInt(),
            clientId: (json['clientId'] as num?)?.toInt(),
            clientName: clientName,
            clientAddress: json['clientAddress'] as String?,
            clientLat: (json['clientLat'] as num?)?.toDouble(),
            clientLng: (json['clientLng'] as num?)?.toDouble(),
            clientRadiusM: (json['clientRadiusM'] as num?)?.toInt(),
            priority: json['priority'] as String?,
            status: json['status'] as String?,
            note: note,
            title: note.isEmpty ? clientName : '$clientName · $note',
            start: start,
            end: end,
            isSample: false,
          );
        }).toList();
      }
    } catch (_) {}

    // Fallback sample if offline or error
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day).add(
      const Duration(days: 1, hours: 8),
    );
    return [
      ScheduledShift(
        title: 'Morning Route (Scheduled)',
        start: tomorrow,
        end: tomorrow.add(const Duration(hours: 8)),
        isSample: true,
      ),
    ];
  }
}
