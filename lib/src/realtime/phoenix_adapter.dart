import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';

import '../core.dart';
import '../core/phoenix.dart';
import '../domain/room/room-model.dart';
import '../impls/mqtt-impls.dart' show QMqttMessage;
import 'adapter.dart';

export '../core/phoenix.dart' show PhoenixTransport;

/// Membungkus [PhoenixRealtimeClient] (protokol Phoenix: frame, channel,
/// backoff) dan mengurus token ke sdk-api.
class PhoenixRealtimeAdapter implements QPushAdapter {
  PhoenixRealtimeAdapter({
    required this.storage,
    required this.dio,
    required this.logger,
    PhoenixTransport transport = const WebSocketPhoenixTransport(),
    Random? random,
    Duration heartbeat = const Duration(seconds: 30),
  }) {
    client = PhoenixRealtimeClient(
      url: () => storage.realtimeUrl,
      fetchSocketToken: () => _fetchToken('realtime_token'),
      fetchRoomToken: (roomId) =>
          _fetchToken('realtime_room_token', roomId: roomId),
      transport: transport,
      random: random,
      heartbeatInterval: heartbeat,
      log: logger.log,
    );
    client.onConnectionChanged.listen((_) => _emitState());
    client.onResync.listen((_) => _resync.add(Duration.zero));
    client.onTransportChanged.listen((_) => _configReload.add(null));
    client.onTokenNotFound.listen((_) => _configReload.add(null));
    client.onRoomLeft.listen(_roomLeft.add);
  }

  final Storage storage;
  final Dio dio;
  final Logger logger;
  late final PhoenixRealtimeClient client;

  final _resync = StreamController<Duration>.broadcast(sync: true);
  final _configReload = StreamController<void>.broadcast(sync: true);
  final _roomLeft = StreamController<int>.broadcast(sync: true);
  final _state = StreamController<QRealtimeState>.broadcast(sync: true);
  QRealtimeState? _lastState;

  /// Gateway meminta sync; argumen = jitter maksimum yang masih harus
  /// ditunggu (saat ini klien sudah menerapkan jitter sendiri, jadi nol).
  Stream<Duration> get onResync => _resync.stream;

  /// `transport_changed` atau token 404: baca ulang `/sdk/config`.
  Stream<void> get onConfigReloadNeeded => _configReload.stream;

  /// Server mengeluarkan user dari room; room dilupakan.
  Stream<int> get onRoomLeft => _roomLeft.stream;

  @override
  String get name => 'phoenix';

  @override
  QRealtimeState get state {
    if (client.connected) return QRealtimeState.connected;
    if (!client.running) return QRealtimeState.stopped;
    return client.hasConnected
        ? QRealtimeState.reconnecting
        : QRealtimeState.connecting;
  }

  @override
  Stream<QRealtimeState> get stateChanges => _state.stream;

  void _emitState() {
    final s = state;
    if (s == _lastState) return;
    _lastState = s;
    _state.add(s);
  }

  @override
  Stream<QMqttMessage> get events => client.updates;

  @override
  void start() {
    client.start();
    _emitState();
  }

  @override
  Future<void> stop() async {
    client.stop();
    for (final id in client.desiredRooms) {
      client.leaveRoom(id);
    }
    _emitState();
  }

  @override
  void subscribeRoom(QChatRoom room) => client.joinRoom(room.id);

  @override
  void unsubscribeRoom(int roomId) => client.leaveRoom(roomId);

  /// Gateway menentukan keanggotaan room sendiri.
  @override
  void updateRoomParticipants(
    int roomId, {
    Iterable<String> added = const [],
    Iterable<String> removed = const [],
  }) {}

  @override
  void publishTyping(int roomId, bool isTyping) {
    client.publishTyping(roomId, isTyping);
  }

  @override
  void reconnectNow() {
    // Socket sering sudah mati setelah background: coba sekarang dengan
    // token baru alih-alih menunggu sisa backoff.
    client.reconnectNow();
    _emitState();
  }

  @override
  void onUserTokenChanged() {
    client.reopen();
    _emitState();
  }

  /// Token socket/room dari sdk-api. Gagal (mis. 403 setelah token user
  /// direset) dilempar sebagai [PhoenixTokenException]; klien Phoenix lalu
  /// mundur dengan backoff, tidak pernah crash.
  Future<String?> _fetchToken(String path, {int? roomId}) async {
    try {
      final response = await dio.get<Object?>(
        path,
        queryParameters: roomId == null ? null : {'room_id': roomId},
      );
      final data = response.data;
      final results = data is Map ? data['results'] : null;
      final token = results is Map ? results['token'] : null;
      return token is String ? token : null;
    } on DioException catch (error) {
      logger.log('QRealtime(phoenix) -> $path failed '
          '(status ${error.response?.statusCode})');
      throw PhoenixTokenException(
        error.message ?? 'request failed',
        statusCode: error.response?.statusCode,
      );
    }
  }
}
