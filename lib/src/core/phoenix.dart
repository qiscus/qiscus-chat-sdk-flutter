import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../impls/mqtt-impls.dart' show QMqttMessage;
export '../realtime/adapter.dart' show RealtimeMode, parseRealtimeMode;

// ---------------------------------------------------------------------------
// Transport (bisa diganti di test)
// ---------------------------------------------------------------------------

/// Satu koneksi WebSocket yang sudah terbuka.
abstract class PhoenixConnection {
  /// Frame teks masuk. Selesai (done) atau error = socket putus.
  Stream<String> get incoming;
  void send(String frame);
  Future<void> close();
}

/// Pembuat koneksi WebSocket. Di-inject supaya test tidak butuh jaringan.
abstract class PhoenixTransport {
  Future<PhoenixConnection> connect(Uri uri);
}

/// Implementasi bawaan di atas `dart:io` `WebSocket`; tidak butuh dependensi
/// baru (SDK ini memang sudah tidak mendukung web karena mqtt_client).
class WebSocketPhoenixTransport implements PhoenixTransport {
  const WebSocketPhoenixTransport();

  @override
  Future<PhoenixConnection> connect(Uri uri) async {
    final socket = await WebSocket.connect(uri.toString())
        .timeout(const Duration(seconds: 10)); // SPEC L4
    return _IoPhoenixConnection(socket);
  }
}

class _IoPhoenixConnection implements PhoenixConnection {
  _IoPhoenixConnection(this._socket);

  final WebSocket _socket;

  @override
  Stream<String> get incoming =>
      _socket.where((it) => it is String).cast<String>();

  @override
  void send(String frame) => _socket.add(frame);

  @override
  Future<void> close() => _socket.close();
}

// ---------------------------------------------------------------------------
// Klien
// ---------------------------------------------------------------------------

/// Gagal mengambil token dari sdk-api. [statusCode] 404 berarti app tidak
/// (lagi) memakai Phoenix, jadi config perlu dibaca ulang.
class PhoenixTokenException implements Exception {
  PhoenixTokenException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => 'PhoenixTokenException($statusCode): $message';
}

/// Langkah backoff (detik), SPEC L10.
const phoenixBackoffSteps = [1, 2, 5, 10, 30];

/// Jeda sebelum percobaan ke-[attempt] (mulai 0): langkah
/// [phoenixBackoffSteps] x acak 0,5..1,0. Bila socket yang sudah LIVE baru
/// saja tertutup dan [attempt] masih 0 ([afterLive]): acak 200..5000 ms.
Duration phoenixBackoffDelay(
  int attempt,
  double Function() random, {
  bool afterLive = false,
}) {
  if (afterLive && attempt == 0) {
    return Duration(milliseconds: 200 + (random() * 4800).round());
  }
  final step = phoenixBackoffSteps[min(attempt, phoenixBackoffSteps.length - 1)];
  final factor = 0.5 + random() * 0.5;
  return Duration(milliseconds: (step * 1000 * factor).round());
}

enum _RoomState { idle, joining, joined }

class _Room {
  _Room(this.id);

  final int id;
  _RoomState state = _RoomState.idle;
  int attempt = 0;
  Timer? timer;
  Timer? stable;
  _Channel? channel;
}

/// Satu channel Phoenix pada satu koneksi.
class _Channel {
  _Channel(this.topic, this.joinRef);

  final String topic;
  final String joinRef;
  final handlers = <String, void Function(Map<String, dynamic>)>{};
  void Function()? onClosed;
  bool joined = false;
  bool closed = false;
}

/// Klien Phoenix Channels (serializer V2: `[join_ref, ref, topic, event,
/// payload]`) untuk gateway qismo-realtime.
///
/// Event gateway diterjemahkan menjadi [QMqttMessage] dengan topic gaya MQTT
/// (`<x>/c`, `r/<room>/<room>/<user>/d`, dst.), sehingga masuk ke pipeline
/// stream SDK yang sama dengan MQTT (dedupe, receipt, typing).
///
/// Token socket (5 menit) dan token room bersifat sekali pakai, jadi reconnect
/// dan rejoin dikerjakan di sini dengan token baru, bukan oleh Phoenix.
class PhoenixRealtimeClient {
  PhoenixRealtimeClient({
    required this.url,
    required this.fetchSocketToken,
    required this.fetchRoomToken,
    PhoenixTransport transport = const WebSocketPhoenixTransport(),
    Random? random,
    this.heartbeatInterval = const Duration(seconds: 30),
    this.joinTimeout = const Duration(seconds: 10),
    this.openTimeout = const Duration(seconds: 10),
    this.ownUser,
    this.log,
  })  : _transport = transport,
        _random = random ?? Random();

  /// Alamat dasar gateway, mis. `wss://realtime-gw-my.qiscus.com`.
  String Function() url;
  final Future<String?> Function() fetchSocketToken;
  final Future<String?> Function(int roomId) fetchRoomToken;
  final Duration heartbeatInterval;
  final Duration joinTimeout;

  /// Batas membuka socket (SPEC L4).
  final Duration openTimeout;

  /// Email user yang login; typing miliknya sendiri (echo gateway) dibuang.
  final String? Function()? ownUser;
  final void Function(String message)? log;

  final PhoenixTransport _transport;
  final Random _random;

  final _updates = StreamController<QMqttMessage>.broadcast(sync: true);
  final _resync = StreamController<void>.broadcast(sync: true);
  final _transportChanged = StreamController<Map<String, dynamic>>.broadcast(
    sync: true,
  );
  final _tokenNotFound = StreamController<void>.broadcast(sync: true);
  final _roomLeft = StreamController<int>.broadcast(sync: true);
  final _connection = StreamController<bool>.broadcast(sync: true);
  final _authFailed = StreamController<void>.broadcast(sync: true);

  /// Event gateway dalam bentuk topic gaya MQTT.
  Stream<QMqttMessage> get updates => _updates.stream;

  /// Gateway meminta sync REST (sudah melewati jitter acak).
  Stream<void> get onResync => _resync.stream;

  /// Gateway mengirim `transport_changed`.
  Stream<Map<String, dynamic>> get onTransportChanged =>
      _transportChanged.stream;

  /// sdk-api menjawab 404 untuk token: app mungkin sudah tidak di Phoenix.
  Stream<void> get onTokenNotFound => _tokenNotFound.stream;

  /// Server mengeluarkan user dari room (`room_left`); tidak di-rejoin.
  Stream<int> get onRoomLeft => _roomLeft.stream;

  /// Token user ditolak (403 dari endpoint token): loop reconnect dihentikan
  /// sampai [start]/[reopen] dipanggil lagi (SPEC D3/S7).
  Stream<void> get onAuthFailed => _authFailed.stream;

  /// `true` saat socket terbuka dan `user:me` berhasil di-join.
  Stream<bool> get onConnectionChanged => _connection.stream;

  bool _running = false;
  int _generation = 0;
  int _attempt = 0;
  int _ref = 0;
  bool _socketOpen = false;
  bool _userJoined = false;
  bool _everConnected = false;
  PhoenixConnection? _conn;
  StreamSubscription<String>? _sub;
  Timer? _retryTimer;
  Timer? _heartbeatTimer;
  Timer? _stableTimer;
  bool _afterLive = false;
  bool _authBlocked = false;
  String? _pendingHeartbeat;
  _Channel? _userChannel;
  final _timers = <Timer>{};
  final _replies = <String, void Function(String status, Object? response)>{};
  final _desiredRooms = <int>{};
  final _rooms = <int, _Room>{};

  bool get running => _running;
  bool get connected => _socketOpen && _userJoined;

  /// Pernah tersambung sejak [start]; dipakai untuk membedakan "menyambung"
  /// dan "menyambung ulang".
  bool get hasConnected => _everConnected;
  Set<int> get desiredRooms => {..._desiredRooms};
  bool isRoomJoined(int roomId) => _rooms[roomId]?.state == _RoomState.joined;

  void _log(String message) => log?.call('QRealtime(phoenix) -> $message');

  // ---- lifecycle ----------------------------------------------------------

  /// Buka socket dan join `user:me`. Idempotent, tidak pernah melempar.
  void start() {
    if (_running) {
      if (!_authBlocked) return;
      // Berhenti karena 403: user token mungkin sudah berganti.
      _authBlocked = false;
      _generation++;
      _attempt = 0;
      _connect(_generation);
      return;
    }
    _authBlocked = false;
    _running = true;
    _generation++;
    _attempt = 0;
    _connect(_generation);
  }

  /// Tutup semuanya dan batalkan semua timer. Idempotent.
  void stop() {
    _running = false;
    _generation++;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    _retryTimer = null;
    _teardown();
    _attempt = 0;
    _afterLive = false;
    _everConnected = false;
  }

  /// `stop` + `start`, dipakai saat token user berganti.
  void reopen() {
    stop();
    start();
  }

  /// Dipakai saat aplikasi kembali ke foreground: bila socket belum tersambung,
  /// lewati sisa backoff dan coba sekarang. Tidak berbuat apa-apa bila sudah
  /// tersambung.
  void reconnectNow() {
    if (!_running) {
      start();
      return;
    }
    if (_authBlocked || connected || _conn != null) return;
    final timer = _retryTimer;
    if (timer == null) return;
    timer.cancel();
    _timers.remove(timer);
    _retryTimer = null;
    _connect(_generation);
  }

  Timer _later(Duration delay, void Function() fn) {
    final gen = _generation;
    late Timer timer;
    timer = Timer(delay, () {
      _timers.remove(timer);
      if (gen != _generation || !_running) return;
      fn();
    });
    _timers.add(timer);
    return timer;
  }

  void _cancel(Timer? timer) {
    if (timer == null) return;
    _timers.remove(timer);
    timer.cancel();
  }

  void _teardown() {
    final wasConnected = connected;
    final conn = _conn;
    final sub = _sub;
    _conn = null;
    _sub = null;
    _socketOpen = false;
    _userJoined = false;
    _userChannel = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _cancel(_stableTimer);
    _stableTimer = null;
    _pendingHeartbeat = null;
    _replies.clear();
    if (wasConnected) _afterLive = true;
    for (final room in _rooms.values) {
      _cancel(room.stable);
      _cancel(room.timer);
      room.timer = null;
      room.state = _RoomState.idle;
      room.channel = null;
    }
    _rooms.clear();
    sub?.cancel().ignore();
    if (conn != null) {
      try {
        conn.close().catchError((Object _) {}).ignore();
      } catch (error) {
        _log('close failed: $error');
      }
    }
    if (wasConnected) _connection.add(false);
  }

  Future<void> _connect(int gen) async {
    String? token;
    try {
      token = await fetchSocketToken();
    } catch (error) {
      if (gen != _generation) return;
      final status = error is PhoenixTokenException ? error.statusCode : null;
      _log('socket token failed (status $status): $error');
      if (status == 403) return _authFail(gen);
      if (status == 404) _tokenNotFound.add(null);
      _scheduleRetry(gen);
      return;
    }
    if (gen != _generation || !_running) return;
    if (token == null || token.isEmpty) {
      _scheduleRetry(gen);
      return;
    }

    PhoenixConnection conn;
    try {
      conn = await _transport.connect(_socketUri(token)).timeout(openTimeout);
    } catch (error) {
      if (gen != _generation) return;
      _log('socket connect failed: $error');
      _scheduleRetry(gen);
      return;
    }
    if (gen != _generation || !_running) {
      conn.close().catchError((Object _) {}).ignore();
      return;
    }

    _conn = conn;
    _socketOpen = true;
    _userJoined = false;
    _sub = conn.incoming.listen(
      (frame) => _onFrame(conn, gen, frame),
      onError: (Object error) => _socketDown(conn, gen, 'error: $error'),
      onDone: () => _socketDown(conn, gen, 'close'),
      cancelOnError: true,
    );
    _startHeartbeat(conn, gen);
    _joinUserChannel(conn, gen);
    for (final roomId in _desiredRooms.toList()) {
      _ensureRoom(roomId);
    }
  }

  Uri _socketUri(String token) {
    var base = url().trim().replaceAll(RegExp(r'/+$'), '');
    if (base.startsWith('https://')) {
      base = 'wss://${base.substring(8)}';
    } else if (base.startsWith('http://')) {
      base = 'ws://${base.substring(7)}';
    }
    // SPEC §3: `/socket/websocket` dipertahankan, `/socket` ditambah
    // `/websocket`, selain itu ditambah `/socket/websocket`.
    if (base.endsWith('/socket/websocket')) {
      // sudah lengkap
    } else if (base.endsWith('/socket')) {
      base = '$base/websocket';
    } else {
      base = '$base/socket/websocket';
    }
    return Uri.parse('$base'
        '?token=${Uri.encodeQueryComponent(token)}&vsn=2.0.0');
  }

  void _socketDown(PhoenixConnection conn, int gen, String reason) {
    if (!identical(_conn, conn) || gen != _generation || !_running) return;
    _log('socket down ($reason)');
    _teardown();
    _scheduleRetry(gen);
  }

  void _scheduleRetry(int gen) {
    if (gen != _generation || !_running) return;
    if (_retryTimer != null) return;
    final delay = phoenixBackoffDelay(_attempt, _random.nextDouble,
        afterLive: _afterLive);
    _afterLive = false;
    _attempt++;
    _log('reconnect in ${delay.inMilliseconds} ms (attempt $_attempt)');
    _retryTimer = _later(delay, () {
      _retryTimer = null;
      _connect(gen);
    });
  }

  /// 403 dari endpoint token: berhenti, tidak mencoba lagi dengan token user
  /// yang sudah mati (SPEC D3 / S7).
  void _authFail(int gen) {
    if (gen != _generation || !_running) return;
    _log('user token rejected (403): reconnect loop stopped');
    _authBlocked = true;
    _cancel(_retryTimer);
    _retryTimer = null;
    _teardown();
    _authFailed.add(null);
  }

  // ---- protocol -----------------------------------------------------------

  String _nextRef() => (++_ref).toString();

  void _send(
    PhoenixConnection conn,
    String? joinRef,
    String? ref,
    String topic,
    String event,
    Object payload,
  ) {
    try {
      conn.send(jsonEncode([joinRef, ref, topic, event, payload]));
    } catch (error) {
      _log('send failed: $error');
    }
  }

  void _startHeartbeat(PhoenixConnection conn, int gen) {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (!identical(_conn, conn) || gen != _generation) return;
      // Heartbeat sebelumnya tidak dijawab: koneksi dianggap mati.
      if (_pendingHeartbeat != null) {
        _socketDown(conn, gen, 'heartbeat timeout');
        return;
      }
      final ref = _nextRef();
      _pendingHeartbeat = ref;
      _send(conn, null, ref, 'phoenix', 'heartbeat', const <String, Object>{});
    });
  }

  void _onFrame(PhoenixConnection conn, int gen, String frame) {
    if (!identical(_conn, conn) || gen != _generation) return;
    try {
      final data = jsonDecode(frame);
      if (data is! List || data.length < 5) return;
      final joinRef = data[0] as String?;
      final ref = data[1] as String?;
      final topic = data[2] as String;
      final event = data[3] as String;
      final payload = data[4];

      if (topic == 'phoenix') {
        if (event == 'phx_reply' && ref == _pendingHeartbeat) {
          _pendingHeartbeat = null;
        }
        return;
      }
      if (event == 'phx_reply') {
        final handler = _replies.remove(ref);
        if (handler != null && payload is Map) {
          handler(payload['status'] as String? ?? 'error', payload['response']);
        }
        return;
      }
      final channel = _channelFor(topic, joinRef);
      if (channel == null) return;
      if (event == 'phx_close' || event == 'phx_error') {
        _channelClosed(channel);
        return;
      }
      final handler = channel.handlers[event];
      if (handler != null) {
        handler(payload is Map ? payload.cast<String, dynamic>() : {});
      }
    } catch (error) {
      _log('bad frame: $error');
    }
  }

  _Channel? _channelFor(String topic, String? joinRef) {
    final user = _userChannel;
    if (user != null && user.topic == topic) {
      return user.joinRef == joinRef || joinRef == null ? user : null;
    }
    if (topic.startsWith('room:')) {
      final id = int.tryParse(topic.substring(5));
      final channel = id == null ? null : _rooms[id]?.channel;
      if (channel != null && (channel.joinRef == joinRef || joinRef == null)) {
        return channel;
      }
    }
    return null;
  }

  void _channelClosed(_Channel channel) {
    if (channel.closed) return;
    channel.closed = true;
    channel.onClosed?.call();
  }

  /// Kirim `phx_join` dan panggil [done] dengan hasilnya (`ok`, `error`,
  /// `timeout`).
  _Channel _join(
    PhoenixConnection conn,
    String topic,
    Map<String, Object?> params,
    void Function(String status, Object? response) done,
  ) {
    final ref = _nextRef();
    final channel = _Channel(topic, ref);
    var finished = false;
    void finish(String status, [Object? response]) {
      if (finished) return;
      finished = true;
      _replies.remove(ref);
      done(status, response);
    }

    _replies[ref] = (status, response) {
      if (status != 'ok') _log('join $topic failed: ${jsonEncode(response)}');
      finish(status == 'ok' ? 'ok' : 'error', response);
    };
    _later(joinTimeout, () => finish('timeout'));
    _send(conn, ref, ref, topic, 'phx_join', params);
    return channel;
  }

  // ---- user:me ------------------------------------------------------------

  void _joinUserChannel(PhoenixConnection conn, int gen) {
    late _Channel channel;
    void failed(String why) {
      if (!identical(_userChannel, channel)) return;
      _socketDown(conn, gen, why);
    }

    channel = _join(conn, 'user:me', const {}, (status, _) {
      if (!identical(_userChannel, channel) || gen != _generation) return;
      if (status != 'ok') return failed('join-$status');
      channel.joined = true;
      final first = !_everConnected;
      _userJoined = true;
      _everConnected = true;
      _connection.add(true);
      // `_attempt` baru di-reset setelah socket LIVE 30 dtk (SPEC L7).
      _cancel(_stableTimer);
      _stableTimer = _later(const Duration(seconds: 30), () => _attempt = 0);
      // Gateway tidak pernah memutar ulang event: wajib sync setelah join;
      // segera pada connect pertama, acak 0..3 dtk pada reconnect (L6).
      _scheduleResync(first ? 0 : 3000);
    });
    _userChannel = channel;
    channel.onClosed = () {
      if (channel.joined) failed('channel-close');
    };

    void forward(String event, String suffix) {
      channel.handlers[event] = (msg) {
        final payload = msg['payload'];
        if (payload == null) return;
        _updates.add(QMqttMessage(
          'phoenix/$suffix',
          payload is String ? payload : jsonEncode(payload),
        ));
      };
    }

    forward('message', 'c');
    forward('message_updated', 'update');
    forward('notification', 'n');
    channel.handlers['transport_changed'] = (msg) {
      final data = _decodeObject(msg['payload']);
      if (data != null) _transportChanged.add(data);
    };
    channel.handlers['resync'] = (msg) {
      final jitter = _decodeObject(msg['payload'])?['jitter_ms'];
      // 0..max(1000, jitter_ms) (SPEC D11).
      _scheduleResync(max(1000, jitter is num ? jitter.toInt() : 0));
    };
    channel.handlers['bye'] = (msg) {
      // Server segera menutup socket; reconnect hanya setelah close datang.
      _log('bye (reason: ${msg['reason']}, retry: ${msg['retry']}); '
          'waiting for the server close');
    };
  }

  Map<String, dynamic>? _decodeObject(Object? value) {
    try {
      final data = value is String ? jsonDecode(value) : value;
      return data is Map ? data.cast<String, dynamic>() : null;
    } catch (_) {
      return null;
    }
  }

  void _scheduleResync(int jitterMs) {
    final delay = (_random.nextDouble() * max(0, jitterMs)).floor();
    _later(Duration(milliseconds: delay), () => _resync.add(null));
  }

  // ---- rooms --------------------------------------------------------------

  void joinRoom(int roomId) {
    _desiredRooms.add(roomId);
    _ensureRoom(roomId);
  }

  void leaveRoom(int roomId) {
    _desiredRooms.remove(roomId);
    _dropRoom(roomId);
  }

  void _dropRoom(int roomId) {
    final room = _rooms.remove(roomId);
    if (room == null) return;
    _cancel(room.timer);
    _cancel(room.stable);
    final channel = room.channel;
    room.state = _RoomState.idle;
    room.channel = null;
    if (channel != null) {
      channel.closed = true;
      final conn = _conn;
      if (conn != null && channel.joined) {
        _send(conn, channel.joinRef, _nextRef(), channel.topic, 'phx_leave',
            const <String, Object>{});
      }
    }
  }

  void _ensureRoom(int roomId) {
    final conn = _conn;
    if (!_running || !_socketOpen || conn == null) return;
    if (!_desiredRooms.contains(roomId)) return;
    final existing = _rooms[roomId];
    if (existing != null && existing.state != _RoomState.idle) return;
    final room = existing ?? _Room(roomId);
    room.state = _RoomState.joining;
    _rooms[roomId] = room;
    _joinRoom(room, conn, _generation);
  }

  Future<void> _joinRoom(_Room room, PhoenixConnection conn, int gen) async {
    bool alive() =>
        gen == _generation &&
        identical(_conn, conn) &&
        identical(_rooms[room.id], room) &&
        room.state == _RoomState.joining;

    // Final: room dilupakan sampai aplikasi membukanya lagi.
    void forget(String why) {
      _log('room ${room.id} forgotten ($why)');
      _desiredRooms.remove(room.id);
      _dropRoom(room.id);
      _roomLeft.add(room.id);
    }

    String? token;
    try {
      token = await fetchRoomToken(room.id);
    } catch (error) {
      final status = error is PhoenixTokenException ? error.statusCode : null;
      _log('room token failed (${room.id}, status $status)');
      if (!alive()) return;
      if (status == 400) return forget('realtime_room_token 400');
      if (status == 403) return _authFail(gen);
      if (status == 404) _tokenNotFound.add(null);
      if (status == 429) {
        return _roomRetry(room, gen,
            exactly: Duration(milliseconds: 1000 + _random.nextInt(1001)));
      }
      return _roomRetry(room, gen);
    }
    if (!alive()) return;
    if (token == null || token.isEmpty) return _roomRetry(room, gen);

    late _Channel channel;
    void failed([Object? response]) {
      if (!identical(room.channel, channel)) return;
      final reason = response is Map ? response['reason'] : null;
      if (reason == 'room_left' || reason == 'room_cap') {
        return forget('join refused: $reason');
      }
      Duration? atLeast;
      if (reason == 'retry') {
        final ms = response is Map ? response['retry_after_ms'] : null;
        if (ms is num) atLeast = Duration(milliseconds: ms.toInt());
      }
      channel.closed = true;
      room.channel = null;
      _roomRetry(room, gen, atLeast: atLeast);
    }

    channel = _join(conn, 'room:${room.id}', {'token': token}, (status, response) {
      if (!identical(room.channel, channel) || gen != _generation) return;
      if (status != 'ok') return failed(response);
      channel.joined = true;
      room.state = _RoomState.joined;
      // Hitungan backoff room baru di-reset setelah 30 dtk tetap tergabung.
      _cancel(room.stable);
      room.stable = _later(const Duration(seconds: 30), () => room.attempt = 0);
    });
    room.channel = channel;
    channel.onClosed = () {
      if (room.state == _RoomState.joined) failed();
    };

    String topicOf(Map<String, dynamic> msg, String kind) {
      final id = msg['room_id'] ?? room.id;
      return 'r/$id/$id/${msg['user']}/$kind';
    }

    void receipt(String event, String kind) {
      channel.handlers[event] = (msg) {
        final payload = msg['payload'];
        if (payload == null || msg['user'] == null) return;
        // Gateway ikut mengirim typing kita sendiri (SPEC D6): buang.
        final own = ownUser?.call();
        if (kind == 't' &&
            own != null &&
            msg['user'].toString().toLowerCase() == own.toLowerCase()) {
          return;
        }
        _updates.add(QMqttMessage(topicOf(msg, kind), payload.toString()));
      };
    }

    receipt('delivered', 'd');
    receipt('read', 'r');
    receipt('typing', 't');
    channel.handlers['room_left'] = (_) {
      // Server mengeluarkan kita dari room: jangan rejoin. Socket utama tetap.
      _desiredRooms.remove(room.id);
      _dropRoom(room.id);
      _roomLeft.add(room.id);
    };
  }

  void _roomRetry(_Room room, int gen, {Duration? atLeast, Duration? exactly}) {
    if (gen != _generation || !identical(_rooms[room.id], room)) return;
    room.state = _RoomState.idle;
    if (!_desiredRooms.contains(room.id)) return;
    var delay = exactly ?? phoenixBackoffDelay(room.attempt, _random.nextDouble);
    if (atLeast != null && atLeast > delay) delay = atLeast;
    room.attempt++;
    _log('room ${room.id} retry in ${delay.inMilliseconds} ms');
    room.timer = _later(delay, () {
      room.timer = null;
      _ensureRoom(room.id);
    });
  }

  /// Kirim status typing ke room. `false` bila channel room belum tergabung.
  bool publishTyping(int roomId, bool isTyping) {
    final room = _rooms[roomId];
    final channel = room?.channel;
    final conn = _conn;
    if (room == null ||
        room.state != _RoomState.joined ||
        channel == null ||
        conn == null) {
      return false;
    }
    _send(conn, channel.joinRef, _nextRef(), channel.topic, 'typing',
        {'status': isTyping ? 1 : 0});
    return true;
  }

  /// Lepas semua stream. Dipakai test; SDK sendiri tidak punya `dispose()`.
  Future<void> dispose() async {
    stop();
    await Future.wait([
      _updates.close(),
      _resync.close(),
      _transportChanged.close(),
      _tokenNotFound.close(),
      _roomLeft.close(),
      _connection.close(),
      _authFailed.close(),
    ]);
  }
}
