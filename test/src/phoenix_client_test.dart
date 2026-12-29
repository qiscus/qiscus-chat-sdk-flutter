import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qiscus_chat_sdk/src/core/phoenix.dart';
import 'package:qiscus_chat_sdk/src/impls/mqtt-impls.dart';

import 'support/fake_phoenix.dart';

class Harness {
  Harness({Duration heartbeat = const Duration(seconds: 30)}) {
    client = PhoenixRealtimeClient(
      url: () => 'ws://gateway.test:4101/',
      fetchSocketToken: () async {
        socketTokenFetches++;
        final error = socketTokenError;
        if (error != null) throw error;
        return 'socket-token-$socketTokenFetches';
      },
      fetchRoomToken: (roomId) async {
        roomTokenFetches.add(roomId);
        return 'room-token-$roomId-${roomTokenFetches.length}';
      },
      transport: transport,
      random: FixedRandom(),
      heartbeatInterval: heartbeat,
    );
    client.updates.listen(updates.add);
    client.onResync.listen((_) => resyncs++);
    client.onTransportChanged.listen(transportChanges.add);
    client.onTokenNotFound.listen((_) => notFound++);
    client.onRoomLeft.listen(roomLeft.add);
    client.onAuthFailed.listen((_) => authFailed++);
  }

  final transport = FakePhoenixTransport();
  late final PhoenixRealtimeClient client;
  final updates = <QMqttMessage>[];
  final transportChanges = <Map<String, dynamic>>[];
  final roomLeft = <int>[];
  final roomTokenFetches = <int>[];
  int socketTokenFetches = 0;
  int resyncs = 0;
  int notFound = 0;
  int authFailed = 0;
  Object? socketTokenError;

  List<String> get topics => updates.map((u) => u.topic).toList();
}

void main() {
  group('PhoenixRealtimeClient', () {
    test('connects with a fresh token, vsn 2.0.0 and joins user:me', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();

        expect(h.socketTokenFetches, 1);
        final uri = h.transport.connects.single;
        expect(uri.toString(),
            'ws://gateway.test:4101/socket/websocket?token=socket-token-1&vsn=2.0.0');
        expect(h.transport.last.joinedTopics, ['user:me']);
        expect(h.client.connected, isTrue);
        h.client.dispose();
      });
    });

    test('start is idempotent: one token, one socket', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        h.client.start();
        async.flushMicrotasks();
        expect(h.socketTokenFetches, 1);
        expect(h.transport.connects, hasLength(1));
        h.client.dispose();
      });
    });

    test('user:me events become MQTT-style updates', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        final c = h.transport.last;
        c.push('user:me', 'message', {'payload': '{"id":1}', 'ts': 1});
        c.push('user:me', 'message_updated', {'payload': '{"id":2}'});
        c.push('user:me', 'notification', {'payload': '{"id":3}'});

        expect(h.updates.map((u) => '${u.topic}=${u.payload}'), [
          'phoenix/c={"id":1}',
          'phoenix/update={"id":2}',
          'phoenix/n={"id":3}',
        ]);
        h.client.dispose();
      });
    });

    test('resync after join, and gateway resync waits up to jitter_ms', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        async.elapse(Duration.zero);
        expect(h.resyncs, 1, reason: 'sync after every join');

        h.transport.last.push('user:me', 'resync',
            {'payload': '{"reason":"redis_reconnect","jitter_ms":1000}'});
        async.elapse(const Duration(milliseconds: 499));
        expect(h.resyncs, 1);
        async.elapse(const Duration(milliseconds: 2));
        expect(h.resyncs, 2, reason: 'random 0.5 * 1000ms = 500ms');
        h.client.dispose();
      });
    });

    test('transport_changed is surfaced', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        h.transport.last.push('user:me', 'transport_changed', {
          'payload': '{"transport":"phoenix","previous":"both"}',
        });
        expect(h.transportChanges.single['transport'], 'phoenix');
        h.client.dispose();
      });
    });

    test('socket drop reconnects with exponential backoff and a new token', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        expect(h.client.connected, isTrue);

        // Gateway memutus socket (revoke): 1s, 2s, 4s ... lalu pulih.
        h.transport.failConnect = true;
        h.transport.last.serverClose();
        async.flushMicrotasks();
        expect(h.client.connected, isFalse);
        expect(h.transport.connects, hasLength(1));

        // Socket LIVE baru tutup: 200..5000 ms (random 0.5 -> 2600 ms), lalu
        // langkah 2 s (1500 ms) dan 5 s (3750 ms) dengan faktor 0.75.
        async.elapse(const Duration(milliseconds: 2599));
        expect(h.transport.connects, hasLength(1));
        async.elapse(const Duration(milliseconds: 2));
        expect(h.transport.connects, hasLength(2), reason: 'after 2.6s');

        async.elapse(const Duration(milliseconds: 1498));
        expect(h.transport.connects, hasLength(2));
        async.elapse(const Duration(milliseconds: 2));
        expect(h.transport.connects, hasLength(3), reason: 'after 1.5s more');

        async.elapse(const Duration(milliseconds: 3748));
        expect(h.transport.connects, hasLength(3));
        async.elapse(const Duration(milliseconds: 2));
        expect(h.transport.connects, hasLength(4), reason: 'after 3.75s more');

        h.transport.failConnect = false;
        async.elapse(const Duration(seconds: 9));
        expect(h.client.connected, isTrue);
        // Token baru tiap percobaan; tidak ada token yang dipakai ulang.
        final tokens =
            h.transport.connects.map((u) => u.queryParameters['token']).toSet();
        expect(tokens, hasLength(h.transport.connects.length));
        expect(h.socketTokenFetches, h.transport.connects.length);
        h.client.dispose();
      });
    });

    test('backoff follows 1,2,5,10,30 s x 0.5..1.0 (L10)', () {
      Duration d(int n, double r, {bool live = false}) =>
          phoenixBackoffDelay(n, () => r, afterLive: live);
      expect(d(0, 0.5).inMilliseconds, 750);
      expect(d(2, 0.5).inMilliseconds, 3750);
      expect(d(4, 0.5).inMilliseconds, 22500);
      expect(d(50, 0.5).inMilliseconds, 22500);
      expect(d(0, 0).inMilliseconds, 500);
      expect(d(4, 1).inMilliseconds, 30000);
      expect(d(0, 0, live: true).inMilliseconds, 200);
      expect(d(0, 1, live: true).inMilliseconds, 5000);
      expect(d(1, 0, live: true).inMilliseconds, 1000,
          reason: 'afterLive only affects attempt 0');
    });

    test('token fetch 403 stops the loop until start/reopen (D3)', () {
      fakeAsync((async) {
        final h = Harness();
        h.socketTokenError =
            PhoenixTokenException('forbidden', statusCode: 403);
        h.client.start();
        async.flushMicrotasks();
        expect(h.socketTokenFetches, 1);
        expect(h.authFailed, 1);

        async.elapse(const Duration(minutes: 5));
        expect(h.socketTokenFetches, 1, reason: 'no retry after 403');
        expect(h.transport.connects, isEmpty);
        expect(h.notFound, 0);

        // Token user baru / open(): mulai lagi.
        h.socketTokenError = null;
        h.client.start();
        async.flushMicrotasks();
        expect(h.client.connected, isTrue);
        h.client.dispose();
      });
    });

    test('token fetch 404 asks for a config reload', () {
      fakeAsync((async) {
        final h = Harness();
        h.socketTokenError = PhoenixTokenException('gone', statusCode: 404);
        h.client.start();
        async.flushMicrotasks();
        expect(h.notFound, 1);
        h.client.dispose();
      });
    });

    test('connect failure and join error both back off', () {
      fakeAsync((async) {
        final h = Harness();
        h.transport.rejectJoin.add('user:me');
        h.client.start();
        async.flushMicrotasks();
        expect(h.client.connected, isFalse);
        expect(h.transport.connects, hasLength(1));
        expect(h.transport.last.closed, isTrue);
        async.elapse(const Duration(milliseconds: 1002));
        expect(h.transport.connects, hasLength(2));
        h.client.dispose();
      });
    });

    test('join timeout tears the socket down and retries', () {
      fakeAsync((async) {
        final h = Harness();
        h.transport.ignoreJoin.add('user:me');
        h.client.start();
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 10, milliseconds: 5));
        expect(h.client.connected, isFalse);
        expect(h.transport.last.closed, isTrue);
        h.client.dispose();
      });
    });

    test('heartbeat every 30s; an unanswered one drops the socket', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        final first = h.transport.last;

        async.elapse(const Duration(seconds: 30));
        expect(first.pushed('heartbeat', topic: 'phoenix'), hasLength(1));
        async.elapse(const Duration(seconds: 30));
        expect(first.pushed('heartbeat'), hasLength(2));
        expect(h.client.connected, isTrue);

        h.transport.answerHeartbeat = false;
        async.elapse(const Duration(seconds: 30)); // dikirim, tak dijawab
        expect(h.client.connected, isTrue);
        async.elapse(const Duration(seconds: 30)); // heartbeat berikutnya: mati
        expect(h.client.connected, isFalse);
        expect(first.closed, isTrue);
        h.client.dispose();
      });
    });

    test('stop closes the socket, cancels timers and never reconnects', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        final c = h.transport.last;
        h.client.stop();
        async.flushMicrotasks();
        expect(c.closed, isTrue);
        expect(h.client.running, isFalse);
        expect(h.client.connected, isFalse);
        async.elapse(const Duration(minutes: 5));
        expect(h.transport.connects, hasLength(1));
        expect(async.nonPeriodicTimerCount, 0);
        expect(async.periodicTimerCount, 0);
        h.client.dispose();
      });
    });

    test('reconnectNow skips the remaining backoff, only when down', () {
      fakeAsync((async) {
        final h = Harness();
        h.client.start();
        async.flushMicrotasks();
        h.client.reconnectNow();
        async.flushMicrotasks();
        expect(h.transport.connects, hasLength(1), reason: 'already up');

        h.transport.last.serverClose();
        async.flushMicrotasks();
        h.client.reconnectNow();
        async.flushMicrotasks();
        expect(h.transport.connects, hasLength(2));
        expect(h.client.connected, isTrue);
        h.client.dispose();
      });
    });

    group('rooms', () {
      test('join with a room token, map delivered/read/typing', () {
        fakeAsync((async) {
          final h = Harness();
          h.client.joinRoom(7); // sebelum socket: ditunda
          h.client.start();
          async.flushMicrotasks();

          expect(h.roomTokenFetches, [7]);
          final join = h.transport.last.pushed('phx_join', topic: 'room:7');
          expect(join.single[4], {'token': 'room-token-7-1'});
          expect(h.client.isRoomJoined(7), isTrue);

          final c = h.transport.last;
          c.push('room:7', 'delivered',
              {'room_id': 7, 'user': 'bob@x.id', 'payload': '55:uniq'});
          c.push('room:7', 'read',
              {'room_id': 7, 'user': 'bob@x.id', 'payload': '56:uniq2'});
          c.push('room:7', 'typing',
              {'room_id': 7, 'user': 'bob@x.id', 'payload': '1'});
          expect(h.updates.map((u) => '${u.topic}=${u.payload}'), [
            'r/7/7/bob@x.id/d=55:uniq',
            'r/7/7/bob@x.id/r=56:uniq2',
            'r/7/7/bob@x.id/t=1',
          ]);
          // Topic yang dihasilkan cocok dengan regex pipeline MQTT.
          expect(reDeliveryLike.hasMatch(h.updates[0].topic), isTrue);
          h.client.dispose();
        });
      });

      test('publishTyping pushes {status} on the room channel only when joined',
          () {
        fakeAsync((async) {
          final h = Harness();
          h.client.start();
          async.flushMicrotasks();
          expect(h.client.publishTyping(7, true), isFalse);

          h.client.joinRoom(7);
          async.flushMicrotasks();
          expect(h.client.publishTyping(7, true), isTrue);
          expect(h.client.publishTyping(7, false), isTrue);
          final pushes = h.transport.last.pushed('typing', topic: 'room:7');
          expect(pushes.map((f) => f[4]), [
            {'status': 1},
            {'status': 0},
          ]);
          h.client.dispose();
        });
      });

      test('room_left closes only that room, no rejoin, main socket stays', () {
        fakeAsync((async) {
          final h = Harness();
          h.client.joinRoom(7);
          h.client.joinRoom(8);
          h.client.start();
          async.flushMicrotasks();
          expect(h.client.isRoomJoined(7), isTrue);

          h.transport.last.push('room:7', 'room_left', {'room_id': 7});
          h.transport.last.serverCloseChannel('room:7');
          async.elapse(const Duration(minutes: 2));

          expect(h.roomLeft, [7]);
          expect(h.client.desiredRooms, {8});
          expect(h.client.isRoomJoined(7), isFalse);
          expect(h.client.isRoomJoined(8), isTrue);
          expect(h.client.connected, isTrue);
          expect(h.transport.connects, hasLength(1));
          expect(h.roomTokenFetches, [7, 8], reason: 'no rejoin of room 7');
          h.client.dispose();
        });
      });

      test('failed room join retries with a new room token and backoff', () {
        fakeAsync((async) {
          final h = Harness();
          h.transport.rejectJoin.add('room:7');
          h.client.joinRoom(7);
          h.client.start();
          async.flushMicrotasks();
          expect(h.roomTokenFetches, [7]);
          async.elapse(const Duration(milliseconds: 1002));
          expect(h.roomTokenFetches, [7, 7]);
          async.elapse(const Duration(milliseconds: 2002));
          expect(h.roomTokenFetches, [7, 7, 7]);

          h.transport.rejectJoin.clear();
          async.elapse(const Duration(seconds: 5));
          expect(h.client.isRoomJoined(7), isTrue);
          expect(h.client.connected, isTrue);
          h.client.dispose();
        });
      });

      test('socket reconnect rejoins desired rooms with fresh room tokens', () {
        fakeAsync((async) {
          final h = Harness();
          h.client.joinRoom(7);
          h.client.start();
          async.flushMicrotasks();
          h.transport.last.serverClose();
          async.elapse(const Duration(milliseconds: 2700));

          expect(h.transport.connects, hasLength(2));
          expect(h.roomTokenFetches, [7, 7]);
          expect(h.transport.last.joinedTopics, ['user:me', 'room:7']);
          expect(h.client.isRoomJoined(7), isTrue);
          h.client.dispose();
        });
      });

      test('leaveRoom stops delivering and forgets the room', () {
        fakeAsync((async) {
          final h = Harness();
          h.client.joinRoom(7);
          h.client.start();
          async.flushMicrotasks();
          h.client.leaveRoom(7);
          expect(h.client.desiredRooms, isEmpty);
          expect(h.transport.last.pushed('phx_leave', topic: 'room:7'),
              hasLength(1));
          h.transport.last.push('room:7', 'typing',
              {'room_id': 7, 'user': 'bob', 'payload': '1'});
          expect(h.updates, isEmpty);
          h.client.dispose();
        });
      });
    });
  });
}

// Salinan regex `reDelivery` dari core.dart, supaya test ini tidak bergantung
// pada urutan import.
final reDeliveryLike = RegExp(r'^r\/([\d]+)\/([\d]+)\/(.+)\/d$');
