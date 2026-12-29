import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:mqtt_client/mqtt_client.dart'
    show MqttClient, MqttConnectionState;

import '../core.dart';
import '../core/phoenix.dart'
    show PhoenixCustomEvent, WebSocketPhoenixTransport;
import '../domain/domains.dart';
import '../impls/mqtt-impls.dart' show QMqttMessage;
import '../impls/sync.dart' show QRealtimeEvent;
import 'adapter.dart';
import 'merge.dart';
import 'mqtt_adapter.dart';
import 'phoenix_adapter.dart';
import 'sync_adapter.dart';

/// Pemilik tunggal mode realtime, set adapter yang aktif, retry config,
/// penggabungan event, status gabungan, dan log. `QiscusSDK` dan
/// `QRealtimeService` hanya berbicara ke kelas ini.
class RealtimeCoordinator {
  RealtimeCoordinator({
    required this.storage,
    required this.dio,
    required this.logger,
    required this.errors,
    required this.loadConfig,
    required void Function(QMessage) onMessage,
    required void Function(QRealtimeEvent) onEvent,
  }) {
    sync = SyncRealtimeAdapter(
      storage: storage,
      dio: dio,
      logger: logger,
      errors: errors,
      interval: _syncInterval,
      onMessage: onMessage,
      onEvent: onEvent,
    );
  }

  final Storage storage;
  final Dio dio;
  final Logger logger;
  final StreamController<QError> errors;
  final Future<void> Function() loadConfig;

  /// Selalu ada.
  late final SyncRealtimeAdapter sync;

  MqttRealtimeAdapter? _mqtt;
  PhoenixRealtimeAdapter? _phoenix;
  final _active = <String>{};
  final _stateSubs = <String, StreamSubscription<QRealtimeState>>{};
  final _merger = RealtimeMerger();
  final _openRooms = <int, QChatRoom>{};

  /// Langganan custom event per room: satu stream keluaran yang tetap hidup
  /// saat transport berganti; sumber MQTT/gateway ditempel dan dilepas.
  final _customSubs = <int, _CustomSub>{};
  final _customDedupe = CustomEventDeduper();
  final _presenceWatches = <String>{};
  final _presenceOnMqtt = <String>{};
  final _customEventCtl =
      StreamController<PhoenixCustomEvent>.broadcast(sync: true);
  Timer? _configReloadTimer;

  PhoenixTransport _transport = const WebSocketPhoenixTransport();
  Random? _random;
  Duration _heartbeat = const Duration(seconds: 30);
  bool _allowInsecureGateway = false;

  /// `userId|token` yang dipakai saat push adapter terakhir dimulai.
  String? _startedIdentity;
  Duration Function() _configReloadDelay =
      () => Duration(milliseconds: Random().nextInt(5000));

  void _log(String m) => logger.log('QRealtime(coordinator) -> $m');

  /// Hanya untuk test. Harus dipanggil sebelum adapter Phoenix dibuat.
  void debugConfigure({
    PhoenixTransport? transport,
    Random? random,
    Duration? heartbeat,
    Duration Function()? configReloadDelay,
    bool? allowInsecureGateway,
  }) {
    if (allowInsecureGateway != null)
      _allowInsecureGateway = allowInsecureGateway;
    if (transport != null) _transport = transport;
    if (random != null) _random = random;
    if (heartbeat != null) _heartbeat = heartbeat;
    if (configReloadDelay != null) _configReloadDelay = configReloadDelay;
  }

  // ---- mode ---------------------------------------------------------------

  /// `mqtt` bila field tidak ada, tidak dikenal, `realtime_url` kosong atau
  /// tidak valid (bukan `wss://`), atau
  /// `enableRealtimeGateway: false`.
  RealtimeMode get mode {
    if (!storage.enableRealtimeGateway) return RealtimeMode.mqtt;
    if (!_gatewayUrlUsable) return RealtimeMode.mqtt;
    return parseRealtimeMode(storage.realtimeTransport);
  }

  /// `realtime_url` yang tidak valid (bukan wss, userinfo/query/fragment)
  /// diperlakukan sama dengan kosong: tidak ada gateway.
  bool get _gatewayUrlUsable =>
      validGatewayUrl(storage.realtimeUrl.trim(),
          allowInsecure: _allowInsecureGateway) !=
      null;

  bool get _mqttAllowed =>
      storage.isRealtimeEnabled &&
      !storage.brokerUrl.contains('realtime-disabled.invalid');

  /// Nama adapter push yang seharusnya aktif menurut config (SPEC §6).
  Set<String> _targetPush() {
    if (!storage.enableRealtimeGateway) {
      return {if (_mqttAllowed) 'mqtt'};
    }
    final raw = storage.realtimeTransport;
    final urlOk = _gatewayUrlUsable;
    // `unknown` / `phoenix` tanpa URL: tidak ada gateway. MQTT hanya bila
    // server tidak mematikannya (`enable_realtime`, SPEC checklist #4).
    if (raw == 'unknown') return {if (_mqttAllowed) 'mqtt'};
    switch (parseRealtimeMode(raw)) {
      case RealtimeMode.phoenix:
        return urlOk ? {'phoenix'} : {if (_mqttAllowed) 'mqtt'};
      case RealtimeMode.both:
        return {if (_mqttAllowed) 'mqtt', if (urlOk) 'phoenix'};
      case RealtimeMode.mqtt:
        return {if (_mqttAllowed) 'mqtt'};
    }
  }

  /// Adapter yang sedang aktif (selalu termasuk `sync`).
  List<String> get activeRealtimeAdapters => ['sync', ..._active];

  MqttRealtimeAdapter? get mqttOrNull =>
      _active.contains('mqtt') ? _mqtt : null;
  PhoenixRealtimeAdapter? get phoenixOrNull =>
      _active.contains('phoenix') ? _phoenix : null;

  /// Untuk getter publik lama `QiscusSDK.mqtt`: membuat [MqttClient] tanpa
  /// menyambungkannya, juga pada mode `phoenix`.
  MqttClient get mqttClient => (_mqtt ??= _newMqtt()).client;

  MqttRealtimeAdapter _newMqtt() => MqttRealtimeAdapter(
      storage: storage, dio: dio, logger: logger, errors: errors);

  PhoenixRealtimeAdapter _newPhoenix() {
    final adapter = PhoenixRealtimeAdapter(
      storage: storage,
      dio: dio,
      logger: logger,
      errors: errors,
      transport: _transport,
      random: _random,
      heartbeat: _heartbeat,
      allowInsecureGateway: _allowInsecureGateway,
    );
    adapter.onResync.listen((_) => sync.syncNow().ignore());
    adapter.onConfigReloadNeeded.listen((_) => scheduleConfigReload());
    adapter.onRoomLeft.listen((id) {
      _openRooms.remove(id);
      // Seperti sdk-js: room hilang = langganan custom event dilupakan.
      _dropCustomSub(id);
    });
    adapter.customEvents.listen(_customEventCtl.add);
    return adapter;
  }

  Iterable<QPushAdapter> get _pushAdapters sync* {
    final m = mqttOrNull;
    if (m != null) yield m;
    final p = phoenixOrNull;
    if (p != null) yield p;
  }

  QPushAdapter _adapterFor(String name) =>
      name == 'mqtt' ? (_mqtt ??= _newMqtt()) : (_phoenix ??= _newPhoenix());

  // ---- stream & status ----------------------------------------------------

  /// Event push gabungan (dedupe aktif bila lebih dari satu sumber).
  Stream<QMqttMessage> get pushEvents => _merger.stream;

  bool get anyPushConnected =>
      _pushAdapters.any((a) => a.state == QRealtimeState.connected);

  Duration _syncInterval() {
    if (storage.token == null) return storage.syncInterval;
    return anyPushConnected
        ? storage.syncIntervalWhenConnected
        : storage.syncInterval;
  }

  QRealtimeState get state {
    final states = _pushAdapters.map((a) => a.state).toList();
    if (states.contains(QRealtimeState.connected)) {
      return QRealtimeState.connected;
    }
    if (states.contains(QRealtimeState.reconnecting)) {
      return QRealtimeState.reconnecting;
    }
    if (states.contains(QRealtimeState.connecting)) {
      return QRealtimeState.connecting;
    }
    return QRealtimeState.stopped;
  }

  /// Status koneksi untuk `onConnected()`/`onDisconnected()`/
  /// `onReconnecting()`. Persis status MQTT bila MQTT aktif; tersambung bila
  /// Phoenix tersambung; selain itu Phoenix yang pernah tersambung dianggap
  /// menyambung ulang.
  MqttConnectionState? get connectionState {
    final phoenix = phoenixOrNull;
    if (phoenix != null && phoenix.state == QRealtimeState.connected) {
      return MqttConnectionState.connected;
    }
    final mqtt = mqttOrNull;
    if (mqtt != null) return mqtt.connectionState;
    return phoenix != null &&
            phoenix.client.running &&
            phoenix.client.hasConnected
        ? MqttConnectionState.disconnecting
        : MqttConnectionState.disconnected;
  }

  // ---- set adapter --------------------------------------------------------

  /// Samakan set adapter dengan config. `true` bila ada yang berubah.
  bool _apply({bool startNew = true}) =>
      _applySet(startNew: startNew).isNotEmpty;

  /// Seperti [_apply]; mengembalikan nama adapter yang baru masuk atau
  /// keluar.
  Set<String> _applySet({bool startNew = true}) {
    if (!storage.isLogin) return {};
    final target = _targetPush();
    final leaving = _active.difference(target);
    final entering = target.difference(_active);
    if (leaving.isEmpty && entering.isEmpty) return {};
    _log('switch adapters ${_active.toList()} -> ${target.toList()}');
    for (final name in leaving) {
      _leave(name);
    }
    for (final name in entering) {
      _enter(name, start: startNew);
    }
    _syncFeatureSubscriptions();
    return {...leaving, ...entering};
  }

  void _enter(String name, {required bool start}) {
    final adapter = _adapterFor(name);
    _active.add(name);
    _merger.attach(name, adapter.events);
    _stateSubs[name] = adapter.stateChanges.listen((_) {});
    if (start) _start(adapter);
  }

  void _leave(String name) {
    final adapter = name == 'mqtt' ? _mqtt : _phoenix;
    _active.remove(name);
    _merger.detach(name);
    _stateSubs.remove(name)?.cancel().ignore();
    adapter?.stop().ignore();
  }

  void _start(QPushAdapter adapter) {
    if (storage.isRealtimeManuallyClosed) return;
    for (final room in _openRooms.values.toList()) {
      adapter.subscribeRoom(room);
    }
    if (adapter is PhoenixRealtimeAdapter) {
      if (mode != RealtimeMode.mqtt) {
        for (final id in _customSubs.keys) {
          adapter.acquireRoom(id, 'event');
        }
      }
      for (final user in _presenceWatches) {
        adapter.watchPresence(user);
      }
    }
    adapter.start();
  }

  /// Dipanggil setelah login (`setUser`).
  void onLogin() {
    // `setUser(B)` tanpa `clearUser()`: socket, room dan watch milik user lama
    // tidak boleh dipakai sesi baru (SPEC L11/D15). Phoenix berhenti bersih
    // lalu dimulai ulang di bawah dengan token user baru.
    final identity = '${storage.userId}|${storage.token}';
    final previous = _startedIdentity;
    _startedIdentity = identity;
    if (previous != null && previous != identity) {
      _log('user or token changed; reopening realtime');
      _openRooms.clear();
      _presenceWatches.clear();
      _presenceOnMqtt.clear();
      _phoenix?.stop().ignore();
    }
    _apply(startNew: false);
    for (final adapter in _pushAdapters.toList()) {
      _start(adapter);
    }
  }

  /// Logout / `clearUser`: hentikan semua, lupakan room, batalkan timer.
  Future<void> onLogout() async {
    _configReloadTimer?.cancel();
    _configReloadTimer = null;
    _startedIdentity = null;
    _openRooms.clear();
    for (final id in _customSubs.keys.toList()) {
      _dropCustomSub(id);
    }
    _presenceWatches.clear();
    _presenceOnMqtt.clear();
    for (final name in _active.toList()) {
      _leave(name);
    }
    _mqtt?.stop().ignore();
    _phoenix?.stop().ignore();
  }

  /// `closeRealtimeConnection()`: adapter push berhenti, sync tetap jalan.
  Future<void> close() async {
    for (final adapter in _pushAdapters.toList()) {
      await adapter.stop();
    }
  }

  /// `openRealtimeConnection()`.
  Future<bool> open() async {
    _apply(startNew: false);
    var ok = true;
    for (final adapter in _pushAdapters.toList()) {
      if (adapter is MqttRealtimeAdapter) {
        for (final room in _openRooms.values.toList()) {
          adapter.subscribeRoom(room);
        }
        try {
          await adapter.connectOnly().timeout(const Duration(seconds: 1));
        } catch (_) {
          ok = false;
        }
      } else {
        _start(adapter);
      }
    }
    return ok;
  }

  /// App kembali ke foreground: sambung ulang adapter push.
  void onAppResumed() {
    if (storage.isRealtimeManuallyClosed) return;
    // Config bisa berubah sejak login (mis. `enable_realtime`): hitung ulang
    // set adapter; yang baru masuk sudah di-start, sisanya disambung ulang.
    final changed = _applySet();
    for (final adapter in _pushAdapters.toList()) {
      if (!changed.contains(adapter.name)) adapter.reconnectNow();
    }
  }

  // ---- config -------------------------------------------------------------

  /// Terapkan config yang baru dibaca: ganti set adapter bila berubah, lalu
  /// sync (mungkin ada event yang jatuh di antara dua transport).
  void applyConfigChange() {
    if (!storage.isLogin) return;
    if (_apply()) sync.syncNow().ignore();
  }

  /// Jeda retry config (SPEC L2), detik; dikali acak 0,5..1,0.
  static const _configRetrySteps = [2, 5, 10, 30, 60];

  Duration _configDelay(int attempt) {
    // Pemicu awal (`transport_changed`): tunggu 0..5 dtk.
    if (attempt == 0) return _configReloadDelay();
    final step =
        _configRetrySteps[min(attempt - 1, _configRetrySteps.length - 1)];
    final factor = 0.5 + (_random ?? _defaultRandom).nextDouble() * 0.5;
    return Duration(milliseconds: (step * 1000 * factor).round());
  }

  final _defaultRandom = Random();

  /// Setelah `transport_changed` (atau 404 pada token) baca ulang config;
  /// bila gagal, coba lagi 2, 5, 10, 30, 60 dtk lalu berhenti sampai pemicu
  /// berikutnya.
  void scheduleConfigReload([int attempt = 0]) {
    if (!storage.isLogin || _configReloadTimer != null) return;
    if (attempt > _configRetrySteps.length) {
      _log('config reload gave up; waiting for the next trigger');
      return;
    }
    final delay = _configDelay(attempt);
    _log('reload config in ${delay.inMilliseconds} ms (attempt $attempt)');
    _configReloadTimer = Timer(delay, () {
      _configReloadTimer = null;
      reloadConfig(attempt).ignore();
    });
  }

  Future<void> reloadConfig([int attempt = 0]) async {
    if (!storage.isLogin) return;
    try {
      await loadConfig();
    } catch (error, stackTrace) {
      _log('cannot reload app config: $error');
      errors.add(QError.context('Cannot reload app config', error, stackTrace));
      scheduleConfigReload(attempt + 1);
      return;
    }
    applyConfigChange();
  }

  // ---- room & typing ------------------------------------------------------

  void subscribeRoom(QChatRoom room) {
    _openRooms[room.id] = room;
    for (final adapter in _pushAdapters) {
      adapter.subscribeRoom(room);
    }
  }

  void unsubscribeRoom(QChatRoom room) {
    _openRooms.remove(room.id);
    for (final adapter in _pushAdapters) {
      adapter.unsubscribeRoom(room.id);
    }
  }

  void updateRoomParticipants(
    int roomId, {
    Iterable<String> added = const [],
    Iterable<String> removed = const [],
  }) {
    for (final adapter in _pushAdapters) {
      adapter.updateRoomParticipants(roomId, added: added, removed: removed);
    }
  }

  Future<void> publishTyping(int roomId, bool? isTyping) async {
    phoenixOrNull?.publishTyping(roomId, isTyping == true);
    await mqttOrNull?.publishTyping(roomId, isTyping);
  }

  // ---- custom event & presence --------------------------------------------

  /// Adapter MQTT untuk custom event dan presence. Dibuat bila perlu selama
  /// mode bukan `phoenix`, seperti perilaku lama.
  MqttRealtimeAdapter? get _featureMqtt =>
      mode == RealtimeMode.phoenix ? null : (_mqtt ??= _newMqtt());

  /// Custom event: `mqtt` persis seperti dulu; `phoenix` lewat `custom_event`
  /// pada channel room; `both` publish di KEDUA transport (README gateway:
  /// event tidak disilangkan antar transport). Pada Phoenix kegagalan hanya
  /// dicatat di log dan tidak dilempar (seperti sdk-js); pada `both` Phoenix
  /// tidak mengantre (MQTT sudah membawa, salinan telat hanya duplikat).
  Future<void> publishCustomEvent(int roomId, Json payload) async {
    final m = mode;
    if (m != RealtimeMode.mqtt) {
      final adapter = phoenixOrNull;
      if (adapter == null) {
        _log('custom event not sent on the gateway: adapter not active');
      } else {
        adapter
            .publishCustomEvent(roomId, payload,
                queue: m == RealtimeMode.phoenix,
                reportUnsupported: m == RealtimeMode.phoenix)
            .ignore();
      }
    }
    if (m != RealtimeMode.phoenix) {
      await _featureMqtt?.publishCustomEvent(roomId, payload);
    }
  }

  /// Satu stream per langganan; MQTT dan gateway menempel sesuai mode dan
  /// dipasang ulang saat mode berubah ([_syncFeatureSubscriptions]) tanpa
  /// memutus stream. Payload gateway `{sender, data}` dibuka menjadi
  /// `data`: itulah map yang dipublish klien Flutter lain lewat MQTT.
  Stream<Json> subscribeCustomEvent(int roomId) async* {
    var sub = _customSubs[roomId];
    if (sub == null) {
      final created = _CustomSub(roomId);
      sub = created;
      _customSubs[roomId] = created;
      created.gateway =
          _customEventCtl.stream.where((e) => e.roomId == roomId).listen((e) {
        final data = e.payload['data'];
        if (data is Map) {
          _deliverCustom(created, 'phoenix', data.cast<String, Object?>());
        }
      });
    }
    _syncCustomSub(sub);
    yield* sub.controller.stream;
  }

  void _deliverCustom(_CustomSub sub, String source, Json event) {
    // MQTT dari sdk lain membungkus {sender, data}; dari Flutter polos.
    final Object? key =
        (event.containsKey('data') && event.containsKey('sender'))
            ? event['data']
            : event;
    if (_customDedupe.isCrossTransportCopy(sub.roomId, key, source)) return;
    if (!sub.controller.isClosed) sub.controller.add(event);
  }

  void _syncCustomSub(_CustomSub sub) {
    final m = mode;
    if (m == RealtimeMode.phoenix) {
      sub.mqtt?.cancel().ignore();
      sub.mqtt = null;
    } else if (sub.mqtt == null) {
      sub.mqtt = _featureMqtt?.subscribeCustomEvent(sub.roomId).listen(
          (d) => _deliverCustom(sub, 'mqtt', d),
          onError: sub.controller.addError);
    }
    final adapter = phoenixOrNull;
    if (adapter != null) {
      if (m == RealtimeMode.mqtt) {
        adapter.releaseRoom(sub.roomId, 'event');
      } else {
        adapter.acquireRoom(sub.roomId, 'event');
      }
    }
  }

  void _dropCustomSub(int roomId) {
    final sub = _customSubs.remove(roomId);
    if (sub == null) return;
    sub.gateway?.cancel().ignore();
    sub.mqtt?.cancel().ignore();
    sub.controller.close().ignore();
  }

  /// Setelah set adapter berubah: tempelkan lagi langganan custom event dan
  /// presence ke transport yang baru.
  void _syncFeatureSubscriptions() {
    for (final sub in _customSubs.values.toList()) {
      _syncCustomSub(sub);
    }
    if (mode == RealtimeMode.phoenix) {
      _presenceOnMqtt.clear();
    } else {
      final m = _featureMqtt;
      for (final user in _presenceWatches.difference(_presenceOnMqtt)) {
        m?.subscribeUserOnlinePresence(user);
        _presenceOnMqtt.add(user);
      }
    }
  }

  void unsubscribeCustomEvent(int roomId) {
    _dropCustomSub(roomId);
    _featureMqtt?.unsubscribeCustomEvent(roomId);
    phoenixOrNull?.releaseRoom(roomId, 'event');
  }

  /// Presence: gateway menurunkannya dari `user:me`, jadi klien tidak
  /// mem-publish apa pun di Phoenix. Pada `both` hanya MQTT yang dipublish
  /// (klien ini sudah terlihat online di gateway lewat `user:me`).
  Future<void> publishOnlinePresence(bool isOnline) async {
    if (mode == RealtimeMode.phoenix) return;
    await _featureMqtt?.publishOnlinePresence(isOnline);
  }

  /// `phoenix`: watcher `presence:<userId>`, hasil dipetakan ke topic
  /// `u/<userId>/s` sehingga `onUserOnlinePresence` tidak berubah. `both`:
  /// kedua sumber (dedupe oleh merger). `mqtt`: seperti dulu. Langganan
  /// diputar ulang ke transport baru saat mode berubah.
  void subscribeUserOnlinePresence(String userId) {
    _presenceWatches.add(userId);
    phoenixOrNull?.watchPresence(userId);
    final m = _featureMqtt;
    if (m != null) {
      m.subscribeUserOnlinePresence(userId);
      _presenceOnMqtt.add(userId);
    }
  }

  void unsubscribeUserOnlinePresence(String userId) {
    _presenceWatches.remove(userId);
    _presenceOnMqtt.remove(userId);
    phoenixOrNull?.unwatchPresence(userId);
    _featureMqtt?.unsubscribeUserOnlinePresence(userId);
  }
}

class _CustomSub {
  _CustomSub(this.roomId);

  final int roomId;
  final controller = StreamController<Json>.broadcast();
  StreamSubscription<PhoenixCustomEvent>? gateway;
  StreamSubscription<Json>? mqtt;
}
