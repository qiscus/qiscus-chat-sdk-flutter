import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
        .timeout(const Duration(seconds: 15));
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

/// Backoff exponential (1 dtk, x2, batas 30 dtk) dengan jitter +-20%.
Duration phoenixBackoffDelay(int attempt, double Function() random) {
  const base = 1000;
  const cap = 30000;
  final ms = min(cap, base * pow(2, min(attempt, 20)).toInt());
  final factor = 1 + (random() * 2 - 1) * 0.2;
  return Duration(milliseconds: (ms * factor).round());
}

enum _RoomState { idle, joining, joined }

class _Room {
  _Room(this.id);

  final int id;
  _RoomState state = _RoomState.idle;
  int attempt = 0;
  Timer? timer;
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
    this.log,
  })  : _transport = transport,
        _random = random ?? Random();

  /// Alamat dasar gateway, mis. `wss://realtime-gw-my.qiscus.com`.
  String Function() url;
  final Future<String?> Function() fetchSocketToken;
  final Future<String?> Function(int roomId) fetchRoomToken;
  final Duration heartbeatInterval;
  final Duration joinTimeout;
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
    if (_running) return;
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
    if (connected || _conn != null) return;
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
    _pendingHeartbeat = null;
    _replies.clear();
    for (final room in _rooms.values) {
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
      _log('socket token failed: $error');
      if (error is PhoenixTokenException && error.statusCode == 404) {
        _tokenNotFound.add(null);
      }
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
      conn = await _transport.connect(_socketUri(token));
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
    return Uri.parse('$base/socket/websocket'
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
    final delay = phoenixBackoffDelay(_attempt, _random.nextDouble);
    _attempt++;
    _retryTimer = _later(delay, () {
      _retryTimer = null;
      _connect(gen);
    });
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
    void Function(String status) done,
  ) {
    final ref = _nextRef();
    final channel = _Channel(topic, ref);
    var finished = false;
    void finish(String status) {
      if (finished) return;
      finished = true;
      _replies.remove(ref);
      done(status);
    }

    _replies[ref] = (status, response) {
      if (status != 'ok') _log('join $topic failed: ${jsonEncode(response)}');
      finish(status == 'ok' ? 'ok' : 'error');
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

    channel = _join(conn, 'user:me', const {}, (status) {
      if (!identical(_userChannel, channel) || gen != _generation) return;
      if (status != 'ok') return failed('join-$status');
      channel.joined = true;
      _userJoined = true;
      _attempt = 0;
      _everConnected = true;
      _connection.add(true);
      // Gateway tidak pernah memutar ulang event: wajib sync setelah join.
      _scheduleResync(0);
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
      _scheduleResync(jitter is num ? jitter.toInt() : 0);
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

    String? token;
    try {
      token = await fetchRoomToken(room.id);
    } catch (error) {
      _log('room token failed (${room.id}): $error');
    }
    if (!alive()) return;
    if (token == null || token.isEmpty) return _roomRetry(room, gen);

    late _Channel channel;
    void failed() {
      if (!identical(room.channel, channel)) return;
      channel.closed = true;
      room.channel = null;
      _roomRetry(room, gen);
    }

    channel = _join(conn, 'room:${room.id}', {'token': token}, (status) {
      if (!identical(room.channel, channel) || gen != _generation) return;
      if (status != 'ok') return failed();
      channel.joined = true;
      room.state = _RoomState.joined;
      room.attempt = 0;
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

  void _roomRetry(_Room room, int gen) {
    if (gen != _generation || !identical(_rooms[room.id], room)) return;
    room.state = _RoomState.idle;
    if (!_desiredRooms.contains(room.id)) return;
    final delay = phoenixBackoffDelay(room.attempt, _random.nextDouble);
    room.attempt++;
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
    ]);
  }
}
