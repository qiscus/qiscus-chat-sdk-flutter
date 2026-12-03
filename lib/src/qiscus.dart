library qiscus_chat_sdk;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:fpdart/fpdart.dart';
import 'package:mqtt_client/mqtt_client.dart';

import 'app_config/app_config.dart';
import 'app_lifecycle.dart';
import 'core.dart';
import 'core/phoenix.dart';
import 'domain/commons.dart';
import 'domain/message/message-model.dart';
import 'domain/qiscus.dart';
import 'domain/room/room-model.dart';
import 'domain/user/user-model.dart';
import 'impls/message/delete-messages-impl.dart';
import 'impls/message/get-message-impl.dart';
import 'impls/message/send-message-impl.dart';
import 'impls/message/update-message-impl.dart';
import 'impls/message/update-message-status-impl.dart';
import 'impls/mqtt-impls.dart';
import 'impls/room-topic-subscriptions.dart';
import 'impls/room/add-participants.dart';
import 'impls/room/chat-user-impl.dart';
import 'impls/room/clear-messages-impl.dart';
import 'impls/room/create-channel-impl.dart';
import 'impls/room/create-group-chat-impl.dart';
import 'impls/room/get-all-chat-rooms-impl.dart';
import 'impls/room/get-channel-impl.dart';
import 'impls/room/get-chat-rooms-impl.dart';
import 'impls/room/get-file-list-impl.dart';
import 'impls/room/get-participants-impl.dart';
import 'impls/room/get-room-with-messages-impl.dart';
import 'impls/room/get-total-unread-count-impl.dart';
import 'impls/room/publish-custom-event-impl.dart';
import 'impls/room/remove-participant-impl.dart';
import 'impls/room/update-chat-room-impl.dart';
import 'impls/sync.dart';
import 'impls/user/block-user-impl.dart';
import 'impls/user/get-blocked-users-impl.dart';
import 'impls/user/get-nonce-impl.dart';
import 'impls/user/get-user-data-impl.dart';
import 'impls/user/get-users-impl.dart';
import 'impls/user/publish-online-presence-impl.dart';
import 'impls/user/publish-user-typing-impl.dart';
import 'impls/user/register-device-token-impl.dart';
import 'impls/user/set-user-impl.dart';
import 'impls/user/unblock-user-impl.dart';
import 'impls/user/update-user-impl.dart';
import 'realtime.dart';
import 'utils.dart';

class QiscusSDK with QRealtimeService implements IQiscusSDK {
  static final instance = QiscusSDK();
  var _storage = Storage();
  Tuple2<MqttClient, Storage> get _deps => Tuple2(_mqtt, _storage);
  late final Logger _logger = Logger(_storage);
  late final Dio _dio = getDio.run(Tuple2(_storage, _logger));
  late final MqttClient _mqtt = _createMqtt();
  late final MqttConnectionTracker _mqttTracker = MqttConnectionTracker(_mqtt);

  // ---- transport Phoenix (qismo-realtime), opt-in lewat `/sdk/config` ------
  //
  // Selama `realtime_transport` kosong/`mqtt` (default) tidak ada satu pun
  // baris di bagian ini yang berjalan: klien Phoenix tidak pernah dibuat,
  // tidak ada request token, dan jalur MQTT tidak berubah.

  PhoenixRealtimeClient? _phoenixClient;
  PhoenixTransport _phoenixTransport = const WebSocketPhoenixTransport();
  Random? _phoenixRandom;
  Duration _phoenixHeartbeat = const Duration(seconds: 30);
  Duration Function() _configReloadDelay =
      () => Duration(milliseconds: Random().nextInt(5000));
  Timer? _configReloadTimer;

  /// Room yang sedang dibuka aplikasi (`subscribeChatRoom`). Dipakai untuk
  /// memasang ulang subscription saat transport berpindah.
  final _openRooms = <int, QChatRoom>{};
  final _unsupportedWarned = <String>{};

  /// Hanya untuk test: ganti transport WebSocket Phoenix dan waktu tunggu.
  /// Harus dipanggil sebelum klien Phoenix pertama dibuat.
  void debugConfigureRealtime({
    PhoenixTransport? transport,
    Random? random,
    Duration? heartbeat,
    Duration Function()? configReloadDelay,
  }) {
    if (transport != null) _phoenixTransport = transport;
    if (random != null) _phoenixRandom = random;
    if (heartbeat != null) _phoenixHeartbeat = heartbeat;
    if (configReloadDelay != null) _configReloadDelay = configReloadDelay;
  }

  /// Transport realtime yang sedang dipakai, hasil `/sdk/config`. `mqtt`
  /// bila field tidak ada, tidak dikenal, `realtime_url` kosong, atau
  /// `enableRealtimeGateway: false` pada [setupWithCustomServer].
  RealtimeMode get realtimeMode {
    if (!_storage.enableRealtimeGateway) return RealtimeMode.mqtt;
    if (_storage.realtimeUrl.isEmpty) return RealtimeMode.mqtt;
    return parseRealtimeMode(_storage.realtimeTransport);
  }

  RealtimeMode get _realtimeMode => realtimeMode;

  PhoenixRealtimeClient get _phoenix => _phoenixClient ??= _createPhoenix();

  PhoenixRealtimeClient _createPhoenix() {
    final client = PhoenixRealtimeClient(
      url: () => _storage.realtimeUrl,
      fetchSocketToken: () => _fetchRealtimeToken('realtime_token'),
      fetchRoomToken: (roomId) =>
          _fetchRealtimeToken('realtime_room_token', roomId: roomId),
      transport: _phoenixTransport,
      random: _phoenixRandom,
      heartbeatInterval: _phoenixHeartbeat,
      log: _logger.log,
    );
    client.updates.listen(phoenixUpdates$.add);
    client.onResync.listen((_) => _syncAfterGatewayResync());
    client.onTransportChanged.listen((_) => _scheduleRealtimeConfigReload());
    client.onTokenNotFound.listen((_) => _scheduleRealtimeConfigReload());
    client.onRoomLeft.listen(_openRooms.remove);
    isPhoenixActive = () => client.running;
    isPhoenixConnected = () => client.connected;
    return client;
  }

  /// Token socket/room dari sdk-api. Gagal (mis. 403 setelah token user
  /// direset) dilempar sebagai [PhoenixTokenException]; klien Phoenix lalu
  /// mundur dengan backoff, tidak pernah crash.
  Future<String?> _fetchRealtimeToken(String path, {int? roomId}) async {
    try {
      final response = await _dio.get<Object?>(
        path,
        queryParameters: roomId == null ? null : {'room_id': roomId},
      );
      final data = response.data;
      final results = data is Map ? data['results'] : null;
      final token = results is Map ? results['token'] : null;
      return token is String ? token : null;
    } on DioException catch (error) {
      throw PhoenixTokenException(
        error.message ?? 'request failed',
        statusCode: error.response?.statusCode,
      );
    }
  }

  void _warnUnsupported(String feature) {
    if (!_unsupportedWarned.add(feature)) return;
    _logger.log('QRealtime(phoenix) -> $feature is not supported by the '
        'realtime gateway; ignored');
  }

  /// Gateway tidak pernah memutar ulang event: setelah join dan setelah
  /// `resync` ambil pesan yang terlewat lewat REST. Pesan yang sudah diterima
  /// dibuang oleh dedupe id.
  void _syncAfterGatewayResync() {
    if (!_storage.isLogin) return;
    synchronize();
    if (_storage.isSyncEventEnabled) synchronizeEvent();
  }

  /// Setelah `transport_changed` (atau 404 pada token) tunggu 0..5 dtk supaya
  /// semua klien tidak menembak API bersamaan, lalu baca ulang config.
  void _scheduleRealtimeConfigReload([int attempt = 0]) {
    if (!_storage.isLogin || _configReloadTimer != null) return;
    final delay = attempt == 0 ? _configReloadDelay() : Duration(seconds: 5 * attempt);
    _configReloadTimer = Timer(delay, () {
      _configReloadTimer = null;
      _reloadRealtimeConfig(attempt).ignore();
    });
  }

  Future<void> _reloadRealtimeConfig(int attempt) async {
    if (!_storage.isLogin) return;
    final previous = _realtimeMode;
    try {
      await _loadAppConfig();
    } catch (error, stackTrace) {
      realtimeErrors$.add(
        QError('Cannot reload app config: $error', stackTrace),
      );
      if (attempt < 3) _scheduleRealtimeConfigReload(attempt + 1);
      return;
    }
    if (!_storage.isLogin) return;
    _switchRealtime(previous, _realtimeMode);
  }

  Future<void> _loadAppConfig() {
    return appConfigUseCase
        .run(_dio)
        .map((s) => s.run(_storage))
        .map((it) => _storage = it.second)
        .runOrThrow();
  }

  /// Pindah transport saat berjalan (`mqtt` <-> `both` <-> `phoenix`).
  void _switchRealtime(RealtimeMode previous, RealtimeMode next) {
    if (previous == next || !_storage.isLogin) return;
    _logger.log('QRealtime -> switch transport $previous -> $next');
    final closed = _storage.isRealtimeManuallyClosed;

    if (next == RealtimeMode.mqtt) {
      _phoenixClient?.stop();
      if (previous == RealtimeMode.phoenix && !closed) _reopenMqtt().ignore();
      // Ada jeda tanpa penerima aktif: minta sync.
      _syncAfterGatewayResync();
      return;
    }

    if (!closed) {
      _phoenix.start();
      for (final roomId in _openRooms.keys) {
        _phoenix.joinRoom(roomId);
      }
    }
    if (next == RealtimeMode.both && previous == RealtimeMode.phoenix) {
      if (!closed) _reopenMqtt().ignore();
    } else if (next == RealtimeMode.phoenix) {
      // MQTT dilepas; Phoenix menerima semuanya.
      _roomTopicSubs.clear();
      _mqtt.disconnect();
    }
  }

  /// Sambung ulang MQTT (setelah mode `phoenix`) beserta topic user dan room
  /// yang sedang dibuka.
  Future<void> _reopenMqtt() async {
    _roomTopicSubs.clear();
    await _connectMqtt();
    for (final room in _openRooms.values.toList()) {
      final participants = room.participants.map((it) => it.id).toSet();
      await _doOnConnected(() {
        _roomTopicSubs.add(room.id, room.uniqueId, participants);
      });
    }
  }

  MqttClient _createMqtt() {
    final mqtt = getMqttClient(_storage);
    observeMqttSubscribeErrors(mqtt, realtimeErrors$.add);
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

  Dio get dio => _dio;
  MqttClient get mqtt => _mqtt;
  String? get appId => _storage.appId;
  QAccount? get currentUser => _storage.currentUser;
  bool get isLogin => currentUser != null;
  String? get token => _storage.token;
  Storage get storage => _storage;
  static final _thumbnailURL = RegExp(
    r'^https?://\S+(/upload/)\S+(\.\w+)$',
    caseSensitive: false,
  );

  late final StreamController<QMessage> _messageReceivedSubs$ =
      StreamController();

  late final Stream<QMessage> _messageReceived$ = getMessageReceivedStream(
    markAsDelivered: markAsDelivered,
    messageReceivedSubs$: _messageReceivedSubs$,
    triggerHook: _triggerHook,
  );
  late final Stream<QMessage> _messageRead$ = getMessageReadStream();
  late final Stream<QMessage> _messageDelivered$ = getMessageDeliveredStream();
  late final Stream<QMessage> _messageDeleted$ = getMessageDeletedStream();
  late final Stream<QMessage> _messageUpdated$ = getMessageUpdatedStream();
  late final Stream<QUserTyping> _userTyping$ = getUserTypingStream();
  late final Stream<QUserPresence> _userPresence$ = getUserPresenceStream();
  late final Stream<int> _roomCleared$ = getRoomClearedStream();

  Stream<MqttConnectionState?> _connection$() async* {
    yield* Stream.periodic(
      const Duration(milliseconds: 300),
      (_) => _realtimeConnectionState(),
    ).distinct();
  }

  /// Status koneksi untuk `onConnected()`/`onDisconnected()`/
  /// `onReconnecting()`. Pada mode `mqtt` persis status MQTT; pada `both`
  /// tersambung bila salah satu tersambung; pada `phoenix` mengikuti socket
  /// Phoenix.
  MqttConnectionState? _realtimeConnectionState() {
    final mode = _realtimeMode;
    if (mode == RealtimeMode.mqtt) return _mqtt.connectionStatus?.state;
    final phoenix = _phoenixClient;
    if (phoenix != null && phoenix.connected) {
      return MqttConnectionState.connected;
    }
    if (mode == RealtimeMode.both) return _mqtt.connectionStatus?.state;
    return phoenix != null && phoenix.running && phoenix.hasConnected
        ? MqttConnectionState.disconnecting
        : MqttConnectionState.disconnected;
  }

  Stream<void> get _mqttDisconnected =>
      _connection$().where((it) => it == MqttConnectionState.disconnected);

  Stream<void> get _mqttConnected =>
      _connection$().where((it) => it == MqttConnectionState.connected);

  Stream<void> get _mqttReconnecting =>
      _connection$().where((it) => it == MqttConnectionState.disconnecting);

  void addHttpInterceptors(
    RequestOptions Function(RequestOptions, RequestInterceptorHandler)
        onRequest,
  ) {
    _dio.interceptors.add(InterceptorsWrapper(onRequest: onRequest));
  }

  Future<List<QParticipant>> addParticipants({
    required int roomId,
    required List<String> userIds,
  }) async {
    var t2 = addParticipantsImpl(roomId, userIds).run(_dio);

    return t2
        .map((it) => it.toList())
        .tap((it) =>
            _updateRoomParticipants(roomId, added: it.map((p) => p.id)))
        .runOrThrow();
  }

  Future<QUser> blockUser({required String userId}) async {
    var t2 = blockUserImpl(userId).run(_dio);

    return t2.runOrThrow();
  }

  Future<QChatRoom> chatUser({
    required String userId,
    Json? extras,
  }) async {
    var t2 = chatUserImpl(userId, extras).run(_dio);

    return t2.runOrThrow();
  }

  Future<void> clearMessagesByChatRoomId({
    required List<String> roomUniqueIds,
  }) async {
    var t2 = clearMessagesImpl(roomUniqueIds).run(_dio);

    await t2.runOrThrow();
  }

  Future<void> clearUser() async {
    _appResume.detach();
    _roomTopicSubs.clear();
    _storage.clear();
    _configReloadTimer?.cancel();
    _configReloadTimer = null;
    _phoenixClient?.stop();
    _openRooms.clear();
    _mqtt.disconnect();
  }

  Future<QChatRoom> createChannel({
    required String uniqueId,
    String? name,
    String? avatarUrl,
    Json? extras,
  }) async {
    var t2 = createChannelImpl(
      uniqueId,
      name: name,
      avatarUrl: avatarUrl,
      extras: extras,
    ).run(_dio);

    return t2.runOrThrow();
  }

  Future<QChatRoom> createGroupChat({
    required String name,
    required List<String> userIds,
    String? avatarUrl,
    Json? extras,
  }) async {
    var t2 = createGroupChatImpl(
      name,
      userIds,
      avatarUrl: avatarUrl,
      extras: extras,
    ).run(_dio);

    return t2.runOrThrow();
  }

  Future<List<QMessage>> deleteMessages({
    required List<String> messageUniqueIds,
  }) async {
    var t2 = deleteMessagesImpl(messageUniqueIds).run(_dio);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  void enableDebugMode({
    required bool enable,
    QLogLevel level = QLogLevel.log,
  }) {
    _storage.debugEnabled = enable;
    _storage.logLevel = level;
  }

  Future<List<QChatRoom>> getAllChatRooms({
    bool? showParticipant,
    bool? showRemoved,
    bool? showEmpty,
    int? limit,
    int? page,
  }) async {
    var t2 = getAllChatRoomsImpl(
      showParticipant: showParticipant,
      showRemoved: showRemoved,
      showEmpty: showEmpty,
      limit: limit,
      page: page,
    ).run(_dio);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  Future<List<QUser>> getBlockedUsers({
    int? page,
    int? limit,
  }) async {
    var t2 = getBlockedUsersImpl(page: page, limit: limit).run(_dio);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  Future<QChatRoom> getChannel({
    required String uniqueId,
    String? name,
  }) async {
    var t2 = getChannelImpl(uniqueId).run(_dio);

    return t2.runOrThrow();
  }

  Future<List<QChatRoom>> getChatRooms({
    List<int>? roomIds,
    List<String>? uniqueIds,
    int? page,
    bool? showRemoved,
    bool? showParticipants,
  }) async {
    var t2 = getChatRoomsImpl(
      roomIds: roomIds,
      uniqueIds: uniqueIds,
      page: page,
      showRemoved: showRemoved,
      showParticipants: showParticipants,
    ).run(_dio);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  Future<QChatRoomWithMessages> getChatRoomWithMessages({
    required int roomId,
  }) async {
    var t2 = getRoomWithMessagesImpl(roomId).map((v) {
      return v.map((v) => QChatRoomWithMessages(v.first, v.second.toList()));
    }).run(_dio);
    t2 = t2.tap((data) => _storeMessages(data.messages));

    // Jangan geser cursor sync di sini: cursor itu global untuk semua room.
    // Membuka room B yang berisi pesan lebih baru dulu membuat sync melewatkan
    // pesan room lain yang belum diterima lewat realtime.
    return t2.runOrThrow();
  }

  Future<String> getJWTNonce() async {
    return getNonceImpl().run(_dio).runOrThrow();
  }

  Future<List<QMessage>> getNextMessagesById({
    required int roomId,
    required int messageId,
    int? limit,
  }) async {
    var t2 = getNextMessagesImpl(roomId, messageId, limit: limit).run(_dio);
    t2 = t2.map((it) => it.toList()).tap(_storeMessages);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  Future<List<QParticipant>> getParticipants({
    required String roomUniqueId,
    int? page,
    int? limit,
    String? sorting,
  }) async {
    var t2 = getParticipantsImpl(
      roomUniqueId,
      page: page,
      limit: limit,
      sorting: sorting,
    ).run(_dio);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  Future<List<QMessage>> getPreviousMessagesById({
    required int roomId,
    required int messageId,
    int? limit,
  }) async {
    var t2 = getPreviousMessagesImpl(roomId, messageId, limit: limit).run(_dio);
    t2 = t2.map((it) => it.toList()).tap(_storeMessages);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  String getBlurryThumbnailURL(String url) {
    var result = url.replaceAllMapped(
      _thumbnailURL,
      (match) => match.input //
          .replaceAll(
            match.group(1)!,
            r'/upload/w_320,h_320,c_limit,e_blur:30/',
          )
          .replaceAll(
            match.group(2)!,
            r'.png',
          ),
    );
    return result;
  }

  String getThumbnailURL(String url) {
    var result = url.replaceAllMapped(
      _thumbnailURL,
      (match) => match.input //
          .replaceAll(
            match.group(1)!,
            r'/upload/w_320,h_320,c_limit/',
          )
          .replaceAll(
            match.group(2)!,
            r'.png',
          ),
    );
    return result;
  }

  Future<int> getTotalUnreadCount() async {
    var t2 = getTotalUnreadImpl().run(_dio);

    return t2.runOrThrow();
  }

  Future<QAccount> getUserData() async {
    var t2 = getUserDataImpl().run(_dio);
    return t2.map((s) {
      var res = s.run(_storage);
      _storage = res.second;
      return res.first;
    }).runOrThrow();
  }

  Future<List<QUser>> getUsers({
    @deprecated String? searchUsername,
    int? page,
    int? limit,
  }) async {
    var t2 = getUsersImpl(
      query: searchUsername,
      page: page,
      limit: limit,
    ).run(_dio);

    return t2.map((it) => it.toList()).runOrThrow();
  }

  bool hasSetupUser() {
    return currentUser != null;
  }

  void Function() intercept({
    required QInterceptor interceptor,
    required Future<QMessage> Function(QMessage) callback,
  }) {
    return _interceptHook(interceptor, callback);
  }

  Future<void> markAsDelivered({
    required int roomId,
    required int messageId,
  }) async {
    var t2 = updateMessageStatusImpl(
      roomId,
      messageId,
      QMessageStatus.delivered,
    ).run(_dio);

    await t2.runOrThrow();
  }

  Future<void> markAsRead({
    required int roomId,
    required int messageId,
  }) async {
    var t2 = updateMessageStatusImpl(
      roomId,
      messageId,
      QMessageStatus.read,
    ).run(_dio);

    await t2.runOrThrow();
  }

  Stream<int> onChatRoomCleared() {
    return _roomCleared$;
  }

  Stream<void> onConnected() {
    return _mqttConnected;
  }

  Stream<void> onDisconnected() {
    return _mqttDisconnected;
  }

  /// Kegagalan pada lapisan realtime yang sebelumnya ditelan diam-diam:
  /// sinkronisasi REST yang gagal, dan aksi realtime yang di-skip karena
  /// koneksi ke realtime server tidak kunjung siap.
  ///
  /// Stream ini bersifat diagnostik - SDK tetap mencoba pulih sendiri. Aksi
  /// yang wajar dari sisi aplikasi: catat ke logging, dan bila error terus
  /// berulang, panggil [synchronize] secara manual atau tampilkan indikator
  /// koneksi ke user.
  ///
  /// ```dart
  /// qiscus.onRealtimeError().listen((e) => logger.warn(e.message));
  /// ```
  Stream<QError> onRealtimeError() {
    return realtimeErrors$.stream;
  }

  Stream<QMessage> onMessageDeleted() {
    return _messageDeleted$;
  }

  Stream<QMessage> onMessageDelivered() {
    return _messageDelivered$;
  }

  Stream<QMessage> onMessageRead() {
    return _messageRead$;
  }

  /// Pesan baru untuk user yang sedang login.
  ///
  /// Urutan event TIDAK dijamin sama dengan urutan kirim per room. Pesan bisa
  /// datang lewat realtime dan lewat sinkronisasi berkala yang saling menyalip.
  /// SDK menjamin satu id hanya dikirim sekali, dan pesan dari satu batch sync
  /// dikirim terlama dulu (berdasarkan `timestamp`). Untuk tampilan, urutkan
  /// sendiri berdasarkan `QMessage.timestamp`.
  Stream<QMessage> onMessageReceived() {
    return _messageReceived$;
  }

  Stream<QMessage> onMessageUpdated() {
    return _messageUpdated$;
  }

  Stream<void> onReconnecting() {
    return _mqttReconnecting;
  }

  Stream<QUserPresence> onUserOnlinePresence() {
    return _userPresence$;
  }

  Stream<QUserTyping> onUserTyping() {
    return _userTyping$;
  }

  Future<void> publishCustomEvent({
    required int roomId,
    required Json payload,
  }) async {
    if (_realtimeMode == RealtimeMode.phoenix) {
      return _warnUnsupported('custom events');
    }
    await _doOnConnected(() {
      publishCustomEventImpl(roomId, payload).run(_mqtt).runOrThrow();
    });
  }

  Future<void> publishOnlinePresence({
    required bool isOnline,
  }) async {
    if (_realtimeMode == RealtimeMode.phoenix) {
      return _warnUnsupported('presence');
    }
    await _doOnConnected(() {
      publishOnlinePresenceImpl(isOnline).run(_deps).runOrThrow();
    });
  }

  Future<void> publishTyping({
    required int roomId,
    bool? isTyping = true,
  }) async {
    final mode = _realtimeMode;
    if (mode != RealtimeMode.mqtt) {
      // Typing lewat room channel Phoenix; pada `both` juga lewat MQTT supaya
      // klien lama yang hanya MQTT tetap melihatnya.
      _phoenixClient?.publishTyping(roomId, isTyping == true);
      if (mode == RealtimeMode.phoenix) return;
    }
    await _doOnConnected(() {
      publishUserTypingImpl(roomId: roomId, isTyping: isTyping)
          .run(_deps)
          .runOrThrow();
    });
  }

  Future<bool> registerDeviceToken({
    required String token,
    bool? isDevelopment,
  }) async {
    return registerDeviceTokenImpl(token, isDevelopment).run(_dio).runOrThrow();
  }

  Future<bool> removeDeviceToken({
    required String token,
    bool? isDevelopment,
  }) {
    return unregisterDeviceTokenImpl(token, isDevelopment)
        .run(_dio)
        .runOrThrow();
  }

  Future<List<String>> removeParticipants({
    required int roomId,
    required List<String> userIds,
  }) async {
    return removeParticipantImpl(roomId: roomId, userIds: userIds)
        .run(_dio)
        .map((it) => it.toList())
        .tap((it) => _updateRoomParticipants(roomId, removed: it))
        .runOrThrow();
  }

  StreamTransformer<QUploadProgress<String>, QUploadProgress<QMessage>>
      _sendFileMessageTransformer$(File file, QMessage message) {
    return StreamTransformer.fromHandlers(handleData: (item, sink) async {
      if (item.data != null) {
        message.payload ??= <String, dynamic>{};
        message.payload!['url'] = item.data;
        message.payload!['size'] = file.lengthSync();
        message.text = '[file] ${item.data} [/file]';

        var m = await sendMessage(message: message);
        sink.add(QUploadProgress(progress: 100, data: m));
      } else {
        sink.add(QUploadProgress(progress: item.progress));
      }
    });
  }

  Stream<QUploadProgress<QMessage>> sendFileMessage({
    required QMessage message,
    required File file,
  }) {
    var stream = upload(file);
    var resp = stream.transform(_sendFileMessageTransformer$(file, message));
    return resp;
  }

  Future<QMessage> sendMessage({
    required QMessage message,
  }) async {
    var t2 = tryCatch(
      () => _triggerHook(QInterceptor.messageBeforeSent, message),
    );
    var t3 = t2.flatMap((message) => sendMessageImpl(message).run(_dio));
    return t3
        .map((state) {
          var res = state.run(_storage.messages);
          _storage.messages = res.second.toSet();
          return res.first;
        })
        // Bukan menggeser cursor sync (itu melewatkan pesan room lain yang
        // belum tersinkron); cukup tandai supaya sync tidak mengirimnya ulang.
        .tap((m) => registerSentMessageId(m.id))
        .runOrThrow();
  }

  void setCustomHeader(Map<String, String> headers) {
    _storage.customHeaders = headers;
  }

  /// Set [period] (in milliseconds) in which sync and sync_event run while the
  /// realtime connection is DOWN.
  ///
  /// While the realtime connection reports itself as connected the SDK uses
  /// [setSyncIntervalWhenConnected] instead, so lowering this value alone has
  /// no effect on a connection that is up but not delivering.
  void setSyncInterval(double period) {
    _storage.syncInterval = period.ceil().milliseconds;
  }

  /// Set [period] (in milliseconds) in which sync and sync_event run while the
  /// realtime connection reports itself as connected. Defaults to 30s.
  ///
  /// Lower this if you want a tighter safety net against a connection that is
  /// established but silently not delivering; the cost is one extra `/sync`
  /// request per period per user.
  void setSyncIntervalWhenConnected(double period) {
    _storage.syncIntervalWhenConnected = period.ceil().milliseconds;
  }

  // --- Resume dari background
  //
  // Tanpa ini, setelah aplikasi kembali dari background SDK hanya menunggu
  // interval sync berikutnya (bisa 30 detik saat MQTT "terlihat" connected),
  // padahal socket MQTT-nya sering sudah setengah mati. Aplikasi tanpa FCM
  // jadi tidak menerima pesan sampai interval itu lewat atau bahkan tidak
  // sama sekali bila koneksi awal gagal.
  bool _autoSyncOnResume = true;
  late final AppResumeSync _appResume = AppResumeSync(
    onResumed: _syncOnResume,
  );

  /// Whether the SDK catches up automatically when the app returns to the
  /// foreground. See [enableAutoSyncOnResume].
  bool get isAutoSyncOnResumeEnabled => _autoSyncOnResume;

  /// Enable or disable the automatic catch-up when the app returns to the
  /// foreground. Enabled by default.
  ///
  /// While enabled and a user is logged in, the SDK observes the Flutter app
  /// lifecycle and calls [handleAppResumed] on `AppLifecycleState.resumed`.
  /// The observer is only registered when the Flutter binding already exists
  /// (`runApp()` or `WidgetsFlutterBinding.ensureInitialized()` was called
  /// before login); the SDK never initializes the binding itself. It is
  /// removed on [clearUser].
  ///
  /// Disable it if your app drives this from its own lifecycle handling, and
  /// call [handleAppResumed] from there instead.
  void enableAutoSyncOnResume({required bool enable}) {
    _autoSyncOnResume = enable;
    if (enable) {
      _attachAppResume();
    } else {
      _appResume.detach();
    }
  }

  /// Catch up after the app returns to the foreground.
  ///
  /// Runs [synchronize] and [synchronizeEvent] right away from the current
  /// cursors instead of waiting for the next sync interval (each only when
  /// enabled in the app config), and reconnects the realtime connection when
  /// it is not connected, unless realtime is disabled or was closed with
  /// [closeRealtimeConnection].
  ///
  /// Called automatically on resume unless disabled with
  /// [enableAutoSyncOnResume]. Does nothing while no user is logged in, and
  /// calls within 2 seconds of the previous run are ignored.
  void handleAppResumed() {
    _appResume.trigger();
  }

  void _attachAppResume() {
    if (_autoSyncOnResume && _storage.isLogin) _appResume.attach();
  }

  bool _syncOnResume() {
    if (!_storage.isLogin) return false;

    // `synchronize()`/`synchronizeEvent()` bersifat fire-and-forget dan kini
    // melaporkan kegagalannya sendiri ke `onRealtimeError()` (`_runSync`).
    // Zone ini tetap dipasang sebagai pengaman: error tak terduga tidak boleh
    // sampai ke handler error global aplikasi.
    runZonedGuarded(() {
      if (_storage.isSyncEnabled) {
        var lastMessageId =
            _storage.currentUser?.lastMessageId ?? _storage.lastMessageId;
        synchronize(lastMessageId: lastMessageId.toString());
      }
      if (_storage.isSyncEventEnabled) {
        var lastEventId =
            _storage.currentUser?.lastEventId ?? _storage.lastEventId;
        synchronizeEvent(lastEventId: lastEventId.toString());
      }
    }, (error, stackTrace) {
      realtimeErrors$.add(
        QError('Synchronization on resume failed: $error', stackTrace),
      );
    });

    try {
      _reconnectRealtimeOnResume();
    } catch (error, stackTrace) {
      realtimeErrors$.add(
        QError('Realtime reconnect on resume failed: $error', stackTrace),
      );
    }
    return true;
  }

  void _reconnectRealtimeOnResume() {
    final mode = _realtimeMode;
    if (mode != RealtimeMode.mqtt) {
      // Socket Phoenix sering sudah mati setelah background: coba sekarang
      // dengan token baru alih-alih menunggu sisa backoff.
      if (!_storage.isRealtimeManuallyClosed) _phoenix.reconnectNow();
      if (mode == RealtimeMode.phoenix) return;
    }
    if (!_storage.isRealtimeEnabled || _storage.isRealtimeManuallyClosed) {
      return;
    }
    if (_mqttIsConnected) return;

    // Status dilacak SDK sendiri lewat callback publik mqtt_client; lihat
    // [MqttConnectionTracker]. Memanggil `connect()` saat auto reconnect
    // berjalan membuat dua koneksi dengan client id yang sama yang saling
    // menendang.
    _mqttTracker.install();
    if (!_mqttTracker.hasConnected) {
      // Belum pernah connect, connect awal gagal (`faulted`), atau sudah
      // disconnect. mqtt_client hanya auto reconnect setelah koneksi pertama
      // sukses, jadi tanpa ini kondisi ini tidak pernah pulih sendiri.
      if (_mqtt.connectionStatus?.state == MqttConnectionState.connecting) {
        return; // connect awal masih berjalan, punya timeout sendiri
      }
      _connectMqtt().ignore();
    } else if (!_mqttTracker.autoReconnectInProgress) {
      if (_mqtt.autoReconnect) {
        _mqtt.doAutoReconnect();
      } else {
        _connectMqtt().ignore();
      }
    }
  }

  Future<void> setup(String appId) {
    return setupWithCustomServer(appId);
  }

  Future<void> setupWithCustomServer(
    String appId, {
    String baseUrl = defaultBaseUrl,
    String brokerUrl = defaultBrokerUrl,
    String brokerLbUrl = defaultBrokerLbUrl,
    int syncInterval = defaultSyncInterval,
    int syncIntervalWhenConnected = defaultSyncIntervalWhenConnected,

    /// `false` mengabaikan `realtime_transport` dari server dan tetap MQTT.
    bool enableRealtimeGateway = true,
  }) async {
    _storage.appId = appId;
    _storage.enableRealtimeGateway = enableRealtimeGateway;
    _storage.baseUrl = baseUrl;
    _storage.brokerUrl = brokerUrl;
    _storage.brokerLbUrl = brokerLbUrl;
    _storage.syncInterval = syncInterval.milliseconds;
    _storage.syncIntervalWhenConnected = syncIntervalWhenConnected.milliseconds;

    final previousMode = _realtimeMode;
    try {
      await _loadAppConfig();
    } catch (_) {}
    // Setup ulang setelah login bisa mengubah transport.
    if (_storage.isLogin) _switchRealtime(previousMode, _realtimeMode);
  }

  Future<QAccount> setUser({
    required String userId,
    required String userKey,
    String? username,
    String? avatarUrl,
    Json? extras,
  }) async {
    if (userId.isEmpty) {
      throw ArgumentError.value(
        userId,
        'userId',
        'userId should not be empty string',
      );
    }
    if (userKey.isEmpty) {
      throw ArgumentError.value(
        userKey,
        'userKey',
        'userKey should not be empty string',
      );
    }

    return setUserImpl(
      userId: userId,
      userKey: userKey,
      displayName: username,
      avatarUrl: avatarUrl,
      extras: extras,
    )
        .run(_dio)
        .map((state) {
          var data = state.run(_storage);

          _storage = data.second;
          return data.first;
        })
        .tap((_) => _connectMqtt())
        .tap((_) => _attachAppResume())
        .runOrThrow();
  }

  Future<QAccount> setUserWithIdentityToken({required String token}) {
    return setUserWithIdentityTokenImpl(token)
        .run(_dio)
        .map((state) {
          var data = state.run(_storage);
          _storage = data.second;
          return data.first;
        })
        .tap((_) => _connectMqtt())
        .tap((_) => _attachAppResume())
        .runOrThrow();
  }

  Stream<MqttConnectionState> _connectionState() async* {
    const duration = Duration(milliseconds: 100);
    var stream = Stream.periodic(duration, (_) => _mqtt.connectionStatus?.state)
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

  bool get _mqttIsConnected =>
      _mqtt.connectionStatus?.state == MqttConnectionState.connected;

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
    // Semua aksi di sini adalah aksi MQTT; pada mode `phoenix` MQTT tidak
    // disambungkan, jadi jangan menunggunya (dan jangan melapor timeout).
    if (_realtimeMode == RealtimeMode.phoenix) return;
    try {
      await _connected().timeout(_connectedTimeout).then((_) {
        if (_mqttIsConnected) {
          cb();
        }
      }).ignoreAwaited();
    } on TimeoutException catch (error, stackTrace) {
      realtimeErrors$.add(
        QError(
          'Timed out after ${_connectedTimeout.inSeconds}s waiting for the'
          ' realtime connection; the pending realtime action was skipped.'
          ' ($error)',
          stackTrace,
        ),
      );
    } catch (error, stackTrace) {
      realtimeErrors$.add(
        QError('Realtime action failed: $error', stackTrace),
      );
    }
  }

  Future<void> _connectMqtt() async {
    final mode = _realtimeMode;
    if (mode != RealtimeMode.mqtt) {
      // `enable_realtime` bisa false dari server pada mode phoenix; itu hanya
      // berlaku untuk MQTT, bukan untuk gateway.
      if (!_storage.isRealtimeManuallyClosed) _phoenix.start();
      if (mode == RealtimeMode.phoenix) return;
    }
    if (_storage.isRealtimeEnabled) {
      initializeMqttUpdates();
      _mqttTracker.install(); // sebelum connect: callback di-snapshot
      await _mqtt.connect().ignoreAwaited();
    }

    await _doOnConnected(() {
      var token = _storage.token!;
      var r1 = mqttSubscribeTopic(TopicBuilder.messageNew(token));
      var r2 = mqttSubscribeTopic(TopicBuilder.messageUpdated(token));
      var r3 = mqttSubscribeTopic(TopicBuilder.notification(token));
      r1.run(_mqtt).runOrThrow();
      r2.run(_mqtt).runOrThrow();
      r3.run(_mqtt).runOrThrow();
    });
  }

  void subscribeChatRoom(QChatRoom room) async {
    _openRooms[room.id] = room;
    final mode = _realtimeMode;
    if (mode != RealtimeMode.mqtt) {
      _phoenix.joinRoom(room.id);
      if (mode == RealtimeMode.phoenix) return;
    }
    var participants = room.participants.map((it) => it.id).toSet();
    await _doOnConnected(() {
      _roomTopicSubs.add(room.id, room.uniqueId, participants);
    });
  }

  void unsubscribeChatRoom(QChatRoom room) {
    _openRooms.remove(room.id);
    _phoenixClient?.leaveRoom(room.id);
    _doOnConnected(() => _roomTopicSubs.remove(room.id)).ignore();
  }

  /// Subscription topic receipt/typing per room; wildcard dulu, topic per
  /// peserta bila broker menolak wildcard (lihat [RoomTopicSubscriptions]).
  late final _roomTopicSubs = RoomTopicSubscriptions(
    subscribe: (topic) => mqttSubscribeTopic(topic).run(_mqtt).run(),
    unsubscribe: (topic) => mqttUnsubscribeTopic(topic).run(_mqtt).run(),
    currentUserId: () => _storage.currentUser?.id,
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
      ).run(_dio).run();
      return result.match<Set<String>>(
        (_) => <String>{},
        (it) => it.map((p) => p.id).toSet(),
      );
    } catch (_) {
      return {};
    }
  }

  /// Perbarui topic room yang sedang di-subscribe setelah peserta berubah
  /// lewat SDK ini. Perubahan dari pihak lain baru terlihat setelah aplikasi
  /// memanggil [subscribeChatRoom] lagi dengan room terbaru.
  void _updateRoomParticipants(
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

  Stream<Json> subscribeCustomEvent({
    required int roomId,
  }) async* {
    if (_realtimeMode == RealtimeMode.phoenix) {
      _warnUnsupported('custom events');
      return;
    }
    var controller = StreamController<Json>();
    await _doOnConnected(() {
      var topic = TopicBuilder.customEvent(roomId);
      var stream = mqttSubscribeTopic(topic)
          .call(mqttForTopic(topic))
          .run(_mqtt)
          .run()
          .map((data) => jsonDecode(data.payload) as Json);
      controller.addStream(stream);
    });

    yield* controller.stream;
  }

  void unsubscribeCustomEvent({required int roomId}) {
    _doOnConnected(() {
      var topic = TopicBuilder.customEvent(roomId);
      mqttUnsubscribeTopic(topic).run(_mqtt).run();
    }).ignore();
  }

  void subscribeUserOnlinePresence(String userId) {
    if (_realtimeMode == RealtimeMode.phoenix) {
      return _warnUnsupported('presence');
    }
    _doOnConnected(() {
      mqttSubscribeTopic(TopicBuilder.presence(userId)).run(_mqtt).runOrThrow();
    }).ignore();
  }

  void unsubscribeUserOnlinePresence(String userId) {
    _doOnConnected(() {
      mqttUnsubscribeTopic(TopicBuilder.presence(userId)).run(_mqtt).run();
    }).ignore();
  }

  void synchronize({String? lastMessageId}) async {
    // Tanpa argumen, pakai cursor yang sama dengan loop sync. Dulu `null`
    // diteruskan apa adanya sehingga parameter `last_received_comment_id`
    // hilang dari request dan cursor diabaikan.
    var cursor = lastMessageId ??
        (_storage.currentUser?.lastMessageId ?? _storage.lastMessageId)
            .toString();
    await _runSync(() async {
      var r = await synchronizeImpl(cursor).run(_dio).runOrThrow();
      // `setLastMessageId` hanya maju dan ikut memperbarui
      // `currentUser.lastMessageId`, yang dibaca lebih dulu oleh loop sync.
      // Respons kosong (0) atau id lama tidak memundurkan cursor.
      _storage.setLastMessageId(r.first);
      r.second.sortedByTimestamp().forEach(_messageReceivedSubs$.sink.add);
    });
  }

  void synchronizeEvent({String? lastEventId}) async {
    // Tanpa argumen, pakai cursor yang sama dengan loop sync event.
    var cursor = int.tryParse(lastEventId ?? '') ??
        (_storage.currentUser?.lastEventId ?? _storage.lastEventId);
    await _runSync(() async {
      var r = await synchronizeEventImpl(cursor).run(_dio).runOrThrow();
      // Dulu hasilnya dibuang: event tidak pernah sampai ke stream SDK dan
      // cursor tidak maju. Cursor hanya maju, sama seperti loop sync event.
      _storage.setLastEventId(r.first);
      r.second.forEach(syncEventSubs$.add);
    });
  }

  /// Jalankan sync publik tanpa pernah melempar error.
  ///
  /// `synchronize()`/`synchronizeEvent()` bertipe `void ... async`, jadi error
  /// yang lolos menjadi uncaught async error di zone aplikasi. `tryCatch`
  /// (lib/src/core.dart) melempar ulang semua error selain `DioException`,
  /// termasuk `QError` dari `sendApiRequest` - artinya setiap request yang
  /// gagal. Semua kegagalan kini hanya dilaporkan lewat `onRealtimeError()`.
  Future<void> _runSync(Future<void> Function() body) async {
    try {
      await body();
    } catch (error, stackTrace) {
      realtimeErrors$.add(
        error is QError ? error : QError(error.toString(), stackTrace),
      );
    }
  }

  Future<QUser> unblockUser({required String userId}) {
    return unblockUserImpl(userId).run(_dio).runOrThrow();
  }

  Future<QChatRoom> updateChatRoom({
    required int roomId,
    String? name,
    String? avatarUrl,
    Json? extras,
  }) {
    return updateChatRoomImpl(
      roomId: roomId,
      name: name,
      avatarUrl: avatarUrl,
      extras: extras,
    ).run(_dio).map((state) {
      var data = state.run(_storage.rooms);
      _storage.rooms = data.second.toSet();
      return data.first;
    }).runOrThrow();
  }

  Future<QAccount> updateUser({
    String? name,
    String? avatarUrl,
    Json? extras,
  }) {
    return updateUserImpl(name: name, avatarUrl: avatarUrl, extras: extras)
        .run(_dio)
        .map((state) {
      var data = state.run(_storage);
      _storage = data.second;
      return data.first;
    }).runOrThrow();
  }

  Future<QMessage> updateMessage({required QMessage message}) {
    return updateMessageImpl(message).run(_dio).map((state) {
      var data = state.run(_storage.messages);
      _storage.messages = data.second.toSet();
      return data.first;
    }).runOrThrow();
  }

  Stream<QUploadProgress<String>> upload(
    File file, {
    CancelToken? cancelToken,
  }) async* {
    var controller = StreamController<QUploadProgress<String>>();
    var uploadUrl = _storage.uploadUrl;
    var filename = file.path.split('/').last;
    var formData = FormData.fromMap(<String, dynamic>{
      'file': await MultipartFile.fromFile(file.path, filename: filename),
    });

    // ignore: unawaited_futures
    unawaited(_dio
        .post<Json>(
          uploadUrl,
          data: formData,
          onSendProgress: (count, total) {
            var percentage = (count / total) * 100;
            controller.add(QUploadProgress(progress: percentage));
          },
          cancelToken: cancelToken,
        )
        .then((resp) => resp.data)
        .then((json) {
          return (json!['results'] as Map)['file']['url'] as String;
        })
        .then(
          (url) => controller.add(QUploadProgress(progress: 100, data: url)),
        )
        .catchError(
          (Object err, StackTrace trace) => controller.addError(err, trace),
        ));

    yield* controller.stream;
  }

  Future<List<QMessage>> getFileList({
    List<int>? roomIds,
    String? fileType,
    List<String>? includeExtensions,
    List<String>? excludeExtensions,
    String? userId,
    int? page,
    int? limit,
  }) async {
    return getFileListImpl(
      roomIds: roomIds,
      fileType: fileType,
      includeExtensions: includeExtensions,
      excludeExtensions: excludeExtensions,
      userId: userId,
      page: page,
      limit: limit,
    ).run(_dio).map((it) => it.toList()).runOrThrow();
  }

  /// Manually close realtime connection to server.
  /// Returning [bool] wheter the operation is successful or not.
  Future<bool> closeRealtimeConnection() async {
    if (!isLogin) return false;

    try {
      storage.isRealtimeManuallyClosed = true;
      _phoenixClient?.stop();
      if (_realtimeMode != RealtimeMode.phoenix) _mqtt.disconnect();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Manually open realtime connection to server.
  /// Returning [bool] wheter the operation is successful or not.
  Future<bool> openRealtimeConnection() async {
    if (!isLogin && !storage.isRealtimeEnabled) return false;

    try {
      storage.isRealtimeManuallyClosed = false;
      final mode = _realtimeMode;
      if (mode != RealtimeMode.mqtt) {
        _phoenix.start();
        if (mode == RealtimeMode.phoenix) return true;
      }
      initializeMqttUpdates();
      await _mqtt.connect().timeout(const Duration(seconds: 1));
      return true;
    } catch (_) {
      return false;
    }
  }

  String _generateUniqueId() =>
      'flutter-${DateTime.now().millisecondsSinceEpoch}';

  QMessage generateMessage({
    required int chatRoomId,
    required String text,
    Json? extras,
  }) {
    var id = Random.secure().nextInt(10000);
    return QMessage(
      // Provided by user
      chatRoomId: chatRoomId,
      text: text,
      extras: extras,
      timestamp: DateTime.now(),
      uniqueId: _generateUniqueId(),
      //
      id: id,
      payload: null,
      previousMessageId: 0,
      sender: currentUser!,
      status: QMessageStatus.sending,
      type: QMessageType.text,
    );
  }

  QMessage generateCustomMessage({
    required int chatRoomId,
    required String text,
    required String type,
    Json? extras,
    required Json payload,
  }) {
    var message = generateMessage(
      chatRoomId: chatRoomId,
      text: text,
      extras: extras,
    );
    message.type = QMessageType.custom;
    message.payload = {
      'type': type,
      'content': payload,
    };

    return message;
  }

  QMessage generateFileAttachmentMessage({
    required int chatRoomId,
    required String caption,
    required String url,
    String? filename,
    String text = 'File attachment',
    int? size,
    Json? extras,
  }) {
    var message = generateMessage(
      chatRoomId: chatRoomId,
      text: text,
      extras: extras,
    );
    message.type = QMessageType.attachment;
    message.payload = {
      'url': url,
      'file_name': filename,
      'size': size,
      'caption': caption,
    };

    return message;
  }

  QMessage generateReplyMessage({
    required int chatRoomId,
    required String text,
    required QMessage repliedMessage,
    Json? extras,
  }) {
    var message = generateMessage(
      chatRoomId: chatRoomId,
      text: text,
      extras: extras,
    );
    message.type = QMessageType.reply;
    message.payload = {
      'text': text,
      'replied_comment_id': repliedMessage.id,
      'replied_comment_message': repliedMessage.text,
      'replied_comment_sender_email': repliedMessage.sender.id,
      'replied_comment_sender_username': repliedMessage.sender.name,
      'replied_comment_payload': repliedMessage.payload,
      'replied_comment_type': repliedMessage.type.toString(),
      'replied_comment_is_deleted': false,
    };

    return message;
  }

  // --- Hooks
  final Set<QHook> _hooks = {};

  void Function() _interceptHook<T extends Object>(
      QInterceptor hook, Future<T> Function(T) fn) {
    var _hook = QHook(hook, fn);
    _hooks.add(_hook);
    return () => _hooks.remove(_hook);
  }

  Future<T> _triggerHook<T>(QInterceptor hook, T payload) async {
    var fns = _hooks.where((it) => it.hook == hook).map((it) => it.callback);
    var res = fns.fold(
      Future.value(payload),
      (result, fn) => Future.sync(() => fn(result) as Future<T>),
    );

    return res;
  }

  static Future<QiscusSDK> withAppId(String appId) async {
    var sdk = QiscusSDK();
    await sdk.setup(appId);
    return sdk;
  }

  static Future<QiscusSDK> withCustomServer(
    String appId, {
    String baseUrl = defaultBaseUrl,
    String brokerUrl = defaultBrokerUrl,
    String brokerLbUrl = defaultBrokerLbUrl,
    int syncInterval = defaultSyncInterval,
    int syncIntervalWhenConnected = defaultSyncIntervalWhenConnected,
  }) async {
    var sdk = QiscusSDK();
    await sdk.setupWithCustomServer(
      appId,
      baseUrl: baseUrl,
      brokerUrl: brokerUrl,
      brokerLbUrl: brokerLbUrl,
      syncInterval: syncInterval,
      syncIntervalWhenConnected: syncIntervalWhenConnected,
    );
    return sdk;
  }

  /// Daftarkan pesan hasil loader ke [Storage.messages] supaya event
  /// delivered/read/deleted untuk pesan itu tidak dibuang. Iterable dari
  /// loader bersifat lazy (`sync*`), jadi pemanggil wajib meneruskan list yang
  /// sama dengan yang dikembalikan ke aplikasi; dengan begitu event memperbarui
  /// instance milik aplikasi.
  void _storeMessages(Iterable<QMessage> messages) {
    _storage.messages = {..._storage.messages, ...messages};
  }
}

extension _IOEither<L extends QError, R> on IOEither<L, R> {
  R runOrThrow() {
    return run().toThrow();
  }
}

TaskEither<String, T> fromTask<T>(Task<T> task) {
  return TaskEither.fromTask(task);
}
