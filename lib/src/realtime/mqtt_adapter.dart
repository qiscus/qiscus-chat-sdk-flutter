import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:fpdart/fpdart.dart';
import 'package:mqtt_client/mqtt_client.dart';

import '../app_lifecycle.dart' show MqttConnectionTracker;
import '../core.dart';
import '../domain/room/room-model.dart';
import '../impls/mqtt-impls.dart';
import '../impls/room-topic-subscriptions.dart';
import '../impls/room/get-participants-impl.dart';
import '../impls/room/publish-custom-event-impl.dart';
import '../impls/user/publish-online-presence-impl.dart';
import '../impls/user/publish-user-typing-impl.dart';
import '../utils.dart' show TaskEitherX, EitherX;
import 'adapter.dart';

/// Jalur MQTT lama (mqtt_client). Perilaku dipindahkan apa adanya dari
/// `QiscusSDK`; [MqttClient] dibuat lazy, jadi selama adapter ini tidak
/// dipakai (mode `phoenix`) tidak ada objek MQTT sama sekali.
class MqttRealtimeAdapter implements QPushAdapter {
  MqttRealtimeAdapter({
    required this.storage,
    required this.dio,
    required this.logger,
    required this.errors,
  });

  final Storage storage;
  final Dio dio;
  final Logger logger;
  final StreamController<QError> errors;

  MqttClient? _client;
  MqttConnectionTracker? _trackerOrNull;
  final _rooms = <int, QChatRoom>{};
  final _applied = <int>{};

  void _log(String m) => logger.log('QRealtime(mqtt) -> $m');

  /// Client MQTT. Mengaksesnya membuatnya (tanpa menyambungkan).
  MqttClient get client => _client ??= _createClient();

  MqttConnectionTracker get _tracker =>
      _trackerOrNull ??= MqttConnectionTracker(client);

  Tuple2<MqttClient, Storage> get _deps => Tuple2(client, storage);

  MqttClient _createClient() {
    final mqtt = getMqttClient(storage);
    observeMqttSubscribeErrors(mqtt, errors.add);
    // Dipasang setelah pelapor error supaya penolakan wildcard room yang
    // ditangani fallback per peserta tidak dilaporkan ke `onRealtimeError()`
    // sebagai error setiap kali room dibuka. `Debug` (bila aktif) tetap
    // melihat semua kegagalan karena memasang callback-nya belakangan.
    final reportFailure = mqtt.onSubscribeFail;
    mqtt.onSubscribeFail = (topic) {
      // Kegagalan lokal (request tidak terkirim, mis. terputus) bukan bukti
      // broker menolak wildcard; jangan pindah ke fallback karenanya.
      if (!mqttSubscribeInProgress(mqtt) &&
          _roomTopicSubs.isPendingWildcard(topic)) {
        _roomTopicSubs.onSubscribeFail(topic).ignore();
        return;
      }
      reportFailure?.call(topic);
    };
    return mqtt;
  }

  /// Subscription topic receipt/typing per room; wildcard dulu, topic per
  /// peserta bila broker menolak wildcard (lihat [RoomTopicSubscriptions]).
  late final RoomTopicSubscriptions _roomTopicSubs = RoomTopicSubscriptions(
    subscribe: (topic) => mqttSubscribeTopic(topic).run(client).run(),
    unsubscribe: (topic) => mqttUnsubscribeTopic(topic).run(client).run(),
    currentUserId: () => storage.currentUser?.id,
    fetchParticipants: _fetchParticipantIds,
  );

  Future<Set<String>> _fetchParticipantIds(String roomUniqueId) async {
    if (roomUniqueId.isEmpty) return {};
    // `tryCatch` melempar ulang QError dari `sendApiRequest`, jadi kegagalan
    // bisa datang sebagai exception, bukan hanya Left.
    try {
      var result = await getParticipantsImpl(
        roomUniqueId,
        limit: RoomTopicSubscriptions.maxParticipantTopics,
      ).run(dio).run();
      return result.match<Set<String>>(
        (_) => <String>{},
        (it) => it.map((p) => p.id).toSet(),
      );
    } catch (_) {
      return {};
    }
  }

  // ---- QRealtimeAdapter ---------------------------------------------------

  @override
  String get name => 'mqtt';

  /// Status mentah mqtt_client (dipakai untuk `onConnected()` dst. agar
  /// semantik lama tidak berubah).
  MqttConnectionState? get connectionState => client.connectionStatus?.state;

  @override
  QRealtimeState get state {
    if (_client == null) return QRealtimeState.stopped;
    switch (_client!.connectionStatus?.state) {
      case MqttConnectionState.connected:
        return QRealtimeState.connected;
      case MqttConnectionState.connecting:
        return QRealtimeState.connecting;
      case MqttConnectionState.disconnecting:
        return QRealtimeState.reconnecting;
      default:
        return QRealtimeState.stopped;
    }
  }

  // Polling 300 ms: mqtt_client tidak punya callback untuk semua transisi
  // (connecting/disconnecting/faulted), dan semantik `onConnected()` lama
  // memang berbasis polling.
  @override
  late final Stream<QRealtimeState> stateChanges =
      Stream<QRealtimeState>.periodic(
    const Duration(milliseconds: 300),
    (_) => state,
  ).distinct().asBroadcastStream();

  bool get _isConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  @override
  late final Stream<QMqttMessage> events =
      mqttUpdates().map((s) => s.transform(mqttExpandTransformer)).run(client);

  @override
  void start() {
    connect().ignore();
  }

  /// Connect + subscribe topic user dan room yang diinginkan.
  Future<void> connect() async {
    if (storage.isRealtimeManuallyClosed) return;
    if (storage.isRealtimeEnabled) {
      events; // mqtt_client mengambil snapshot callback saat connect
      _tracker.install(); // sebelum connect: callback di-snapshot
      await client.connect().ignoreAwaited();
    }

    await _doOnConnected(() {
      var token = storage.token!;
      var r1 = mqttSubscribeTopic(TopicBuilder.messageNew(token));
      var r2 = mqttSubscribeTopic(TopicBuilder.messageUpdated(token));
      var r3 = mqttSubscribeTopic(TopicBuilder.notification(token));
      r1.run(client).runOrThrow();
      r2.run(client).runOrThrow();
      r3.run(client).runOrThrow();
    });
  }

  /// Connect mentah tanpa subscribe (dipakai `openRealtimeConnection()`).
  Future<void> connectOnly() async {
    events; // mqtt_client mengambil snapshot callback saat connect
    await client.connect();
  }

  @override
  Future<void> stop() async {
    _rooms.clear();
    _applied.clear();
    _roomTopicSubs.clear();
    _client?.disconnect();
  }

  @override
  void onUserTokenChanged() {
    connect().ignore();
  }

  @override
  void reconnectNow() {
    if (!storage.isRealtimeEnabled || storage.isRealtimeManuallyClosed) {
      return;
    }
    if (_isConnected) return;

    // Status dilacak SDK sendiri lewat callback publik mqtt_client; lihat
    // [MqttConnectionTracker]. Memanggil `connect()` saat auto reconnect
    // berjalan membuat dua koneksi dengan client id yang sama yang saling
    // menendang.
    _tracker.install();
    if (!_tracker.hasConnected) {
      // Belum pernah connect, connect awal gagal (`faulted`), atau sudah
      // disconnect. mqtt_client hanya auto reconnect setelah koneksi pertama
      // sukses, jadi tanpa ini kondisi ini tidak pernah pulih sendiri.
      if (client.connectionStatus?.state == MqttConnectionState.connecting) {
        return; // connect awal masih berjalan, punya timeout sendiri
      }
      connect().ignore();
    } else if (!_tracker.autoReconnectInProgress) {
      if (client.autoReconnect) {
        client.doAutoReconnect();
      } else {
        connect().ignore();
      }
    }
  }

  // ---- rooms --------------------------------------------------------------

  @override
  void subscribeRoom(QChatRoom room) {
    _rooms[room.id] = room;
    _applyRoom(room).ignore();
  }

  Future<void> _applyRoom(QChatRoom room) async {
    _applied.add(room.id);
    var participants = room.participants.map((it) => it.id).toSet();
    await _doOnConnected(() {
      _roomTopicSubs.add(room.id, room.uniqueId, participants);
    });
  }

  @override
  void unsubscribeRoom(int roomId) {
    _rooms.remove(roomId);
    _applied.remove(roomId);
    _doOnConnected(() => _roomTopicSubs.remove(roomId)).ignore();
  }

  /// Perbarui topic room yang sedang di-subscribe setelah peserta berubah
  /// lewat SDK ini. Perubahan dari pihak lain baru terlihat setelah aplikasi
  /// memanggil `subscribeChatRoom` lagi dengan room terbaru.
  @override
  void updateRoomParticipants(
    int roomId, {
    Iterable<String> added = const [],
    Iterable<String> removed = const [],
  }) {
    _doOnConnected(() => _roomTopicSubs.updateParticipants(
          roomId,
          added: added,
          removed: removed,
        )).ignore();
  }

  @override
  Future<void> publishTyping(int roomId, [bool? isTyping = true]) {
    return _doOnConnected(() {
      publishUserTypingImpl(roomId: roomId, isTyping: isTyping)
          .run(_deps)
          .runOrThrow();
    });
  }

  // ---- khusus MQTT --------------------------------------------------------

  Future<void> publishCustomEvent(int roomId, Json payload) {
    return _doOnConnected(() {
      publishCustomEventImpl(roomId, payload).run(client).runOrThrow();
    });
  }

  Stream<Json> subscribeCustomEvent(int roomId) async* {
    var controller = StreamController<Json>();
    await _doOnConnected(() {
      var topic = TopicBuilder.customEvent(roomId);
      var stream = mqttSubscribeTopic(topic)
          .call(mqttForTopic(topic))
          .run(client)
          .run()
          .map((data) => jsonDecode(data.payload) as Json);
      controller.addStream(stream);
    });

    yield* controller.stream;
  }

  void unsubscribeCustomEvent(int roomId) {
    _doOnConnected(() {
      var topic = TopicBuilder.customEvent(roomId);
      mqttUnsubscribeTopic(topic).run(client).run();
    }).ignore();
  }

  Future<void> publishOnlinePresence(bool isOnline) {
    return _doOnConnected(() {
      publishOnlinePresenceImpl(isOnline).run(_deps).runOrThrow();
    });
  }

  void subscribeUserOnlinePresence(String userId) {
    _doOnConnected(() {
      mqttSubscribeTopic(TopicBuilder.presence(userId))
          .run(client)
          .runOrThrow();
    }).ignore();
  }

  void unsubscribeUserOnlinePresence(String userId) {
    _doOnConnected(() {
      mqttUnsubscribeTopic(TopicBuilder.presence(userId)).run(client).run();
    }).ignore();
  }

  // ---- menunggu koneksi ---------------------------------------------------

  Stream<MqttConnectionState> _connectionState() async* {
    const duration = Duration(milliseconds: 100);
    var stream =
        Stream.periodic(duration, (_) => client.connectionStatus?.state)
            .where((v) => v != null)
            .cast<MqttConnectionState>()
            .distinct();

    yield* stream;
  }

  Future<void> _connected() async {
    if (storage.isRealtimeEnabled == false ||
        storage.isRealtimeManuallyClosed == true) {
      return;
    }
    var stream = _connectionState();

    return stream
        .firstWhere((v) => v == MqttConnectionState.connected)
        .then((_) => null);
  }

  /// Batas tunggu koneksi realtime siap sebelum sebuah aksi realtime dilepas.
  ///
  /// Sebelumnya 1 detik. Nilai itu terlalu ketat untuk jaringan seluler:
  /// handshake TLS ke realtime server sering lebih dari 1 detik, dan begitu
  /// lewat batas, `cb` di-skip DIAM-DIAM tanpa retry. Karena rutin connect-nya
  /// membungkus SELURUH pendaftaran channel milik user di dalam
  /// `_doOnConnected`, timeout ini bisa membuat aplikasi tidak pernah
  /// mendaftar ke channel apa pun sejak login - bukan hanya bermasalah setelah
  /// reconnect.
  static const _connectedTimeout = Duration(seconds: 10);

  Future<void> _doOnConnected(void Function() cb) async {
    try {
      await _connected().timeout(_connectedTimeout).then((_) {
        if (_isConnected) {
          cb();
        }
      }).ignoreAwaited();
    } on TimeoutException catch (error, stackTrace) {
      _log('timed out waiting for the connection; action skipped');
      errors.add(
        QError(
          'Timed out after ${_connectedTimeout.inSeconds}s waiting for the'
          ' realtime connection; the pending realtime action was skipped.'
          ' ($error)',
          stackTrace,
        ),
      );
    } catch (error, stackTrace) {
      _log('action failed: $error');
      errors.add(
        QError.context('Realtime action failed', error, stackTrace),
      );
    }
  }
}

extension _IOEitherX<L extends QError, R> on IOEither<L, R> {
  R runOrThrow() => run().toThrow();
}
