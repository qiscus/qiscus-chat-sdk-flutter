import 'dart:async';

import '../domain/domains.dart';
import '../impls/mqtt-impls.dart' show QMqttMessage;

/// Mode transport realtime. `mqtt` adalah default dan perilaku lama.
enum RealtimeMode { mqtt, both, phoenix }

/// Nilai selain `both`/`phoenix` (kosong, `mqtt`, atau tidak dikenal) berarti
/// MQTT, jalur yang tidak boleh berubah perilakunya.
RealtimeMode parseRealtimeMode(String? value) {
  switch (value) {
    case 'both':
      return RealtimeMode.both;
    case 'phoenix':
      return RealtimeMode.phoenix;
    default:
      return RealtimeMode.mqtt;
  }
}

enum QRealtimeState { stopped, connecting, connected, reconnecting }

/// Dasar untuk semua adapter realtime, termasuk sync.
abstract class QRealtimeAdapter {
  /// `mqtt` | `phoenix` | `sync`. Dipakai sebagai prefix log dan kunci dedupe.
  String get name;

  QRealtimeState get state;

  /// Broadcast, distinct.
  Stream<QRealtimeState> get stateChanges;

  /// Idempotent, tidak pernah melempar.
  void start();

  /// Idempotent. Membatalkan semua timer dan melupakan room.
  Future<void> stop();
}

/// Transport push (mqtt, phoenix). Event dinormalisasi ke [QMqttMessage]
/// bertopic gaya MQTT: semua transformer konsumen sudah memakainya.
abstract class QPushAdapter implements QRealtimeAdapter {
  Stream<QMqttMessage> get events;

  /// Adapter menyimpan sendiri room yang diinginkan.
  void subscribeRoom(QChatRoom room);
  void unsubscribeRoom(int roomId);

  /// Phoenix: no-op.
  void updateRoomParticipants(
    int roomId, {
    Iterable<String> added = const [],
    Iterable<String> removed = const [],
  });

  /// Fire-and-forget.
  void publishTyping(int roomId, bool isTyping);

  /// Dipakai saat app kembali ke foreground.
  void reconnectNow();

  /// Dipanggil koordinator setelah token user berganti (L11).
  void onUserTokenChanged();
}
