import 'dart:async';

import 'package:async/async.dart';
import 'package:dio/dio.dart';
import 'package:freezed_annotation/freezed_annotation.dart' show protected;
import 'package:mqtt_client/mqtt_client.dart';

import 'core.dart';
import 'domain/domains.dart';
import 'impls/message/message-receipt-impl.dart';
import 'impls/message/on-message-deleted-impl.dart';
import 'impls/message/on-message-delivered-impl.dart';
import 'impls/message/on-message-read-impl.dart';
import 'impls/message/on-message-received-impl.dart';
import 'impls/message/on-message-updated-impl.dart';
import 'impls/mqtt-impls.dart';
import 'impls/room/on-room-cleared.dart';
import 'impls/sync.dart' show QRealtimeEvent;
import 'realtime/merge.dart';
export 'realtime/merge.dart' show mergeRealtimeUpdates;
import 'realtime/sync_adapter.dart';
import 'impls/user/on-user-presence-impl.dart';
import 'impls/user/on-user-typing-impl.dart';

mixin QRealtimeService {
  MqttClient get mqtt;
  Storage get storage;
  Dio get dio;

  late final Stream<QMqttMessage> _mqttUpdates =
      mqttUpdates().map((s) => s.transform(mqttExpandTransformer)).run(mqtt);

  /// Event dari gateway Phoenix, sudah berbentuk [QMqttMessage] bertopic gaya
  /// MQTT. Tidak pernah emit selama mode `mqtt` (default).
  @protected
  final StreamController<QMqttMessage> phoenixUpdates$ =
      StreamController<QMqttMessage>.broadcast(sync: true);

  /// `true` selama klien Phoenix berjalan; mengaktifkan dedupe lintas sumber
  /// pada mode `both`. Selalu `false` pada mode `mqtt`.
  @protected
  bool Function() isPhoenixActive = () => false;

  /// `true` bila socket Phoenix tersambung dan `user:me` sudah di-join.
  @protected
  bool Function() isPhoenixConnected = () => false;

  /// Gabungan jalur MQTT dan Phoenix untuk semua stream event realtime.
  /// Pada mode `mqtt` hanya meneruskan event MQTT apa adanya.
  late final Stream<QMqttMessage> _realtimeUpdates = mergeRealtimeUpdates(
    _mqttUpdates,
    phoenixUpdates$.stream,
    dedupeActive: () => isPhoenixActive(),
  );

  // mqtt_client snapshots callbacks at connect. Initialize only the bridge,
  // leaving application message/receipt/typing streams lazy.
  @protected
  void initializeMqttUpdates() {
    _mqttUpdates;
  }

  /// Kegagalan pada jalur sinkronisasi REST - jalur cadangan yang dipakai saat
  /// koneksi realtime tidak mengirimkan apa pun.
  ///
  /// Sebelumnya semua error di sini ditelan `catch (_) {}`, sehingga aplikasi
  /// tidak punya cara apa pun untuk tahu bahwa jalur cadangannya sendiri
  /// sedang gagal.
  final StreamController<QError> realtimeErrors$ =
      StreamController<QError>.broadcast();

  /// Event hasil `synchronizeEvent()` publik (dipanggil aplikasi, atau oleh
  /// SDK saat resume).
  ///
  /// Dulu hasilnya dibuang begitu saja. Kini diteruskan ke stream
  /// read/delivered/deleted/room cleared yang sama dengan hasil loop sync
  /// periodik. Broadcast karena dipakai empat stream; tiap stream berlangganan
  /// satu kali, jadi tiap event sampai sekali per stream.
  @protected
  final StreamController<QRealtimeEvent> syncEventSubs$ =
      StreamController<QRealtimeEvent>.broadcast();

  /// Id pesan yang dikirim aplikasi dari perangkat ini lewat `sendMessage()`.
  ///
  /// Dulu `sendMessage()` menggeser cursor sync ke id pesan yang baru dikirim,
  /// sehingga sync tidak pernah mengirim pesan sendiri ke `onMessageReceived()`
  /// (tapi juga melewatkan pesan orang lain yang belum tersinkron). Cursor kini
  /// hanya digeser oleh sync dan stream pesan masuk; set ini menjaga perilaku
  /// lama: pesan sendiri tidak dikirim ulang lewat jalur sync.
  final _sentMessageIds = _SeenMessageIds();

  @protected
  void registerSentMessageId(int messageId) {
    _sentMessageIds.add(messageId);
  }

  Duration _interval() {
    if (storage.token == null) return storage.syncInterval;
    if (isPhoenixConnected()) return storage.syncIntervalWhenConnected;
    return mqtt.connectionStatus?.state == MqttConnectionState.connected
        ? storage.syncIntervalWhenConnected
        : storage.syncInterval;
  }

  /// Tujuan hasil sync publik (`synchronize()`); diisi oleh SDK.
  @protected
  StreamController<QMessage>? get syncMessageSubs => null;

  /// Adapter sync: loop polling, `synchronize`, `synchronizeEvent`, `syncNow`.
  @protected
  late final SyncRealtimeAdapter syncAdapter = SyncRealtimeAdapter(
    storage: storage,
    dio: dio,
    logger: Logger(storage),
    errors: realtimeErrors$,
    interval: _interval,
    onMessage: (m) => syncMessageSubs?.add(m),
    onEvent: syncEventSubs$.add,
  );

  Stream<QMessage> _synchronize() => syncAdapter.messages;

  Stream<QRealtimeEvent> _synchronizeEvent() => syncAdapter.events;

  Stream<QMessage> getMessageReceivedStream({
    required StreamController<QMessage> messageReceivedSubs$,
    required Future<void> Function(
            {required int roomId, required int messageId})
        markAsDelivered,
    required Future<T> Function<T>(QInterceptor, T) triggerHook,
  }) {
    // Dedupe per id, bukan `distinct`: `distinct` hanya membandingkan dengan
    // event sebelumnya, jadi `5,7,6,8,10,9,6` lolos semua (6 dobel). Pesan yang
    // sama datang dari MQTT dan dari sync, dan sync bisa mengirim ulang batch.
    var seen = _SeenMessageIds();
    return StreamGroup.mergeBroadcast([
      messageReceivedSubs$.stream.where(_isNotSentHere),
      _synchronize().where(_isNotSentHere),
      _realtimeUpdates.transform(mqttMessageReceivedTransformer),
    ])
        .where((m) => seen.add(m.id))
        .tap((it) =>
            markAsDelivered(roomId: it.chatRoomId, messageId: it.id).ignore())
        .asyncMap((it) => triggerHook(QInterceptor.messageBeforeReceived, it))
        // Daftarkan ke store supaya event deleted/updated/status berikutnya
        // untuk pesan ini bisa dicocokkan.
        .tap((m) => storage.messages = {...storage.messages, m});
    // Sengaja TIDAK memajukan cursor `lastMessageId` di sini. Cursor itu
    // global dan hanya-maju, dan sync hanya menarik id > cursor. Pesan yang
    // datang lewat MQTT (atau `messageReceivedSubs$`) tidak membuktikan
    // pesan ber-id lebih kecil sudah diterima: id 820 yang terlewat tidak
    // akan pernah diambil bila 825 dari MQTT sudah menggeser cursor ke 825.
    // Cursor hanya maju dari respons sync REST (`_synchronizeOnce`,
    // `synchronize()`). Pesan yang ditarik ulang sync tapi sudah diterima
    // lewat MQTT dibuang oleh `seen` di atas.
  }

  bool _isNotSentHere(QMessage message) =>
      !_sentMessageIds.contains(message.id);

  /// Status delivered/read hanya bermakna untuk pesan milik user sendiri.
  ///
  /// Store kini juga berisi pesan yang dimuat dan diterima, termasuk milik
  /// user lain. Receipt atas pesan mereka (mis. dari `markAsDelivered`
  /// otomatis) tidak diteruskan, sama seperti sebelum store diisi pesan
  /// selain hasil `sendMessage`.
  bool _isOwnMessage(QMessage message) =>
      message.sender.id == storage.currentUser?.id;

  Stream<QMessage> getMessageReadStream() {
    return StreamGroup.mergeBroadcast([
      _synchronizeEvent().transform(syncMessageReadTransformerImpl),
      syncEventSubs$.stream.transform(syncMessageReadTransformerImpl),
      _realtimeUpdates.transform(mqttMessageReadTransformerImpl),
    ]).transform(_applyReceipts());
  }

  Stream<QMessage> getMessageDeliveredStream() {
    return StreamGroup.mergeBroadcast([
      _synchronizeEvent().transform(syncMessageDeliveredTransformerImpl),
      syncEventSubs$.stream.transform(syncMessageDeliveredTransformerImpl),
      _realtimeUpdates.transform(mqttMessageDeliveredTransformerImpl),
    ]).transform(_applyReceipts());
  }

  /// Terapkan tiap receipt ke store (dengan cascade, lihat
  /// [applyMessageReceipt]) dan emit satu event per pesan yang statusnya
  /// berubah, terlama dulu.
  ///
  /// Penerapan wajib terjadi sekali per receipt, jadi memakai `asyncMap`: pada
  /// stream broadcast ia hanya subscribe sekali ke sumbernya, sedangkan
  /// `map`/`expand` dijalankan ulang per listener - listener kedua tidak akan
  /// melihat perubahan apa pun bila penerapannya ada di sana.
  StreamTransformer<MessageReceipt, QMessage> _applyReceipts() {
    return StreamTransformer.fromBind((receipts) {
      return receipts
          .asyncMap((receipt) => applyMessageReceipt(
                storage.messages,
                receipt,
                currentUserId: storage.currentUser?.id,
              ))
          .expand((it) => it)
          .where(_isOwnMessage);
    });
  }

  Stream<QMessage> getMessageDeletedStream() {
    return StreamGroup.mergeBroadcast([
      _synchronizeEvent().transform(syncMessageDeletedTransformerImpl),
      syncEventSubs$.stream.transform(syncMessageDeletedTransformerImpl),
      _realtimeUpdates.transform(mqttMessageDeletedTransformerImpl)
    ])
        .map((state) => state.run(storage.messages))
        .tap((it) => storage.messages = it.second.toSet())
        .map((it) => it.first)
        .transform(nonNullTransformer());
  }

  Stream<QMessage> getMessageUpdatedStream() {
    return _realtimeUpdates
        .transform(mqttMessageUpdatedTransformerImpl)
        .map((state) => state.run(storage.messages))
        .tap((it) => storage.messages = it.second.toSet())
        .map((it) => it.first);
  }

  Stream<QUserTyping> getUserTypingStream() {
    return _realtimeUpdates.transform(mqttUserTypingTransformerImpl);
  }

  Stream<QUserPresence> getUserPresenceStream() {
    return _realtimeUpdates.transform(mqttUserPresenceTransformerImpl);
  }

  Stream<int> getRoomClearedStream() {
    return StreamGroup.mergeBroadcast([
      _synchronizeEvent().transform(syncRoomClearedTransformerImpl),
      syncEventSubs$.stream.transform(syncRoomClearedTransformerImpl),
      _realtimeUpdates.transform(mqttRoomClearedTransformerImpl),
    ]);
  }
}

/// Id pesan yang sudah diteruskan ke aplikasi. Dibatasi supaya tidak tumbuh
/// tanpa batas selama proses hidup; pesan lebih lama dari batas ini sudah
/// tertutup oleh cursor `lastMessageId`.
class _SeenMessageIds {
  static const _maxSize = 2000;

  final _ids = <int>{};

  /// `true` bila [id] baru (belum pernah dilihat).
  bool add(int id) {
    if (!_ids.add(id)) return false;
    if (_ids.length > _maxSize) _ids.remove(_ids.first);
    return true;
  }

  bool contains(int id) => _ids.contains(id);
}
