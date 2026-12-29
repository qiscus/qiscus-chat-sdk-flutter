// E2E melawan stack lokal sungguhan: sdk-api (branch realtime) + gateway
// qismo-realtime + mosquitto. Dilewati kecuali QISCUS_PHOENIX_E2E=1.
//
// Env: E2E_BASE_URL (http://127.0.0.1:9100), E2E_APP_ID, E2E_APP_SECRET,
// E2E_SERVER_TOKEN. Rahasia tidak pernah dicetak.
//
//   QISCUS_PHOENIX_E2E=1 E2E_APP_ID=rt-e2e E2E_APP_SECRET=... \
//   E2E_SERVER_TOKEN=... flutter test test/e2e/phoenix_transport_e2e_test.dart
@Tags(['phoenix-e2e'])
// ignore_for_file: invalid_use_of_protected_member
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:qiscus_chat_sdk/qiscus_chat_sdk.dart';
import 'package:qiscus_chat_sdk/src/core/phoenix.dart';

final _env = Platform.environment;
final _enabled = _env['QISCUS_PHOENIX_E2E'] == '1';
String get _base => _env['E2E_BASE_URL'] ?? 'http://127.0.0.1:9100';
String get _appId => _env['E2E_APP_ID'] ?? 'rt-e2e';

Future<Map<String, dynamic>> _admin(String path, Map<String, List<String>> form,
    {bool post = true}) async {
  final client = HttpClient();
  try {
    final req = await (post
        ? client.postUrl(Uri.parse('$_base$path'))
        : client.getUrl(Uri.parse('$_base$path')));
    req.headers
      ..set('QISCUS_SDK_APP_ID', _appId)
      ..set('QISCUS_SDK_SECRET', _env['E2E_APP_SECRET']!)
      ..set('QISCUS-AUTH-TOKEN', _env['E2E_SERVER_TOKEN']!)
      ..contentType =
          ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
    if (post) {
      req.write(form.entries
          .expand((e) => e.value.map((v) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(v)}'))
          .join('&'));
    }
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) {
      throw StateError('$path -> ${res.statusCode}: $body');
    }
    return jsonDecode(body) as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<void> _setTransport(String transport) async {
  final r = await _admin('/api/v2.1/rest/app/realtime_transport', {
    'transport': [transport]
  });
  print('  [admin] transport -> $transport '
      '(told sockets in ${r['results']['sockets_told_in_seconds']}s)');
}

Future<void> _waitFor(String what, bool Function() cond,
    {Duration timeout = const Duration(seconds: 40)}) async {
  final clock = Stopwatch()..start();
  while (!cond()) {
    if (clock.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

class Client {
  Client(this.userId);

  final String userId;
  final sdk = QiscusSDK();
  final received = <QMessage>[];
  final typing = <QUserTyping>[];
  final errors = <QError>[];
  final _subs = <StreamSubscription<dynamic>>[];
  final receivedAt = <int, Stopwatch>{};

  Future<void> start() async {
    await sdk.setupWithCustomServer(_appId, baseUrl: _base);
    sdk.storage
      // Buktikan realtime, bukan sync: sync periodik dimatikan.
      ..isSyncEnabled = false
      ..isSyncEventEnabled = false;
    (sdk.mqtt as MqttServerClient)
      ..secure = false
      ..port = 1883
      ..keepAlivePeriod = 20;
    _subs
      ..add(sdk.onMessageReceived().listen(received.add))
      ..add(sdk.onUserTyping().listen(typing.add))
      ..add(sdk.onRealtimeError().listen(errors.add));
    await sdk.setUser(userId: userId, userKey: 'pw-$userId');
  }

  RealtimeMode get mode => sdk.realtimeMode;
  bool get phoenixUp => sdk.isPhoenixConnected();
  bool get mqttUp =>
      sdk.mqtt.connectionStatus?.state == MqttConnectionState.connected;

  Future<void> stop() async {
    for (final s in _subs) {
      await s.cancel();
    }
    sdk.mqtt.autoReconnect = false;
    await sdk.clearUser();
  }
}

Future<Duration> _expectMessage(Client from, Client to, int roomId, String text,
    {int expectCount = 1}) async {
  final clock = Stopwatch()..start();
  await from.sdk.sendMessage(
      message: from.sdk.generateMessage(chatRoomId: roomId, text: text));
  await _waitFor('$text at ${to.userId}',
      () => to.received.where((m) => m.text == text).isNotEmpty,
      timeout: const Duration(seconds: 8));
  final took = clock.elapsed;
  await Future<void>.delayed(const Duration(milliseconds: 500)); // cari dobel
  expect(to.received.where((m) => m.text == text), hasLength(expectCount),
      reason: 'message must be delivered exactly once');
  return took;
}

Future<void> _expectTyping(Client from, Client to, int roomId) async {
  final before = to.typing.length;
  await from.sdk.publishTyping(roomId: roomId, isTyping: true);
  await _waitFor('typing at ${to.userId}', () => to.typing.length > before,
      timeout: const Duration(seconds: 8));
  expect(to.typing.last.userId, from.userId);
  expect(to.typing.last.roomId, roomId);
}

void main() {
  final stamp = DateTime.now().millisecondsSinceEpoch;
  test(
    'mqtt -> both -> phoenix -> rollback, room_left',
    () async {
      // Mulai dari mqtt.
      await _setTransport('mqtt');
      await Future<void>.delayed(const Duration(seconds: 16));

      final legacyA = Client('e2e-a-$stamp'); // tetap mqtt sepanjang test
      final legacyB = Client('e2e-b-$stamp');
      final all = <Client>[legacyA, legacyB];
      addTearDown(() async {
        for (final c in all) {
          await c.stop();
        }
      });
      await legacyA.start();
      await legacyB.start();
      expect(legacyA.mode, RealtimeMode.mqtt);

      final room = await legacyA.sdk.chatUser(userId: legacyB.userId);
      final roomB = await legacyB.sdk.chatUser(userId: legacyA.userId);
      expect(roomB.id, room.id);
      legacyA.sdk.subscribeChatRoom(room);
      legacyB.sdk.subscribeChatRoom(roomB);
      await _waitFor('mqtt up', () => legacyA.mqttUp && legacyB.mqttUp);
      await Future<void>.delayed(const Duration(seconds: 2));

      // ---- Fase 1: mqtt ----
      print('== phase mqtt');
      var t = await _expectMessage(legacyA, legacyB, room.id, 'mqtt-1-$stamp');
      print('  mqtt message A->B in ${t.inMilliseconds}ms');
      await _expectTyping(legacyA, legacyB, room.id);
      print('  mqtt typing A->B ok');
      expect(legacyA.sdk.isPhoenixConnected(), isFalse);

      // ---- Fase 2: both ----
      print('== phase both');
      await _setTransport('both');
      await Future<void>.delayed(const Duration(seconds: 16));
      final a = Client('e2e-c-$stamp'), b = Client('e2e-d-$stamp');
      all.addAll([a, b]);
      await a.start();
      await b.start();
      expect(a.mode, RealtimeMode.both);
      final room2 = await a.sdk.chatUser(userId: b.userId);
      await b.sdk.chatUser(userId: a.userId);
      a.sdk.subscribeChatRoom(room2);
      b.sdk.subscribeChatRoom(room2);
      await _waitFor('both up', () => a.phoenixUp && a.mqttUp && b.phoenixUp);
      await Future<void>.delayed(const Duration(seconds: 2));
      t = await _expectMessage(a, b, room2.id, 'both-1-$stamp');
      print('  both message a->b exactly once in ${t.inMilliseconds}ms');
      await _expectTyping(a, b, room2.id);
      print('  both typing a->b ok');
      // Klien lama (mqtt) tetap menerima dari klien both.
      final room3 = await a.sdk.chatUser(userId: legacyB.userId);
      await legacyB.sdk.chatUser(userId: a.userId);
      legacyB.sdk.subscribeChatRoom(room3);
      a.sdk.subscribeChatRoom(room3);
      await Future<void>.delayed(const Duration(seconds: 2));
      t = await _expectMessage(a, legacyB, room3.id, 'both-to-legacy-$stamp');
      print('  both -> legacy mqtt client in ${t.inMilliseconds}ms');

      // ---- Fase 3: phoenix (a, b pindah sendiri) ----
      print('== phase phoenix');
      await _setTransport('phoenix');
      await _waitFor(
          'a,b switch to phoenix',
          () =>
              a.mode == RealtimeMode.phoenix && b.mode == RealtimeMode.phoenix,
          timeout: const Duration(seconds: 60));
      await _waitFor('mqtt closed, phoenix up',
          () => !a.mqttUp && !b.mqttUp && a.phoenixUp && b.phoenixUp);
      print('  a,b switched live: phoenix up, mqtt down');
      await Future<void>.delayed(const Duration(seconds: 2));
      t = await _expectMessage(a, b, room2.id, 'phoenix-1-$stamp');
      print('  phoenix message a->b exactly once in ${t.inMilliseconds}ms');
      t = await _expectMessage(b, a, room2.id, 'phoenix-2-$stamp');
      print('  phoenix message b->a in ${t.inMilliseconds}ms');
      await _expectTyping(a, b, room2.id);
      await _expectTyping(b, a, room2.id);
      print('  phoenix typing both ways ok');
      expect(a.mqttUp, isFalse);

      // Klien baru yang mulai saat phoenix: tidak pernah connect MQTT.
      final c = Client('e2e-e-$stamp');
      all.add(c);
      await c.start();
      expect(c.mode, RealtimeMode.phoenix);
      await _waitFor('fresh phoenix client up', () => c.phoenixUp);
      expect(c.mqttUp, isFalse);
      print('  fresh client started in phoenix: mqtt never connected');

      // presence: no-op di phoenix. Custom event: gateway menjawab ok, atau
      // QError bila flag CUSTOM_EVENTS_ENABLED belum nyala (unsupported).
      await a.sdk.publishOnlinePresence(isOnline: true);
      try {
        await a.sdk.publishCustomEvent(roomId: room2.id, payload: {'x': 1});
        print('  presence no-op; custom event accepted by the gateway');
      } on QError catch (error) {
        expect(error.message, contains('unsupported'));
        print('  presence no-op; custom events off on this gateway');
      }

      // ---- room_left ----
      print('== room_left');
      final group = await a.sdk
          .createGroupChat(name: 'e2e-$stamp', userIds: [b.userId, c.userId]);
      a.sdk.subscribeChatRoom(group);
      b.sdk.subscribeChatRoom(group);
      c.sdk.subscribeChatRoom(group);
      await Future<void>.delayed(const Duration(seconds: 3));
      await _expectTyping(a, b, group.id);
      await _expectTyping(a, c, group.id);
      await _admin('/api/v2/rest/remove_room_participants', {
        'room_id': ['${group.id}'],
        'emails[]': [b.userId],
      });
      await Future<void>.delayed(const Duration(seconds: 3));
      final bTyping = b.typing.length, cTyping = c.typing.length;
      await a.sdk.publishTyping(roomId: group.id, isTyping: true);
      await _waitFor('c still gets typing', () => c.typing.length > cTyping,
          timeout: const Duration(seconds: 8));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(b.typing.length, bTyping,
          reason: 'b left the room: its room channel is closed');
      expect(b.phoenixUp, isTrue, reason: 'main socket stays');
      // b masih menerima di room lain lewat user:me.
      await _expectMessage(a, b, room2.id, 'after-left-$stamp');
      print('  room_left: room channel closed, no rejoin, socket alive, '
          'other room still delivers');

      // ---- Fase 4: rollback ----
      print('== rollback');
      await _setTransport('both');
      await _waitFor('a,b back to both',
          () => a.mode == RealtimeMode.both && b.mode == RealtimeMode.both,
          timeout: const Duration(seconds: 60));
      await _waitFor('both up again',
          () => a.mqttUp && a.phoenixUp && b.mqttUp && b.phoenixUp,
          timeout: const Duration(seconds: 30));
      await Future<void>.delayed(const Duration(seconds: 3));
      t = await _expectMessage(b, a, room2.id, 'rollback-both-2-$stamp');
      print('  rollback both: message b->a once in ${t.inMilliseconds}ms');

      await _setTransport('mqtt');
      await _waitFor('a,b back to mqtt',
          () => a.mode == RealtimeMode.mqtt && b.mode == RealtimeMode.mqtt,
          timeout: const Duration(seconds: 60));
      await _waitFor('phoenix stopped, mqtt up',
          () => !a.phoenixUp && !b.phoenixUp && a.mqttUp && b.mqttUp);
      await Future<void>.delayed(const Duration(seconds: 3));
      t = await _expectMessage(a, b, room2.id, 'rollback-mqtt-$stamp');
      print('  rollback mqtt: message a->b once in ${t.inMilliseconds}ms');
      expect(a.sdk.isPhoenixConnected(), isFalse);
    },
    skip: _enabled ? false : 'set QISCUS_PHOENIX_E2E=1 (needs local stack)',
    timeout: const Timeout(Duration(minutes: 8)),
  );
}
