// ignore_for_file: invalid_use_of_protected_member
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:qiscus_chat_sdk/qiscus_chat_sdk.dart';
import 'package:qiscus_chat_sdk/src/app_config/app_config.dart';
import 'package:qiscus_chat_sdk/src/core.dart' show Storage;
import 'package:qiscus_chat_sdk/src/core/phoenix.dart';
import 'package:qiscus_chat_sdk/src/impls/mqtt-impls.dart';
import 'package:qiscus_chat_sdk/src/realtime.dart';
import 'package:qiscus_chat_sdk/src/realtime/phoenix_adapter.dart';

import 'support/fake_phoenix.dart';
import 'support/mqtt_broker.dart';

Map<String, Object?> configJson({String? transport, String? url}) => {
      'results': {
        'base_url': '',
        'broker_lb_url': '',
        'broker_url': '127.0.0.1',
        'enable_event_report': false,
        'enable_realtime': true,
        'enable_realtime_check': false,
        'sync_interval': 600000,
        'sync_on_connect': 600000,
        'extras': '',
        'enable_sync': true,
        'enable_sync_event': false,
        if (transport != null) 'realtime_transport': transport,
        if (url != null) 'realtime_url': url,
      }
    };

class Fixture {
  Fixture(this.broker,
      {String? transport,
      String? url = 'ws://gw.test:4101',
      bool allowInsecure = true}) {
    sdk.storage
      ..appId = 'phoenix-test'
      ..brokerUrl = '127.0.0.1'
      ..isSyncEnabled = false;
    if (transport != null) sdk.storage.realtimeTransport = transport;
    if (url != null) sdk.storage.realtimeUrl = url;
    (sdk.mqtt as MqttServerClient)
      ..secure = false
      ..port = broker.port
      ..keepAlivePeriod = 0;
    sdk.debugConfigureRealtime(
      transport: gateway,
      random: FixedRandom(),
      configReloadDelay: () => Duration.zero,
      allowInsecureGateway: allowInsecure,
    );
    sdk.dio.interceptors.add(InterceptorsWrapper(onRequest: (r, handler) {
      requests.add(r.path);
      final path = r.path.split('?').first;
      Map<String, Object?>? data;
      if (path == 'login_or_register') {
        data = {
          'results': {
            'user': {
              'email': loginUser,
              'username': 'me',
              'avatar_url': 'https://example.com/a.png',
              'last_comment_id': 0,
              'last_sync_event_id': 0,
              'extras': '{}',
              'token': loginToken,
            }
          }
        };
      } else if (path == 'realtime_token') {
        if (socketTokenStatus != null) {
          handler.reject(DioException(
              requestOptions: r,
              response:
                  Response(requestOptions: r, statusCode: socketTokenStatus)));
          return;
        }
        data = {
          'results': {'token': 'sock-${++socketTokens}'}
        };
      } else if (path == 'realtime_room_token') {
        data = {
          'results': {'token': 'room-tok'}
        };
      } else if (path == 'config') {
        data = nextConfig;
      } else if (path == 'update_comment_status') {
        data = {'results': {}};
      } else if (path == 'sync') {
        data = {
          'results': {
            'meta': {'last_received_comment_id': 0},
            'comments': []
          }
        };
      } else {
        handler.reject(DioException(
            requestOptions: r, error: 'Unexpected HTTP in test: $path'));
        return;
      }
      handler.resolve(Response<Map<String, Object?>>(
          requestOptions: r, statusCode: 200, data: data));
    }));
    errors = sdk.realtimeErrors$.stream.listen(realtimeErrors.add);
  }

  final TestMqttBroker broker;
  final sdk = QiscusSDK();
  final gateway = FakePhoenixTransport();
  final requests = <String>[];
  final realtimeErrors = <QError>[];
  late final StreamSubscription<QError> errors;
  final subscriptions = <StreamSubscription<dynamic>>[];
  int socketTokens = 0;
  String loginUser = 'me-id';
  String loginToken = 'phoenix-user-token';
  int? socketTokenStatus;
  Map<String, Object?> nextConfig = configJson();

  int count(String path) =>
      requests.where((p) => p.split('?').first == path).length;

  Future<void> login() =>
      sdk.setUser(userId: 'me-id', userKey: 'k').then((_) => null);

  bool get phoenixConnected => sdk.isPhoenixConnected();
  bool get mqttConnected =>
      sdk.mqtt.connectionStatus?.state == MqttConnectionState.connected;

  List<int> receive() {
    final ids = <int>[];
    subscriptions.add(sdk.onMessageReceived().listen((m) => ids.add(m.id)));
    return ids;
  }

  Future<void> close() async {
    for (final s in subscriptions) {
      await s.cancel();
    }
    sdk.mqtt.autoReconnect = false;
    await sdk.clearUser();
    await errors.cancel();
    sdk.dio.close(force: true);
    await sdk.realtimeErrors$.close();
    await broker.close();
  }
}

Future<Fixture> fixture(
    {String? transport, String? url, bool allowInsecure = true}) async {
  final f = Fixture(await TestMqttBroker.start(),
      transport: transport,
      url: url ?? 'ws://gw.test:4101',
      allowInsecure: allowInsecure);
  addTearDown(f.close);
  return f;
}

String comment(int id) => jsonEncode(mqttComment(id));

void main() {
  group('app config', () {
    test('realtime fields absent or unknown mean mqtt', () {
      final absent =
          AppConfig.fromJson(configJson()['results']! as Map<String, dynamic>);
      expect(absent.realtimeTransport, 'mqtt');
      expect(absent.realtimeUrl, '');
      for (final v in ['', 'mqtt', 'banana', 'PHOENIX']) {
        final c = AppConfig.fromJson(
            configJson(transport: v, url: 'wss://x')['results']!
                as Map<String, dynamic>);
        expect(c.realtimeTransport, 'mqtt', reason: v);
      }
      final both = AppConfig.fromJson(configJson(
          transport: 'both',
          url: ' wss://gw.qiscus.com ')['results']! as Map<String, dynamic>);
      expect(both.realtimeTransport, 'both');
      expect(both.realtimeUrl, 'wss://gw.qiscus.com');
    });

    test('hydrate writes the fields into storage, and resets to mqtt', () {
      final storage = Storage();
      AppConfig.fromJson(
              configJson(transport: 'phoenix', url: 'wss://g')['results']!
                  as Map<String, dynamic>)
          .hydrate()
          .run(storage);
      expect(storage.realtimeTransport, 'phoenix');
      AppConfig.fromJson(configJson()['results']! as Map<String, dynamic>)
          .hydrate()
          .run(storage);
      expect(storage.realtimeTransport, 'mqtt');
      expect(storage.realtimeUrl, '');
    });

    test('mode resolution: url required, opt-out honoured', () {
      final sdk = QiscusSDK();
      expect(sdk.realtimeMode, RealtimeMode.mqtt);
      sdk.storage.realtimeTransport = 'phoenix';
      expect(sdk.realtimeMode, RealtimeMode.mqtt, reason: 'no url');
      sdk.storage.realtimeUrl = 'wss://g';
      expect(sdk.realtimeMode, RealtimeMode.phoenix);
      sdk.storage.enableRealtimeGateway = false;
      expect(sdk.realtimeMode, RealtimeMode.mqtt);
    });
  });

  group('mqtt mode (default) is untouched', () {
    for (final c in <String, List<String?>>{
      'fields absent': [null, null],
      'transport mqtt': ['mqtt', 'ws://gw.test:4101'],
      'unknown transport': ['banana', 'ws://gw.test:4101'],
      'phoenix without url': ['phoenix', ''],
    }.entries) {
      test('${c.key}: no realtime_token request, no Phoenix connect', () async {
        final f = await fixture(transport: c.value[0], url: c.value[1] ?? '');
        final ids = f.receive();
        await f.login();
        await waitFor(() => f.mqttConnected);
        await f.sdk.publishTyping(roomId: 1);
        f.sdk.subscribeChatRoom(_room());
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(f.sdk.realtimeMode, RealtimeMode.mqtt);
        expect(f.requests.where((p) => p.startsWith('realtime')), isEmpty);
        expect(f.gateway.connects, isEmpty);
        expect(f.realtimeErrors, isEmpty);
        // MQTT tetap mengantar pesan.
        await f.broker.publish('phoenix-user-token/c', mqttComment(3));
        await waitFor(() => ids.isNotEmpty);
        expect(ids, [3]);
        expect(f.requests.where((p) => p.startsWith('realtime')), isEmpty);
      });
    }

    test('enableRealtimeGateway false ignores a phoenix config', () async {
      final f = await fixture(transport: 'phoenix');
      f.sdk.storage.enableRealtimeGateway = false;
      await f.login();
      await waitFor(() => f.mqttConnected);
      expect(f.gateway.connects, isEmpty);
      expect(f.count('realtime_token'), 0);
    });
  });

  group('review fixes', () {
    test('setUser(B) without clearUser reopens the socket for the new user',
        () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.sdk.subscribeChatRoom(_room());
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      final first = f.gateway.last;

      f.loginUser = 'user-b';
      f.loginToken = 'token-of-b';
      await f.sdk.setUser(userId: 'user-b', userKey: 'k');
      await waitFor(() => f.gateway.connections.length == 2);
      await waitFor(() => f.gateway.last.joinedTopics.contains('user:me'));

      expect(first.closed, isTrue, reason: 'old user socket is closed');
      expect(f.gateway.last.uri.queryParameters['token'], 'sock-2');
      expect(f.gateway.last.joinedTopics, isNot(contains('room:1')),
          reason: "old user's room is forgotten");
    });

    test('setUser again for the same user keeps the socket', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      await f.login();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(f.gateway.connections, hasLength(1));
    });

    for (final url in [
      'ws://gw.test:4101',
      'http://gw.test',
      'wss://user:pw@gw.test',
      'wss://gw.test/?x=1',
    ]) {
      test('realtime_url $url is not used', () async {
        final f =
            await fixture(transport: 'phoenix', url: url, allowInsecure: false);
        await f.login();
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(f.gateway.connects, isEmpty);
        expect(f.count('realtime_token'), 0);
        // URL tidak valid = URL kosong: tidak ada gateway, MQTT dipakai.
        expect(f.sdk.realtimeMode, RealtimeMode.mqtt);
        expect(f.sdk.activeRealtimeAdapters, isNot(contains('phoenix')));
      });
    }

    test('realtime_url wss:// is used', () async {
      final f = await fixture(
          transport: 'phoenix', url: 'wss://gw.test', allowInsecure: false);
      await f.login();
      await waitFor(() => f.phoenixConnected);
      expect(f.gateway.connects.single.scheme, 'wss');
    });

    test('queued custom event for a room that never joins is dropped by TTL',
        () async {
      final f = await fixture(transport: 'phoenix');
      f.gateway.rejectJoin.add('room:1');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      await f.sdk.publishCustomEvent(roomId: 1, payload: {'a': 1});
      final adapter = f.sdk.coordinator.phoenixOrNull!;
      await waitFor(() => adapter.roomSources(1).contains('publish'));
      await Future<void>.delayed(PhoenixRealtimeAdapter.customEventTtl +
          const Duration(milliseconds: 300));
      expect(adapter.roomSources(1), isEmpty);
      expect(adapter.client.desiredRooms, isNot(contains(1)));
    }, timeout: const Timeout(Duration(seconds: 20)));
  });

  group('phoenix mode', () {
    test('no MQTT connection; messages arrive over user:me', () async {
      final f = await fixture(transport: 'phoenix');
      f.sdk.storage.isRealtimeEnabled = false; // server mematikan MQTT
      final ids = f.receive();
      final connected = f.sdk.onConnected().first;
      await f.login();
      await waitFor(() => f.phoenixConnected);

      expect(f.count('realtime_token'), 1);
      expect(f.gateway.connects.single.toString(),
          'ws://gw.test:4101/socket/websocket?token=sock-1&vsn=2.0.0');
      expect(f.broker.connections, 0);
      expect(f.sdk.mqtt.connectionStatus?.state,
          isNot(MqttConnectionState.connected));
      await connected.timeout(const Duration(seconds: 3));

      f.gateway.last.push('user:me', 'message', {'payload': comment(5)});
      await waitFor(() => ids.isNotEmpty);
      // Event yang sama dari sync tidak dobel.
      f.gateway.last.push('user:me', 'message', {'payload': comment(5)});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ids, [5]);
    });

    test('rooms: join with room token, typing both ways, receipts topic',
        () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      final typing = <QUserTyping>[];
      f.subscriptions.add(f.sdk.onUserTyping().listen(typing.add));

      f.sdk.subscribeChatRoom(_room());
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      expect(f.count('realtime_room_token'), 1);

      f.gateway.last.push(
          'room:1', 'typing', {'room_id': 1, 'user': 'bob', 'payload': '1'});
      await waitFor(() => typing.isNotEmpty);
      expect(typing.single.userId, 'bob');
      expect(typing.single.roomId, 1);
      expect(typing.single.isTyping, isTrue);

      await f.sdk.publishTyping(roomId: 1, isTyping: true);
      expect(f.gateway.last.pushed('typing', topic: 'room:1').single[4],
          {'status': 1});
      expect(f.broker.connections, 0);

      f.sdk.unsubscribeChatRoom(_room());
      expect(f.gateway.last.pushed('phx_leave', topic: 'room:1'), hasLength(1));
    });

    test(
        'presence: watcher joins presence:<id>, maps to onUserOnlinePresence, '
        'publishOnlinePresence is a no-op', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      final seen = <QUserPresence>[];
      f.subscriptions.add(f.sdk.onUserOnlinePresence().listen(seen.add));

      f.sdk.subscribeUserOnlinePresence('bob@x.com');
      await waitFor(
          () => f.gateway.last.joinedTopics.contains('presence:bob@x.com'));
      f.gateway.last.push('presence:bob@x.com', 'presence',
          {'user': 'bob@x.com', 'online': true, 'ts': 1700000000123});
      f.gateway.last.push('presence:bob@x.com', 'presence',
          {'user': 'bob@x.com', 'online': false, 'ts': 1700000009999});
      await waitFor(() => seen.length == 2);
      expect(seen[0].userId, 'bob@x.com');
      expect(seen[0].isOnline, isTrue);
      expect(
          seen[0].lastSeen, DateTime.fromMillisecondsSinceEpoch(1700000000123));
      expect(seen[1].isOnline, isFalse);

      final before = f.gateway.last.sent.length;
      await f.sdk.publishOnlinePresence(isOnline: true);
      expect(f.gateway.last.sent.length, before,
          reason: 'client sends nothing');
      expect(f.broker.connections, 0);

      f.sdk.unsubscribeUserOnlinePresence('bob@x.com');
      expect(f.gateway.last.pushed('phx_leave', topic: 'presence:bob@x.com'),
          hasLength(1));
      await Future<void>.delayed(Duration.zero);
      expect(f.realtimeErrors, isEmpty);
    });

    test(
        'presence watch survives a reconnect and one called before the '
        'socket is up', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      f.sdk.subscribeUserOnlinePresence('bob@x.com');
      await waitFor(() =>
          f.gateway.connections.isNotEmpty &&
          f.gateway.last.joinedTopics.contains('presence:bob@x.com'));
      f.gateway.last.serverClose();
      await waitFor(() => f.gateway.connections.length == 2);
      await waitFor(
          () => f.gateway.last.joinedTopics.contains('presence:bob@x.com'));
    });

    test('presence_disabled: no error, no MQTT', () async {
      final f = await fixture(transport: 'phoenix');
      f.gateway.rejectJoin.add('presence:bob@x.com');
      f.gateway.joinResponse['presence:bob@x.com'] = {
        'reason': 'presence_disabled'
      };
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.sdk.subscribeUserOnlinePresence('bob@x.com');
      await waitFor(
          () => f.gateway.last.joinedTopics.contains('presence:bob@x.com'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(f.realtimeErrors, isEmpty);
      expect(f.broker.connections, 0);
    });

    test(
        'custom events: publish {data}, receive the data map, failures are '
        'only logged', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      final got = <Map<String, Object?>>[];
      f.subscriptions
          .add(f.sdk.subscribeCustomEvent(roomId: 1).listen(got.add));
      // no subscribeChatRoom: the subscription alone joins the room
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));

      await f.sdk.publishCustomEvent(roomId: 1, payload: {'a': 1});
      await waitFor(() =>
          f.gateway.last.pushed('custom_event', topic: 'room:1').isNotEmpty);
      expect(f.gateway.last.pushed('custom_event', topic: 'room:1').single[4], {
        'data': {'a': 1}
      });
      f.gateway.last.push('room:1', 'custom_event', {
        'room_id': 1,
        'payload': '{"sender":"me-id","data":{"a":1}}',
        'ts': 5,
      });
      f.gateway.last.push('room:2', 'custom_event', {'room_id': 2});
      await waitFor(() => got.isNotEmpty);
      expect(got.single, {'a': 1});

      // rejected by the gateway: the caller still completes normally
      f.gateway.customEventError = 'too_large';
      await f.sdk.publishCustomEvent(roomId: 1, payload: {'a': 2});
      await waitFor(() =>
          f.gateway.last.pushed('custom_event', topic: 'room:1').length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(f.realtimeErrors, isEmpty);
      expect(f.broker.connections, 0);

      // closing the chat room keeps the custom event subscription
      f.sdk.subscribeChatRoom(_room());
      f.sdk.unsubscribeChatRoom(_room());
      expect(f.gateway.last.pushed('phx_leave', topic: 'room:1'), isEmpty);
      f.sdk.unsubscribeCustomEvent(roomId: 1);
      expect(f.gateway.last.pushed('phx_leave', topic: 'room:1'), hasLength(1));
    });

    test(
        'unsupported: one notice on the error stream per SDK, no ids, '
        'publish never throws', () async {
      final f = await fixture(transport: 'phoenix');
      f.gateway.customEventError = 'unsupported';
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.sdk.subscribeChatRoom(_room());
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      for (var i = 0; i < 3; i++) {
        await f.sdk.publishCustomEvent(roomId: 1, payload: {'n': i});
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      await waitFor(() => f.realtimeErrors.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final notices = f.realtimeErrors
          .where((e) => e.message.contains('Custom events'))
          .toList();
      expect(notices, hasLength(1));
      expect(notices.single.message, isNot(contains('me-id')));
      expect(notices.single.message, isNot(contains('room:')));
      // reconnect: still only one per SDK instance
      f.gateway.last.serverClose();
      await waitFor(() => f.gateway.connections.length == 2);
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      await f.sdk.publishCustomEvent(roomId: 1, payload: {'n': 9});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(f.realtimeErrors.where((e) => e.message.contains('Custom events')),
          hasLength(1));
    });

    test('publish without a room: joins for the publish, then lets go',
        () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      await f.sdk.publishCustomEvent(roomId: 3, payload: {'k': 'v'});
      await waitFor(() =>
          f.gateway.last.pushed('custom_event', topic: 'room:3').isNotEmpty);
      await waitFor(
          () => f.gateway.last.pushed('phx_leave', topic: 'room:3').isNotEmpty);
    });

    test(
        'publish queue: max 10 per room (oldest dropped), one push per '
        '200 ms; an open chat room is kept', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.sdk.subscribeChatRoom(_room());
      for (var i = 1; i <= 12; i++) {
        // not awaiting the join between publishes: they all queue
        await f.sdk.publishCustomEvent(roomId: 1, payload: {'n': i});
      }
      await waitFor(() =>
          f.gateway.last.pushed('custom_event', topic: 'room:1').length >= 10);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final sent = f.gateway.last
          .pushed('custom_event', topic: 'room:1')
          .map((e) => (e[4] as Map)['data'])
          .toList();
      expect(sent, hasLength(10));
      expect(sent.last, {'n': 12});
      expect(sent.first, {'n': 3});
      expect(f.gateway.last.pushed('phx_leave', topic: 'room:1'), isEmpty);
    });

    test('mqtt mode never touches the gateway for presence/custom events',
        () async {
      final f = await fixture();
      await f.login();
      await waitFor(() => f.mqttConnected);
      f.sdk.subscribeUserOnlinePresence('bob@x.com');
      f.sdk.unsubscribeUserOnlinePresence('bob@x.com');
      await f.sdk.publishOnlinePresence(isOnline: true);
      await f.sdk.publishCustomEvent(roomId: 1, payload: {'a': 1});
      expect(f.gateway.connects, isEmpty);
    });

    test('phoenix without url and enable_realtime=false: sync only (weapr)',
        () async {
      final f = await fixture(transport: 'phoenix', url: '');
      final cfg = configJson(transport: 'phoenix', url: '');
      (cfg['results']! as Map)
        ..['enable_realtime'] = false
        ..['broker_url'] = 'realtime-disabled.invalid';
      f.nextConfig = cfg;
      f.sdk.storage
        ..isRealtimeEnabled = false
        ..brokerUrl = 'realtime-disabled.invalid';
      await f.login();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(f.sdk.activeRealtimeAdapters, ['sync']);
      expect(f.count('mqtt_config'), 0);
      expect(f.count('realtime_token'), 0);
      expect(f.broker.connections, 0);
      expect(f.gateway.connects, isEmpty);
    });

    test('gateway resync triggers a REST sync after the jitter', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      await waitFor(() => f.count('sync') >= 1); // sync sesudah join
      final before = f.count('sync');
      f.gateway.last.push(
          'user:me', 'resync', {'payload': '{"reason":"x","jitter_ms":100}'});
      await waitFor(() => f.count('sync') > before);
    });

    test('token 403 stops the loop, reports QError(403); open() restarts',
        () async {
      final f = await fixture(transport: 'phoenix');
      f.socketTokenStatus = 403;
      final escaped = <Object>[];
      await runZonedGuarded(() async {
        await f.login();
        await waitFor(() => f.realtimeErrors.any((e) => e.statusCode == 403));
        await Future<void>.delayed(const Duration(milliseconds: 1500));
      }, (e, _) => escaped.add(e));
      expect(escaped, isEmpty);
      expect(f.count('realtime_token'), 1, reason: 'no retry after 403');
      expect(f.realtimeErrors.where((e) => e.statusCode == 403), hasLength(1));
      expect(f.gateway.connects, isEmpty);
      f.socketTokenStatus = null;
      await f.sdk.openRealtimeConnection();
      await waitFor(() => f.phoenixConnected);
    });

    test('socket closed by gateway reconnects with a new token', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.gateway.last.serverClose();
      await waitFor(() => f.gateway.connects.length == 2);
      await waitFor(() => f.phoenixConnected);
      expect(f.count('realtime_token'), 2);
    });

    test('closeRealtimeConnection / open / clearUser control the socket',
        () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      expect(await f.sdk.closeRealtimeConnection(), isTrue);
      expect(f.phoenixConnected, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(f.gateway.connects, hasLength(1), reason: 'no reconnect');
      expect(await f.sdk.openRealtimeConnection(), isTrue);
      await waitFor(() => f.phoenixConnected);
      await f.sdk.clearUser();
      expect(f.phoenixConnected, isFalse);
    });

    test('app resume reconnects a dead socket immediately', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.gateway.failConnect = true;
      f.gateway.last.serverClose();
      await waitFor(() => f.gateway.connects.length == 2); // coba 1 detik
      f.gateway.failConnect = false;
      f.sdk.handleAppResumed();
      await waitFor(() => f.phoenixConnected);
    });
  });

  group('both mode', () {
    test('MQTT and Phoenix connect; a message on both arrives once', () async {
      final f = await fixture(transport: 'both');
      final ids = f.receive();
      await f.login();
      await waitFor(() => f.phoenixConnected && f.mqttConnected);
      await waitFor(() =>
          f.sdk.mqtt.getSubscriptionsStatus('phoenix-user-token/c') ==
          MqttSubscriptionStatus.active);

      await f.broker.publish('phoenix-user-token/c', mqttComment(9));
      f.gateway.last.push('user:me', 'message', {'payload': comment(9)});
      await waitFor(() => ids.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(ids, [9]);
    });

    test('typing is published on both transports, received once', () async {
      final f = await fixture(transport: 'both');
      await f.login();
      await waitFor(() => f.phoenixConnected && f.mqttConnected);
      f.sdk.subscribeChatRoom(_room());
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      final typing = <QUserTyping>[];
      f.subscriptions.add(f.sdk.onUserTyping().listen(typing.add));

      await f.sdk.publishTyping(roomId: 1);
      expect(f.gateway.last.pushed('typing', topic: 'room:1'), hasLength(1));

      await waitFor(() => f.sdk.mqtt.subscriptionsManager!.subscriptions
          .containsKey('r/1/1/+/t'));
      await f.broker.publishRaw('r/1/1/bob/t', '1');
      f.gateway.last.push(
          'room:1', 'typing', {'room_id': 1, 'user': 'bob', 'payload': '1'});
      await waitFor(() => typing.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(typing, hasLength(1));
    });
  });

  group('both mode: presence and custom events', () {
    test(
        'custom event: published on the gateway too (not queued while the '
        'room is not joined), received from it', () async {
      final f = await fixture(transport: 'both');
      await f.login();
      await waitFor(() => f.phoenixConnected && f.mqttConnected);
      // not joined: queue=false -> no gateway push, no join
      await f.sdk.publishCustomEvent(roomId: 5, payload: {'a': 0});
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(f.gateway.last.joinedTopics, isNot(contains('room:5')));
      expect(f.gateway.last.pushed('custom_event'), isEmpty);

      final got = <Map<String, Object?>>[];
      f.subscriptions
          .add(f.sdk.subscribeCustomEvent(roomId: 1).listen(got.add));
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));

      await f.sdk.publishCustomEvent(roomId: 1, payload: {'a': 1});
      await waitFor(() =>
          f.gateway.last.pushed('custom_event', topic: 'room:1').isNotEmpty);

      f.gateway.last.push('room:1', 'custom_event',
          {'room_id': 1, 'payload': '{"sender":"amy","data":{"v":2}}'});
      await waitFor(() => got.isNotEmpty);
      expect(got.single, {'v': 2});
    });

    test('gateway rejecting the custom event does not fail the MQTT path',
        () async {
      final f = await fixture(transport: 'both');
      await f.login();
      await waitFor(() => f.phoenixConnected && f.mqttConnected);
      f.sdk.subscribeChatRoom(_room());
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      f.gateway.customEventError = 'unsupported';
      await f.sdk.publishCustomEvent(roomId: 1, payload: {'a': 1});
      await waitFor(() =>
          f.gateway.last.pushed('custom_event', topic: 'room:1').isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(f.realtimeErrors, isEmpty, reason: 'no notice in both mode');
    });

    test(
        'subscriptions follow the transport: same stream across '
        'phoenix -> both -> mqtt -> both', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      final got = <Map<String, Object?>>[];
      var done = false;
      f.subscriptions.add(f.sdk
          .subscribeCustomEvent(roomId: 1)
          .listen(got.add, onDone: () => done = true));
      f.sdk.subscribeUserOnlinePresence('bob');
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      await waitFor(() => f.gateway.last.joinedTopics.contains('presence:bob'));

      // phoenix -> both: MQTT joins, presence is subscribed there too
      f.nextConfig = configJson(transport: 'both', url: 'ws://gw.test:4101');
      f.gateway.last.push('user:me', 'transport_changed',
          {'payload': '{"transport":"both","previous":"phoenix"}'});
      await waitFor(() => f.sdk.realtimeMode == RealtimeMode.both);
      await waitFor(() => f.mqttConnected);
      await waitFor(
          () => f.broker.peers.any((p) => p.topics.contains('u/bob/s')));
      f.gateway.last.push('room:1', 'custom_event',
          {'room_id': 1, 'payload': '{"sender":"a","data":{"v":1}}'});
      await waitFor(() => got.length == 1);

      // both -> mqtt: gateway left, stream still open
      f.nextConfig = configJson();
      final first = f.gateway.last;
      first.push('user:me', 'transport_changed',
          {'payload': '{"transport":"mqtt","previous":"both"}'});
      await waitFor(() => f.sdk.realtimeMode == RealtimeMode.mqtt);
      await waitFor(() => first.closed);
      expect(done, isFalse);

      // mqtt -> both again needs a transport_changed from a live gateway;
      // reload the config as app resume does
      f.nextConfig = configJson(transport: 'both', url: 'ws://gw.test:4101');
      await f.sdk.coordinator.reloadConfig();
      await waitFor(() => f.gateway.connections.length == 2);
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      await waitFor(() => f.gateway.last.joinedTopics.contains('presence:bob'));
      f.gateway.last.push('room:1', 'custom_event',
          {'room_id': 1, 'payload': '{"sender":"a","data":{"v":2}}'});
      await waitFor(() => got.length == 2);
      expect(got.last, {'v': 2});
      expect(done, isFalse);
    });

    test(
        'presence: both sources watched, same state delivered once, '
        'publish only on MQTT', () async {
      final f = await fixture(transport: 'both');
      await f.login();
      await waitFor(() => f.phoenixConnected && f.mqttConnected);
      final seen = <QUserPresence>[];
      f.subscriptions.add(f.sdk.onUserOnlinePresence().listen(seen.add));
      f.sdk.subscribeUserOnlinePresence('bob');
      await waitFor(() => f.gateway.last.joinedTopics.contains('presence:bob'));
      await waitFor(
          () => f.broker.peers.any((p) => p.topics.contains('u/bob/s')));

      await f.broker.publishRaw('u/bob/s', '1:1000');
      f.gateway.last.push('presence:bob', 'presence',
          {'user': 'bob', 'online': true, 'ts': 1007});
      await waitFor(() => seen.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(seen, hasLength(1));

      f.gateway.last.push('presence:bob', 'presence',
          {'user': 'bob', 'online': false, 'ts': 2000});
      await waitFor(() => seen.length == 2);
      expect(seen.last.isOnline, isFalse);

      final before = f.gateway.last.sent.length;
      await f.sdk.publishOnlinePresence(isOnline: true);
      expect(f.gateway.last.sent.length, before);
    });
  });

  group('live transport switching', () {
    test('phoenix -> mqtt on transport_changed (config reload)', () async {
      final f = await fixture(transport: 'phoenix');
      final ids = f.receive();
      await f.login();
      await waitFor(() => f.phoenixConnected);
      expect(f.broker.connections, 0);

      f.nextConfig = configJson();
      f.gateway.last.push('user:me', 'transport_changed',
          {'payload': '{"transport":"mqtt","previous":"phoenix"}'});
      await waitFor(() => f.mqttConnected);
      expect(f.sdk.realtimeMode, RealtimeMode.mqtt);
      expect(f.gateway.connects.first.toString(), contains('sock-1'));
      expect(f.gateway.connections.first.closed, isTrue);
      await waitFor(() =>
          f.sdk.mqtt.getSubscriptionsStatus('phoenix-user-token/c') ==
          MqttSubscriptionStatus.active);

      await f.broker.publish('phoenix-user-token/c', mqttComment(4));
      await waitFor(() => ids.isNotEmpty);
      expect(ids, [4]);
      // Tidak ada reconnect Phoenix setelah mode mqtt.
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(f.gateway.connects, hasLength(1));
    });

    test('mqtt -> both -> phoenix -> both, never losing a message', () async {
      final f = await fixture(transport: 'both');
      final ids = f.receive();
      await f.login();
      await waitFor(() => f.phoenixConnected && f.mqttConnected);

      // both -> phoenix: MQTT dilepas, Phoenix tetap.
      f.nextConfig = configJson(transport: 'phoenix', url: 'ws://gw.test:4101');
      f.gateway.last.push('user:me', 'transport_changed',
          {'payload': '{"transport":"phoenix","previous":"both"}'});
      await waitFor(() => f.sdk.realtimeMode == RealtimeMode.phoenix);
      await waitFor(() => !f.mqttConnected);
      expect(f.phoenixConnected, isTrue);
      f.gateway.last.push('user:me', 'message', {'payload': comment(21)});
      await waitFor(() => ids.contains(21));

      // phoenix -> both: MQTT tersambung ulang.
      f.nextConfig = configJson(transport: 'both', url: 'ws://gw.test:4101');
      f.gateway.last.push('user:me', 'transport_changed',
          {'payload': '{"transport":"both","previous":"phoenix"}'});
      await waitFor(() => f.sdk.realtimeMode == RealtimeMode.both);
      await waitFor(() => f.mqttConnected);
      await waitFor(() =>
          f.sdk.mqtt.getSubscriptionsStatus('phoenix-user-token/c') ==
          MqttSubscriptionStatus.active);
      await f.broker.publish('phoenix-user-token/c', mqttComment(22));
      await waitFor(() => ids.contains(22));
      expect(ids, [21, 22]);
    });

    test('config reload failure is reported, mode stays', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.nextConfig = {'results': 'broken'};
      f.gateway.last.push(
          'user:me', 'transport_changed', {'payload': '{"transport":"mqtt"}'});
      await waitFor(() => f.realtimeErrors.isNotEmpty);
      expect(f.sdk.realtimeMode, RealtimeMode.phoenix);
      expect(f.phoenixConnected, isTrue);
    });

    test('room_left drops the room, main socket stays', () async {
      final f = await fixture(transport: 'phoenix');
      await f.login();
      await waitFor(() => f.phoenixConnected);
      f.sdk.subscribeChatRoom(_room());
      await waitFor(() => f.gateway.last.joinedTopics.contains('room:1'));
      f.gateway.last.push('room:1', 'room_left', {'room_id': 1});
      f.gateway.last.serverCloseChannel('room:1');
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(f.phoenixConnected, isTrue);
      expect(f.gateway.last.pushed('phx_join', topic: 'room:1'), hasLength(1));
    });
  });

  group('mergeRealtimeUpdates', () {
    test('passes mqtt events through untouched when dedupe is off', () async {
      final mqtt = StreamController<QMqttMessage>.broadcast(sync: true);
      final phoenix = StreamController<QMqttMessage>.broadcast(sync: true);
      final out = <String>[];
      final sub = mergeRealtimeUpdates(mqtt.stream, phoenix.stream,
          dedupeActive: () => false).listen((m) => out.add(m.topic));
      mqtt.add(const QMqttMessage('t/c', 'a'));
      mqtt.add(const QMqttMessage('t/c', 'a'));
      expect(out, ['t/c', 't/c']);
      await sub.cancel();
    });

    test(
        'drops a cross-source copy inside the window, keeps same-source repeats',
        () async {
      var now = DateTime(2026);
      final mqtt = StreamController<QMqttMessage>.broadcast(sync: true);
      final phoenix = StreamController<QMqttMessage>.broadcast(sync: true);
      final out = <String>[];
      final sub = mergeRealtimeUpdates(mqtt.stream, phoenix.stream,
          dedupeActive: () => true,
          now: () => now).listen((m) => out.add('${m.topic}=${m.payload}'));
      mqtt.add(const QMqttMessage('tok/update', '{"id":1}'));
      phoenix.add(const QMqttMessage('phoenix/update', '{"id":1}'));
      expect(out, ['tok/update={"id":1}']);

      // typing "1" dua kali dari sumber yang sama = dua event sah.
      mqtt.add(const QMqttMessage('r/1/1/bob/t', '1'));
      mqtt.add(const QMqttMessage('r/1/1/bob/t', '1'));
      expect(out.where((e) => e.startsWith('r/')), hasLength(2));

      // Di luar window: bukan salinan lagi.
      phoenix.add(const QMqttMessage('r/1/1/bob/d', '5:x'));
      now = now.add(const Duration(seconds: 4));
      mqtt.add(const QMqttMessage('r/1/1/bob/d', '5:x'));
      expect(out.where((e) => e.endsWith('/d=5:x')), hasLength(2));
      await sub.cancel();
    });
  });
}

QChatRoom _room() => QChatRoom(id: 1, uniqueId: 'room-1', name: 'room');
