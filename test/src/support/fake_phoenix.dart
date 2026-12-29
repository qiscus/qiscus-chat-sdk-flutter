import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:qiscus_chat_sdk/src/core/phoenix.dart';

/// Pengganti WebSocket gateway untuk test (seperti `fake-phoenix.js` di SDK
/// web): mencatat koneksi dan frame yang dikirim klien, dan membiarkan test
/// mengirim event dari "server".
class FakePhoenixTransport implements PhoenixTransport {
  final connects = <Uri>[];
  final connections = <FakePhoenixConnection>[];

  /// `true` = `connect` gagal seperti server menolak koneksi.
  bool failConnect = false;

  /// Topic yang `phx_join`-nya dijawab `error`; sisanya `ok`.
  final rejectJoin = <String>{};

  /// Topic yang `phx_join`-nya tidak dijawab sama sekali (timeout).
  final ignoreJoin = <String>{};

  /// Isi `response` untuk join yang ditolak, mis. `{'reason': 'room_cap'}`.
  final joinResponse = <String, Map<String, Object>>{};

  /// Alasan `custom_event` ditolak (mis. `too_large`); null = dijawab `ok`.
  String? customEventError;

  /// `true` = `custom_event` tidak dijawab (timeout).
  bool ignoreCustomEvent = false;

  /// `false` = heartbeat tidak dijawab (server diam).
  bool answerHeartbeat = true;

  FakePhoenixConnection get last => connections.last;

  @override
  Future<PhoenixConnection> connect(Uri uri) async {
    connects.add(uri);
    if (failConnect) throw const SocketException('connection refused');
    final connection = FakePhoenixConnection(uri, this);
    connections.add(connection);
    return connection;
  }
}

class FakePhoenixConnection implements PhoenixConnection {
  FakePhoenixConnection(this.uri, this._transport);

  final Uri uri;
  final FakePhoenixTransport _transport;
  final _incoming = StreamController<String>(sync: true);

  /// Semua frame keluar, sudah di-decode: `[join_ref, ref, topic, event, payload]`.
  final sent = <List<dynamic>>[];
  final _joinRefs = <String, String>{};
  bool closed = false;

  @override
  Stream<String> get incoming => _incoming.stream;

  @override
  void send(String frame) {
    final data = jsonDecode(frame) as List<dynamic>;
    sent.add(data);
    final joinRef = data[0] as String?;
    final ref = data[1] as String?;
    final topic = data[2] as String;
    final event = data[3] as String;
    if (event == 'phx_join') {
      _joinRefs[topic] = joinRef!;
      if (_transport.ignoreJoin.contains(topic)) return;
      final ok = !_transport.rejectJoin.contains(topic);
      _reply(joinRef, ref!, topic, ok ? 'ok' : 'error',
          _transport.joinResponse[topic] ?? const {});
    } else if (event == 'custom_event') {
      if (_transport.ignoreCustomEvent) return;
      final error = _transport.customEventError;
      _reply(joinRef, ref!, topic, error == null ? 'ok' : 'error',
          error == null ? const {} : {'reason': error});
    } else if (event == 'heartbeat' && _transport.answerHeartbeat) {
      _reply(null, ref!, 'phoenix', 'ok');
    }
  }

  void _reply(String? joinRef, String ref, String topic, String status,
      [Map<String, Object> response = const {}]) {
    scheduleMicrotask(() {
      if (!_incoming.isClosed) {
        _incoming.add(jsonEncode([
          joinRef,
          ref,
          topic,
          'phx_reply',
          {'status': status, 'response': response},
        ]));
      }
    });
  }

  /// Frame yang pernah dikirim klien dengan [event] (dan [topic] bila ada).
  List<List<dynamic>> pushed(String event, {String? topic}) => sent
      .where((f) => f[3] == event && (topic == null || f[2] == topic))
      .toList();

  Iterable<String> get joinedTopics =>
      pushed('phx_join').map((f) => f[2] as String);

  /// Dorong event server ke channel [topic].
  void push(String topic, String event, Map<String, Object?> payload) {
    _incoming.add(jsonEncode([_joinRefs[topic], null, topic, event, payload]));
  }

  /// Seperti gateway memutus socket (revoke, umur 1 jam, jaringan).
  void serverClose() {
    if (!_incoming.isClosed) _incoming.close();
  }

  /// Server menutup satu channel (`phx_close`).
  void serverCloseChannel(String topic) => push(topic, 'phx_close', {});

  @override
  Future<void> close() async {
    closed = true;
    if (!_incoming.isClosed) await _incoming.close();
  }
}

/// `Random` deterministik: jitter 0 pada backoff (faktor 1.0).
class FixedRandom implements Random {
  FixedRandom([this.value = 0.5]);

  final double value;

  @override
  bool nextBool() => value >= 0.5;

  @override
  double nextDouble() => value;

  @override
  int nextInt(int max) => (value * max).floor();
}
