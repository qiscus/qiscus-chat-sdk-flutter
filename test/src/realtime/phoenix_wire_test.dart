import 'dart:async';
import 'dart:io';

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

class _PendingTransport implements PhoenixTransport {
  final completers = <Completer<PhoenixConnection>>[];

  @override
  Future<PhoenixConnection> connect(Uri uri) {
    final c = Completer<PhoenixConnection>();
    completers.add(c);
    return c.future;
  }
}

void main() {
  test('a socket that opens after the open timeout is closed', () {
    fakeAsync((async) {
      final transport = _PendingTransport();
      final client = PhoenixRealtimeClient(
        url: () => 'wss://gw.test',
        fetchSocketToken: () async => 'tok',
        fetchRoomToken: (id) async => 'room-tok',
        transport: transport,
        random: FixedRandom(),
      );
      client.start();
      async.flushMicrotasks();
      expect(transport.completers, hasLength(1));
      async.elapse(const Duration(seconds: 11)); // openTimeout 10 s
      final late = FakePhoenixConnection(
          Uri.parse('wss://gw.test'), FakePhoenixTransport());
      transport.completers.first.complete(late);
      async.flushMicrotasks();
      expect(late.closed, isTrue);
      client.dispose();
    });
  });

  test(
      'the production transport hands a late socket to the client, which '
      'closes it', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final serverSideClosed = Completer<void>();
    server.listen((request) async {
      // jawab upgrade setelah client menyerah
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((_) {}, onDone: serverSideClosed.complete);
    });
    final client = PhoenixRealtimeClient(
      url: () => 'ws://127.0.0.1:${server.port}',
      fetchSocketToken: () async => 'tok',
      fetchRoomToken: (id) async => 'room-tok',
      openTimeout: const Duration(milliseconds: 100),
    );
    addTearDown(client.dispose);
    client.start();
    await serverSideClosed.future.timeout(const Duration(seconds: 5));
    expect(client.connected, isFalse);
  });

  test('a client without a usable url does not connect', () {
    fakeAsync((async) {
      final transport = FakePhoenixTransport();
      final client = PhoenixRealtimeClient(
        url: () => '',
        fetchSocketToken: () async => 'tok',
        fetchRoomToken: (id) async => 'room-tok',
        transport: transport,
        random: FixedRandom(),
      );
      client.start();
      async.elapse(const Duration(seconds: 30));
      expect(transport.connects, isEmpty);
      client.dispose();
    });
  });

  group('presence and custom events', () {
    test('presence joins one at a time: the next waits for the current one',
        () {
      fakeAsync((async) {
        final h = H();
        h.transport.ignoreJoin.add('presence:a');
        for (final u in ['a', 'b', 'c']) {
          h.client.watchPresence(u);
        }
        h.client.start();
        async.flushMicrotasks();
        List<String> presenceJoins() => h.transport.last.joinedTopics
            .where((t) => t.startsWith('presence:'))
            .toList();
        expect(presenceJoins(), ['presence:a']);
        // a never answers: after the join timeout b and c follow
        async.elapse(const Duration(seconds: 11));
        expect(presenceJoins().take(3),
            ['presence:a', 'presence:b', 'presence:c']);
        h.client.dispose();
      });
    });

    test('unwatching the pending watch lets the next one join', () {
      fakeAsync((async) {
        final h = H();
        h.transport.ignoreJoin.add('presence:a');
        h.client.watchPresence('a');
        h.client.watchPresence('b');
        h.client.start();
        async.flushMicrotasks();
        expect(h.transport.last.joinedTopics, isNot(contains('presence:b')));
        h.client.unwatchPresence('a');
        async.flushMicrotasks();
        expect(h.transport.last.joinedTopics, contains('presence:b'));
        h.client.dispose();
      });
    });

    test(
        'presence_disabled on the current join stops the queue until the '
        'next socket', () {
      fakeAsync((async) {
        final h = H();
        h.transport.rejectJoin.add('presence:a');
        h.transport.joinResponse['presence:a'] = {
          'reason': 'presence_disabled'
        };
        for (final u in ['a', 'b', 'c']) {
          h.client.watchPresence(u);
        }
        h.client.start();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 1));
        expect(
            h.transport.last.joinedTopics
                .where((t) => t.startsWith('presence:')),
            ['presence:a']);
        h.transport.rejectJoin.clear();
        h.transport.last.serverClose();
        async.elapse(const Duration(seconds: 10));
        expect(
            h.transport.last.joinedTopics
                .where((t) => t.startsWith('presence:')),
            ['presence:a', 'presence:b', 'presence:c']);
        h.client.dispose();
      });
    });

    test('presence:<user> joins without token and maps to u/<user>/s', () {
      fakeAsync((async) {
        final h = H();
        h.client.watchPresence('bob@x.com');
        h.client.start();
        async.flushMicrotasks();
        final join =
            h.transport.last.pushed('phx_join', topic: 'presence:bob@x.com');
        expect(join, hasLength(1));
        expect(join.single[4], isEmpty);
        h.transport.last.push('presence:bob@x.com', 'presence',
            {'user': 'bob@x.com', 'online': true, 'ts': 1700000000123});
        h.transport.last.push('presence:bob@x.com', 'presence',
            {'user': 'bob@x.com', 'online': false, 'ts': 1700000009999});
        expect(h.updates.map((u) => '${u.topic} ${u.payload}'), [
          'u/bob@x.com/s 1:1700000000123',
          'u/bob@x.com/s 0:1700000009999',
        ]);
        h.client.unwatchPresence('bob@x.com');
        expect(
            h.transport.last.pushed('phx_leave', topic: 'presence:bob@x.com'),
            hasLength(1));
        h.client.dispose();
      });
    });

    test(
        'presence_disabled is not retried on this socket, but is after a '
        'reconnect', () {
      fakeAsync((async) {
        final h = H();
        h.transport.rejectJoin.add('presence:bob@x.com');
        h.transport.joinResponse['presence:bob@x.com'] = {
          'reason': 'presence_disabled'
        };
        h.client.watchPresence('bob@x.com');
        h.client.start();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 2));
        expect(h.transport.last.pushed('phx_join', topic: 'presence:bob@x.com'),
            hasLength(1));
        h.transport.rejectJoin.clear();
        h.transport.last.serverClose();
        async.elapse(const Duration(seconds: 10));
        expect(h.transport.connections, hasLength(2));
        expect(h.transport.last.pushed('phx_join', topic: 'presence:bob@x.com'),
            hasLength(1));
        h.client.dispose();
      });
    });

    test(
        'other presence join failure retries with backoff; rejoin after '
        'reconnect; nothing is ever published by the client', () {
      fakeAsync((async) {
        final h = H();
        h.transport.rejectJoin.add('presence:bob@x.com');
        h.client.watchPresence('bob@x.com');
        h.client.start();
        async.flushMicrotasks();
        h.transport.rejectJoin.clear();
        async.elapse(const Duration(seconds: 2));
        expect(h.transport.last.pushed('phx_join', topic: 'presence:bob@x.com'),
            hasLength(2));
        h.transport.last.serverClose();
        async.elapse(const Duration(seconds: 10));
        expect(h.transport.connections, hasLength(2));
        expect(h.transport.last.joinedTopics, contains('presence:bob@x.com'));
        final events = h.transport.connections
            .expand((c) => c.sent)
            .map((f) => f[3])
            .toSet();
        expect(events, isNot(contains('presence')));
        h.client.dispose();
      });
    });

    test('custom_event: push {data}, ok reply, and receive with sender', () {
      fakeAsync((async) {
        final h = H();
        final got = <PhoenixCustomEvent>[];
        h.client.customEvents.listen(got.add);
        h.client.joinRoom(7);
        h.client.start();
        async.flushMicrotasks();
        var done = false;
        h.client.publishCustomEvent(7, {'a': 1}).then((_) => done = true);
        async.flushMicrotasks();
        final sent = h.transport.last.pushed('custom_event', topic: 'room:7');
        expect(sent.single[4], {
          'data': {'a': 1}
        });
        expect(done, isTrue);

        h.transport.last.push('room:7', 'custom_event', {
          'room_id': 7,
          'payload': '{"sender":"me@x.com","data":{"a":1}}',
          'ts': 1,
        });
        h.transport.last.push('room:7', 'custom_event', {
          'room_id': 7,
          'payload': {'sender': 'bob', 'data': 'x'},
          'ts': 2,
        });
        h.transport.last.push('room:7', 'custom_event', {'room_id': 7});
        expect(got.map((e) => e.roomId), [7, 7]);
        expect(got.first.payload, {
          'sender': 'me@x.com',
          'data': {'a': 1}
        });
        expect(got.last.payload['sender'], 'bob');
        h.client.dispose();
      });
    });

    test('custom_event errors carry the gateway reason', () {
      fakeAsync((async) {
        final h = H();
        h.client.joinRoom(7);
        h.client.start();
        async.flushMicrotasks();
        for (final reason in [
          'too_large',
          'rate_limited',
          'bad_payload',
          'unavailable',
          'unsupported'
        ]) {
          h.transport.customEventError = reason;
          Object? error;
          h.client.publishCustomEvent(7, 1).catchError((Object e) => error = e);
          async.flushMicrotasks();
          expect((error as PhoenixPushException).reason, reason);
        }
        h.client.dispose();
      });
    });

    test(
        'custom_event waits for the room join, times out, and fails on '
        'stop', () {
      fakeAsync((async) {
        final h = H();
        h.transport.ignoreJoin.add('room:7');
        h.client.joinRoom(7);
        h.client.start();
        async.flushMicrotasks();
        Object? waiting;
        h.client.publishCustomEvent(7, 1).catchError((Object e) => waiting = e);
        async.elapse(const Duration(seconds: 11));
        expect((waiting as PhoenixPushException).reason, 'not_joined');

        // Not requested room, never joined.
        Object? unknown;
        h.client
            .publishCustomEvent(99, 1)
            .catchError((Object e) => unknown = e);
        async.flushMicrotasks();
        expect((unknown as PhoenixPushException).reason, 'not_joined');

        // No answer from the server: timeout; stop: not_connected.
        h.transport.ignoreJoin.clear();
        h.transport.ignoreCustomEvent = true;
        h.client.leaveRoom(7);
        h.client.joinRoom(8);
        async.elapse(const Duration(seconds: 15));
        Object? silent;
        h.client.publishCustomEvent(8, 1).catchError((Object e) => silent = e);
        async.elapse(const Duration(seconds: 11));
        expect((silent as PhoenixPushException).reason, 'timeout');
        Object? stopped;
        h.client.publishCustomEvent(8, 1).catchError((Object e) => stopped = e);
        async.flushMicrotasks();
        h.client.stop();
        async.flushMicrotasks();
        expect((stopped as PhoenixPushException).reason, 'not_connected');
        h.client.dispose();
      });
    });
  });

  group('phoenix wire spec rev 2', () {
    test('typing echo of the logged in user is dropped (case-insensitive)', () {
      fakeAsync((async) {
        final h = H(own: 'Me@X.com');
        h.client.joinRoom(5);
        h.client.start();
        async.flushMicrotasks();
        h.transport.last
            .push('room:5', 'typing', {'user': 'me@x.com', 'payload': '1'});
        h.transport.last
            .push('room:5', 'typing', {'user': 'other@x.com', 'payload': '1'});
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
