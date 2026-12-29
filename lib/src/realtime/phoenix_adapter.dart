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
    required this.errors,
    PhoenixTransport transport = const WebSocketPhoenixTransport(),
    Random? random,
    Duration heartbeat = const Duration(seconds: 30),
    this.allowInsecureGateway = false,
  }) {
    client = PhoenixRealtimeClient(
      // Kosong bila bukan wss (SPEC §2.1/S6): klien tidak menyambung.
      url: () =>
          _socketUrl ?? _validGatewayUrl(storage.realtimeUrl.trim()) ?? '',
      ownUser: () => storage.userId,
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
    client.onRoomLeft.listen((id) {
      _roomSources.remove(id);
      _dropQueue(id, 'room forgotten');
      _roomLeft.add(id);
    });
    client.onRoomJoined.listen(_flushCustomEvents);
    client.customEvents.listen(_customEvents.add);
    client.onAuthFailed.listen((_) {
      logger.log('QRealtime(phoenix) -> realtime_token rejected (403); '
          'reconnect stopped until token change, open() or login');
      errors.add(QError('Realtime token rejected (403)', null, 403));
    });
  }

  /// Hanya untuk test (`debugConfigureRealtime`): izinkan `ws://`.
  final bool allowInsecureGateway;
  final Storage storage;
  final Dio dio;
  final Logger logger;
  final StreamController<QError> errors;
  String? _socketUrl;
  late final PhoenixRealtimeClient client;

  final _resync = StreamController<Duration>.broadcast(sync: true);
  final _configReload = StreamController<void>.broadcast(sync: true);
  final _roomLeft = StreamController<int>.broadcast(sync: true);

  /// Siapa yang menginginkan tiap room: `room` (chat), `event` (langganan
  /// custom event), `publish` (antrean custom event). Room tetap tergabung
  /// selama masih ada satu sumber (seperti sdk-js).
  final _roomSources = <int, Set<String>>{};
  final _queues = <int, List<_QueuedEvent>>{};
  final _drainTimers = <int, Timer>{};
  final _expiryTimers = <int, Timer>{};

  /// Pemberitahuan `unsupported` (SPEC D10) hanya sekali per instance SDK
  /// (adapter hidup selama SDK), dan hanya bila pemanggil di mode `phoenix`.
  bool _unsupportedNoticed = false;
  bool _reportUnsupported = false;

  /// Batas antrean publish per room, jeda antar push, dan umur item (sdk-js).
  static const customEventQueueMax = 10;
  static const customEventGap = Duration(milliseconds: 200);
  static const customEventTtl = Duration(seconds: 5);
  final _customEvents =
      StreamController<PhoenixCustomEvent>.broadcast(sync: true);
  final _state = StreamController<QRealtimeState>.broadcast(sync: true);
  QRealtimeState? _lastState;

  /// Gateway meminta sync; argumen = jitter maksimum yang masih harus
  /// ditunggu (saat ini klien sudah menerapkan jitter sendiri, jadi nol).
  Stream<Duration> get onResync => _resync.stream;

  /// `transport_changed` atau token 404: baca ulang `/sdk/config`.
  Stream<void> get onConfigReloadNeeded => _configReload.stream;

  /// `custom_event` dari gateway (semua room yang tergabung).
  Stream<PhoenixCustomEvent> get customEvents => _customEvents.stream;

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
    for (final timer in _drainTimers.values) {
      timer.cancel();
    }
    _drainTimers.clear();
    for (final timer in _expiryTimers.values) {
      timer.cancel();
    }
    _expiryTimers.clear();
    for (final id in _queues.keys.toList()) {
      _dropQueue(id, 'stopped');
    }
    _roomSources.clear();
    for (final id in client.desiredRooms) {
      client.leaveRoom(id);
    }
    for (final user in client.desiredWatches) {
      client.unwatchPresence(user);
    }
    _emitState();
  }

  @override
  void subscribeRoom(QChatRoom room) => acquireRoom(room.id, 'room');

  @override
  void unsubscribeRoom(int roomId) => releaseRoom(roomId, 'room');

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

  /// Minta room untuk [source]; join bila belum.
  void acquireRoom(int roomId, String source) {
    (_roomSources[roomId] ??= {}).add(source);
    client.joinRoom(roomId);
  }

  /// Lepas [source]; room ditinggalkan hanya bila tidak ada sumber lain.
  void releaseRoom(int roomId, String source) {
    final sources = _roomSources[roomId];
    if (sources == null) return;
    sources.remove(source);
    if (sources.isNotEmpty) return;
    _roomSources.remove(roomId);
    client.leaveRoom(roomId);
  }

  Set<String> roomSources(int roomId) => {...?_roomSources[roomId]};

  void watchPresence(String userId) => client.watchPresence(userId);

  void unwatchPresence(String userId) => client.unwatchPresence(userId);

  /// Publish `custom_event` (`{data}`). Seperti sdk-js: tidak pernah
  /// melempar; penolakan gateway (`too_large`, `rate_limited`,
  /// `bad_payload`, `unavailable`, `unsupported`) hanya dicatat. Room yang
  /// belum tergabung di-join untuk publish dan eventnya diantre (maks 10 per
  /// room, satu push per 200 ms, umur 5 dtk, yang terlama dibuang bila
  /// penuh). [queue] false (mode `both`, MQTT sudah membawa): tidak diantre.
  Future<void> publishCustomEvent(int roomId, Object? data,
      {bool queue = true, bool reportUnsupported = false}) async {
    _reportUnsupported = reportUnsupported;
    final joined = client.isRoomJoined(roomId);
    if (joined && (!queue || !_queues.containsKey(roomId))) {
      _pushCustomEvent(roomId, data);
      return;
    }
    if (!queue) {
      logger.log('QRealtime(phoenix) -> custom_event not queued '
          '(room not joined)');
      return;
    }
    acquireRoom(roomId, 'publish');
    final q = _queues.putIfAbsent(roomId, () => []);
    if (q.length >= customEventQueueMax) {
      q.removeAt(0);
      logger.log('QRealtime(phoenix) -> custom_event queue full: '
          'dropping oldest');
    }
    q.add(_QueuedEvent(data, DateTime.now().add(customEventTtl)));
    if (joined) {
      _flushCustomEvents(roomId);
    } else {
      _armExpiry(roomId);
    }
  }

  void _flushCustomEvents(int roomId) {
    if (_drainTimers.containsKey(roomId) || !_queues.containsKey(roomId)) {
      return;
    }
    void step() {
      _drainTimers.remove(roomId);
      final q = _queues[roomId];
      if (q == null) return;
      final now = DateTime.now();
      _QueuedEvent? item;
      while (q.isNotEmpty) {
        final candidate = q.removeAt(0);
        if (!candidate.expiry.isAfter(now)) {
          logger.log('QRealtime(phoenix) -> custom_event expired in queue: '
              'dropped');
          continue;
        }
        item = candidate;
        break;
      }
      if (item != null) _pushCustomEvent(roomId, item.data);
      if (q.isNotEmpty && client.running) {
        _drainTimers[roomId] = Timer(customEventGap, step);
        return;
      }
      _queues.remove(roomId);
      _expiryTimers.remove(roomId)?.cancel();
      // Chat atau langganan custom event mungkin masih memakai room.
      releaseRoom(roomId, 'publish');
    }

    step();
  }

  /// Room yang tak kunjung tergabung (join ditolak/5xx) tidak boleh diminta
  /// selamanya: setelah TTL item kedaluwarsa dibuang, dan bila antrean habis
  /// sumber `publish` dilepas.
  void _armExpiry(int roomId) {
    if (_expiryTimers.containsKey(roomId)) return;
    _expiryTimers[roomId] = Timer(customEventTtl, () {
      _expiryTimers.remove(roomId);
      final q = _queues[roomId];
      if (q == null) return;
      final now = DateTime.now();
      final before = q.length;
      q.removeWhere((e) => !e.expiry.isAfter(now));
      if (q.length != before) {
        logger.log('QRealtime(phoenix) -> custom_event expired in queue: '
            'dropped ${before - q.length}');
      }
      if (q.isEmpty) {
        _drainTimers.remove(roomId)?.cancel();
        _queues.remove(roomId);
        releaseRoom(roomId, 'publish');
      } else {
        _armExpiry(roomId);
      }
    });
  }

  void _dropQueue(int roomId, String why) {
    _expiryTimers.remove(roomId)?.cancel();
    _drainTimers.remove(roomId)?.cancel();
    final q = _queues.remove(roomId);
    if (q != null && q.isNotEmpty) {
      logger.log('QRealtime(phoenix) -> custom_event dropped '
          '(${q.length}, $why)');
    }
  }

  void _pushCustomEvent(int roomId, Object? data) {
    client.publishCustomEvent(roomId, data).then<void>((_) {},
        onError: (Object e) {
      final reason = e is PhoenixPushException ? e.reason : '$e';
      logger.log('QRealtime(phoenix) -> custom_event rejected: $reason');
      if (reason == 'unsupported' &&
          _reportUnsupported &&
          !_unsupportedNoticed) {
        _unsupportedNoticed = true;
        // Tanpa id room/user (SPEC D10).
        errors.add(QError('Custom events are not supported by the realtime '
            'gateway (retired or CUSTOM_EVENTS_ENABLED is off); they are '
            'not delivered in phoenix mode'));
      }
    });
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

  /// `results.url` dan `realtime_url` hanya dipakai bila wss tanpa userinfo,
  /// query, fragment (SPEC §2.1); `results.url` yang ditolak jatuh ke
  /// `realtime_url`, yang ditolak juga berarti tidak ada gateway.
  String? _validGatewayUrl(Object? value) =>
      validGatewayUrl(value, allowInsecure: allowInsecureGateway);

  /// Token socket/room dari sdk-api. Gagal (mis. 403 setelah token user
  /// direset) dilempar sebagai [PhoenixTokenException]; klien Phoenix lalu
  /// mundur dengan backoff, tidak pernah crash.
  Future<String?> _fetchToken(String path, {int? roomId}) async {
    try {
      final response = await dio
          .get<Object?>(
            path,
            queryParameters: roomId == null ? null : {'room_id': roomId},
          )
          .timeout(const Duration(seconds: 10)); // SPEC L3
      final data = response.data;
      final results = data is Map ? data['results'] : null;
      final token = results is Map ? results['token'] : null;
      if (path == 'realtime_token' && results is Map) {
        _socketUrl = _validGatewayUrl(results['url']);
      }
      return token is String ? token : null;
    } on TimeoutException {
      logger.log('QRealtime(phoenix) -> $path timed out');
      throw PhoenixTokenException('request timed out');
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

/// `wss://` tanpa userinfo, query, fragment (SPEC §2.1/S6); `ws://` hanya bila
/// [allowInsecure] (test). Selain itu null.
String? validGatewayUrl(Object? value, {bool allowInsecure = false}) {
  if (value is! String) return null;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty) return null;
  final okScheme = uri.scheme == 'wss' || (allowInsecure && uri.scheme == 'ws');
  if (!okScheme) return null;
  if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) return null;
  return value;
}

class _QueuedEvent {
  const _QueuedEvent(this.data, this.expiry);

  final Object? data;
  final DateTime expiry;
}
