import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qiscus_chat_sdk/src/core.dart';
import 'package:qiscus_chat_sdk/src/core/phoenix.dart';
import 'package:qiscus_chat_sdk/src/impls/mqtt-impls.dart';

import '../support/fake_phoenix.dart';

class H {
  H({this.own, this.roomError}) {
    client = PhoenixRealtimeClient(
      url: () => 'wss://gw.test',
      fetchSocketToken: () async => 'tok',
      fetchRoomToken: (id) async {
        roomFetches++;
        final e = roomError;
        if (e != null) throw e;
        return 'room-tok';
      },
      transport: transport,
      random: FixedRandom(),
      ownUser: () => own,
    );
    client.updates.listen(updates.add);
    client.onRoomLeft.listen(left.add);
  }

  final String? own;
  final Object? roomError;
  final transport = FakePhoenixTransport();
  late final PhoenixRealtimeClient client;
  final updates = <QMqttMessage>[];
  final left = <int>[];
  int roomFetches = 0;
}

void main() {
  group('phoenix wire spec rev 2', () {
    test('typing echo of the logged in user is dropped (case-insensitive)',
        () {
      fakeAsync((async) {
        final h = H(own: 'Me@X.com');
        h.client.joinRoom(5);
        h.client.start();
        async.flushMicrotasks();
        h.transport.last.push(
            'room:5', 'typing', {'user': 'me@x.com', 'payload': '1'});
        h.transport.last.push(
            'room:5', 'typing', {'user': 'other@x.com', 'payload': '1'});
        h.transport.last
            .push('room:5', 'read', {'user': 'me@x.com', 'payload': '9:9'});
        expect(h.updates.map((u) => u.topic),
            ['r/5/5/other@x.com/t', 'r/5/5/me@x.com/r']);
        h.client.dispose();
      });
    });

    test('bye is only logged: no reconnect before the server close', () {
      fakeAsync((async) {
        final h = H();
        h.client.start();
        async.flushMicrotasks();
        h.transport.last
            .push('user:me', 'bye', {'reason': 'revoked', 'retry': false});
        async.elapse(const Duration(seconds: 20));
        expect(h.transport.connects, hasLength(1));
        expect(h.client.connected, isTrue);
        h.transport.last.serverClose();
        async.elapse(const Duration(seconds: 6));
        expect(h.transport.connects, hasLength(2));
        h.client.dispose();
      });
    });

    for (final reason in ['room_left', 'room_cap']) {
      test('join refused with $reason is final: no retry', () {
        fakeAsync((async) {
          final h = H();
          h.transport.rejectJoin.add('room:3');
          h.transport.joinResponse['room:3'] = {'reason': reason};
          h.client.joinRoom(3);
          h.client.start();
          async.flushMicrotasks();
          async.elapse(const Duration(minutes: 2));
          expect(h.roomFetches, 1);
          expect(h.left, [3]);
          expect(h.client.desiredRooms, isEmpty);
          h.client.dispose();
        });
      });
    }

    test('join refused with retry waits max(retry_after_ms, backoff)', () {
      fakeAsync((async) {
        final h = H();
        h.transport.rejectJoin.add('room:3');
        h.transport.joinResponse['room:3'] = {
          'reason': 'retry',
          'retry_after_ms': 8000
        };
        h.client.joinRoom(3);
        h.client.start();
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 7900));
        expect(h.roomFetches, 1);
        async.elapse(const Duration(milliseconds: 200));
        expect(h.roomFetches, 2);
        h.client.dispose();
      });
    });

    test('realtime_room_token 400 is final; 429 pauses 1..2 s then retries',
        () {
      fakeAsync((async) {
        final h = H(roomError: PhoenixTokenException('bad', statusCode: 400));
        h.client.joinRoom(4);
        h.client.start();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 1));
        expect(h.roomFetches, 1);
        expect(h.left, [4]);
        h.client.dispose();

        final g = H(roomError: PhoenixTokenException('slow', statusCode: 429));
        g.client.joinRoom(4);
        g.client.start();
        async.flushMicrotasks();
        expect(g.roomFetches, 1);
        async.elapse(const Duration(milliseconds: 999));
        expect(g.roomFetches, 1);
        async.elapse(const Duration(seconds: 2));
        expect(g.roomFetches, 2);
        g.client.dispose();
      });
    });

    test('room token 403 stops the loop (auth path)', () {
      fakeAsync((async) {
        final h = H(roomError: PhoenixTokenException('no', statusCode: 403));
        var failed = 0;
        h.client.onAuthFailed.listen((_) => failed++);
        h.client.joinRoom(4);
        h.client.start();
        async.flushMicrotasks();
        expect(failed, 1);
        async.elapse(const Duration(minutes: 2));
        expect(h.transport.connects, hasLength(1));
        h.client.dispose();
      });
    });

    test('backoff attempt resets only after the socket was LIVE for 30 s', () {
      fakeAsync((async) {
        final h = H();
        h.client.start();
        async.flushMicrotasks();
        // Putus sebelum 30 dtk: langkah berikutnya tidak kembali ke awal.
        h.transport.failConnect = true;
        h.transport.last.serverClose();
        async.elapse(const Duration(seconds: 3)); // 2600 ms (afterLive)
        expect(h.transport.connects, hasLength(2));
        h.client.dispose();
      });
    });
  });

  group('Logger.redact (S1)', () {
    test('hides token in URL and JSON body', () {
      expect(Logger.redact('wss://x/socket/websocket?token=abc.def&vsn=2.0.0'),
          'wss://x/socket/websocket?token=***&vsn=2.0.0');
      expect(Logger.redact('{"results":{"token":"secret123"}}'),
          '{"results":{"token":"***"}}');
      expect(Logger.redact('nothing here'), 'nothing here');
      expect(Logger.redact('curl http://a/realtime_token?token=zzz'),
          isNot(contains('zzz')));
    });
  });
}
